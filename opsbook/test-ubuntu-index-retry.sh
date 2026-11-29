#!/bin/bash
# opsbook/test-ubuntu-index-retry.sh [repo] - f-droid-patches/bootstrap-patches/opsbook-ubuntu-index-retry.patch: upstream's
# termux_download_ubuntu_packages fetched the Ubuntu package index with a bare `curl -sL` (no retry, no --fail, a partial file
# kept), and run 46237585883 died there on one curl exit 35 after 52 minutes. With TERMUX_PACKAGES_SRC=<a termux-packages tree at
# the pin> (the build check's Tests step fetches scripts/build/termux_download_ubuntu_packages.sh by commit) the patch is applied
# without fuzz and the patched function is run against a stub curl: a failure stops the build and leaves no index, an HTTP error
# is a failure too, a success leaves the index and no .part. Without the tree only the patch's own lines are checked.
set -u
# shellcheck disable=SC2034  # rc and added are read inside the strings t evals
rc=0
REPO="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PATCH="$REPO/f-droid-patches/bootstrap-patches/opsbook-ubuntu-index-retry.patch"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
t() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# shellcheck disable=SC2034  # read inside the strings t evals
added="$(sed -n 's/^+//p' "$PATCH" | sed '1d')"
t "the patched curl fails on an HTTP error and retries every error" \
  'grep -q -- "curl -fsSL --retry 5 --retry-all-errors" <<<"$added"'
t "the index is written to a .part file and moved into place only after a success" \
  'grep -q -- "-o \"\${cache_directory}_\$channel.gz.part\"" <<<"$added" && grep -q "mv -f \"\${cache_directory}_\$channel.gz.part\" \"\${cache_directory}_\$channel.gz\"" <<<"$added"'
t "a failure removes the .part and stops the build (termux_error_exit)" \
  'grep -q "rm -f \"\${cache_directory}_\$channel.gz.part\"" <<<"$added" && grep -q "termux_error_exit" <<<"$added"'
t "no other f-droid patch touches the script (one owner per file, applied in sort order)" \
  '[ "$(grep -l "scripts/build/termux_download_ubuntu_packages.sh" "$REPO"/f-droid-patches/bootstrap-patches/* | wc -l)" -eq 1 ]'

SRC="${TERMUX_PACKAGES_SRC:-}/scripts/build/termux_download_ubuntu_packages.sh"
if [ -z "${TERMUX_PACKAGES_SRC:-}" ] || [ ! -f "$SRC" ]; then
  echo "NOTE no TERMUX_PACKAGES_SRC with scripts/build/termux_download_ubuntu_packages.sh - the patch's lines only"
else
  mkdir -p "$T/pk/scripts/build"; cp "$SRC" "$T/pk/scripts/build/"
  t "the patch applies to the pinned script without fuzz" '(cd "$T/pk" && patch -p1 --fuzz=0 < "$PATCH") > "$T/patch.out" 2>&1'
  F="$T/pk/scripts/build/termux_download_ubuntu_packages.sh"
  t "the patched script parses" 'bash -n "$F"'
  # one run of the patched function in a subshell: stub curl (its mode from $T/mode, its arguments logged), stub termux_error_exit
  run() {  # run <mode> -> the subshell's exit code; the index files in $T/tmp
    rm -rf "$T/tmp" "$T/host" "$T/cache"; mkdir -p "$T/tmp" "$T/host" "$T/cache"; : > "$T/curl.args"; echo "$1" > "$T/mode"
    ( set -e; set +u   # as build-package.sh runs it: errexit, no nounset
      export TERMUX_ON_DEVICE_BUILD=false
      curl() {
        printf '%s\n' "$*" >> "$T/curl.args"
        local o="" a; for a in "$@"; do [ "$o" = next ] && o="$a" && break; [ "$a" = -o ] && o=next; done
        case "$(cat "$T/mode")" in
          ok) printf 'Package: libtasn1-bin\nFilename: pool/main/l/libtasn1-6/libtasn1-bin_1_amd64.deb\nSHA256: %064d\n' 0 | gzip > "$o" ;;
          tls) printf 'part' > "$o"; return 35 ;;   # a partial write, then curl's TLS connect failure
          http) return 22 ;;                        # --fail on a 404
        esac
      }
      termux_error_exit() { echo "ERROR: $*" >&2; exit 1; }
      termux_download() { echo "DOWNLOAD $1 $3"; exit 0; }   # the .deb step is not this patch's: stop there, the index was read
      export TERMUX_PKG_TMPDIR="$T/tmp" TERMUX_PKG_HOSTBUILD_DIR="$T/host" TERMUX_COMMON_CACHEDIR="$T/cache"
      # shellcheck disable=SC1090
      source "$F"
      termux_download_ubuntu_packages libtasn1-bin   # p11-kit's host build asks for this one
    ) > "$T/run.out" 2>&1
  }
  run tls; rc=$?
  t "curl exit 35 (TLS): the build stops (non-zero) with the error, not after the next step" '[ "$rc" -ne 0 ] && grep -q "index could not be fetched" "$T/run.out"'
  t "curl exit 35: no index and no .part is left for a later 'Already have'" '[ -z "$(ls "$T/tmp")" ]'
  run http; rc=$?
  t "an HTTP error (curl --fail, 22) is a failure too" '[ "$rc" -ne 0 ] && [ -z "$(ls "$T/tmp")" ]'
  run ok; rc=$?; : "$rc"   # read inside the strings t evals
  t "a success: exit 0, the four channel indexes in place, no .part, and the package found in them (its .deb asked for)" \
    '[ "$rc" -eq 0 ] && grep -q "DOWNLOAD .*/pool/main/l/libtasn1-6/libtasn1-bin_1_amd64.deb" "$T/run.out" && [ "$(ls "$T/tmp" | grep -c "_main.gz$\|_restricted.gz$\|_universe.gz$\|_multiverse.gz$")" -eq 4 ] && ! ls "$T/tmp" | grep -q "\.part$"'
  t "curl was called with --fail and --retry-all-errors" 'grep -q -- "-fsSL --retry 5 --retry-all-errors" "$T/curl.args"'
fi

echo "test-ubuntu-index-retry: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

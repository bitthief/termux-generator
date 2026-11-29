#!/usr/bin/env bash
# test-download-fallback.sh - f-droid-patches/bootstrap-patches/opsbook-download-fallback.patch, without the network:
# curl and sleep are stubs on PATH, every URL's answer is set per case. The patch is applied with patch(1) to
# upstream's scripts/build/termux_download.sh when TERMUX_PACKAGES_SRC names a termux-packages tree (CI may pass
# one), else to a stand-in written below with upstream's shape (download, checksum check, the same messages and the
# same last lines, which are the patch's context). The patched file is then sourced and termux_download called.
# Prints PASS/FAIL per check; exit 1 on any FAIL.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PATCH="$REPO/f-droid-patches/bootstrap-patches/opsbook-download-fallback.patch"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILS=0
ok() { echo "  [PASS] $1"; }
bad() { echo "  [FAIL] $1"; FAILS=$((FAILS + 1)); }
check() { # check <text> <command...>: PASS when the command succeeds
    local text="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$text"; else bad "$text"; fi
}

TP="$T/tp"; mkdir -p "$TP/scripts/build" "$T/stub" "$T/tmp" "$T/files"
if [ -n "${TERMUX_PACKAGES_SRC:-}" ] && [ -f "$TERMUX_PACKAGES_SRC/scripts/build/termux_download.sh" ]; then
    cp "$TERMUX_PACKAGES_SRC/scripts/build/termux_download.sh" "$TP/scripts/build/termux_download.sh"
    echo "upstream: $TERMUX_PACKAGES_SRC/scripts/build/termux_download.sh"
else
    echo "upstream: a stand-in (TERMUX_PACKAGES_SRC=<termux-packages tree> tests upstream's own file)"
    cat > "$TP/scripts/build/termux_download.sh" <<'EOF'
#!/usr/bin/bash

termux_download() {
	if [[ $# != 2 ]] && [[ $# != 3 ]]; then
		echo "termux_download(): Invalid arguments - expected <URL> <DESTINATION> [<CHECKSUM>]" 1>&2
		return 1
	fi
	local URL="$1"
	local DESTINATION="$2"
	local CHECKSUM="${3:-SKIP_CHECKSUM}"

	if [[ "$URL" =~ ^file://(/[^/]+)+$ ]]; then
		ln -sf "${URL:7}" "$DESTINATION"
		return 0
	fi

	if [ -f "$DESTINATION" ] && [ "$CHECKSUM" != "SKIP_CHECKSUM" ]; then
		local EXISTING_CHECKSUM
		EXISTING_CHECKSUM=$(sha256sum "$DESTINATION" | cut -d' ' -f1)
		[[ "$EXISTING_CHECKSUM" == "$CHECKSUM" ]] && return
	fi

	local TMPFILE
	TMPFILE=$(mktemp "$TERMUX_PKG_TMPDIR/download.${TERMUX_PKG_NAME-unnamed}.XXXXXXXXX")
	echo "Downloading ${URL}"
	if ! curl --fail --location --output "$TMPFILE" "$URL"; then
		echo "Failed to download $URL" 1>&2
		return 1
	fi

	local ACTUAL_CHECKSUM
	ACTUAL_CHECKSUM=$(sha256sum "$TMPFILE" | cut -d' ' -f1)
	if [[ "$CHECKSUM" == "SKIP_CHECKSUM" ]]; then
		:
	elif [[ "$CHECKSUM" != "$ACTUAL_CHECKSUM" ]]; then
		printf "Wrong checksum for %s\nExpected: %s\nActual:   %s\n" \
			"$URL" "$CHECKSUM" "$ACTUAL_CHECKSUM" 1>&2
		return 1
	fi
	mv "$TMPFILE" "$DESTINATION"
	return 0
}

# Make script standalone executable as well as sourceable
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	termux_download "$@"
fi
EOF
fi

echo "patch:"
if (cd "$TP" && patch -p1 --forward --quiet < "$PATCH") >/dev/null 2>&1; then ok "the patch applies"; else bad "the patch applies"; echo "cannot go on"; exit 1; fi
check "the patched file is valid bash" bash -n "$TP/scripts/build/termux_download.sh"
if grep -qe 'com\.termux' -e '/data/data' "$PATCH"; then bad "the patch names neither com.termux nor /data/data (the generator's renames would change it)"
else ok "the patch names neither com.termux nor /data/data (the generator's renames would change it)"; fi

# curl stub: --output FILE and the URL (the last argument); $T/stub/map holds "<url> <answer>" lines, answer being
# a file under $T/files to serve, 'refuse' (curl exit 7), or several answers joined by ',' (one per call, the last kept)
cat > "$T/stub/curl" <<'EOF'
#!/usr/bin/env bash
out=""; url=""
while [ $# -gt 0 ]; do
    case "$1" in --output|-o) out="$2"; shift ;; esac
    url="$1"; shift
done
echo "$url" >> "$STUB/calls"
answer="$(awk -v u="$url" '$1 == u { print $2; exit }' "$STUB/map")"
[ -n "$answer" ] || answer=refuse
n="$(grep -cxF -- "$url" "$STUB/calls")"
IFS=, read -ra seq <<< "$answer"
if [ "$n" -le "${#seq[@]}" ]; then a="${seq[n-1]}"; else a="${seq[${#seq[@]}-1]}"; fi
case "$a" in
    refuse) exit 7 ;;
    *) cp "$FILES/$a" "$out" ;;
esac
EOF
printf '#!/bin/sh\necho "$1" >> "$STUB/sleeps"\n' > "$T/stub/sleep"
chmod +x "$T/stub/curl" "$T/stub/sleep"

printf 'the real tarball\n' > "$T/files/good"
printf '<html>a challenge page</html>\n' > "$T/files/page"
printf 'the real tar' > "$T/files/short"
GOOD="$(sha256sum "$T/files/good" | cut -d' ' -f1)"

# run <map lines> -- <termux_download args>: one call in a fresh shell; rc in $RC, output in $T/out
run() {
    local map=""
    while [ "$1" != -- ]; do map+="$1"$'\n'; shift; done
    shift
    printf '%s' "$map" > "$T/stub/map"; : > "$T/stub/calls"; : > "$T/stub/sleeps"
    rm -f "$T/dest"; rm -rf "$T/tmp"; mkdir -p "$T/tmp"
    ( export PATH="$T/stub:$PATH" STUB="$T/stub" FILES="$T/files" TERMUX_PKG_TMPDIR="$T/tmp" TERMUX_SCRIPTDIR="$T/tree"
      set -eu
      # shellcheck source=/dev/null
      source "$TP/scripts/build/termux_download.sh"
      termux_download "$@" ) > "$T/out" 2>&1
    RC=$?
}
calls() { grep -c . "$T/stub/calls"; }
called() { grep -cxF -- "$1" "$T/stub/calls"; }
first_call() { head -n 1 "$T/stub/calls"; }
dest_good() { [ -f "$T/dest" ] && [ "$(sha256sum "$T/dest" | cut -d' ' -f1)" = "$GOOD" ]; }
mkdir -p "$T/tree"

# how many curl calls one upstream try makes for a refused URL (1 in the stand-in, upstream retries twice more)
run -- "https://refused.example/x-1.0.tar.gz" "$T/dest"
PER_TRY="$(calls)"
echo "  (one upstream try of a refused URL: $PER_TRY curl call(s))"

echo "mirror map:"
src() ( source "$TP/scripts/build/termux_download.sh"; "$@" )
check "downloads.apache.org -> archive.apache.org/dist" \
    test "$(src opsbook_mirror_urls https://downloads.apache.org/apr/apr-util-1.6.6.tar.gz)" = "https://archive.apache.org/dist/apr/apr-util-1.6.6.tar.gz"
check "savannah (http) -> the csclub nongnu mirror, then savannah's download-mirror" \
    test "$(src opsbook_mirror_urls http://download.savannah.gnu.org/releases/attr/attr-2.6.0.tar.gz | tr '\n' ' ')" = "https://mirror.csclub.uwaterloo.ca/nongnu/attr/attr-2.6.0.tar.gz https://download-mirror.savannah.gnu.org/releases/attr/attr-2.6.0.tar.gz "
check "ftp.openbsd.org -> cdn.openbsd.org" \
    test "$(src opsbook_mirror_urls https://ftp.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-10.6p2.tar.gz)" = "https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-10.6p2.tar.gz"
check "invisible-mirror.net -> invisible-island.net" \
    test "$(src opsbook_mirror_urls https://invisible-mirror.net/archives/dialog/dialog-1.3-20260721.tgz)" = "https://invisible-island.net/archives/dialog/dialog-1.3-20260721.tgz"
check "an unmapped host has no mirror" test -z "$(src opsbook_mirror_urls https://github.com/a/b/archive/v1.tar.gz)"
for u in https://invisible-mirror.net/a/x.tgz https://downloads.apache.org/a/x.tgz http://download.savannah.gnu.org/releases/x.tgz https://ftp.openbsd.org/pub/x.tgz; do
    check "  $u: mirrors before the origin" src opsbook_mirror_first "$u"
done
if src opsbook_mirror_first https://ftp.gnu.org/gnu/hello/hello-2.12.tar.gz; then bad "  ftp.gnu.org: the origin first"; else ok "  ftp.gnu.org: the origin first"; fi
check "Debian: dialog-1.3-20260721.tgz -> pool/main/d/dialog/dialog_1.3-20260721.orig.tar.gz" \
    test "$(src opsbook_debian_url https://invisible-mirror.net/archives/dialog/dialog-1.3-20260721.tgz)" = "https://deb.debian.org/debian/pool/main/d/dialog/dialog_1.3-20260721.orig.tar.gz"
check "Debian: a lib* name takes the four-letter pool folder (libfoo-2.1.tar.xz)" \
    test "$(src opsbook_debian_url https://example.org/libfoo-2.1.tar.xz)" = "https://deb.debian.org/debian/pool/main/libf/libfoo/libfoo_2.1.orig.tar.xz"
check "Debian: a hyphenated name (apr-util-1.6.6.tar.gz)" \
    test "$(src opsbook_debian_url https://downloads.apache.org/apr/apr-util-1.6.6.tar.gz)" = "https://deb.debian.org/debian/pool/main/a/apr-util/apr-util_1.6.6.orig.tar.gz"
check "Debian: no guess for a GitHub-style v1.2 archive name" test -z "$(src opsbook_debian_url https://example.org/libxslt-v1.1.45.tar.gz)"

echo "downloads:"
O="https://invisible-mirror.net/archives/dialog/dialog-1.3-20260721.tgz"
M="https://invisible-island.net/archives/dialog/dialog-1.3-20260721.tgz"
D="https://deb.debian.org/debian/pool/main/d/dialog/dialog_1.3-20260721.orig.tar.gz"
run "$O good" "$M good" -- "$O" "$T/dest" "$GOOD"
check "a mapped host: the mirror is tried first and its file kept" test "$RC" -eq 0 -a "$(first_call)" = "$M" -a "$(calls)" -eq 1
check "  the destination holds the recipe's bytes" dest_good
run "$O page" "$M page" "$D good" -- "$O" "$T/dest" "$GOOD"
check "a page instead of the file at the mirror and the origin: Debian's identical tarball is taken" test "$RC" -eq 0
check "  in the order mirror, origin, Debian" test "$(tr '\n' ' ' < "$T/stub/calls")" = "$M $O $D "
check "  no wait was needed" test ! -s "$T/stub/sleeps"
check "  the destination holds the recipe's bytes" dest_good
run "$O page" "$M page" "$D page" -- "$O" "$T/dest" "$GOOD"
check "every candidate wrong: the download fails" test "$RC" -ne 0
check "  after five rounds of the three (15 tries), four waits of 30 s" test "$(calls)" -eq 15 -a "$(grep -cx 30 "$T/stub/sleeps")" -eq 4
check "  nothing is left at the destination" test ! -e "$T/dest"
check "  the last line names the origin and the sha256" grep -q "no source for dialog-1.3-20260721.tgz matched the recipe's sha256 $GOOD" "$T/out"
check "  upstream's temporary files are removed after each failed try" test -z "$(find "$T/tmp" -name 'download.*')"
OPSBOOK_DOWNLOAD_BUDGET=0 run "$O page" "$M page" "$D page" -- "$O" "$T/dest" "$GOOD"
check "a time budget of 0 s: one try, then the source gives up (OPSBOOK_DOWNLOAD_BUDGET)" test "$RC" -ne 0 -a "$(calls)" -eq 1
check "  and says so" grep -q "gave up after 0 s of tries" "$T/out"
OPSBOOK_DOWNLOAD_BUDGET=soon run "$O page" "$M page" "$D page" -- "$O" "$T/dest" "$GOOD"
check "a budget that is not a number falls back to the default (all 15 tries)" test "$(calls)" -eq 15
G="https://ftp.gnu.org/gnu/hello/hello-2.12.tar.gz"; K="https://mirrors.kernel.org/gnu/hello/hello-2.12.tar.gz"
run "$G good" "$K good" -- "$G" "$T/dest" "$GOOD"
check "an origin not known to fail goes first (ftp.gnu.org), its mirror unused" test "$RC" -eq 0 -a "$(first_call)" = "$G" -a "$(calls)" -eq 1
run "$G page" "$K good" -- "$G" "$T/dest" "$GOOD"
check "  and its mirror (mirrors.kernel.org) after a wrong answer" test "$RC" -eq 0 -a "$(tr '
' ' ' < "$T/stub/calls")" = "$G $K "
run "$M refuse" "$O refuse" "$D page" -- "$O" "$T/dest" "$GOOD"
check "a refused candidate is not tried again in a later round (it has had upstream's retries)" \
    test "$RC" -ne 0 -a "$(called "$M")" -eq "$PER_TRY" -a "$(called "$O")" -eq "$PER_TRY" -a "$(called "$D")" -eq 5
U="https://salsa.example/apt/-/archive/2.8.4/apt-2.8.4.tar.bz2"
run "$U short,good" -- "$U" "$T/dest" "$GOOD"
check "an unmapped host cut short once: the same URL again after 30 s, then kept" test "$RC" -eq 0 -a "$(called "$U")" -eq 2 -a "$(grep -cx 30 "$T/stub/sleeps")" -eq 1
check "  the destination holds the recipe's bytes" dest_good
run "$O refuse" "$M good" -- "$O" "$T/dest" SKIP_CHECKSUM
check "no checksum: the origin alone, no mirror (a mirror is safe only behind a sha256)" test "$RC" -ne 0 -a "$(called "$M")" -eq 0
run "$O good" -- "$O" "$T/dest"
check "no checksum argument: the origin alone, as upstream" test "$RC" -eq 0 -a "$(calls)" -eq 1 -a "$(first_call)" = "$O"
check "file:// goes to upstream unchanged" bash -c "rm -f '$T/dest'; ( export TERMUX_PKG_TMPDIR='$T/tmp'; source '$TP/scripts/build/termux_download.sh'; termux_download 'file://$T/files/good' '$T/dest' '$GOOD' ) && [ -e '$T/dest' ]"

echo "source cache:"
mkdir -p "$T/tree/opsbook-source-cache/by-sha256"
run "$O good" "$M good" -- "$O" "$T/dest" "$GOOD"
check "a verified download is stored by its sha256 when the cache folder exists" cmp -s "$T/tree/opsbook-source-cache/by-sha256/$GOOD" "$T/files/good"
check "  and no temporary file is left there" test "$(find "$T/tree/opsbook-source-cache/by-sha256" -type f | wc -l)" -eq 1
run "$O refuse" "$M refuse" -- "$O" "$T/dest" "$GOOD"
check "a by-sha256 cache hit: no download at all" test "$RC" -eq 0 -a "$(calls)" -eq 0
check "  the destination holds the recipe's bytes" dest_good
cp "$T/files/page" "$T/tree/opsbook-source-cache/by-sha256/$GOOD"
run "$O good" -- "$O" "$T/dest" "$GOOD"
check "a cached file with other bytes is ignored and the source downloaded" test "$RC" -eq 0 -a "$(calls)" -ge 1
check "  the destination holds the recipe's bytes" dest_good
check "  the corrupt cache entry is replaced by the verified bytes" cmp -s "$T/tree/opsbook-source-cache/by-sha256/$GOOD" "$T/files/good"
rm -f "$T/tree/opsbook-source-cache/by-sha256/$GOOD"
MSYS=winsymlinks:nativestrict ln -s "$T/files/good" "$T/tree/opsbook-source-cache/by-sha256/$GOOD" 2>/dev/null
if [ -L "$T/tree/opsbook-source-cache/by-sha256/$GOOD" ]; then
    run "$O refuse" "$M refuse" -- "$O" "$T/dest" "$GOOD"
    check "a symlink in the cache is never used, even to the right bytes" test "$RC" -ne 0 -a "$(calls)" -ge 1
    run "$M good" -- "$O" "$T/dest" "$GOOD"
    check "  and a verified download replaces it with a regular file" test -f "$T/tree/opsbook-source-cache/by-sha256/$GOOD" -a ! -L "$T/tree/opsbook-source-cache/by-sha256/$GOOD"
else
    echo "  [SKIP] symlinks cannot be made here: the symlink checks are not run"
fi
: > "$T/tree/opsbook-source-cache/sources.log"
rm -f "$T/tree/opsbook-source-cache/by-sha256/$GOOD"
run "$O page" "$M good" -- "$O" "$T/dest" "$GOOD"
run "$O refuse" -- "$O" "$T/dest" "$GOOD"
rm -f "$T/tree/opsbook-source-cache/by-sha256/$GOOD"
run "$O page" "$M page" "$D good" -- "$O" "$T/dest" "$GOOD"
rm -f "$T/tree/opsbook-source-cache/by-sha256/$GOOD"
run "$G good" -- "$G" "$T/dest" "$GOOD"
check "sources.log names who supplied each source: mirror, cache, debian, origin" test "$(cat "$T/tree/opsbook-source-cache/sources.log")" = "$GOOD dialog-1.3-20260721.tgz mirror invisible-island.net
$GOOD dialog-1.3-20260721.tgz cache -
$GOOD dialog-1.3-20260721.tgz debian deb.debian.org
$GOOD hello-2.12.tar.gz origin ftp.gnu.org"
rm -f "$T/tree/opsbook-source-cache/by-sha256/$GOOD"
cp "$T/files/good" "$T/tree/opsbook-source-cache/dialog-1.3-20260721.tgz"
run -- "$O" "$T/dest" "$GOOD"
check "the hand-kept cache by the URL's file name still answers first" test "$RC" -eq 0 -a "$(calls)" -eq 0
rm -f "$T/tree/opsbook-source-cache/dialog-1.3-20260721.tgz"
rm -rf "$T/tree/opsbook-source-cache"
run "$O good" -- "$O" "$T/dest" "$GOOD"
check "without the cache folder nothing is stored" test "$RC" -eq 0 -a ! -e "$T/tree/opsbook-source-cache"
cp "$T/files/good" "$T/dest"; : > "$T/stub/calls"
( export PATH="$T/stub:$PATH" STUB="$T/stub" FILES="$T/files" TERMUX_PKG_TMPDIR="$T/tmp" TERMUX_SCRIPTDIR="$T/tree"
  source "$TP/scripts/build/termux_download.sh"; termux_download "$O" "$T/dest" "$GOOD" ) >/dev/null 2>&1
check "a destination already holding the bytes is kept, no download" test "$?" -eq 0 -a "$(calls)" -eq 0

echo
if [ "$FAILS" -eq 0 ]; then echo "all checks passed"; else echo "$FAILS check(s) failed"; exit 1; fi

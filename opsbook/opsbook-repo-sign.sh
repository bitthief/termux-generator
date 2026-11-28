#!/usr/bin/env bash
# opsbook-repo-sign.sh - sign a profile repository built by opsbook-repo.py: dists/stable/InRelease (clear-signed)
# and dists/stable/Release.gpg (detached), then SHA256SUMS again and a verify with the key's public half.
#
# Only a repository this machine built is signed: beside each --repo DIR the build leaves DIR/../REPO-BUILT
# (opsbook-build.sh writes it after the profile's build and every read-back check passed), naming this host, the
# fork's commit and the Release's sha256. Without that file, with another host's name, another Release or a
# build from a changed tree (fork_dirty other than no), nothing is signed. Output of the GitHub workflow is a build check and is never signed: a hash list made by the job that
# made the files proves nothing about them. The file is a guard against signing the wrong folder, not a proof
# against someone who can write here.
#
# A Release whose Valid-Until is fewer than 60 days off is not signed (the Release is valid 90 days):
# `opsbook-repo.py redate --repo DIR` gives it a new Date and Valid-Until first, so every signature is over a
# fresh date. When it does expire the phone's apt says the Release file is expired and installs nothing from it.
#
# The key is the repository's own (never the APK keystore, never a personal key) and never leaves the machine
# that signs. The secret key lives in a GnuPG home of its own (--gnupghome, mode 0700); its passphrase comes in the environment variable
# OPSBOOK_REPO_SIGN_PASS, set for this one command from a password manager and never printed:
#
#   OPSBOOK_REPO_SIGN_PASS=... opsbook/opsbook-repo-sign.sh --gnupghome DIR --key FINGERPRINT --repo DIR [--repo DIR ...]
#
# Without OPSBOOK_REPO_SIGN_PASS it lists what it would sign and exits 0. --export-key FILE writes the public key
# as a binary keyring (what opsbook-build.sh --repo-key and opsbook-repo.py verify --keyring take) and signs nothing.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GNUPGHOME_DIR=""
KEY=""
MIN_VALID_DAYS=60
EXPORT=""
REPOS=()

die() { echo "[!] $*" >&2; exit 2; }
need_arg() { [ $# -gt 1 ] && [ -n "$2" ] && [[ $2 != -* ]] || die "option '$1' requires an argument"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --gnupghome) need_arg "$@"; GNUPGHOME_DIR="$2"; shift ;;
        --key) need_arg "$@"; KEY="$2"; shift ;;
        --repo) need_arg "$@"; REPOS+=("$2"); shift ;;
        --export-key) need_arg "$@"; EXPORT="$2"; shift ;;
        -h|--help) sed -n '2,24p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option '$1'" ;;
    esac
    shift
done

# The passphrase leaves the environment before any child starts: no gpg, python or rsync inherits it. The copy is
# declared not exported - a caller that had exported a variable of this name would otherwise hand it on.
declare +x REPO_PASS="${OPSBOOK_REPO_SIGN_PASS:-}"
unset OPSBOOK_REPO_SIGN_PASS

command -v gpg >/dev/null 2>&1 || die "gpg is not on PATH"
[ -n "$GNUPGHOME_DIR" ] || die "--gnupghome is required (the repository key's own GnuPG home)"
[ -d "$GNUPGHOME_DIR" ] || die "--gnupghome '$GNUPGHOME_DIR' is not a directory"
mode="$(stat -c '%a' "$GNUPGHOME_DIR")"
[ "$mode" = 700 ] || die "--gnupghome '$GNUPGHOME_DIR' has mode $mode, 700 needed"
[ "$(stat -c '%u' "$GNUPGHOME_DIR")" = "$(id -u)" ] || die "--gnupghome '$GNUPGHOME_DIR' is not this account's"
[[ "$KEY" =~ ^[0-9A-Fa-f]{40}$ ]] || die "--key takes the key's full fingerprint (40 hex digits)"
KEY="${KEY^^}"

gpg_q() { gpg --homedir "$GNUPGHOME_DIR" --batch --no-tty --quiet "$@"; }
gpg_pass() { gpg_q --pinentry-mode loopback --passphrase-fd 3 "$@" 3< <(printf '%s' "$REPO_PASS"); }

PUB=""
# gpg starts this home's agent at its first call, and the agent keeps a passphrase it was given (10 minutes by
# default): every daemon of this home is stopped when the script ends, however it ends, so nothing of this account
# signs with the key after it without the passphrase.
trap '[ -z "$PUB" ] || rm -f "$PUB"; gpgconf --homedir "$GNUPGHOME_DIR" --kill all >/dev/null 2>&1 || true' EXIT

# The fingerprint must be a primary key of this home, with its secret half present.
fprs="$(gpg_q --with-colons --list-secret-keys "$KEY" 2>/dev/null | awk -F: '$1 == "sec" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }')"
[ "$fprs" = "$KEY" ] || die "no secret primary key $KEY in $GNUPGHOME_DIR"

if [ -n "$EXPORT" ]; then
    [ ! -e "$EXPORT" ] || die "--export-key: '$EXPORT' exists"
    gpg_q --export "$KEY" > "$EXPORT"
    [ -s "$EXPORT" ] || die "--export-key: nothing exported"
    echo "public key $KEY -> $EXPORT ($(sha256sum "$EXPORT" | cut -d' ' -f1))"
    exit 0
fi

[ "${#REPOS[@]}" -gt 0 ] || die "--repo is required (one or more)"
built_field() { sed -n "s/^$2: //p" "$1" | head -n 1; }
for repo in "${REPOS[@]}"; do
    [ -f "$repo/dists/stable/Release" ] || die "--repo '$repo': no dists/stable/Release (opsbook-repo.py build first)"
    built="$(cd "$repo/.." && pwd)/REPO-BUILT"
    [ -f "$built" ] && [ ! -L "$built" ] || die "--repo '$repo': no REPO-BUILT beside it - only a repository opsbook-build.sh built here, with every check passed, is signed"
    [ "$(built_field "$built" checks)" = passed ] || die "--repo '$repo': REPO-BUILT does not say 'checks: passed'"
    [ "$(built_field "$built" fork_dirty)" = no ] || die "--repo '$repo': REPO-BUILT does not say 'fork_dirty: no' - a build from a changed tree is not signed (commit, then build again)"
    [ "$(built_field "$built" built_on)" = "$(hostname)" ] || die "--repo '$repo': built on '$(built_field "$built" built_on)', this is '$(hostname)' - output of another machine or of the workflow is never signed"
    [ "$(built_field "$built" release_sha256)" = "$(sha256sum "$repo/dists/stable/Release" | cut -d' ' -f1)" ] \
        || die "--repo '$repo': its Release is not the one REPO-BUILT names (changed after the build)"
    # Valid-Until: a Release with fewer than 60 days left is not signed, so a re-sign always re-dates first
    python3 "$HERE/opsbook-repo.py" verify --repo "$repo" --min-valid-days "$MIN_VALID_DAYS" >/dev/null \
        || die "--repo '$repo' does not verify unsigned, or its Valid-Until is under $MIN_VALID_DAYS days off (opsbook-repo.py verify --repo '$repo' --min-valid-days $MIN_VALID_DAYS; redate re-dates it)"
done

if [ -z "$REPO_PASS" ]; then
    for repo in "${REPOS[@]}"; do echo "would sign: $repo/dists/stable/Release with $KEY"; done
    echo "OPSBOOK_REPO_SIGN_PASS is not set: nothing signed"
    exit 0
fi

PUB="$(mktemp)"
gpg_q --export "$KEY" > "$PUB"

for repo in "${REPOS[@]}"; do
    d="$repo/dists/stable"
    rm -f "$d/InRelease" "$d/Release.gpg"
    # The passphrase goes in on a descriptor of its own, never on the command line.
    gpg_pass --local-user "$KEY!" --digest-algo SHA512 --clearsign --output "$d/InRelease" "$d/Release"
    gpg_pass --local-user "$KEY!" --digest-algo SHA512 --armor --detach-sign --output "$d/Release.gpg" "$d/Release"
    chmod 0644 "$d/InRelease" "$d/Release.gpg"
    # What was signed is still the built Release: the check before the signing and the two gpg calls are apart in time.
    [ "$(built_field "$(cd "$repo/.." && pwd)/REPO-BUILT" release_sha256)" = "$(sha256sum "$d/Release" | cut -d' ' -f1)" ] \
        || { rm -f "$d/InRelease" "$d/Release.gpg"; die "--repo '$repo': its Release changed while it was signed - the signatures are removed, nothing of it is to be published"; }
    (cd "$repo" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | xargs -d '\n' sha256sum > SHA256SUMS)
    python3 "$HERE/opsbook-repo.py" verify --repo "$repo" --keyring "$PUB"
    echo "signed: $repo ($KEY)"
done

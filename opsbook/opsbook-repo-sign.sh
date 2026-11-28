#!/usr/bin/env bash
# opsbook-repo-sign.sh - sign a profile repository built by opsbook-repo.py: dists/stable/InRelease (clear-signed)
# and dists/stable/Release.gpg (detached), then SHA256SUMS again and a verify with the key's public half.
#
# Only a repository with a record of this machine is signed (the operator's Q1, 2026-11-28: both until one attested
# cycle has passed on a phone profile, then REPO-VERIFIED alone). Beside each --repo DIR:
#  - DIR/../REPO-VERIFIED, written by opsbook-repo-verify.sh after it checked the build workflow's run on GitHub (by
#    run id: our workflow, our main, our repository, success), that the run's commit is on the hub's main, the
#    artifact's build provenance attestation, the repository inside and the build's inputs - naming this host, the
#    repository, the run, its commit and the Release's sha256; or, when there is none,
#  - DIR/../REPO-BUILT, written by opsbook-build.sh after this machine's own build and every read-back check passed -
#    naming this host, checks passed, a clean tree (fork_dirty: no) and the Release's sha256.
# A REPO-VERIFIED that is there is the one read, never passed over for a REPO-BUILT beside it. Without a record, with
# another host's name, a failed check or another Release, nothing is signed. The record is a guard
# against signing the wrong folder, not a proof against someone who can write here.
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
GH_REPO_PIN="bitthief/termux-generator"   # the same line as in opsbook-repo-verify.sh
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
        -h|--help) sed -n '2,25p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
rec_field() { sed -n "s/^$2: //p" "$1" | head -n 1; }
# REPO-VERIFIED when it is there at all (a link or a broken one is refused below, never skipped), else REPO-BUILT
record_of() { local d; d="$(cd "$1/.." && pwd)"; if [ -e "$d/REPO-VERIFIED" ] || [ -L "$d/REPO-VERIFIED" ]; then echo "$d/REPO-VERIFIED"; else echo "$d/REPO-BUILT"; fi; }
for repo in "${REPOS[@]}"; do
    [ -f "$repo/dists/stable/Release" ] || die "--repo '$repo': no dists/stable/Release (opsbook-repo.py build first)"
    rec="$(record_of "$repo")"; kind="$(basename "$rec")"
    [ -e "$rec" ] || [ -L "$rec" ] || die "--repo '$repo': no REPO-VERIFIED or REPO-BUILT beside it - only a repository this machine verified (opsbook-repo-verify.sh) or built (opsbook-build.sh) is signed"
    [ -f "$rec" ] && [ ! -L "$rec" ] || die "--repo '$repo': $kind is not a regular file"
    [ "$(rec_field "$rec" checks)" = passed ] || die "--repo '$repo': $kind does not say 'checks: passed'"
    if [ "$kind" = REPO-VERIFIED ]; then
        [ "$(rec_field "$rec" verified_on)" = "$(hostname)" ] || die "--repo '$repo': verified on '$(rec_field "$rec" verified_on)', this is '$(hostname)' - another machine's record is never signed"
        [ "$(rec_field "$rec" gh_repo)" = "$GH_REPO_PIN" ] || die "--repo '$repo': REPO-VERIFIED names repository '$(rec_field "$rec" gh_repo)', not $GH_REPO_PIN"
        [[ "$(rec_field "$rec" run_id)" =~ ^[0-9]+$ ]] && [[ "$(rec_field "$rec" head_sha)" =~ ^[0-9a-f]{40}$ ]] \
            || die "--repo '$repo': REPO-VERIFIED names no run id and commit"
    else
        [ "$(rec_field "$rec" fork_dirty)" = no ] || die "--repo '$repo': REPO-BUILT does not say 'fork_dirty: no' - a build from a changed tree is not signed (commit, then build again)"
        [ "$(rec_field "$rec" built_on)" = "$(hostname)" ] || die "--repo '$repo': built on '$(rec_field "$rec" built_on)', this is '$(hostname)' - output of another machine or of the workflow is never signed as a local build"
    fi
    [ "$(rec_field "$rec" release_sha256)" = "$(sha256sum "$repo/dists/stable/Release" | cut -d' ' -f1)" ] \
        || die "--repo '$repo': its Release is not the one $kind names (changed after the check)"
    # Valid-Until: a Release with fewer than 60 days left is not signed, so a re-sign always re-dates first
    python3 -I "$HERE/opsbook-repo.py" verify --repo "$repo" --min-valid-days "$MIN_VALID_DAYS" >/dev/null \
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
    # What was signed is still the verified Release: the check before the signing and the two gpg calls are apart in time.
    [ "$(rec_field "$(record_of "$repo")" release_sha256)" = "$(sha256sum "$d/Release" | cut -d' ' -f1)" ] \
        || { rm -f "$d/InRelease" "$d/Release.gpg"; die "--repo '$repo': its Release changed while it was signed - the signatures are removed, nothing of it is to be published"; }
    (cd "$repo" && find . -type f ! -name SHA256SUMS | sed 's|^\./||' | LC_ALL=C sort | xargs -d '\n' sha256sum > SHA256SUMS)
    python3 -I "$HERE/opsbook-repo.py" verify --repo "$repo" --keyring "$PUB"
    echo "signed: $repo ($KEY, on its $(basename "$(record_of "$repo")"))"
done

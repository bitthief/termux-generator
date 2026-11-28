#!/usr/bin/env bash
# opsbook-repo-keygen.sh - make the profile repositories' signing key, once: an ed25519 sign-only primary key with no
# expiry (the public half is baked into each bootstrap; a new key means a reinstall of both profiles) in a GnuPG home
# of its own, created 0700 here. The passphrase comes in OPSBOOK_REPO_SIGN_PASS (set for this one command from a
# password manager, never printed, never on a command line or in a file):
#
#   OPSBOOK_REPO_SIGN_PASS=... opsbook/opsbook-repo-keygen.sh --gnupghome DIR [--uid 'TEXT']
#
# It refuses a home that already holds a secret key. It prints the fingerprint (what opsbook-repo-sign.sh --key takes);
# the public half is exported with opsbook-repo-sign.sh --export-key. Back the home up like any secret: without it the
# repositories cannot be signed again and both profiles need a new bootstrap.
set -euo pipefail

GNUPGHOME_DIR=""
KEY_UID="opsbook profile repositories (termux.island, termux.knox)"

die() { echo "[!] $*" >&2; exit 2; }
need_arg() { [ $# -gt 1 ] && [ -n "$2" ] && [[ $2 != -* ]] || die "option '$1' requires an argument"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --gnupghome) need_arg "$@"; GNUPGHOME_DIR="$2"; shift ;;
        --uid) need_arg "$@"; KEY_UID="$2"; shift ;;
        -h|--help) sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option '$1'" ;;
    esac
    shift
done

# The passphrase leaves the environment before any child starts.
declare +x REPO_PASS="${OPSBOOK_REPO_SIGN_PASS:-}"  # never exported, whatever the caller exported under this name
unset OPSBOOK_REPO_SIGN_PASS

command -v gpg >/dev/null 2>&1 || die "gpg is not on PATH"
[ -n "$GNUPGHOME_DIR" ] || die "--gnupghome is required"
[[ "$KEY_UID" =~ ^[A-Za-z0-9\ .,@()_-]{5,120}$ ]] || die "--uid: letters, digits, spaces and . , @ ( ) _ - only, 5 to 120 characters"
[ -n "$REPO_PASS" ] || die "OPSBOOK_REPO_SIGN_PASS is not set (the passphrase, from the environment only)"
[ "${#REPO_PASS}" -ge 20 ] || die "the passphrase is shorter than 20 characters"

if [ -e "$GNUPGHOME_DIR" ]; then
    [ -d "$GNUPGHOME_DIR" ] || die "--gnupghome '$GNUPGHOME_DIR' is not a directory"
    [ "$(stat -c '%u' "$GNUPGHOME_DIR")" = "$(id -u)" ] || die "--gnupghome '$GNUPGHOME_DIR' is not this account's"
    [ "$(stat -c '%a' "$GNUPGHOME_DIR")" = 700 ] || die "--gnupghome '$GNUPGHOME_DIR' is not mode 700"
else
    (umask 077 && mkdir -p "$GNUPGHOME_DIR")
fi

gpg_q() { gpg --homedir "$GNUPGHOME_DIR" --batch --no-tty --quiet "$@"; }
trap 'gpgconf --homedir "$GNUPGHOME_DIR" --kill all >/dev/null 2>&1 || true' EXIT

have="$(gpg_q --with-colons --list-secret-keys 2>/dev/null | grep -c '^sec:' || true)"
[ "$have" = 0 ] || die "'$GNUPGHOME_DIR' already holds $have secret key(s): nothing made"

gpg_q --pinentry-mode loopback --passphrase-fd 3 --quick-generate-key "$KEY_UID" ed25519 sign never \
    3< <(printf '%s' "$REPO_PASS")

fpr="$(gpg_q --with-colons --list-secret-keys | awk -F: '$1 == "sec" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }')"
[[ "$fpr" =~ ^[0-9A-F]{40}$ ]] || die "the key was not made (no single fingerprint in '$GNUPGHOME_DIR')"
echo "repository key made: $fpr"
echo "home: $GNUPGHOME_DIR (back it up as a secret)"

#!/usr/bin/env bash
# opsbook-sign.sh - re-sign the APKs of one opsbook-build.sh run with your own release keystore.
#
# The keystore password comes only from the environment variable TERMUX_SIGN_PASS (both the store and the key
# password), never from an argument: set it for this one command from your password manager, never in a shell
# history or a file:
#
#   TERMUX_SIGN_PASS=... opsbook/opsbook-sign.sh --keystore <file> --in <the build's out dir>
#
# Without --keystore it lists what it would sign and changes nothing. The app and the Boot plugin share one
# Linux user (sharedUserId), so every APK of a profile must end up with the same certificate: the script
# checks that the signed APKs carry one certificate digest, and writes SIGNED-SHA256SUMS next to SHA256SUMS.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KEYSTORE=""
ALIAS=""
IN=""

usage() {
    cat <<'EOF'
Usage: opsbook/opsbook-sign.sh --in DIR [--keystore FILE [--alias NAME]]

  --in DIR          an opsbook-build.sh output directory (its */*-debugsigned.apk are signed)
  --keystore FILE   the release keystore (mode 0600, outside this repo); without it: list only
  --alias NAME      the key alias (default: the keystore's only alias, as apksigner picks it)
  -h, --help        this text

The password is read from the environment variable TERMUX_SIGN_PASS only.
EOF
}

die() { echo "[!] $*" >&2; exit 2; }
need_arg() { if [ $# -lt 2 ] || [ -z "$2" ] || [[ $2 == -* ]]; then die "option '$1' requires an argument"; fi; }

while [ $# -gt 0 ]; do
    case "$1" in
        --in) need_arg "$@"; IN="$2"; shift ;;
        --keystore) need_arg "$@"; KEYSTORE="$2"; shift ;;
        --alias) need_arg "$@"; ALIAS="$2"; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown option '$1'" ;;
    esac
    shift
done

[ -n "$IN" ] || { usage >&2; die "--in is required"; }
[ -d "$IN" ] || die "--in '$IN' is not a directory"
IN="$(cd "$IN" && pwd)"
[ -z "$ALIAS" ] || [[ "$ALIAS" =~ ^[A-Za-z0-9._-]+$ ]] || die "--alias: letters, digits and ._- only"

mapfile -t APKS < <(find "$IN" -mindepth 2 -maxdepth 2 -name '*-debugsigned.apk' -type f | sort)
[ "${#APKS[@]}" -gt 0 ] || die "no */*-debugsigned.apk under $IN"

if [ -z "$KEYSTORE" ]; then
    echo "no --keystore: nothing signed. It would sign:"
    for apk in "${APKS[@]}"; do echo "  ${apk#"$IN"/} -> ${apk#"$IN"/}" | sed 's/-debugsigned\.apk$/-signed.apk/'; done
    exit 0
fi

[ -n "${TERMUX_SIGN_PASS:-}" ] || die "TERMUX_SIGN_PASS is not set (the keystore password, from the environment only)"
[ -f "$KEYSTORE" ] || die "--keystore '$KEYSTORE' is not a file"
KEYSTORE="$(cd "$(dirname "$KEYSTORE")" && pwd)/$(basename "$KEYSTORE")"
case "$KEYSTORE/" in "$REPO"/*) die "the keystore must live outside this repo ($REPO)" ;; esac
case "$KEYSTORE/" in "$IN"/*) die "the keystore must live outside the build's output" ;; esac
mode="$(stat -c '%a' "$KEYSTORE" 2>/dev/null || true)"
[ "$mode" = 600 ] || [ "$mode" = 400 ] || die "the keystore's mode is ${mode:-unknown}; 0600 (or 0400) needed"
[ "$(stat -c '%u' "$KEYSTORE")" = "$(id -u)" ] || die "the keystore is not owned by this account"

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
newest_tool() { # newest_tool <name>: from the SDK's build-tools, else PATH
    local t=""
    if [ -n "$SDK" ] && [ -d "$SDK/build-tools" ]; then
        t="$(find "$SDK/build-tools" -mindepth 2 -maxdepth 2 -name "$1" -type f 2>/dev/null | sort -V | tail -n 1)"
    fi
    if [ -z "$t" ]; then t="$(command -v "$1" 2>/dev/null || true)"; fi
    echo "$t"
}
APKSIGNER="$(newest_tool apksigner)"
ZIPALIGN="$(newest_tool zipalign)"
[ -n "$APKSIGNER" ] || die "apksigner not found (the SDK's build-tools)"
[ -n "$ZIPALIGN" ] || die "zipalign not found (the SDK's build-tools)"

ALIAS_ARGS=()
[ -z "$ALIAS" ] || ALIAS_ARGS=(--ks-key-alias "$ALIAS")

declare -A CERT_OF=()
for apk in "${APKS[@]}"; do
    out="${apk%-debugsigned.apk}-signed.apk"
    [ ! -e "$out" ] || die "${out#"$IN"/} exists already - nothing overwritten"
    tmp="$out.aligned.tmp"
    rm -f "$tmp"
    if "$ZIPALIGN" -c -p 4 "$apk" >/dev/null 2>&1; then cp "$apk" "$tmp"; else "$ZIPALIGN" -p 4 "$apk" "$tmp"; fi
    "$APKSIGNER" sign --ks "$KEYSTORE" "${ALIAS_ARGS[@]}" --ks-pass env:TERMUX_SIGN_PASS \
        --key-pass env:TERMUX_SIGN_PASS --out "$out" "$tmp"
    rm -f "$tmp" "$out.idsig"
    "$APKSIGNER" verify "$out" >/dev/null || die "${out#"$IN"/}: apksigner verify failed"
    digest="$("$APKSIGNER" verify --print-certs "$out" | sed -nE 's/^Signer #1 certificate SHA-256 digest: ([0-9a-f]+)$/\1/p' | head -n 1)"
    [ -n "$digest" ] || die "${out#"$IN"/}: no certificate digest"
    CERT_OF["${out#"$IN"/}"]="$digest"
    echo "signed ${out#"$IN"/} (certificate sha256 $digest)"
done

mapfile -t DIGESTS < <(printf '%s\n' "${CERT_OF[@]}" | sort -u)
[ "${#DIGESTS[@]}" -eq 1 ] || die "the signed APKs carry ${#DIGESTS[@]} certificates; one is needed (sharedUserId)"
(cd "$IN" && find . -name '*-signed.apk' -type f | sort | xargs -r sha256sum > SIGNED-SHA256SUMS)
{
    echo "signed_utc: $(date -u +%Y%m%dT%H%M%SZ)"
    echo "signing_cert_sha256: ${DIGESTS[0]}"
} >> "$IN/BUILDINFO"
echo "every APK signed with certificate sha256 ${DIGESTS[0]}; SIGNED-SHA256SUMS written"

#!/usr/bin/env bash
# opsbook-repo-publish.sh - copy one SIGNED profile repository to where it is served, by rsync over ssh.
#
#   opsbook/opsbook-repo-publish.sh --repo DIR --keyring FILE --dest HOST:/path/<package name> [--apply]
#
# It verifies the repository with the key's public half first (opsbook-repo.py verify --keyring: an unsigned or
# changed repository is refused), requires the destination's last segment to be the repository's own instance name
# (the Label of its Release: a profile's packages never land under the other profile's path), and without --apply
# only lists what rsync would send. Order on the wire: the pool first, the indexes after, so a client never sees an
# index that names a package that is not there yet; files no longer in the repository are deleted last, except
# repo-key.gpg, index.html and robots.txt at the destination's top - everything else there is the repository's.
#
# Publishing changes what the phone's profiles install: --apply is a deliberate step of its own.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR=""; KEYRING=""; DEST=""; APPLY=""

die() { echo "[!] $*" >&2; exit 2; }
need_arg() { [ $# -gt 1 ] && [ -n "$2" ] && [[ $2 != -* ]] || die "option '$1' requires an argument"; }

while [ $# -gt 0 ]; do
    case "$1" in
        --repo) need_arg "$@"; REPO_DIR="$2"; shift ;;
        --keyring) need_arg "$@"; KEYRING="$2"; shift ;;
        --dest) need_arg "$@"; DEST="$2"; shift ;;
        --apply) APPLY=1 ;;
        -h|--help) sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option '$1'" ;;
    esac
    shift
done

command -v rsync >/dev/null 2>&1 || die "rsync is not on PATH"
[ -n "$REPO_DIR" ] && [ -n "$KEYRING" ] && [ -n "$DEST" ] || die "--repo, --keyring and --dest are required"
[ -f "$REPO_DIR/dists/stable/InRelease" ] || die "--repo '$REPO_DIR' is not signed (no dists/stable/InRelease; opsbook-repo-sign.sh)"
[ -f "$KEYRING" ] || die "--keyring '$KEYRING' is not a file"
[[ "$DEST" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*:/[A-Za-z0-9._/-]+$ ]] || die "--dest takes HOST:/absolute/path (an ssh config host name that starts with a letter or digit; letters, digits and ._-/)"
[[ "$DEST" != */ ]] && [[ "$DEST" != *..* ]] || die "--dest must not end in a slash or hold '..'"

python3 "$HERE/opsbook-repo.py" verify --repo "$REPO_DIR" --keyring "$KEYRING" >/dev/null \
    || die "--repo '$REPO_DIR' does not verify with '$KEYRING' (opsbook-repo.py verify --repo ... --keyring ...)"

instance="$(sed -n 's/^Label: opsbook //p' "$REPO_DIR/dists/stable/Release" | head -n 1)"
[ -n "$instance" ] || die "the Release names no Label"
[ "${DEST##*/}" = "$instance" ] || die "--dest ends in '${DEST##*/}', the repository is '$instance'"

mode=(--dry-run)
if [ -n "$APPLY" ]; then mode=(); else echo "dry run (add --apply to send):"; fi
common=(--recursive --times --checksum --itemize-changes '--chmod=D755,F644' --no-owner --no-group)

rsync "${mode[@]}" "${common[@]}" "$REPO_DIR/pool" "$DEST/"
rsync "${mode[@]}" "${common[@]}" --delay-updates "$REPO_DIR/dists" "$REPO_DIR/SHA256SUMS" "$DEST/"
# The last pass only deletes what the repository no longer holds. Three names a served folder may carry beside the
# repository are never deleted (the site's own index page and robots file, a copy of the public key).
rsync "${mode[@]}" "${common[@]}" --delete --existing --ignore-existing \
    --filter='P /repo-key.gpg' --filter='P /index.html' --filter='P /robots.txt' "$REPO_DIR/" "$DEST/"
if [ -n "$APPLY" ]; then echo "published: $instance -> $DEST"; else echo "nothing sent"; fi

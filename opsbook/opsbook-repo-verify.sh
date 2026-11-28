#!/usr/bin/env bash
# opsbook-repo-verify.sh - take one profile's repository from a run of the build workflow on GitHub and check it
# before anything signs it; on success write REPO-VERIFIED beside it, the record opsbook-repo-sign.sh asks for.
#
#   kpxc-run --env GH_TOKEN ... opsbook/opsbook-repo-verify.sh --run-id ID --profile island|knox --out DIR \
#       [--gh-repo bitthief/termux-generator] [--config FILE] [--clone DIR]
#
# Pinned in this file: the GitHub repository (GH_REPO_PIN, the same line in opsbook-repo-sign.sh - the repository is
# public, and a fork running the same workflow at a commit of our main would pass every other check under its own
# name) and the hub (HUB_URL - the commit must be on OUR main, whatever the clone's remotes say).
#
# The checks, each one a refusal with its reason (nothing is signed by this script):
#  1. The run, read from GitHub's API by its id (not from the artifact): its workflow file is
#     .github/workflows/opsbook-build.yml, its event schedule, workflow_dispatch or push, its branch main, its
#     repository the pinned one (never a fork), status completed with conclusion success.
#  2. The run's commit is an ancestor of the hub's main, fetched from HUB_URL into a ref of its own - a commit that
#     exists only on GitHub is refused. The run's age is shown (commits behind the hub's main): an older successful
#     run verifies too - signing it is a downgrade the signer sees, not one this script refuses.
#  3. The artifact opsbook-<profile>-repo, downloaded by run id, is exactly one file, repo.tar, and
#     `gh attestation verify` passes for it with the build workflow as signer, refs/heads/main as source ref, the
#     run's commit as source digest and self-hosted runners denied.
#  4. repo.tar holds only regular files and folders: BUILDINFO and repo/ (no link, no absolute or .. path); the
#     unpacked repository verifies (opsbook-repo.py verify: Release -> indexes -> every pool file by hash, nothing
#     unindexed in the pool, SHA256SUMS over every file), its Codename and Label are the profile's, every name of
#     packages.list AT THE RUN'S COMMIT is in its index.
#  5. The build's inputs are this machine's - the ones a repository variable or a dispatch input could change without
#     a commit: BUILDINFO's fork_commit is the run's commit and its termux_packages_commit the pin committed at that
#     commit (opsbook/termux-packages.pin); and read from the debs themselves (opsbook-repo.py inputs) the key-only
#     sshd's authorized keys, Port, ListenAddress and user, apt's sources.list and termux-keyring's key equal this
#     machine's opsbook/local.conf (the same keys opsbook-build.sh reads), its AUTHORIZED_KEY file and its REPO_KEY
#     (default opsbook/repo-key.gpg of the clone).
#  6. REPO-VERIFIED (the run id, the commit, the workflow, repo.tar's and the Release's sha256, this host, the date)
#     is written beside DIR/repo; the sign script re-reads the Release's hash before and after it signs.
#
# What this gives: a signature over what the workflow at a commit of our main built on GitHub's runner, with this
# machine's key, port, user and repository in it. What it does not: a proof about the runner image, the pinned
# actions or the builder image, which are trusted as GitHub and Termux ship them; nothing about the apps artifact
# (APKs and bootstrap zips are re-signed by opsbook-sign.sh on their own path); and no refusal of an older run.
# gh reads with any token on a public repository: GH_TOKEN for this one command (kpxc-run), nothing stored.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKFLOW=".github/workflows/opsbook-build.yml"
GH_REPO_PIN="bitthief/termux-generator"
HUB_URL="ssh://opsbook/code/termux-generator.git"
GH_REPO="$GH_REPO_PIN"; RUN_ID=""; PROFILE=""; OUT=""; CONFIG=""; CLONE="$(cd "$HERE/.." && pwd)"
# every gh call goes to github.com, whatever this account's gh configuration or environment names
export GH_HOST=github.com
unset GH_ENTERPRISE_TOKEN GITHUB_ENTERPRISE_TOKEN

die() { echo "[!] $*" >&2; exit 2; }
need_arg() { [ $# -gt 1 ] && [ -n "$2" ] && [[ $2 != -* ]] || die "option '$1' requires an argument"; }
while [ $# -gt 0 ]; do
    case "$1" in
        --gh-repo) need_arg "$@"; GH_REPO="$2"; shift ;;
        --run-id) need_arg "$@"; RUN_ID="$2"; shift ;;
        --profile) need_arg "$@"; PROFILE="$2"; shift ;;
        --out) need_arg "$@"; OUT="$2"; shift ;;
        --config) need_arg "$@"; CONFIG="$2"; shift ;;
        --clone) need_arg "$@"; CLONE="$2"; shift ;;
        -h|--help) sed -n '2,41p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option '$1'" ;;
    esac
    shift
done

[ "$GH_REPO" = "$GH_REPO_PIN" ] || die "--gh-repo '$GH_REPO': only $GH_REPO_PIN is verified (a fork's run is never signed)"
[[ "$RUN_ID" =~ ^[0-9]{1,20}$ ]] || die "--run-id takes the run's number"
case "$PROFILE" in island|knox) ;; *) die "--profile takes island or knox" ;; esac
[ -n "$OUT" ] || die "--out is required"
if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then die "--out '$OUT' exists and is not empty"; fi
for tool in gh git tar python3 sha256sum; do command -v "$tool" >/dev/null 2>&1 || die "$tool is not on PATH"; done

# --- this machine's choices: opsbook/local.conf read as data, as opsbook-build.sh reads it (whitelisted keys, a key
# set twice refused, nothing sourced)
[ -n "$CONFIG" ] || CONFIG="$CLONE/opsbook/local.conf"
[ -f "$CONFIG" ] || die "no $CONFIG: this machine's key, users, ports and repository are compared with it"
AUTHORIZED_KEY=""; REPO_KEY=""; ISLAND_NAME="termux.island"; KNOX_NAME="termux.knox"; ISLAND_USER=""; KNOX_USER=""
ISLAND_PORT=""; KNOX_PORT=""; LISTEN="127.0.0.1"; REPO_URL_BASE=""
seen=" "; n=0
while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1)); line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
    [[ "$line" =~ ^([A-Z_]+)=([A-Za-z0-9._/:~@+-]*)[[:space:]]*(#.*)?$ ]] || die "$CONFIG:$n: not a KEY=value line"
    key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
    [[ "$seen" != *" $key "* ]] || die "$CONFIG:$n: $key is set twice"
    seen+="$key "
    case "$key" in
        AUTHORIZED_KEY|REPO_KEY)
            # shellcheck disable=SC2088  # the literal ~/ of the file, expanded here on purpose
            if [[ "$val" == "~/"* ]]; then val="$HOME/${val#"~/"}"; fi ;;
        ISLAND_NAME|KNOX_NAME|ISLAND_USER|KNOX_USER|ISLAND_PORT|KNOX_PORT|LISTEN|REPO_URL_BASE) ;;
        *) die "$CONFIG:$n: unknown key '$key'" ;;
    esac
    printf -v "$key" '%s' "$val"
done < "$CONFIG"
[ -n "$REPO_KEY" ] || REPO_KEY="$CLONE/opsbook/repo-key.gpg"
if [ "$PROFILE" = island ]; then INSTANCE="$ISLAND_NAME"; P_USER="$ISLAND_USER"; P_PORT="$ISLAND_PORT"
else INSTANCE="$KNOX_NAME"; P_USER="$KNOX_USER"; P_PORT="$KNOX_PORT"; fi
[[ "$INSTANCE" =~ ^[a-z][a-z0-9]*(\.[a-z][a-z0-9]*)+$ ]] || die "$CONFIG: the $PROFILE instance name '$INSTANCE' is not a package name"
[[ "$P_USER" =~ ^[0-9]+$ ]] && [[ "$P_PORT" =~ ^[0-9]+$ ]] || die "$CONFIG: the $PROFILE user and port are required"
[ -f "$AUTHORIZED_KEY" ] || die "$CONFIG: AUTHORIZED_KEY '$AUTHORIZED_KEY' is not a file"
[ -f "$REPO_KEY" ] || die "the repository key '$REPO_KEY' is not a file"
[[ "$REPO_URL_BASE" =~ ^https:// ]] || die "$CONFIG: REPO_URL_BASE is required (https://...)"
mkdir -p "$OUT"

# --- 1. the run, from the API
meta="$(gh api "repos/$GH_REPO/actions/runs/$RUN_ID" \
    --jq '[.path, .event, .head_branch, .head_repository.full_name, .status, .conclusion, .head_sha] | map(. // "-" | tostring) | join("|")')" \
    || die "run $RUN_ID: the API did not answer (GH_TOKEN set? gh api repos/$GH_REPO/actions/runs/$RUN_ID)"
# '|' as the separator: a tab is IFS whitespace and an empty field would shift the rest; a missing value reads '-'
IFS='|' read -r r_path r_event r_branch r_repo r_status r_concl r_sha <<< "$meta"
[ "$r_path" = "$WORKFLOW" ] || die "run $RUN_ID: workflow '$r_path', not $WORKFLOW"
case "$r_event" in schedule|workflow_dispatch|push) ;; *) die "run $RUN_ID: event '$r_event' - only schedule, workflow_dispatch and push" ;; esac
[ "$r_branch" = main ] || die "run $RUN_ID: branch '$r_branch', not main"
[ "$r_repo" = "$GH_REPO" ] || die "run $RUN_ID: built from '$r_repo', not $GH_REPO itself"
[ "$r_status" = completed ] || die "run $RUN_ID: status '$r_status', not completed"
[ "$r_concl" = success ] || die "run $RUN_ID: conclusion '$r_concl', not success"
[[ "$r_sha" =~ ^[0-9a-f]{40}$ ]] || die "run $RUN_ID: no commit id in the API's answer"
echo "  [PASS] run $RUN_ID: $WORKFLOW, $r_event on main of $GH_REPO, success, commit $r_sha"

# --- 2. the commit is on the hub's main
hub_ref="refs/opsbook-verify/hub-main"
git -C "$CLONE" fetch -q --no-tags "$HUB_URL" "+refs/heads/main:$hub_ref" || die "git fetch $HUB_URL main failed in $CLONE"
git -C "$CLONE" merge-base --is-ancestor "$r_sha" "$hub_ref" 2>/dev/null \
    || die "commit $r_sha is not on the hub's main ($HUB_URL) - a commit only on GitHub is never signed"
behind="$(git -C "$CLONE" rev-list --count "$r_sha..$hub_ref")"
echo "  [PASS] commit $r_sha is on the hub's main ($behind commit(s) behind its tip)"

# --- 3. the artifact and its attestation
dl="$OUT/download"
mkdir "$dl"
gh run download "$RUN_ID" -R "$GH_REPO" -n "opsbook-$PROFILE-repo" -D "$dl" >/dev/null || die "artifact opsbook-$PROFILE-repo of run $RUN_ID: download failed"
got="$(find "$dl" -mindepth 1 -printf '%P %y\n' | LC_ALL=C sort)"
[ "$got" = "repo.tar f" ] || die "artifact opsbook-$PROFILE-repo: expected the one regular file repo.tar, found: $(echo "$got" | tr '\n' ';')"
tar_sha="$(sha256sum "$dl/repo.tar" | cut -d' ' -f1)"
# the answer is kept beside the record for whoever reads it later; the exit code is what decides
gh attestation verify "$dl/repo.tar" -R "$GH_REPO" --signer-workflow "$GH_REPO/$WORKFLOW" --source-ref refs/heads/main \
    --source-digest "$r_sha" --deny-self-hosted-runners --format json > "$OUT/attestation.json" \
    || die "repo.tar ($tar_sha): gh attestation verify failed - not attested by $WORKFLOW at $r_sha on main"
echo "  [PASS] repo.tar $tar_sha attested by $WORKFLOW at $r_sha"

# --- 4. the repository inside (the listings into files first: a pipe into grep -q can end in SIGPIPE under pipefail)
tar -tvf "$dl/repo.tar" > "$OUT/tar-long.txt" || die "repo.tar: not a tar archive"
tar -tf "$dl/repo.tar" > "$OUT/tar-names.txt" || die "repo.tar: not a tar archive"
bad_entry="$(awk '{ t = substr($1, 1, 1); if (t != "-" && t != "d") { print; exit } }' "$OUT/tar-long.txt")"
[ -z "$bad_entry" ] || die "repo.tar: an entry that is neither a file nor a folder: $bad_entry"
bad_name="$(grep -v -E '^(BUILDINFO|repo(/[A-Za-z0-9._+~:-]+)*/?)$' "$OUT/tar-names.txt" | head -n 1 || true)"
[ -z "$bad_name" ] || die "repo.tar: a path other than BUILDINFO and repo/..., or an unexpected character: $bad_name"
if grep -q -E '(^|/)\.\.(/|$)' "$OUT/tar-names.txt"; then die "repo.tar: a .. path"; fi
[ "$(grep -c -x 'BUILDINFO' "$OUT/tar-names.txt")" = 1 ] || die "repo.tar: no BUILDINFO, or more than one"
tar -xf "$dl/repo.tar" -C "$OUT" --no-same-owner --no-same-permissions
python3 -I "$HERE/opsbook-repo.py" verify --repo "$OUT/repo" > "$OUT/verify.log" 2>&1 \
    || die "the repository does not verify (see $OUT/verify.log)"
rel="$OUT/repo/dists/stable/Release"
[ "$(sed -n 's/^Codename: //p' "$rel")" = "${INSTANCE##*.}" ] || die "Release: Codename is not '${INSTANCE##*.}'"
[ "$(sed -n 's/^Label: //p' "$rel")" = "opsbook $INSTANCE" ] || die "Release: Label is not 'opsbook $INSTANCE'"
idx="$OUT/repo/dists/stable/main/binary-aarch64/Packages"
list="$(git -C "$CLONE" show "$r_sha:opsbook/packages.list")" || die "packages.list at $r_sha: not readable"
missing=""
while IFS= read -r line; do
    line="${line%%#*}"; line="${line//[[:space:]]/}"
    [ -n "$line" ] || continue
    grep -qxF "Package: $line" "$idx" || missing+=" $line"
done <<< "$list"
[ -z "$missing" ] || die "packages.list at $r_sha names packages the repository lacks:$missing"
echo "  [PASS] the repository verifies: $(grep -c '^Package: ' "$idx") packages, every one of packages.list present, $INSTANCE"

# --- 5. the inputs
bi="$OUT/BUILDINFO"
[ "$(sed -n 's/^fork_commit: //p' "$bi")" = "$r_sha" ] || die "BUILDINFO: fork_commit is not the run's commit $r_sha"
pin="$(git -C "$CLONE" show "$r_sha:opsbook/termux-packages.pin" 2>/dev/null | tr -d '[:space:]')" || pin=""
[[ "$pin" =~ ^[0-9a-f]{40}$ ]] || die "no termux-packages pin committed at $r_sha (opsbook/termux-packages.pin): the build's pin cannot be checked"
[ "$(sed -n "s/^$PROFILE\.termux_packages_commit: //p" "$bi")" = "$pin" ] \
    || die "BUILDINFO: $PROFILE.termux_packages_commit is not the pin committed at $r_sha ($pin)"
python3 -I "$HERE/opsbook-repo.py" inputs --repo "$OUT/repo" --instance "$INSTANCE" --user "$P_USER" --port "$P_PORT" \
    --listen "$LISTEN" --authorized-key "$AUTHORIZED_KEY" --repo-url "$REPO_URL_BASE/$INSTANCE" --repo-key "$REPO_KEY" \
    > "$OUT/inputs.log" 2>&1 || die "the build's inputs are not this machine's (see $OUT/inputs.log)"
echo "  [PASS] the inputs are this machine's: the pin, the key, port $P_PORT, user $P_USER, $REPO_URL_BASE/$INSTANCE, the repository key"

# --- 6. the record
{
    echo "checks: passed"
    echo "verified_on: $(hostname)"
    echo "instance: $INSTANCE"
    echo "gh_repo: $GH_REPO"
    echo "run_id: $RUN_ID"
    echo "head_sha: $r_sha"
    echo "behind_hub_main: $behind"
    echo "workflow: $WORKFLOW"
    echo "repo_tar_sha256: $tar_sha"
    echo "date_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "release_sha256: $(sha256sum "$rel" | cut -d' ' -f1)"
} > "$OUT/REPO-VERIFIED"
echo "verified: $OUT/repo (REPO-VERIFIED beside it) - sign with opsbook-repo-sign.sh --repo $OUT/repo"

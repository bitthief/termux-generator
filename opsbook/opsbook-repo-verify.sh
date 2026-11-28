#!/usr/bin/env bash
# opsbook-repo-verify.sh - take one profile's repository from a run of the build workflow on GitHub and check it
# before anything signs it; on success write REPO-VERIFIED beside it, the record opsbook-repo-sign.sh asks for.
#
#   opsbook/opsbook-repo-verify.sh --run-id ID --profile island|knox --out DIR \
#       [--gh-repo bitthief/termux-generator] [--instance NAME] [--clone DIR] [--remote NAME]
#
# The repository is pinned in this file (GH_REPO_PIN, and the same line in opsbook-repo-sign.sh): the repository is
# public, and a fork running the same workflow at a commit of our main would pass every other check under its own
# name - --gh-repo is accepted only when it names the pin.
#
# The checks, each one a refusal with its reason (nothing is signed by this script):
#  1. The run, read from GitHub's API by its id (not from the artifact): its workflow file is
#     .github/workflows/opsbook-build.yml, its event schedule, workflow_dispatch or push, its branch main, its
#     repository the repository itself (never a fork), finished with conclusion success.
#  2. The run's commit is an ancestor of the main branch of this clone's remote (default origin: the hub) after a
#     fetch - a commit that exists only on GitHub is refused.
#  3. The artifact opsbook-<profile>-repo, downloaded by run id, is exactly one file, repo.tar, and
#     `gh attestation verify` passes for it with the build workflow as signer, refs/heads/main as source ref, the
#     run's commit as source digest and self-hosted runners denied.
#  4. repo.tar holds only regular files and folders under repo/ (no link, no absolute or .. path); the unpacked
#     repository verifies (opsbook-repo.py verify: Release -> indexes -> every pool file by hash, Origin, Label and
#     Codename agreeing), its Codename and Label are the profile's, and every name of packages.list AT THE RUN'S
#     COMMIT is in its index.
#  5. REPO-VERIFIED (the run id, the commit, the workflow, repo.tar's and the Release's sha256, this host, the date)
#     is written beside DIR/repo; the sign script re-reads the Release's hash before and after it signs.
#
# What this gives: a signature over what the workflow at a commit of our main built on GitHub's runner. What it does
# not: a proof about the runner image, the pinned actions or the builder image, which are trusted as GitHub and
# Termux ship them. gh must be logged in with read access to the repository's Actions and attestations.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKFLOW=".github/workflows/opsbook-build.yml"
GH_REPO_PIN="bitthief/termux-generator"
GH_REPO="$GH_REPO_PIN"; RUN_ID=""; PROFILE=""; OUT=""; INSTANCE=""; CLONE="$(cd "$HERE/.." && pwd)"; REMOTE="origin"

die() { echo "[!] $*" >&2; exit 2; }
need_arg() { [ $# -gt 1 ] && [ -n "$2" ] && [[ $2 != -* ]] || die "option '$1' requires an argument"; }
while [ $# -gt 0 ]; do
    case "$1" in
        --gh-repo) need_arg "$@"; GH_REPO="$2"; shift ;;
        --run-id) need_arg "$@"; RUN_ID="$2"; shift ;;
        --profile) need_arg "$@"; PROFILE="$2"; shift ;;
        --out) need_arg "$@"; OUT="$2"; shift ;;
        --instance) need_arg "$@"; INSTANCE="$2"; shift ;;
        --clone) need_arg "$@"; CLONE="$2"; shift ;;
        --remote) need_arg "$@"; REMOTE="$2"; shift ;;
        -h|--help) sed -n '2,31p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) die "unknown option '$1'" ;;
    esac
    shift
done

[ "$GH_REPO" = "$GH_REPO_PIN" ] || die "--gh-repo '$GH_REPO': only $GH_REPO_PIN is verified (a fork's run is never signed)"
[[ "$RUN_ID" =~ ^[0-9]{1,20}$ ]] || die "--run-id takes the run's number"
case "$PROFILE" in island|knox) ;; *) die "--profile takes island or knox" ;; esac
[ -n "$INSTANCE" ] || INSTANCE="termux.$PROFILE"
[[ "$INSTANCE" =~ ^[a-z][a-z0-9]*(\.[a-z][a-z0-9]*)+$ ]] && [ "${INSTANCE##*.}" = "$PROFILE" ] \
    || die "--instance '$INSTANCE' is not a package name whose last part is '$PROFILE'"
[[ "$REMOTE" =~ ^[A-Za-z0-9._-]+$ ]] || die "--remote takes a remote's name"
[ -n "$OUT" ] || die "--out is required"
if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then die "--out '$OUT' exists and is not empty"; fi
for tool in gh git tar python3 sha256sum; do command -v "$tool" >/dev/null 2>&1 || die "$tool is not on PATH"; done
mkdir -p "$OUT"

# --- 1. the run, from the API
meta="$(gh api "repos/$GH_REPO/actions/runs/$RUN_ID" \
    --jq '[.path, .event, .head_branch, .head_repository.full_name, .status, .conclusion, .head_sha] | map(. // "-" | tostring) | join("|")')" \
    || die "run $RUN_ID: the API did not answer (gh logged in, with Actions read on $GH_REPO?)"
# '|' as the separator: a tab is IFS whitespace and an empty field would shift the rest; a missing value reads '-'
IFS='|' read -r r_path r_event r_branch r_repo r_status r_concl r_sha <<< "$meta"
[ "$r_path" = "$WORKFLOW" ] || die "run $RUN_ID: workflow '$r_path', not $WORKFLOW"
case "$r_event" in schedule|workflow_dispatch|push) ;; *) die "run $RUN_ID: event '$r_event' - only schedule, workflow_dispatch and push" ;; esac
[ "$r_branch" = main ] || die "run $RUN_ID: branch '$r_branch', not main"
[ "$r_repo" = "$GH_REPO" ] || die "run $RUN_ID: built from '$r_repo', not $GH_REPO itself"
[ "$r_status" = completed ] && [ "$r_concl" = success ] || die "run $RUN_ID: $r_status/$r_concl, not completed/success"
[[ "$r_sha" =~ ^[0-9a-f]{40}$ ]] || die "run $RUN_ID: no commit id in the API's answer"
echo "  [PASS] run $RUN_ID: $WORKFLOW, $r_event on main of $GH_REPO, success, commit $r_sha"

# --- 2. the commit is on our main
git -C "$CLONE" fetch -q "$REMOTE" main || die "git fetch $REMOTE main failed in $CLONE"
git -C "$CLONE" merge-base --is-ancestor "$r_sha" "refs/remotes/$REMOTE/main" 2>/dev/null \
    || die "commit $r_sha is not on $REMOTE's main (a commit only on GitHub is never signed)"
echo "  [PASS] commit $r_sha is on $REMOTE/main"

# --- 3. the artifact and its attestation
dl="$OUT/download"
mkdir "$dl"
gh run download "$RUN_ID" -R "$GH_REPO" -n "opsbook-$PROFILE-repo" -D "$dl" >/dev/null || die "artifact opsbook-$PROFILE-repo of run $RUN_ID: download failed"
got="$(find "$dl" -mindepth 1 -printf '%P %y\n' | LC_ALL=C sort)"
[ "$got" = "repo.tar f" ] || die "artifact opsbook-$PROFILE-repo: expected the one regular file repo.tar, found: $(echo "$got" | tr '\n' ';')"
tar_sha="$(sha256sum "$dl/repo.tar" | cut -d' ' -f1)"
gh attestation verify "$dl/repo.tar" -R "$GH_REPO" --signer-workflow "$GH_REPO/$WORKFLOW" --source-ref refs/heads/main \
    --source-digest "$r_sha" --deny-self-hosted-runners --format json > "$OUT/attestation.json" \
    || die "repo.tar ($tar_sha): gh attestation verify failed - not attested by $WORKFLOW at $r_sha on main"
echo "  [PASS] repo.tar $tar_sha attested by $WORKFLOW at $r_sha"

# --- 4. the repository inside
bad_entry="$(tar -tvf "$dl/repo.tar" | awk '{ t = substr($1, 1, 1); if (t != "-" && t != "d") { print; exit } }')"
[ -z "$bad_entry" ] || die "repo.tar: an entry that is neither a file nor a folder: $bad_entry"
bad_name="$(tar -tf "$dl/repo.tar" | grep -v -E '^repo(/[A-Za-z0-9._+~:-]+)*/?$' | head -n 1 || true)"
[ -z "$bad_name" ] || die "repo.tar: a path outside repo/ or with an unexpected character: $bad_name"
if tar -tf "$dl/repo.tar" | grep -q -E '(^|/)\.\.(/|$)'; then die "repo.tar: a .. path"; fi
tar -xf "$dl/repo.tar" -C "$OUT" --no-same-owner --no-same-permissions
python3 -I "$HERE/opsbook-repo.py" verify --repo "$OUT/repo" > "$OUT/verify.log" 2>&1 \
    || die "the repository does not verify (see $OUT/verify.log)"
rel="$OUT/repo/dists/stable/Release"
[ "$(sed -n 's/^Codename: //p' "$rel")" = "$PROFILE" ] || die "Release: Codename is not '$PROFILE'"
[ "$(sed -n 's/^Label: //p' "$rel")" = "opsbook $INSTANCE" ] || die "Release: Label is not 'opsbook $INSTANCE'"
idx="$OUT/repo/dists/stable/main/binary-aarch64/Packages"
list="$(git -C "$CLONE" show "$r_sha:opsbook/packages.list")" || die "packages.list at $r_sha: not readable"
missing=""
while IFS= read -r line; do
    line="${line%%#*}"; line="${line//[[:space:]]/}"
    [ -n "$line" ] || continue
    grep -qx "Package: $line" "$idx" || missing+=" $line"
done <<< "$list"
[ -z "$missing" ] || die "packages.list at $r_sha names packages the repository lacks:$missing"
echo "  [PASS] the repository verifies: $(grep -c '^Package: ' "$idx") packages, every one of packages.list present, Codename $PROFILE"

# --- 5. the record
{
    echo "checks: passed"
    echo "verified_on: $(hostname)"
    echo "instance: $INSTANCE"
    echo "gh_repo: $GH_REPO"
    echo "run_id: $RUN_ID"
    echo "head_sha: $r_sha"
    echo "workflow: $WORKFLOW"
    echo "repo_tar_sha256: $tar_sha"
    echo "date_utc: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "release_sha256: $(sha256sum "$rel" | cut -d' ' -f1)"
} > "$OUT/REPO-VERIFIED"
echo "verified: $OUT/repo (REPO-VERIFIED beside it) - sign with opsbook-repo-sign.sh --repo $OUT/repo"

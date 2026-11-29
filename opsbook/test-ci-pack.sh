#!/bin/bash
# opsbook/test-ci-pack.sh [repo] - opsbook/ci-pack.sh on a fixture build output: a Debian name with an epoch's colon (the file
# upload-artifact refused in run 46230070063) travels unrenamed and ARTIFACT-SHA256SUMS still checks after unzip; the bootstrap
# folders stay out; a symlink is stored as a link, not its target's bytes; the refusals.
set -u
REPO="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck disable=SC2034  # read inside the strings t evals
PACK="$REPO/opsbook/ci-pack.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
t() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# the fixture: the layout opsbook-build.sh leaves in opsbook-out/ci, the Sums step's file as the workflow writes it
O="$T/out/ci"
mkdir -p "$O/island/debs" "$O/island/bootstrap" "$O/island/apks"
printf 'deb with an epoch\n' > "$O/island/debs/ca-certificates-java_1:2026.11.05-1_all.deb"
printf 'plain deb\n' > "$O/island/debs/bash_5.3.9_aarch64.deb"
printf 'a name with a space\n' > "$O/island/apks/termux app.apk"
head -c 300000 /dev/urandom > "$O/island/apks/big.apk"
printf 'never packed\n' > "$O/island/bootstrap/bootstrap-aarch64.zip"
printf 'before-free 1 2\n' > "$O/MEASUREMENT"
printf 'secret\n' > "$T/outside.txt"
ln -s "$T/outside.txt" "$O/island/link-out"
(cd "$O" && find . -type f ! -name ARTIFACT-SHA256SUMS ! -path './*/bootstrap/*' | LC_ALL=C sort | xargs -d '\n' sha256sum > ARTIFACT-SHA256SUMS)

Z="$T/out/opsbook-island-build-check.zip"
t "it packs the fixture (exit 0)" '"$PACK" "$O" "$Z" > "$T/pack.out" 2>&1'
t "one .zip exists" '[ -s "$Z" ]'
mkdir "$T/x"; (cd "$T/x" && unzip -q "$Z")
t "the colon name is a member, unrenamed, with its bytes" \
  '[ "$(cat "$T/x/island/debs/ca-certificates-java_1:2026.11.05-1_all.deb" 2>/dev/null)" = "deb with an epoch" ]'
t "a name with a space survives too" '[ -f "$T/x/island/apks/termux app.apk" ]'
t "ARTIFACT-SHA256SUMS checks after unzip (every file, the big one included)" '(cd "$T/x" && sha256sum --quiet -c ARTIFACT-SHA256SUMS)'
t "the bootstrap folder is not packed" '[ ! -e "$T/x/island/bootstrap" ]'
t "the symlink is stored as a link, never its target's bytes" \
  '[ -L "$T/x/island/link-out" ] && ! unzip -p "$Z" island/link-out | grep -q secret'
t "the zip passes its own CRC test" 'unzip -tq "$Z" >/dev/null'

t "an existing zip is refused (nothing appended)" '! "$PACK" "$O" "$Z" > "$T/r1" 2>&1 && grep -q "exists" "$T/r1"'
t "a missing folder is refused" '! "$PACK" "$T/nowhere" "$T/n.zip" > "$T/r2" 2>&1 && [ ! -e "$T/n.zip" ]'
t "a zip inside the packed folder is refused" '! "$PACK" "$O" "$O/self.zip" > "$T/r3" 2>&1 && [ ! -e "$O/self.zip" ]'
mkdir -p "$T/empty/x/bootstrap"; : > "$T/empty/x/bootstrap/only"
t "a folder with nothing but bootstrap is refused (no empty artifact)" '! "$PACK" "$T/empty" "$T/e.zip" > "$T/r4" 2>&1 && [ ! -e "$T/e.zip" ]'
t "ci-pack.sh is clean under shellcheck (when installed)" '! command -v shellcheck >/dev/null || shellcheck -S warning "$PACK"'

echo "test-ci-pack: $pass passed, $fail failed"
[ "$fail" -eq 0 ]

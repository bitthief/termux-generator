#!/bin/bash
# opsbook/test-calling-user.sh [repo] - the termux-tools calling-user fallback (f-droid-patches/bootstrap-patches/
# opsbook-termux-tools-calling-user.patch), tested without docker or a build: the patch applied to a copy of the recipe, its
# function run on fixture scripts and, with TERMUX_TOOLS_SRC=<an extracted termux-tools at the recipe's version> (the tarball the
# recipe pins by sha256), on the real ones; then the patched scripts run with a stub `am` and a stub `id` for the three profiles.
set -u
REPO="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
PATCH="$REPO/f-droid-patches/bootstrap-patches/opsbook-termux-tools-calling-user.patch"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok() { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1"; fail=$((fail+1)); }
t() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# --- 1. the patch: a recipe as name-change-helper.patch leaves it (the patch before this one in the sort order)
mkdir -p "$T/pk/packages/termux-tools"
RECIPE="$REPO/termux-packages-main/packages/termux-tools/build.sh"
if [ -f "$RECIPE" ] && ! grep -q opsbook_calling_user_default "$RECIPE"; then
  cp "$RECIPE" "$T/pk/packages/termux-tools/build.sh"
  t "the patch applies to the tree's recipe without fuzz" '(cd "$T/pk" && patch -p1 --fuzz=0 < "$PATCH") > "$T/patch.out" 2>&1'
else
  # no source tree here (or already patched): the function is read from the patch's own added lines
  sed -n 's/^+//p' "$PATCH" | sed '1d' > "$T/pk/packages/termux-tools/build.sh"
  echo "NOTE no unpatched recipe at $RECIPE - the function is read from the patch's added lines"
fi
B="$T/pk/packages/termux-tools/build.sh"
t "the patched recipe parses" 'bash -n "$B"'
t "pre_configure calls the function before autoreconf, and stops the build when it fails" \
  'awk "/opsbook_calling_user_default \"\\\$TERMUX_PKG_SRCDIR\/scripts\" \|\| termux_error_exit/{a=NR} /autoreconf -vfi/{b=NR} END{exit !(a && (!b || a<b))}" "$B"'
# shellcheck disable=SC2034  # read by the check below, inside the string t evals
after="$(ls "$REPO/f-droid-patches/bootstrap-patches" | sort | grep -n -E '^(name-change-helper|opsbook-termux-tools-calling-user)\.patch$' | cut -d: -f2 | tr '\n' ' ')"
t "it sorts after name-change-helper.patch (the same recipe, applied in sort order)" '[ "$after" = "name-change-helper.patch opsbook-termux-tools-calling-user.patch " ]'
# shellcheck disable=SC1090  # the function and its count, cut out of the patched recipe
source <(sed -n '/^OPSBOOK_CALLING_USER_SCRIPTS=/p;/^opsbook_calling_user_default() {/,/^}/p' "$B")
t "the function is defined" 'declare -F opsbook_calling_user_default >/dev/null'

OLD='case "${TERMUX__USER_ID:-}" in '"''"'|*[!0-9]*|0[0-9]*) TERMUX__USER_ID=0;; esac'
fixture() {  # fixture <dir> <n scripts with the line>
  rm -rf "$1"; mkdir -p "$1"
  local i; for i in $(seq 1 "$2"); do printf '#!/bin/sh\n# s%s "@TERMUX_PREFIX@" & | \\ /\n%s\nam start --user "$TERMUX__USER_ID" x\n' "$i" "$OLD" > "$1/s$i.in"; done
  printf '#!/bin/sh\necho no user here\n' > "$1/plain.in"
}
# --- 2. the function on fixtures
fixture "$T/f7" 7; chmod 0640 "$T/f7/s1.in"; cp "$T/f7/plain.in" "$T/plain.before"
t "seven scripts: exit 0" 'opsbook_calling_user_default "$T/f7" 2>"$T/err"'
t "every one carries the new fallback once, the old line gone" '[ "$(grep -c "TERMUX__USER_ID / 100000" "$T"/f7/s*.in | grep -c ":1$")" = 7 ] && ! grep -qxF -- "$OLD" "$T"/f7/s*.in'
t "the other lines are untouched (placeholders, &, |, backslash)" 'grep -qxF "# s3 \"@TERMUX_PREFIX@\" & | \\ /" "$T/f7/s3.in" && [ "$(wc -l < "$T/f7/s3.in")" = 4 ]'
t "a script without the line is untouched, no temp file left, the mode kept" 'cmp -s "$T/f7/plain.in" "$T/plain.before" && [ -z "$(ls "$T/f7" | grep -v "\.in$")" ] && [ "$(stat -c %a "$T/f7/s1.in")" = 640 ]'
t "a second run finds none and fails (never a silent no-op)" '! opsbook_calling_user_default "$T/f7" 2>"$T/err" && grep -q "found in 0" "$T/err"'
fixture "$T/f6" 6
t "six scripts (upstream moved one): exit 1, the count named" '! opsbook_calling_user_default "$T/f6" 2>"$T/err" && grep -q "expected in 7 termux-tools scripts, found in 6" "$T/err"'
fixture "$T/f8" 8
t "eight scripts: exit 1" '! opsbook_calling_user_default "$T/f8" 2>"$T/err" && grep -q "found in 8" "$T/err"'
fixture "$T/fv" 7; printf '#!/bin/sh\n  case "${TERMUX__USER_ID:-}" in *) TERMUX__USER_ID=0;; esac\n' > "$T/fv/variant.in"
t "a variant of the fallback the exact line misses: exit 1 (user 0 alone would remain)" '! opsbook_calling_user_default "$T/fv" 2>"$T/err" && grep -q "still falls back to user 0 alone" "$T/err"'

# --- 3. the fallback itself, with a stub id and a stub am
mkdir -p "$T/bin"
printf '#!/bin/sh\n[ "$1" = -u ] || exit 9\n[ -n "$FAKE_UID" ] || exit 1\necho "$FAKE_UID"\n' > "$T/bin/id"
printf '#!/bin/sh\nprintf "%%s\\n" "$*" >> "$AM_LOG"\n' > "$T/bin/am"
chmod +x "$T/bin/id" "$T/bin/am"
user_of() {  # user_of <uid> [TERMUX__USER_ID value | -]: what `am start --user` gets from a patched fixture script
  : > "$T/am.log"
  if [ "${2:--}" = - ]; then env -u TERMUX__USER_ID PATH="$T/bin:$PATH" FAKE_UID="$1" AM_LOG="$T/am.log" sh "$T/f7/s1.in"
  else env PATH="$T/bin:$PATH" FAKE_UID="$1" AM_LOG="$T/am.log" TERMUX__USER_ID="$2" sh "$T/f7/s1.in"; fi
  sed -n 's/^start --user \([^ ]*\) x$/\1/p' "$T/am.log"
}
t "the main profile (u0_a227) is user 0, as before" '[ "$(user_of 10227)" = 0 ]'
t "Island (u11_a227) is user 11" '[ "$(user_of 1110227)" = 11 ]'
t "Knox (u12_a227) is user 12" '[ "$(user_of 1210227)" = 12 ]'
t "root and shell are user 0" '[ "$(user_of 0)" = 0 ] && [ "$(user_of 2000)" = 0 ]'
t "the app's TERMUX__USER_ID wins when it is a number" '[ "$(user_of 1110227 12)" = 12 ] && [ "$(user_of 1110227 0)" = 0 ]'
t "a bad TERMUX__USER_ID (text, a leading zero, empty) falls back to the caller" '[ "$(user_of 1110227 abc)" = 11 ] && [ "$(user_of 1110227 010)" = 11 ] && [ "$(user_of 1110227 "")" = 11 ]'
t "id failing or printing no number gives 0, never an error" '[ "$(user_of "")" = 0 ] && [ "$(user_of "x y")" = 0 ]'
t "the same under dash and bash (the scripts are #!/bin/sh and #!/bin/bash)" \
  '[ "$(env -u TERMUX__USER_ID PATH="$T/bin:$PATH" FAKE_UID=1110227 AM_LOG="$T/am2.log" bash "$T/f7/s2.in"; sed -n "s/^start --user \([^ ]*\) x$/\1/p" "$T/am2.log")" = 11 ]'

# --- 4. the real scripts (the recipe's pinned source), when given
if [ -n "${TERMUX_TOOLS_SRC:-}" ] && [ -d "$TERMUX_TOOLS_SRC/scripts" ]; then
  cp -r "$TERMUX_TOOLS_SRC/scripts" "$T/real"
  t "real: the fallback is in exactly 7 scripts of the pinned source" 'opsbook_calling_user_default "$T/real" 2>"$T/err"'
  t "real: no script keeps a user-0-only fallback, none passes a literal --user 0" '! grep -l "TERMUX__USER_ID=0;; esac" "$T"/real/*.in | xargs -r grep -L "TERMUX__USER_ID / 100000" | grep -q . && ! grep -qE -- "--user 0( |$)" "$T"/real/*.in'
  for s in termux-setup-storage termux-open-url termux-reload-settings termux-wake-lock termux-wake-unlock; do
    sed -e "s|@TERMUX_APP_PACKAGE@|termux.island|g" -e "s|@TERMUX_HOME@|$T/home|g" -e "s|@TERMUX_PREFIX@|$T/usr|g" "$T/real/$s.in" > "$T/real/$s"
    t "real: $s parses after the change" 'bash -n "$T/real/$s"'
  done
  mkdir -p "$T/home"
  : > "$T/am.log"; env -u TERMUX__USER_ID PATH="$T/bin:$PATH" FAKE_UID=1110227 AM_LOG="$T/am.log" HOME="$T/home" bash "$T/real/termux-setup-storage" >/dev/null 2>&1
  t "real: termux-setup-storage in Island broadcasts as user 11 to its own package" 'grep -qx -- "broadcast --user 11 -a termux.island.app.reload_style --es termux.island.app.reload_style storage termux.island" "$T/am.log"'
  : > "$T/am.log"; env -u TERMUX__USER_ID PATH="$T/bin:$PATH" FAKE_UID=10227 AM_LOG="$T/am.log" HOME="$T/home" bash "$T/real/termux-setup-storage" >/dev/null 2>&1
  t "real: termux-setup-storage in the main profile still broadcasts as user 0" 'grep -q -- "^broadcast --user 0 " "$T/am.log"'
  : > "$T/am.log"; env -u TERMUX__USER_ID PATH="$T/bin:$PATH" FAKE_UID=1210227 AM_LOG="$T/am.log" sh "$T/real/termux-open-url" https://example.org >/dev/null 2>&1
  t "real: termux-open-url in Knox starts as user 12" 'grep -qx -- "start --user 12 -a android.intent.action.VIEW -d https://example.org" "$T/am.log"'
else
  echo "SKIP the real scripts: TERMUX_TOOLS_SRC=<extracted termux-tools at the recipe's version> not given"
fi
echo "$pass passed, $fail failed"
[ "$fail" = 0 ]

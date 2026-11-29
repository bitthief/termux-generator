#!/usr/bin/env bash
# test-own-repo.sh - the instance's own package repository, without docker and without the network:
#   1. the recipe blocks (scripts/termux_generator_steps.sh, opsbook_own_repo_recipes) on recipes shaped like
#      upstream's apt, termux-keyring and termux-tools: the steps are run against a scratch prefix and what they
#      leave is read back (one source, one key, one mirror, conffiles that exist);
#   2. the option check (check_opsbook_repo_options) and the pin's format check;
#   3. opsbook-repo.py build/verify on synthetic debs, and opsbook-repo-sign.sh with a throwaway key (skipped
#      without gpg/gpgv).
# Prints PASS/FAIL per check; exit 1 on any FAIL.
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILS=0
ok() { echo "  [PASS] $1"; }
bad() { echo "  [FAIL] $1"; FAILS=$((FAILS + 1)); }
expect() { # expect <text> <command...>: PASS when the command succeeds
    local text="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$text"; else bad "$text"; fi
}
refuse() { # refuse <text> <command...>: PASS when the command fails
    local text="$1"; shift
    if "$@" >/dev/null 2>&1; then bad "$text"; else ok "$text"; fi
}

URL="https://pkg.example.test/termux.island"

# --- 1. the recipe blocks ---------------------------------------------------------------------------
echo "recipe blocks:"
W="$T/work"; P="$W/termux-packages-main/packages"
mkdir -p "$P/apt" "$P/termux-keyring" "$P/termux-tools" "$W/prefix" "$W/build"
printf 'not a real key, binary enough\x00\x01' > "$T/key.gpg"

cat > "$P/apt/build.sh" <<'EOF'
termux_step_post_make_install() {
	{
		echo "# The main termux repository, with cloudflare cache"
		echo "deb https://packages-cf.termux.dev/apt/termux-main/ stable main"
	} > $TERMUX_PREFIX/etc/apt/sources.list
	touch $TERMUX_PREFIX/etc/apt/upstream-step-ran
}
EOF
cat > "$P/termux-keyring/build.sh" <<'EOF'
termux_step_make_install() {
	local GPG_SHARE_DIR="$TERMUX_PREFIX/share/termux-keyring"
	rm -rf "$GPG_SHARE_DIR"
	mkdir -p "$GPG_SHARE_DIR"
	install -Dm600 "$TERMUX_PKG_BUILDER_DIR/grimler.gpg" "$GPG_SHARE_DIR"
	install -Dm600 "$TERMUX_PKG_BUILDER_DIR/termux-pacman.gpg" "$GPG_SHARE_DIR"
	for GPG_DIR in "$TERMUX_PREFIX/etc/apt/trusted.gpg.d" "$TERMUX_PREFIX/share/pacman/keyrings"; do
		mkdir -p "$GPG_DIR"
		for GPG_FILE in "$GPG_SHARE_DIR"/*.gpg; do
			ln -sf "$GPG_FILE" "$GPG_DIR/$(basename "$GPG_FILE")"
		done
	done
}
EOF
echo upstream > "$P/termux-keyring/grimler.gpg"; echo upstream > "$P/termux-keyring/termux-pacman.gpg"
cat > "$P/termux-tools/build.sh" <<'EOF'
termux_step_post_make_install() {
	TERMUX_PKG_CONFFILES="$(cat "$TERMUX_PKG_BUILDDIR/conffiles")"
}
EOF

(
    cd "$W" || exit 1
    # shellcheck source=../scripts/termux_generator_steps.sh disable=SC1091
    source "$REPO/scripts/termux_generator_steps.sh"
    OPSBOOK_REPO_URL="$URL" OPSBOOK_REPO_KEY="$T/key.gpg" opsbook_own_repo_recipes
) > "$T/blocks.log" 2>&1 && ok "the blocks are appended" || { bad "the blocks are appended ($(tail -n 1 "$T/blocks.log"))"; }

run_step() { # run_step <recipe> <step>: source the recipe as build-package.sh does and run one step
    (
        set -e
        export TERMUX_PREFIX="$W/prefix" TERMUX_PKG_BUILDER_DIR="$P/$1" TERMUX_PKG_BUILDDIR="$W/build"
        # shellcheck disable=SC1090
        source "$P/$1/build.sh"
        "$2"
        if [ "$1" = termux-tools ]; then printf '%s' "$TERMUX_PKG_CONFFILES" > "$W/conffiles.out"; fi
    )
}
for r in apt termux-keyring termux-tools; do expect "$r's recipe still parses" bash -n "$P/$r/build.sh"; done

mkdir -p "$W/prefix/etc/apt"
expect "apt: the step runs" run_step apt termux_step_post_make_install
expect "apt: upstream's step ran first" test -e "$W/prefix/etc/apt/upstream-step-ran"
if [ "$(grep -cE '^[[:space:]]*deb' "$W/prefix/etc/apt/sources.list" 2>/dev/null)" = 1 ] && \
    grep -qxF "deb $URL stable main" "$W/prefix/etc/apt/sources.list"; then ok "apt: sources.list is our one line"
else bad "apt: sources.list is our one line"; fi
refuse "apt: no upstream host in sources.list" grep -q 'termux\.dev' "$W/prefix/etc/apt/sources.list"

mkdir -p "$W/prefix/etc/apt/trusted.gpg.d"; echo stale > "$W/prefix/etc/apt/trusted.gpg.d/stale-file.gpg"
expect "keyring: the step runs" run_step termux-keyring termux_step_make_install
if [ "$(find "$W/prefix/etc/apt/trusted.gpg.d" -mindepth 1 | wc -l)" = 1 ] && \
    [ -L "$W/prefix/etc/apt/trusted.gpg.d/opsbook-profile-repo.gpg" ]; then ok "keyring: trusted.gpg.d holds one link, ours"
else bad "keyring: trusted.gpg.d holds one link, ours ($(ls "$W/prefix/etc/apt/trusted.gpg.d" | tr '\n' ' '))"; fi
if [ "$(ls "$W/prefix/share/termux-keyring")" = opsbook-profile-repo.gpg ]; then ok "keyring: share/termux-keyring holds our key alone"
else bad "keyring: share/termux-keyring holds our key alone"; fi
expect "keyring: the shipped key is the given one" cmp -s "$T/key.gpg" "$W/prefix/etc/apt/trusted.gpg.d/opsbook-profile-repo.gpg"
refuse "keyring: no pacman keyring left" test -e "$W/prefix/share/pacman/keyrings"

mkdir -p "$W/prefix/etc/termux/mirrors/asia" "$W/prefix/etc/termux/mirrors/europe"
echo 'MAIN="https://packages.termux.dev/apt/termux-main"' > "$W/prefix/etc/termux/mirrors/default"
echo x > "$W/prefix/etc/termux/mirrors/asia/mirror.one"; echo keep > "$W/prefix/etc/motd"
printf '%s\n' etc/motd etc/termux/mirrors/default etc/termux/mirrors/asia/mirror.one > "$W/build/conffiles"
expect "tools: the step runs" run_step termux-tools termux_step_post_make_install
if [ "$(find "$W/prefix/etc/termux/mirrors" -type f | wc -l)" = 1 ]; then ok "tools: one mirror file is left"
else bad "tools: one mirror file is left"; fi
if ( unset MAIN WEIGHT; source "$W/prefix/etc/termux/mirrors/default"; [ "$MAIN" = "$URL" ] && [[ "$WEIGHT" =~ ^[0-9]+$ ]] ); then
    ok "tools: mirrors/default sources to our URL with a weight (pkg's get_mirror_url)"
else bad "tools: mirrors/default sources to our URL with a weight"; fi
# pkg: -f chosen_mirrors (through the link) means one selected mirror
if [ -L "$W/prefix/etc/termux/chosen_mirrors" ] && [ -f "$W/prefix/etc/termux/chosen_mirrors" ] && \
    [ "$(realpath "$W/prefix/etc/termux/chosen_mirrors")" = "$(realpath "$W/prefix/etc/termux/mirrors/default")" ]; then
    ok "tools: chosen_mirrors is a relative link to mirrors/default"
else bad "tools: chosen_mirrors is a relative link to mirrors/default"; fi
if [ "$(tr '\n' ' ' < "$W/conffiles.out")" = "etc/motd etc/termux/mirrors/default " ]; then ok "tools: conffiles name only what exists"
else bad "tools: conffiles name only what exists ($(tr '\n' ' ' < "$W/conffiles.out"))"; fi

# a recipe that lost its marker refuses
(
    mkdir -p "$T/w2/termux-packages-main/packages" && cp -r "$P"/* "$T/w2/termux-packages-main/packages/"
    echo 'termux_step_post_make_install() { :; }' > "$T/w2/termux-packages-main/packages/apt/build.sh"
    cd "$T/w2" || exit 0
    source "$REPO/scripts/termux_generator_steps.sh"
    OPSBOOK_REPO_URL="$URL" OPSBOOK_REPO_KEY="$T/key.gpg" opsbook_own_repo_recipes
) >/dev/null 2>&1 && bad "an apt recipe without sources.list is refused" || ok "an apt recipe without sources.list is refused"

# what opsbook-build.sh reads back from the built bootstrap: the scratch prefix above, packed like a bootstrap
# (a tar.xz in the APK's assets), passes; a bootstrap with upstream's sources and keys does not
if command -v zip >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
    mkboot() { # mkboot <prefix dir> <apk>
        local d; d="$(mktemp -d -p "$T")"; mkdir -p "$d/assets"
        tar -C "$1" -cJf "$d/assets/bootstrap-aarch64.tar.xz" .
        (cd "$d" && zip -q -r "$2" assets)
    }
    # the build links the key by its absolute path under the prefix
    ln -sfn "/data/user/11/termux.island/files/usr/share/termux-keyring/opsbook-profile-repo.gpg" "$W/prefix/etc/apt/trusted.gpg.d/opsbook-profile-repo.gpg"
    mkboot "$W/prefix" "$T/ours.apk"
    U="$T/upstream-prefix"; mkdir -p "$U/etc/apt/trusted.gpg.d" "$U/share/termux-keyring" "$U/etc/termux/mirrors/asia"
    echo "deb https://packages-cf.termux.dev/apt/termux-main/ stable main" > "$U/etc/apt/sources.list"
    echo k > "$U/share/termux-keyring/grimler.gpg"; ln -s /x/files/usr/share/termux-keyring/grimler.gpg "$U/etc/apt/trusted.gpg.d/grimler.gpg"
    echo 'MAIN="https://packages.termux.dev/apt/termux-main"' > "$U/etc/termux/mirrors/default"; echo x > "$U/etc/termux/mirrors/asia/one"
    mkboot "$U" "$T/upstream.apk"
    # one more key beside ours must fail too
    cp -a "$W/prefix" "$T/extra-prefix"; echo k > "$T/extra-prefix/share/termux-keyring/grimler.gpg"
    ln -s /x/files/usr/share/termux-keyring/grimler.gpg "$T/extra-prefix/etc/apt/trusted.gpg.d/grimler.gpg"
    mkboot "$T/extra-prefix" "$T/extra.apk"
    # shellcheck disable=SC1090
    cbr() { ( source <(sed -n '/^check_bootstrap_repo() {/,/^}/p' "$REPO/opsbook/opsbook-build.sh"); mkdir -p "$T/cbr"; REPO_KEY="$T/key.gpg" check_bootstrap_repo t "$1" assets/bootstrap-aarch64.tar.xz "$T/cbr" "$URL" ); }
    expect "the build's bootstrap check passes our bootstrap" cbr "$T/ours.apk"
    refuse "the build's bootstrap check refuses upstream's sources and keys" cbr "$T/upstream.apk"
    refuse "the build's bootstrap check refuses a second key" cbr "$T/extra.apk"
    # empty apt.conf.d and preferences.d folders are what upstream's bootstrap carries: still a pass
    cp -a "$W/prefix" "$T/dirs-prefix"; mkdir -p "$T/dirs-prefix/etc/apt/apt.conf.d" "$T/dirs-prefix/etc/apt/preferences.d"
    mkboot "$T/dirs-prefix" "$T/dirs.apk"
    expect "the build's bootstrap check passes empty apt.conf.d and preferences.d" cbr "$T/dirs.apk"
    n=0
    for extra in etc/apt/trusted.gpg etc/apt/apt.conf etc/apt/apt.conf.d/99insecure etc/apt/preferences etc/apt/preferences.d/pin etc/apt/auth.conf; do
        n=$((n + 1)); cp -a "$W/prefix" "$T/x$n-prefix"; mkdir -p "$(dirname "$T/x$n-prefix/$extra")"
        echo 'Acquire::AllowInsecureRepositories "true";' > "$T/x$n-prefix/$extra"
        mkboot "$T/x$n-prefix" "$T/x$n.apk"
        refuse "the build's bootstrap check refuses $extra" cbr "$T/x$n.apk"
    done
    if [ "$(cbr "$T/upstream.apk" 2>/dev/null | grep -c FAIL)" = 4 ]; then ok "  all four of its checks fail on upstream's"; else bad "  all four of its checks fail on upstream's"; fi
else
    echo "  [SKIP] zip or unzip not on PATH: the build's bootstrap check is not tested"
fi

# --- 2. option and pin checks -----------------------------------------------------------------------
echo "options:"
opt() { ( source "$REPO/scripts/termux_generator_steps.sh"; OPSBOOK_REPO_URL="$1" OPSBOOK_REPO_KEY="$2" check_opsbook_repo_options ); }
pin() { ( cd "$T" && source "$REPO/scripts/termux_generator_steps.sh"; OPSBOOK_TERMUX_PACKAGES_COMMIT="$1" opsbook_pin_termux_packages ); }
printf '%s\n' '-----BEGIN PGP PUBLIC KEY BLOCK-----' > "$T/armored.asc"
expect "neither option: accepted" opt "" ""
expect "url and key: accepted" opt "$URL" "$T/key.gpg"
expect "a port and a deeper path: accepted" opt "https://pkg.example.test:8443/a/b_c-d.e" "$T/key.gpg"
refuse "url without key" opt "$URL" ""
refuse "key without url" opt "" "$T/key.gpg"
refuse "http" opt "http://pkg.example.test/x" "$T/key.gpg"
refuse "a trailing slash" opt "$URL/" "$T/key.gpg"
refuse "a space" opt "$URL x" "$T/key.gpg"
refuse "a quote" opt "$URL\"" "$T/key.gpg"
refuse "a dollar" opt "$URL/\$(id)" "$T/key.gpg"
refuse "a query" opt "$URL?x=1" "$T/key.gpg"
refuse "user@host" opt "https://u@pkg.example.test/x" "$T/key.gpg"
refuse "a missing key file" opt "$URL" "$T/none.gpg"
refuse "an armored key" opt "$URL" "$T/armored.asc"
expect "no pin: nothing to do" pin ""
refuse "a short pin" pin "e0ce77d"
refuse "an upper-case pin" pin "E0CE77D000000000000000000000000000000000"
refuse "a branch name as pin" pin "master"

# --- 2b. the installation's values (opsbook/local.conf, read by opsbook-build.sh as data) ----------------
echo "local config:"
printf '%s\n' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGq7cJ5c0b8yX1Vb0m4bW5mQx2b2Wc8m0N0rJ8Vt9wQ1 test@example' > "$T/lc.pub"
lcn=0
lc() { # lc <conf text> [flags...]: the build's dry run with that config; its output in $T/lc.out
    lcn=$((lcn + 1)); printf '%s' "$1" > "$T/lc$lcn.conf"; shift
    "$REPO/opsbook/opsbook-build.sh" --config "$T/lc$lcn.conf" --out "$T/lc-out$lcn" --dry-run "$@" > "$T/lc.out" 2>&1
}
LCB="AUTHORIZED_KEY=$T/lc.pub
ISLAND_USER=11
KNOX_USER=12
ISLAND_PORT=8122
KNOX_PORT=8123
"
expect "a plain config: accepted" lc "$LCB"
if grep -q 'termux.island /data/user/11 port 8122' "$T/lc.out"; then ok "  its values reach the plan"; else bad "  its values reach the plan"; fi
expect "comments, blank lines and a trailing comment: accepted" lc "# a comment

$LCB# another
LISTEN=127.0.0.1   # loopback
"
if lc "$(printf '%s' "$LCB" | sed 's/$/\r/')" && grep -q 'port 8122' "$T/lc.out"; then ok "CRLF line ends: accepted, the values unchanged"; else bad "CRLF line ends: accepted, the values unchanged"; fi
if lc "$LCB" --island-port 9001 && grep -q 'termux.island /data/user/11 port 9001' "$T/lc.out"; then ok "a flag beats the file"; else bad "a flag beats the file"; fi
refuse "an injection after a value (ISLAND_PORT=8022; id)" lc "${LCB}ISLAND_PORT=8022; id
"
if grep -q 'uid=' "$T/lc.out"; then bad "  and nothing of it ran"; else ok "  and nothing of it ran"; fi
refuse "a command substitution" lc "${LCB}REPO_URL_BASE=\$(id)
"
refuse "a quoted value" lc "${LCB/ISLAND_USER=11/ISLAND_USER=\"11\"}"
refuse "an unknown key" lc "${LCB}PATH=/tmp
"
refuse "a key set twice" lc "${LCB}ISLAND_USER=13
"
refuse "a relative AUTHORIZED_KEY" lc "${LCB/AUTHORIZED_KEY=$T\/lc.pub/AUTHORIZED_KEY=keys/lc.pub}"
refuse "a missing user id" lc "${LCB/ISLAND_USER=11
/}"
refuse "port 8022 in the file" lc "${LCB/ISLAND_PORT=8122/ISLAND_PORT=8022}"
refuse "port 8022 as a flag" lc "$LCB" --knox-port 8022
COMMITTED_PIN="$(tr -d '[:space:]' < "$REPO/opsbook/termux-packages.pin")"
if [[ "$COMMITTED_PIN" =~ ^[0-9a-f]{40}$ ]]; then ok "opsbook/termux-packages.pin holds one full commit id"; else bad "opsbook/termux-packages.pin holds one full commit id"; fi
if lc "$LCB" && grep -qF "pin      $COMMITTED_PIN (opsbook/termux-packages.pin)" "$T/lc.out"; then ok "no pin flag: the committed pin, not the branch tip"; else bad "no pin flag: the committed pin, not the branch tip"; fi
if lc "$LCB" --termux-packages-commit tip && grep -q 'pin      termux-packages at its branch tip (tip (asked for))' "$T/lc.out"; then ok "'tip' asks for the branch tip"; else bad "'tip' asks for the branch tip"; fi
if lc "$LCB" --termux-packages-commit 0123456789abcdef0123456789abcdef01234567 && grep -qF 'pin      0123456789abcdef0123456789abcdef01234567 (--termux-packages-commit)' "$T/lc.out"; then ok "a commit given as a flag beats the file"; else bad "a commit given as a flag beats the file"; fi
refuse "a branch name as --termux-packages-commit" lc "$LCB" --termux-packages-commit master
mkdir -p "$T/nopin/opsbook"; cp "$REPO/opsbook/opsbook-build.sh" "$T/nopin/opsbook/"
refuse "no pin flag and no committed pin file" "$T/nopin/opsbook/opsbook-build.sh" --config "$T/lc1.conf" --out "$T/np-out" --dry-run
echo "master" > "$T/nopin/opsbook/termux-packages.pin"
refuse "a pin file that holds no full commit id" "$T/nopin/opsbook/opsbook-build.sh" --config "$T/lc1.conf" --out "$T/np-out" --dry-run
if lc "$LCB" --source-cache-dir "$T/srccache" && grep -qF "sources  cache $T/srccache" "$T/lc.out"; then ok "--source-cache-dir reaches the plan"; else bad "--source-cache-dir reaches the plan"; fi
refuse "--source-cache-dir inside termux* at the repo's top level (build-termux.sh removes it)" lc "$LCB" --source-cache-dir "$REPO/termux-cache"
refuse "--source-cache-dir with a space" lc "$LCB" --source-cache-dir "$T/a b"
# the source cache's harvest (opsbook-build.sh harvest_sources): regular files named by the sha256 they hash to, never
# over a file already kept, never a symlink; and sources.log's well-formed lines into BUILDINFO, each once
HV="$T/hv/termux-packages-main/opsbook-source-cache"; mkdir -p "$HV/by-sha256" "$T/hvdir"
echo new > "$T/hv-new"; H1="$(sha256sum "$T/hv-new" | cut -d' ' -f1)"; cp "$T/hv-new" "$HV/by-sha256/$H1"
echo build > "$T/hv-build"; H2="$(sha256sum "$T/hv-build" | cut -d' ' -f1)"; cp "$T/hv-build" "$HV/by-sha256/$H2"; echo kept > "$T/hvdir/$H2"
H3=3333333333333333333333333333333333333333333333333333333333333333; echo "not its hash" > "$HV/by-sha256/$H3"
echo link > "$T/hv-link"; H4="$(sha256sum "$T/hv-link" | cut -d' ' -f1)"
MSYS=winsymlinks:nativestrict ln -s "$T/hv-link" "$HV/by-sha256/$H4" 2>/dev/null
echo x > "$HV/by-sha256/apt-2.8.4.tar.bz2"; echo y > "$HV/by-sha256/.$H1.part"
printf '%s\n' "$H1 dialog-1.3-20260721.tgz mirror invisible-island.net" "$H2 apt-2.8.4.tar.bz2 cache -" \
    "$H3 evil\$(id).tgz origin x" "$H1 hello-2.12.tar.gz origin ftp.gnu.org" > "$HV/sources.log"
: > "$T/hv-buildinfo"
# shellcheck disable=SC1090,SC2034  # the function read from opsbook-build.sh uses these variables
( source <(sed -n '/^SOURCES_SEEN=0$/,/^}/p' "$REPO/opsbook/opsbook-build.sh"); REPO="$T/hv" SOURCE_CACHE_DIR="$T/hvdir" BUILDINFO="$T/hv-buildinfo"
  harvest_sources island; echo "$H1 late.tgz debian deb.debian.org" >> "$HV/sources.log"; harvest_sources island ) > /dev/null 2>&1
if [ "$(cat "$T/hvdir/$H1" 2>/dev/null)" = new ] && [ "$(cat "$T/hvdir/$H2")" = kept ] && [ ! -e "$T/hvdir/$H3" ] \
    && [ "$(find "$T/hvdir" -type f | wc -l)" -eq 2 ]; then
    ok "the harvest copies regular files that hash to their name, never over a kept one, nothing else"
else bad "the harvest copies regular files that hash to their name, never over a kept one, nothing else"; fi
if [ -L "$HV/by-sha256/$H4" ]; then
    if [ ! -e "$T/hvdir/$H4" ]; then ok "  a planted symlink is not copied"; else bad "  a planted symlink is not copied"; fi
else echo "  [SKIP] symlinks cannot be made here: the planted-symlink check is not run"; fi
if [ "$(cat "$T/hv-buildinfo")" = "island.source: $H1 dialog-1.3-20260721.tgz mirror invisible-island.net
island.source: $H2 apt-2.8.4.tar.bz2 cache -
island.source: $H1 hello-2.12.tar.gz origin ftp.gnu.org
island.source: $H1 late.tgz debian deb.debian.org" ]; then
    ok "BUILDINFO gets one line per source naming its supplier, a malformed line skipped, none twice"
else bad "BUILDINFO gets one line per source naming its supplier, a malformed line skipped, none twice"; fi
# the generator's seed (termux_generator_steps.sh, patch_bootstraps): from OPSBOOK_SOURCE_CACHE_DIR only regular
# files that hash to their 64-hex name reach the tree; a symlink, a wrong hash or another name stays behind
SD="$T/seed"; mkdir -p "$SD/src" "$SD/run/termux-packages-main/opsbook-source-cache/by-sha256"
cp "$T/hv-new" "$SD/src/$H1"; echo "other bytes" > "$SD/src/$H3"; echo z > "$SD/src/notahash.tgz"
MSYS=winsymlinks:nativestrict ln -s "$T/hv-link" "$SD/src/$H4" 2>/dev/null
awk '/^    if \[ -n "\$\{OPSBOOK_SOURCE_CACHE_DIR:-\}" \]; then$/ {on=1} on {print} on && /^    fi$/ {exit}' \
    "$REPO/scripts/termux_generator_steps.sh" > "$SD/block.sh"
{ echo 'seed() {'; cat "$SD/block.sh"; echo '}'; } > "$SD/seed.sh"
# shellcheck disable=SC1091,SC2034  # the block read from the generator uses the variable
( cd "$SD/run" && OPSBOOK_SOURCE_CACHE_DIR="$SD/src" && source "$SD/seed.sh" && set -e && seed ) > /dev/null 2>&1
SEEDED="$SD/run/termux-packages-main/opsbook-source-cache/by-sha256"
if [ -s "$SD/block.sh" ] && [ "$(cat "$SEEDED/$H1" 2>/dev/null)" = new ] && [ "$(find "$SEEDED" -mindepth 1 | wc -l)" -eq 1 ]; then
    ok "the seed copies only regular files that hash to their 64-hex name (a wrong hash, another name, a symlink stay out)"
else bad "the seed copies only regular files that hash to their 64-hex name (a wrong hash, another name, a symlink stay out)"; fi
if [ ! -L "$SD/src/$H4" ]; then echo "  [SKIP] symlinks cannot be made here: the seed's symlink case is not exercised"; fi
refuse "a missing --config file" "$REPO/opsbook/opsbook-build.sh" --config "$T/none.conf" --dry-run
expect "--help with an unreadable --config still prints the help" "$REPO/opsbook/opsbook-build.sh" --config "$T/none.conf" --help

# --- 3. the repository tools ------------------------------------------------------------------------
echo "repository:"
mkdeb() { # mkdeb <dir> <name> <version> <arch> [extra control lines]
    local d="$T/deb.$RANDOM$RANDOM"; mkdir -p "$d/c" "$d/d/usr"
    echo "$2" > "$d/d/usr/$2.txt"
    { echo "Package: $2"; echo "Version: $3"; echo "Architecture: $4"; echo "Maintainer: test"; echo "Description: $2"; [ -z "${5:-}" ] || echo "$5"; } > "$d/c/control"
    tar -C "$d/c" -cJf "$d/control.tar.xz" ./control
    tar -C "$d/d" -cJf "$d/data.tar.xz" .
    echo "2.0" > "$d/debian-binary"
    (cd "$d" && ar rc "$1/$2_$3_$4.deb" debian-binary control.tar.xz data.tar.xz)
    rm -rf "$d"
}
if ! command -v ar >/dev/null 2>&1; then
    echo "  [SKIP] ar not on PATH: the repository tools are not tested"
else
    D="$T/debs"; mkdir -p "$D"
    mkdeb "$D" alpha 1.0 aarch64
    mkdeb "$D" beta 2:1.2-3 all "Depends: alpha (>= 1.0), gamma"
    mkdeb "$D" alpha-static 1.0 aarch64
    # each repository in a build folder of its own, as opsbook-build.sh lays them out (<out>/<profile>/repo with
    # REPO-BUILT beside it)
    mkdir -p "$T/b1" "$T/b2"
    NOW="$(date +%s)"
    R="$T/b1/repo"
    mkbuilt() { # mkbuilt <repo> [host] [checks] [dirty]: the record opsbook-build.sh leaves beside a repository
        { echo "checks: ${3:-passed}"; echo "built_on: ${2:-$(hostname)}"; echo "instance: termux.island"; echo "fork_dirty: ${4:-no}"
          echo "release_sha256: $(sha256sum "$1/dists/stable/Release" | cut -d' ' -f1)"; } > "$1/../REPO-BUILT"
    }
    mkverified() { # mkverified <repo> [host] [checks] [run id]: the record opsbook-repo-verify.sh leaves beside a repository
        { echo "checks: ${3:-passed}"; echo "verified_on: ${2:-$(hostname)}"; echo "instance: termux.island"; echo "run_id: ${4-7}"; echo "gh_repo: ${5:-bitthief/termux-generator}"
          echo "head_sha: 0123456789abcdef0123456789abcdef01234567"
          echo "release_sha256: $(sha256sum "$1/dists/stable/Release" | cut -d' ' -f1)"; } > "$1/../REPO-VERIFIED"
    }
    expect "build" python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$D" --out "$R" --instance termux.island --date "$NOW"
    expect "verify (unsigned)" python3 "$REPO/opsbook/opsbook-repo.py" verify --repo "$R"
    idx="$R/dists/stable/main/binary-aarch64/Packages"
    if [ "$(grep -c '^Package: ' "$idx" 2>/dev/null)" = 2 ]; then ok "two packages indexed, the -static one left out"; else bad "two packages indexed, the -static one left out"; fi
    refuse "no epoch in a pool file name" bash -c "find '$R/pool' -name '*:*' | grep -q ."
    refuse "--strict refuses an unresolved Depends" python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$D" --out "$T/repo-strict" --instance termux.island --strict
    R2="$T/b2/repo"
    python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$D" --out "$R2" --instance termux.island --date "$NOW" >/dev/null 2>&1
    expect "the same input and date give the same Release" cmp -s "$R/dists/stable/Release" "$R2/dists/stable/Release"
    first="$(find "$R/pool" -name '*.deb' | sort | head -n 1)"
    cp -r "$R" "$T/repo-t"; echo x >> "$T/repo-t/${first#"$R"/}"
    refuse "verify sees a changed deb" python3 "$REPO/opsbook/opsbook-repo.py" verify --repo "$T/repo-t"

    # the Release tells the two instances apart: Origin, Label and a Codename of its own
    if grep -qx 'Codename: island' "$R/dists/stable/Release" && grep -qx 'Suite: stable' "$R/dists/stable/Release" \
        && grep -qx 'Origin: opsbook termux.island' "$R/dists/stable/Release"; then ok "the Release carries Suite stable, Codename island and the instance's Origin"
    else bad "the Release carries Suite stable, Codename island and the instance's Origin"; fi
    python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$D" --out "$T/repo-k" --instance termux.knox --date "$NOW" >/dev/null 2>&1
    expect "the other instance's Release says Codename knox" grep -qx 'Codename: knox' "$T/repo-k/dists/stable/Release"
    cp -r "$R" "$T/repo-c"; sed -i 's/^Codename: .*/Codename: knox/' "$T/repo-c/dists/stable/Release"
    refuse "verify sees a Codename that is not the Label's instance" python3 "$REPO/opsbook/opsbook-repo.py" verify --repo "$T/repo-c"
    refuse "an instance whose last part is 'stable' is refused" python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$D" --out "$T/repo-st" --instance termux.stable

    # Valid-Until: Date + 90 days, checked by verify; redate gives the same packages a new date
    PY="$REPO/opsbook/opsbook-repo.py"
    vu="$(sed -n 's/^Valid-Until: //p' "$R/dists/stable/Release")"
    if [ "$(date -u -d "${vu/UTC/GMT}" +%s 2>/dev/null)" = "$((NOW + 90 * 86400))" ]; then ok "the Release carries Valid-Until, the date plus 90 days"
    else bad "the Release carries Valid-Until, the date plus 90 days ($vu)"; fi
    expect "verify passes it with 60 days asked for" python3 "$PY" verify --repo "$R" --min-valid-days 60
    refuse "verify refuses it once expired" python3 "$PY" verify --repo "$R" --now "$((NOW + 91 * 86400))"
    refuse "verify refuses it 31 days later when 60 are asked for" python3 "$PY" verify --repo "$R" --min-valid-days 60 --now "$((NOW + 31 * 86400))"
    # the dates are the build's own clock: nothing in the future, nothing valid longer than the decided 90 days
    python3 "$PY" verify --repo "$R" --now "$((NOW - 3600))" > "$T/fut.out" 2>&1
    if grep -q 'dated in the future' "$T/fut.out"; then ok "verify refuses a Release dated an hour ahead of the clock"; else bad "verify refuses a Release dated an hour ahead of the clock"; fi
    expect "  and passes one five minutes ahead (clock skew)" python3 "$PY" verify --repo "$R" --now "$((NOW - 300))"
    cp -r "$R" "$T/repo-long"
    sed -i "s/^Valid-Until: .*/Valid-Until: $(LC_ALL=C date -u -d "@$((NOW + 200 * 86400))" '+%a, %d %b %Y %H:%M:%S UTC')/" "$T/repo-long/dists/stable/Release"
    python3 "$PY" verify --repo "$T/repo-long" > "$T/long.out" 2>&1
    if grep -q 'more than 90 days ahead' "$T/long.out"; then ok "verify refuses a Valid-Until 200 days ahead"; else bad "verify refuses a Valid-Until 200 days ahead"; fi
    refuse "build refuses --valid-days 91" python3 "$PY" build --debs "$D" --out "$T/repo-91" --instance termux.island --valid-days 91
    SOURCE_DATE_EPOCH=86400 python3 "$PY" build --debs "$D" --out "$T/repo-sde" --instance termux.island >/dev/null 2>&1
    if ! grep -q '^Date: .* 1970 ' "$T/repo-sde/dists/stable/Release" && python3 "$PY" verify --repo "$T/repo-sde" >/dev/null 2>&1; then ok "SOURCE_DATE_EPOCH is not the Release Date"; else bad "SOURCE_DATE_EPOCH is not the Release Date"; fi
    cp -r "$R" "$T/repo-ln"; ln -s pool "$T/repo-ln/pool2"
    python3 "$PY" verify --repo "$T/repo-ln" > "$T/ln.out" 2>&1
    if grep -q 'pool2 is a symbolic link' "$T/ln.out"; then ok "verify refuses a symlinked directory in the repository"; else bad "verify refuses a symlinked directory in the repository"; fi
    cp -r "$R" "$T/repo-nv"; sed -i '/^Valid-Until: /d' "$T/repo-nv/dists/stable/Release"
    python3 "$PY" verify --repo "$T/repo-nv" > "$T/nv.out" 2>&1
    if grep -q 'Release has no Valid-Until' "$T/nv.out"; then ok "verify refuses a Release without Valid-Until"; else bad "verify refuses a Release without Valid-Until"; fi
    mkdir -p "$T/b3"; R3="$T/b3/repo"
    python3 "$PY" build --debs "$D" --out "$R3" --instance termux.island --date "$((NOW - 40 * 86400))" >/dev/null 2>&1
    mkbuilt "$R3"; touch "$R3/dists/stable/InRelease" "$R3/dists/stable/Release.gpg"
    refuse "a Release with 50 days left fails the 60 asked for" python3 "$PY" verify --repo "$R3" --min-valid-days 60
    expect "redate" python3 "$PY" redate --repo "$R3"
    expect "  after it the repository verifies with 60 days asked for" python3 "$PY" verify --repo "$R3" --min-valid-days 60
    if [ ! -e "$R3/dists/stable/InRelease" ] && [ ! -e "$R3/dists/stable/Release.gpg" ]; then ok "  the old signatures are gone"; else bad "  the old signatures are gone"; fi
    if [ "$(sed -n 's/^release_sha256: //p' "$T/b3/REPO-BUILT")" = "$(sha256sum "$R3/dists/stable/Release" | cut -d' ' -f1)" ]; then ok "  REPO-BUILT names the new Release"; else bad "  REPO-BUILT names the new Release"; fi
    sed -i 's/^release_sha256: .*/release_sha256: 0000/' "$T/b3/REPO-BUILT"
    python3 "$PY" redate --repo "$R3" >/dev/null 2>&1
    mkverified "$R3"; python3 "$PY" redate --repo "$R3" >/dev/null 2>&1
    if [ "$(sed -n 's/^release_sha256: //p' "$T/b3/REPO-VERIFIED")" = "$(sha256sum "$R3/dists/stable/Release" | cut -d' ' -f1)" ]; then ok "  a REPO-VERIFIED that named the old Release names the new one"; else bad "  a REPO-VERIFIED that named the old Release names the new one"; fi
    if grep -qx 'release_sha256: 0000' "$T/b3/REPO-BUILT"; then ok "  a REPO-BUILT that named another Release is left as it was"; else bad "  a REPO-BUILT that named another Release is left as it was"; fi

    # a control file cannot write into the index: the index's own fields and any field named twice are refused
    for f in "Filename: pool/main/a/alpha/evil.deb" "Size: 1" "MD5sum: 0" "SHA1: 0" "SHA256: 0" "SHA512: 0" "Description-md5: 0" \
             "filename: x" "Depends: alpha" "depends: alpha"; do
        B="$T/debs-bad.$RANDOM"; mkdir -p "$B"
        if [ "${f%%:*}" = Depends ] || [ "${f%%:*}" = depends ]; then mkdeb "$B" evil 1.0 aarch64 "Depends: beta"$'\n'"$f"
        else mkdeb "$B" evil 1.0 aarch64 "$f"; fi
        refuse "a control file with '${f%%:*}' (an index field or a second one) is refused" \
            python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$B" --out "$B/repo" --instance termux.island
    done
    B="$T/debs-latin1"; mkdir -p "$B"; mkdeb "$B" latin 1.0 aarch64 "Homepage: caf$(printf '\351')"
    python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$B" --out "$B/repo" --instance termux.island > "$T/latin.out" 2>&1; rc=$?
    if [ "$rc" = 1 ] && grep -q 'not UTF-8' "$T/latin.out" && ! grep -q Traceback "$T/latin.out"; then ok "a control file that is not UTF-8 is refused in one line, no traceback"
    else bad "a control file that is not UTF-8 is refused in one line, no traceback"; fi

    if command -v gpg >/dev/null 2>&1 && command -v gpgv >/dev/null 2>&1; then
        # gpg's agent socket path has a length limit: a short home
        GH="$(mktemp -d /tmp/orp.XXXXXX)"; chmod 700 "$GH"
        trap 'gpgconf --homedir "$GH" --kill all >/dev/null 2>&1; rm -rf "$T" "$GH"' EXIT
        gpg --homedir "$GH" --batch --quiet --pinentry-mode loopback --passphrase test-pass \
            --quick-generate-key "test profile repo" ed25519 sign 1d >/dev/null 2>&1
        FPR="$(gpg --homedir "$GH" --batch --with-colons --list-secret-keys 2>/dev/null | awk -F: '$1 == "fpr" { print $10; exit }')"
        S="$REPO/opsbook/opsbook-repo-sign.sh"
        if [ -z "$FPR" ]; then
            echo "  [SKIP] no throwaway key could be made: signing is not tested"
        else
            # only a repository this machine verified (REPO-VERIFIED) or built (REPO-BUILT; Q1 (b)) is signed
            refuse "sign refuses a repository without a record" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            mkbuilt "$R" some-runner
            refuse "sign refuses a local build made on another host" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            mkbuilt "$R" "" failed
            refuse "sign refuses a local build whose checks did not pass" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            mkbuilt "$R"; sed -i 's/^release_sha256: .*/release_sha256: 0000/' "$T/b1/REPO-BUILT"
            refuse "sign refuses a Release that is not the built one" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            mkbuilt "$R" "" passed yes
            refuse "sign refuses a build from a changed tree (fork_dirty: yes)" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            sed -i '/^fork_dirty: /d' "$T/b1/REPO-BUILT"
            refuse "  and one whose record does not say fork_dirty at all" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            # a REPO-VERIFIED that is there is the record read: a bad one is refused, never passed over for a good REPO-BUILT
            mkbuilt "$R"; mkverified "$R" some-runner
            refuse "sign refuses a bad REPO-VERIFIED beside a good REPO-BUILT" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            ln -sf /nonexistent "$T/b1/REPO-VERIFIED"
            refuse "  and a dangling REPO-VERIFIED link beside it" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            rm -f "$T/b1/REPO-VERIFIED" "$T/b1/REPO-BUILT"
            mkverified "$R" some-runner
            refuse "sign refuses a record written on another host" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            mkverified "$R" "" failed
            refuse "sign refuses a record whose checks did not pass" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            mkverified "$R"; sed -i 's/^release_sha256: .*/release_sha256: 0000/' "$T/b1/REPO-VERIFIED"
            refuse "sign refuses a Release that is not the verified one" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            mkverified "$R" "" passed 7 someone/termux-generator
            refuse "sign refuses a record that names another repository" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            mkverified "$R" "" passed ""
            refuse "sign refuses a record that names no run" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            ln -sf /dev/null "$T/b1/REPO-VERIFIED"
            refuse "sign refuses a record that is a link" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            rm -f "$T/b1/REPO-VERIFIED"
            mkdir -p "$T/b4"; R4="$T/b4/repo"
            python3 "$PY" build --debs "$D" --out "$R4" --instance termux.island --date "$((NOW - 40 * 86400))" >/dev/null 2>&1
            mkverified "$R4"
            refuse "sign refuses a Release with fewer than 60 days left" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R4"
            refuse "  and none of those left an InRelease" test -e "$R/dists/stable/InRelease" -o -e "$R4/dists/stable/InRelease"
            mkverified "$R"; mkverified "$R2"
            expect "without the passphrase: lists, signs nothing" "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            refuse "  and left no InRelease" test -e "$R/dists/stable/InRelease"
            # every child the script starts is recorded with whether the passphrase's VALUE was anywhere in its
            # environment; the caller exports PASS and REPO_PASS too, the names a copy in the script could take
            mkdir -p "$T/spy"
            for tool in gpg gpgconf python3 sha256sum; do
                real="$(command -v "$tool")"
                printf '#!/bin/sh\nif env | grep -q "test-pass"; then echo "%s saw it" >> "%s/spy.log"; else echo "%s clean" >> "%s/spy.log"; fi\nexec "%s" "$@"\n' \
                    "$tool" "$T" "$tool" "$T" "$real" > "$T/spy/$tool"; chmod +x "$T/spy/$tool"
            done
            expect "sign" env PATH="$T/spy:$PATH" OPSBOOK_REPO_SIGN_PASS=test-pass PASS=preset REPO_PASS=preset "$S" --gnupghome "$GH" --key "$FPR" --repo "$R"
            if [ "$(grep -c 'gpg clean' "$T/spy.log" 2>/dev/null)" -ge 3 ] && ! grep -q 'saw it' "$T/spy.log"; then ok "  no child of the script had the passphrase in its environment"
            else bad "  no child of the script had the passphrase in its environment ($(grep -c 'saw it' "$T/spy.log" 2>/dev/null) saw it)"; fi
            if [ "$(tail -n 1 "$T/spy.log")" = "gpgconf clean" ]; then ok "  and the home's daemons are stopped last"; else bad "  and the home's daemons are stopped last"; fi
            mkdir -p "$T/b6"; R6="$T/b6/repo"
            python3 "$PY" build --debs "$D" --out "$R6" --instance termux.island --date "$NOW" >/dev/null 2>&1; mkbuilt "$R6"
            if env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R6" 2>&1 | grep -q 'on its REPO-BUILT'; then
                ok "sign signs a local build beside REPO-BUILT (Q1 (b)) and says which record"; else bad "sign signs a local build beside REPO-BUILT (Q1 (b)) and says which record"; fi
            # a Release that changes between the check and the signatures: gpg is wrapped to change it at the detached one
            mkdir -p "$T/b5" "$T/race"; R5="$T/b5/repo"
            python3 "$PY" build --debs "$D" --out "$R5" --instance termux.island --date "$NOW" >/dev/null 2>&1; mkverified "$R5"
            printf '#!/bin/sh\ncase " $* " in *" --detach-sign "*) echo "X-Late: 1" >> "%s/dists/stable/Release" ;; esac\nexec "%s" "$@"\n' "$R5" "$(command -v gpg)" > "$T/race/gpg"; chmod +x "$T/race/gpg"
            refuse "sign fails when the Release changes while it is signed" env PATH="$T/race:$PATH" OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R5"
            refuse "  and leaves no signature behind" test -e "$R5/dists/stable/InRelease" -o -e "$R5/dists/stable/Release.gpg"
            expect "export the public key" "$S" --gnupghome "$GH" --key "$FPR" --export-key "$T/pub.gpg"
            expect "verify with the keyring" python3 "$REPO/opsbook/opsbook-repo.py" verify --repo "$R" --keyring "$T/pub.gpg"
            expect "the exported key passes the build's option check" opt "$URL" "$T/pub.gpg"
            refuse "a wrong passphrase" env OPSBOOK_REPO_SIGN_PASS=wrong "$S" --gnupghome "$GH" --key "$FPR" --repo "$R2"
            chmod 755 "$GH"
            refuse "a GnuPG home that is not 0700" env OPSBOOK_REPO_SIGN_PASS=test-pass "$S" --gnupghome "$GH" --key "$FPR" --repo "$R2"
            chmod 700 "$GH"
            # publishing, with rsync replaced by a recorder: nothing leaves the machine
            mkdir -p "$T/bin"; printf '#!/bin/sh\necho "$@" >> "%s/rsync.calls"\n' "$T" > "$T/bin/rsync"; chmod +x "$T/bin/rsync"
            PUBL="$REPO/opsbook/opsbook-repo-publish.sh"
            pub() { PATH="$T/bin:$PATH" "$PUBL" "$@"; }
            refuse "publish refuses an unsigned repository" pub --repo "$R2" --keyring "$T/pub.gpg" --dest host:/srv/repo/termux.island
            refuse "publish refuses the other profile's path" pub --repo "$R" --keyring "$T/pub.gpg" --dest host:/srv/repo/termux.knox
            refuse "publish refuses a destination with .." pub --repo "$R" --keyring "$T/pub.gpg" --dest host:/srv/../termux.island
            refuse "publish refuses a host that starts with a dash" pub --repo "$R" --keyring "$T/pub.gpg" --dest -host:/srv/repo/termux.island
            refuse "publish refuses another key" pub --repo "$R" --keyring "$T/key.gpg" --dest host:/srv/repo/termux.island
            refuse "  and none of those reached rsync" test -e "$T/rsync.calls"
            expect "publish without --apply runs" pub --repo "$R" --keyring "$T/pub.gpg" --dest host:/srv/repo/termux.island
            if [ "$(grep -c -- '--dry-run' "$T/rsync.calls" 2>/dev/null)" = 3 ] && [ "$(wc -l < "$T/rsync.calls")" = 3 ]; then ok "  as three dry runs"; else bad "  as three dry runs"; fi
            rm -f "$T/rsync.calls"
            expect "publish --apply runs" pub --repo "$R" --keyring "$T/pub.gpg" --dest host:/srv/repo/termux.island --apply
            if [ "$(grep -c -- '--dry-run' "$T/rsync.calls" 2>/dev/null)" = 0 ] && head -n 1 "$T/rsync.calls" | grep -q '/pool host:/srv/repo/termux.island/$'; then ok "  the pool first, no dry run"; else bad "  the pool first, no dry run"; fi
            if [ "$(grep -c -- '--delete' "$T/rsync.calls")" = 1 ] && tail -n 1 "$T/rsync.calls" | grep -q -- '--delete .*--filter=P /repo-key.gpg --filter=P /index.html --filter=P /robots.txt'; then
                ok "  the one deleting pass protects repo-key.gpg, index.html and robots.txt"
            else bad "  the one deleting pass protects repo-key.gpg, index.html and robots.txt"; fi
            cp -r "$R" "$T/repo-s"; sed -i 's/^Label: .*/Label: changed/' "$T/repo-s/dists/stable/Release"
            refuse "verify sees a Release changed after signing" python3 "$REPO/opsbook/opsbook-repo.py" verify --repo "$T/repo-s" --keyring "$T/pub.gpg"
        fi
    else
        echo "  [SKIP] gpg or gpgv not on PATH: signing is not tested"
    fi
fi

# --- 4. opsbook-repo-verify.sh: a workflow run's repository checked before signing (gh stubbed, a local hub) ----------
echo "verify a workflow run:"
if ! command -v ar >/dev/null 2>&1 || ! command -v git >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
    echo "  [SKIP] ar, git or jq missing: the verifier is not tested"
else
    V="$T/v"; mkdir -p "$V/bin"
    VER="$REPO/opsbook/opsbook-repo-verify.sh"
    PIN=bitthief/termux-generator
    HUB=ssh://opsbook/code/termux-generator.git
    TPIN=89abcdef0123456789abcdef0123456789abcdef
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGq7cJ5c0b8yX1Vb0m4bW5mQx2b2Wc8m0N0rJ8Vt9wQ1 test@example\n' > "$V/key.pub"
    printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOtherKeyOtherKeyOtherKeyOtherKeyOtherKey0001 other@example\n' > "$V/other.pub"
    printf 'repository key bytes\n' > "$V/repo-key.gpg"; printf 'another key\n' > "$V/other-key.gpg"
    # the hub (reached by the pinned URL through insteadOf in the clone) and a clone of it: the run's commit carries
    # packages.list (alpha, beta) and the termux-packages pin
    git init -q --bare "$V/hub.git"
    git -c init.defaultBranch=main init -q "$V/clone"
    git -C "$V/clone" config "url.$V/hub.git.insteadOf" "$HUB"
    mkdir -p "$V/clone/opsbook"; printf '# test\nalpha\nbeta  # a comment\n' > "$V/clone/opsbook/packages.list"
    echo "$TPIN" > "$V/clone/opsbook/termux-packages.pin"
    git -C "$V/clone" add opsbook/packages.list opsbook/termux-packages.pin
    git -C "$V/clone" -c user.name=t -c user.email=t@example -c commit.gpgsign=false commit -q -m one
    git -C "$V/clone" remote add origin "$HUB"; git -C "$V/clone" push -q origin HEAD:refs/heads/main
    SHA1="$(git -C "$V/clone" rev-parse HEAD)"
    printf 'zeta\n' >> "$V/clone/opsbook/packages.list"
    git -C "$V/clone" -c user.name=t -c user.email=t@example -c commit.gpgsign=false commit -q -am two
    git -C "$V/clone" push -q origin HEAD:refs/heads/main
    SHA2="$(git -C "$V/clone" rev-parse HEAD)"
    git -C "$V/clone" checkout -q --detach "$SHA1"
    # a commit that only GitHub has: on the clone, never pushed to the hub
    git -C "$V/clone" -c user.name=t -c user.email=t@example -c commit.gpgsign=false commit -q --allow-empty -m github-only
    SHA3="$(git -C "$V/clone" rev-parse HEAD)"; git -C "$V/clone" checkout -q --detach "$SHA1"
    printf 'AUTHORIZED_KEY=%s\nISLAND_USER=11\nKNOX_USER=12\nISLAND_PORT=8122\nKNOX_PORT=8123\nREPO_URL_BASE=https://pkg.example.org\nREPO_KEY=%s\n' \
        "$V/key.pub" "$V/repo-key.gpg" > "$V/clone/opsbook/local.conf"
    # the three debs that carry the machine's choices, as the build lays them out
    mkprof() { # mkprof <dir> <instance> <user> <port> <key file> <url> <repo key>
        local out="$1" pre="data/user/$3/$2/files/usr" d
        mkdir -p "$out"; cp "$D"/alpha_*.deb "$D"/beta_*.deb "$out"/
        for pkg in bash apt termux-keyring; do
            d="$(mktemp -d "$V/deb.XXXXXX")"; mkdir -p "$d/c" "$d/d/$pre/etc"
            case "$pkg" in
                bash) { echo "# termux-generator: key-only SSH server"; echo "while IFS= read -r __tg_key; do :; done <<'__TG_KEYS__'"
                        cat "$5"; echo "__TG_KEYS__"; echo "echo 'Port $4'"; echo "echo 'ListenAddress 127.0.0.1'"; } > "$d/d/$pre/etc/bash.bashrc" ;;
                apt) mkdir -p "$d/d/$pre/etc/apt"; { echo "# own repository"; echo "deb $6 stable main"; } > "$d/d/$pre/etc/apt/sources.list" ;;
                termux-keyring) mkdir -p "$d/d/$pre/share/termux-keyring" "$d/d/$pre/etc/apt/trusted.gpg.d"
                    cp "$7" "$d/d/$pre/share/termux-keyring/opsbook-profile-repo.gpg"
                    ln -s "/$pre/share/termux-keyring/opsbook-profile-repo.gpg" "$d/d/$pre/etc/apt/trusted.gpg.d/opsbook-profile-repo.gpg" ;;
            esac
            { echo "Package: $pkg"; echo "Version: 1.0"; echo "Architecture: aarch64"; echo "Maintainer: test"; echo "Description: $pkg"; } > "$d/c/control"
            tar -C "$d/c" -cJf "$d/control.tar.xz" ./control; tar -C "$d/d" -cJf "$d/data.tar.xz" .
            echo "2.0" > "$d/debian-binary"; (cd "$d" && ar rc "$out/${pkg}_1.0_aarch64.deb" debian-binary control.tar.xz data.tar.xz)
        done
    }
    mktar() { # mktar <debs> <instance> <tar> [fork commit] [pin] [tamper]: repo/ and BUILDINFO, as the workflow tars them
        local b; b="$(mktemp -d "$V/b.XXXXXX")"
        python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$1" --out "$b/repo" --instance "$2" >/dev/null 2>&1
        { echo "fork_commit: ${4:-$SHA1}"; echo "${2##*.}.termux_packages_commit: ${5:-$TPIN}"; } > "$b/BUILDINFO"
        if [ -n "${6:-}" ]; then f="$(find "$b/repo/pool" -name 'alpha_*.deb' | head -n 1)"; printf 'x' >> "$f"; fi
        tar -C "$b" -cf "$3" BUILDINFO repo
    }
    art() { local a; a="$(mktemp -d "$V/art.XXXXXX")"; cp "$1" "$a/repo.tar"; echo "$a"; }
    mkprof "$V/d-good" termux.island 11 8122 "$V/key.pub" https://pkg.example.org/termux.island "$V/repo-key.gpg"
    mktar "$V/d-good" termux.island "$V/good.tar"; GOOD="$(art "$V/good.tar")"
    # gh: the API's answer is GH_JSON run through the script's own --jq expression by the real jq; the artifact is
    # copied from GH_ART; attestation verify answers GH_ATTEST; every call is logged to GH_LOG
    cat > "$V/bin/gh" <<'GH'
#!/bin/sh
printf '%s\n' "$*" >> "$GH_LOG"
case "$1 $2" in
  "api repos/"*) shift 2; while [ $# -gt 0 ]; do [ "$1" = --jq ] && expr="$2"; shift; done; printf '%s' "$GH_JSON" | jq -r "$expr" ;;
  "run download") while [ $# -gt 0 ]; do [ "$1" = -D ] && dest="$2"; shift; done; cp -a "$GH_ART"/. "$dest"/ ;;
  "attestation verify") echo '[]'; exit "${GH_ATTEST:-0}" ;;
  *) echo "gh stub: $*" >&2; exit 9 ;;
esac
GH
    chmod +x "$V/bin/gh"
    rj() { # rj [jq filter] [commit]: the API's run object, a passing one changed by the filter
        jq -cn --arg pin "$PIN" --arg sha "${2:-$SHA1}" '{path: ".github/workflows/opsbook-build.yml", event: "schedule", head_branch: "main",
            head_repository: {full_name: $pin}, status: "completed", conclusion: "success", head_sha: $sha}' | jq -c "${1:-.}"
    }
    vn=0
    vrun() { # vrun <json> <artifact dir> [attest rc] [profile] [extra args...]: the verifier against the stubs; output in $V/out.txt
        vn=$((vn + 1)); VOUT="$V/out$vn"; : > "$V/gh.log"
        local j="$1" a="$2" rc="${3:-0}" prof="${4:-island}"; shift 4 2>/dev/null || shift $#
        PATH="$V/bin:$PATH" GH_LOG="$V/gh.log" GH_JSON="$j" GH_ART="$a" GH_ATTEST="$rc" \
            "$VER" --run-id 5 --profile "$prof" --out "$VOUT" --clone "$V/clone" "$@" > "$V/out.txt" 2>&1
    }
    vrefuse() { # vrefuse <name> <the message's fragment> <vrun args...>: refused, and by the check the case is about
        local name="$1" frag="$2"; shift 2
        if vrun "$@"; then bad "$name (passed)"
        elif grep -q -F -- "$frag" "$V/out.txt"; then ok "$name"
        else bad "$name (refused for another reason: $(grep '\[!\]' "$V/out.txt" | tail -n 1))"; fi
    }
    expect "a run that passes every check is verified" vrun "$(rj)" "$GOOD"
    rec="$VOUT/REPO-VERIFIED"
    if [ -f "$rec" ] && grep -qx 'checks: passed' "$rec" && grep -qx "verified_on: $(hostname)" "$rec" && grep -qx 'run_id: 5' "$rec" \
        && grep -qx "head_sha: $SHA1" "$rec" && grep -qx "gh_repo: $PIN" "$rec" && grep -qx 'behind_hub_main: 1' "$rec" \
        && grep -qx "release_sha256: $(sha256sum "$VOUT/repo/dists/stable/Release" | cut -d' ' -f1)" "$rec"; then
        ok "  REPO-VERIFIED names the check, this host, the repository, the run, its commit, its age and the Release"
    else bad "  REPO-VERIFIED names the check, this host, the repository, the run, its commit, its age and the Release"; fi
    ghl() { grep -q -F -- "$1" "$V/gh.log"; }
    if ghl "api repos/$PIN/actions/runs/5 --jq"; then ok "  gh: the run read from the API by id"; else bad "  gh: the run read from the API by id"; fi
    if ghl "run download 5 -R $PIN -n opsbook-island-repo -D "; then ok "  gh: the profile's artifact downloaded by run id"; else bad "  gh: the profile's artifact downloaded by run id"; fi
    att="$(grep '^attestation verify' "$V/gh.log")"; attok=1
    for want in "-R $PIN" "--signer-workflow $PIN/.github/workflows/opsbook-build.yml" "--source-ref refs/heads/main" \
        "--source-digest $SHA1" "--deny-self-hosted-runners" "/download/repo.tar"; do
        case "$att " in *"$want "*) ;; *) attok=0; echo "      missing: $want" ;; esac
    done
    case "$att" in *--bundle*|*--custom-trusted-root*|*--cert-oidc-issuer*) attok=0; echo "      a trust option that must not be there" ;; esac
    if [ "$attok" = 1 ]; then ok "  gh: attestation verify with the repository, signer workflow, source ref, the run's commit, no self-hosted runner, no own trust root"
    else bad "  gh: attestation verify with the repository, signer workflow, source ref, the run's commit, no self-hosted runner, no own trust root"; fi
    # the run: each case differs from a passing one in one field, and the message names that field's check
    vrefuse "another workflow file" "workflow '.github/workflows/other.yml'" "$(rj '.path=".github/workflows/other.yml"')" "$GOOD"
    vrefuse "a pull_request run" "event 'pull_request'" "$(rj '.event="pull_request"')" "$GOOD"
    vrefuse "a workflow_run run" "event 'workflow_run'" "$(rj '.event="workflow_run"')" "$GOOD"
    vrefuse "a run on another branch" "branch 'dev'" "$(rj '.head_branch="dev"')" "$GOOD"
    vrefuse "a run from a fork" "built from 'someone/termux-generator'" "$(rj '.head_repository.full_name="someone/termux-generator"')" "$GOOD"
    vrefuse "a run whose head_repository is null" "built from '-'" "$(rj '.head_repository=null')" "$GOOD"
    vrefuse "a run still in progress" "status 'in_progress'" "$(rj '.status="in_progress"')" "$GOOD"
    vrefuse "a failed run" "conclusion 'failure'" "$(rj '.conclusion="failure"')" "$GOOD"
    vrefuse "a run with no commit" "no commit id" "$(rj '.head_sha=null')" "$GOOD"
    vrefuse "a fork's name as --gh-repo" "only $PIN is verified" "$(rj)" "$GOOD" 0 island --gh-repo someone/termux-generator
    vrefuse "a commit that only GitHub has" "is not on the hub's main" "$(rj . "$SHA3")" "$GOOD"
    # the clone's own origin pointing elsewhere does not matter: the hub is fetched by its pinned URL
    git -C "$V/clone" remote set-url origin https://github.com/$PIN.git
    expect "  the hub is fetched by its pinned URL, whatever origin is" vrun "$(rj)" "$GOOD"
    git -C "$V/clone" remote set-url origin "$HUB"
    vrefuse "a failed attestation" "gh attestation verify failed" "$(rj)" "$GOOD" 1
    EXTRA="$(art "$V/good.tar")"; echo x > "$EXTRA/notes.txt"
    vrefuse "an artifact with another file beside repo.tar" "expected the one regular file repo.tar" "$(rj)" "$EXTRA"
    LB="$(mktemp -d "$V/l.XXXXXX")"; mkdir -p "$LB/repo"; echo x > "$LB/BUILDINFO"; ln -s /etc/passwd "$LB/repo/link"; tar -C "$LB" -cf "$V/link.tar" BUILDINFO repo
    vrefuse "a repo.tar with a symbolic link" "neither a file nor a folder" "$(rj)" "$(art "$V/link.tar")"
    DB="$(mktemp -d "$V/d.XXXXXX")"; mkdir -p "$DB/repo"; echo y > "$DB/evil"; echo x > "$DB/BUILDINFO"; tar -C "$DB" -cf "$V/dots.tar" BUILDINFO repo evil
    vrefuse "a repo.tar with a path outside repo/" "a path other than BUILDINFO and repo/" "$(rj)" "$(art "$V/dots.tar")"
    python3 -I -c 'import io, sys, tarfile
t = tarfile.open(sys.argv[1], "w")
for n in ("BUILDINFO", "repo/", "repo/../evil2"):
    i = tarfile.TarInfo(n); i.type = tarfile.DIRTYPE if n.endswith("/") else tarfile.REGTYPE; d = b"" if i.isdir() else b"x"; i.size = len(d)
    t.addfile(i, io.BytesIO(d))
t.close()' "$V/dotdot.tar"
    vrefuse "a repo.tar with a repo/../ path" "a .. path" "$(rj)" "$(art "$V/dotdot.tar")"
    refuse "  and nothing landed beside the output folder" test -e "$V/evil2" -o -e "$V/evil"
    NB="$(mktemp -d "$V/n.XXXXXX")"; tar -C "$NB" -xf "$V/good.tar"; tar -C "$NB" -cf "$V/nobi.tar" repo
    vrefuse "a repo.tar without BUILDINFO" "no BUILDINFO" "$(rj)" "$(art "$V/nobi.tar")"
    mktar "$V/d-good" termux.island "$V/tamper.tar" "" "" tamper
    vrefuse "a pool file changed after the index was made" "does not verify" "$(rj)" "$(art "$V/tamper.tar")"
    mkprof "$V/d-knox" termux.knox 12 8123 "$V/key.pub" https://pkg.example.org/termux.knox "$V/repo-key.gpg"
    mktar "$V/d-knox" termux.knox "$V/knox.tar"
    vrefuse "the other profile's repository" "Codename is not 'island'" "$(rj)" "$(art "$V/knox.tar")"
    expect "  which verifies as knox" vrun "$(rj)" "$(art "$V/knox.tar")" 0 knox
    if grep -q -F -- "-n opsbook-knox-repo " "$V/gh.log"; then ok "  and downloads knox's artifact"; else bad "  and downloads knox's artifact"; fi
    vrefuse "packages.list at the run's commit names a package the repository lacks" "lacks: zeta" "$(rj . "$SHA2")" "$(art "$V/good.tar")"
    # the inputs a repository variable or a dispatch input could change without a commit
    mktar "$V/d-good" termux.island "$V/fc.tar" "$SHA2"
    vrefuse "BUILDINFO from another commit" "fork_commit is not the run's commit" "$(rj)" "$(art "$V/fc.tar")"
    mktar "$V/d-good" termux.island "$V/pin.tar" "" 0000000000000000000000000000000000000000
    vrefuse "a termux-packages pin other than the committed one" "termux_packages_commit is not the pin" "$(rj)" "$(art "$V/pin.tar")"
    for c in "key:$V/other.pub:8122:11:https://pkg.example.org/termux.island:$V/repo-key.gpg:authorized keys" \
             "port:$V/key.pub:9999:11:https://pkg.example.org/termux.island:$V/repo-key.gpg:Port" \
             "user:$V/key.pub:8122:13:https://pkg.example.org/termux.island:$V/repo-key.gpg:no /data/user/11/termux.island" \
             "url:$V/key.pub:8122:11:https://evil.example.org/termux.island:$V/repo-key.gpg:sources.list says" \
             "repo key:$V/key.pub:8122:11:https://pkg.example.org/termux.island:$V/other-key.gpg:opsbook-profile-repo.gpg is not"; do
        IFS=: read -r what k port user url1 url2 rk frag <<< "$c"
        mkprof "$V/d-$user-$port-${what// /}" termux.island "$user" "$port" "$k" "$url1:$url2" "$rk"
        mktar "$V/d-$user-$port-${what// /}" termux.island "$V/in.tar"
        vrefuse "a build with another $what" "the build's inputs are not this machine's" "$(rj)" "$(art "$V/in.tar")"
        if grep -q -F -- "$frag" "$VOUT/inputs.log"; then ok "  named: $frag"; else bad "  named: $frag ($(head -n 1 "$VOUT/inputs.log"))"; fi
    done
    # a second marker after the block (a key file whose lines would close it): the deb is refused
    mkprof "$V/d-marker" termux.island 11 8122 "$V/key.pub" https://pkg.example.org/termux.island "$V/repo-key.gpg"
    dm="$(mktemp -d "$V/dm.XXXXXX")"; ( cd "$dm" && ar x "$V/d-marker/bash_1.0_aarch64.deb" && mkdir d && tar -C d -xJf data.tar.xz )
    echo "__TG_KEYS__" >> "$dm/d/data/user/11/termux.island/files/usr/etc/bash.bashrc"
    ( cd "$dm" && tar -C d -cJf data.tar.xz . && rm -f "$V/d-marker/bash_1.0_aarch64.deb" && ar rc "$V/d-marker/bash_1.0_aarch64.deb" debian-binary control.tar.xz data.tar.xz )
    mktar "$V/d-marker" termux.island "$V/marker.tar"
    vrefuse "a bash.bashrc with a third __TG_KEYS__ marker" "the build's inputs are not this machine's" "$(rj)" "$(art "$V/marker.tar")"
    if grep -q -F -- "3 __TG_KEYS__ marker(s)" "$VOUT/inputs.log"; then ok "  named: the marker count"; else bad "  named: the marker count ($(head -n 1 "$VOUT/inputs.log"))"; fi
    git -C "$V/clone" checkout -q --detach "$SHA1"; git -C "$V/clone" rm -q --cached opsbook/termux-packages.pin
    git -C "$V/clone" -c user.name=t -c user.email=t@example -c commit.gpgsign=false commit -q -m nopin
    SHA4="$(git -C "$V/clone" rev-parse HEAD)"; git -C "$V/clone" push -q -f origin HEAD:refs/heads/main
    mktar "$V/d-good" termux.island "$V/np.tar" "$SHA4"
    vrefuse "a commit with no termux-packages pin" "no termux-packages pin committed" "$(rj . "$SHA4")" "$(art "$V/np.tar")"
    mkdir -p "$V/full"; echo x > "$V/full/x"
    refuse "an output folder that is not empty" env PATH="$V/bin:$PATH" GH_LOG="$V/gh.log" GH_JSON="$(rj)" GH_ART="$GOOD" "$VER" --run-id 5 --profile island --out "$V/full" --clone "$V/clone"
    refuse "a run id that is not a number" env PATH="$V/bin:$PATH" GH_LOG="$V/gh.log" GH_JSON="$(rj)" GH_ART="$GOOD" "$VER" --run-id '5;id' --profile island --out "$V/o-x" --clone "$V/clone"
fi

echo "$FAILS failure(s)"
[ "$FAILS" -eq 0 ]

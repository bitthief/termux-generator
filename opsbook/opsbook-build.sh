#!/usr/bin/env bash
# opsbook-build.sh - build the opsbook Termux profiles (Island, Knox) with this fork of termux-generator:
# a key-only sshd from --authorized-key, a package name and a user path per profile, aarch64 only, and
# checks on what came out (package names, the user path in the dex, the bootstrap's bash.bashrc).
#
# With --repo-url-base and --repo-key each profile is its own package source: the bootstrap's apt and pkg name
# <base>/<package name> and trust the one key, the debs of the build (and of --packages) are kept, and an UNSIGNED
# apt repository is laid out in <out>/<profile>/repo. Signing is opsbook-repo-sign.sh, publishing a step of its own;
# every package has its prefix compiled in, so the two profiles never share a repository.
#
# The APKs are signed with termux-app's committed debug key (its public test keystore): they are named
# *-debugsigned.apk and anyone holding that key could ship an update over them. opsbook-sign.sh re-signs
# them with your own keystore; until then they are for a test install only.
#
# The values that belong to one installation (the key, the Android user ids, the ports, the repository) come from
# the command line or from opsbook/local.conf (gitignored; opsbook/local.conf.example shows it), read as data, never
# run. A flag beats the file; the user ids and the ports have no default.
#
# Runs on Linux with docker; --dry-run checks the arguments and the toolchain and prints the plan without docker,
# so it also runs in Git Bash on Windows.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

AUTHORIZED_KEY=""
ISLAND_NAME="termux.island"
KNOX_NAME="termux.knox"
ISLAND_USER=""
KNOX_USER=""
ISLAND_PORT=""
KNOX_PORT=""
LISTEN="127.0.0.1"
ONLY=""
OUT=""
MIN_FREE_GIB="60"
DRY_RUN=""
REPO_URL_BASE=""
REPO_KEY=""
PACKAGES_FILE=""
PIN=""
PIN_SOURCE=""
SOURCE_CACHE_DIR=""
PACKAGES_MIN_FREE_GIB="12"
CONFIG=""

usage() {
    cat <<'EOF'
Usage: opsbook/opsbook-build.sh --authorized-key FILE [options]

  --config FILE           the installation's values (default: opsbook/local.conf when it exists; see
                          opsbook/local.conf.example). A flag below beats the file
  --authorized-key FILE   public key(s) for the key-only sshd (plain lines: type base64 [an optional one-word comment]); required
  --island-name NAME      package name of the Island profile (default termux.island)
  --knox-name NAME        package name of the Knox profile (default termux.knox)
  --island-user UID       Android user id of the Island (work) profile; required
  --knox-user UID         Android user id of Knox's Secure Folder; required
  --island-port PORT      sshd port in the Island profile; required (not 8022: the primary Termux's)
  --knox-port PORT        sshd port in the Knox profile; required
  --listen ADDRESS        sshd listen address in both (default 127.0.0.1; reached through adb forward)
  --only island|knox      build one profile
  --out DIR               output directory (default opsbook-out/<UTC date>; must be new or empty)
  --min-free-gib N        free space required on the repo's and docker's file systems (default 60)
  --repo-url-base URL     the profiles' own package repositories: <URL>/<package name> (https, no trailing slash);
                          with --repo-key. The bootstrap then names that source alone, never upstream Termux
  --repo-key FILE         the repository key's public half, a binary keyring (opsbook-repo-sign.sh --export-key)
  --packages FILE         packages to build after the bootstrap, one name per line (# comments); kept as debs and
                          put in the repository. A package that fails is reported and the rest go on
  --packages-min-free-gib N  stop building --packages below this much free space (default 12)
  --termux-packages-commit SHA|tip  pin termux-packages to this full commit id; 'tip' builds its branch tip (the
                          second profile then takes the commit the first one got). Default: the commit in the
                          committed file opsbook/termux-packages.pin
  --source-cache-dir DIR  keep the verified source downloads here between builds, named by their sha256, and seed
                          each build from it (each file is used only where a recipe's sha256 names it)
  --dry-run               check the arguments and the toolchain, print the plan, build nothing
  -h, --help              this text

Package names: lowercase segments of letters and digits, no 'com.termux' in them (nor a part of it), no
segment 'package', 'in', 'is' or 'as' (termux-generator's own rules). The Boot plugin becomes <name>.boot.
EOF
}

die() { echo "[!] $*" >&2; exit 2; }

need_arg() { [ $# -gt 1 ] && [ -n "$2" ] && [[ $2 != -* ]] || die "option '$1' requires an argument"; }

# --- the installation's values: --config FILE, else opsbook/local.conf when it exists -------------------------------
# KEY=value lines, '#' comments and blank lines; read as data (never sourced). An unknown key or a malformed line
# stops the build rather than falling back to a default. A path is absolute or starts with ~/ (this account's home).

args=("$@")
for a in "${args[@]}"; do case "$a" in -h|--help) usage; exit 0 ;; esac; done   # the help never depends on a config
for ((ci = 0; ci < ${#args[@]}; ci++)); do
    if [ "${args[ci]}" = --config ]; then
        [ $((ci + 1)) -lt ${#args[@]} ] && [ -n "${args[ci+1]}" ] && [[ ${args[ci+1]} != -* ]] || die "option '--config' requires an argument"
        CONFIG="${args[ci+1]}"
        [ -f "$CONFIG" ] && [ -r "$CONFIG" ] || die "--config: '$CONFIG' is not a readable file"
    fi
done
[ -n "$CONFIG" ] || { [ -f "$REPO/opsbook/local.conf" ] && CONFIG="$REPO/opsbook/local.conf"; } || true

load_config() {
    local file="$1" n=0 line key val seen=" "
    while IFS= read -r line || [ -n "$line" ]; do
        n=$((n + 1))
        [[ "$line" =~ ^[[:space:]]*(#.*)?$ ]] && continue
        [[ "$line" =~ ^([A-Z_]+)=([A-Za-z0-9._/:~@+-]*)[[:space:]]*(#.*)?$ ]] \
            || die "$file:$n: not a KEY=value line (letters, digits and ._/:~@+- in the value, no quotes or spaces)"
        key="${BASH_REMATCH[1]}"; val="${BASH_REMATCH[2]}"
        [[ "$seen" != *" $key "* ]] || die "$file:$n: $key is set twice"
        seen+="$key "
        case "$key" in
            AUTHORIZED_KEY|REPO_KEY)
                # shellcheck disable=SC2088  # the literal ~/ of the file, expanded here on purpose
                if [[ "$val" == "~/"* ]]; then val="$HOME/${val#"~/"}"; fi
                [[ -z "$val" || "$val" == /* ]] || die "$file:$n: $key is an absolute path or starts with ~/" ;;
            ISLAND_NAME|KNOX_NAME|ISLAND_USER|KNOX_USER|ISLAND_PORT|KNOX_PORT|LISTEN|REPO_URL_BASE) ;;
            *) die "$file:$n: unknown key '$key' (see opsbook/local.conf.example)" ;;
        esac
        printf -v "$key" '%s' "$val"
    done < "$file"
}
[ -z "$CONFIG" ] || load_config "$CONFIG"

while [ $# -gt 0 ]; do
    case "$1" in
        --config) shift ;;   # read above
        --authorized-key) need_arg "$@"; AUTHORIZED_KEY="$2"; shift ;;
        --island-name) need_arg "$@"; ISLAND_NAME="$2"; shift ;;
        --knox-name) need_arg "$@"; KNOX_NAME="$2"; shift ;;
        --island-user) need_arg "$@"; ISLAND_USER="$2"; shift ;;
        --knox-user) need_arg "$@"; KNOX_USER="$2"; shift ;;
        --island-port) need_arg "$@"; ISLAND_PORT="$2"; shift ;;
        --knox-port) need_arg "$@"; KNOX_PORT="$2"; shift ;;
        --listen) need_arg "$@"; LISTEN="$2"; shift ;;
        --only) need_arg "$@"; ONLY="$2"; shift ;;
        --out) need_arg "$@"; OUT="$2"; shift ;;
        --min-free-gib) need_arg "$@"; MIN_FREE_GIB="$2"; shift ;;
        --repo-url-base) need_arg "$@"; REPO_URL_BASE="$2"; shift ;;
        --repo-key) need_arg "$@"; REPO_KEY="$2"; shift ;;
        --packages) need_arg "$@"; PACKAGES_FILE="$2"; shift ;;
        --packages-min-free-gib) need_arg "$@"; PACKAGES_MIN_FREE_GIB="$2"; shift ;;
        --termux-packages-commit) need_arg "$@"; PIN="$2"; shift ;;
        --source-cache-dir) need_arg "$@"; SOURCE_CACHE_DIR="$2"; shift ;;
        --dry-run) DRY_RUN=1 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown option '$1'" ;;
    esac
    shift
done

# --- arguments -------------------------------------------------------------------------------------

[ -n "$AUTHORIZED_KEY" ] || { usage >&2; die "--authorized-key is required (or AUTHORIZED_KEY in opsbook/local.conf; see opsbook/local.conf.example)"; }
[[ "$AUTHORIZED_KEY" == /* ]] || AUTHORIZED_KEY="$PWD/$AUTHORIZED_KEY"
[ -f "$AUTHORIZED_KEY" ] && [ -r "$AUTHORIZED_KEY" ] || die "--authorized-key: '$AUTHORIZED_KEY' is not a readable file"

valid_name() {
    local n="$1"
    [[ "$n" =~ ^[a-z][a-z0-9]*(\.[a-z][a-z0-9]*)+$ ]] || return 1
    [[ "$n" != *com.termux* ]] || return 1
    [[ "com.termux" != *"$n"* ]] || return 1
    local seg
    IFS=. read -ra segs <<< "$n"
    for seg in "${segs[@]}"; do
        case "$seg" in package|in|is|as) return 1 ;; esac
    done
}
valid_uid() { [[ "$1" =~ ^[0-9]{1,6}$ ]]; }
valid_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && [ "$1" -ge 1024 ] && [ "$1" -le 65535 ] && [ "$1" -ne 8022 ]; }  # 8022: the primary Termux's

valid_name "$ISLAND_NAME" || die "--island-name '$ISLAND_NAME' is not a valid package name (see --help)"
valid_name "$KNOX_NAME" || die "--knox-name '$KNOX_NAME' is not a valid package name (see --help)"
[ "$ISLAND_NAME" != "$KNOX_NAME" ] || die "the two profiles need different package names"
for v in ISLAND_USER KNOX_USER ISLAND_PORT KNOX_PORT; do
    f="--$(echo "${v%%_*}" | tr 'A-Z' 'a-z')-$(echo "${v#*_}" | tr 'A-Z' 'a-z')"
    [ -n "${!v}" ] || die "$f is required (or $v in opsbook/local.conf; see opsbook/local.conf.example)"
done
valid_uid "$ISLAND_USER" || die "--island-user must be a number"
valid_uid "$KNOX_USER" || die "--knox-user must be a number"
valid_port "$ISLAND_PORT" || die "--island-port must be a number from 1024 to 65535, not 8022 (the primary Termux's)"
valid_port "$KNOX_PORT" || die "--knox-port must be a number from 1024 to 65535, not 8022 (the primary Termux's)"
[ "$ISLAND_PORT" != "$KNOX_PORT" ] || die "the two profiles need different ports"
[[ "$LISTEN" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || [[ "$LISTEN" =~ ^[0-9A-Fa-f:]+$ ]] \
    || die "--listen must be an IPv4 or IPv6 literal"
[[ "$MIN_FREE_GIB" =~ ^[0-9]+$ ]] || die "--min-free-gib must be a number"
case "$ONLY" in ""|island|knox) ;; *) die "--only takes island or knox" ;; esac
[[ "$PACKAGES_MIN_FREE_GIB" =~ ^[0-9]+$ ]] || die "--packages-min-free-gib must be a number"
# the termux-packages pin: the committed file unless the flag names a commit, or 'tip' (the branch tip) explicitly
PIN_FILE="$REPO/opsbook/termux-packages.pin"
case "$PIN" in
    "")
        [ -f "$PIN_FILE" ] || die "no --termux-packages-commit and no committed pin ($PIN_FILE): give a commit or 'tip'"
        PIN="$(tr -d '[:space:]' < "$PIN_FILE")"
        [[ "$PIN" =~ ^[0-9a-f]{40}$ ]] || die "$PIN_FILE must hold one full commit id (40 lowercase hex digits)"
        PIN_SOURCE="opsbook/termux-packages.pin" ;;
    tip) PIN=""; PIN_SOURCE="tip (asked for)" ;;
    *)
        [[ "$PIN" =~ ^[0-9a-f]{40}$ ]] || die "--termux-packages-commit takes a full commit id (40 lowercase hex digits) or 'tip'"
        PIN_SOURCE="--termux-packages-commit" ;;
esac
if [ -n "$SOURCE_CACHE_DIR" ]; then
    [[ "$SOURCE_CACHE_DIR" == /* ]] || SOURCE_CACHE_DIR="$PWD/$SOURCE_CACHE_DIR"
    [[ "$SOURCE_CACHE_DIR" =~ ^[A-Za-z0-9._/-]+$ ]] || die "--source-cache-dir: letters, digits and ._/- only"
    case "$SOURCE_CACHE_DIR/" in
        "$REPO"/termux*) die "--source-cache-dir: build-termux.sh removes termux* at the repo's top level" ;;
    esac
fi

if [ -n "$REPO_URL_BASE" ] || [ -n "$REPO_KEY" ]; then
    [ -n "$REPO_URL_BASE" ] && [ -n "$REPO_KEY" ] || die "--repo-url-base and --repo-key come together"
    [[ "$REPO_KEY" == /* ]] || REPO_KEY="$PWD/$REPO_KEY"
fi

# --packages: names as termux-packages spells its package folders
EXTRA_PACKAGES=()
if [ -n "$PACKAGES_FILE" ]; then
    [ -f "$PACKAGES_FILE" ] && [ -r "$PACKAGES_FILE" ] || die "--packages: '$PACKAGES_FILE' is not a readable file"
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"; line="${line//[[:space:]]/}"
        [ -n "$line" ] || continue
        [[ "$line" =~ ^[a-z0-9][a-z0-9+.-]*$ ]] || die "--packages: '$line' is not a package name"
        EXTRA_PACKAGES+=("$line")
    done < "$PACKAGES_FILE"
    [ "${#EXTRA_PACKAGES[@]}" -gt 0 ] || die "--packages: '$PACKAGES_FILE' names no package"
fi

PROFILES=()
[ "$ONLY" = knox ] || PROFILES+=(island)
[ "$ONLY" = island ] || PROFILES+=(knox)

STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
[ -n "$OUT" ] || OUT="$REPO/opsbook-out/$STAMP"
[[ "$OUT" == /* ]] || OUT="$PWD/$OUT"
# build-termux.sh's cleanup removes termux*, *.apk, *.deb, *.xz and *.zip at the repo's top level
case "$OUT/" in
    "$REPO"/*)
        top="${OUT#"$REPO"/}"; top="${top%%/*}"
        case "$top" in termux*|*.apk|*.deb|*.xz|*.zip|scripts|plugins|f-droid-patches|play-store-patches|.git|.github)
            die "--out: '$top' at the repo's top level is removed or owned by build-termux.sh" ;;
        esac ;;
esac
if [ -e "$OUT" ] && [ -n "$(ls -A "$OUT" 2>/dev/null)" ]; then
    die "--out '$OUT' exists and is not empty"
fi

profile_name() { if [ "$1" = island ]; then echo "$ISLAND_NAME"; else echo "$KNOX_NAME"; fi; }
profile_user() { if [ "$1" = island ]; then echo "$ISLAND_USER"; else echo "$KNOX_USER"; fi; }
profile_port() { if [ "$1" = island ]; then echo "$ISLAND_PORT"; else echo "$KNOX_PORT"; fi; }
build_args() { # build_args <profile>: build-termux.sh's arguments for it, into BUILD_ARGS
    BUILD_ARGS=(--type f-droid --name "$(profile_name "$1")" --user-path "/data/user/$(profile_user "$1")"
        --architectures aarch64 --ssh-authorized-key "$AUTHORIZED_KEY" --ssh-port "$(profile_port "$1")"
        --ssh-listen "$LISTEN" --disable-tasker --disable-float --disable-widget --disable-api --disable-styling
        --disable-gui --disable-x11)
}

# The key file is checked by build-termux.sh itself (check_ssh_options); run the same check here so a
# dry run refuses what the build would refuse.
# shellcheck source=../scripts/termux_generator_steps.sh disable=SC1091
source <(sed -n '/^check_ssh_options() {/,/^}/p' "$REPO/scripts/termux_generator_steps.sh")
SSH_AUTHORIZED_KEYS_FILE="$AUTHORIZED_KEY" SSH_PORT="$ISLAND_PORT" SSH_LISTEN_ADDRESS="$LISTEN" check_ssh_options

# The same for the repository options, per profile (the URL ends in the package name).
profile_repo_url() { if [ -n "$REPO_URL_BASE" ]; then echo "$REPO_URL_BASE/$(profile_name "$1")"; fi; }
# shellcheck source=../scripts/termux_generator_steps.sh disable=SC1091
source <(sed -n '/^check_opsbook_repo_options() {/,/^}/p' "$REPO/scripts/termux_generator_steps.sh")
for p in "${PROFILES[@]}"; do
    OPSBOOK_REPO_URL="$(profile_repo_url "$p")" OPSBOOK_REPO_KEY="$REPO_KEY" check_opsbook_repo_options
done

# --- preflight -------------------------------------------------------------------------------------

FAILS=0
check() { # check <PASS|FAIL|WARN|SKIP> <text>
    echo "  [$1] $2"
    if [ "$1" = FAIL ]; then FAILS=$((FAILS + 1)); fi
}

free_gib() { df -Pk "$1" 2>/dev/null | awk 'NR==2 { print int($4 / 1048576) }'; }

SDK="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
AAPT2=""

preflight() {
    echo "preflight:"
    if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then check PASS "bash ${BASH_VERSION}"; else check FAIL "bash ${BASH_VERSION} (4 or newer needed)"; fi
    local tool
    local tools=(git unzip sha256sum xz tar awk sed)
    if [ -n "$REPO_URL_BASE" ]; then tools+=(python3 ar cmp); fi
    for tool in "${tools[@]}"; do
        if command -v "$tool" >/dev/null 2>&1; then check PASS "$tool"; else check FAIL "$tool not on PATH"; fi
    done

    local docker_root=""
    if [ -n "$DRY_RUN" ]; then
        check SKIP "docker (dry run)"
    elif ! command -v docker >/dev/null 2>&1; then
        check FAIL "docker not on PATH"
    elif ! docker info >/dev/null 2>&1; then
        check FAIL "docker info does not answer (daemon down, or this account not in the docker group)"
    else
        docker_root="$(docker info --format '{{.DockerRootDir}}' 2>/dev/null || true)"
        check PASS "docker (root ${docker_root:-unknown})"
    fi

    local g
    g="$(free_gib "$REPO")"
    if [ -z "$g" ]; then check WARN "free space on $REPO unknown"
    elif [ "$g" -ge "$MIN_FREE_GIB" ]; then check PASS "$g GiB free on $REPO"
    else check FAIL "$g GiB free on $REPO, $MIN_FREE_GIB needed (--min-free-gib)"; fi
    if [ -n "$docker_root" ]; then
        g="$(free_gib "$docker_root")"
        if [ -z "$g" ]; then check WARN "free space on $docker_root unknown (not readable by this account)"
        elif [ "$g" -ge "$MIN_FREE_GIB" ]; then check PASS "$g GiB free on $docker_root"
        else check FAIL "$g GiB free on $docker_root, $MIN_FREE_GIB needed (--min-free-gib)"; fi
    fi

    local jv major
    if command -v java >/dev/null 2>&1; then
        jv="$(java -version 2>&1 | head -n 1)"
        major="$(sed -nE 's/.*version "([0-9]+)(\.([0-9]+))?.*/\1 \3/p' <<< "$jv")"
        if [ "${major%% *}" = 1 ]; then major="${major#* }"; else major="${major%% *}"; fi
        if [[ "$major" =~ ^[0-9]+$ ]] && [ "$major" -ge 17 ]; then check PASS "java $major"
        else check FAIL "java: '$jv' (17 or newer needed for termux-app's gradle)"; fi
    else
        check FAIL "java not on PATH (a JDK 17 or newer is needed for termux-app's gradle)"
    fi

    if [ -z "$SDK" ]; then
        check FAIL "ANDROID_HOME (or ANDROID_SDK_ROOT) is not set - the Android SDK with accepted licenses is needed"
    elif [ ! -d "$SDK" ]; then
        check FAIL "ANDROID_HOME '$SDK' is not a directory"
    else
        check PASS "Android SDK $SDK"
        if [ -d "$SDK/licenses" ] && [ -n "$(ls -A "$SDK/licenses" 2>/dev/null)" ]; then check PASS "SDK licenses accepted"
        else check FAIL "no accepted licenses in $SDK/licenses (sdkmanager --licenses)"; fi
    fi
    local cand
    if [ -n "$SDK" ] && [ -d "$SDK/build-tools" ]; then
        cand="$(find "$SDK/build-tools" -mindepth 2 -maxdepth 2 -name aapt2 -type f 2>/dev/null | sort -V | tail -n 1)"
        [ -z "$cand" ] || AAPT2="$cand"
    fi
    if [ -z "$AAPT2" ] && command -v aapt2 >/dev/null 2>&1; then AAPT2="$(command -v aapt2)"; fi
    if [ -n "$AAPT2" ]; then check PASS "aapt2 $AAPT2"; else check FAIL "aapt2 not found (the SDK's build-tools)"; fi
}

preflight

echo "plan:"
echo "  repo     $REPO ($(git -C "$REPO" rev-parse --short HEAD 2>/dev/null || echo '?'))"
echo "  out      $OUT"
echo "  key      $AUTHORIZED_KEY ($(grep -cvE '^[[:space:]]*(#|$)' "$AUTHORIZED_KEY") key(s))"
echo "  listen   $LISTEN"
if [ -n "$REPO_URL_BASE" ]; then
    echo "  repo key $REPO_KEY (sha256 $(sha256sum "$REPO_KEY" | cut -d' ' -f1))"
else
    echo "  own repo none - the bootstrap keeps upstream Termux's sources (packages from there do not run in these profiles)"
fi
if [ -n "$PIN" ]; then echo "  pin      $PIN ($PIN_SOURCE)"
else echo "  pin      termux-packages at its branch tip ($PIN_SOURCE), and the same commit for the second profile"; fi
[ -z "$SOURCE_CACHE_DIR" ] || echo "  sources  cache $SOURCE_CACHE_DIR"
if [ "${#EXTRA_PACKAGES[@]}" -gt 0 ]; then echo "  packages ${#EXTRA_PACKAGES[@]} after the bootstrap: ${EXTRA_PACKAGES[*]}"; fi
for p in "${PROFILES[@]}"; do
    build_args "$p"
    echo "  $p: $(profile_name "$p") /data/user/$(profile_user "$p") port $(profile_port "$p")"
    echo "    ./build-termux.sh$(printf ' %q' "${BUILD_ARGS[@]}")"
    [ -z "$REPO_URL_BASE" ] || echo "    repository $(profile_repo_url "$p")"
done

if [ -n "$DRY_RUN" ]; then
    echo "dry run: $FAILS preflight failure(s); nothing built"
    exit 0
fi
[ "$FAILS" -eq 0 ] || die "$FAILS preflight failure(s); nothing built"

# --- build -----------------------------------------------------------------------------------------

mkdir -p "$OUT"
[ -z "$SOURCE_CACHE_DIR" ] || mkdir -p "$SOURCE_CACHE_DIR"
BUILDINFO="$OUT/BUILDINFO"
{
    echo "date_utc: $STAMP"
    echo "fork_commit: $(git -C "$REPO" rev-parse HEAD)"
    # dirty: a tracked file changed, or any file git does not track (ignored ones too) in a folder whose every file
    # the build applies as a patch
    if [ -n "$(git -C "$REPO" status --porcelain --untracked-files=no)" ] \
        || [ -n "$(git -C "$REPO" status --porcelain --untracked-files=all --ignored -- f-droid-patches play-store-patches plugins)" ]; then
        echo "fork_dirty: yes"; else echo "fork_dirty: no"; fi
    echo "termux_packages_pin_source: $PIN_SOURCE"
    if [ -n "$SOURCE_CACHE_DIR" ]; then
        echo "source_cache_dir: $(find "$SOURCE_CACHE_DIR" -maxdepth 1 -type f | wc -l | tr -d ' ') file(s) by sha256 before the build (each used only where a recipe names its sha256)"
    fi
    echo "listen: $LISTEN"
    echo "authorized_key_sha256: $(sha256sum "$AUTHORIZED_KEY" | cut -d' ' -f1)"
    echo "signing: termux-app debug key (public test keystore) - re-sign with opsbook-sign.sh before a real install"
    if [ -n "$REPO_URL_BASE" ]; then
        echo "repo_url_base: $REPO_URL_BASE"
        echo "repo_key_sha256: $(sha256sum "$REPO_KEY" | cut -d' ' -f1)"
        echo "repo_signing: none here - the repositories are laid out unsigned, opsbook-repo-sign.sh signs them"
        echo "built_on: $(hostname)"
    fi
    if [ "${#EXTRA_PACKAGES[@]}" -gt 0 ]; then echo "packages: ${EXTRA_PACKAGES[*]}"; fi
    if [ -d "$REPO/opsbook/source-cache" ]; then
        find "$REPO/opsbook/source-cache" -maxdepth 1 -type f -print0 | sort -z | while IFS= read -r -d '' f; do
            echo "source_cache: $(basename "$f") $(sha256sum "$f" | cut -d' ' -f1)"
        done
    fi
} > "$BUILDINFO"

check_apks() { # check_apks <profile> <name> <uid> <dir>
    local p="$1" name="$2" uid="$3" dir="$4" apk pkg app=0 boot=0 bad=0
    for apk in "$dir"/*.apk; do
        [ -e "$apk" ] || continue
        pkg="$("$AAPT2" dump badging "$apk" 2>/dev/null | sed -nE "s/^package: name='([^']+)'.*/\1/p")"
        case "$pkg" in
            "$name") app=$((app + 1)) ;;
            "$name.boot") boot=$((boot + 1)) ;;
            *) echo "  [FAIL] $(basename "$apk"): package '$pkg' is neither $name nor $name.boot"; bad=1 ;;
        esac
        echo "$(basename "$apk"): package $pkg" >> "$dir/CHECKS"
    done
    if [ "$app" -ge 1 ] && [ "$boot" -ge 1 ]; then echo "  [PASS] $p: $app app and $boot boot APK(s)"
    else echo "  [FAIL] $p: $app app and $boot boot APK(s) (one of each needed)"; bad=1; fi

    local main
    main="$(for apk in "$dir"/*.apk; do
        if [ "$("$AAPT2" dump badging "$apk" 2>/dev/null | sed -nE "s/^package: name='([^']+)'.*/\1/p")" = "$name" ]; then echo "$apk"; fi
    done | head -n 1)"
    if [ -z "$main" ]; then return 1; fi

    # grep -c reads to the end: grep -q would close the pipe early and pipefail would fail unzip
    if [ "$(unzip -p "$main" 'classes*.dex' | grep -ac "data/user/$uid")" -gt 0 ]; then
        echo "  [PASS] $p: the dex holds data/user/$uid"
        if [ "$(unzip -p "$main" 'classes*.dex' | grep -acF "/data/user/$uid/$name")" -gt 0 ]; then
            echo "  [INFO] $p: the dex holds the full prefix /data/user/$uid/$name"
        fi
    else
        echo "  [FAIL] $p: no data/user/$uid in the dex - the user path was not applied"; bad=1
    fi

    local asset entry rc
    asset="$(unzip -Z1 "$main" 2>/dev/null | grep -E '^assets/bootstrap-aarch64\.tar\.xz$' | head -n 1 || true)"
    if [ -z "$asset" ]; then
        echo "  [WARN] $p: no assets/bootstrap-aarch64.tar.xz in $(basename "$main") - the bootstrap check skipped"
    else
        entry="$(unzip -p "$main" "$asset" | xz -dc | tar -t 2>/dev/null | grep -E '(^|/)etc/bash\.bashrc$' | head -n 1 || true)"
        if [ -z "$entry" ]; then
            echo "  [FAIL] $p: no etc/bash.bashrc in the bootstrap"; bad=1
        else
            unzip -p "$main" "$asset" | xz -dc | tar -xO "$entry" > "$dir/bootstrap-bash.bashrc" 2>/dev/null; rc=$?
            if [ "$rc" -ne 0 ]; then echo "  [FAIL] $p: the bootstrap's bash.bashrc could not be read"; bad=1
            elif ! grep -q 'termux-generator: key-only SSH server' "$dir/bootstrap-bash.bashrc"; then
                echo "  [FAIL] $p: the bootstrap's bash.bashrc lacks the key-only sshd block"; bad=1
            elif grep -q '| passwd' "$dir/bootstrap-bash.bashrc"; then
                echo "  [FAIL] $p: the bootstrap's bash.bashrc still sets a password"; bad=1
            else
                echo "  [PASS] $p: the bootstrap's bash.bashrc carries the key-only sshd, no password"
            fi
        fi
        if [ -n "$REPO_URL_BASE" ] && ! check_bootstrap_repo "$p" "$main" "$asset" "$dir" "$(profile_repo_url "$p")"; then bad=1; fi
    fi
    return "$bad"
}

# The bootstrap names our repository and nothing else: apt's sources.list, the keyring, pkg's mirrors. The
# bootstrap is a tar with real links (absolute targets under the prefix); they are read with readlink, never followed.
check_bootstrap_repo() { # check_bootstrap_repo <profile> <main apk> <asset> <dir> <url>
    local p="$1" main="$2" asset="$3" dir="$4" url="$5" bad=0 b="$4/bootstrap"
    rm -rf "$b"; mkdir -p "$b"
    unzip -p "$main" "$asset" | xz -dc | tar -x -C "$b" --wildcards --no-anchored \
        'etc/apt/sources.list' 'etc/apt/sources.list.d/*' 'etc/apt/trusted.gpg.d/*' 'share/termux-keyring/*' \
        'etc/apt/trusted.gpg' 'etc/apt/trusted.gpg~' 'etc/apt/apt.conf' 'etc/apt/apt.conf.d/*' \
        'etc/apt/preferences' 'etc/apt/preferences.d/*' 'etc/apt/auth.conf' 'etc/apt/auth.conf.d/*' \
        'etc/termux/mirrors/*' 'etc/termux/chosen_mirrors*' 2>/dev/null || true

    local src="$b/etc/apt/sources.list"
    if [ -f "$src" ] && [ ! -L "$src" ] && [ "$(grep -cE '^[[:space:]]*deb' "$src")" = 1 ] && grep -qxF "deb $url stable main" "$src" \
        && [ -z "$(find "$b/etc/apt/sources.list.d" -mindepth 1 2>/dev/null)" ]; then
        echo "  [PASS] $p: apt's one source is $url"
    else
        echo "  [FAIL] $p: apt's sources are not the one line 'deb $url stable main'"; bad=1
    fi

    local keys
    keys="$(find "$b/share/termux-keyring" -mindepth 1 2>/dev/null | sort)"
    if [ "$keys" = "$b/share/termux-keyring/opsbook-profile-repo.gpg" ] && [ ! -L "$keys" ] && cmp -s "$keys" "$REPO_KEY"; then
        echo "  [PASS] $p: the bootstrap ships one key, the repository's"
    else
        echo "  [FAIL] $p: the bootstrap's keys are not the repository key alone: ${keys:-none}"; bad=1
    fi
    local trusted
    trusted="$(find "$b/etc/apt/trusted.gpg.d" -mindepth 1 2>/dev/null | sort)"
    if [ "$trusted" = "$b/etc/apt/trusted.gpg.d/opsbook-profile-repo.gpg" ] && [ -L "$trusted" ] \
        && [[ "$(readlink "$trusted")" == */files/usr/share/termux-keyring/opsbook-profile-repo.gpg ]]; then
        echo "  [PASS] $p: trusted.gpg.d holds one entry, the link to that key"
    else
        echo "  [FAIL] $p: trusted.gpg.d is not the one link to the repository key: ${trusted:-none}"; bad=1
    fi

    # Nothing else under etc/apt may add a key, a source, a pin or an option (a second keyring, an apt.conf that
    # turns signature checks off, a preference for another origin): those places are absent or empty folders.
    local extra
    extra="$(find "$b/etc/apt/trusted.gpg" "$b/etc/apt/trusted.gpg~" "$b/etc/apt/apt.conf" "$b/etc/apt/apt.conf.d" \
        "$b/etc/apt/preferences" "$b/etc/apt/preferences.d" "$b/etc/apt/auth.conf" "$b/etc/apt/auth.conf.d" \
        ! -type d 2>/dev/null | sort)"
    if [ -z "$extra" ]; then
        echo "  [PASS] $p: no other keyring, apt.conf, preferences or auth file in the bootstrap's etc/apt"
    else
        echo "  [FAIL] $p: the bootstrap's etc/apt holds more than the one source and key: ${extra//$'\n'/ }"; bad=1
    fi

    local mirrors chosen="$b/etc/termux/chosen_mirrors"
    mirrors="$(find "$b/etc/termux/mirrors" -mindepth 1 ! -type d 2>/dev/null | sort)"
    if [ "$mirrors" = "$b/etc/termux/mirrors/default" ] && [ ! -L "$mirrors" ] && grep -qxF "MAIN=\"$url\"" "$mirrors" \
        && [ -L "$chosen" ] && [ "$(readlink "$chosen")" = mirrors/default ]; then
        echo "  [PASS] $p: pkg's one mirror is the repository, and it is the chosen one"
    else
        echo "  [FAIL] $p: pkg's mirrors are not the repository alone (${mirrors:-none}; chosen_mirrors -> $(readlink "$chosen" 2>/dev/null || echo none))"; bad=1
    fi
    return "$bad"
}

# After every step that downloads, failed or not, before the next build-termux.sh removes the tree:
# - BUILDINFO gets one line per source the build fetched, naming who supplied it (opsbook-download-fallback.patch
#   writes termux-packages-main/opsbook-source-cache/sources.log; lines not of its shape are skipped);
# - --source-cache-dir: what the build verified and stored under opsbook-source-cache/by-sha256 is copied out:
#   regular files only (never a symlink), named by a sha256 they hash to, not over a file the folder already keeps.
SOURCES_SEEN=0
harvest_sources() { # harvest_sources <profile>
    local p="$1" f b n=0 line i=0 log="$REPO/termux-packages-main/opsbook-source-cache/sources.log"
    if [ -f "$log" ] && [ ! -L "$log" ]; then
        while IFS= read -r line; do
            i=$((i + 1))
            [ "$i" -gt "$SOURCES_SEEN" ] || continue
            if [[ "$line" =~ ^[0-9a-f]{64}\ [A-Za-z0-9._+~-]+\ (present|cache|mirror|origin|debian)\ ([A-Za-z0-9.-]+|-)$ ]]; then
                echo "$p.source: $line" >> "$BUILDINFO"
            fi
        done < "$log"
        SOURCES_SEEN="$i"
    fi
    [ -n "$SOURCE_CACHE_DIR" ] || return 0
    for f in "$REPO/termux-packages-main/opsbook-source-cache/by-sha256"/*; do
        b="${f##*/}"
        if [ -f "$f" ] && [ ! -L "$f" ] && [[ "$b" =~ ^[0-9a-f]{64}$ ]] \
            && { [ ! -e "$SOURCE_CACHE_DIR/$b" ] || [ -L "$SOURCE_CACHE_DIR/$b" ]; }; then
            cp "$f" "$SOURCE_CACHE_DIR/.$b.part" || continue
            if [ "$(sha256sum "$SOURCE_CACHE_DIR/.$b.part" | cut -d' ' -f1)" = "$b" ]; then
                rm -f "$SOURCE_CACHE_DIR/$b"
                if mv -f "$SOURCE_CACHE_DIR/.$b.part" "$SOURCE_CACHE_DIR/$b"; then n=$((n + 1)); fi
            else
                rm -f "$SOURCE_CACHE_DIR/.$b.part"
            fi
        fi
    done
    if [ "$n" -gt 0 ]; then echo "  [INFO] source cache: $n new file(s) kept in $SOURCE_CACHE_DIR"; fi
}

# The debs the bootstrap build left, then --packages one by one in the profile's container (dependencies are
# built from source: nothing is downloaded from upstream's repository, its packages carry another prefix).
harvest_debs() { # harvest_debs <profile> <dir>
    local p="$1" dir="$2" out="$REPO/termux-packages-main/output" n
    mkdir -p "$dir/debs"
    find "$out" -maxdepth 1 -name '*.deb' -type f -exec cp -p {} "$dir/debs/" \; 2>/dev/null || true
    n="$(find "$dir/debs" -name '*.deb' -type f | wc -l)"
    echo "  [INFO] $p: $n deb(s) kept in $dir/debs"
}

build_packages() { # build_packages <profile> <dir>
    local p="$1" dir="$2" pkg g rc okc=0 failc=0 skipc=0 start
    mkdir -p "$dir/packages"
    : > "$dir/PACKAGES"
    for pkg in "${EXTRA_PACKAGES[@]}"; do
        g="$(free_gib "$REPO")"
        if [ -n "$g" ] && [ "$g" -lt "$PACKAGES_MIN_FREE_GIB" ]; then
            echo "$pkg skipped (free space $g GiB)" >> "$dir/PACKAGES"; skipc=$((skipc + 1)); continue
        fi
        start=$(date +%s)
        set +e
        (cd "$REPO/termux-packages-main" && scripts/run-docker.sh ./build-package.sh -a aarch64 "$pkg") > "$dir/packages/$pkg.log" 2>&1
        rc=$?
        set -e
        if [ "$rc" -eq 0 ]; then echo "$pkg ok $(( $(date +%s) - start ))s" >> "$dir/PACKAGES"; okc=$((okc + 1))
        else echo "$pkg FAILED exit $rc $(( $(date +%s) - start ))s" >> "$dir/PACKAGES"; failc=$((failc + 1)); fi
        # keep what this one produced even if a later package fills the disk (or the job is stopped)
        find "$REPO/termux-packages-main/output" -maxdepth 1 -name '*.deb' -type f -newer "$dir/PACKAGES.start" -exec cp -p {} "$dir/debs/" \; 2>/dev/null || true
        harvest_sources "$p"
    done
    if [ "$failc" -eq 0 ] && [ "$skipc" -eq 0 ]; then echo "  [PASS] $p: $okc package(s) built after the bootstrap"
    else echo "  [WARN] $p: packages - $okc built, $failc failed, $skipc skipped for space ($dir/PACKAGES, logs in $dir/packages)"; PACKAGE_WARNS=$((PACKAGE_WARNS + failc + skipc)); fi
    echo "$p.packages: $okc built, $failc failed, $skipc skipped" >> "$BUILDINFO"
}

make_repo() { # make_repo <profile> <name> <dir>
    local p="$1" name="$2" dir="$3"
    if python3 "$REPO/opsbook/opsbook-repo.py" build --debs "$dir/debs" --out "$dir/repo" --instance "$name" > "$dir/repo.log" 2>&1 \
        && python3 "$REPO/opsbook/opsbook-repo.py" verify --repo "$dir/repo" >> "$dir/repo.log" 2>&1; then
        echo "  [PASS] $p: the repository is laid out UNSIGNED in $dir/repo ($(grep -c '^Package: ' "$dir/repo/dists/stable/main/binary-aarch64/Packages") packages; $(grep -c '^WARN' "$dir/repo.log" || true) warning(s) in repo.log)"
        echo "$p.repo_release_sha256: $(sha256sum "$dir/repo/dists/stable/Release" | cut -d' ' -f1)" >> "$BUILDINFO"
        # What opsbook-repo-sign.sh asks for before it signs: this repository was built on this host by a build
        # whose every check passed (make_repo runs only then), from this commit, with this Release.
        {
            echo "checks: passed"
            echo "built_on: $(hostname)"
            echo "instance: $name"
            echo "fork_commit: $(git -C "$REPO" rev-parse HEAD)"
            echo "fork_dirty: $(sed -n 's/^fork_dirty: //p' "$BUILDINFO")"
            echo "date_utc: $STAMP"
            echo "release_sha256: $(sha256sum "$dir/repo/dists/stable/Release" | cut -d' ' -f1)"
        } > "$dir/REPO-BUILT"
    else
        echo "  [FAIL] $p: the repository could not be laid out - see $dir/repo.log"; return 1
    fi
}

TOTAL_BAD=0
PACKAGE_WARNS=0
for p in "${PROFILES[@]}"; do
    name="$(profile_name "$p")"; uid="$(profile_user "$p")"; port="$(profile_port "$p")"
    dir="$OUT/$p"
    mkdir -p "$dir"
    echo "build $p: $name /data/user/$uid port $port (log $dir/build.log)"
    start=$(date +%s)
    set +e
    : > "$dir/PACKAGES.start"
    SOURCES_SEEN=0   # build-termux.sh starts a new tree, and a new sources.log, for every profile
    (
        cd "$REPO"
        build_args "$p"
        export OPSBOOK_REPO_URL OPSBOOK_REPO_KEY OPSBOOK_TERMUX_PACKAGES_COMMIT OPSBOOK_SOURCE_CACHE_DIR
        OPSBOOK_REPO_URL="$(profile_repo_url "$p")" OPSBOOK_REPO_KEY="$REPO_KEY" OPSBOOK_TERMUX_PACKAGES_COMMIT="$PIN"
        OPSBOOK_SOURCE_CACHE_DIR="$SOURCE_CACHE_DIR"
        ./build-termux.sh "${BUILD_ARGS[@]}"
    ) > "$dir/build.log" 2>&1
    rc=$?
    set -e
    end=$(date +%s)
    harvest_sources "$p"
    # both profiles from the same recipes: the second is pinned to what the first one got
    if [ -z "$PIN" ] && [ "$rc" -eq 0 ]; then
        got="$(git -C "$REPO/termux-packages-main" rev-parse HEAD 2>/dev/null || true)"
        if [[ "$got" =~ ^[0-9a-f]{40}$ ]]; then PIN="$got"; fi
    fi
    {
        echo "$p.package: $name"
        echo "$p.user_path: /data/user/$uid"
        echo "$p.port: $port"
        echo "$p.exit: $rc"
        echo "$p.seconds: $((end - start))"
        echo "$p.termux_packages_commit: $(git -C "$REPO/termux-packages-main" rev-parse HEAD 2>/dev/null || echo '?')"
        for d in "$REPO"/termux-apps-main/*/; do
            [ -d "$d/.git" ] || continue
            echo "$p.$(basename "$d")_commit: $(git -C "$d" rev-parse HEAD 2>/dev/null || echo '?')"
        done
        echo "$p.builder_image: $(docker image inspect --format '{{index .RepoDigests 0}}' ghcr.io/termux/package-builder 2>/dev/null || echo '?')"
        echo "$p.free_gib_after: $(free_gib "$REPO")"
    } >> "$BUILDINFO"
    moved=0
    for apk in "$REPO/$name"-f-droid-*.apk; do
        [ -e "$apk" ] || continue
        b="$(basename "$apk" .apk)"
        mv "$apk" "$dir/$b-debugsigned.apk"
        moved=$((moved + 1))
    done
    if [ "$rc" -ne 0 ] || [ "$moved" -eq 0 ]; then
        echo "  [FAIL] $p: build-termux.sh exit $rc, $moved APK(s) - see $dir/build.log"
        TOTAL_BAD=$((TOTAL_BAD + 1))
        docker container rm -f "$name-f-droid-package-builder" >/dev/null 2>&1 || true
        continue
    fi
    apks_ok=1
    if ! check_apks "$p" "$name" "$uid" "$dir"; then TOTAL_BAD=$((TOTAL_BAD + 1)); apks_ok=""; fi
    if [ -n "$REPO_URL_BASE" ] || [ "${#EXTRA_PACKAGES[@]}" -gt 0 ]; then
        harvest_debs "$p" "$dir"
        if [ -z "$apks_ok" ]; then
            # a profile whose APK or bootstrap read-back failed gets no repository: nothing to sign, nothing to publish
            echo "  [FAIL] $p: no repository laid out and no further packages built - a check above failed (the debs are kept in $dir/debs)"
        else
            if [ "${#EXTRA_PACKAGES[@]}" -gt 0 ]; then build_packages "$p" "$dir"; fi
            if ! make_repo "$p" "$name" "$dir"; then TOTAL_BAD=$((TOTAL_BAD + 1)); fi
        fi
    fi
    docker container rm -f "$name-f-droid-package-builder" >/dev/null 2>&1 || true
done

(cd "$OUT" && find . -name '*.apk' -type f | sort | xargs -r sha256sum > SHA256SUMS)
echo "out: $OUT"
if [ "$TOTAL_BAD" -ne 0 ]; then
    echo "[!] $TOTAL_BAD profile(s) failed a check"
    exit 1
fi
if [ "$PACKAGE_WARNS" -ne 0 ]; then echo "[*] $PACKAGE_WARNS package(s) of --packages were not built (the PACKAGES file of each profile)"; fi
echo "every check passed; the APKs carry the debug key - opsbook-sign.sh re-signs them"
if [ -n "$REPO_URL_BASE" ]; then echo "the repositories are unsigned - opsbook-repo-sign.sh signs them, nothing is published from here"; fi

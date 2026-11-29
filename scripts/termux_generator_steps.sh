# Funktion, um den Paketnamen zu überprüfen
check_names() {
    if [[ $TERMUX_APP__PACKAGE_NAME =~ '_' ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME =~ '-' ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == package ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == package.* ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == *.package ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == *.package.* ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == in ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == in.* ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == *.in ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == *.in.* ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == is ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == is.* ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == *.is ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == *.is.* ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == as ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == as.* ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == *.as ]] || \
       [[ $TERMUX_APP__PACKAGE_NAME == *.as.* ]]
    then
        echo "[!] Package name must not contain underscores, dashes, or invalid patterns!"
        exit 2
    fi

    if [[ $TERMUX_APP__PACKAGE_NAME == *"com.termux"* ]] && \
        [[ "$TERMUX_APP__PACKAGE_NAME" != "com.termux" ]]; then
        echo "[!] Sorry, please choose a unique custom name that does not contain 'com.termux'"
        echo "(and is not an exact substring of it either) to avoid side effects."
        echo "Examples: 'com.test.termux' is OK, but 'com.termux.test' or 'com.ter' could have side effects."
        exit 2
    fi

    if [[ $ADDITIONAL_PACKAGES == *"termux-x11-nightly"* ]]; then
        echo "[!] That version of termux-x11-nightly is precompiled and"
        echo "cannot be compiled by termux-generator with any custom name inserted!"
        echo "To use termux-x11-nightly with termux-generator, just set"
        echo "'--type f-droid', then install the .apk files termux-generator builds."
        echo "A source-built and patched 'termux-x11-nightly' package is"
        echo "automatically preinstalled."
        exit 2
    fi
}

# The key-only SSH server options: the key file holds plain public keys (no options, no quotes),
# one per line, so they can be written into the bootstrap's bash.bashrc as they are.
check_ssh_options() {
    if [ -z "$SSH_AUTHORIZED_KEYS_FILE" ]; then
        if [ -n "$SSH_LISTEN_ADDRESS" ] || [[ "$SSH_PORT" != "8022" ]]; then
            echo "[!] --ssh-port and --ssh-listen apply to the key-only server: add --ssh-authorized-key."
            exit 2
        fi
        return
    fi
    if [ ! -f "$SSH_AUTHORIZED_KEYS_FILE" ] || [ ! -r "$SSH_AUTHORIZED_KEYS_FILE" ]; then
        echo "[!] --ssh-authorized-key: '$SSH_AUTHORIZED_KEYS_FILE' is not a readable file."
        exit 2
    fi
    local key_re='^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com) [A-Za-z0-9+/]+={0,3}( [A-Za-z0-9@._:+-]+)?$'
    local line count=0
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%$'\r'}"
        if [ -z "$line" ] || [[ "$line" == \#* ]]; then
            continue
        fi
        if [[ ! "$line" =~ $key_re ]]; then
            echo "[!] --ssh-authorized-key: every line must be a plain public key (type, base64, an optional"
            echo "    comment of letters, digits and @._:+-); options such as from=\"...\" are not accepted."
            exit 2
        fi
        count=$((count + 1))
    done < "$SSH_AUTHORIZED_KEYS_FILE"
    if [ "$count" -eq 0 ]; then
        echo "[!] --ssh-authorized-key: '$SSH_AUTHORIZED_KEYS_FILE' holds no public key."
        exit 2
    fi
    if [[ ! "$SSH_PORT" =~ ^[0-9]+$ ]] || [ "$SSH_PORT" -lt 1024 ] || [ "$SSH_PORT" -gt 65535 ]; then
        echo "[!] --ssh-port must be a number from 1024 to 65535."
        exit 2
    fi
    if [ -n "$SSH_LISTEN_ADDRESS" ] && [[ ! "$SSH_LISTEN_ADDRESS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] && \
        [[ ! "$SSH_LISTEN_ADDRESS" =~ ^[0-9A-Fa-f:]+$ ]]; then
        echo "[!] --ssh-listen must be an IPv4 or IPv6 literal."
        exit 2
    fi
}

# The bash.bashrc lines of the key-only SSH server (the bootstrap carries them; they run at every
# interactive start and from the Termux:Boot script): the boot script, the authorized keys, sshd's
# own config file (first match wins in sshd_config, so a separate file keeps the package's default
# out of the way) and one sshd, started only when its pid file names no live process.
write_key_only_sshd_bashrc() {
    local bashrc="$1"
    local prefix="$TERMUX_APP__USER_PATH/$TERMUX_APP__PACKAGE_NAME/files/usr"
    local listen_line=""
    if [ -n "$SSH_LISTEN_ADDRESS" ]; then
        listen_line="ListenAddress $SSH_LISTEN_ADDRESS"
    fi
    local keys
    keys="$(grep -v -e '^[[:space:]]*$' -e '^#' "$SSH_AUTHORIZED_KEYS_FILE" | tr -d '\r')"
    cat <<EOF >> "$bashrc"
# termux-generator: key-only SSH server (--ssh-authorized-key)
if [ ! -f "\$HOME/.termux/boot/start-sshd" ]; then
    mkdir -p "\$HOME/.termux/boot"
    echo '#!$prefix/bin/sh' > "\$HOME/.termux/boot/start-sshd"
    echo '. $prefix/etc/bash.bashrc' >> "\$HOME/.termux/boot/start-sshd"
    chmod +x "\$HOME/.termux/boot/start-sshd"
fi
mkdir -p "\$HOME/.ssh" && chmod 700 "\$HOME/.ssh"
while IFS= read -r __tg_key; do
    [ -n "\$__tg_key" ] || continue
    grep -qxF -- "\$__tg_key" "\$HOME/.ssh/authorized_keys" 2>/dev/null || printf '%s\n' "\$__tg_key" >> "\$HOME/.ssh/authorized_keys"
done <<'__TG_KEYS__'
$keys
__TG_KEYS__
chmod 600 "\$HOME/.ssh/authorized_keys"
unset __tg_key
printf '%s\n' '# written by the bootstrap'"'"'s bash.bashrc (termux-generator --ssh-authorized-key); edits are overwritten' \
    'Port $SSH_PORT' \
    '$listen_line' \
    'PasswordAuthentication no' \
    'KbdInteractiveAuthentication no' \
    'PubkeyAuthentication yes' \
    'AuthorizedKeysFile .ssh/authorized_keys' \
    'PrintMotd no' \
    'Subsystem sftp $prefix/libexec/sftp-server' > "$prefix/etc/ssh/sshd_config.termux-generator"
if ! { [ -f "$prefix/var/run/sshd.pid" ] && kill -0 "\$(cat "$prefix/var/run/sshd.pid")" 2>/dev/null; }; then
    mkdir -p "$prefix/var/log"
    sshd -f "$prefix/etc/ssh/sshd_config.termux-generator" -E "$prefix/var/log/sshd.log"
fi
EOF
}

clean_docker() {
    docker container kill "$TERMUX_GENERATOR_CONTAINER_NAME" 2> /dev/null || true
    docker container rm -f "$TERMUX_GENERATOR_CONTAINER_NAME" 2>/dev/null || true
    if ! docker image rm ghcr.io/termux/package-builder 2>/dev/null; then
        echo "[*] Warning: not removing Docker package builder image for \"F-Droid\" Termux, likely because it is either not downloaded yet, or in use by other containers."
    fi
    if ! docker image rm ghcr.io/termux-play-store/package-builder 2>/dev/null; then
        echo "[*] Warning: not removing Docker package builder image for \"Google Play\" Termux, likely because it is either not downloaded yet, or in use by other containers."
    fi
}

clean_artifacts() {
    rm -rf termux* *.apk *.deb *.xz *.zip 2>/dev/null
}

# Funktion, um Repositories herunterzuladen
download() {
    if [[ "$TERMUX_APP_TYPE" == "f-droid" ]]; then
        git clone --depth 1 https://github.com/termux/termux-packages.git               termux-packages-main
        git clone --depth 1 https://github.com/termux/termux-tasker.git                 termux-apps-main/termux-tasker
        git clone --depth 1 https://github.com/termux/termux-float.git                  termux-apps-main/termux-float
        git clone --depth 1 https://github.com/termux/termux-widget.git                 termux-apps-main/termux-widget
        git clone --depth 1 https://github.com/termux/termux-api.git                    termux-apps-main/termux-api
        git clone --depth 1 https://github.com/termux/termux-boot.git                   termux-apps-main/termux-boot
        git clone --depth 1 https://github.com/termux/termux-styling.git                termux-apps-main/termux-styling
        git clone --depth 1 https://github.com/termux/termux-app.git                    termux-apps-main/termux-app
        git clone --depth 1 https://github.com/termux/termux-gui.git                    termux-apps-main/termux-gui
        # special case - for "F-Droid" Termux, it is necessary to move the termux-am-library subfolder of
        # the termux-am-library repository, which contains its actual code, into the termux-app folder,
        # where its code needs to be patched and compiled into the main "F-Droid" Termux APK
        git clone --depth 1 https://github.com/termux/termux-am-library.git             termux-apps-main/termux-am-library
        mv termux-apps-main/termux-am-library/termux-am-library/                        termux-apps-main/termux-app/termux-am-library
        rm -rf                                                                          termux-apps-main/termux-am-library/
    else
        git clone --depth 1 https://github.com/termux-play-store/termux-packages.git    termux-packages-main
        git clone --depth 1 https://github.com/termux-play-store/termux-apps.git        termux-apps-main
    fi
    git clone --depth 1 --recursive https://github.com/termux/termux-x11.git        termux-apps-main/termux-x11
    opsbook_pin_termux_packages
}

# opsbook: OPSBOOK_TERMUX_PACKAGES_COMMIT (a full 40-hex commit) pins termux-packages, so the two instances and a
# later rebuild are built from the same recipes; unset, the clone stays at the branch tip as upstream does.
opsbook_pin_termux_packages() {
    local pin="${OPSBOOK_TERMUX_PACKAGES_COMMIT:-}"
    [ -n "$pin" ] || return 0
    if [[ ! "$pin" =~ ^[0-9a-f]{40}$ ]]; then
        echo "[!] OPSBOOK_TERMUX_PACKAGES_COMMIT must be a full commit id (40 lowercase hex digits)."
        exit 2
    fi
    git -C termux-packages-main fetch --depth 1 origin "$pin"
    git -C termux-packages-main checkout --quiet --detach FETCH_HEAD
    if [ "$(git -C termux-packages-main rev-parse HEAD)" != "$pin" ]; then
        echo "[!] termux-packages is not at the pinned commit $pin."
        exit 2
    fi
}

# opsbook: the instance's own package repository. OPSBOOK_REPO_URL (https, no query) and OPSBOOK_REPO_KEY (a binary
# OpenPGP public keyring, opsbook-repo-sign.sh --export-key) come together or not at all.
check_opsbook_repo_options() {
    if [ -z "${OPSBOOK_REPO_URL:-}" ] && [ -z "${OPSBOOK_REPO_KEY:-}" ]; then
        return 0
    fi
    if [ -z "${OPSBOOK_REPO_URL:-}" ] || [ -z "${OPSBOOK_REPO_KEY:-}" ]; then
        echo "[!] OPSBOOK_REPO_URL and OPSBOOK_REPO_KEY come together."
        exit 2
    fi
    if [[ ! "$OPSBOOK_REPO_URL" =~ ^https://[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~-]+)*$ ]]; then
        echo "[!] OPSBOOK_REPO_URL must be https://host[:port][/path] of letters, digits and ._~- with no trailing slash."
        exit 2
    fi
    if [ ! -f "$OPSBOOK_REPO_KEY" ] || [ ! -s "$OPSBOOK_REPO_KEY" ]; then
        echo "[!] OPSBOOK_REPO_KEY: '$OPSBOOK_REPO_KEY' is not a file with content."
        exit 2
    fi
    # An armored key would be linked into trusted.gpg.d under a .gpg name, which apt reads as binary and ignores.
    if head -c 5 "$OPSBOOK_REPO_KEY" | grep -q '^-----'; then
        echo "[!] OPSBOOK_REPO_KEY is ASCII-armored; a binary keyring is needed (opsbook-repo-sign.sh --export-key)."
        exit 2
    fi
}

# opsbook: make the three recipes that decide where packages come from name the instance's own repository and
# nothing else. Each block is appended to the recipe and wraps the step the recipe (or the default) defines, so an
# upstream change to the step's body does not need a new patch; a recipe that lost its marker line fails here.
#   apt             etc/apt/sources.list is the one line of our repository
#   termux-keyring  only our key is shipped and linked into etc/apt/trusted.gpg.d (pkg rewrites sources.list without
#                   signed-by, so every key in that folder is trusted for every source: the folder holds one key)
#   termux-tools    pkg's mirror list is our repository alone and chosen_mirrors points at it
opsbook_own_repo_recipes() {
    [ -n "${OPSBOOK_REPO_URL:-}" ] || return 0
    local packages="termux-packages-main/packages" recipe
    for recipe in apt termux-keyring termux-tools; do
        if [ ! -f "$packages/$recipe/build.sh" ]; then
            echo "[!] opsbook own repo: no recipe $packages/$recipe/build.sh."
            exit 2
        fi
    done
    grep -q 'etc/apt/sources.list' "$packages/apt/build.sh" || { echo "[!] opsbook own repo: apt's recipe no longer writes etc/apt/sources.list."; exit 2; }
    grep -q 'trusted.gpg.d' "$packages/termux-keyring/build.sh" || { echo "[!] opsbook own repo: termux-keyring's recipe no longer links into trusted.gpg.d."; exit 2; }
    grep -q 'TERMUX_PKG_CONFFILES' "$packages/termux-tools/build.sh" || { echo "[!] opsbook own repo: termux-tools' recipe no longer sets its conffiles."; exit 2; }

    install -m 0644 "$OPSBOOK_REPO_KEY" "$packages/termux-keyring/opsbook-profile-repo.gpg"

    cat <<EOF >> "$packages/apt/build.sh"

# opsbook: own repository (OPSBOOK_REPO_URL)
eval "opsbook_orig_\$(declare -f termux_step_post_make_install)"
termux_step_post_make_install() {
	opsbook_orig_termux_step_post_make_install
	{
		echo "# This instance's own package repository (termux-generator, opsbook); upstream Termux packages are"
		echo "# built for another prefix and do not run here."
		echo "deb $OPSBOOK_REPO_URL stable main"
	} > "\$TERMUX_PREFIX/etc/apt/sources.list"
}
EOF

    cat <<'EOF' >> "$packages/termux-keyring/build.sh"

# opsbook: own repository (OPSBOOK_REPO_KEY) - the one key this instance trusts
eval "opsbook_orig_$(declare -f termux_step_make_install)"
termux_step_make_install() {
	opsbook_orig_termux_step_make_install
	local share="$TERMUX_PREFIX/share/termux-keyring" trusted="$TERMUX_PREFIX/etc/apt/trusted.gpg.d"
	rm -rf "$share" "$TERMUX_PREFIX/share/pacman/keyrings"
	mkdir -p "$share" "$trusted"
	find "$trusted" -mindepth 1 -maxdepth 1 \( -type l -o -type f \) -delete
	install -Dm600 "$TERMUX_PKG_BUILDER_DIR/opsbook-profile-repo.gpg" "$share/opsbook-profile-repo.gpg"
	ln -sf "$share/opsbook-profile-repo.gpg" "$trusted/opsbook-profile-repo.gpg"
}
EOF

    cat <<EOF >> "$packages/termux-tools/build.sh"

# opsbook: own repository (OPSBOOK_REPO_URL) - pkg's one mirror
eval "opsbook_orig_\$(declare -f termux_step_post_make_install)"
termux_step_post_make_install() {
	opsbook_orig_termux_step_post_make_install
	local etc="\$TERMUX_PREFIX/etc/termux" f kept=""
	rm -rf "\$etc/mirrors" "\$etc/chosen_mirrors"
	mkdir -p "\$etc/mirrors"
	{
		echo "# This instance's own package repository (termux-generator, opsbook)"
		echo "WEIGHT=1"
		echo 'MAIN="$OPSBOOK_REPO_URL"'
	} > "\$etc/mirrors/default"
	ln -s mirrors/default "\$etc/chosen_mirrors"
	# the conffiles list named every upstream mirror file: keep what is still there
	for f in \$TERMUX_PKG_CONFFILES; do
		if [ -e "\$TERMUX_PREFIX/\$f" ] || { [[ "\$f" == /* ]] && [ -e "\$f" ]; }; then
			kept+="\$f"\$'\n'
		fi
	done
	TERMUX_PKG_CONFFILES="\$kept"
}
EOF
}

install_plugin() {
    apply_patches "plugins/$TERMUX_GENERATOR_PLUGIN/$TERMUX_APP_TYPE-patches/bootstrap-patches" termux-packages-main
    apply_patches "plugins/$TERMUX_GENERATOR_PLUGIN/$TERMUX_APP_TYPE-patches/app-patches" termux-apps-main
}

# Funktion, um Bootstrap-Patches anzuwenden
patch_bootstraps() {
    # The reason why it is necessary to replace the name first, then patch bootstraps, but do the reverse for apps,
    # is because command-not-found must be partially unpatched back to the default TERMUX_PREFIX to build,
    # so that patch must apply after the bootstraps' name replacement has completed, but the apps contain the
    # string "com.termux" in their code in many more places than the bootstraps do, so it's easier to patch them first.
    if [[ "$TERMUX_APP__PACKAGE_NAME" != "com.termux" ]]; then
        replace_termux_name termux-packages-main "$TERMUX_APP__PACKAGE_NAME"
    fi

    apply_patches "$TERMUX_APP_TYPE-patches/bootstrap-patches" termux-packages-main

	if [[ "$TERMUX_APP__USER_PATH" != "/data/data" ]]; then
		replace_termux_user_path termux-packages-main "$TERMUX_APP__USER_PATH"
	fi

	echo "TERMUX_APP__USER_PATH=$TERMUX_APP__USER_PATH" >> termux-packages-main/scripts/properties.sh

    # opsbook: the source cache termux_download (opsbook-download-fallback.patch) reads before any download, each file
    # taken only when the recipe's sha256 matches. opsbook/source-cache holds sources an origin will not serve
    # reliably, kept by hand under their upstream file name; by-sha256/ is filled by the build itself (every verified
    # download is stored there under its sha256) and seeded from OPSBOOK_SOURCE_CACHE_DIR, where opsbook-build.sh
    # keeps it between builds (the CI restores it from its cache). Copied after both renames so their sed never
    # touches a cached file; regular files only (a subfolder is ignored).
    mkdir -p termux-packages-main/opsbook-source-cache/by-sha256
    if [ -d opsbook/source-cache ]; then
        find opsbook/source-cache -maxdepth 1 -type f -exec cp -p {} termux-packages-main/opsbook-source-cache/ \;
    fi
    if [ -n "${OPSBOOK_SOURCE_CACHE_DIR:-}" ]; then
        if [[ "$OPSBOOK_SOURCE_CACHE_DIR" != /* ]] || [ ! -d "$OPSBOOK_SOURCE_CACHE_DIR" ]; then
            echo "[!] OPSBOOK_SOURCE_CACHE_DIR must be an existing folder given by its absolute path."
            exit 2
        fi
        # a regular file (never a symlink) whose name is its own sha256; anything else stays behind
        local cached seed="termux-packages-main/opsbook-source-cache/by-sha256"
        for cached in "$OPSBOOK_SOURCE_CACHE_DIR"/*; do
            if [ -f "$cached" ] && [ ! -L "$cached" ] && [[ "${cached##*/}" =~ ^[0-9a-f]{64}$ ]]; then
                cp -p "$cached" "$seed/.${cached##*/}.part"
                if [ "$(sha256sum "$seed/.${cached##*/}.part" | cut -d' ' -f1)" == "${cached##*/}" ]; then
                    mv -f "$seed/.${cached##*/}.part" "$seed/${cached##*/}"
                else
                    rm -f "$seed/.${cached##*/}.part"
                    echo "[*] opsbook source cache: ${cached##*/} does not hash to its name, not used"
                fi
            fi
        done
        echo "[*] opsbook source cache: $(find termux-packages-main/opsbook-source-cache/by-sha256 -type f | wc -l) file(s) from $OPSBOOK_SOURCE_CACHE_DIR"
    fi

    opsbook_own_repo_recipes

    portable_sed_i -e "s|termux-package-builder|$TERMUX_GENERATOR_CONTAINER_NAME|g" termux-packages-main/scripts/run-docker.sh

    local bashrc="termux-packages-main/packages/bash/etc-bash.bashrc"

    if [[ -n "$SSH_AUTHORIZED_KEYS_FILE" ]]; then
        write_key_only_sshd_bashrc "$bashrc"
    elif [[ -n "$ENABLE_SSH_SERVER" ]]; then
        cat <<- EOF >> "$bashrc"
            if [ ! -f "\$HOME/.termux/boot/start-sshd" ]; then
                mkdir -p "\$HOME/.termux/boot"
                echo '#!$TERMUX_APP__USER_PATH/$TERMUX_APP__PACKAGE_NAME/files/usr/bin/sh' > "\$HOME/.termux/boot/start-sshd"
                echo '. $TERMUX_APP__USER_PATH/$TERMUX_APP__PACKAGE_NAME/files/usr/etc/bash.bashrc' >> "\$HOME/.termux/boot/start-sshd"
                chmod +x "\$HOME/.termux/boot/start-sshd"
            fi
            if [ ! -f "\$HOME/.termux_authinfo" ]; then
                printf '$DEFAULT_PASSWORD\n$DEFAULT_PASSWORD' | passwd
            fi
            sshd
EOF
    fi

    cp -f "$TERMUX_GENERATOR_HOME/scripts/termux_generator_utils.sh" termux-packages-main/scripts/

    # remove packages that are severely broken in ways that corrupt
    # the container, other packages, or the boostrap second stage if they are allowed to be built
    # I keep track of these, so contact me if you think it's time to remove one from this blocklist
    rm -rf termux-packages-main/packages/swift # https://github.com/termux/termux-packages/issues/26246
    rm -rf termux-packages-main/packages/zeronet # https://github.com/termux/termux-packages/pull/25367
}

# Funktion, um die App zu patchen
patch_apps() {
    apply_patches "$TERMUX_APP_TYPE-patches/app-patches" termux-apps-main

	if [[ "$TERMUX_APP__USER_PATH" != "/data/data" ]]; then
		replace_termux_user_path termux-apps-main "$TERMUX_APP__USER_PATH"

        portable_sed_i -e "s|\!PackageUtils.isCurrentUserThePrimaryUser(activity)|false|g" \
			termux-apps-main/termux-app/app/src/main/java/com/termux/app/TermuxInstaller.java

		portable_sed_i -e "s|data/data|${TERMUX_APP__USER_PATH:1}|g" \
			termux-apps-main/termux-x11/shell-loader/companion-package.gradle
	fi

    if [[ "$TERMUX_APP__PACKAGE_NAME" != "com.termux" ]]; then
		replace_termux_name termux-apps-main "$TERMUX_APP__PACKAGE_NAME"

		migrate_termux_folder_tree termux-apps-main "$TERMUX_APP__PACKAGE_NAME"
    fi
}

build_termux_x11() {
    pushd termux-apps-main/termux-x11

    ./gradlew assembleDebug

    popd
}


move_termux_x11_deb() {
    pushd termux-apps-main/termux-x11

    if [[ "$TERMUX_APP_TYPE" == "f-droid" ]]; then
        local termux_x11_dest="$TERMUX_GENERATOR_HOME/termux-packages-main/output"
    else
        local termux_x11_dest="$TERMUX_GENERATOR_HOME/termux-packages-main"
    fi

    mkdir -p "$termux_x11_dest"
    mv shell-loader/build/outputs/companion/*.deb "$termux_x11_dest/termux-x11-nightly_all.deb"

    popd
}

# Funktion, um Bootstraps zu erstellen
build_bootstraps() {
    pushd termux-packages-main

    local bootstrap_script_args=""

    if [ -n "$ENABLE_SSH_SERVER" ]; then
        ADDITIONAL_PACKAGES+=",openssh"
    fi

    bootstrap_script_args+=" --add ${ADDITIONAL_PACKAGES}"

    if [[ "$TERMUX_APP_TYPE" == "f-droid" ]]; then
        local bootstrap_script="build-bootstraps.sh"
        local bootstrap_architectures="aarch64,x86_64,arm,i686"
        if [ -n "${DISABLE_BOOTSTRAP_SECOND_STAGE-}" ]; then
            bootstrap_script_args+=" --disable-bootstrap-second-stage"
        fi
    else
        local bootstrap_script="generate-bootstraps.sh"
        local bootstrap_architectures="aarch64,x86_64,arm"
        bootstrap_script_args+=" --build"
    fi

    if [ -n "${BOOTSTRAP_ARCHITECTURES}" ]; then
        bootstrap_architectures="$BOOTSTRAP_ARCHITECTURES"
    fi

    bootstrap_script_args+=" --architectures $bootstrap_architectures"

    if [[ "${CI-}" == "true" ]]; then
        scripts/free-space.sh
    fi

    # Replace symbolic link /system which is inside the termux-package-builder docker image
    # pointed to /data/data/com.termux/aosp by default
    # https://github.com/termux/termux-packages/blob/650907de80114cc53b20b181161f993e3ad0dfad/scripts/setup-ubuntu.sh#L371
    # needed for building pypy and similar packages
    scripts/run-docker.sh sudo ln -sf "$TERMUX_APP__USER_PATH/$TERMUX_APP__PACKAGE_NAME/aosp" /system

    if [[ "$TERMUX_APP_TYPE" == "f-droid" && "$TERMUX_APP__PACKAGE_NAME" == "com.retired64.termux" && $bootstrap_architectures != *","* ]]; then
        build_all_packages "$bootstrap_architectures"
    fi

    rm -rf .github/workflows/*
    sed -e "s|@TERMUX_APP__PACKAGE_NAME@|$TERMUX_APP__PACKAGE_NAME|g" \
        -e "s|@TERMUX_APP__USER_PATH@|$TERMUX_APP__USER_PATH|g" \
        -e "s|@BOOTSTRAP_BUILD_COMMAND@|scripts/$bootstrap_script $bootstrap_script_args|g" \
        "$TERMUX_GENERATOR_HOME/scripts/build-bootstraps.yml.in" \
        > .github/workflows/build-bootstraps.yml

    scripts/run-docker.sh "scripts/$bootstrap_script" $bootstrap_script_args

    popd
}

# Funktion, um Bootstraps zu kopieren
move_bootstraps() {
    if [[ "$TERMUX_APP_TYPE" == "f-droid" ]]; then
        local app_assets_dir="app/src/main/assets/"
    else
        local app_assets_dir="src/main/assets/"
    fi
    if [ -z "${DISABLE_TERMINAL}" ]; then
        mkdir -p "termux-apps-main/termux-app/$app_assets_dir"
        mv termux-packages-main/bootstrap-* "termux-apps-main/termux-app/$app_assets_dir"
        if [[ "$TERMUX_APP_TYPE" == "f-droid" ]]; then
            mv termux-packages-main/xz-* "termux-apps-main/termux-app/$app_assets_dir"
        fi
    else
        for zip in termux-packages-main/bootstrap-*; do
            mv "$zip" "$TERMUX_APP__PACKAGE_NAME-$TERMUX_APP_TYPE-$(basename $zip)"
        done
    fi
}

# Funktion, um die App zu bauen
build_apps() {
    pushd termux-apps-main

    if [[ "$TERMUX_APP_TYPE" == "f-droid" ]]; then
        if [ -z "${DISABLE_TERMINAL}" ]; then
            pushd termux-app
                ./gradlew publishReleasePublicationToMavenLocal
            popd
        fi
        for app in *; do
            if [[ "$app" == "termux-app" ]] && [[ -n "${DISABLE_TERMINAL}" ]]; then
                continue
            fi
            if [[ "$app" == "termux-tasker" ]] && [[ -n "${DISABLE_TASKER}" ]]; then
                continue
            fi
            if [[ "$app" == "termux-float" ]] && [[ -n "${DISABLE_FLOAT}" ]]; then
                continue
            fi
            if [[ "$app" == "termux-widget" ]] && [[ -n "${DISABLE_WIDGET}" ]]; then
                continue
            fi
            if [[ "$app" == "termux-api" ]] && [[ -n "${DISABLE_API}" ]]; then
                continue
            fi
            if [[ "$app" == "termux-boot" ]] && [[ -n "${DISABLE_BOOT}" ]]; then
                continue
            fi
            if [[ "$app" == "termux-styling" ]] && [[ -n "${DISABLE_STYLING}" ]]; then
                continue
            fi
            if [[ "$app" == "termux-gui" ]] && [[ -n "${DISABLE_GUI}" ]]; then
                continue
            fi
            if [[ "$app" == "termux-x11" ]]; then
                continue
            fi
            pushd "$app"
                ./gradlew assembleDebug
            popd
        done
    else
        if [[ "${CI-}" == "true" ]]; then
            export JAVA_HOME=/usr/lib/jvm/temurin-21-jdk-amd64
            sudo update-alternatives --set java "$JAVA_HOME/bin/java"
        fi
        ./gradlew assembleDebug
    fi

    popd
}

# Funktion, um die APK zu kopieren
move_apks() {
    if [[ "$TERMUX_APP_TYPE" == "f-droid" ]]; then
        local build_dir="app/build/outputs/apk/debug"
    else
        local build_dir="build/outputs/apk/debug"
    fi

    if [ -z "${DISABLE_X11}" ]; then
        for apk in termux-apps-main/termux-x11/lorie-app/build/outputs/apk/*/debug/*.apk; do
            mv "$apk" "$TERMUX_APP__PACKAGE_NAME-$TERMUX_APP_TYPE-$(basename $apk)"
        done
    fi

    if [[ -z "${DISABLE_TERMINAL}" ]] || \
        [[ -z "${DISABLE_TASKER}" ]] || \
        [[ -z "${DISABLE_FLOAT}" ]] || \
        [[ -z "${DISABLE_WIDGET}" ]] || \
        [[ -z "${DISABLE_API}" ]] || \
        [[ -z "${DISABLE_BOOT}" ]] || \
        [[ -z "${DISABLE_STYLING}" ]] || \
        [[ -z "${DISABLE_GUI}" ]]; then
        for apk in termux-apps-main/*/"$build_dir"/*.apk; do
            mv "$apk" "$TERMUX_APP__PACKAGE_NAME-$TERMUX_APP_TYPE-$(basename $apk)"
        done
    fi
}

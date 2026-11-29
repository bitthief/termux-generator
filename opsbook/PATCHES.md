# The patch folders, audited (2026-11-29)

Every file under `f-droid-patches/`, `play-store-patches/` and `plugins/` is applied with `patch -p1` (sorted
by name, folder by folder: `scripts/termux_generator_utils.sh` apply_patches). This build uses the f-droid
type, so `f-droid-patches/` is what runs; `play-store-patches/` and the plugin's patches come from upstream
termux-generator and are carried unchanged so the fork stays a plain merge of upstream.

How it was checked:
- origin: `git diff origin/main` (upstream robertkirkman/termux-generator 4e0dda0; the fork is 0 commits behind).
- applies: each folder applied for real, in the build's sorted order and cumulatively, with `patch -p1 --forward`, against
  - termux/termux-packages at the pin e0ce77d242bb9f9adb48cc38dca4d69b3b6d0af9 and at its tip 22c225726ce6f8387a9d81837a3f896527b3b67b (2026-11-29),
  - the app repos' tips (termux-app 8629e632, termux-api fc26ce17, termux-float 75352bde, termux-gui be24a5f3, termux-tasker dbf685fe, termux-widget b3aacb81, termux-am-library ba77d877),
  - termux-play-store/termux-packages 1d36a622 and termux-play-store/termux-apps fea9fe2c (their tips).
  The bootstrap patches were applied before the generator's name rename. That rename runs first in a real build, but
  no hunk's context holds a string the rename changes. A patch that `--forward` reports as "reversed or previously
  applied" is already in its target: upstream covers it.
- breaks-on-bump: the patch's context or removed lines hold a recipe's `TERMUX_PKG_VERSION`, `TERMUX_PKG_REVISION`,
  `TERMUX_PKG_SHA256` or a versioned URL, so the next upstream bump of that package makes `patch` reject it and stops
  the build. Fuzz and offset are noted where they occurred: the patch still applies, but its context is drifting.

| patch | origin | purpose | still-needed | breaks-on-bump |
|---|---|---|---|---|
| f-droid-patches/app-patches/auto-hide-extra-keys.patch | upstream termux-generator, unchanged | termux-app: the extra-keys row hides while a hardware keyboard is connected (a setting) | yes: applies at the app tips, not in termux-app | no |
| f-droid-patches/app-patches/increase-gradle-memory.patch | upstream, unchanged | termux-app gradle.properties: the build's JVM heap from 2 GB to 8 GB | yes: applies at the tip | no |
| f-droid-patches/app-patches/local-bootstraps.patch | upstream, unchanged | termux-app embeds the bootstraps built here (its download of the release bootstraps and their ndkBuild removed) | yes: the generator's core (2 hunks with offset) | no |
| f-droid-patches/app-patches/local-maven.patch | upstream, unchanged | the plugins (tasker, float, api, widget) take termux-shared from mavenLocal (the copy built here), not a jitpack commit | yes (1 hunk with offset) | no |
| f-droid-patches/app-patches/local-termux-am-library.patch | upstream, unchanged | termux-shared builds the termux-am-library copy moved into termux-app as a project, not the published v2.0.0 | yes (1 hunk with offset) | no |
| f-droid-patches/app-patches/local-termux-gui.patch | upstream, unchanged | termux-gui: the gen-proto-keycodes task (registered only off GitHub Actions, it needs the SDK's sources) is never registered | yes | no |
| f-droid-patches/app-patches/multi-window.patch | upstream, unchanged | termux-app: multi-window support (launchMode standard, a new-window button shown in multi-window mode) | yes; 23 hunks applied with offset, the most fragile app patch | no (no version context; offset drift) |
| f-droid-patches/bootstrap-patches/build-bootstraps.patch | upstream, unchanged | build-bootstraps.sh: build from source for a custom prefix, a way to skip the second stage, liblzma tweak | yes: applies at pin and tip | no |
| f-droid-patches/bootstrap-patches/build-package-support-subpackages.patch | upstream, unchanged | build-package.sh finds a package that is a subpackage of another recipe | yes: applies at pin and tip | no |
| f-droid-patches/bootstrap-patches/docker-fixes.patch | upstream, unchanged | toolchain copied instead of mounted, no AppArmor profile, free-space.sh kept in step with the builder | yes: applies at pin and tip | no |
| f-droid-patches/bootstrap-patches/name-change-helper.patch | upstream, unchanged | the renamed app id and user path also reach the sources of proot-distro, termux-tools, termux-am, command-not-found, kew, rust; the motd says it is a fork | yes: applies at pin and tip | no |
| f-droid-patches/bootstrap-patches/opengl-actual-package.patch | upstream, unchanged | opengl: drop the anti-build-dependency on mesa so the metapackage builds | yes: applies at pin and tip | no |
| f-droid-patches/bootstrap-patches/opsbook-download-fallback.patch | ours (this branch) | termux_download wrapped: the source cache (copied, then hashed), the origin and same-file mirrors (mirrors first only for origins known to fail the builders), Debian's tarball, retries on wrong bytes within a time budget (`OPSBOOK_DOWNLOAD_BUDGET`, default 1200 s; README, Downloads), each candidate gated by the recipe's sha256; a sources.log line per source for BUILDINFO | yes: upstream's termux_download has no mirror or fallback support (one URL per source) | no: one insert-only hunk whose context is the file's last lines |
| f-droid-patches/bootstrap-patches/opsbook-libxslt-gnome-mirror.patch | ours | libxslt from download.gnome.org's release tarball (other bytes, other sha256, CMake forced) because gitlab.gnome.org answered 406 to the build machine | unknown: gitlab.gnome.org served the recipe's file to dev on 2026-11-29 (sha256 matched); whether it still refuses the builders is not known | YES: its context holds libxslt's VERSION 1.1.45, REVISION and SHA256 |
| f-droid-patches/bootstrap-patches/opsbook-termux-tools-calling-user.patch | ours | termux-tools' intents go to the calling Android user (work and Knox profiles) | yes: the upstream scripts still fall back to user 0 | no: it counts the scripts it changes and stops the build when the count moves |
| f-droid-patches/bootstrap-patches/opsbook-ubuntu-index-retry.patch | ours | termux_download_ubuntu_packages fetches the Ubuntu package index with --fail and five retries into a .part file, and stops the build with a message when it cannot (upstream: a bare `curl -sL`, run 46237585883 died on one curl exit 35 after 52 minutes) | yes: upstream still fetches the index unretried | yes: a context change in the helper rejects it (patch --fuzz=0 in opsbook/test-ubuntu-index-retry.sh, run against the pin in the build check's Tests step) |
| f-droid-patches/bootstrap-patches/subversion-apr.patch | upstream, unchanged | subversion: add apr-1's include path | yes: applies at pin and tip | no |
| play-store-patches/app-patches/local-bootstraps.patch | upstream, unchanged | the Play Store app embeds the bootstraps built here (its ndkBuild and its bootstrap download removed) | not used by this build (f-droid); applies at termux-apps' tip (2 hunks with offset) | no |
| play-store-patches/bootstrap-patches/apr-util-1.6.5.patch | upstream, unchanged | apr-util 1.6.3 -> 1.6.5 | not used here; FAILS at termux-play-store's tip | YES (version, revision, sha256) |
| play-store-patches/bootstrap-patches/apt-gitlab-mirror.patch | upstream, unchanged | apt from salsa.debian.org instead of deb.debian.org | not used here; FAILS at the tip | YES (version, url, sha256) |
| play-store-patches/bootstrap-patches/bash-hostbuild.patch | upstream, unchanged | bash's build tools compiled with clang (GCC 15) | no: already in termux-play-store's tip (reported as previously applied) | no |
| play-store-patches/bootstrap-patches/build-bootstraps.patch | upstream, unchanged | generate-bootstraps.sh: termux-x11-nightly accepted as a package, control.tar.gz read when control.tar.xz is absent, the zip step changed | not used here; applies at the tip (1 hunk with offset) | no |
| play-store-patches/bootstrap-patches/build-package-support-subpackages.patch | upstream, unchanged | as the f-droid one | not used here; applies (1 hunk with offset) | no |
| play-store-patches/bootstrap-patches/docker-fixes.patch | upstream, unchanged | as the f-droid one, for toolchain 29 | not used here; FAILS at the tip (termux_setup_toolchain_29.sh is gone, free-space.sh hunk rejected) | no (the file moved) |
| play-store-patches/bootstrap-patches/enable-root-and-x11-packages.patch | upstream, unchanged | generate-bootstraps.sh also looks in root-packages and x11-packages | not used here; applies at the tip | no |
| play-store-patches/bootstrap-patches/foot-checksum.patch | upstream, unchanged | foot 1.27.0: a corrected sha256 | not used here; FAILS at the tip | YES (version, sha256) |
| play-store-patches/bootstrap-patches/golang-1.26.5.patch | upstream, unchanged | golang 1.26.4 -> 1.26.5 and the host Go | not used here; FAILS at the tip | YES (versions, sha256s) |
| play-store-patches/bootstrap-patches/name-change-helper.patch | upstream, unchanged | as the f-droid one | not used here; applies (2 hunks with offset) | no |
| play-store-patches/bootstrap-patches/opengl-actual-package.patch | upstream, unchanged | as the f-droid one | not used here; applies | no |
| play-store-patches/bootstrap-patches/tar-autoreconf.patch | upstream, unchanged | tar: autoreconf before configure, revision 3 | no: already in the tip (previously applied) | YES (version, revision, url) |
| play-store-patches/bootstrap-patches/termux_download_ubuntu_packages.patch | upstream, unchanged | the Ubuntu helper moves to 26.04 and libxml2's doxygen dependencies | no for its script hunks (already in the tip, previously applied); its libxml2 hunk is rejected at the tip | YES (libxml2 revision) |
| play-store-patches/bootstrap-patches/valac-depend-gir.patch | upstream, unchanged | valac depends on gobject-introspection and graphviz | not used here; applies (1 hunk with offset) | yes: its context holds vala's sha256 |
| plugins/gradle-project/f-droid-patches/bootstrap-patches/disable-mirrors.patch | upstream, unchanged | the gradle-project plugin: termux-tools without its mirror lists | not used here (no --plugin); applies at pin and tip | no |
| plugins/gradle-project/f-droid-patches/bootstrap-patches/openjdk-minimal-bootstrap.patch | upstream, unchanged | the gradle-project plugin: a minimal bootstrap around openjdk | not used here; applies at pin and tip | no |

Counts: 34 patch files. 31 are upstream termux-generator's, unchanged, and 3 are ours. Of the 31, the 18 play-store
and plugin files are not applied by this build. 3 are wholly or partly in their target already (play-store:
bash-hostbuild, tar-autoreconf, and termux_download_ubuntu_packages' script hunks), and 5 more fail at termux-play-store's tip. 8 carry version
context: 1 of ours (libxslt) and 7 play-store. Every f-droid patch applies at both the pin and the tip.

Dropped in this branch (both ours, replaced by opsbook-download-fallback.patch):
- `opsbook-source-mirrors.patch` rewrote TERMUX_PKG_SRCURL in apr-util, attr, libacl and openssh, with each recipe's
  version lines as context. apr-util's bump to 1.6.6 broke it (run 46193165194, "Hunk #1 FAILED"). The fallback's
  mirror map covers all four hosts: downloads.apache.org -> archive.apache.org/dist, download.savannah -> the csclub
  nongnu mirror and download-mirror.savannah.gnu.org, ftp.openbsd.org -> cdn.openbsd.org. Each was checked on
  2026-11-29 to serve the recipes' exact sha256.
- `opsbook-download-checksum-retry.patch` replaced termux_download's body to add the hand-kept source cache and five
  tries on a wrong checksum. Both survive in the wrapper, which leaves upstream's body untouched.

Not dropped, and why: the play-store and plugin patches are upstream termux-generator's. Deleting them here would
make every upstream merge conflict, and this build never applies them, so they cost nothing. Their breakage at
termux-play-store's tip is upstream's to fix (or to report there).

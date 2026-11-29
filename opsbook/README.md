# opsbook profiles

The opsbook additions to this fork: two Termux builds for a phone's other Android profiles (a work profile such
as Island's, and Knox's Secure Folder), each with its own package name, its own user path and a key-only sshd
reached through `adb forward`.

## Build (Linux, docker)

One installation's values live in `opsbook/local.conf` (gitignored; copy `opsbook/local.conf.example`): the
public key(s) the sshd accepts, the two profiles' Android user ids (`adb shell pm list users`), the two sshd ports
and, for the own package repository below, its URL base. The file is read as data (KEY=value, never run); an
unknown key or a malformed line stops the build; a flag on the command line beats the file.

```
cp opsbook/local.conf.example opsbook/local.conf      # then edit it
opsbook/opsbook-build.sh [--only island|knox] [--out DIR] [--min-free-gib N]
opsbook/opsbook-build.sh --dry-run                     # the checks and both commands, no docker
```

The user ids and the ports have no default (a port is never 8022, the primary Termux's: the build refuses it). Defaults otherwise:
Island `termux.island`, Knox `termux.knox`, both listening on 127.0.0.1; aarch64 only; the GUI, X11, API, widget,
float, styling and Tasker plugins left out (Boot stays). The names avoid `com.termux` (the generator's check
refuses it: its renames are a global sed). `f-droid-patches/bootstrap-patches/opsbook-libxslt-gnome-mirror.patch` fetches libxslt 1.1.45 from
download.gnome.org (GNOME's published sha256) because gitlab.gnome.org answered 406 to the builder's curl; it is
pinned to 1.1.45, so a libxslt bump upstream makes `patch` reject it - refresh the URL and sha256 then; it sets
`TERMUX_PKG_FORCE_CMAKE=true` (the release tarball ships configure as well).

**Downloads.** `opsbook-download-fallback.patch` wraps upstream's termux_download (its body stays upstream's; the
patch is one insert-only hunk against the file's last lines, so a recipe bump never touches it). For a source with a
sha256 it tries, in order: the file already at the destination; the local source cache - `opsbook/source-cache/`
(git-ignored, files named as the upstream URL's last segment, kept by hand) and `by-sha256/` (below), each file
copied and the copy hashed before it is used, a symlink never; then the origin and its same-file mirrors
(downloads.apache.org -> archive.apache.org/dist, download.savannah -> the csclub nongnu mirror and
download-mirror.savannah.gnu.org, ftp.gnu.org -> mirrors.kernel.org, ftp.openbsd.org -> cdn.openbsd.org,
invisible-mirror.net <-> invisible-island.net) - the origin first, except the origins seen failing the builders
(invisible-mirror.net, downloads.apache.org, download.savannah, ftp.openbsd.org), whose mirrors go first; last
Debian's pool (`<name>_<version>.orig.tar.*`, byte for byte upstream's tarball for most packages - dialog's is).
Every candidate goes through upstream's download and checksum check, so nothing but the recipe's exact bytes is ever
used. A candidate that answers with other bytes (a transfer cut short, a page served to a datacentre address instead
of the file) gets up to five rounds 30 s apart; one that fails outright has had upstream's retries. Time bound: no
new try starts once `OPSBOOK_DOWNLOAD_BUDGET` seconds (default 1200) have passed since a source's first try (the
builder container sees only what docker exec passes it: `TERMUX_DOCKER_EXEC_EXTRA_ARGS='--env OPSBOOK_DOWNLOAD_BUDGET=600'`
exported before the build sets it - the generator calls upstream's scripts/run-docker.sh, which adds it to docker
exec); a try under way runs to upstream's curl limits (30 s to connect, retries within 120 s, a
minute under 1 kB/s fails it, two more tries 60 s apart), so one source costs at most the budget plus one such try.
Without a sha256 the origin alone is tried, as upstream does. The build machine keeps `apt-2.8.4.tar.bz2` in
`opsbook/source-cache/` (sha256 13b4cf69…, the recipe's value) since salsa.debian.org began refusing it (HTTP/2
PROTOCOL_ERROR, November 2026) - salsa's archive is generated, no mirror has those bytes; on another machine, put the
file there first. BUILDINFO lists each hand-kept file with its sha256 (`source_cache:`) and, per profile, every
source the build fetched with who supplied it (`<profile>.source: <sha256> <file> present|cache|mirror|origin|debian
<host>`).
Every verified download is also stored under `termux-packages-main/opsbook-source-cache/by-sha256/<sha256>`;
`--source-cache-dir DIR` seeds each build from DIR and copies new files back after every step that downloads, failed
or not - regular files only, each kept only when it hashes to its name (the CI keeps DIR in GitHub's cache, restored
outside the checkout and checked file by file, never saved by a 'tip' run; see the workflow's header). B's signing
job must not restore that cache, or must validate it the same way: a cache entry is not trusted input.
`opsbook/PATCHES.md` lists every patch file with its origin, purpose, whether it is still needed and whether a
version bump breaks it.

**Version pins.** termux-packages is built at the commit in `opsbook/termux-packages.pin` (committed; the verifier
reads the same file) unless `--termux-packages-commit <full sha>` names another one; `--termux-packages-commit tip`
builds the branch tip, and in a run of both profiles the second then takes the commit the first one got
(`OPSBOOK_TERMUX_PACKAGES_COMMIT` for build-termux.sh, which on its own still clones the tip). BUILDINFO records the
commit (`<profile>.termux_packages_commit`) and where it came from (`termux_packages_pin_source`). Moving the pin is a
commit of that file. An upstream bump makes `patch` reject libxslt 1.1.45 (the gnome mirror patch: its context holds
the recipe's version lines); refresh it against the new recipe and check the sha256 against the new origin.
The output is `opsbook-out/<UTC stamp>/` (git-ignored, must be new or empty): `island/` and `knox/` with
`*-debugsigned.apk` and the build logs, `BUILDINFO` (fork commit, key fingerprint, the termux repos' commits,
the builder image digest, exit codes, timings) and `SHA256SUMS`. Give `--out` a folder outside every synced
tree: a build log written inside a synced folder came back as a sync conflict in the middle of a build, and what
gets signed is never left where another machine can write.

The preflight refuses a real run without docker, bash 4, JDK 17+, an Android SDK with accepted licenses, aapt2 in
its build-tools, or `--min-free-gib` free on the repo's and docker's filesystems (default 60). After each build
it checks the APKs: the package names (aapt2), the user path in the dex, and the bootstrap's `etc/bash.bashrc`
(the key-only sshd block present, no `passwd` pipe).

## The profiles' own package repository

Every package has its prefix compiled in (`/data/user/<uid>/termux.island/files/usr`, `/data/user/<uid>/termux.knox/files/usr`),
so upstream Termux's packages do not run in a profile and the two profiles cannot share a repository. With the
repository options each profile's bootstrap names its own source and nothing else, and `pkg update`/`pkg upgrade`
never look at upstream:

```
opsbook/opsbook-build.sh --repo-url-base https://<host> --repo-key opsbook/repo-key.gpg \
    [--packages opsbook/packages.list] [--termux-packages-commit <sha>] [--only island|knox]
```

(`REPO_URL_BASE` and `REPO_KEY` may stand in `opsbook/local.conf` instead.)

- **In the bootstrap** (three recipe blocks appended by `opsbook_own_repo_recipes`, each wrapping the recipe's own
  step, so an upstream change to a step's body needs no new patch; a recipe that lost its marker stops the build):
  apt's `sources.list` is the one line `deb <base>/<package name> stable main`; termux-keyring ships the repository
  key alone, linked alone into `etc/apt/trusted.gpg.d` (`pkg` rewrites sources.list without `signed-by`, so every key
  in that folder is trusted for every source - the folder holds one); termux-tools' mirror list is that URL alone
  with `chosen_mirrors` pointing at it (`termux-change-repo` has nothing else to offer). The build reads all of it
  back from the built bootstrap and fails the profile otherwise.
- **The debs.** What the bootstrap build made is kept in `<out>/<profile>/debs/`; `--packages FILE` builds more, one
  by one in the profile's container with their dependencies from source, a log each in `packages/`, the result per
  package in `PACKAGES`. A package that fails is reported and the rest go on; below `--packages-min-free-gib` the
  rest are skipped. `opsbook/packages.list` is what the profiles install with `pkg` - keep the two in step.
- **The repository** is laid out UNSIGNED in `<out>/<profile>/repo/` by `opsbook-repo.py build` (standard library
  only): `pool/`, `dists/stable/main/binary-aarch64/Packages{,.gz,.xz}`, `Release`, `SHA256SUMS`; one version per
  package, `-static` packages left out, a `Depends` nothing provides is a WARN in `repo.log` (`--strict` fails).
  `opsbook-repo.py verify --repo DIR [--keyring FILE]` checks Release against the indexes, the indexes against the
  pool and, with a keyring, both signatures. A deb whose control file names one of the index's own fields
  (Filename, Size, the hashes) or any field twice is refused. The build lays a repository out only after the
  profile's APK read-back passed, and writes `<out>/<profile>/REPO-BUILT` beside it (this host, the fork's commit,
  the Release's sha256).
- **One Release per instance**: the suite is `stable` for both (termux-tools' `pkg` writes `stable` into
  sources.list itself, so the suite cannot differ), and the Release's Origin, Label (`opsbook <package name>`) and
  Codename (`island`, `knox`) do. apt remembers them: a profile served the other instance's repository asks before
  it takes a Release whose Origin, Label or Codename changed, and `verify` refuses a Release where they disagree.
- **Valid-Until**: the Release is valid 90 days from its Date. After that the phone's apt says the Release file
  is expired and installs nothing from that repository - the fix is on the build machine:
  `opsbook-repo.py redate --repo DIR` (a new Date and Valid-Until, the old signatures removed), then sign and
  publish. The sign script refuses a Release with fewer than 60 days left, so every signature is over a fresh date;
  the monthly rebuild re-dates by itself. The Date is the build's own clock (`SOURCE_DATE_EPOCH` is not read);
  `verify` refuses a Date more than ten minutes ahead and a Valid-Until more than 90 days and a day ahead, so
  neither a wrong clock nor a hand-edited Release gets a signature that outlives the decided window.
- **Only what the signing machine verified or built itself is signed and published.** The sign script wants `REPO-VERIFIED` beside the
  repository, written by `opsbook/opsbook-repo-verify.sh --run-id ID --profile island|knox --out DIR` (the repository pinned in the script, a fork refused)
  after it checked a run of `.github/workflows/opsbook-build.yml` on GitHub: the run read from the API by its id (our
  workflow, event schedule/workflow_dispatch/push, branch main, our repository and not a fork, success), its commit on
  the hub's main, the artifact `opsbook-<profile>-repo` (one `repo.tar`) attested by that workflow at that commit
  (`gh attestation verify`, self-hosted runners denied), and the repository inside (files and folders under `repo/`
  only, `opsbook-repo.py verify`, the profile's Codename and Label, every name of `packages.list` at that commit
  present), and the build's inputs are this machine's - read from the debs themselves (the key-only sshd's keys, port,
  listen address and user in bash, apt's sources.list, termux-keyring's key) against `opsbook/local.conf`, and the
  `BUILDINFO` in `repo.tar` naming the run's commit and the termux-packages pin committed there
  (`opsbook/termux-packages.pin`), so a repository variable changed on GitHub without a commit gives no signable
  build. An older successful run verifies too (its age is shown): signing it is the signer's downgrade, not one the
  script refuses. Until one verified build has gone through a full cycle on a phone, a local build's `REPO-BUILT`
  (this host, every check passed, a clean tree, the Release as built) is signed too, and so is the re-sign of a
  repository published before this change; then `REPO-VERIFIED` alone. A `REPO-VERIFIED` that is there is the record
  read - a bad one is refused, never passed over for a `REPO-BUILT` beside it. After the two signatures the Release is compared
  with the record once more; a Release that changed meanwhile loses both signatures. That record is a guard against
  signing the wrong folder, not a proof against someone who can write to this account; the attestation trusts
  GitHub's runner image, the pinned actions and the builder image.
- **Signing** happens where the vault is, never in CI: the repository key is its own (not the APK keystore, not a
  personal key), in a GnuPG home of its own (mode 0700; keep it outside every repo and synced folder - the scripts
  check the mode, not the place), its passphrase in `OPSBOOK_REPO_SIGN_PASS` for the one command, from a password
  manager, never on a command line or in a file. The key is made once, the same way, by
  `opsbook-repo-keygen.sh --gnupghome DIR` (ed25519, sign-only, no expiry; it refuses a home that already holds a
  secret key and prints the fingerprint):

  ```
  OPSBOOK_REPO_SIGN_PASS=... opsbook/opsbook-repo-sign.sh --gnupghome DIR --key <40-hex fingerprint> \
      --repo <out>/island/repo --repo <out>/knox/repo
  opsbook/opsbook-repo-sign.sh --gnupghome DIR --key <fingerprint> --export-key opsbook/repo-key.gpg   # the public half, committed
  ```

  It writes `InRelease` and `Release.gpg`, verifies with the public half and stops that home's gpg-agent. Without
  the passphrase it lists what it would sign. One key signs both repositories; it is made once, by
  `opsbook-repo-keygen.sh` alone (the user ID and the algorithm are the script's).
- **Publishing** is `opsbook-repo-publish.sh --repo DIR --keyring opsbook/repo-key.gpg --dest HOST:/path/<package name>`
  (rsync over ssh; a dry run without `--apply`; it refuses an unsigned repository, another key, and a destination
  whose last segment is not the repository's own name). It sends in three passes - the pool, then the indexes and
  signatures together, then the deletes - and a rebuild keeps a package's version, so a rebuilt deb has the old
  name and other bytes. Between pass 1 and pass 2, and for as long as pass 2 has not run after a failure, the
  served index still names the old hash: the phone's apt answers a changed package with "Hash Sum mismatch" and
  installs nothing of it, packages that did not change install as before; running the publish again ends it.
  A phone that already has that version is not offered the rebuilt bytes (apt sees the same version) - a change
  that must reach the phone needs a version bump in the package's build. Where it is served and under which name
  is not decided in this repo; the DNS record and the web server's site are steps outside it.
- **CI** (`.github/workflows/opsbook-profile-repo.yml`, not run yet) is a build check: the same build on a GitHub
  runner from public inputs, both actions pinned by commit; its artifact carries no attestation and is never signed -
  its `ARTIFACT-SHA256SUMS` is written by the job that made the files and proves nothing about them. The build that
  is signed comes from `opsbook-build.yml` (a later change) through the verifier above. No signing key goes into GitHub.

**A key change or a URL change needs a new bootstrap**: an installed profile trusts the key and names the URL it was
built with. To move an installed profile by hand: replace `$PREFIX/etc/apt/sources.list`,
`$PREFIX/etc/termux/mirrors/default` and the key under `$PREFIX/share/termux-keyring` (and its link in
`etc/apt/trusted.gpg.d`), or reinstall the profile's Termux from the new build.

**An installed profile from before this section** still names upstream Termux: `pkg upgrade` there would install
packages built for `/data/data/com.termux` over working ones. Do not upgrade it; reinstall from a build with the
repository options (the app's data is lost with an uninstall - the profile holds its own files and the sshd key,
which must be set up again).

## First start on the phone

Open the profile's Termux once (the bootstrap installs) and its Termux:Boot once; the bootstrap's `bash.bashrc`
starts `sshd -f $PREFIX/etc/ssh/sshd_config.termux-generator` on 127.0.0.1 at the build's port. Never start a
plain `sshd` by hand in a profile Termux: it reads the default `sshd_config` and listens on 0.0.0.0:8022, taking
the primary Termux's port. The reach is `adb forward tcp:<n> tcp:<the profile's port>` from a machine with the
cable or wireless adb: on the phone tested a TCP connect to another profile's 127.0.0.1 times out (cross-profile
loopback is blocked below the per-uid network map), so the primary Termux cannot ssh to them.

## Sign (any Linux with the SDK's build-tools)

The debug-signed APKs carry termux-app's public test key: fine for a test install, never for the phone's daily
use. Re-sign with your own keystore; the password comes from `TERMUX_SIGN_PASS` alone (set for the one command
from a password manager, never on a command line or in a file):

```
TERMUX_SIGN_PASS=... opsbook/opsbook-sign.sh --keystore <keystore.p12> --in opsbook-out/<stamp>
```

The keystore is PKCS12, mode 0600, outside this repo and the output. Without `--keystore` the script lists what it would sign. It writes
`*-signed.apk` next to each debug APK, `SIGNED-SHA256SUMS`, and the certificate's sha256 into `BUILDINFO`; it
refuses when the signed APKs carry more than one certificate (the app and Termux:Boot share a Linux user).

## The calling user (termux-setup-storage and the other intent tools)

termux-tools' scripts pass `--user "$TERMUX__USER_ID"` to `am` and fall back to user 0 when the app does not export
it - this fork's app does not. In a profile (any user other than 0) TermuxAm then asks for user 0 from a profile
uid and Android refuses (SecurityException, INTERACT_ACROSS_USERS): `termux-setup-storage`, `termux-open`,
`termux-open-url`, `termux-reload-settings`, `termux-info` and the wake-lock pair fail there.
`f-droid-patches/bootstrap-patches/opsbook-termux-tools-calling-user.patch` makes the fallback the caller's own
Android user (`id -u` / 100000; 0 in the main profile, as before; an exported numeric `TERMUX__USER_ID` still wins).
The recipe rewrites the one fallback line in the seven scripts that carry it and stops the build when it finds any
other number of them, so an upstream change is seen at build time. It takes effect with the next bootstrap build
(a rebuild and a re-sign of the profile apps); an installed profile Termux keeps the old scripts until then.

## Test

```
bash opsbook/test-key-only-sshd.sh     # check_ssh_options and the generated bash.bashrc, no docker
bash opsbook/test-own-repo.sh          # the own-repository recipe blocks, the option checks, the build's bootstrap read-back,
                                       # opsbook-repo.py, signing with a throwaway key, publishing with rsync stubbed; no docker, no network
bash opsbook/test-calling-user.sh      # the termux-tools calling-user fallback (the intent as the caller's Android user), no docker;
                                       # TERMUX_TOOLS_SRC=<extracted termux-tools at the recipe's version> adds the real scripts
```

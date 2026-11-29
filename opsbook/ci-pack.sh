#!/bin/bash
# opsbook/ci-pack.sh <dir> <zip> - the CI build check's output packed into ONE .zip for actions/upload-artifact, which refuses
# a file name with a colon - and every Debian package with an epoch has one (ca-certificates-java_1:2026.11.05-1_all.deb,
# run 46230070063). A zip member may carry any name, so the files travel unrenamed and ARTIFACT-SHA256SUMS still matches
# them after `unzip`. The */bootstrap folders stay out (as the upload's own exclusion did); symlinks are stored as links,
# never followed. After packing: the zip's CRCs are tested and its member list must equal the folder's file list, or the
# zip is removed and the script fails. Archives are .zip, never .tar.gz (the opsbook rule).
set -euo pipefail
die() { echo "ci-pack: $*" >&2; exit 1; }
[ $# -eq 2 ] || die "usage: ci-pack.sh <dir> <zip>"
dir="$1"; zip="$2"
[ -d "$dir" ] && [ ! -L "$dir" ] || die "$dir is not a folder"
[ ! -e "$zip" ] || die "$zip exists - refusing to add to it"
case "$zip" in /*) ;; *) zip="$PWD/$zip";; esac
case "$zip" in "$(cd "$dir" && pwd)"/*) die "the zip must not be inside $dir";; esac
command -v zip >/dev/null && command -v unzip >/dev/null || die "zip and unzip are needed"

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
# the files to pack, relative, bootstrap folders left out (a folder named bootstrap at any depth below a profile)
(cd "$dir" && find . \( -type f -o -type l \) ! -path '*/bootstrap/*' -print | sed 's|^\./||' | LC_ALL=C sort) > "$T/want"
[ -s "$T/want" ] || die "$dir holds nothing to pack"
# -y: a symlink stays a link; -X: no extra attributes; -@: the names from stdin (no glob, no word splitting)
(cd "$dir" && zip -q -y -X -@ "$zip" < "$T/want") || { rm -f "$zip"; die "zip failed"; }
unzip -tq "$zip" > "$T/test" 2>&1 || { cat "$T/test" >&2; rm -f "$zip"; die "the zip's CRC test failed"; }
# -Z1 lists the stored names verbatim, one per line (directories end in / and are not stored here)
unzip -Z1 "$zip" | LC_ALL=C sort > "$T/got"
if ! cmp -s "$T/want" "$T/got"; then
  diff "$T/want" "$T/got" >&2 || true
  rm -f "$zip"; die "the zip's members differ from the folder's files"
fi
echo "ci-pack: $(wc -l < "$T/want") file(s) into $zip ($(du -h "$zip" | cut -f1))"

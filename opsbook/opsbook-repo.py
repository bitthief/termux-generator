#!/usr/bin/env python3
"""opsbook-repo.py - an apt repository of our own for one profile Termux, from the .deb files its build left.

Every package of a profile build carries that build's prefix (the package name and the Android user) compiled
in, so a profile cannot install from upstream's repository and gets one of its own: one repository per
instance, holding exactly what our build produced.

  build   --debs DIR --out DIR --instance NAME [--arch aarch64] [--with-static] [--date EPOCH] [--valid-days 90]
          pool/main/<p>/<name>_<version>_<arch>.deb, dists/stable/main/binary-<arch>/Packages{,.gz,.xz},
          dists/stable/Release (Valid-Until = Date + 90 days) and SHA256SUMS. Unsigned: opsbook-repo-sign.sh
          writes InRelease and Release.gpg.
  redate  --repo DIR [--date EPOCH] [--valid-days 90]
          a new Date and Valid-Until for the same packages; the signatures are removed (sign again).
  verify  --repo DIR [--keyring FILE] [--min-valid-days N]
          Release against the indexes, the indexes against the pool, SHA256SUMS against every file, Valid-Until
          present and not passed (with --min-valid-days: at least that far off); with --keyring also InRelease
          and Release.gpg by gpgv (and that InRelease's text is Release's).
  inputs  --repo DIR --instance NAME --user N --port P --listen ADDR --authorized-key FILE --repo-url URL --repo-key FILE
          what the build put into the packages that carry this machine's choices, read from the debs themselves: the
          bash deb's etc/bash.bashrc under /data/user/<N>/<instance> (the key-only sshd's key block, Port, ListenAddress),
          the apt deb's etc/apt/sources.list (the one line `deb URL stable main`) and termux-keyring's key (byte for
          byte, the only one in trusted.gpg.d). opsbook-repo-verify.sh runs it before a workflow build is signed.

Standard library only. A file name never carries the epoch's colon (Windows and some sync tools refuse it); the
Version field keeps it. Exit 0 ok, 1 a check failed, 2 usage.
"""
import argparse
import gzip
import hashlib
import io
import lzma
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
from email.utils import formatdate, parsedate_to_datetime

# The suite stays "stable" for both instances: termux-tools' pkg writes `deb <mirror> stable main` itself and probes
# <mirror>/dists/stable/Release, so another suite name would be undone at the first `pkg` call. What tells the two
# repositories apart for apt is Origin, Label and Codename (the instance's last name part: island, knox): apt keeps
# them from the first update and refuses a later Release that carries other values until that is accepted by hand.
SUITE = "stable"
COMPONENT = "main"
VALID_DAYS = 90  # the Release carries Valid-Until, 90 days
DATE_SKEW = 600  # verify: a Release Date at most this many seconds ahead of the clock
VALID_SLACK = 86400  # verify: Valid-Until at most VALID_DAYS plus this ahead of the clock
# Fields the index writes itself (or that describe an index entry): a control file carrying one would put a second,
# package-chosen value into its stanza.
INDEX_FIELDS = {"filename", "size", "md5sum", "sha1", "sha256", "sha512", "description-md5"}
NAME_RE = re.compile(r"^[a-z0-9][a-z0-9+.-]+$")
VERSION_RE = re.compile(r"^(?:[0-9]+:)?[0-9][A-Za-z0-9.+~-]*$")
INSTANCE_RE = re.compile(r"^[a-z][a-z0-9.-]{1,62}$")
# The order apt-ftparchive writes; anything else follows in the control file's order.
FIELD_ORDER = ["Package", "Architecture", "Version", "Multi-Arch", "Priority", "Essential", "Section", "Maintainer",
               "Installed-Size", "Provides", "Pre-Depends", "Depends", "Recommends", "Suggests", "Conflicts", "Breaks",
               "Replaces", "Enhances", "Homepage"]


class RepoError(Exception):
    pass


def ar_members(path, want="control.tar"):
    """Yield (name, bytes) for each member of a .deb (a plain ar archive) whose name starts with want."""
    with open(path, "rb") as f:
        if f.read(8) != b"!<arch>\n":
            raise RepoError(f"{path}: not an ar archive")
        while True:
            head = f.read(60)
            if not head:
                return
            if len(head) != 60 or head[58:60] != b"`\n":
                raise RepoError(f"{path}: a broken ar header")
            name = head[0:16].decode("ascii", "replace").strip().rstrip("/")
            try:
                size = int(head[48:58].decode("ascii").strip())
            except ValueError:
                raise RepoError(f"{path}: a broken ar size") from None
            if name.startswith(want):
                data = f.read(size)
                if len(data) != size:
                    raise RepoError(f"{path}: cut short in {name}")
                yield name, data
            else:
                f.seek(size, os.SEEK_CUR)
            if size % 2:
                f.seek(1, os.SEEK_CUR)


def control_of(path):
    """The control file of a .deb as a list of (field, value) in file order; continuation lines kept."""
    for name, data in ar_members(path):
        if name == "control.tar.xz":
            raw = lzma.decompress(data)
        elif name == "control.tar.gz":
            raw = gzip.decompress(data)
        elif name == "control.tar":
            raw = data
        else:
            raise RepoError(f"{path}: {name} is a compression this tool does not read")
        with tarfile.open(fileobj=io.BytesIO(raw)) as tar:
            for member in tar:
                if member.name.lstrip("./") == "control" and member.isfile():
                    try:
                        text = tar.extractfile(member).read().decode("utf-8")
                    except UnicodeDecodeError:
                        raise RepoError(f"{path}: the control file is not UTF-8") from None
                    return parse_control(text, path)
        raise RepoError(f"{path}: no control file in {name}")
    raise RepoError(f"{path}: no control.tar member")


def data_files(path):
    """The regular files and links of a .deb's data.tar: {normalised path: bytes, or ('link', target)}."""
    out = {}
    for name, data in ar_members(path, "data.tar"):
        if name == "data.tar.xz":
            raw = lzma.decompress(data)
        elif name == "data.tar.gz":
            raw = gzip.decompress(data)
        elif name == "data.tar":
            raw = data
        else:
            raise RepoError(f"{path}: {name} is a compression this tool does not read")
        with tarfile.open(fileobj=io.BytesIO(raw)) as tar:
            for member in tar:
                key = "/" + member.name.lstrip("./")
                if member.isfile():
                    out[key] = tar.extractfile(member).read()
                elif member.issym() or member.islnk():
                    out[key] = ("link", member.linkname)
        return out
    raise RepoError(f"{path}: no data.tar member")


def cmd_inputs(args):
    """The machine's choices as the debs carry them; every difference is listed, exit 1 on any."""
    root = os.path.abspath(args.repo)
    idx = os.path.join(root, "dists", SUITE, "main", f"binary-{args.arch}", "Packages")
    if not os.path.isfile(idx):
        raise RepoError(f"{idx}: missing")
    with open(idx, encoding="utf-8") as f:
        stanzas = list(parse_index(f.read()))
    def deb_of(pkg):
        hits = [d for d in stanzas if d.get("Package") == pkg]
        if len(hits) != 1:
            raise RepoError(f"the index holds {len(hits)} stanzas of {pkg}, not one")
        rel = hits[0].get("Filename", "")
        full = os.path.normpath(os.path.join(root, rel))
        if not rel or not full.startswith(root + os.sep) or not os.path.isfile(full):
            raise RepoError(f"{pkg}: its Filename {rel!r} is not a file in the repository")
        return data_files(full)
    def lines_of(raw):
        return [ln.strip() for ln in raw.decode("utf-8").replace("\r", "").splitlines() if ln.strip() and not ln.lstrip().startswith("#")]
    prefix = f"/data/user/{args.user}/{args.instance}/files/usr"
    bad = []
    bash = deb_of("bash")
    rc = bash.get(f"{prefix}/etc/bash.bashrc")
    if not isinstance(rc, bytes):
        bad.append(f"bash: no {prefix}/etc/bash.bashrc (another user or instance?)")
    else:
        text = rc.decode("utf-8")
        blocks = re.findall(r"<<'__TG_KEYS__'\n(.*?)\n__TG_KEYS__\n", text, re.S)
        with open(args.authorized_key, "rb") as f:
            want_keys = lines_of(f.read())
        markers = len(re.findall(r"__TG_KEYS__", text))
        if len(blocks) != 1 or markers != 2:
            bad.append(f"bash: {len(blocks)} authorized-key block(s) and {markers} __TG_KEYS__ marker(s) in bash.bashrc, not one block and two")
        elif lines_of(blocks[0].encode("utf-8")) != want_keys:
            bad.append(f"bash: the authorized keys in bash.bashrc are not {args.authorized_key}'s")
        for key, want in (("Port", str(args.port)), ("ListenAddress", args.listen)):
            got = set(re.findall(rf"\b{key} ([^\s']+)'", text))
            if got != {want}:
                bad.append(f"bash: sshd's {key} in bash.bashrc is {sorted(got) or 'missing'}, not {want}")
    apt = deb_of("apt")
    src = apt.get(f"{prefix}/etc/apt/sources.list")
    want_src = [f"deb {args.repo_url} stable main"]
    if not isinstance(src, bytes):
        bad.append(f"apt: no {prefix}/etc/apt/sources.list")
    elif lines_of(src) != want_src:
        bad.append(f"apt: sources.list says {lines_of(src)}, not {want_src}")
    keyring = deb_of("termux-keyring")
    with open(args.repo_key, "rb") as f:
        want_key = f.read()
    if keyring.get(f"{prefix}/share/termux-keyring/opsbook-profile-repo.gpg") != want_key:
        bad.append(f"termux-keyring: its opsbook-profile-repo.gpg is not {args.repo_key}")
    trusted = sorted(k for k in keyring if k.startswith(f"{prefix}/etc/apt/trusted.gpg.d/"))
    if trusted != [f"{prefix}/etc/apt/trusted.gpg.d/opsbook-profile-repo.gpg"]:
        bad.append(f"termux-keyring: trusted.gpg.d holds {[os.path.basename(t) for t in trusted]}, not the one key")
    for b in bad:
        print(f"[!] {b}", file=sys.stderr)
    if bad:
        return 1
    print(f"inputs: {root} - the key, port {args.port}, listen {args.listen}, user {args.user}, {args.repo_url} and the repository key are this machine's")
    return 0


def parse_control(text, path):
    fields = []
    seen = set()
    for line in text.splitlines():
        if not line.strip():
            if fields:
                break
            continue
        if line[0] in " \t":
            if not fields:
                raise RepoError(f"{path}: the control file starts with a continuation line")
            fields[-1] = (fields[-1][0], fields[-1][1] + "\n" + line)
            continue
        key, sep, value = line.partition(":")
        if not sep or not re.match(r"^[A-Za-z0-9][A-Za-z0-9-]*$", key):
            raise RepoError(f"{path}: a control line that is not 'Field: value': {line[:60]!r}")
        if key.lower() in INDEX_FIELDS:
            raise RepoError(f"{path}: the control file carries {key}, a field of the index, not of a package")
        if key.lower() in seen:
            raise RepoError(f"{path}: the control file names {key} twice")
        seen.add(key.lower())
        fields.append((key, value.strip()))
    return fields


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def stanza(fields, filename, size, sha256):
    d = dict(fields)
    lines = []
    seen = set()
    for key in FIELD_ORDER:
        if key in d:
            lines.append(f"{key}: {d[key]}")
            seen.add(key)
    description = None
    for key, value in fields:
        if key in seen:
            continue
        if key == "Description":
            description = value
            continue
        lines.append(f"{key}: {value}")
    lines.append(f"Filename: {filename}")
    lines.append(f"Size: {size}")
    lines.append(f"SHA256: {sha256}")
    if description is not None:
        lines.append(f"Description: {description}")
    return "\n".join(lines) + "\n"


def collect(debs_dir, arch, with_static):
    """The packages to publish: name -> record. One version per name; a second one is an error, not a choice."""
    found = {}
    names = sorted(n for n in os.listdir(debs_dir) if n.endswith(".deb"))
    if not names:
        raise RepoError(f"{debs_dir}: no .deb files")
    for n in names:
        path = os.path.join(debs_dir, n)
        if os.path.islink(path) or not os.path.isfile(path):
            raise RepoError(f"{path}: not a plain file")
        fields = control_of(path)
        d = dict(fields)
        for need in ("Package", "Version", "Architecture"):
            if not d.get(need):
                raise RepoError(f"{path}: no {need} field")
        name, version, parch = d["Package"], d["Version"], d["Architecture"]
        if not NAME_RE.match(name):
            raise RepoError(f"{path}: a package name apt would refuse: {name!r}")
        if not VERSION_RE.match(version):
            raise RepoError(f"{path}: a version this tool does not take: {version!r}")
        if parch not in (arch, "all"):
            raise RepoError(f"{path}: architecture {parch}, this repository is {arch}")
        if name.endswith("-static") and not with_static:
            continue
        if name in found:
            raise RepoError(f"{name}: two files ({os.path.basename(found[name]['path'])} and {n}) - "
                            "the debs folder holds more than one build")
        found[name] = {"path": path, "fields": fields, "version": version, "arch": parch}
    if not found:
        raise RepoError(f"{debs_dir}: nothing left to publish")
    return found


def unresolved(packages):
    """Depends and Pre-Depends no package here satisfies by name or Provides (versions are apt's to check)."""
    have = set(packages)
    for rec in packages.values():
        for item in dict(rec["fields"]).get("Provides", "").split(","):
            item = item.strip().split(" ")[0].split("(")[0]
            if item:
                have.add(item)
    lines = []
    for name in sorted(packages):
        d = dict(packages[name]["fields"])
        for field in ("Pre-Depends", "Depends"):
            for group in d.get(field, "").replace("\n", " ").split(","):
                alts = [a.strip().split(" ")[0].split("(")[0].split(":")[0] for a in group.split("|") if a.strip()]
                if alts and not any(a in have for a in alts):
                    lines.append(f"{name}: {field} {' | '.join(alts)} is not in this repository")
    return lines


def pool_name(name, version, arch):
    plain = version.split(":", 1)[1] if ":" in version else version
    prefix = name[:4] if name.startswith("lib") else name[:1]
    return f"pool/{COMPONENT}/{prefix}/{name}/{name}_{plain}_{arch}.deb"


def write_bytes(path, data):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "wb") as f:
        f.write(data)


def codename_of(instance):
    """termux.island -> island: the Codename that tells one instance's Release from the other's."""
    return instance.rsplit(".", 1)[-1]


def release_date(epoch):
    return formatdate(epoch, usegmt=True).replace("GMT", "UTC")


def release_epoch(text):
    """A Release Date or Valid-Until line's value as a Unix time, None when it is not one."""
    try:
        return int(parsedate_to_datetime(text.replace("UTC", "GMT")).timestamp())
    except (TypeError, ValueError):
        return None


def valid_days_of(args):
    if not 1 <= args.valid_days <= VALID_DAYS:
        raise RepoError(f"--valid-days {args.valid_days}: 1 to {VALID_DAYS} (verify refuses a longer one)")
    return args.valid_days


def cmd_build(args):
    valid_days = valid_days_of(args)
    if not INSTANCE_RE.match(args.instance):
        raise RepoError(f"--instance {args.instance!r}: lowercase letters, digits, dots and dashes")
    codename = codename_of(args.instance)
    if not re.match(r"^[a-z][a-z0-9-]*$", codename) or codename == SUITE:
        raise RepoError(f"--instance {args.instance!r}: its last part {codename!r} cannot be a Codename")
    if not re.match(r"^[a-z0-9_]+$", args.arch):
        raise RepoError(f"--arch {args.arch!r}")
    out = os.path.abspath(args.out)
    if os.path.exists(out) and os.listdir(out):
        raise RepoError(f"--out {out} exists and is not empty")
    packages = collect(args.debs, args.arch, args.with_static)
    os.makedirs(out, exist_ok=True)

    stanzas = []
    for name in sorted(packages):
        rec = packages[name]
        rel = pool_name(name, rec["version"], rec["arch"])
        dest = os.path.join(out, rel)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        shutil.copyfile(rec["path"], dest)
        os.chmod(dest, 0o644)
        stanzas.append(stanza(rec["fields"], rel, os.path.getsize(dest), sha256_file(dest)))
    index = "\n".join(stanzas).encode("utf-8")

    # The Release Date is the moment of the build (or --date), never SOURCE_DATE_EPOCH: Valid-Until counts from it,
    # and a reproducible-build variable set for the packages would back- or forward-date the repository.
    date = int(args.date) if args.date is not None else int(time.time())
    bindir = f"{COMPONENT}/binary-{args.arch}"
    dists = os.path.join(out, "dists", SUITE)
    gz = io.BytesIO()
    with gzip.GzipFile(fileobj=gz, mode="wb", mtime=0, filename="") as g:
        g.write(index)
    files = {
        f"{bindir}/Packages": index,
        f"{bindir}/Packages.gz": gz.getvalue(),
        f"{bindir}/Packages.xz": lzma.compress(index, preset=6),
    }
    for rel, data in files.items():
        write_bytes(os.path.join(dists, rel), data)
    release = [
        f"Origin: opsbook {args.instance}",
        f"Label: opsbook {args.instance}",
        f"Suite: {SUITE}",
        f"Codename: {codename}",
        f"Date: {release_date(date)}",
        f"Valid-Until: {release_date(date + valid_days * 86400)}",
        f"Architectures: {args.arch}",
        f"Components: {COMPONENT}",
        f"Description: packages built for the profile Termux {args.instance} (its own prefix; nothing else installs there)",
        "SHA256:",
    ]
    for rel in sorted(files):
        release.append(f" {hashlib.sha256(files[rel]).hexdigest()} {len(files[rel])} {rel}")
    write_bytes(os.path.join(dists, "Release"), ("\n".join(release) + "\n").encode("utf-8"))
    write_sums(out)
    missing = unresolved(packages)
    for line in missing:
        print(f"  [{'FAIL' if args.strict else 'WARN'}] {line}")
    if missing and args.strict:
        raise RepoError(f"{len(missing)} dependency(ies) no package of this repository provides (--strict)")
    print(f"repo: {out} - {len(packages)} package(s) for {args.instance} ({args.arch}), codename {codename}, "
          f"valid {valid_days} days, unsigned")
    return 0


def cmd_redate(args):
    """A new Date and Valid-Until for a repository whose packages did not change: the signatures go (they were over
    the old text), SHA256SUMS is written again, and a REPO-VERIFIED or REPO-BUILT beside the repository that named the
    old Release names the new one - a record that did not name it is left alone, so the sign script still refuses."""
    valid_days = valid_days_of(args)
    root = os.path.abspath(args.repo)
    dists = os.path.join(root, "dists", SUITE)
    release_path = os.path.join(dists, "Release")
    if not os.path.isfile(release_path):
        raise RepoError(f"{release_path}: missing")
    old_sha = sha256_file(release_path)
    with open(release_path, encoding="utf-8") as f:
        lines = f.read().split("\n")
    date = int(args.date) if args.date is not None else int(time.time())
    seen = set()
    for i, line in enumerate(lines):
        if line == "SHA256:":
            break
        for key, value in (("Date", date), ("Valid-Until", date + valid_days * 86400)):
            if line.startswith(key + ": "):
                lines[i] = f"{key}: {release_date(value)}"
                seen.add(key)
    if "Date" not in seen:
        raise RepoError("Release has no Date line")
    if "Valid-Until" not in seen:
        at = next(i for i, line in enumerate(lines) if line.startswith("Date: "))
        lines.insert(at + 1, f"Valid-Until: {release_date(date + valid_days * 86400)}")
    for name in ("InRelease", "Release.gpg"):
        if os.path.lexists(os.path.join(dists, name)):
            os.remove(os.path.join(dists, name))
    write_bytes(release_path, "\n".join(lines).encode("utf-8"))
    write_sums(root)
    notes = []
    for record in ("REPO-VERIFIED", "REPO-BUILT"):
        built = os.path.join(os.path.dirname(root), record)
        if not os.path.isfile(built) or os.path.islink(built):
            continue
        with open(built, encoding="utf-8") as f:
            text = f.read()
        if f"release_sha256: {old_sha}\n" in text:
            write_bytes(built, text.replace(f"release_sha256: {old_sha}\n",
                                            f"release_sha256: {sha256_file(release_path)}\n").encode("utf-8"))
            notes.append(f"{record} names the new Release")
        else:
            notes.append(f"{record} named another Release and is left as it was")
    kept = "; ".join(notes) or "no REPO-VERIFIED or REPO-BUILT names it"
    print(f"redate: {root} - valid {valid_days} days from {release_date(date)}, unsigned again, {kept}")
    return 0


def tree_files(root):
    result = []
    for base, dirs, names in os.walk(root):
        dirs.sort()
        for n in sorted(names):
            rel = os.path.relpath(os.path.join(base, n), root).replace(os.sep, "/")
            if rel != "SHA256SUMS":
                result.append(rel)
    return sorted(result)


def write_sums(root):
    lines = [f"{sha256_file(os.path.join(root, rel))}  {rel}\n" for rel in tree_files(root)]
    with open(os.path.join(root, "SHA256SUMS"), "w", encoding="utf-8") as f:
        f.writelines(lines)


def parse_index(text):
    for block in re.split(r"\n\n+", text.strip("\n")):
        d = {}
        last = None
        for line in block.split("\n"):
            if line[:1] in (" ", "\t") and last:
                d[last] += "\n" + line
                continue
            key, _, value = line.partition(":")
            if key in d:
                raise RepoError(f"the index names {key} twice in the stanza of {d.get('Package', '?')}")
            last = key
            d[key] = value.strip()
        if d:
            yield d


def gpgv(keyring, *paths):
    exe = shutil.which("gpgv") or shutil.which("gpgv2")
    if not exe:
        raise RepoError("gpgv is not on PATH")
    with tempfile.TemporaryDirectory() as home:
        return subprocess.run([exe, "--homedir", home, "--keyring", os.path.abspath(keyring), *paths],
                              capture_output=True, text=True, check=False)


def cmd_verify(args):
    root = os.path.abspath(args.repo)
    bad = []
    release_path = os.path.join(root, "dists", SUITE, "Release")
    if not os.path.isfile(release_path):
        raise RepoError(f"{release_path}: missing")
    with open(release_path, encoding="utf-8") as f:
        release = f.read()
    listed = {}
    in_sums = False
    arch = None
    for line in release.splitlines():
        if line.startswith("Architectures:"):
            arch = line.split(":", 1)[1].strip()
        if line == "SHA256:":
            in_sums = True
            continue
        if in_sums and line.startswith(" "):
            digest, size, rel = line.split()
            listed[rel] = (digest, int(size))
        elif in_sums:
            in_sums = False
    if not listed or not arch:
        raise RepoError("Release names no index or no architecture")
    head = {}
    for line in release.splitlines():
        if line == "SHA256:":
            break
        key, sep, value = line.partition(": ")
        if sep:
            if key in head:
                bad.append(f"Release names {key} twice")
            head[key] = value
    label = head.get("Label", "")
    instance = label.removeprefix("opsbook ")
    if not label.startswith("opsbook ") or not INSTANCE_RE.match(instance):
        bad.append(f"Release's Label is not 'opsbook <instance>': {label!r}")
    else:
        if head.get("Origin") != label:
            bad.append(f"Release's Origin ({head.get('Origin')!r}) is not its Label ({label!r})")
        if head.get("Codename") != codename_of(instance):
            bad.append(f"Release's Codename ({head.get('Codename')!r}) is not {codename_of(instance)!r}, the instance's")
        if head.get("Suite") != SUITE:
            bad.append(f"Release's Suite ({head.get('Suite')!r}) is not {SUITE!r}")
    now = int(args.now) if args.now is not None else int(time.time())
    dated = release_epoch(head.get("Date", ""))
    if "Date" not in head:
        bad.append("Release has no Date")
    elif dated is None:
        bad.append(f"Release's Date is not a date: {head['Date']!r}")
    elif dated > now + DATE_SKEW:
        bad.append(f"Release is dated in the future: Date {head['Date']} (more than {DATE_SKEW // 60} minutes ahead)")
    until = release_epoch(head.get("Valid-Until", ""))
    if "Valid-Until" not in head:
        bad.append("Release has no Valid-Until")
    elif until is None:
        bad.append(f"Release's Valid-Until is not a date: {head['Valid-Until']!r}")
    elif until > now + VALID_DAYS * 86400 + VALID_SLACK:
        bad.append(f"Release's Valid-Until {head['Valid-Until']} is more than {VALID_DAYS} days ahead "
                   f"(a signature over it would outlive the decided window)")
    elif until <= now:
        bad.append(f"Release expired: Valid-Until {head['Valid-Until']} (opsbook-repo.py redate, then sign and publish)")
    elif until - now < args.min_valid_days * 86400:
        bad.append(f"Release is valid for {(until - now) // 86400} more day(s), fewer than the {args.min_valid_days} "
                   f"asked for (opsbook-repo.py redate)")
    for rel, (digest, size) in sorted(listed.items()):
        path = os.path.join(root, "dists", SUITE, rel)
        if not os.path.isfile(path):
            bad.append(f"Release names {rel}, which is missing")
        elif os.path.getsize(path) != size or sha256_file(path) != digest:
            bad.append(f"{rel} is not what Release names")
    plain = f"{COMPONENT}/binary-{arch}/Packages"
    if plain not in listed:
        raise RepoError(f"Release does not name {plain}")
    with open(os.path.join(root, "dists", SUITE, plain), "rb") as f:
        index_bytes = f.read()
    for ext, opener in ((".gz", gzip.decompress), (".xz", lzma.decompress)):
        p = os.path.join(root, "dists", SUITE, plain + ext)
        if os.path.isfile(p):
            with open(p, "rb") as f:
                if opener(f.read()) != index_bytes:
                    bad.append(f"{plain}{ext} does not unpack to {plain}")
    count = 0
    indexed = set()
    for d in parse_index(index_bytes.decode("utf-8")):
        count += 1
        rel = d.get("Filename", "")
        indexed.add(rel)
        path = os.path.join(root, rel)
        if ":" in rel or ".." in rel.split("/") or rel.startswith("/"):
            bad.append(f"{d.get('Package')}: a file name with a colon or a way out of the repository: {rel}")
        elif not os.path.isfile(path):
            bad.append(f"{d.get('Package')}: {rel} is missing")
        elif str(os.path.getsize(path)) != d.get("Size") or sha256_file(path) != d.get("SHA256"):
            bad.append(f"{d.get('Package')}: {rel} is not what the index names")
        else:
            c = dict(control_of(path))
            if (c.get("Package"), c.get("Version")) != (d.get("Package"), d.get("Version")):
                bad.append(f"{rel}: holds {c.get('Package')} {c.get('Version')}, the index says "
                           f"{d.get('Package')} {d.get('Version')}")
    for base, dirs, names in os.walk(root):
        for n in dirs + names:
            if os.path.islink(os.path.join(base, n)):
                bad.append(f"{os.path.relpath(os.path.join(base, n), root)} is a symbolic link: a repository holds none")
    for rel in tree_files(root):
        if rel.startswith("pool/") and rel not in indexed:
            bad.append(f"{rel} is in the pool and in no index")
    sums_path = os.path.join(root, "SHA256SUMS")
    if os.path.isfile(sums_path):
        named = {}
        with open(sums_path, encoding="utf-8") as f:
            for line in f:
                digest, rel = line.rstrip("\n").split("  ", 1)
                named[rel] = digest
        for rel in tree_files(root):
            if rel not in named:
                bad.append(f"{rel} is not in SHA256SUMS")
            elif sha256_file(os.path.join(root, rel)) != named[rel]:
                bad.append(f"{rel} is not what SHA256SUMS names")
        for rel in named:
            if not os.path.isfile(os.path.join(root, rel)):
                bad.append(f"SHA256SUMS names {rel}, which is missing")
    else:
        bad.append("SHA256SUMS is missing")
    signed = "unsigned"
    if args.keyring:
        inrelease = os.path.join(root, "dists", SUITE, "InRelease")
        detached = os.path.join(root, "dists", SUITE, "Release.gpg")
        for label, argv in (("InRelease", [inrelease]), ("Release.gpg", [detached, release_path])):
            if not os.path.isfile(argv[0]):
                bad.append(f"{label} is missing")
                continue
            r = gpgv(args.keyring, *argv)
            if r.returncode != 0:
                bad.append(f"{label}: the signature does not verify with {args.keyring}: "
                           f"{(r.stderr.strip().splitlines() or ['?'])[-1]}")
        if os.path.isfile(inrelease):
            with open(inrelease, encoding="utf-8") as f:
                text = f.read()
            m = re.search(r"-----BEGIN PGP SIGNED MESSAGE-----\n(?:[A-Za-z-]+: .*\n)*\n(.*?)\n-----BEGIN PGP SIGNATURE-----",
                          text, re.DOTALL)
            body = "\n".join(line.removeprefix("- ") for line in m.group(1).split("\n")) if m else None
            if body is None or body.rstrip("\n") != release.rstrip("\n"):
                bad.append("InRelease's text is not Release's")
        signed = "signatures ok"
    for line in bad:
        print(f"  [FAIL] {line}")
    if bad:
        print(f"verify: {len(bad)} failure(s) in {root}")
        return 1
    print(f"verify: {root} - {count} package(s), every hash as named, {signed}")
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    b = sub.add_parser("build")
    b.add_argument("--debs", required=True)
    b.add_argument("--out", required=True)
    b.add_argument("--instance", required=True, help="the build's package name, e.g. termux.island")
    b.add_argument("--arch", default="aarch64")
    b.add_argument("--with-static", action="store_true", help="publish the -static packages too")
    b.add_argument("--strict", action="store_true", help="fail when a dependency is not in the repository")
    b.add_argument("--date", help="the Release date as a Unix time (default now; SOURCE_DATE_EPOCH is not read)")
    b.add_argument("--valid-days", type=int, default=VALID_DAYS, help="Valid-Until = Date + this many days")
    r = sub.add_parser("redate", help="a new Date and Valid-Until, the signatures removed")
    r.add_argument("--repo", required=True)
    r.add_argument("--date", help="the new Release date as a Unix time (default now)")
    r.add_argument("--valid-days", type=int, default=VALID_DAYS)
    v = sub.add_parser("verify")
    v.add_argument("--repo", required=True)
    v.add_argument("--keyring", help="the repository's public key (binary keyring) for InRelease and Release.gpg")
    v.add_argument("--min-valid-days", type=int, default=0, help="fail when Valid-Until is nearer than this")
    v.add_argument("--now", help="the time to read Valid-Until against, as a Unix time (default now; for tests)")
    i = sub.add_parser("inputs", help="the machine's choices as the bash, apt and termux-keyring debs carry them")
    i.add_argument("--repo", required=True)
    i.add_argument("--arch", default="aarch64")
    i.add_argument("--instance", required=True)
    i.add_argument("--user", required=True, type=int)
    i.add_argument("--port", required=True, type=int)
    i.add_argument("--listen", required=True)
    i.add_argument("--authorized-key", required=True)
    i.add_argument("--repo-url", required=True)
    i.add_argument("--repo-key", required=True)
    args = parser.parse_args(argv)
    try:
        return {"build": cmd_build, "redate": cmd_redate, "verify": cmd_verify, "inputs": cmd_inputs}[args.cmd](args)
    except RepoError as e:
        print(f"[!] {e}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())

#!/usr/bin/env python3
"""Build, verify and retain local EH To PDF Android releases."""
import argparse
import contextlib
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
from urllib.parse import urljoin, urlsplit
from urllib.request import url2pathname, urlopen
import uuid
import zipfile

ROOT = Path(__file__).resolve().parents[1]
ABIS = {"armeabi-v7a": 1000, "arm64-v8a": 2000, "x86_64": 4000}
VERSION = r"\d+\.\d+\.\d+"
SUMS = "SHA256SUMS"
FINISHED = ".eh2pdf-release-finished"
BUILD_WORKSPACE = ".eh2pdf-build-workspace"
TEMP_BUILD_PREFIX = "eh2pdf-android-release-"
PENDING = ".eh2pdf-pending-apks"
SIGNING_ENV = ("EH2PDF_ANDROID_KEY_PROPERTIES", "EH2PDF_ANDROID_KEYSTORE",
               "EH2PDF_ANDROID_KEY_ALIAS", "EH2PDF_ANDROID_KEY_PASSWORD", "EH2PDF_ANDROID_STORE_PASSWORD")
VENERA_TEST_SDK_COMMIT = "a5545b17d6a7f4c18f0d612239b56de624cd5738"
VENERA_TEST_SDK_URL = (
    "https://cdn.jsdelivr.net/gh/venera-app/venera-prime@"
    f"{VENERA_TEST_SDK_COMMIT}/assets/init.js"
)
VENERA_TEST_SDK_FALLBACK_URL = (
    "https://raw.githubusercontent.com/venera-app/venera-prime/"
    f"{VENERA_TEST_SDK_COMMIT}/assets/init.js"
)
VENERA_TEST_SDK_URLS = (VENERA_TEST_SDK_URL, VENERA_TEST_SDK_FALLBACK_URL)
VENERA_TEST_SDK_SHA256 = "bd9066a761b8aa0d7fa156c69917138072166c80667f7505d09fd26464bedc3a"
APK_SIGNER_LABEL = (
    r"(?:(?:V\d+(?:\.\d+)? )?(?:Hybrid (?:Classical|PQC) )?Signer"
    r"(?: #\d+)?:?(?: \(minSdkVersion=[^,\n]+, maxSdkVersion=\d+\))?)"
)


class ReleaseError(Exception):
    pass


@dataclass(frozen=True)
class Release:
    version: str
    build: int

    @property
    def name(self):
        return f"{self.version}-{self.build}"

    @property
    def order(self):
        return (self.build, *map(int, self.version.split(".")))

    def apk(self, abi):
        return f"EH-To-PDF-{self.name}-Android-{abi}-release.apk"


def linked(path):
    if os.name == "nt" and os.path.lexists(path):
        return bool(path.lstat().st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT)
    return path.is_symlink()


def regular(path):
    return not linked(path) and path.is_file()


def marked(path, name):
    return regular(path) and path.stat().st_size == len(name) and path.read_bytes() == name.encode("ascii")


def directory(path):
    # Do not traverse a redirected directory inside the managed release layout.
    if linked(path):
        raise ReleaseError(f"Refusing a linked directory: {path}")
    path.mkdir(parents=True, exist_ok=True)
    return path


def sha256(path):
    with path.open("rb") as stream:
        digest = hashlib.sha256()
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            digest.update(chunk)
        return digest.hexdigest()


def default_output():
    if shutil.which("xdg-user-dir"):
        result = subprocess.run(["xdg-user-dir", "DOWNLOAD"], text=True, capture_output=True)
        location = Path(result.stdout.strip())
        if result.returncode == 0 and location.is_absolute():
            return location / "eh2pdf"
    return Path.home() / "Downloads" / "eh2pdf"


@contextlib.contextmanager
def release_lock(work):
    lock = work / "publish.lock"
    if linked(lock):
        raise ReleaseError(f"Refusing a linked lock: {lock}")
    with lock.open("a+b") as stream:
        try:
            if os.name == "nt":
                import msvcrt
                if stream.tell() == 0:
                    stream.write(b"\0")
                    stream.flush()
                stream.seek(0)
                msvcrt.locking(stream.fileno(), msvcrt.LK_NBLCK, 1)
            else:
                import fcntl
                fcntl.flock(stream.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            raise ReleaseError(f"Cannot acquire the release lock at {lock}: {error}") from error
        yield  # Closing the file releases the OS lock, including on process exit.


def snapshot(repo, target):
    # Use working-tree contents, without copying ignored keys, SDKs or old builds.
    files = subprocess.check_output(
        ["git", "ls-files", "--cached", "--others", "--exclude-standard", "-z", "--",
         "pubspec.yaml", "pubspec.lock", "app", "packages"], cwd=repo,
    )
    for entry in files.split(b"\0"):
        if not entry:
            continue
        relative = Path(os.fsdecode(entry))
        src, dst = repo / relative, target / relative
        if relative == Path("app/android/key.properties") or src.suffix.lower() in {".jks", ".keystore", ".p12", ".pfx"}:
            continue
        if not src.exists():  # A tracked file deleted in the working tree.
            continue
        if not regular(src):
            raise ReleaseError(f"Expected a source file: {src}")
        dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dst)


def download_venera_test_sdk(dest):
    errors = []
    for url in VENERA_TEST_SDK_URLS:
        try:
            with urlopen(url, timeout=30) as response:
                data = response.read(1 << 20)
        except OSError as error:
            errors.append(f"{url}: {error}")
            continue
        digest = hashlib.sha256(data).hexdigest()
        if digest != VENERA_TEST_SDK_SHA256:
            errors.append(f"{url}: SHA-256 mismatch ({digest})")
            continue
        dest.write_bytes(data)
        return
    raise ReleaseError(
        "Failed to download verified Venera test SDK: " + "; ".join(errors)
    )


def prepare_widget_tests(source, run, env):
    # The test suite seeds this pinned Venera SDK and loads the desktop QuickJS
    # plugin even on machines used solely to build Android releases.
    sdk = Path(env.get("EH2PDF_VENERA_TEST_SDK", run / "venera-init.js"))
    if "EH2PDF_VENERA_TEST_SDK" not in env:
        download_venera_test_sdk(sdk)
    if sha256(sdk) != VENERA_TEST_SDK_SHA256:
        raise ReleaseError("Invalid SHA-256 for the Venera test SDK")
    env["EH2PDF_VENERA_TEST_SDK"] = str(sdk.resolve())
    config = source / ".dart_tool/package_config.json"
    packages = json.loads(config.read_text(encoding="utf-8"))["packages"]
    uri = next(p["rootUri"] for p in packages if p["name"] == "flutter_qjs")
    plugin = Path(url2pathname(urlsplit(urljoin(config.as_uri(), uri)).path))
    native = run / "widget-libs"
    subprocess.run(["cmake", "-S", str(plugin / "test"), "-B", str(native),
                    "-DCMAKE_BUILD_TYPE=Release", "-DCMAKE_WINDOWS_EXPORT_ALL_SYMBOLS=ON"],
                   env=env, check=True)
    subprocess.run(["cmake", "--build", str(native), "--config", "Release", "--parallel", "4"],
                   env=env, check=True)
    if os.name == "nt":
        built, loaded, variable = "ffiquickjs.dll", "flutter_qjs_plugin.dll", "PATH"
    elif sys.platform == "darwin":
        built, loaded, variable = "libffiquickjs.dylib", "flutter_qjs.framework/flutter_qjs", "DYLD_FRAMEWORK_PATH"
    else:
        built, loaded, variable = "libffiquickjs.so", "libflutter_qjs_plugin.so", "LD_LIBRARY_PATH"
    target = native / loaded
    target.parent.mkdir(exist_ok=True)
    shutil.copy2(next(native.rglob(built)), target)
    env[variable] = os.pathsep.join(filter(None, (str(native), env.get(variable))))


def build(run, repo, tests):
    source = run / "source"
    snapshot(repo, source)
    app = source / "app"
    match = re.search(rf"^version:\s*({VERSION})\+(\d+)\s*$",
                      (app / "pubspec.yaml").read_text(encoding="utf-8"), re.M)
    if not match:
        raise ReleaseError("Missing Android version and build number in app/pubspec.yaml")
    release = Release(match[1], int(match[2]))
    tmp = str(directory(run / "tmp"))
    env = dict(os.environ, TMPDIR=tmp, TMP=tmp, TEMP=tmp)
    signing = {k: env.pop(k) for k in SIGNING_ENV if k in env}
    flutter = shutil.which("flutter")
    if not flutter:
        raise ReleaseError("Flutter SDK is unavailable")
    subprocess.run([flutter, "pub", "get"], cwd=app, env=env, check=True)
    if tests:
        # Tests using the application storage must never use the developer's account.
        test_env = dict(env, XDG_CONFIG_HOME=str(directory(run / "test-config")),
                        XDG_DATA_HOME=str(directory(run / "test-data")))
        dart = shutil.which("dart")
        if not dart:
            raise ReleaseError("Dart SDK is unavailable")
        subprocess.run([dart, "test"], cwd=source / "packages/eh2pdf_core", env=test_env, check=True)
        prepare_widget_tests(source, run, test_env)
        subprocess.run([flutter, "test", "--no-pub"], cwd=app, env=test_env, check=True)
    env.update(signing)
    props = repo / "app/android" / env.get("EH2PDF_ANDROID_KEY_PROPERTIES", "key.properties")
    env["EH2PDF_ANDROID_KEY_PROPERTIES"] = str(props.resolve())
    if env.get("EH2PDF_ANDROID_KEYSTORE"):
        env["EH2PDF_ANDROID_KEYSTORE"] = str((repo / "app/android/app" / env["EH2PDF_ANDROID_KEYSTORE"]).resolve())
    subprocess.run([flutter, "build", "apk", "--release", "--split-per-abi", "--no-pub"],
                   cwd=app, env=env, check=True)
    return release, app


def android_tools(app):
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    props = app / "android/local.properties"
    if not sdk and props.is_file():
        # Flutter writes Java properties with escaped Windows separators.
        match = re.search(r"^sdk\.dir=(.+)$", props.read_text(encoding="utf-8"), re.M)
        if match:
            sdk = match[1].strip().replace("\\\\", "\\").replace("\\:", ":")
    paths = []
    if sdk:
        root = Path(sdk) / "build-tools"
        if root.is_dir():
            paths = sorted((p for p in root.iterdir() if re.fullmatch(VERSION, p.name)),
                           key=lambda p: tuple(map(int, p.name.split("."))), reverse=True)
    search = os.pathsep.join([*(str(p) for p in paths), os.environ.get("PATH", "")])
    result = {name: shutil.which(name, path=search) for name in ("aapt", "apksigner", "zipalign")}
    if not all(result.values()):
        raise ReleaseError("Android build-tools (aapt, apksigner, zipalign) are required")
    return result


def verify_splits(folder, release, tools, *, engines=False):
    hashes, signers = {}, set()
    for abi, offset in ABIS.items():
        apk = folder / release.apk(abi)
        if not regular(apk):
            raise ReleaseError(f"Missing regular split APK: {apk}")

        def output(tool, *args):
            return subprocess.check_output([tools[tool], *args, str(apk)], text=True,
                                           encoding="utf-8", errors="replace")
        badging = output("aapt", "dump", "badging")
        package = re.search(r"^package: (.*)$", badging, re.M)
        fields = dict(re.findall(r"(\w+)='([^']*)'", package[1])) if package else {}
        if (fields.get("name") != "org.slion.eh2pdf" or fields.get("versionName") != release.version
                or fields.get("versionCode") != str(release.build + offset)
                or f"native-code: '{abi}'" not in badging.splitlines()
                or "application-debuggable" in badging.splitlines()):
            raise ReleaseError(f"Wrong package, version, build type or ABI: {apk}")
        report = output("apksigner", "verify", "--verbose", "--print-certs")
        fp_matches = re.findall(
            rf"^({APK_SIGNER_LABEL}) certificate SHA-256 digest: ([0-9a-fA-F]{{64}})$",
            report,
            re.M,
        )
        dn_matches = re.findall(
            rf"^({APK_SIGNER_LABEL}) certificate DN: (.+)$",
            report,
            re.M,
        )
        signer_count_match = re.search(r"^Number of signers: (\d+)$", report, re.M)
        reported_signers = int(signer_count_match[1]) if signer_count_match else None
        fingerprints = [digest for _, digest in fp_matches]
        dns = [dn for _, dn in dn_matches]
        labels_match = [label for label, _ in fp_matches] == [label for label, _ in dn_matches]
        schemes = {
            v: bool(re.search(rf"^Verified using v{v} scheme .*: true$", report, re.M))
            for v in (2, 3)
        }
        has_debug_dn = any(re.search(r"\bCN=Android Debug\b", dn, re.I) for dn in dns)
        if (
            len(fingerprints) != 1
            or len(dns) != 1
            or not labels_match
            or (reported_signers is not None and reported_signers != 1)
            or has_debug_dn
            or not all(schemes.values())
        ):
            signer_count = reported_signers if reported_signers is not None else len(fingerprints)
            dn_summary = ", ".join(dns) if dns else "<none>"
            raise ReleaseError(
                f"Expected one release signer and v2/v3 signatures: {apk} "
                f"(signers={signer_count}, certs={len(fingerprints)}, "
                f"v2={schemes[2]}, v3={schemes[3]}, dn={dn_summary})"
            )
        output("zipalign", "-c", "-P", "16", "4")
        if engines:
            with zipfile.ZipFile(apk) as apk_zip:
                members = set(apk_zip.namelist())
                for lib in ("libapp.so", "libflutter.so", "libeh2pdf_http.so", "libeh2pdf_pdf.so"):
                    if f"lib/{abi}/{lib}" not in members:
                        raise ReleaseError(f"Missing {lib} for {abi} in {apk}")
        signers.add(fingerprints[0].lower())
        hashes[apk.name] = sha256(apk)
    if len(signers) != 1:
        raise ReleaseError("The split APKs have different signing certificates")
    return hashes, signers.pop()


def manifest_lines(folder):
    path = folder / SUMS
    if linked(path) or (path.exists() and not path.is_file()):
        raise ReleaseError(f"Invalid checksum manifest: {path}")
    return path.read_text(encoding="utf-8").splitlines() if path.exists() else []


def checksum_entry(line):
    return re.fullmatch(r"([0-9a-fA-F]{64}) [ *](.+)", line)


@contextlib.contextmanager
def atomic_file(dest):
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as stream:
        temporary = Path(stream.name)
    try:
        yield temporary
        temporary.replace(dest)
    finally:
        temporary.unlink(missing_ok=True)


def update_manifest(folder, managed, hashes):
    old = manifest_lines(folder)
    managed = managed | hashes.keys()
    lines = [line for line in old if not ((m := checksum_entry(line)) and m[2] in managed)]
    lines.extend(f"{digest}  {name}" for name, digest in sorted(hashes.items()))
    if not lines:
        (folder / SUMS).unlink(missing_ok=True)
        return
    if lines == old:
        return
    with atomic_file(folder / SUMS) as temporary:
        temporary.write_bytes(("\n".join(lines) + "\n").encode("utf-8"))


def existing_releases(archive):
    versions = {}
    for folder in archive.iterdir():
        match = re.fullmatch(rf"({VERSION})-(\d+)", folder.name)
        if match and not linked(folder) and folder.is_dir():
            release = Release(match[1], int(match[2]))
            if folder.name == release.name:
                versions[release] = folder
    return versions


def retained_versions(versions, current, signer, tools):
    keep = []
    for version in sorted({*versions, current}, key=lambda v: v.order, reverse=True):
        if version != current:
            folder = versions[version]
            if not all(regular(folder / version.apk(abi)) for abi in ABIS):
                continue  # Historical report-only folders and incomplete sets do not consume a slot.
            recorded = {m[2]: m[1].lower() for line in manifest_lines(folder) if (m := checksum_entry(line))}
            if marked(folder / PENDING, version.name) and not all(version.apk(abi) in recorded for abi in ABIS):
                continue
            hashes, previous_signer = verify_splits(folder, version, tools)
            if previous_signer != signer or ((folder / SUMS).exists()
                                             and any(recorded.get(n) != h for n, h in hashes.items())):
                raise ReleaseError(f"Cannot verify retained release {folder}")
        keep.append(version)
        if len(keep) == 2:
            break
    return keep


def preserve_evidence(files, folder):
    for src in files:
        if not regular(src):
            raise ReleaseError(f"Missing regular evidence file: {src}")
        dest = directory(folder) / src.name
        digest = sha256(src)
        if linked(dest) or (dest.exists() and (not regular(dest) or sha256(dest) != digest)):
            raise ReleaseError(f"Different evidence already exists: {dest}")
        if dest.exists():
            continue
        with atomic_file(dest) as temporary:
            shutil.copyfile(src, temporary)
            if sha256(temporary) != digest:
                raise ReleaseError(f"Evidence copy failed verification: {src}")


def retirement_targets(archive, versions, keep):
    for version, folder in versions.items():
        names = {version.apk("universal")}
        if len(keep) == 2 and version not in keep:
            # An interrupted release can have a higher build number but no complete split set.
            names.update(version.apk(abi) for abi in ABIS)
        elif version not in keep:
            continue
        yield folder, names
    if len(keep) == 2:
        oldest = min(tuple(map(int, r.version.split("."))) for r in keep)
        for folder in archive.glob("*-profile"):
            match = re.fullmatch(rf"({VERSION})-profile", folder.name)
            if (match and not linked(folder) and folder.is_dir()
                    and tuple(map(int, match[1].split("."))) < oldest):
                yield folder, {f"EH-To-PDF-{match[1]}-Android-{abi}-profile.apk" for abi in (*ABIS, "arm64", "universal")}


def retirement_plan(archive, versions, keep):
    # Check every affected receipt before mutating the archive. Legacy manifests
    # sometimes listed only the APKs, leaving a benchmark ZIP without a checksum.
    plan = []
    for folder, names in retirement_targets(archive, versions, keep):
        listed = {m[2] for line in manifest_lines(folder) if (m := checksum_entry(line))}
        files = [folder / name for name in names if regular(folder / name) or (folder / name).is_symlink()]
        if files or names & listed:
            reports = {p.name: sha256(p) for p in folder.iterdir()
                       if p.suffix.lower() in {".zip", ".csv", ".json", ".jsonl"} and regular(p) and p.name not in listed}
            plan.append((folder, files, names, reports))
    return plan


def publish(output, run, app, release, tools, reports, samples):
    archive = directory(output / "releases")
    versions = existing_releases(archive)
    final = archive / release.name
    if linked(final):
        raise ReleaseError(f"Refusing a linked release: {final}")
    # Put the verified copies on the archive filesystem for an atomic first publication.
    staged = run / "verified-apks"
    staged.mkdir()
    for abi in ABIS:
        source = app / "build/app/outputs/flutter-apk" / f"app-{abi}-release.apk"
        if not regular(source):
            raise ReleaseError(f"Missing build output: {source}")
        shutil.copyfile(source, staged / release.apk(abi))
    hashes, signer = verify_splits(staged, release, tools, engines=True)
    keep = retained_versions(versions, release, signer, tools)
    retirement = retirement_plan(archive, versions, keep)
    changed = []
    if final.exists():
        directory(final)
        lines = manifest_lines(final)
        recorded = {m[2] for line in lines if (m := checksum_entry(line))}
        pending = marked(final / PENDING, release.name)
        if os.path.lexists(final / PENDING) and not pending:
            raise ReleaseError(f"Invalid pending publication marker: {final}")
        for name, digest in hashes.items():
            target = final / name
            if regular(target) and sha256(target) == digest:
                continue
            if (os.path.lexists(target) and
                    (not regular(target) or not pending or hashes.keys() <= recorded)):
                raise ReleaseError(f"Refusing to overwrite a different published APK: {target}")
            changed.append(name)
    if reports or samples:
        evidence = directory(directory(output / "audits") / release.name)
        preserve_evidence(reports, evidence / "reports")
        preserve_evidence(samples, evidence / "samples")
    if release in keep:
        if not final.exists():
            update_manifest(staged, set(hashes), hashes)
            staged.rename(final)
        else:  # Preserve reports already in this version; resume any interrupted addition.
            if changed:
                with atomic_file(final / PENDING) as marker:
                    marker.write_bytes(release.name.encode("ascii"))
                for name in changed:
                    (staged / name).replace(final / name)
            update_manifest(final, set(hashes), hashes)
        if any(sha256(final / name) != digest for name, digest in hashes.items()):
            raise ReleaseError(f"Archived APK checksum mismatch: {final}")
        (final / PENDING).unlink(missing_ok=True)

    # Only the exact application-owned APK names can be retired. This is also
    # idempotent if a previous cleanup stopped between unlink and manifest update.
    for folder, files, names, reports_to_record in retirement:
        for apk in files:
            apk.unlink()
        update_manifest(folder, names, reports_to_record)
        if not any(folder.iterdir()):
            folder.rmdir()
    return final if release in keep else None


def private_temp_parent(repo):
    parent = Path(tempfile.gettempdir()).resolve()
    if not str(parent).isascii() or parent == repo or repo in parent.parents:
        raise ReleaseError("Pass --build-dir with a private ASCII path outside the source checkout")
    if os.name == "posix":
        # A shared parent must prevent other users from replacing our directory.
        for folder in reversed((parent, *parent.parents)):
            info = folder.stat()
            if info.st_uid not in (0, os.geteuid()):
                raise ReleaseError(f"Untrusted temporary directory: {folder}")
            if not info.st_mode & (stat.S_IXGRP | stat.S_IXOTH):
                break  # Other users cannot traverse this ancestor.
            writable = info.st_mode & (stat.S_IWGRP | stat.S_IWOTH)
            if writable and not info.st_mode & stat.S_ISVTX:
                raise ReleaseError(f"Untrusted temporary directory: {folder}. Pass --build-dir with a private ASCII path")
    elif os.name == "nt" and sys.version_info < (3, 13) and Path.home().resolve() not in parent.parents:
        # Only Python 3.13+ applies a private Windows ACL for mkdtemp's 0o700.
        raise ReleaseError("Use Python 3.13+ or pass --build-dir with a private ASCII path")
    return parent


def owned_build_directory(path):
    if linked(path) or not path.is_dir():
        return False
    if os.name == "posix":
        info = path.stat()
        return info.st_uid == os.geteuid() and not info.st_mode & 0o077
    return True


def remove_recorded_build(receipt, name, scope):
    if scope is None or not regular(receipt) or receipt.stat().st_size > 16384:
        return False
    recorded = receipt.read_bytes()
    if not recorded or b"\0" in recorded:
        return False
    build_run = Path(os.fsdecode(recorded))
    build_work = build_run.parent
    temporary = build_work.name.startswith(f"{TEMP_BUILD_PREFIX}{scope[:12]}-")
    if (not build_run.is_absolute() or build_run.name != name
            or (not temporary and build_work.name != scope)
            or linked(build_run) or linked(build_work)
            or build_run.resolve() != build_run):
        return False
    if temporary and build_work.exists() and not owned_build_directory(build_work):
        return False
    if os.path.lexists(build_run):
        if not owned_build_directory(build_run) or not marked(build_run / FINISHED, name):
            return False
        shutil.rmtree(build_run)
    if temporary and build_work.is_dir() and not any(build_work.iterdir()):
        build_work.rmdir()
    return True


def clean_finished_runs(work, scope=None):
    for candidate in work.iterdir():
        if (re.fullmatch(r"run-[a-f0-9]{32}", candidate.name)
                and not linked(candidate) and candidate.is_dir()
                and marked(candidate / FINISHED, candidate.name)):
            receipt = candidate / BUILD_WORKSPACE
            if os.path.lexists(receipt) and not remove_recorded_build(receipt, candidate.name, scope):
                continue  # Preserve the receipt when the other workspace cannot be verified yet.
            shutil.rmtree(candidate)


def run_release(repo, output, tests=False, reports=(), samples=(), build_dir=None):
    output = output.expanduser().resolve()
    if output == repo or repo in output.parents:
        raise ReleaseError("Choose a release output directory outside the source checkout")
    archive = directory(directory(output) / "releases")
    work = directory(archive / ".android-release-work")
    with release_lock(work):
        scope = hashlib.sha256(os.fsencode(archive)).hexdigest()
        temp_parent = None
        # Older Android SDK CMake bundles may silently extract an empty native
        # dependency archive under a non-ASCII path. Keep build data away from
        # localized Downloads paths, but stage APKs on the archive filesystem.
        if build_dir is None and not str(work).isascii():
            cache = Path(os.environ.get("LOCALAPPDATA" if os.name == "nt" else "XDG_CACHE_HOME")
                         or Path.home() / ".cache")
            candidate = (cache / "eh2pdf" / "android-release").expanduser().resolve()
            if str(candidate).isascii():
                build_dir = candidate
            else:
                temp_parent = private_temp_parent(repo)
        build_work = work
        if build_dir is not None:
            build_dir = build_dir.expanduser().resolve()
            if build_dir == repo or repo in build_dir.parents:
                raise ReleaseError("Choose a build directory outside the source checkout")
            build_work = directory(directory(build_dir) / scope)
        run = work / ("run-" + uuid.uuid4().hex)
        run.mkdir(mode=0o700)
        if temp_parent is not None:
            build_work = Path(tempfile.mkdtemp(
                prefix=f"{TEMP_BUILD_PREFIX}{scope[:12]}-", dir=temp_parent))
            if not owned_build_directory(build_work):
                raise ReleaseError(f"Temporary build directory is not private: {build_work}")
        build_run = build_work / run.name
        if build_run != run:
            build_run.mkdir(mode=0o700)
            with atomic_file(run / BUILD_WORKSPACE) as receipt:
                receipt.write_bytes(os.fsencode(build_run))
        try:
            release, app = build(build_run, repo, tests)
            result = publish(output, run, app, release, android_tools(app), reports, samples)
        except (Exception, KeyboardInterrupt):
            print(f"Release did not finish. Working files: {build_run}", file=sys.stderr)
            raise
        finally:
            if build_run != run:
                (build_run / FINISHED).write_text(run.name, encoding="ascii")
            (run / FINISHED).write_text(run.name, encoding="ascii")
        clean_finished_runs(work, scope)
        if build_dir is not None:
            # Older versions recorded only the marker in the current build root.
            clean_finished_runs(build_work)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-dir", type=Path, default=default_output(), help="delivery root (releases and audits)")
    parser.add_argument("--build-dir", type=Path, help="build workspace root (outside the source checkout)")
    parser.add_argument("--test", action="store_true", help="run core and Flutter tests in the build workspace")
    parser.add_argument("--report", type=Path, action="append", default=[], metavar="FILE")
    parser.add_argument("--sample", type=Path, action="append", default=[], metavar="FILE")
    args = parser.parse_args()
    result = run_release(ROOT, args.output_dir, args.test, args.report, args.sample, args.build_dir)
    print(f"Published: {result}" if result else "Verified. Two newer Android releases are already retained.")


if __name__ == "__main__":
    try:
        main()
    except (OSError, zipfile.BadZipFile, subprocess.CalledProcessError, ReleaseError) as error:
        sys.exit(str(error))

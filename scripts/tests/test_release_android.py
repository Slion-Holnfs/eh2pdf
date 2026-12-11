import contextlib
import hashlib
import io
import os
from pathlib import Path
import stat
import tempfile
import unittest
from unittest import mock
from urllib.error import URLError
import zipfile

from scripts import release_android as rel


class ReleaseFlowTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.out = self.root / "delivery"
        self.repo = self.root / "repo"
        self.archive = self.out / "releases"
        self.work = self.archive / ".android-release-work"
        self.signer = "production"
        self.missing = None
        self.suffix = ""

    def make(self, version, build, **kwargs):
        release = rel.Release(version, build)

        def fixture(run, repo, tests):
            app = run / "source/app"
            output = app / "build/app/outputs/flutter-apk"
            output.mkdir(parents=True)
            (run / "test-cache").mkdir()
            for abi in rel.ABIS:
                if abi != self.missing:
                    (output / f"app-{abi}-release.apk").write_text(f"{self.signer} {release.name} {abi}{self.suffix}")
            return release, app

        def verify(folder, release, tools, *, engines=False):
            hashes, signers = {}, set()
            for abi in rel.ABIS:
                path = folder / release.apk(abi)
                signer, version, cpu = path.read_text().split()
                self.assertEqual((version, cpu), (release.name, abi))
                hashes[path.name] = rel.sha256(path)
                signers.add(signer)
            self.assertEqual(len(signers), 1)
            return hashes, signers.pop()

        with mock.patch.object(rel, "build", fixture), mock.patch.object(rel, "android_tools", return_value={}), \
                mock.patch.object(rel, "verify_splits", verify), contextlib.redirect_stderr(io.StringIO()):
            return rel.run_release(self.repo, self.out, **kwargs)

    def test_rotation_preserves_evidence_and_only_deletes_owned_apks(self):
        report, sample = self.root / "report.csv", self.root / "input.zip"
        report.write_bytes(b"results")
        sample.write_bytes(b"original input")
        a = self.make("1.0.8", 8, reports=[report], samples=[sample])
        local_report = a / "measurements.zip"
        local_report.write_bytes(b"historical performance")
        receipt = f"{rel.sha256(local_report)}  {local_report.name}\n"
        with (a / rel.SUMS).open("a") as f:
            f.write(receipt)
        extra = a / "unlisted.csv"
        extra.write_text("benchmark")
        key = a / "private.p12"
        key.write_bytes(b"keep")
        unrelated = a / "reader.apk"
        unrelated.write_bytes(b"keep")
        universal = a / "EH-To-PDF-1.0.8-8-Android-universal-release.apk"
        universal.touch()
        profile = self.archive / "1.0.6-profile"
        profile.mkdir()
        (profile / "EH-To-PDF-1.0.6-Android-arm64-profile.apk").touch()
        snapshot = self.archive / "9.9.9-999"
        snapshot.mkdir()
        (snapshot / "samples.zip").touch()
        incomplete = snapshot / rel.Release("9.9.9", 999).apk("arm64-v8a")
        incomplete.write_bytes(b"unfinished future build")
        b = self.make("1.0.9", 9)
        c = self.make("1.0.10", 10)
        self.assertEqual(sorted(a.glob("*.apk")), [unrelated])
        self.assertEqual((a / rel.SUMS).read_text(), receipt + f"{rel.sha256(extra)}  unlisted.csv\n")
        self.assertEqual(key.read_bytes(), b"keep")
        self.assertEqual(local_report.read_bytes(), b"historical performance")
        self.assertTrue((snapshot / "samples.zip").exists())
        self.assertFalse(incomplete.exists())
        self.assertFalse(profile.exists())
        self.assertEqual([len(list(d.glob("*.apk"))) for d in [b, c]], [3, 3])
        evidence = self.out / "audits/1.0.8-8"
        self.assertEqual((evidence / "reports/report.csv").read_bytes(), report.read_bytes())
        self.assertEqual((evidence / "samples/input.zip").read_bytes(), sample.read_bytes())
        self.assertEqual(list(self.work.glob("run-*")), [])

    def test_failed_release_leaves_history_and_later_success_reclaims_only_finished_runs(self):
        first = self.make("1.0.0", 1)
        second = self.make("1.0.1", 2)
        untouched = self.work / ("run-" + "a" * 32)
        untouched.mkdir()
        (untouched / "in-use").touch()
        keydir = self.root / "signing"
        keydir.mkdir()
        (keydir / "key.p12").write_bytes(b"protected")
        other = self.work / "tools"
        other.mkdir()
        self.missing = "arm64-v8a"
        with self.assertRaises(rel.ReleaseError):
            self.make("1.0.2", 3)
        self.assertEqual(len(list(first.glob("*.apk"))), 3)
        self.assertEqual(len(list(second.glob("*.apk"))), 3)
        self.assertFalse((self.archive / "1.0.2-3").exists())
        failed = next(p for p in self.work.glob("run-*") if p != untouched)
        self.assertTrue((failed / "test-cache").is_dir())
        try:
            (failed / "key-link").symlink_to(keydir, target_is_directory=True)
        except OSError:  # Some Windows accounts cannot create symbolic links.
            pass
        self.missing = None
        self.make("1.0.2", 3)
        self.assertFalse(first.exists())
        self.assertFalse(failed.exists())
        self.assertTrue(other.is_dir())
        self.assertTrue((untouched / "in-use").exists())
        self.assertEqual((keydir / "key.p12").read_bytes(), b"protected")

    def test_retries_backfills_and_partially_staged_versions(self):
        first = self.make("1.0.0", 10)
        second = self.make("1.0.1", 11)
        original = (second / rel.SUMS).read_bytes()
        self.assertEqual(self.make("1.0.1", 11), second)
        self.assertEqual((second / rel.SUMS).read_bytes(), original)
        self.assertIsNone(self.make("0.9.9", 9))
        partial = self.archive / "1.0.2-12"
        partial.mkdir()
        (partial / "perf.json").write_text("{}")
        version = rel.Release("1.0.2", 12)
        (partial / version.apk("arm64-v8a")).write_text("production 1.0.2-12 arm64-v8a")
        self.assertEqual(self.make("1.0.2", 12), partial)
        self.assertTrue((partial / "perf.json").exists())
        self.assertFalse(first.exists())
        (partial / version.apk("x86_64")).write_text("different already published bytes")
        with self.assertRaisesRegex(rel.ReleaseError, "overwrite"):
            self.make("1.0.2", 12)
        self.assertEqual((partial / version.apk("x86_64")).read_text(), "different already published bytes")

    def test_localized_delivery_uses_an_isolated_build_root_and_cleans_both(self):
        self.out = self.root / "下载"
        self.archive = self.out / "releases"
        self.work = self.archive / ".android-release-work"
        cache = self.root / "cache"
        with mock.patch.dict("os.environ", {"XDG_CACHE_HOME": str(cache), "LOCALAPPDATA": str(cache)}):
            self.missing = "arm64-v8a"
            with self.assertRaises(rel.ReleaseError):
                self.make("1.0.0", 1)
            failed = next(cache.glob("eh2pdf/android-release/*/run-*"))
            self.assertTrue((failed / "test-cache").is_dir())
            self.assertTrue((self.work / failed.name / rel.FINISHED).is_file())
            self.assertFalse((self.work / failed.name / "source").exists())
            self.missing = None
            dest = self.make("1.0.0", 1)
        self.assertEqual(dest, self.archive / "1.0.0-1")
        self.assertEqual(len(list(dest.glob("*.apk"))), 3)
        self.assertFalse(failed.exists())
        self.assertEqual(list(cache.glob("eh2pdf/android-release/*/run-*")), [])
        self.assertEqual(sorted(f.name for f in self.work.iterdir()), ["publish.lock"])

    def test_localized_cache_falls_back_to_ascii_tempdir(self):
        self.out = self.root / "下载"
        self.archive = self.out / "releases"
        self.work = self.archive / ".android-release-work"
        non_ascii_cache = self.root / "缓存目录"
        ascii_temp = self.root / "ascii-tmp"
        ascii_temp.mkdir()
        old_shared = ascii_temp / "eh2pdf-android-release"
        old_shared.mkdir()
        with (
            mock.patch.dict(
                "os.environ",
                {
                    "XDG_CACHE_HOME": str(non_ascii_cache),
                    "LOCALAPPDATA": str(non_ascii_cache),
                },
            ),
            mock.patch.object(tempfile, "gettempdir", return_value=str(ascii_temp)),
        ):
            self.missing = "arm64-v8a"
            with self.assertRaises(rel.ReleaseError):
                self.make("1.0.0", 1)
            failed = next(ascii_temp.glob(f"{rel.TEMP_BUILD_PREFIX}*/run-*"))
            self.assertTrue(str(failed).isascii())
            self.assertTrue((failed / "test-cache").is_dir())
            if os.name == "posix":
                self.assertEqual(failed.parent.stat().st_mode & 0o777, 0o700)
            self.assertEqual(list(old_shared.iterdir()), [])
            self.assertFalse(non_ascii_cache.exists())
            self.missing = None
            dest = self.make("1.0.0", 1)
        self.assertEqual(dest, self.archive / "1.0.0-1")
        self.assertFalse(failed.exists())
        self.assertEqual(list(ascii_temp.iterdir()), [old_shared])

    @unittest.skipUnless(os.name == "posix", "POSIX directory permissions")
    def test_fallback_requires_protected_temporary_parent(self):
        self.out = self.root / "下载"
        parent = self.root / "tmp"
        parent.mkdir()
        cache = self.root / "缓存"
        absolute = parent.resolve()
        real_stat = Path.stat

        def shared_stat(folder, *args, **kwargs):
            info = real_stat(folder, *args, **kwargs)
            if folder == absolute or folder in absolute.parents:
                mode = 0o777 if folder == absolute else 0o755
                return os.stat_result((stat.S_IFDIR | mode, *info[1:]))
            return info

        with (
            mock.patch.dict("os.environ", {"XDG_CACHE_HOME": str(cache)}),
            mock.patch.object(tempfile, "gettempdir", return_value=str(parent)),
            mock.patch.object(Path, "stat", shared_stat),
        ):
            with self.assertRaisesRegex(rel.ReleaseError, "Untrusted temporary directory"):
                self.make("1.0.0", 1)
        self.assertEqual(list(parent.iterdir()), [])

    def test_success_reclaims_failed_builds_after_changing_roots(self):
        old = self.root / "build-a"
        new = self.root / "build-b"
        self.missing = "arm64-v8a"
        with self.assertRaises(rel.ReleaseError):
            self.make("1.0.1", 1, build_dir=old)
        failed = next(old.glob("*/run-*"))
        staging = self.work / failed.name
        self.assertTrue((failed / "test-cache").is_dir())
        self.assertEqual(Path(os.fsdecode((staging / rel.BUILD_WORKSPACE).read_bytes())), failed)
        user_data = old / "keep"
        user_data.write_text("key, reports and samples")
        self.missing = None
        self.make("1.0.2", 2, build_dir=new)
        self.assertFalse(failed.exists())
        self.assertFalse(staging.exists())
        self.assertEqual(list(new.glob("*/run-*")), [])
        self.assertEqual(user_data.read_text(), "key, reports and samples")

    def test_signer_checksum_or_evidence_failure_keeps_previous_two(self):
        first = self.make("1.0.0", 1)
        second = self.make("1.0.1", 2)
        self.signer = "other"
        with self.assertRaisesRegex(rel.ReleaseError, "retained release"):
            self.make("1.0.2", 3)
        self.signer = "production"
        with self.assertRaisesRegex(rel.ReleaseError, "evidence"):
            self.make("1.0.2", 3, samples=[self.root / "missing.zip"])
        (second / rel.SUMS).write_text("invalid checksum\n")
        with self.assertRaisesRegex(rel.ReleaseError, "retained release"):
            self.make("1.0.2", 3)
        self.assertEqual(len(list(first.glob("*.apk"))), 3)
        self.assertEqual(len(list(second.glob("*.apk"))), 3)
        self.assertFalse((self.archive / "1.0.2-3").exists())

    def test_interrupted_merge_recovers_a_new_build_without_overwriting_committed_apks(self):
        first = self.make("1.0.0", 1)
        self.make("1.0.1", 2)
        partial = self.archive / "1.0.2-3"
        partial.mkdir()
        (partial / "bench.zip").write_bytes(b"old results")
        real_replace = Path.replace

        def interrupt(source, target):
            if source.parent.name == "verified-apks" and "arm64-v8a" in source.name:
                raise OSError("interrupted second split")
            return real_replace(source, target)

        with mock.patch.object(Path, "replace", interrupt), self.assertRaisesRegex(OSError, "interrupted"):
            self.make("1.0.2", 3)
        self.assertTrue((partial / rel.PENDING).is_file())
        self.assertEqual(len(list(partial.glob("*.apk"))), 1)
        self.assertTrue(first.exists())
        self.suffix = "\n"
        self.make("1.0.2", 3)
        self.assertFalse(first.exists())
        self.assertFalse((partial / rel.PENDING).exists())
        self.assertEqual((partial / "bench.zip").read_bytes(), b"old results")
        self.assertTrue(all(p.read_bytes().endswith(b"\n") for p in partial.glob("*.apk")))

    def test_simultaneous_release_does_not_start_or_clean(self):
        self.make("1.0.0", 1)
        with rel.release_lock(self.work), self.assertRaisesRegex(rel.ReleaseError, "lock"):
            self.make("1.0.1", 2)
        self.assertEqual(list(self.work.glob("run-*")), [])

    def test_protects_linked_archive_manifest_and_evidence_directories(self):
        old = self.make("1.0.0", 1)
        self.make("1.0.1", 2)
        secret = self.root / "signing.key"
        secret.write_text("key material")
        current = self.archive / "1.0.2-3"
        try:
            current.symlink_to(self.root, target_is_directory=True)
        except OSError:
            self.skipTest("symlinks unavailable")
        with self.assertRaisesRegex(rel.ReleaseError, "linked release"):
            self.make("1.0.2", 3)
        current.unlink()
        audit = self.out / "audits"
        audit.symlink_to(self.root, target_is_directory=True)
        with self.assertRaisesRegex(rel.ReleaseError, "linked directory"):
            self.make("1.0.2", 3, reports=[secret])
        audit.unlink()
        (old / rel.SUMS).unlink()
        (old / rel.SUMS).symlink_to(secret)
        with self.assertRaisesRegex(rel.ReleaseError, "manifest"):
            self.make("1.0.2", 3)
        self.assertFalse(current.exists())
        self.assertEqual(len(list(old.glob("*.apk"))), 3)
        self.assertEqual(secret.read_text(), "key material")


class ArtifactVerificationTest(unittest.TestCase):
    def _make_split_fixtures(self, folder, version):
        for abi in rel.ABIS:
            with zipfile.ZipFile(folder / version.apk(abi), "w") as apk:
                for lib in ("libapp", "libflutter", "libeh2pdf_http", "libeh2pdf_pdf"):
                    apk.writestr(f"lib/{abi}/{lib}.so", b"elf fixture")

    def _format_apksigner_report(
        self,
        *,
        style="bt36",
        dn="CN=fixture",
        sha="a" * 64,
        v2=True,
        v3=True,
        extra_signer=False,
        reported_signers=1,
        include_dn=True,
        include_source_stamp=False,
    ):
        lines = [
            "Verifies",
            "Verified using v1 scheme (JAR signing): false",
            f"Verified using v2 scheme (APK Signature Scheme v2): {'true' if v2 else 'false'}",
            f"Verified using v3 scheme (APK Signature Scheme v3): {'true' if v3 else 'false'}",
            "Verified using v3.1 scheme (APK Signature Scheme v3.1): false",
        ]
        if style == "bt37":
            lines.append("Verified using v3.2 scheme (APK Signature Scheme v3.2): false")
        lines.extend([
            "Verified using v4 scheme (APK Signature Scheme v4): false",
            f"Verified for SourceStamp: {'true' if include_source_stamp else 'false'}",
        ])
        if reported_signers is not None:
            lines.append(f"Number of signers: {reported_signers}")
        if style == "bt37":
            scheme = "V3.0 " if v3 else ("V2 " if v2 else "")
            first_label = f"{scheme}Signer #1:" if extra_signer else f"{scheme}Signer:"
            second_label = f"{scheme}Signer #2:"
        else:
            first_label = "Signer #1"
            second_label = "Signer #2"
        if include_dn:
            lines.append(f"{first_label} certificate DN: {dn}")
        lines.append(f"{first_label} certificate SHA-256 digest: {sha}")
        if extra_signer:
            lines.append(f"{second_label} certificate DN: CN=second")
            lines.append(f"{second_label} certificate SHA-256 digest: {'c' * 64}")
        if include_source_stamp:
            stamp_label = "Source Stamp Signer:" if style == "bt37" else "Source Stamp Signer"
            lines.append(f"{stamp_label} certificate DN: CN=Source Stamp")
            lines.append(f"{stamp_label} certificate SHA-256 digest: {'f' * 64}")
        return "\n".join(lines) + "\n"

    def test_apk_content_abi_alignment_and_release_signer(self):
        version = rel.Release("1.2.3", 10)
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            self._make_split_fixtures(folder, version)
            cases = (
                None,
                "wrong-package",
                "wrong-abi",
                "wrong-version",
                "debuggable",
                "debug-key",
                "missing-v3",
                "missing-v2",
                "two-signers",
                "reported-signers-mismatch",
                "missing-dn",
                "mixed-signers",
                "source-stamp-ok",
            )
            for style in ("bt36", "bt37"):
                for case in cases:
                    calls = []

                    def invoke(command, **kwargs):
                        calls.append(command)
                        name = Path(command[-1]).name
                        abi = next(a for a in rel.ABIS if version.apk(a) == name)
                        if command[0] == "aapt":
                            package = "other.app" if case == "wrong-package" else "org.slion.eh2pdf"
                            num = 0 if case == "wrong-version" else rel.ABIS[abi] + version.build
                            cpu = "other" if case == "wrong-abi" else abi
                            info = f"package: name='{package}' versionCode='{num}' versionName='{version.version}'\nnative-code: '{cpu}'\n"
                            return info + ("application-debuggable\n" if case == "debuggable" else "")
                        if command[0] == "zipalign":
                            self.assertEqual(command[1:-1], ["-c", "-P", "16", "4"])
                            return ""
                        key = "CN=Android Debug, O=Android" if case == "debug-key" else "CN=fixture, O=EH2PDF"
                        sha = ("b" if case == "mixed-signers" and abi == "x86_64" else "a") * 64
                        return self._format_apksigner_report(
                            style=style,
                            dn=key,
                            sha=sha,
                            v2=(case != "missing-v2"),
                            v3=(case != "missing-v3"),
                            extra_signer=(case == "two-signers"),
                            reported_signers=2 if case in ("two-signers", "reported-signers-mismatch") else 1,
                            include_dn=(case != "missing-dn"),
                            include_source_stamp=(case == "source-stamp-ok"),
                        )

                    tools = {t: t for t in ("aapt", "apksigner", "zipalign")}
                    with self.subTest(style=style, case=case), mock.patch("subprocess.check_output", invoke):
                        if case in (None, "source-stamp-ok"):
                            hashes, signer = rel.verify_splits(folder, version, tools, engines=True)
                            self.assertEqual(len(hashes), 3)
                            self.assertEqual(signer, "a" * 64)
                            self.assertEqual(len(calls), 9)
                        else:
                            with self.assertRaises(rel.ReleaseError) as ctx:
                                rel.verify_splits(folder, version, tools, engines=True)
                            message = str(ctx.exception)
                            if case == "debug-key":
                                self.assertIn("CN=Android Debug", message)
                                self.assertIn("v2=True, v3=True", message)
                            elif case == "missing-v3":
                                self.assertIn("v2=True, v3=False", message)
                            elif case == "missing-v2":
                                self.assertIn("v2=False, v3=True", message)
                            elif case == "two-signers":
                                self.assertIn("signers=2", message)
                            elif case == "missing-dn":
                                self.assertIn("dn=<none>", message)

    def test_venera_test_sdk_uses_pinned_v281_urls_with_fallback_and_verifies_sha256(self):
        expected_commit = "a5545b17d6a7f4c18f0d612239b56de624cd5738"
        self.assertEqual(rel.VENERA_TEST_SDK_COMMIT, expected_commit)
        self.assertEqual(
            rel.VENERA_TEST_SDK_URL,
            f"https://cdn.jsdelivr.net/gh/venera-app/venera-prime@{expected_commit}/assets/init.js",
        )
        self.assertEqual(
            rel.VENERA_TEST_SDK_FALLBACK_URL,
            f"https://raw.githubusercontent.com/venera-app/venera-prime/{expected_commit}/assets/init.js",
        )
        self.assertEqual(
            rel.VENERA_TEST_SDK_URLS,
            (rel.VENERA_TEST_SDK_URL, rel.VENERA_TEST_SDK_FALLBACK_URL),
        )
        self.assertEqual(
            rel.VENERA_TEST_SDK_SHA256,
            "bd9066a761b8aa0d7fa156c69917138072166c80667f7505d09fd26464bedc3a",
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bad_sdk = root / "bad.js"
            bad_sdk.write_bytes(b"tampered")
            with self.assertRaisesRegex(rel.ReleaseError, "SHA-256"):
                rel.prepare_widget_tests(root, root, {"EH2PDF_VENERA_TEST_SDK": str(bad_sdk)})

            payload = b"verified venera sdk payload"
            payload_sha = hashlib.sha256(payload).hexdigest()

            def response(data):
                stream = io.BytesIO(data)
                return contextlib.closing(stream)

            # Fallback succeeds when primary errors.
            seen = []

            def primary_down(url, timeout=30):
                seen.append(url)
                if url == rel.VENERA_TEST_SDK_URL:
                    raise URLError("cdn unavailable")
                return response(payload)

            dest = root / "fallback-after-error.js"
            with (
                mock.patch.object(rel, "VENERA_TEST_SDK_SHA256", payload_sha),
                mock.patch.object(rel, "urlopen", side_effect=primary_down),
            ):
                rel.download_venera_test_sdk(dest)
            self.assertEqual(seen, list(rel.VENERA_TEST_SDK_URLS))
            self.assertEqual(dest.read_bytes(), payload)

            # Fallback succeeds when primary returns tampered bytes.
            seen.clear()

            def primary_tampered(url, timeout=30):
                seen.append(url)
                return response(b"tampered" if url == rel.VENERA_TEST_SDK_URL else payload)

            dest2 = root / "fallback-after-mismatch.js"
            with (
                mock.patch.object(rel, "VENERA_TEST_SDK_SHA256", payload_sha),
                mock.patch.object(rel, "urlopen", side_effect=primary_tampered),
            ):
                rel.download_venera_test_sdk(dest2)
            self.assertEqual(seen, list(rel.VENERA_TEST_SDK_URLS))
            self.assertEqual(dest2.read_bytes(), payload)

            # Both sources failing or failing SHA-256 raises ReleaseError without writing.
            dest3 = root / "both-bad.js"
            with (
                mock.patch.object(rel, "VENERA_TEST_SDK_SHA256", payload_sha),
                mock.patch.object(
                    rel,
                    "urlopen",
                    side_effect=lambda url, timeout=30: response(b"tampered"),
                ),
                self.assertRaisesRegex(rel.ReleaseError, "SHA-256"),
            ):
                rel.download_venera_test_sdk(dest3)
            self.assertFalse(dest3.exists())


if __name__ == "__main__":
    unittest.main()

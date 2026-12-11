"""Exercise the signed-wrapper rebuild with fake inputs and no signing."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "installer"))
import sign_nsis_release as signing


class SignedInstallerTests(unittest.TestCase):
    def rebuild(self, makensis, run):
        with TemporaryDirectory() as name:
            base = Path(name)
            release = base / "release"
            payload = release / "plain"
            inputs = release / "package-build/plain"
            inputs.mkdir(parents=True)
            payload.mkdir()
            (payload / signing.APP).write_bytes(b"fixture application")
            (inputs / "shandian-setup.exe").write_bytes(b"fixture installer helper")
            (inputs / "WebView2Loader.dll").write_bytes(b"fixture loader")
            with ZipFile(inputs / "payload.zip", "w") as archive:
                archive.write(payload / signing.APP, signing.APP)
            shutil.copyfile(signing.HERE / "bootstrap.nsi", inputs / "bootstrap.nsi")
            shutil.copyfile(signing.HERE.parent / "src-tauri/icons/icon.ico", inputs / "icon.ico")

            def fake_wrapper(folder):
                return b"NullsoftInst" + b"".join((folder / path).read_bytes() for path in signing.EMBEDDED)

            version = "1.2.3"
            original = release / f"Shandian-{version}-Windows-x64-setup.exe"
            original.write_bytes(fake_wrapper(inputs))
            (release / "build-manifest.json").write_text(json.dumps([{
                "edition": "plain", "wrapper": "NSIS", "appVersion": version,
                "file": original.name, "sha256": signing.sha256(original),
            }]), encoding="utf-8")
            (release / "frozen-inputs.json").write_text(json.dumps([{
                "edition": "plain", "version": version,
                "files": {
                    "windows/installer/bootstrap.nsi": signing.sha256(inputs / "bootstrap.nsi"),
                    "windows/src-tauri/icons/icon.ico": signing.sha256(inputs / "icon.ico"),
                },
            }]), encoding="utf-8")

            dest = base / "signed-fixture.exe"
            original_run = subprocess.run
            calls = []

            def rebuild(args, **kwargs):
                if args[0] != makensis:
                    return original_run(args, **kwargs)
                calls.append(args)
                work = kwargs["cwd"]
                if run:
                    return original_run(args, **kwargs, capture_output=True)
                (work / "signed-setup.exe").write_bytes(fake_wrapper(work))

            with patch.object(signing, "sign_file"), patch.object(signing.subprocess, "run", rebuild):
                checksum = signing.package_signed_release(release, "plain", dest, "unused", makensis, "unused", "unused", "CurrentUser")

            self.assertEqual(signing.sha256(dest), checksum)
            self.assertEqual(len(calls), 1)
            args = calls[0][1:]
            charset = args.index("/INPUTCHARSET")
            self.assertEqual(args[charset + 1], "UTF8")
            self.assertLess(charset, args.index("bootstrap.nsi"))

    def test_selects_utf8_before_reading_frozen_bootstrap_script(self):
        self.rebuild("test-makensis", run=False)

    @unittest.skipUnless(os.environ.get("SHANDIAN_MAKENSIS"), "set SHANDIAN_MAKENSIS to test a real compiler")
    def test_rebuilds_with_real_nsis_without_signing(self):
        self.rebuild(os.environ["SHANDIAN_MAKENSIS"], run=True)


if __name__ == "__main__":
    unittest.main()

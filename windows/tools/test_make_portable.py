"""Build an isolated ZIP from a frozen fixture; no installer or app runs."""

import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from zipfile import ZipFile

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "installer"))
from make_portable import APP, PORTABLE_TOOL, package_portable, sha256


class PortableArchiveTests(unittest.TestCase):
    def fixture(self, release: Path, helper: bytes) -> None:
        plain = release / "plain"
        inputs = release / "package-build/plain"
        inputs.mkdir(parents=True)
        (plain / "BrowserExtension").mkdir(parents=True)
        files = {
            APP: b"verified ordinary app",
            "gopeed.exe": b"engine",
            "WebView2Loader.dll": b"dll",
            "BrowserExtension/manifest.json": b'{"version":"1.15.131"}',
        }
        with ZipFile(inputs / "payload.zip", "w") as payload:
            for path, content in files.items():
                (plain / path).write_bytes(content)
                payload.writestr(path, content)
        (inputs / "WebView2Loader.dll").write_bytes(files["WebView2Loader.dll"])
        (inputs / "shandian-setup.exe").write_bytes(helper)
        installer = release / "setup.exe"
        installer.write_bytes(b"NullsoftInst" + helper + files["WebView2Loader.dll"]
                              + (inputs / "payload.zip").read_bytes())
        records = [{"edition": "plain", "wrapper": "NSIS", "file": installer.name,
                    "sha256": sha256(installer), "appVersion": "0.2.46",
                    "extensionVersion": "1.15.131"}]
        (release / "build-manifest.json").write_text(json.dumps(records), encoding="utf-8")
        (release / "SHA256SUMS.txt").write_text(f"{sha256(installer)}  {installer.name}\n", encoding="utf-8")

    def test_zip_contains_tool_and_safe_removal_guide_and_preserves_existing_output(self):
        with TemporaryDirectory(prefix="便携 ZIP test ") as name:
            release = Path(name)
            helper = PORTABLE_TOOL.encode("utf-8") + b"-fixture"
            self.fixture(release, helper)
            package = package_portable(release)
            digest = sha256(package)
            with ZipFile(package) as archive:
                self.assertEqual(archive.read(PORTABLE_TOOL), helper)
                self.assertEqual(archive.read(APP), b"verified ordinary app")
                self.assertIn("BrowserExtension/manifest.json", archive.namelist())
                self.assertNotIn("清除闪电数据.exe", archive.namelist())
                guide = archive.read("使用说明.txt").decode("utf-8-sig")
                self.assertIn("创建快捷方式", guide)
                self.assertIn("要使用全部下载功能，请安装浏览器扩展", guide)
                self.assertIn("设置页显示的 BrowserExtension 文件夹", guide)
                self.assertIn("按安装指引操作", guide)
                self.assertIn("确认卸载后会关闭这份便携版", guide)
                self.assertIn("设置 → 便携版", guide)
                self.assertIn("默认保留任务、设置和账号", guide)
            record = json.loads((release / "portable-manifest.json").read_text("utf-8"))
            self.assertEqual((record["sha256"], record["bytes"]), (digest, package.stat().st_size))
            self.assertIn(f"{digest}  {package.name}", (release / "SHA256SUMS.txt").read_text("utf-8"))
            with self.assertRaisesRegex(ValueError, "already exists"):
                package_portable(release)
            self.assertEqual(sha256(package), digest)

    def test_old_cleanup_only_helper_does_not_get_renamed_into_new_tool(self):
        with TemporaryDirectory() as name:
            release = Path(name)
            self.fixture(release, "清除闪电数据.exe".encode("utf-8"))
            with self.assertRaisesRegex(ValueError, "new portable tool"):
                package_portable(release)
            self.assertEqual(list(release.glob("*.zip")), [])


if __name__ == "__main__":
    unittest.main()

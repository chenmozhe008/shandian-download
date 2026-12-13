"""离线组件核验回归：只用临时目录、内存中的模拟发布响应和当前版本锁。"""
import contextlib
import copy
import datetime as dt
import io
import json
import plistlib
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import components as c
import review_components as review


class ComponentChecks(unittest.TestCase):
    def setUp(self):
        self.lock = c.load()
        self.go = self.lock["gopeed"]
        self.work = tempfile.TemporaryDirectory()
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name)
        self.binary = self.root / "engine"
        self.binary.write_bytes(b"old test binary")
        self.receipt = Path(str(self.binary) + ".build.json")
        self.review = self.root / "review.json"

    def fixtures(self):
        def release(tag, digests=None):
            return {"tag_name": tag, "draft": False, "prerelease": False, "assets": [
                {"name": k, "digest": "sha256:" + v} for k, v in (digests or {}).items()]}
        y, d, ff = (self.lock[key] for key in ["yt-dlp", "deno", "ffmpeg"])
        return {"gopeed": release("v2.0.0"),
                "goref": {"sha": self.go["commit"], "commit": {"tree": {"sha": self.go["tree"]}}},
                "golang": [{"version": self.go["toolchain"], "stable": True, "files": [
                    {"filename": self.go["toolchain"] + ".darwin-arm64.tar.gz", "sha256": self.go["goArchiveSHA256"]}]}],
                "ytdlp": release("2099.01.01"),
                "ytPin": release(y["version"], {"yt-dlp_macos.zip": y["zipSHA256"]}),
                "ytsums": (y["zipSHA256"] + "  yt-dlp_macos.zip\n").encode(),
                "deno": release("v" + d["fallback"], {"deno-" + k + ".zip": v for k, v in d["zipSHA256"].items()}),
                **{f"{name}-{arch}": (data["zipSHA256"] + "  " + name + ".zip").encode()
                   for arch, pair in ff["assets"].items() for name, data in pair["tools"].items()},
                "ffmpeg": b"ffmpeg-9.9.tar.xz ffmpeg-9.13.tar.xz ffmpeg-snapshot.tar.xz",
                "node": [{"version": "v99.4.0", "lts": False}, {"version": "v26.10.0", "lts": "LTS"}]}

    def audit(self, override=None):
        values = self.fixtures()
        if override:
            override(values)
        def get(name, _url):
            obj = values[name]
            return obj if isinstance(obj, bytes) else json.dumps(obj).encode()
        return review.audit(get, self.lock)

    def reviewed(self):
        # 仅测试数据，永远留在本次测试的临时目录。
        return dict(self.audit(), decision="keep", reason="只在测试中模拟已完成的复核")

    def sign_fixture(self):
        c.write(self.receipt, c.receipt(self.binary, "arm64", self.go))

    def call_cli(self, *args):
        argv = ["components.py", *map(str, args), "--binary", str(self.binary), "--arch", "arm64"]
        with patch.object(sys, "argv", argv), contextlib.redirect_stdout(io.StringIO()):
            c.main()

    def test_checksums_cannot_silently_drift(self):
        for key in ["ytPin", "deno"]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                self.audit(lambda values: values[key]["assets"][0].update(digest="sha256:" + "0" * 64))
        with self.assertRaises(ValueError):
            self.audit(lambda values: values.update(ytsums=b"not a checksum"))

    def test_ffmpeg_digest_and_filename_per_arch(self):
        for name in ["ffmpeg", "ffprobe"]:
            for arch in ["amd64", "arm64"]:
                key = name + "-" + arch
                for v in [b"0" * 64 + b"  " + name.encode() + b".zip", self.fixtures()[key].split()[0] + b" other.zip"]:
                    with self.subTest(key=key), self.assertRaises(ValueError):
                        self.audit(lambda values: values.update({key: v}))

    def test_go_tag_moved_or_preview_is_rejected(self):
        with self.assertRaises(ValueError):
            self.audit(lambda values: values["goref"].update(sha="0" * 40))
        with self.assertRaises(ValueError):
            self.audit(lambda values: values["gopeed"].update(prerelease=True))

    def test_new_available_does_not_upgrade(self):
        before = copy.deepcopy(self.lock)
        result = self.audit()
        self.assertEqual(result["upstream"]["yt-dlp"], "2099.01.01")
        self.assertIn("ytPin", result["evidence"])
        self.assertEqual(result["upstream"]["ffmpeg"], "9.13")
        self.assertEqual(result["upstream"]["nodeLTS"], "v26.10.0")
        self.assertEqual(self.lock, before)
        self.assertEqual(result["decision"], "pending")
        c.write(self.review, result)
        with self.assertRaises(ValueError):
            c.validate_review(self.review)

    def test_stale_future_or_incomplete_review_is_rejected(self):
        valid = self.reviewed()
        now = dt.datetime.fromisoformat(valid["checkedAt"])
        c.write(self.review, valid)
        for seconds in [86401, -10]:
            with self.assertRaises(ValueError):
                c.validate_review(self.review, now + dt.timedelta(seconds=seconds))
        for field, value in [("reason", "   "), ("evidence", {}), ("lockSHA256", "different")]:
            c.write(self.review, dict(valid, **{field: value}))
            with self.assertRaises(ValueError):
                c.validate_review(self.review)

    def test_unsigned_cache_cannot_be_released(self):
        self.call_cli("check")
        c.write(self.review, self.reviewed())
        with self.assertRaises(ValueError):
            self.call_cli("check", "--release", "--review", self.review)

    def test_cached_patch_arch_or_binary_mismatch(self):
        self.sign_fixture()
        c.check_receipt(self.binary, "arm64", self.go)
        with self.assertRaises(ValueError):
            c.check_receipt(self.binary, "amd64", self.go)
        with self.assertRaises(ValueError):
            c.check_receipt(self.binary, "arm64", dict(self.go, patchSHA256="f" * 64))
        self.binary.write_bytes(b"stale")
        with self.assertRaises(ValueError):
            self.call_cli("check")

    def test_cache_source_must_include_exact_patch_and_no_extra_code(self):
        directory = self.root / "cache"
        html = directory / "cmd/web/dist/index.html"
        html.parent.mkdir(parents=True)
        html.write_bytes(c.ENTRY)
        source_patch = (c.ROOT / "engine" / self.go["patch"]).read_bytes()
        for diff, extras, valid in [(source_patch, b"", True), (b"old patch", b"", False),
                                    (source_patch, b"injected.go\0", False)]:
            with patch.object(c, "run", side_effect=[self.go["commit"].encode(), self.go["tree"].encode(), diff, extras]):
                if valid:
                    c.verify_source(directory, self.go)
                else:
                    with self.assertRaises(ValueError):
                        c.verify_source(directory, self.go)

    def test_release_manifest_uses_actual_bundle_not_script_defaults(self):
        self.sign_fixture()
        c.write(self.review, self.reviewed())
        resources = self.root / "Resources"
        resources.mkdir()
        info = {"CFBundleShortVersionString": "0.0.7", "CFBundleVersion": "987654", "SDDevBuild": "0"}
        (self.root / "Info.plist").write_bytes(plistlib.dumps(info))
        (resources / "gopeed").write_bytes(self.binary.read_bytes())
        (resources / "yt-dlp-version.txt").write_text(self.lock["yt-dlp"]["version"])
        args = ("bundle", "--release", "--review", self.review, "--resources", resources)
        self.call_cli(*args)
        data = json.loads((resources / "components.json").read_bytes())
        self.assertEqual((data["appVersion"], data["build"]), ("0.0.7", "987654"))
        self.assertNotIn(str(self.root), str(data))
        self.assertNotIn("reason", data)
        (resources / "gopeed").write_bytes(b"altered while copying")
        with self.assertRaises(ValueError):
            self.call_cli(*args)
        (resources / "gopeed").write_bytes(self.binary.read_bytes())
        with self.assertRaises(ValueError):
            self.call_cli("bundle", "--resources", resources)

    def test_noninteractive_release_requires_manual_decision(self):
        self.sign_fixture()
        with self.assertRaises(ValueError):
            self.call_cli("check", "--release")
        c.write(self.review, self.reviewed())
        self.call_cli("check", "--release", "--review", self.review)


if __name__ == "__main__":
    unittest.main()

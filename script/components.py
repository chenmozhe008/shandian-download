#!/usr/bin/env python3
"""锁定 macOS 包的依赖、核实本地构建来源。不会改版本、下载程序或发送任务资料。"""
import argparse
import datetime as dt
import hashlib
import json
import os
import plistlib
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / "engine" / "components.lock.json"
ENTRY = b"<!doctype html><title>Shandian engine</title>\n"


def require(value, message):
    if not value:
        raise ValueError(message)


def sha(raw):
    return hashlib.sha256(raw).hexdigest()


def write(path, obj):
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def run(*args):
    return subprocess.check_output(args, env=dict(os.environ, GIT_OPTIONAL_LOCKS="0", GOTOOLCHAIN="local"))


def load():
    lock = json.loads(LOCK.read_text(encoding="utf-8"))
    go = lock["gopeed"]
    require(lock["schema"] == 1 and re.fullmatch(r"v\d+\.\d+\.\d+", go["tag"]), "版本锁格式错误")
    patch = ROOT / "engine" / go["patch"]
    require(go["patch"] == "shandian-gopeed-" + go["tag"] + ".patch", "补丁和上游版本不符")
    require(sha(patch.read_bytes()) == go["patchSHA256"], "仓库补丁已变，请人工审查后更新锁并重编内核")
    video = (ROOT / "Sources/Shandian/VideoSite.swift").read_text(encoding="utf-8")
    deno = lock["deno"]
    require("denoland/deno/releases/download/v" + deno["fallback"] + "/" in video
            and all(digest in video for digest in deno["zipSHA256"].values()), "Deno 固定来源与锁不一致")
    major, minor = map(int, deno["minimum"].split("."))
    require(f'major > {major} || (major == {major} && minor >= {minor})' in video
            and f'name == "node" && major >= {lock["node"]["minimumMajor"]}' in video,
            "Deno/Node 运行门槛已变，请同步版本锁")
    require(set(deno["zipSHA256"]) == {"aarch64-apple-darwin", "x86_64-apple-darwin"},
            "Deno 双架构摘要不全")
    provider = lock["ffmpeg"]
    media = (ROOT / "Sources/Shandian/VerifiedFFmpeg.swift").read_text(encoding="utf-8")
    require(provider["provider"] == "ffmpeg.martin-riedl.de" and provider["team"] == "KU3N25YGLU"
            and f'static let team = "{provider["team"]}"' in media and f'static let version = "{provider["release"]}"' in media
            and set(provider["assets"]) == {"arm64", "amd64"}, "FFmpeg 来源、签名身份或架构不符")
    bodies = media.split("#if arch(arm64)", 1)[1].split("#endif", 1)[0].split("#else")
    for i, arch in enumerate(["arm64", "amd64"]):
        data = provider["assets"][arch]
        require(re.fullmatch("https://" + re.escape(provider["provider"]) + f"/download/macos/{arch}/"
                             + r"[0-9]{10}_" + re.escape(provider["release"]), data["base"])
                and f'"{data["base"]}"' in bodies[i] and set(data["tools"]) == {"ffmpeg", "ffprobe"},
                "媒体工具固定地址或配对不符")
        for name, info in data["tools"].items():
            require(all(re.fullmatch("[a-f0-9]{64}", info[k]) for k in ["zipSHA256", "binarySHA256"])
                    and 0 < info["zipBytes"] < 80000000 and 0 < info["binaryBytes"] < 180000000
                    and (f'Asset(name: "{name}", archiveBytes: {info["zipBytes"]}, '
                         f'archiveSHA: "{info["zipSHA256"]}", bytes: {info["binaryBytes"]}, '
                         f'sha: "{info["binarySHA256"]}")') in " ".join(bodies[i].split()),
                    "媒体工具二进制或压缩包校验值不一致")
    return lock


def verify_source(directory, go):
    def git(*args):
        return run("git", "-C", str(directory), *args)
    require(git("rev-parse", "HEAD").decode().strip() == go["commit"], "内核缓存基线提交不符")
    require(git("rev-parse", "HEAD^{tree}").decode().strip() == go["tree"], "内核基线内容不符")
    diff = git("-c", "diff.algorithm=myers", "-c", "core.quotePath=true", "diff", "--no-ext-diff",
               "--no-textconv", "--binary", "--abbrev=7", "--src-prefix=a/", "--dst-prefix=b/", "HEAD", "--")
    require(sha(diff) == go["patchSHA256"], "缓存内核并非当前完整补丁版本，请换新构建目录，不要覆盖旧缓存")
    others = git("ls-files", "--others", "-z").split(b"\0")
    for name in filter(None, others):
        if name == b"cmd/web/dist/index.html":
            continue
        # 历史内核自测产生的无源码数据，只限已知两个目录；不读这些文件。
        if re.fullmatch(rb"pkg/(download|rest)/[^/]+\.(data|db)", name):
            continue
        raise ValueError("缓存存在额外文件，请用隔离构建目录重建")
    html = directory / "cmd/web/dist/index.html"
    require(not html.is_symlink() and html.read_bytes() == ENTRY, "用于内嵌的页面不匹配")


def verify_go_binary(binary, go_tool, arch, go):
    report = run(str(go_tool), "version", "-m", str(binary)).decode()
    require(report.splitlines()[0].endswith(": " + go["toolchain"]), "Go 工具链不匹配")
    for term in ("path\tgithub.com/GopeedLab/gopeed/cmd/web",
                 "mod\tgithub.com/GopeedLab/gopeed\t" + go["tag"] + "+dirty",
                 "vcs.revision=" + go["commit"], "CGO_ENABLED=1", "GOOS=darwin", "GOARCH=" + arch,
                 "vcs.modified=true"):
        require(term in report, "内核缺少匹配的编译来源或架构")
    require(b"go-libutp" in binary.read_bytes(), "内核缺少 libutp")


def receipt(binary, arch, go):
    return {"schema": 1, "engine": go, "goarch": arch, "beforeSigningSHA256": sha(binary.read_bytes())}


def check_receipt(binary, arch, go):
    sidecar = Path(str(binary) + ".build.json")
    require(sidecar.is_file(), "内核无构建凭据，不能作为正式包；请从核过的源重新编译")
    actual = json.loads(sidecar.read_text(encoding="utf-8"))
    require(actual == receipt(binary, arch, go), "内核、补丁或构建凭据不一致，禁止复用旧二进制")
    return actual


def validate_review(path, now=None):
    x = json.loads(path.read_text(encoding="utf-8"))
    now = now or dt.datetime.now(dt.timezone.utc)
    age = now - dt.datetime.fromisoformat(x["checkedAt"])
    require(dt.timedelta(0) <= age <= dt.timedelta(hours=24), "上游核验已过期，请在发版前 24 小时内重查")
    require(x["lockSHA256"] == sha(LOCK.read_bytes()), "核验后版本锁有变更，需重查")
    require(x["decision"] == "keep" and x["reason"].strip() and x["upstream"].keys() >=
            {"gopeed", "yt-dlp", "ffmpeg", "nodeLTS", "deno"}, "未完成人工复核，禁止打正式包")
    required = {"gopeed", "goref", "golang", "ytdlp", "ytsums", "deno", "ffmpeg", "node"}
    required.update(f"{name}-{arch}" for name in ["ffmpeg", "ffprobe"] for arch in ["arm64", "amd64"])
    require(x["schema"] == 1 and x["evidence"].keys() >= required and
            all(re.fullmatch(r"[a-f0-9]{64}", row["sha256"]) for row in x["evidence"].values())
            and all(re.fullmatch(r"[bv]?\d+(?:\.\d+){1,3}", version) for version in x["upstream"].values()),
            "核验记录不完整或格式异常")
    return x


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["read", "source", "record", "check", "bundle"])
    parser.add_argument("key", nargs="?")
    parser.add_argument("--source", type=Path)
    parser.add_argument("--go", type=Path)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--arch", choices=["arm64", "amd64"])
    parser.add_argument("--review", type=Path)
    parser.add_argument("--resources", type=Path)
    parser.add_argument("--release", action="store_true")
    a = parser.parse_args()
    lock = load()
    go = lock["gopeed"]
    if a.action == "read":
        result = lock
        for key in a.key.split("."):
            result = result[key]
        print(result)
        return
    if a.action in ("source", "record"):
        require(a.source is not None, "缺少内核源码目录")
        verify_source(a.source, go)
        if a.action == "source":
            print("基线、补丁和内嵌页面匹配")
            return
    require(a.binary and a.arch, "缺少内核或架构")
    if a.action == "record":
        # 只接受 build_engine.sh 当次生成的新产物。不为已有缓存补开凭据。
        require(a.binary.parent.name.startswith(".fresh-") and not Path(str(a.binary)+".build.json").exists(),
                "旧内核不允许补写凭据")
        verify_go_binary(a.binary, a.go, a.arch, go)
        write(Path(str(a.binary)+".build.json"), receipt(a.binary, a.arch, go))
        return
    actual = None
    if a.release or Path(str(a.binary)+".build.json").exists():
        actual = check_receipt(a.binary, a.arch, go)
    if a.release:
        require(a.review is not None, "正式包需先核实上游并记录采用决定")
        validate_review(a.review)
    if a.action == "check":
        print("内核凭据一致" if actual else "旧缓存无凭据，仅允许本地开发，不可正式发布")
        return
    require(a.resources, "缺少成品资源目录")
    info = plistlib.loads((a.resources.parent / "Info.plist").read_bytes())
    version, build = info["CFBundleShortVersionString"], info["CFBundleVersion"]
    version_pattern = r"\d+\.\d+\.\d+" if a.release else r"\d+\.\d+\.\d+(?:-dev\.\d+)?"
    require(re.fullmatch(version_pattern, version) and re.fullmatch(r"\d+", build), "成品实际版本或构建号无效")
    require((info.get("SDDevBuild") == "1") == (not a.release), "构建渠道与成品不符")
    embedded = a.resources / "gopeed"
    require(sha(embedded.read_bytes()) == sha(a.binary.read_bytes()), "复制后的内核有变更")
    require((a.resources/"yt-dlp-version.txt").read_text().strip() == lock["yt-dlp"]["version"],
            "视频组件版本与锁不一致")
    manifest = {"schema": 1, "appVersion": version, "build": build, "goarch": a.arch,
                "lockSHA256": sha(LOCK.read_bytes()), "gopeed": actual or {"verified": False},
                "yt-dlp": lock["yt-dlp"],
                "onDemand": {k: lock[k] for k in ["ffmpeg", "node", "deno"]}}
    write(a.resources/"components.json", manifest)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError, KeyError, TypeError) as e:
        print("组件检查未通过：" + str(e), file=sys.stderr)
        sys.exit(2)

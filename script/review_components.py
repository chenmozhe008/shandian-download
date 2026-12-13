#!/usr/bin/env python3
"""发版前只读核对发布者的版本/摘要。输出待审报告；不会修改锁、安装组件或批准发布。"""
import argparse
import datetime as dt
import json
import re
import subprocess
import sys
from pathlib import Path

import components as c

API = "https://api.github.com/repos/"


def fetch(_key, url):
    return subprocess.check_output(["curl", "-q", "-fsSL", "--proto", "=https", "--proto-redir", "=https",
                                    "--max-redirs", "0" if _key.startswith(("ffmpeg-", "ffprobe-")) else "6",
                                    "--connect-timeout", "7", "--max-time", "25", "--max-filesize", "33554432", url])


def audit(get, lock):
    evidence = {}

    def read(key, url):
        data = get(key, url)
        evidence[key] = {"url": url, "sha256": c.sha(data)}
        return data

    def release(key, repo, tag=None):
        path = "tags/" + tag if tag else "latest"
        release = json.loads(read(key, API + repo + "/releases/" + path))
        c.require(release["draft"] is False and release["prerelease"] is False, "不是正式上游版本")
        c.require(re.fullmatch(r"[bv]?\d+(?:\.\d+){1,3}", release["tag_name"]), "上游版本号异常")
        if tag:
            c.require(release["tag_name"] == tag, "上游标签不符")
        return release

    def digest(release, name, expected):
        assets = [i for i in release["assets"] if i["name"] == name]
        c.require(len(assets) == 1 and assets[0].get("digest") == "sha256:" + expected,
                  name + " 缺少摘要或摘要不符，请人工核实")

    go, yt, deno, ff = (lock[key] for key in ["gopeed", "yt-dlp", "deno", "ffmpeg"])
    c.require(ff["provider"] == "ffmpeg.martin-riedl.de", "需复核新的 FFmpeg 二进制来源")
    go_release = release("gopeed", "GopeedLab/gopeed")
    head = json.loads(read("goref", API + "GopeedLab/gopeed/commits/" + go["tag"]))
    c.require(head["sha"] == go["commit"] and head["commit"]["tree"]["sha"] == go["tree"], "Gopeed 原标签已改变")
    golang = json.loads(read("golang", "https://go.dev/dl/?mode=json&include=all"))
    archives = [f["sha256"] for v in golang if v["version"] == go["toolchain"] and v["stable"]
                for f in v["files"] if f["filename"] == go["toolchain"] + ".darwin-arm64.tar.gz"]
    c.require(archives == [go["goArchiveSHA256"]], "Go 工具链摘要不一致")
    latest_yt = release("ytdlp", "yt-dlp/yt-dlp")
    pinned_yt = latest_yt if latest_yt["tag_name"] == yt["version"] else release("ytPin", "yt-dlp/yt-dlp", yt["version"])
    digest(pinned_yt, "yt-dlp_macos.zip", yt["zipSHA256"])
    sums = read("ytsums", "https://github.com/yt-dlp/yt-dlp/releases/download/" + yt["version"] + "/SHA2-256SUMS")
    c.require([line.split()[0] for line in sums.decode().splitlines() if line.split()[1:] == ["yt-dlp_macos.zip"]]
              == [yt["zipSHA256"]], "yt-dlp 发行校验文件不符")
    latest_deno = release("deno", "denoland/deno")
    deno_tag = "v" + deno["fallback"]
    pinned_deno = latest_deno if latest_deno["tag_name"] == deno_tag else release("denoPin", "denoland/deno", deno_tag)
    for target, value in deno["zipSHA256"].items():
        digest(pinned_deno, "deno-" + target + ".zip", value)
    for arch, pair in ff["assets"].items():
        for name, item in pair["tools"].items():
            digest_line = read(f"{name}-{arch}", f'{pair["base"]}/{name}.zip.sha256')
            c.require(digest_line.decode().split() == [item["zipSHA256"], name + ".zip"],
                      "FFmpeg 归档校验或文件名与锁不符")
    ffmpeg = read("ffmpeg", "https://www.ffmpeg.org/releases/").decode()
    releases = re.findall(r'ffmpeg-(\d+\.\d+(?:\.\d+)?)\.tar\.xz', ffmpeg)
    nodes = json.loads(read("node", "https://nodejs.org/dist/index.json"))
    lts = [v["version"] for v in nodes if v["lts"] and re.fullmatch(r"v\d+\.\d+\.\d+", v["version"])]
    c.require(releases and lts, "未找到稳定版 FFmpeg 或 Node LTS")
    def version(v):
        return tuple(int(n) for n in v.lstrip("v").split("."))
    versions = {"gopeed": go_release["tag_name"], "yt-dlp": latest_yt["tag_name"],
                "deno": latest_deno["tag_name"], "ffmpeg": max(releases, key=version),
                "ffmpegProvider": ff["release"], "nodeLTS": max(lts, key=version)}
    return {"schema": 1, "upstream": versions, "evidence": evidence,
            "lockSHA256": c.sha(c.LOCK.read_bytes()), "checkedAt": dt.datetime.now(dt.timezone.utc).isoformat(),
            "decision": "pending", "reason": ""}


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--output", required=True, type=Path, help="新建一份待审报告；不覆盖旧决定")
    p.add_argument("--gh", action="store_true", help="只用已登录的 GitHub CLI 读取固定公开仓库的 API，其他请求不带凭据")
    a = p.parse_args()

    def get(key, url):
        if a.gh and url.startswith(API):
            endpoint = url[len(API):]
            c.require(re.fullmatch(r"(?:GopeedLab/gopeed|yt-dlp/yt-dlp|denoland/deno)/"
                                   r"(?:releases/latest|(?:commits|releases/tags)/v?\d+\.\d+\.\d+)", endpoint),
                      "只允许核验预期公开仓库")
            return subprocess.check_output(["gh", "api", "--hostname", "github.com", "--method", "GET",
                                            "repos/" + endpoint], timeout=25)
        return fetch(key, url)

    result = audit(get, c.load())
    with a.output.open("x", encoding="utf-8") as out:
        json.dump(result, out, ensure_ascii=False, indent=2, sort_keys=True)
        out.write("\n")
    print(json.dumps(result["upstream"], ensure_ascii=False))
    print("锁定来源与摘要相符。请人工复核变更和采用理由；未批准升级或发版。")


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as e:
        print("上游核查未完成：" + str(e), file=sys.stderr)
        sys.exit(2)

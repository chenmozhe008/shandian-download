"""Build the ordinary portable ZIP from a verified NSIS release."""

import argparse
import json
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile

from sign_nsis_release import APP, check_payload, check_wrapper, sha256


PORTABLE_TOOL = "便携版工具.exe"


def package_portable(release: Path) -> Path:
    records = json.loads((release / "build-manifest.json").read_text("utf-8-sig"))
    record = next(item for item in records if item["edition"] == "plain")
    installer = release / record["file"]
    if record["wrapper"] != "NSIS" or sha256(installer) != record["sha256"]:
        raise ValueError("The ordinary installer does not match the release manifest.")
    payload = release / "plain"
    inputs = release / "package-build/plain"
    check_wrapper(installer, inputs)
    check_payload(inputs / "payload.zip", payload)
    helper = inputs / "shandian-setup.exe"
    if PORTABLE_TOOL.encode("utf-8") not in helper.read_bytes():
        raise ValueError("Build a release containing the new portable tool first.")
    version = record["appVersion"]
    name = f"Shandian-{version}-Windows-x64-Portable"
    destination = release / f"{name}.zip"
    if destination.exists():
        raise ValueError(f"Portable output already exists: {destination}")
    guide = (
        f"闪电全能下载 Windows {version} 便携版\n\n"
        f"完整解压到单独的文件夹，再运行「{APP}」。请勿在 ZIP 内直接运行或只取一个 EXE。\n"
        "若闪电已在运行，请先从托盘退出旧实例。\n\n"
        "要使用全部下载功能，请安装浏览器扩展。打开「设置 → 浏览器扩展」，按安装指引操作。"
        "加载时选择设置页显示的 BrowserExtension 文件夹；可直接复制路径。不装扩展也可以手动添加直链。\n\n"
        "首次打开便携版时会提示创建快捷方式。以后可在「设置 → 便携版」创建桌面和开始菜单入口，"
        "或打开卸载程序。主程序打不开时，也可以直接运行同目录的"
        f"「{PORTABLE_TOOL}」，打开与安装器同风格的快捷方式和卸载工具。\n\n"
        "确认卸载后会关闭这份便携版、移除快捷方式，并指引你定位解压目录。"
        "先移走下载文件和其它个人文件，再移除解压目录。\n"
        "默认保留任务、设置和账号；只有主动勾选并确认清除数据才会删除。"
        "安装版与便携版共用这些数据，普通移除便携版不会清除。"
        "如需移除浏览器扩展，请在 Chrome 或 Edge 的扩展管理中分别移除。\n"
    )
    with TemporaryDirectory(prefix=".portable-", dir=release) as temp:
        stage = Path(temp) / name
        shutil.copytree(payload, stage)
        shutil.copy2(helper, stage / PORTABLE_TOOL)
        (stage / "使用说明.txt").write_text(guide, encoding="utf-8-sig")
        archive_path = Path(temp) / destination.name
        files = {p.relative_to(stage).as_posix(): p for p in stage.rglob("*") if p.is_file()}
        with ZipFile(archive_path, "w", ZIP_DEFLATED, compresslevel=9) as archive:
            for name, path in sorted(files.items()):
                archive.write(path, name)
        with ZipFile(archive_path) as archive:
            if set(archive.namelist()) != set(files) or any(
                archive.read(name) != path.read_bytes() for name, path in files.items()
            ):
                raise ValueError("Portable archive differs from its staged files.")
        archive_path.rename(destination)
    checksum = sha256(destination)
    manifest = {
        "appVersion": version,
        "edition": "plain",
        "extensionVersion": record["extensionVersion"],
        "file": destination.name,
        "bytes": destination.stat().st_size,
        "sha256": checksum,
    }
    (release / "portable-manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    with (release / "SHA256SUMS.txt").open("a", encoding="utf-8") as sums:
        sums.write(f"{checksum}  {destination.name}\n")
    return destination


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("release", type=Path)
    args = parser.parse_args()
    print(package_portable(args.release.resolve()))

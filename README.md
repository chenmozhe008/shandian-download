<!-- 搜索关键词：下载工具, 全能下载器, Mac 下载工具, macOS 下载器, Windows 下载器, 磁力下载, 种子下载, BT 下载, ed2k, 迅雷替代, Mac 迅雷, IDM 替代, 下载没速度, 磁力 0 速度, 云盘离线, PikPak, 视频下载, 双语字幕, ASS 字幕, 网页音频下载, 网页音视频嗅探, B 站下载, YouTube 下载, 抖音下载, 小红书下载, 百度网盘, 阿里云盘, 夸克网盘, UC 网盘, GitHub 加速, Hugging Face 加速, 飞书文档, yt-dlp 图形界面, download manager, macos download manager, windows download manager, magnet downloader, torrent client, ed2k client, yt-dlp gui -->
<div align="center">

<img src="docs/images/icon.png" width="96" alt="闪电全能下载图标">

# 闪电全能下载 · Shandian Download Manager

**免费开源、无广告的跨平台下载工具（macOS & Windows）**

把链接交给闪电，管理下载、查看进度。macOS 版还可以为外文视频生成双语字幕，需要剪辑时另存 SRT，或交给 AI 助手跟进任务。


[下载 Mac](https://github.com/chenmozhe008/shandian-download/releases/latest) · [下载 Windows](https://github.com/cgeek-dev/shandian-download/releases/latest) · [快速安装](#快速安装) · [English](README.en.md)

**[Agent 快速开始](docs/AGENT.md) · [双语字幕指南](docs/SUBTITLES.md) · [本机与在线翻译实测](docs/SUBTITLE_BENCHMARK.md)**

[![Release](https://img.shields.io/github/v/release/chenmozhe008/shandian-download?color=E0992F&label=Release)](https://github.com/chenmozhe008/shandian-download/releases/latest)
[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Windows 10/11](https://img.shields.io/badge/Windows-10%20%7C%2011-0078D6?logo=windows)
![Chrome & Edge](https://img.shields.io/badge/Extension-Chrome%20%7C%20Edge-4285F4)

<br>

<img src="docs/images/screenshot-downloading.png" alt="闪电全能下载主界面：多来源高速下载与实时速度曲线" width="880">

</div>

---

## 主要功能

- **视频、网盘与常用链接**：支持磁力、BT 种子、ed2k、HTTP 直链，还直接支持 **YouTube、X、新片场、B 站、抖音、Facebook、Instagram、小红书（无水印）、微信视频号**，以及 **百度 / 阿里 / 夸克 / UC 四大网盘**、**Hugging Face 模型仓库批量下载**、**飞书与轻雀文档音视频一键打包**、**音效网站与网页播放中隐藏音视频嗅探**。能否获取取决于访问权限与站点支持。
- **多连接提速，冷门资源不死等（闪电）**：HTTP 大文件自动分段并行、YouTube 4 路分片并发、**GitHub / Hugging Face** 公开文件自动测速选镜像并在中断时换站续传；磁力每次启动合并最新公开 tracker，冷门 BT 一直没速度时可自动转交本机迅雷或 PikPak 云盘离线，下完取回并清理云端副本。
- **外语视频自动配中英双语字幕**：支持最高 4K 与仅音频，勾选字幕自动建独立文件夹；AI 模式先重排 YouTube 碎片断句并统一全片术语，输出带合理字号比例的 `.ass` 双语字幕，保留双语 ASS 与原字幕；播放器未自动选中双语时，可手动选择。
- **浏览器扩展一键联动**：搭配 Chrome / Edge 完整版扩展，在网页上点一下就能发给闪电；支持网页音视频实时侦测与波形试听、页面直链批量抓取，以及网盘和飞书 / 轻雀文档的一键批量保存。
- **双端轻量好用，自动分类资料库**：同时支持 **macOS（SwiftUI）** 与 **Windows（Tauri，由 [@cgeek-dev](https://github.com/cgeek-dev) 独立开发与维护）**，内置电影 / 视频 / 网盘 / 其他文件自动分类资料库、定时下载、一键更新、边下边播与合集文件抽屉，免费无广告、不限速。

---

## 快速安装

### 1. 从 GitHub 下载最新版（推荐）

- macOS 14 及以上：打开 [Mac 最新发布页](https://github.com/chenmozhe008/shandian-download/releases/latest)，在 Assets（附件）中选 Apple 芯片的 `AppleSilicon.zip`，或 Intel 芯片的 `Intel.zip`。解压后，把「闪电全能下载」拖进「应用程序」，双击打开。不确定芯片型号时，在苹果菜单里点「关于本机」。
- Windows 10 / 11（x64）：打开 [Windows 最新发布页](https://github.com/cgeek-dev/shandian-download/releases/latest)，在 Assets 中下载以 `Windows-x64-setup.exe` 结尾的安装包，双击按提示安装。`Portable.zip` 是解压即可运行的便携版。

Mac 首次打开若提示「无法验证开发者」，确认安装包来自本项目发布页后，前往「系统设置 → 隐私与安全性」，点「仍要打开」。[Apple 系统说明](https://support.apple.com/zh-cn/102445)

Mac 装好闪电就能直接用，下载 YouTube 等网站的高画质视频也无需手动准备组件：闪电会在下载时自动补齐 FFmpeg 与 Deno（见[视频合并与解析组件](#mac-视频合并与解析组件ffmpeg--deno)）。

### 2. 让 Agent 帮你安装

Mac 和 Windows 共用下面这段指令。带本机终端或桌面操作能力的 Agent 可以代装，系统需要确认时由你操作。纯聊天助手可以给你下载链接和安装步骤。

> 请帮我从闪电全能下载的 GitHub 项目页 https://github.com/chenmozhe008/shandian-download 安装最新正式版。先确认这台电脑的系统和芯片，再从首页对应的发布页选安装包。需要我确认系统提示时，请告诉我该点哪里。装好后检查应用能否打开，并告诉我怎样按需安装 Chrome 或 Edge 扩展。

### Mac 视频合并与解析组件（FFmpeg / Deno）

FFmpeg 帮闪电把分开下载的画面和声音合成一个视频文件；Deno 是解析 YouTube 等网站所需的 JS 运行时。**两者都不需要你手动安装**：闪电在下载视频时会自动检测并补齐，状态可在「设置 → 下载」里查看。

优先使用本机兼容的 FFmpeg 和 ffprobe（同一套 9.1 或更新版本）。缺少时从 [Martin Riedl 的第三方构建站](https://ffmpeg.martin-riedl.de/) 单独下载固定的 9.1 版，校验压缩包、可执行文件和开发者签名后才启用，不替换你的系统工具。组件遵循 GPLv3 或更新版本，见[构建脚本](https://git.martin-riedl.de/ffmpeg/build-script)和 [FFmpeg 源码及许可](https://ffmpeg.org/legal.html)。

只有自动补齐失败时，下载才会提示「缺少 FFmpeg」或「缺少 YouTube 解析组件」。此时按下面的顺序处理：

1. **先点应用内的一键补齐**：打开「设置 → 下载」，点「一键补齐组件」。若网络或校验失败，请稍后重试，不要从不明站点单独下载程序。
2. **仍失败时让 Agent 帮忙**：用 Codex、Claude Code 等有本机权限的 Agent 时，把这句发给它：「我用 Mac 下载视频，闪电提示缺少 FFmpeg。请检查有没有安装；需要安装时先告诉我，确认后帮我装好并验证。」
3. **自己用 Homebrew 装**：在 Mac 上按 ⌘ + 空格，搜索并打开「终端」，输入 `brew install ffmpeg`，按回车。闪电会自动识别 `/opt/homebrew/bin` 与 `/usr/local/bin` 下兼容的 FFmpeg 和 ffprobe。如果提示找不到 `brew`，macOS 15 及以上可先双击安装 [Homebrew 官方发布页](https://github.com/Homebrew/brew/releases/latest)里的 `.pkg` 安装包，然后重新打开「终端」再运行一次命令。macOS 14 可以请 Agent 帮忙选择兼容的 FFmpeg。

装好后重试这条视频即可。

<details>
<summary>FFmpeg 始终装不上时会怎样</summary>

闪电不会直接失败，而是自动改用已合好的单文件音视频流，下载照常完成。但要注意这些差异：

- **画质上限受限**：YouTube、B 站等站点的高清流（1080p 及以上）只提供画面与声音分离的流，需要 FFmpeg 合并；已合好的单文件通常最高只到 720p。所以没有 FFmpeg 时，即使选了 1080p 或更高，实际拿到的往往只有 720p，且不会报错提示。
- **音频不转码**：纯音频下载不再转成 m4a，可能得到 webm / opus 等格式，部分播放器不认。
- **字幕无法内嵌**：字幕会以外挂文件形式保存，而不是封进视频里。
- **封面可能缺失**：站点封面取不到时，无法从视频里截帧。

因此建议把 FFmpeg 装上，尤其是常下高清视频的情况。

</details>

<details>
<summary>其他 Mac 安装方式（Homebrew 和终端脚本）</summary>

已安装 Homebrew 时，可运行 `brew install --cask chenmozhe008/shandian/shandian`。

也可以使用项目的 [Mac 安装脚本](script/install.sh)。脚本会按芯片选择正式版安装包，并校验文件后安装。

```bash
curl -fsSL https://raw.githubusercontent.com/chenmozhe008/shandian-download/master/script/install.sh | bash
```

</details>

### 安装 Chrome / Edge 浏览器扩展

需要从网页下载视频、网盘或文档内容时，再按下面的步骤安装浏览器扩展。

- **完整版（推荐，支持视频、网盘、文档与嗅探）**：在应用内打开「浏览器扩展」引导页，点「手动安装」，在浏览器扩展页开启「开发者模式」后把 `BrowserExtension` 文件夹拖入即可，随应用自动更新。
- **商店版（一键安装，适合直链与种子接管）**：[Chrome 商店](https://chromewebstore.google.com/detail/achpnnoffkoeomkmofbcjpnmifaeanjg) · [Edge 商店](https://microsoftedge.microsoft.com/addons/detail/onnpjcddpnfmaahjjdcibcofebfgopei)

| 能力 | 完整版（推荐） | 商店版 |
| --- | :---: | :---: |
| 右键发送文件链接 / 自动接管网页下载（5 MB+） | ✓ | ✓ |
| 点击种子文件直接交给应用 | ✓ | ✓ |
| 磁力、ed2k 链接接管 | ✓ | — |
| 视频页悬浮「下载」按钮（YouTube / 抖音 / 小红书 / 新片场 / 视频号 / Facebook / Instagram / 光厂 / Pixabay） | ✓ | — |
| 阿里云盘 / 夸克网盘 / UC 网盘页面「闪电下载」按钮 | ✓ | — |
| Hugging Face 模型 / 数据集仓库按文件夹批量勾选下载 | ✓ | — |
| 网页音视频实时侦测、波形试听与批量保存 | ✓ | — |
| 飞书 / 轻雀文档原始音视频扫描与批量下载 | ✓ | — |
| 页面下载链接批量抓取 | ✓ | — |

---

## 界面与演示

### 1. 视频下载与双语字幕

在 macOS 新建单个视频任务时，选「下载原字幕」不会调用翻译模型；选「生成双语字幕」会优先使用已有字幕，没有可用文字时再尝试本机语音转写。已经下载好的视频，右键就能补翻。

**[第一次生成双语字幕](docs/SUBTITLES.md#从链接开始) · [没有原字幕](docs/SUBTITLES.md#没有原字幕时配置本机转写) · [导出 SRT 或带字幕视频](docs/SUBTITLES.md#观看剪辑和分享) · [缺组件或翻译失败](docs/SUBTITLES.md#按提示排查) · [本机和 API 怎么选](docs/SUBTITLE_BENCHMARK.md#先说怎么选)**

<div align="center">
<img src="docs/images/subtitle-translation-comparison-nasa.png" alt="同一帧 00:09.50 字幕处理前后对比：左侧碎片残句的原始自动字幕，右侧干净规范的中英双语 ASS" width="880">

<sub>同一帧 00:09.50 实测对比（NASA 官方公版短片 <em>The Europa Concept</em>）：左侧原始自动字幕跨段截断，右侧为重排断句后的中英双语 ASS（<a href="https://www.youtube.com/watch?v=224QFgY9PTM&t=9s">示例视频</a>）</sub>
</div>

- 字幕不宜外发时，选本机 Ollama。希望少占电脑资源、可以联网时，可选 DeepSeek、Kimi、通义千问、豆包、智谱 GLM、OpenAI、Gemini、Claude 等在线服务，先试一分钟再跑长片。API 密钥默认只在本次打开闪电时使用，选择「记住在这台 Mac」才会保存到系统钥匙串。测试连接和在线翻译都可能计费。
- 也支持「只下载原字幕」（离线结构清理，不调 AI）或「仅下载音频（M4A）」。

### 2. 冷门 BT 没速度时自动离线接力

BT 或磁力任务长期没人做种、一直没速度时，可自动转交本机迅雷或已关联的 PikPak 云盘离线，下完拉回原保存目录并自动清理云端临时副本。

<div align="center">
<img src="docs/images/demo-rescue.gif" alt="冷门 BT 没速度时自动转交云盘离线并取回本机" width="760">
</div>

### 3. 网页音视频嗅探、文档附件与批量抓链

- **网页音视频嗅探**：在扩展里开启侦测后播放网页内容，可按原名捕获音视频，支持看波形试听并批量保存。
- **飞书 / 轻雀文档音视频**：扫描整篇文档中的原始音视频附件，保留原文件名保存（多选自动放进同一文件夹）。
- **页面链接批量抓取**：提取当前页面的 MP4、MP3、ZIP、磁力、ed2k 链接，勾选后一次加入下载队列。

<div align="center">
<img src="docs/images/workflow-batch.gif" alt="浏览器扩展批量抓取网页链接并加入下载队列" width="760">
</div>

### 4. 自动分类资料库、边下边播与 Windows 界面

已完成的任务按电影、视频、网盘、其他文件自动归类，支持**边下边播**、批量管理与合集文件抽屉；关掉窗口后仍在后台下载，托盘 / 菜单栏实时显示速度。

<div align="center">
<img src="docs/images/screenshot-library.png" alt="闪电全能下载：自动分类电影资料库" width="880">
</div>

Windows 版同样支持双语 ASS 样式自定义、合集管理与统一队列：

| Windows 版 · 双语字幕样式预览 | Windows 版 · 合集与字幕状态 |
| :---: | :---: |
| <img src="docs/images/windows-subtitle-style.png" alt="Windows 版双语 ASS 样式预览" width="340"> | <img src="docs/images/windows-collection.png" alt="Windows 版合集管理与每集字幕状态" width="500"> |

<div align="center">
<img src="docs/images/windows-queue.png" alt="Windows 版下载队列：视频、合集、网盘与其他文件统一管理" width="840">
</div>

### 5. 网盘文件批量下载

以夸克个人网盘为例。勾选两个文件，点网页工具栏里的「闪电下载」，两个任务就会出现在闪电队列中。阿里云盘和 UC 网盘的个人网盘页面也支持这个入口，需要安装 Chrome / Edge 完整版扩展。

<div align="center">
<img src="docs/images/workflow-cloud-drive.gif" alt="示例操作，在夸克个人网盘中勾选两个文件，点击闪电下载后，两项任务进入闪电队列" width="760">

<sub>网盘批量下载操作演示 · 使用示例文件</sub>
</div>

---

## 支持的下载来源

### 视频与字幕

| 来源 | 下载方式 |
| --- | --- |
| YouTube、B 站、X、Facebook、Instagram、微博、豆瓣预告片、西瓜视频、快手、Vimeo | 复制链接粘贴，或在浏览器扩展中一键发送；默认最高画质（优先 H.264 / AAC） |
| 抖音、小红书、新片场、光厂、Pixabay | 在浏览器打开视频页，点完整版扩展悬浮「下载」按钮或面板一键下载（支持无水印与作品自动命名） |
| 微信视频号 | 复制分享链接后点「下载视频号」，完整版扩展会通过已登录的腾讯元宝后台解析 |

### 网盘直下（免装客户端）

| 来源 | 下载方式 |
| --- | --- |
| 百度网盘分享 | 粘贴分享链接与提取码，首次授权官方 [bdpan](https://github.com/baidu-netdisk/bdpan-storage) 后直接保存并自动清理云端转存 |
| 阿里云盘、夸克网盘、UC 网盘 | 在网页版个人网盘勾选文件，点完整版扩展注入的「闪电下载」按钮直下 |
| 其他网盘直链 | 直接粘贴直链，或配合 [LinkSwift](https://github.com/hmjz100/LinkSwift) 发送 |

[查看网盘批量下载演示](#5-网盘文件批量下载)

### 通用协议与开源资源

| 来源 | 下载方式 |
| --- | --- |
| 磁力链接、BT 种子、ed2k、HTTP / HTTPS 直链 | 复制粘贴、拖入 `.torrent` 文件，或由扩展自动接管网页下载 |
| GitHub / Hugging Face 公开文件与模型仓库 | 粘贴链接自动两轮测速选最快镜像，中途断开自动换站续传；Hugging Face 仓库支持在扩展中按目录树批量勾选下载 |

### 文档与网页媒体

| 来源 | 下载方式 |
| --- | --- |
| 飞书文档 / 知识库音视频 | 打开文档点完整版扩展，或粘贴文档链接批量下载（首次需授权官方 [lark-cli](https://github.com/larksuite/cli)） |
| 轻雀文档音视频 | 打开文档后在完整版扩展点「扫描当前页面」，勾选原始附件保存 |
| 网页音视频与批量直链 | 扩展开启「侦测本页面音视频」或「批量抓取页面下载链接」 |

---

## 下载性能

- **磁力起速快**：每次启动合并最新公开 tracker 并固定 BT 监听端口，实测公开片源 5–18 秒开始下载。
- **HTTP 多连接并行**：大文件按 ≥ 20 MB 自动分段并行；遇到限流（429）或临时错误（5xx）自动退避重试。
- **视频 4 路分片并发**：YouTube 等分片流采用 4 路并发，实测速度从 1.4–1.6 MiB/s 提升至 3.4–4.1 MiB/s。
- **按域名自动分流代理**：读取系统代理设置，境外站点走代理，国内站点和 BT 流量直连，不用手动切换。
- **PikPak 离线加速（可选）**：在「设置 → 下载加速」登录免费 PikPak 账号（每天约 3 次 / 20 GB 额度），冷门 BT 1–3 分钟没速度时自动转交云端，取回本地后自动清理云端副本。

---

## 问题反馈（macOS）

在「关于 → 反馈」打开 [GitHub 问题表单](https://github.com/chenmozhe008/shandian-download/issues/new?template=macos-bug.yml)（公开，需登录）。下载失败时也可右键任务，选择「导出脱敏诊断…」。TXT 只保存在本机，不会自动上传。可先检查文件，再用「复制给 Agent 的说明」让助手起草，确认后自行提交。不要附账号、Cookie、私人链接或原始日志。

## 常见问题

- **macOS 打开提示「无法验证开发者」**：确认安装包来自本项目发布页后，前往「系统设置 → 隐私与安全性」，点「仍要打开」。
- **Mac 下载视频时提示找不到 FFmpeg 或无法合并音视频**：闪电会自动补齐组件，失败时查看 [视频合并与解析组件](#mac-视频合并与解析组件ffmpeg--deno)。
- **网页能播放，闪电却提示 YouTube 拒绝验证**：网页播放和下载是两次不同的请求。只有网站明确要求时才去原站核对登录或访问权限；登录不保证能下载。
- **控制不了本机迅雷**：在「系统设置 → 隐私与安全性 → 辅助功能」里勾选闪电全能下载（已勾选仍无效时关掉重开一次）。
- **修改默认保存路径**：在「设置 → 通用」中可按磁力/种子、视频平台、其他文件分别指定保存目录。

---

## 进阶：接入 AI 工具（MCP）与从源码构建

### 接入 AI 工具（MCP，可选）

打开「设置 → Agent 工具 → 复制配置指令」，交给支持本机 MCP 的助手。先试一句：「列出闪电正在下载的任务。」找链接取决于助手的搜索能力，闪电负责接收链接、报告进度和按需生成字幕。查看[八个工具和完整示例](docs/AGENT.md)。

### 从源码构建

- **macOS**：
  ```bash
  swift build -c release          # 编译 SwiftUI 应用
  ./script/build_engine.sh        # 编译定制版 Gopeed v1.9.3 内核
  ./script/build_app.sh package   # 打包为 dist/闪电全能下载.app
  ```
  下载内核补丁位于 `engine/shandian-gopeed-v1.9.3.patch`（含重启免重校验、全局限速、边下边播、限流退避重试等）。默认使用 Apple 芯片主机构建双架构内核。用 `DEVELOPER_DIR` 选择完整 Xcode，用 `SHANDIAN_ENGINE_BUILD_DIR` 指定独立缓存目录。
- **Windows**：详见 [windows/README.md](windows/README.md)。

---

## 致谢与声明

- **致谢**：[@cgeek-dev](https://github.com/cgeek-dev)（Windows 版开发与维护）· [Gopeed](https://github.com/GopeedLab/gopeed)（下载内核）· [yt-dlp](https://github.com/yt-dlp/yt-dlp)（视频解析）· [FFmpeg](https://ffmpeg.org)（音视频封装）
- **声明**：本软件仅供个人下载有权获取的内容，请遵守各平台服务条款与当地法律法规；实际下载权限、画质、字幕轨与速度取决于目标站点及网络条件；使用在线 AI 字幕服务时，字幕文本会发送至你自行配置的服务商。README 截图与演示动图使用示例数据。
- **许可证**：[GPL-3.0](LICENSE)

# macOS 发版前：组件采用与回退

检查的目的，是确认这一版用的是什么、是否值得换、出现问题能否退回。**发现新版本只产生待审记录，不自动升级，也不能由某一条下载失败反推用户缺组件。**

## 1. 先把来源分开

| 组件 | 真正决定版本的地方 | 发布者核对证据 |
|---|---|---|
| Gopeed | 随包自编译；锁上游 tag、commit、tree、完整补丁 SHA-256、Go 版本及工具链摘要 | [正式版](https://github.com/GopeedLab/gopeed/releases/latest)、[固定标签当前对应的提交](https://api.github.com/repos/GopeedLab/gopeed/commits/v1.9.3)、[Go 官方下载表](https://go.dev/dl/?mode=json&include=all) |
| yt-dlp | 随包目录版 ZIP；用户电脑上运行时版本可能已更新 | [正式版元数据和附件摘要](https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest)、[发行校验文件示例](https://github.com/yt-dlp/yt-dlp/releases/download/2026.12.12/SHA2-256SUMS) |
| FFmpeg / ffprobe | 优先兼容的系统工具；未找到时下载固定的第三方 9.1 ZIP，不随 App 分发 | [FFmpeg 版本](https://www.ffmpeg.org/releases/) · [安全记录](https://ffmpeg.org/security.html) · [Martin Riedl 的构建及摘要](https://ffmpeg.martin-riedl.de/) · [构建脚本](https://git.martin-riedl.de/ffmpeg/build-script) |
| Deno / Node | 优先已有 Deno ≥ 2.3，其次已有 Node ≥ 22；缺少兼容工具时只按需准备 Deno | [Deno 发行附件](https://api.github.com/repos/denoland/deno/releases/latest)、[Node 版本与 LTS 状态](https://nodejs.org/dist/index.json)；不替用户升级系统 Node |

`engine/components.lock.json` 是打包来源的唯一版本锁。App 的真实版本和构建号只从产物 `Info.plist` 读取。包内 `Contents/Resources/components.json` 记录随包来源、锁摘要和按需组件配置，不放机器路径及审核理由。`beforeSigningSHA256` 是重签名**之前**的构建哈希；最终验收另核验应用签名和发布 ZIP 的 SHA-256。按需配置不是实际用户版本；不能用它代替失败时的现场诊断。

## 2. 发版前 24 小时内检查

1. 在工作树外选择一个尚不存在的报告路径，执行 `python3 script/review_components.py --output "$REVIEW"`。只访问上表发布来源；检测到上游标签漂移、摘要改变、缺少核验依据、网络失败时停止，不把错误当“没有更新”。
2. 人工看发行说明和复现：只有修复实际重大故障、安全问题、站点或系统兼容性，才在独立分支试换。跨主版本要另验 API、补丁、历史任务、续传、限速、边下边播、Intel 与 Apple 芯片。第三方二进制另查来源、许可、架构和兼容性。不用裸版本号证明下载问题已经解决。
3. 采用新版本时先审查、调整版本锁及对应源码，再做全套回归并重新生成报告。确定保留**当前已验证的锁**时，维护者在报告中将 `decision` 从 `pending` 改为 `keep` 并填写具体 `reason`，保留其余字段，报告留在工作树外。报告是发布流程记录，不是数字签名，更不是用户发布授权。
4. 无法确认则留在待审，不发布。报告超过 24 小时、核验后版本锁改变、缺字段或未完成决定，正式打包检查会阻止继续。

## 3. 编译、验收与回退

- 先跑 `python3 script/test_component_checks.py -v`；再用独立目录执行 `swiftc -j 1 Sources/Shandian/ExtensionPublisher.swift script/check_extension.swift -o "$TMPDIR/check_extension"`，在仓库根目录运行该临时程序。它只使用临时目录，不操作正在使用的浏览器。整包合并后另跑 `swift test --filter StableDiagnosticCodesTests` 和项目原有回归。
- 旧二进制没有凭据时，只允许开发版带警告继续，不能当成已验证的正式构建。正式包须通过 `script/build_engine.sh` 从锁定提交和补丁重建；源目录按提交和补丁摘要隔离，每次重查完整 diff、额外文件和内嵌页面。两个架构全验完才替换旧产物，原件及其凭据保留在脚本打印的同盘备份位置。凭据和实际二进制不符时连开发构建也拒用，不给旧缓存补写凭据。
- 获得发布批准后才可按原流程执行正式打包，另提供 `SHANDIAN_COMPONENT_REVIEW="$REVIEW"`。原有干净工作区、标签、版本日志及签名要求不变。若自定义内核目录，编译用 `SHANDIAN_ENGINE_BUILD_DIR`，应用打包按架构提供对应 `SHANDIAN_ENGINE_BIN`。
- 确认成品清单、签名、安装与更新路径，实测公开授权样片、网站拒绝、断网、组件缺失、合并失败、旧任务保留和回滚。回退时停止发布，从保留的上一个版本恢复对应源码、锁、两架构的二进制及配套构建凭据；不能只换其中一份。没有旧构建凭据的版本要重新编译。
- 扩展只在完整复制、核对所有文件内容、同目录原子交换并复查后宣告可刷新。遇到不认识的文件、链接或不支持交换的文件系统，保留旧目录，切勿自动删除私人文件；需维护者核清额外文件再处理。
- macOS 运行期分别核验 FFmpeg、ffprobe 固定 ZIP 和解压文件的 SHA-256、Apple 信任链下的开发者签名（团队 KU3N25YGLU、对应工具标识）、实际版本。两件同时通过才生效，失败不启用旧私有目录。签名不等同于 ZIP 已公证。该第三方构建标注 GPLv3+，不随闪电安装包再分发。每次更换版本须重查上游安全记录、最低系统、许可与集成；Intel 发布方预计 2027 年 1 月停止发布新版本，请在下次升级前重新评估。

- yt-dlp 的后台更新限官方正式发行。严格匹配仓库、有效日期标签、唯一文件名和上传状态，GitHub 资产 SHA-256 与该版 SHA2-256SUMS 都须相符。校验通过后在新目录解压、自检版本、复核文件树，再原子写入当前版本索引。切换仅对新任务生效，不改写原目录；失败则保留既有工具，不将失败记作已更新。

# 视频字幕 · 闪电 macOS 1.0

[English](#english) · [翻译选型与实测](SUBTITLE_BENCHMARK.md) · [Agent 接入](AGENT.md)

## 先选你要的结果

| 你想做什么 | 在闪电里怎么选 |
| --- | --- |
| 下载原作者的字幕，不做翻译 | 新建单条视频任务，在「字幕」选「下载原字幕」 |
| 看外语教程，中英文一起显示 | 选好翻译服务，新建任务时选「生成双语字幕」 |
| 给没有字幕的视频加字幕 | 先配置本机 Whisper，再选翻译服务 |
| 视频已在「已完成」，想补翻或换译文 | 右键这条视频，选「AI 翻译」或「重新 AI 翻译」，无需重新下载 |
| 给剪辑师交字幕，或给别人发带字的视频 | 右键选「导出剪辑用 SRT…」或「导出带字幕视频」 |

## 选翻译服务

到「设置 → 视频字幕」，开启「在任务中提供 AI 字幕校对与翻译」。只需要下载原字幕，可以不开。

| 场景 | 建议 | 要留意什么 |
| --- | --- | --- |
| 经常翻外语教程，片子较长，也愿意联网 | 先短试在线服务，例如 DeepSeek Flash | 需要服务商的 API 密钥，测试和翻译可能计费；先看一段有专名、数字和换人的对白 |
| 字幕不宜发给在线服务，或希望不依赖外网翻译 | 选「本机 Ollama」，可从 Qwen3 8B 试起 | 首次下载模型需要联网和磁盘空间；翻译占用本机资源，长片先测一分钟 |
| 有匹配的双语字幕，或只要原文 | 沿用已有字幕 | 不需要翻译密钥，也不必安装 Whisper |

**本机要等多久？** 一台 Apple M2 用 Qwen3 8B 处理带英文原字幕的 65 秒口播，约 22.4 秒生成双语 ASS。抽查仍发现串句和重复。这个时间不含下载、转写和人工校对；目前没有同片同原轨的在线全流程数据，不拿它来判断两种方式谁更快。详见[样片和实测条件](SUBTITLE_BENCHMARK.md)。

### 本机 Ollama

在「翻译服务」选「本机 Ollama」。先打开 Ollama，回闪电点「重新检测」，再下载或选择一个模型，确认它显示「当前使用」。翻译不会把字幕发给云端 AI；影视字幕匹配是另一个功能，符合条件的片名仍可能用于在线查找。

### 在线服务

1. 选服务，点「设置密钥」输入该服务的 API 密钥；之前存过则点「启用已存密钥」。这里不填 Mac 密码。
2. 选模型，点「测试连接」。确认结果里写的是刚选的模型；能取得模型列表不代表模型可以翻译。
3. 新密钥默认仅在本次打开闪电时使用。勾选「记住在这台 Mac」才会存入系统钥匙串；下次打开仍需启用。遇到提示时选「跳过在线翻译」，视频和能取得的原字幕照常下载。
4. 在线翻译把字幕文字、密钥和可能用到的视频标题发给你选的服务，不上传视频文件。敏感资料优先用本机模型。

## 从链接开始

点「新建下载」，粘贴一条视频链接并进入确认页。在「字幕」里选「下载原字幕」或「生成双语字幕」。「下载原字幕」不调用 AI；若打开了自动字幕清理，闪电可能整理滚动重复和断句。没有确认页时，到「设置 → 下载」检查「新建任务时显示确认框」。频道、批量链接和普通文件直链不一定有字幕选项。

下载后回到「已完成」看原视频条目。视频已下好，字幕可能还在处理；等进度结束，再右键「在访达中显示」。

## 没有原字幕时配置本机转写

到「设置 → 视频字幕 → 无字幕视频语音转写」，检查 **FFmpeg、whisper-cli、语音模型**。FFmpeg 在「设置 → 下载 → 视频解析与合并组件」补齐；若检测到 Homebrew，可用设置里提供的按钮安装 whisper-cli。语音模型选一个预设下载，确认显示「当前使用」。

Whisper 听的是第一条音轨，能把人声转成原文，不会识别印在画面上的字。要生成中文或双语，还需另选翻译服务。若影片有多条音轨，先确认第一条是你要的语言。

## 已经下载好的视频

在「已完成」单选仍在原位置的视频，右键发起翻译、重试或重译。闪电可使用同目录、同名的原文字幕（如 `示例.en.srt`），也可尝试读取视频内的文字字幕轨。若要手工提供原文，保留一份副本；已有原文备份时，重译会优先使用备份。通过「查找在线字幕…」找到的候选需核对发行版和时间轴。

完整重译后，旧译文可在视频旁的「字幕历史」查找。「恢复原字幕」恢复的是处理前的原文，可能清理未编辑的生成结果。要留当前译文或手工改过的版本，先另存。

## 观看、剪辑和分享

| 用途 | 文件 | 在哪里操作 |
| --- | --- | --- |
| 看视频时能开关字幕 | 双语 ASS，保留字幕样式 | 播放器未自动选中时，手动加载同名 `.zh-en.ass` |
| 进剪辑软件改字、调时间 | SRT，保留文字与时间，不带排版 | 右键「导出剪辑用 SRT…」，从匹配的双语 ASS 另存 |
| 发一个打开就有字的视频 | 带硬字幕的 MP4，字幕不能关闭 | 右键「导出带字幕视频」，原视频不变 |

先在播放器看一次再压制。压制会重新编码，占用时间和空间；编辑导出的 SRT 不会更新原 ASS。用改好的 SRT 交片时，从剪辑软件输出。

## 按提示排查

| 遇到的问题 | 先检查 |
| --- | --- |
| 视频下完，找不到字幕 | 查看原任务是否还在处理；结束后检查有没有可用原轨、音轨或翻译服务 |
| 合并或导出提示缺视频处理组件 | macOS 1.0：在「设置 → 下载 → 视频解析与合并组件」补齐 FFmpeg，再重试原操作 |
| 只有英文，或画面上叠了两层字 | 在播放器手动选双语 ASS，关闭多余字幕轨 |
| 提示部分字幕保留原文 | 暂时保留结果，排查服务或网络后再重试；交片前检查缺译处 |
| 人名不对，或一句中文提前出现 | 连看前后两句，对照原声和原文。按[实测中的检查办法](SUBTITLE_BENCHMARK.md#三句一组怎么查)定位听写、翻译或时间轴问题 |

## 把任务交给助手

按[接入指引](AGENT.md)把闪电加入支持本机 MCP 的助手。翻译服务和密钥留在闪电里设置，不要发进聊天。可直接这样说：

> 给「已完成」里的这段视频做中英双语字幕，沿用闪电里的服务，不要重复下载。等字幕做好，再告诉我文件位置和有没有漏译提示。

提供单条视频链接或本机视频路径。提交后让助手用返回的编号查同一任务，不要反复提交。视频显示完成时，字幕可能还在处理。交付前要确认双语字幕文件存在，并看任务有没有「部分完成」或「未生成」的提示。压制视频、导出剪辑 SRT 和恢复原字幕仍用闪电右键菜单。

## English

This guide covers Shandian 1.0 for macOS.

- **Keep the source captions:** choose **Download Original Subtitles** when starting a single video download. No AI translation is used.
- **Translate existing captions:** choose **Bilingual Subtitles**. Use an online provider for a short trial if sending subtitle text and paying for API usage are acceptable. Choose local Ollama if captions should stay off cloud AI services. Start with a short clip before processing a long video.
- **No usable captions:** set up FFmpeg, whisper-cli and a local speech model first. Whisper transcribes the first audio track; the translation model then translates that text.
- **Already downloaded:** right-click the video in the completed list to translate or retry. You do not need to download it again.
- **Playback, editing and sharing:** load the bilingual ASS for playback, export SRT for editing, or export a separate MP4 with permanent subtitles. In macOS 1.0, install missing FFmpeg under **Settings → Download → Media Components**, then retry export.
- **Online privacy:** the provider receives the key, caption text and possibly the title, not the video itself. New keys stay in memory for the session unless you choose to save them in macOS Keychain.

See [test results](SUBTITLE_BENCHMARK.md#english-summary) and [Agent setup](AGENT.md#english).

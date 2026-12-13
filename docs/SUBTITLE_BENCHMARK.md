# 闪电字幕：模型怎么选，效果怎么测

[字幕使用指南](SUBTITLES.md) · [实现与测试](#实现和测试依据) · [English](#english-summary)

## 先说怎么选

- **只有原声：**先用 [whisper.cpp](https://github.com/ggml-org/whisper.cpp) 在本机听写。语音模型负责听清人名、数字和停顿；翻译模型处理听写稿。视频已有可用原文时，跳过听写。
- **已有外语字幕，想尽快看到译文：**可先试 [DeepSeek](https://api-docs.deepseek.com/) 在线翻译。开发期的 20 分钟样片里，Flash 用时短，抽查结果也可用。它需要联网和 API 密钥；把字幕交给服务前先检查内容是否可外发。
- **素材保密，或希望不依赖在线服务：**用 [Ollama 的 Qwen3 8B](https://ollama.com/library/qwen3) 做本机翻译。在 M2 上已有实片记录，日常看教程可以先试；多人对谈、反问、倒计时和专业术语仍值得逐句检查。较小模型启动后可以更快，但要注意指定译名会不会丢。

## 实片跑了多久，错在哪里

| 测试 | 用时 | 人工核对与限制 |
| --- | ---: | --- |
| 约 65 秒 NASA 口播，有英文轨；Apple M2、本机 Ollama Qwen3 8B，1.0 候选源码 | 约 22.4 秒 | 19/19 条生成双语 ASS，英文和起止时间保留。约 00:34 有串句，00:42–00:48 有一句提前出现后又重复。未计下载和人工检查。 |
| 约 20 分钟的同源样片；开发期 DeepSeek Flash API | 8.94 秒 | 等距抽 24 条：22 条符合当轮判据，2 条轻微问题，未见明显问题。是抽查，不是全片准确率。 |
| 同一个约 20 分钟的样片；开发期本机热机，当次未记录具体模型 | 175.10 秒 | 255 条时间与英文保留，254 条双语，1 条听不清保留英文。这个数字是输出覆盖，不是正确条数。 |

65 秒用的是 [NASA 公开样片 *Ask a Climate Scientist: Food Production*](https://svs.gsfc.nasa.gov/11356/) 的开头。20 分钟样片输入均为 255 条英文字幕，记录的是翻译墙钟时间，不含视频下载、语音转写或压制。两轮的版本、缓存和批次并发条件不一致，**只能看各次记录，不能拿相除结果当速度倍数**。以上都没有覆盖无字幕长片从听写到校对的总耗时。

另有一轮 6 分钟双人素材：Qwen 输出了 45 条，却把一句反问译反；混元修对了那句反问，但错了人物归属和倒计时，漏了一条中文。这类素材先看说话人、语气和关键数字，再看译文是否顺口。

## 小模型和思考模式

同一组 5 条自编字幕覆盖金额、条件、单位、双人对白和指定译名。以下是开发期隔离环境记录，用于调参数，不能外推整片翻译质量。

| 本机模型（已加载） | 用时 | 这一组表现 |
| --- | ---: | --- |
| Qwen3 8B，关闭思考 | 6.88 秒 | 5 条按约定格式返回 |
| Qwen3 8B，打开思考 | 39.34 秒 | 同样的 576 token 输出上限下，预算用完，没有可用字幕 |
| Hy-MT3 1.8B | 1.48 秒 | 5 条按格式返回；漏指定译名，语义判据 4/5 |
| HY-MT1.5 1.8B | 1.68 秒 | 5 条按格式返回；同样漏指定译名，语义判据 4/5 |

两款 1.8B 第一次加载分别约 38 秒、33 秒。另试的两款 7B 在各自计时上限内未返回译文，因此没有质量结论。这些是候选工具的研究记录，不代表 1.0 都提供预设。

## 开发时参考了哪些工具

| 参考项目 | 值得借鉴的做法 | 闪电 1.0 的取舍 |
| --- | --- | --- |
| [VideoLingo](https://docs.videolingo.io/en-US) | 断句、翻译和对齐分别处理 | 先整理滚动字幕，再分批翻译；不照搬配音流程 |
| [LLM-Subtrans](https://github.com/machinewrapped/llm-subtrans/wiki) | 按场景分批，用上下文帮助理解对白 | 给相邻句提供短上下文，用术语表统一专名；不要求模型重写整场对白 |
| [llm-subs](https://github.com/azratul/llm-subs) | 翻译后回填原字幕的结构和样式 | 用编号把译文放回相应位置，另外导出适合剪辑的 SRT |
| [WhisperX](https://github.com/m-bain/whisperX) | 用词级时间定位一段对白 | 当前本机转写走 whisper-cli，使用可取得的词级时序，没有接入 WhisperX |
| [SubER](https://github.com/apptek/SubER) | 评估字幕时同时看文字、分段和时间 | 用这些维度设计人工复核；目前没有可公布的 SubER 分数 |

## 翻译是怎么做的

1. **先取原文与时间。** 优先用现成文字轨；只有人声时，FFmpeg 取第一条音轨，交给 Whisper 听写。滚动字幕先合并重复片段，必要时参考语音时间调整断句。
2. **按编号翻译。** 分批尽量避开没说完的句子，并给部分批次前后的短上下文。模型交回编号和文字，程序把译文填回送译时的时间位置。专名候选贯穿各批；符合条件的在线长轨会另取样准备术语表，正文仍逐批翻。
3. **挑容易出错的地方再查。** 初译后检查漏译、截断、重复、数字、单位和跨句借词。只复核一部分可疑内容；在线复核有时重发所在批次，不会把整片自动发给第二家服务。
4. **按播放速度检查。** 中文每行 16 字、每秒 9 字是应用的排版目标。两秒要读 24 字，折成两行也还是太快；先删多余措辞，保住否定、数字和限制条件。

### 局部复核值不值得做

另一次开发实验冻结了 92 条共同初译，只对预先写好判据的 26 条下人工结论。先做本地复核，再用独立工具把预筛的 12 条交给 DeepSeek Flash 核对。只做本地复核修对 1 条；追加定向云端复核后，合计修对 4 条，18 条仍错，1 条待查，3 条保持正确。本地组有一条原已译错的字幕又添了串句。两阶段处理量不同，不能比较总速度；闪电也不会在用户没选在线服务的情况下这样转发字幕。

另一轮用同一 6 分钟样片、同一本机模型试了自动复审：常规流程 3 分 48 秒，加复审 4 分 08 秒。两版各有 2 条未译，复审没有采纳任何改动。这一轮没看到复审带来的收益，未据此开启该方案。

## 三句一组，怎么查

以测试自编句为例：「在 2.1 版里 / 一次最多导出 20 个文件 / 不是 20 个文件夹」。如果第一条就出现“20”，先回放原声，确认朗读到哪里；如果第二条少了“最多”，是翻译遗漏；如果原文就写成“2.0”，先改原文。整条轨都错开半秒，查片源版本或播放器延时；只有某句提前，不要把全轨挪动。

## 开发者复测清单

- 用同一份人工校对的原轨比较翻译，另用无字幕视频比较听写。两组各用干净目录，避免复用匹配字幕、缓存或历史译文。
- 记录电脑、应用与模型版本、冷启动或热机、是否开思考、并发数。分开计听写、初译、复核和导出；比较 API 时记录实际用量。
- 先给样本写判据，再看结果。分别记修对、改坏、仍错、保留正确、证据不足。抽查不能当准确率；字幕文件能打开也不代表语义通过。
- 可从单人教程、两人对话、术语密集的录屏各选一分钟。保留输入、初译和最终译文；发布前在实际播放器看一遍。

## 实现和测试依据
| 想核对的行为 | 实现 | 公开测试 |
| --- | --- | --- |
| 单视频选项、原字幕不触发翻译、取消后停止请求 | [新建任务](../Sources/Shandian/NewTaskPanel.swift)、[视频处理](../Sources/Shandian/VideoSite.swift) | [单条任务](../Tests/ShandianTests/SingleVideoSubtitleTests.swift)、[原字幕、取消和密钥](../Tests/ShandianTests/StageOneReliabilityTests.swift) |
| 原声转写、滚动去重、说话人和时间边界 | [语音转写](../Sources/Shandian/SubtitleTranscriber.swift)、[滚动字幕](../Sources/Shandian/RollingSubtitlePlayback.swift) | [时间与音乐标记](../Tests/ShandianTests/SubtitleTimingAndMusicTests.swift)、[滚动时间](../Tests/ShandianTests/RollingSubtitlePlaybackTests.swift) |
| 专名、分段、返回编号和局部重译 | [翻译主流程](../Sources/Shandian/SubtitlePolisher.swift)、[专名匹配](../Sources/Shandian/SubtitleTerminology.swift) | [编号、断句与长句](../Tests/ShandianTests/SubtitlePolisherTests.swift)、[名称拼写](../Tests/ShandianTests/SubtitleTerminologyTests.swift) |
| 跨句借词、数字与单位、阅读速度 | [复核规则](../Sources/Shandian/SubtitleReviewEvidence.swift)、[阅读目标](../Sources/Shandian/SubtitleStyleStandard.swift)、[输出提示](../Sources/Shandian/SubtitleExportCaution.swift) | [漏译与串句](../Tests/ShandianTests/SubtitleReviewEvidenceTests.swift)、[数值复核范围](../Tests/ShandianTests/SubtitleExportCautionTests.swift) |
| 在线候选与已匹配字幕的区别 | [影视字幕匹配](../Sources/Shandian/MovieSubtitleLookup.swift) | [候选列表](../Tests/ShandianTests/SubtitleDiscoveryTests.swift)、[版本和轨道匹配](../Tests/ShandianTests/MovieSubtitleLookupTests.swift) |
| 双语 ASS 转 SRT、重译归档与人工修改保护 | [视频菜单](../Sources/Shandian/MainView.swift)、[导出与任务状态](../Sources/Shandian/DownloadStore.swift) | [剪辑用 SRT](../Tests/ShandianTests/EditingSRTTests.swift)、[重译历史](../Tests/ShandianTests/SubtitleRetranslationHistoryTests.swift) |
| 密钥启用、助手提交与回执 | [授权与存储](../Sources/Shandian/SubtitleCredentialStore.swift)、[助手状态](../Sources/Shandian/MCPSubtitles.swift) | [助手测试](../Tests/ShandianTests/MCPSubtitlesTests.swift)、[候选版实片测试入口](../Tests/ShandianTests/RC1SubtitleEvidenceTests.swift) |

## English summary

Use local Whisper to transcribe speech when no usable captions are available. For translation, try a short sample with an online provider such as DeepSeek Flash if the captions may be shared and API charges are acceptable. Local Ollama avoids sending captions to a cloud translator.

On an Apple M2, local Qwen3 8B produced 19 bilingual ASS cues from a 65-second NASA excerpt in about 22.4 seconds. The source text and timing were retained, but spot checks found a neighboring cue translated too early and repeated. In separate development runs on a roughly 20-minute source, DeepSeek Flash took 8.94 seconds (22 of 24 sampled cues met the review criteria, 2 had minor issues); a warm local run (exact model not recorded for that run) took 175.10 seconds and produced 254 bilingual cues out of 255. Versions, caching and concurrency differed, so these times do not establish a speed ratio. Those timings do not include downloading, speech transcription or burning subtitles into video.

To compare models, use the same caption track, record model and app versions, warm-up and concurrency, and measure transcription, translation and export separately. Assess names, numbers, meaning and cue timing; count only reviewed cues when reporting quality.

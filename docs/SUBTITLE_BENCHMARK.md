# 闪电字幕：小样本复核与已知限制

[字幕怎么用](SUBTITLES.md) · [翻译原理](#翻译是怎么做的) · [逐句复核示例](#三句一组怎么查) · [实现和测试](#实现和测试依据) · [English](#english-summary)

> 这是开发期间的两组小样本记录，不是正式安装包的准确率测试。为便于复核，下面分别说明做了什么、哪些结果可比、还有哪些错误。

## 对照方法

四类材料：口播、采访、教程、片段。冻结 92 条共同初译及原时间轴，提前为其中 26 条设立人工判据，其余 66 条不下人工质量结论。A 为 Qwen3 8B 本机初译后的本地复核；B 以同一份 A 为起点，只将预筛的 12 条送 DeepSeek Flash 二次复核。这是独立测试工具半自动复核，不是 App 会自动串联两种模型。

| 从同一份初译比较 | 修对 | 原本正确却被改坏 | 仍错 | 等待查证 |
| --- | ---: | ---: | ---: | ---: |
| 本地复核 | 1 | 0 | 21 | 1 |
| 已复核后追加定向云端核对 | 4 | 0 | 18 | 1 |

另外 3 条符合判据且两组均保持正确。本地组另有 1 条原本已错、复核时又增加串句，不在「原本正确却被改坏」列。示例：能恢复上下文中的专名，也可能漏掉表示上限的措辞；源听写有歧义时不能凭空确定。工程目标是改善更多常见错误并保留原轨，不是承诺零错误。

本地复核四组串行 68.65 秒，云端增量四组并行墙钟 1.13 秒。不含预先已有的初译、素材准备和人工检查，不能把数字当作整片翻译时间，也不能用来比较两家模型总体快慢。未把云端估价当实际账单，不公开报价。

## 1.0 候选源码的本机短片实测

- 环境：Apple M2，候选源码的隔离测试进程，Ollama Qwen3 8B。没有调用云端服务。签名安装包另外核验了 stdio 工具清单；下列翻译使用同一套候选字幕处理代码，不等于在实际播放器里点验。
- 样片：[NASA · Ask a Climate Scientist: Food Production](https://svs.gsfc.nasa.gov/11356/) 的开头约 65 秒，使用英文原轨。19 条原字幕生成 19 条双语 ASS，核对后英文和每条起止时间不变，原片和英文字幕副本的校验值也不变。开始到产出约 22.4 秒，不含视频下载或人工校对。
- **生成与对齐验证通过，语义没有全过。** 开头两条人工核对对齐；约 00:34 的一处短句借用了相邻句的意思，00:42–00:48 另有一句话被提前译出后又重复出现。这是小样本观察，不是总体质量评分，也不代表所有片源或服务商。
- 同一代码还在合成单句样本上通过了任务提交、重复编号保护、状态完成和双语文件输出，单次工具链运行约 20.8 秒。两个运行的内容、时长和模型冷热状态不同，不用来做速度排名。
- 这次短片测试不覆盖长片中断续跑、不同云端模型或各播放器自动选轨。

已知限制：音频识别错误会传递到翻译；字幕时间轴或叠加轨不能仅凭截图判定；不同播放器可能选不同外挂轨；未核实的整片成功率不对外承诺。

## 翻译是怎么做的

以下是 **macOS 1.0.0 源码中的处理方法**。上面两组记录用于说明如何观察效果，不表示所有处理分支都在这两组片子上跑过。

### 原声和原文先分清

同一句话没译对，先听原声，再读原字幕，最后看中文。原声说的是产品名，自动字幕却听成了人名，换个翻译模型也未必能补救。测试翻译时固定同一份原文；测试听写时才换语音模型，分开记错在哪里。

- 有可用文本时先用文本。同目录已有中文字幕且与外语原轨对得上时，可以直接配成双语，不一定需要调用翻译模型。不能因为片名一样就把两条轨逐行拼在一起。
- 缺少可用文本时，已配置的本机转写会用 FFmpeg 提取第一条音轨，转为单声道、16 kHz 的临时音频，交给 whisper-cli。支持词级时间信息时，程序用它调整起止时间并参考停顿断句；没有有效词级信息就退回段落时间。
- 若语音里有解说、背景歌或两个人抢话，先确认听的是哪条音轨。自动识别可能听错、漏字或重复。翻译模型接到的是这份听写文本，不是另一遍独立听写。

### 时间轴由谁决定

自动字幕经常逐字往外滚。假设画面先后出现「We need」「We need to check」「to check the audio」。把三行各翻一次，观众就会反复看到同一截话。处理时会识别滚动重复、整理残句；某些英文滚动字幕还能结合本机语音时间信息重新对齐。有意重复的台词、不同说话人的回应则要尽量保留。

这里有两套时间：**取回时的原始时间**，以及**整理后交给翻译的时间**。清理重叠、去掉单独的音乐标记、合并滚动碎片或按音频重新对齐，都可能改变前者。进入翻译后，模型只交回与编号对应的文字；程序把文字放回整理好的时间位置。无效编号、缺项或重复编号不能简单让后面的译文依次往前挪。个别句子可能保留原文。

因此，滚动字幕整理后条数不同不一定是漏译；反过来，条数、起止时间一模一样，也不能证明每句中文都出现在了正确的时刻。前面 NASA 样片的两处问题就属于后者。

### 名称怎么保持一致

例如一段教程里先讲一个软件，几分钟后只说缩写，最后才提具体版本号。分段翻译时，后面的模型请求未必见过开头。闪电会从全片找出反复出现的名称、品牌、缩写和版本等候选词，供不同批次参考。

- 本机翻译主要使用程序提取的候选词。部分英文新品介绍中，标题和字幕反复出现的近似拼写能提供纠错线索。不能单凭标题把一个相似的人名全片替换。
- 在线翻译非中文原轨时，如果整理后有至少 45 条字幕，又没有可复用的术语表，闪电会尝试向所选服务额外请求一份术语表。45 至 60 条时取全部条目；超过 60 条则分 6 处各取 10 条。模型会结合标题和全片候选词，提炼人名、产品名、版本号和疑似听写错误。**抽样用于准备术语表，正文仍按批次翻译。** 这一步也可能产生服务费用。
- 术语表是提示，不是最终审校。人名首次出现、同一个词改作别的意思、版本号只差一位时，最好回看画面里的拼写或原作者提供的资料。

### 长句为什么容易串到下一条

按固定条数硬切，会把一句话切在半中间。闪电在接近目标条数时优先找停顿和句末标点；普通分批时，可带上前后各最多三条原文作参考。遇到双人对白，会单独处理并限制把后面的说话人带进当前段。某些重组过的滚动字幕会按条处理，不套用相同的前后文。

上下文只能帮助理解代词、名称和半句话。比如上一条只说「结果要到」，下一条才说「星期五才能公布」。如果第一条中文已经把星期五说出来，第二条又说一遍，读起来或许通顺，看视频却会提前泄露信息。核对时不要只读一页连起来的译稿。

### 哪些地方会再译一次

初译后，程序会检查可疑句子，例如原文很长、译文只剩一个字；原文不同、相邻两句中文却完全相同；金额变了；下一句的数字提前出现；或字幕长到在这几秒里读不完。对于部分英文表达，还会检查上限、下限、季节、专名等信息是否丢失。

1. 先扫描整条字幕轨，再按风险挑有限数量的句子。片尾的明显漏译有机会排在开头的排版问题之前。这里是规则筛查，不能识别所有语义错误。
2. 初译有可用结果且服务没有报错时，才进入这轮定向复核。本机可以重译单条；在线服务可能重发可疑句所在的**整批**，同批的可疑句共用一次返回，再分别判断是否采纳。它不会因为一行有疑问就自动把整片送给第二家服务。
3. 失败后的手动「重试 AI 翻译」和自动复核不同。程序可以复用已记录的完整批次，但要核对服务、模型、原文、时间和分批方式等条件。改过原文或换过模型后，不要假设一定能从某一秒续上，也不要把重试当成免费操作。

### 排版为什么也要复核

简体中文以每行 16 字、成人每秒 9 字为阅读目标。比如一个镜头只停两秒，中文有 24 个可见字，每秒要读 12 个字。把它折成两行能解决行宽，却没增加阅读时间。这时先考虑精简重复语气词，保留否定、单位、数量和关键条件，不要为了压字数把「最多」删掉。

这些是闪电自己的排版目标，不是平台交付认证。很长的专名、网址、连续对白和画面上的标题都需要在目标播放器里检查。「建议核对字幕」是提醒，不是逐句错误清单。没有提醒也不能省去审片。

## 三句一组，怎么查

下面是为说明问题编写的例句，不是片源台词或某个模型的实测结果。

| 时间 | 原文 | 一种可读的译法 |
| --- | --- | --- |
| 00:10–00:12 | In version 2.1, | 在 2.1 版里 |
| 00:12–00:15 | you can export up to 20 files, | 一次最多能导出 20 个文件 |
| 00:15–00:17 | not 20 folders. | 不是 20 个文件夹 |

把这三句连起来播放，依次看四件事：

1. **听写：** 画面上的版本号和原声真的是 2.1 吗？如果原文写成 2.0，应先纠正源文本。
2. **语义：** 「最多能导出 20 个」和「能导出 20 个」不是同一个承诺。最后一句的「不是」和「文件夹」都要留。
3. **时间：** 00:10 只说了版本号，中文就不该先出现「20 个文件」。若只有中文提前，看是否借用了下一条；中外文一起提前，则先查原轨和音源。
4. **阅读：** 正常速度放一遍，再暂停核对数字与单位。若上下两条原文有意重复同一个数字，不要机械删重。

如果整片都差同样的半秒，先核对字幕对应的片源版本和播放器延时；如果开头准、越往后越偏，比较片长、剪辑点和时间基准。用整体平移去修局部串句，反而会把原本对齐的地方也移错。

## 如何自己做一次可比较的复核

1. 选择有权处理的小段素材，保留原视频和原字幕。挑一段连续口播、一段双人插话、一段带数字或产品名的教程。优先把最容易错的句子和判据写下来，再看模型输出。
2. 每组用独立文件夹，放同一份原片、原轨和相同的文件名。别把上一轮的双语 ASS、匹配的中文轨或隐藏备份复制进去，以免直接复用旧结果。只想比翻译时，两组都用同一份人工核对过的原文。
3. 每次只换一个变量。记录应用版本、服务和模型、输入轨来源、模型是否已加载、开始与结束时刻。需要比较速度时，分别记下载、转写、初译和人工检查；没有分段计时就标为总耗时。
4. 同时保留初译和复核后的文本。按事先写下的判据分为「修对、改坏、仍错、保持正确、待查」，不要只展示改好的例子。若只拿到最终版，就只评价最终版，不推测中间改过几次。
5. 在播放器里抽看开头、中间和末尾，再专看人物换话、长句跨段、数字、否定和静音后开口的位置。要交片时，最后在目标设备上看一次输出文件。

可以用一行记录一个问题：

| 片段与时间 | 原声或画面证据 | 原文 | 译文 | 错在哪儿 | 人工结论 |
| --- | --- | --- | --- | --- | --- |
| 教程 00:12 | 说的是上限 | up to 20 files | 20 个文件 | 漏了「最多」 | 仍错，补上限制条件 |

上面这行也是示例。若要公开反馈，请用自制例句或可公开的小片段，不要提交片库路径、未授权字幕或密钥。

## 实现和测试依据

以下链接便于复查实现和测试用例。**测试文件说明检查了什么，不等于已在你的 Mac 上跑过，也不等于所有真实片源都能通过。**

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

The isolated Apple M2 test used local Ollama Qwen3 8B. A 65-second NASA excerpt produced 19 bilingual ASS cues in 22.4 seconds, with the English text and cue times unchanged. Manual spot checks found meaning shifted between adjacent cues later in the clip. This verifies artifact delivery and text timing in this sample, not translation accuracy across a full video or player compatibility.

The separate 92-cue comparison used a fixed first draft, with human criteria for 26 cues only. Twelve selected cues received an extra cloud review in an independent tool. The two stages had different workloads and concurrency. Their times are not a provider speed ranking. Shandian does not automatically send local translations to a second provider.

Compare translations against the same source, listen before and after each cue, and check names, negations, units and speaker changes. Source cleanup can change cue boundaries before translation. Even a perfectly timed file can contain a sentence translated one cue too early.

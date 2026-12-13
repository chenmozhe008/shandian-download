# 双语字幕指南 · macOS

[English](#english) · [按提示排查](#按提示排查) · [翻译方法与实测](SUBTITLE_BENCHMARK.md) · [Agent 接入](AGENT.md)

**已经有视频，想把字幕压进画面？** 在闪电的「已完成」里右键视频，选「导出带字幕视频」。如果提示「未找到视频处理组件」，到 **设置 → 下载 → 视频解析与合并组件 → 一键补齐组件**，确认 FFmpeg 就绪，再回到原视频重试。已有可用的外挂字幕就不用重新翻译，也不用下载语音模型。

## 先选你要的结果

| 你手里有什么 | 想做什么 | 从这里开始 |
| --- | --- | --- |
| 一条视频链接 | 只要原文，不用 AI | 新建下载，选「下载原字幕」。只取已有字幕，不从声音听写 |
| 有英文字幕的教程 | 一边看中文，一边对照英文 | [选翻译服务](#选翻译服务)，再选「生成双语字幕」。不必先装 Whisper |
| 只有人声，没有可用字幕 | 从零生成双语字幕 | [装本机转写](#没有原字幕时配置本机转写)，再选翻译服务。转写负责听，翻译负责译 |
| 已下载的视频 | 补翻、重译或换模型 | [右键处理已有视频](#已经下载好的视频)，不用再下一遍 |
| 一份双语 ASS | 在播放器里看、导入剪辑软件或发给别人 | [选 ASS、SRT 或带字幕视频](#观看剪辑和分享) |
| 一个支持本机 MCP 的助手 | 让助手跟进到字幕文件生成 | [把任务交给助手](#把任务交给助手) |

以下按 **macOS 1.0.0** 的界面说明。只处理有权获取和使用的内容。网站能播放某个视频，不代表能取到它的字幕。

## 从链接开始

1. 点「新建下载」，粘贴**一条具体视频的链接**。点「下一步」，在确认框里找到「字幕」。如果粘贴后直接开始下载，下次先打开「设置 → 下载 → 新建任务时显示确认框」。多条链接、频道页、整个播放列表和普通直链不一定有这组选项。
2. 按需要选一项：
   - **不下载 → 立即下载**：只是不另取字幕，不会抹去画面里已有的字。
   - **下载原字幕 → 下载含原字幕**：不调用翻译模型。若「设置 → 视频字幕 → 基础字幕处理」中的「清理自动字幕重叠与断句」已打开，可能会去掉滚动重复、重新断句。需要逐字核对原文件时，先保留原始副本。
   - **生成双语字幕 → 下载并生成字幕**：先用已有字幕；没有可用文字时，才尝试用已配置的本机转写生成原文。外语视频通常是中文在上、原文在下；明确给中文视频选这项时，会尝试保留中文、补上英文。
3. 若显示「暂时无法确认原字幕」，下载时还会再试。若已确认没有可下载的原字幕，「下载原字幕」不可选。想继续生成双语，点「前往视频字幕设置」检查转写和翻译两项。
4. 视频下好后，到「已完成」看**同一张视频卡片**。如果还显示转写或翻译进度，字幕就没做完。等出现字幕结果，再右键「在访达中显示」，核对文件。

**举例：** 一段英文教程已经有英文字幕，只想在电脑上对照学习。选本机 Ollama 或已启用的在线服务，下载时选「生成双语字幕」。打开视频后若只有英文，先在播放器的字幕菜单里选同名的 `.zh-en.ass`，别急着再翻一遍。

## 已经下载好的视频

在闪电的「已完成」里只选中**一条**还在原位置的视频，右键看菜单：

- 第一次做：开着双语选项时，通常是「AI 翻译（中外双语）」。想只出中文，可在「设置 → 视频字幕」关闭「外语视频默认生成中外双语字幕」，再确认菜单显示「AI 翻译成中文」。新建任务明确选的「生成双语字幕」仍按双语处理。
- 上次没完成：选「重试 AI 翻译」。已有译文想换模型：先在设置里选好模型，再看右键菜单中的服务名称，选「重新 AI 翻译」。在线重译可能再次计费。
- 如果提示已有内嵌简体中文字幕：只想看中文可直接在播放器选原轨，或点「导出原中文字幕」。需要双语才选「继续翻译」。

**闪电从哪儿找原文？** 会检查已有备份和同目录同名的外挂字幕，如 `示例.mp4` 旁的 `示例.en.srt`、`示例.en.vtt` 或 `示例.ass`。没有可用外挂时，可尝试抽取视频内可读取的文字轨。画面里已经印好的字、图片字幕轨，不是可直接提取的对白文本。语音转写识别的是声音，不能靠它识别无声画面里的字。

如果手上另有一份与原视频匹配的英文 SRT，先复制一份到视频旁，按上面的方式命名。已有原文备份时，重译会优先读备份；不要只改一份译文，就期待它被当成新原文。

**查找在线字幕**和翻译是两件事。部分带片名、年份或集数、清晰度和发行信息的文件，右键可见「查找在线字幕…」。这里只列候选，点「打开来源页面」查看，同名不保证时间轴相同。另有自动匹配流程：符合命名等条件的影视文件，处理时可能按片名及年份或集数联网查找，并核对版本与时间轴后复用已有中文字幕。因此，选本机模型是指翻译在本机运行，不能据此判断所有功能都不联网。

## 选翻译服务

打开 **设置 → 视频字幕 → AI 字幕翻译与校对**，开启「在任务中提供 AI 字幕校对与翻译」。只下载视频或原字幕不必开启。下面两条路选一条即可，装了本机模型也不必再买在线服务。

### 本机翻译

1. 在「翻译服务」选「本机 Ollama」。未运行时点「安装指引」，按页面提示安装并打开 Ollama，回来点「重新检测」。
2. 看到「Ollama 已连接」后，在模型列表选一个已安装的模型，或点「下载」。等模型标记为「当前使用」。**连上 Ollama 不等于已经装好模型。**
3. 保持 Ollama 运行，先试一段自己熟悉的对白。模型下载需要网络和磁盘空间；本机翻译不把字幕发给云端 AI 服务，耗时取决于电脑和模型。如果同时在剪辑或渲染，先用短片确认速度和内存占用。

### 在线翻译与密钥

1. 在「翻译服务」选择要用的服务商，如 DeepSeek。用自定义接口时，先核对接收数据的地址。只在闪电里填写该服务的 **API 密钥**，不要填 Mac 登录密码，不要发到聊天、截图或 GitHub。
2. 新密钥点「设置密钥」，粘贴后点「启用密钥」。已有保存的密钥，点「启用已存密钥」。看到「本次已启用」就不用再点了。
3. 若还没选模型，可先「获取模型」，或按服务商提供的名称手动填写。选中模型后点「测试连接」。**「已获取模型列表」不代表测试通过**；看到「连接测试成功」并核对模型名称，才说明这次短请求成功。换服务、接口或模型后重新测试。
4. 在线测试和翻译都可能计费。翻译时，密钥和字幕文本直接发给所选服务，可能带上从视频文件名取出的标题来辨认专名，不发送视频文件。处理保密素材前也要留意文件名、字幕内容和服务商的数据政策。

| 操作 | 对后续使用的影响 |
| --- | --- |
| 不勾「记住在这台 Mac」 | 新填的密钥只用于这次打开闪电，退出后要重新输入；不会因此删除原来保存的密钥 |
| 勾选「记住在这台 Mac」 | 将密钥保存在这台 Mac 的系统钥匙串，macOS 可能请求授权。下次打开闪电需主动启用 |
| 提示时选「跳过在线翻译」 | 不进行这次在线翻译；仍可下载视频和能取得的原字幕。之后在设置中启用密钥，再从原视频重试 |
| 「管理密钥 → 暂停本次使用」 | 停用该服务的新翻译，临时密钥会清除，已存密钥保留；已经发送的请求无法撤回 |
| 「管理密钥 → 删除已存密钥…」 | 删除本机为当前服务保存的密钥并停用本次授权。若密钥泄露，还要到服务商处作废它 |

## 没有原字幕时配置本机转写

在 **设置 → 视频字幕 → 无字幕视频语音转写（本地 Whisper，可选）** 看三项状态，缺哪项补哪项：

| 状态 | 用途 | 怎么补 |
| --- | --- | --- |
| ffmpeg | 从视频取出音频，也用于合并音视频和导出带字幕视频 | **设置 → 下载 → 视频解析与合并组件 → 一键补齐组件**。等校验结束，确认 FFmpeg 已就绪 |
| whisper-cli | 在本机把语音识别成文字的程序 | 检测到 Homebrew 且缺该程序时，可点「一键安装 whisper-cli」。没有按钮时先核实程序是否已安装、闪电是否检测到 Homebrew |
| 语音模型 | 给上面的程序用，不是 Ollama 的翻译模型 | 选一个预设点「下载」，等它变成「当前使用」。已有多个模型时点整行切换，暂停后可点「继续下载」 |

设置中列出轻量版、均衡版、旗舰版。第一次只想验证流程，可以先试轻量版；采访里专名多，可选同一小段对比不同模型，重点听人名、数字和静音后的第一句。不要把模型大小当作准确率。

三项就绪后，**还要选好翻译服务**。回「已完成」右键原视频发起翻译。程序读取第一条音轨，如果它是解说、配乐或其他语言，先核对音源。没有音轨、纯音乐或听不清的对白，都可能得不到有效字幕。

## 观看、剪辑和分享

| 目的 | 选择 | 你会得到什么 |
| --- | --- | --- |
| 自己看，能开关字幕 | 双语 ASS 外挂 | 如 `示例.zh-en.ass`，含中外文及排版。视频与字幕一起存放；播放器未自动选对时，手动载入 ASS |
| 剪辑、逐句改字、调时间 | 右键「导出剪辑用 SRT…」 | 从匹配的**双语 ASS** 另存文字和时间，默认 `SRT 字幕/示例（剪辑用）.srt`。不带字体、字号、颜色和定位，不改原 ASS |
| 给别人一份打开就有字的视频 | 右键「导出带字幕视频」 | 在原视频旁生成 `示例（带字幕）.mp4`，重名会加序号。字幕已经压进画面，不能关闭，原视频不改 |

**压制前先看一遍。** 压制会重新编码视频，耗时并额外占用磁盘，不是往原视频里加一条可开关的轨。闪电会优先选同名双语 ASS，播放器里手动选过的轨不一定就是压制用的轨。如果改过「SRT 字幕」子文件夹里的剪辑副本，改动**不会自动同步**回 ASS。要用剪辑后的版本，请在剪辑软件中导入修改过的 SRT，再输出成片。

## 重试与恢复

- **想换一版译文：**「重新 AI 翻译」从原文出发。完整成功后，原来由闪电管理的译文会归档到视频旁的 `字幕历史/视频名/`。如果重译不完整、原文丢失或检测到现有字幕被手工编辑，先看提示，不要直接覆盖。
- **想看上一版翻译：** 到「字幕历史」查找，先在播放器中手动载入那份字幕比较。它和「恢复原字幕」不是同一件事。
- **想恢复处理前的原文：** 有隐藏备份时，右键会出现「恢复原字幕」。恢复会把备份写回原文件位置，并清理闪电生成且未被编辑过的相关输出。**想保留当前译文或手改的原文，先另存一份。** 部分下载的英文原轨也可能被整理到「原文字幕」子文件夹。搬动工程时建议复制整个视频文件夹，保留隐藏备份。

## 按提示排查

| 看到的现象 | 先做这一步 |
| --- | --- |
| 视频已完成，字幕还没有 | 看原卡片是否还在转写或翻译。若已结束，区分「没有原字幕」「未检测到可转写的对白」与「服务未配置」 |
| 「未找到视频处理组件，无法导出带字幕视频」或合并音视频缺 FFmpeg | 到**设置 → 下载 → 视频解析与合并组件**补齐 FFmpeg。仅缺此项时不用重装翻译模型；补齐后重试原操作 |
| 下载还在解析网站就失败 | 同一设置页查看 yt-dlp 和 Deno / Node 状态。解析、站点权限、网络和字幕翻译是不同环节，不要先换翻译密钥 |
| 「导出带字幕视频」没有出现或导出失败 | 单选实际存在的视频；确认旁边有同名可读的字幕、目标目录可写、磁盘空间足够。已装 FFmpeg 仍失败时，保留原片和 ASS，另查字幕滤镜或音视频格式兼容性 |
| 找不到「导出剪辑用 SRT…」 | 检查原视频旁是否确有匹配的双语 ASS。仅有英文 SRT、中文单语轨或内嵌字幕时不会显示这个转换入口 |
| 画面上有两层字，或只显示英文 | 在播放器里关闭多余的轨，手动选双语 ASS。带硬字幕的 MP4 不要再叠加同一份外挂 |
| 「未检测到运行中的 Ollama」或缺模型 | 先打开 Ollama，再「重新检测」，确认所选的具体模型已下载；Whisper 就绪不能代替这一步 |
| 在线服务拒绝请求 | 401 先核对密钥和接口；403 查模型访问权限；402 查余额与用量限制；429 请稍后再试。不要连续重提整片 |
| 「部分字幕已完成 AI 处理，其余保留原文」 | 先保留已有结果，排除服务或网络故障后右键重试。部分译文能播放，不代表每句都译完了 |
| 「建议核对字幕」或感觉译文提前了 | 同时看前一句、当前句和下一句。检查原声、原字幕、中文三者，按[复核示例](SUBTITLE_BENCHMARK.md#三句一组怎么查)区分听写、翻译和时间轴问题 |

仍无法解决？反馈时请写明 macOS 与闪电版本、在哪一步失败、看到的原话，以及字幕是网站原轨还是语音转写。下载失败可在「关于 → 反馈」查看是否有可导出的脱敏诊断；单独的字幕问题不一定出现在下载失败摘要里。公开前检查文件，别附密钥、私人链接、完整路径或未获授权的字幕。

## 把任务交给助手

打开「设置 → Agent 工具 → 复制配置指令」，交给支持本机 MCP 的助手。按指令**保留已有配置，只合并闪电这一项**，重连客户端后先请助手检查字幕配置。密钥和模型仍在闪电里配置，不要发给助手。见[接入步骤和工具清单](AGENT.md)。

> 给这个已下载的视频生成中英双语字幕，沿用我在闪电里选的服务。不要重复下载。等字幕处理结束，告诉我字幕文件在哪儿，有没有未译完的部分。

给一个支持的视频站链接，或一个本机可读视频的完整路径，二选一。找视频靠助手自己的搜索能力。分享路径前留意助手能看到文件名和任务信息。

- `subtitle_setup` 检查配置，按要求可打开设置；`configured` 不表示在线模型已经完成测试。工具不会替你安装模型、保存密钥或自动更换服务商。
- `translate_video` 提交双语任务。收到编号就用 `subtitle_task_status` 查这一笔，不要连续提交。`list_video_downloads` 可查看最近 30 条视频站任务，不是所有本机文件的清单。
- `videoStatus: done` 只说明视频已就绪。`status: finished` 后再看 `subtitleStatus`：`done` 表示有可读的双语 ASS，`partial` 表示有文件但结果有警告，`skipped` 表示跳过，`not_produced` 表示没有可交付的双语文件。还要核对 `subtitlePath` 和 `message`。下载失败时字幕可能是 `not_started`。
- 当前字幕工具不提供压制视频、导出剪辑 SRT 或恢复原字幕的命令，这几步请用闪电里的右键菜单。

## English

This guide covers **Shandian 1.0.0 for macOS**. Use content you have permission to access.

1. **For one supported video link**, select no subtitles, original captions, or bilingual subtitles. Original captions do not call an AI translator. Optional local cleanup may remove rolling duplicates and change line breaks. Batches, channel pages and ordinary file links may not offer these choices.
2. **If captions exist**, choose a translator in **Settings → Video Subtitles**. For local translation, start Ollama, recheck the connection, download a model and select it. For cloud translation, enable your provider's API key, choose the model and test the connection. Getting a model list alone does not verify a model.
3. **If there is speech but no usable text**, check FFmpeg, whisper-cli and a selected speech model in the local Whisper section. A translation model alone cannot transcribe audio. Whisper reads the first audio stream. It does not extract words printed on the image. The app can also use supported embedded text tracks and matching subtitle files beside the video.
4. **Watch the completed video entry** for transcription and translation progress. For an existing video, right-click that entry to translate or retry without downloading again. Repeating a cloud translation may incur charges.
5. **For playback**, select the bilingual ASS manually if needed. **Export SRT for Editing** converts a matching bilingual ASS to text and timing without styling. Editing the exported SRT does not update the ASS. **Export Video with Subtitles** re-encodes a separate MP4 with permanent captions. If FFmpeg is missing, use **Settings → Download → Media Components → Install Missing Components**, then retry export on the original entry.
6. **Keep a copy before restoring.** A successful retranslation can archive the previous managed translation in `字幕历史/<video name>/`. Restoring the original writes the backed-up source back and can remove unedited generated tracks. It does not select the previous translation.
7. **Privacy:** a new key is session-only by default. Saving to macOS Keychain is optional. Cloud translation sends the key, subtitle text and possibly the video title to your selected provider, not the video. Tests and translations may cost money. Local translation does not send captions to a cloud AI provider. Matching movie releases may still trigger a separate online subtitle search using the title and year or episode.
8. **Using an assistant?** Follow the [MCP setup guide](AGENT.md#english). Do not paste API keys into chat. Submit one link or one readable local path. Poll the returned ID and check the subtitle status, file path and message separately from the video status.

Before publishing, listen across cue boundaries and check names, numbers, negation and timing. See the [sample results and limitations](SUBTITLE_BENCHMARK.md#english-summary).

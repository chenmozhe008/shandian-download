# 在闪电里使用双语字幕

适用于闪电 macOS 1.0。

## 给已下载的视频添加字幕

1. 打开「已完成」。找到视频，右键选择「AI 翻译（中外双语）」。
2. 等同一条视频的字幕处理结束，再播放。若只看到英文，打开播放器的字幕菜单，选同名的双语字幕。列表里没有这条字幕时，从视频所在文件夹手动载入同名的 `.zh-en.ass` 文件。

不必重新下载视频。若菜单显示「AI 翻译成中文」，到「设置 → 视频字幕」开启「外语视频默认生成中外双语字幕」。首次使用先[设置翻译](#首次设置翻译)。已经翻过一次，可选「重新 AI 翻译」；在线重译可能再次计费。

翻译已下载的视频时，视频留在原处。中英双语字幕完整生成后，闪电会把这次自动获取的英文原文保存在隐藏备份中。要单独拿到英文文件，右键选「导出英文原字幕…」，双语字幕会保留。已有的英文字幕和手工改过的文件不会自动收起。

## 下载视频时生成双语字幕

点「新建下载」，粘贴单条视频链接，在确认页的「字幕」中选择「生成双语字幕」。只想保留原文时，选「下载原字幕」，不会调用 AI 翻译。若粘贴后直接开始下载，可到「设置 → 下载」打开「新建任务时显示确认框」。

有可用的原字幕时，闪电会先用它。如果视频只有人声，需要[设置语音转写](#给没有字幕的视频添加字幕)。可获取的字幕因网站和视频而异。

## 首次设置翻译

到「设置 → 视频字幕」，开启「在任务中提供 AI 字幕校对与翻译」。

### 在线翻译

适合愿意联网、不想在电脑上下载和运行翻译模型的用户。在「翻译服务」选服务商，例如 DeepSeek。点「设置密钥」输入该服务的 API 密钥，选模型，然后点「测试连接」。以前保存过密钥的，可以点「启用已存密钥」。

密钥默认仅在本次打开闪电时有效。选择「记住在这台 Mac」才会存到系统钥匙串。测试和翻译可能计费。在线服务会收到密钥、字幕文字，以及可能用于辨认专名的视频标题，不会收到视频文件。跳过在线翻译，不影响下载视频和能取得的原字幕。

### 本机翻译

字幕不适合交给在线服务时，在「翻译服务」选「本机 Ollama」。先安装并打开 Ollama，回到闪电点「重新检测」，下载或选择一个翻译模型。设置完成后，字幕翻译在 Mac 上运行。首次下载模型需要联网，翻译速度取决于电脑和模型。

[本机与在线字幕翻译测试](SUBTITLE_BENCHMARK.md)

## 给没有字幕的视频添加字幕

打开「设置 → 视频字幕 → 无字幕视频语音转写」，确认 FFmpeg、whisper-cli 和语音模型都已就绪。FFmpeg 在「设置 → 下载 → 视频解析与合并组件」补齐；若设置里出现「一键安装 whisper-cli」，按提示安装。下载一个语音模型，确认显示「当前使用」。

语音转写从视频的第一条音轨生成原文。要得到双语字幕，还需设置一种翻译服务。画面中已经印上去的文字无法用这个功能提取。

## 导出字幕

- 在播放器里开关字幕：保留视频旁的双语 ASS。一起移动或分享视频时，也带上这份文件。
- 在剪辑软件里改字幕：右键选「导出剪辑用 SRT…」。SRT 只保留文字和时间。改动 SRT 不会改到原 ASS。
- 发给别人，打开就能看见字幕：右键选「导出带字幕视频」。闪电会另存一个 MP4，字幕不能关闭，原视频不变。

## 常见问题

### 视频下好了，怎么没有字幕？

在「已完成」查看原来那条视频。下载结束后，语音转写或翻译还可能在继续。如果任务已结束，先看是否有可用的原字幕；没有原字幕，再查语音转写。出现「部分字幕保留原文」时，先保留已生成的文件，检查服务或网络后再重试。

### 导出时提示缺少组件？

macOS 1.0 可到「设置 → 下载 → 视频解析与合并组件」补齐 FFmpeg，然后回到原视频重新导出。不用重装翻译模型。

### 能找回上一次翻译吗？

重译完成后，在视频旁的「字幕历史」找旧译文。「恢复原字幕」恢复的是处理前的原文，可能清理未编辑的生成字幕。要保留手工改过的字幕，先另存一份。

### 可以让助手翻译吗？

按[接入说明](AGENT.md)给助手添加闪电，然后交给它一条视频链接或本机文件路径。让助手等字幕处理完成，再给出文件位置。密钥在闪电里设置，不要发到聊天里。导出带字幕视频和剪辑用 SRT 仍在闪电里操作。

## English

For Shandian 1.0 on macOS.

### Watch a video with bilingual subtitles

In the completed list, right-click the video and choose bilingual AI translation. Open the video when subtitle processing finishes. If the player shows only the original language, select the bilingual track in its subtitle menu or load the matching `.zh-en.ass` file beside the video. There is no need to download the video again.

The video stays in place. Once Chinese–English translation finishes, Shandian keeps the English track it created in a hidden backup. Right-click the video and choose Export Original English Subtitles to save a copy without removing the bilingual track. Existing and edited English files stay visible.

To generate subtitles with a new download, choose bilingual subtitles in the confirmation window for the video. Choose original subtitles if you do not want AI translation.

### Set up translation

Open Settings → Video Subtitles. Use an online service if you prefer not to run a model on your Mac. Enter the provider's API key, choose the model and test the connection. Tests and translations may cost money. The provider receives the key, subtitle text and possibly the video title, not the video itself. Saving the key to macOS Keychain is optional.

To keep subtitle translation local, select Ollama, start it and choose a downloaded model. If the video has speech but no usable captions, set up FFmpeg, whisper-cli and a speech model as well. Local transcription reads the first audio track.

### Edit or share

Keep the ASS file for playback. Export SRT to edit the text and timing, or export a separate MP4 to make the subtitles permanent. If export reports that FFmpeg is missing in macOS 1.0, install it from Settings → Download → Media Components and retry.

[Translation tests](SUBTITLE_BENCHMARK.md#english) · [Agent setup](AGENT.md#english)

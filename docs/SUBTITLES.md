# 双语字幕指南 · macOS

1. 在「设置 → 视频字幕」配置本机模型或云端服务，再为单个视频选择「生成双语字幕」。已下载视频可以从右键发起，不用重下载。
2. 有可用原字幕时可直接翻译；没有时，已配置转写才尝试从音频生成。无可识别人声、转写不可用或翻译失败时，视频仍可下载。以实际字幕结果提示为准。
3. **观看：** 双语 ASS 可保留排版。若播放器打开时选了英文 SRT、内嵌轨或没显示字幕，请在播放器的字幕菜单选双语 ASS。不要把外挂字幕自动选中当作通用行为。
4. **剪辑：** 已完成视频有适用字幕时，右键选「导出剪辑用 SRT…」。默认另存到视频目录下的「SRT 字幕」子文件夹。SRT 以文字和时间轴为主，不保留 ASS 样式。需要把字幕直接压入画面时，选「导出带字幕视频」，原片不改。
5. 本机模型的翻译不向 AI 云端上传字幕；在线查找现成字幕是另一项网络功能。在线翻译把密钥和字幕文本直接发给你选的服务，可能附带视频标题，不发送视频文件。在线翻译和「测试连接」都可能计费。
6. **密钥：** 填服务商的 API 密钥，不是 Mac 密码。默认只在这次打开闪电时使用，退出后需重填。勾选「记住在这台 Mac」才保存到系统钥匙串。已有保存的密钥，可主动启用；暂停不会删除已保存的密钥。未配置或跳过时仍可下载视频和能取到的原字幕。

字幕可能保留原文或提示核对。人名、数字、否定句、跨句对齐和自动听写歧义值得优先看一眼，不能把自动检查当成逐句人工校对。参见[实测与限制](SUBTITLE_BENCHMARK.md)。

## English

Configure either a local model or a cloud provider in **Settings → Video Subtitles**. For one video, select bilingual subtitles during setup or use the completed-video context menu without downloading again. An available source track is preferred; configured speech recognition can help when no text track exists. Unavailable speech recognition or translation does not mean the video download failed.

Keep **ASS** for styled playback; select the bilingual track manually if the player prioritizes another track. Use **Export SRT for Editing** for text and timing without ASS styling. Use **Export Video with Subtitles** to create a separate copy with subtitles burned into the image. The original is unchanged.

Local AI translation does not send subtitle text to a cloud AI provider. Online subtitle lookup is a separate network feature. Cloud translation sends your API key, subtitle text and sometimes the title directly to the selected service, not the video. Both translation and connection tests can incur charges. A new key is session-only unless you opt into saving it in macOS Keychain. Skipping online translation does not block the video or available original captions. Inspect flagged lines, names, quantities and timing before publishing.

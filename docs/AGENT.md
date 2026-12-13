# Agent 快速开始 · macOS

闪电接收你或助手提供的链接，不负责搜索视频。助手能否找链接，取决于它自己的搜索能力。

安装并打开闪电，进入「设置 → Agent 工具 → 复制配置指令」，把指令交给支持本机 MCP 的助手。也可以在支持本机 stdio MCP 的客户端里手动添加名为 `shandian` 的服务：

- 命令：`/Applications/闪电全能下载.app/Contents/MacOS/shandian-mcp`
- 参数：留空
- 装在其他位置时，使用实际 App 内的同名程序。重连客户端后检查工具是否出现。

先让 Agent 做一个不创建任务的动作：「列出闪电当前正在下载的任务。」确认接通后，可说：「把这个我有权下载的链接交给闪电，告诉我实际进度。」翻译可说：「给这个已经下载的视频生成双语字幕，沿用我在闪电里选的服务，完成后告诉我字幕文件在哪。」先在闪电的「设置 → 视频字幕」配置需要使用的服务，不要把 API 密钥粘贴到对话。

| 做什么 | 工具 |
| --- | --- |
| 提交、查询、暂停和继续下载 | `add_download`、`list_downloads`、`pause_download`、`resume_download` |
| 查看最近的视频下载和字幕状态 | `list_video_downloads` |
| 翻译视频链接或已有文件（二选一） | `translate_video` |
| 按返回的任务编号查最终结果 | `subtitle_task_status` |
| 检查配置，或应用户要求打开字幕设置 | `subtitle_setup` |

视频下载完成不等于字幕完成。已收到任务编号时先查进度，不要重复提交。工具不删除记录或文件，也不保存密钥、安装模型或自动切换服务。第三方平台仍可能要求合规登录，个别视频分享链接需在浏览器页面打开。操作系统和客户端能否使用本机 MCP，要和普通聊天能力区分。

## English

Shandian accepts links supplied by you or your assistant. Finding a link depends on the assistant’s own search capabilities.

In Shandian, go to **Settings → Agent Tools** and copy the setup instructions for your MCP-enabled client. To configure it manually, add a local **stdio** server named `shandian`. Set the command to `/Applications/闪电全能下载.app/Contents/MacOS/shandian-mcp` with no arguments. Use the actual installation path if different. Reconnect and check that tools appear.

Try “List my active Shandian downloads” before submitting a task. Then try “Send this authorized download to Shandian and show the actual progress,” or “Translate this downloaded video using my Shandian subtitle settings and show the resulting subtitle file.”

Use the tool names in the table above. Video completion does not imply subtitle completion; poll the returned task ID before resubmitting. Configure providers in the app, not in chat. MCP does not delete files or records, store credentials, install models, or switch providers automatically. Cloud use can incur provider charges.

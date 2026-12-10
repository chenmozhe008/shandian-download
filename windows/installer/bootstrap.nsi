Unicode true
Name "${APP_TITLE}"
OutFile "${OUTPUT_NAME}"
Icon "icon.ico"
RequestExecutionLevel user
CRCCheck force
SetCompress off
SilentInstall silent
VIProductVersion "${APP_VERSION}.0"
VIAddVersionKey "ProductName" "Shandian"
VIAddVersionKey "FileDescription" "Shandian Windows Installer"
VIAddVersionKey "FileVersion" "${APP_VERSION}"
VIAddVersionKey "ProductVersion" "${APP_VERSION}"
VIAddVersionKey "LegalCopyright" "© 2026 cgeek"
!include "FileFunc.nsh"

Section
  ${GetParameters} $0
  StrCpy $2 0
  ClearErrors
  ${GetOptionsS} $0 "/S" $R0
  IfErrors unpack
  StrCmp $R0 "" 0 unpack
  StrCpy $2 1

unpack:
  ClearErrors
  InitPluginsDir
  IfErrors unpackError
  SetOutPath "$PLUGINSDIR"
  File "shandian-setup.exe"
  File "WebView2Loader.dll"
  File "payload.zip"
  IfErrors unpackError

  ClearErrors
  ExecWait '"$PLUGINSDIR\shandian-setup.exe" --payload "$PLUGINSDIR\payload.zip" $0' $1
  IfErrors launchError
  StrCmp $1 0 finished
  StrCpy $3 "child-exit"
  StrCpy $4 "安装程序异常退出，未能完成操作。"
  Goto reportError

unpackError:
  StrCpy $1 1
  StrCpy $3 "unpack"
  StrCpy $4 "安装包无法解包。请检查系统临时目录是否可用。"
  Goto reportError

launchError:
  StrCpy $1 1
  StrCpy $3 "child-launch"
  StrCpy $4 "已解包，但未能启动安装界面。"

reportError:
  IntFmt $5 "0x%08X" $1
  StrCpy $8 ""
  ClearErrors
  GetTempFileName $6 "$TEMP"
  IfErrors notifyError
  FileOpen $7 "$6" w
  IfErrors notifyError
  FileWrite $7 "Shandian ${APP_VERSION}$\r$\nStage: $3$\r$\nExit code: $5$\r$\n"
  FileClose $7
  IfErrors notifyError
  StrCpy $8 "$\r$\n诊断文件：$6"

notifyError:
  ; The outer wrapper is always silent. Only suppress this dialog when /S was requested explicitly.
  StrCmp $2 1 finished
  MessageBox MB_OK|MB_ICONSTOP "$4$\r$\n错误码：$5$8$\r$\n$\r$\n可先使用官方发布页的便携版，或在反馈时附上错误码。"

finished:
  SetErrorLevel $1
SectionEnd

Unicode true
!include "MUI2.nsh"
!include "nsDialogs.nsh"
!include "LogicLib.nsh"
!include "FileFunc.nsh"
!include "x64.nsh"
!include "WinVer.nsh"
Name "Steam 下载直连助手"
OutFile "dist\SteamDownloadBypass-Setup-4.2.0-x64.exe"
InstallDir "$PROGRAMFILES64\Steam Download Bypass"
InstallDirRegKey HKCU "Software\SteamDownloadBypass" "InstallRoot"
RequestExecutionLevel admin
SetCompressor /SOLID lzma
ShowInstDetails show
ShowUninstDetails show
VIProductVersion "4.2.0.0"
VIAddVersionKey /LANG=2052 "ProductName" "Steam 下载直连助手"
VIAddVersionKey /LANG=2052 "FileDescription" "Steam Download Bypass Setup"
VIAddVersionKey /LANG=2052 "FileVersion" "4.2.0"
VIAddVersionKey /LANG=2052 "ProductVersion" "4.2.0"
VIAddVersionKey /LANG=2052 "LegalCopyright" "Steam Download Bypass contributors"
Var SteamDir
Var ClashBase
Var CoreFile
Var PipeName
Var DataRoot
Var Dialog
Var SteamEdit
Var ClashEdit
Var CoreEdit
Var PowerShell
Var ResultFile
Var OptionsFile
Var InstalledOK
Var FilesStaged
Var UpgradeBackup
Var UpgradeSwitch
Var UpgradeRollbackAttempted
Var UpgradeRollbackOK
Var UpgradeLiveRestored
Var UpgradeRestorationMessage
Var FailureMessage
Var FailureReported

!define MUI_ABORTWARNING
!define MUI_CUSTOMFUNCTION_ABORT OnInstallerUserAbort
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_DIRECTORY
Page custom PathsCreate PathsLeave
!insertmacro MUI_PAGE_INSTFILES
!define MUI_FINISHPAGE_SHOWREADME "$INSTDIR\使用说明.txt"
!define MUI_FINISHPAGE_SHOWREADME_NOTCHECKED
!insertmacro MUI_PAGE_FINISH
!define MUI_UNCONFIRMPAGE_TEXT_TOP "Clash Verge 和它的内核完全退出时可离线卸载；仍运行时将在后台同步清理本工具排除项。请关闭设置弹窗，清理过程中不要启动或退出 Clash，也不要强制结束正在保存的进程。"
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_UNPAGE_FINISH
!insertmacro MUI_LANGUAGE "SimpChinese"

!macro WriteErrorToStderr
  DetailPrint "$R3"
  System::Call 'kernel32::GetStdHandle(i -12) p .r8'
  StrCpy $5 "$R3$\r$\n"
  StrLen $R9 $5
  IntOp $R9 $R9 * 2
  System::Call 'kernel32::WriteFile(p r8,w r5,i $R9,*i .r7,p 0)'
!macroend

Function EmptyResult
  FileOpen $R9 $ResultFile w
  FileWriteUTF16LE /BOM $R9 "[Result]$\r$\n"
  FileClose $R9
FunctionEnd
Function SaveOptions
  FileOpen $R9 $OptionsFile w
  FileWriteUTF16LE /BOM $R9 "[Setup]$\r$\n"
  FileClose $R9
  WriteINIStr $OptionsFile "Setup" "SteamDir" $SteamDir
  WriteINIStr $OptionsFile "Setup" "ClashBase" $ClashBase
  WriteINIStr $OptionsFile "Setup" "Core" $CoreFile
  WriteINIStr $OptionsFile "Setup" "Pipe" $PipeName
  WriteINIStr $OptionsFile "Setup" "UpgradeBackup" $UpgradeBackup
  StrCpy $UpgradeSwitch ""
  ${If} $UpgradeBackup != ""
    StrCpy $UpgradeSwitch '-UpgradeBackup "$UpgradeBackup"'
  ${EndIf}
FunctionEnd
Function RestorePreviousInstallation
  ${If} $InstalledOK == "1"
  ${OrIf} $UpgradeBackup == ""
  ${OrIf} $UpgradeRollbackAttempted == "1"
    Return
  ${EndIf}
  StrCpy $UpgradeRollbackAttempted "1"
  ; Always execute the extracted new manager: the installed manager and native
  ; executable may already have been replaced or may be restored by this call.
  SetOutPath "$PLUGINSDIR"
  Call SaveOptions
  Call EmptyResult
  nsExec::ExecToStack /TIMEOUT=600000 '"$PowerShell" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "$PLUGINSDIR\Manage.ps1" -Action RollbackUpgrade -InstallRoot "$INSTDIR" -Options "$OptionsFile" -UpgradeBackup "$UpgradeBackup" -Result "$ResultFile"'
  Pop $R0
  Pop $R1
  ReadINIStr $UpgradeRollbackOK $ResultFile "Result" "OK"
  ReadINIStr $UpgradeLiveRestored $ResultFile "Result" "LiveRestored"
  ReadINIStr $UpgradeRestorationMessage $ResultFile "Result" "Message"
  ${If} $R0 != "0"
    StrCpy $UpgradeRollbackOK "0"
  ${EndIf}
  ${If} $UpgradeRollbackOK == "1"
    DetailPrint "旧版本的文件和启动任务已恢复。备份保留在：$UpgradeBackup"
    ${If} $UpgradeLiveRestored != "1"
      DetailPrint "mihomo 实时配置尚未验证恢复，请保留备份并检查 Clash 状态。"
    ${EndIf}
  ${Else}
    DetailPrint "旧版本未能完整恢复。已保留现有文件和升级备份：$UpgradeBackup"
    DetailPrint "$UpgradeRestorationMessage"
  ${EndIf}
FunctionEnd
Function ReportInstallFailure
  ${If} $FailureReported == "1"
    Return
  ${EndIf}
  ${If} $FailureMessage == ""
    StrCpy $FailureMessage "安装未完成。"
  ${EndIf}
  Call RestorePreviousInstallation
  ${If} $UpgradeBackup != ""
    ${If} $UpgradeRollbackOK == "1"
      ${If} $UpgradeLiveRestored == "1"
        StrCpy $FailureMessage "$FailureMessage$\r$\n$\r$\n已恢复旧版本的文件、配置和启动任务。"
      ${Else}
        StrCpy $FailureMessage "$FailureMessage$\r$\n$\r$\n旧版本的文件和启动任务已恢复；mihomo 实时配置尚未验证恢复，请检查 Clash 状态。"
      ${EndIf}
    ${Else}
      StrCpy $FailureMessage "$FailureMessage$\r$\n$\r$\n旧版本未能完整恢复，现有文件已保留。$\r$\n$UpgradeRestorationMessage"
    ${EndIf}
    StrCpy $FailureMessage "$FailureMessage$\r$\n升级备份：$UpgradeBackup"
  ${EndIf}
  StrCpy $R3 $FailureMessage
  !insertmacro WriteErrorToStderr
  IfSilent +2
    MessageBox MB_ICONSTOP "$R3"
  SetErrorLevel 1
  StrCpy $FailureReported "1"
FunctionEnd
Function OnInstallerUserAbort
  ${If} $InstalledOK != "1"
  ${AndIf} $UpgradeBackup != ""
    StrCpy $FailureMessage "安装已取消。"
    Call ReportInstallFailure
  ${EndIf}
FunctionEnd
Function .onGUIEnd
  ${If} $InstalledOK != "1"
  ${AndIf} $UpgradeBackup != ""
    Call ReportInstallFailure
  ${EndIf}
FunctionEnd
Function .onInit
  ${IfNot} ${RunningX64}
    MessageBox MB_ICONSTOP "此安装包需要 64 位 Windows 10 或更新系统。"
    Abort
  ${EndIf}
  ${IfNot} ${AtLeastWin10}
    MessageBox MB_ICONSTOP "此安装包需要 Windows 10 或更新系统。"
    Abort
  ${EndIf}
  System::Call 'kernel32::CreateMutexW(p 0,i 0,w "Local\SteamDownloadBypassInstaller") p .r0 ?e'
  Pop $R1
  ${If} $R1 == 183
    MessageBox MB_ICONSTOP "另一个安装或卸载程序正在运行。"
    Abort
  ${EndIf}
  SetRegView 64
  SetShellVarContext current
  InitPluginsDir
  SetOutPath $PLUGINSDIR
  File /oname=Manage.ps1 "payload\Manage.ps1"
  File /oname=SteamDownloadBypass.exe "payload\SteamDownloadBypass.exe"
  StrCpy $PowerShell "$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
  StrCpy $ResultFile "$PLUGINSDIR\result.ini"
  StrCpy $OptionsFile "$PLUGINSDIR\options.ini"
  StrCpy $PipeName "auto"
  StrCpy $InstalledOK "0"
  StrCpy $FilesStaged "0"
  StrCpy $UpgradeBackup ""
  StrCpy $UpgradeSwitch ""
  StrCpy $UpgradeRollbackAttempted "0"
  StrCpy $UpgradeRollbackOK "0"
  StrCpy $UpgradeLiveRestored "0"
  StrCpy $UpgradeRestorationMessage ""
  StrCpy $FailureMessage ""
  StrCpy $FailureReported "0"
  Call EmptyResult
  nsExec::ExecToStack /TIMEOUT=30000 '"$PowerShell" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "$PLUGINSDIR\Manage.ps1" -Action Detect -InstallRoot "$INSTDIR" -Result "$ResultFile"'
  Pop $R0
  Pop $R1
  ReadINIStr $SteamDir $ResultFile "Result" "SteamDir"
  ReadINIStr $ClashBase $ResultFile "Result" "ClashBase"
  ReadINIStr $CoreFile $ResultFile "Result" "Core"
  ReadINIStr $DataRoot $ResultFile "Result" "DataRoot"
  ${GetParameters} $R0
  ${GetOptions} $R0 "/STEAMDIR=" $R1
  ${IfNot} ${Errors}
    StrCpy $SteamDir $R1
  ${EndIf}
  ${GetOptions} $R0 "/CLASHDIR=" $R1
  ${IfNot} ${Errors}
    StrCpy $ClashBase $R1
  ${EndIf}
  ${GetOptions} $R0 "/CORE=" $R1
  ${IfNot} ${Errors}
    StrCpy $CoreFile $R1
  ${EndIf}
  ${GetOptions} $R0 "/PIPE=" $R1
  ${IfNot} ${Errors}
    StrCpy $PipeName $R1
  ${EndIf}
FunctionEnd
Function PathsCreate
  !insertmacro MUI_HEADER_TEXT "选择 Steam 和 Clash 路径" "自动检测的路径可以修改。此工具仅适用于 Clash Verge Rev。"
  nsDialogs::Create 1018
  Pop $Dialog
  ${If} $Dialog == error
    Abort
  ${EndIf}
  ${NSD_CreateLabel} 0 0 100% 12u "Steam 安装目录（包含 steam.exe）："
  Pop $R0
  ${NSD_CreateDirRequest} 0 15u 84% 12u $SteamDir
  Pop $SteamEdit
  ${NSD_CreateBrowseButton} 86% 14u 14% 14u "浏览..."
  Pop $R0
  ${NSD_OnClick} $R0 BrowseSteam
  ${NSD_CreateLabel} 0 39u 100% 12u "Clash Verge Rev 配置目录（包含 config.yaml）："
  Pop $R0
  ${NSD_CreateDirRequest} 0 54u 84% 12u $ClashBase
  Pop $ClashEdit
  ${NSD_CreateBrowseButton} 86% 53u 14% 14u "浏览..."
  Pop $R0
  ${NSD_OnClick} $R0 BrowseClash
  ${NSD_CreateLabel} 0 78u 100% 12u "Clash 自带的 mihomo 内核文件："
  Pop $R0
  ${NSD_CreateFileRequest} 0 93u 84% 12u $CoreFile
  Pop $CoreEdit
  ${NSD_CreateBrowseButton} 86% 92u 14% 14u "浏览..."
  Pop $R0
  ${NSD_OnClick} $R0 BrowseCore
  ${NSD_CreateLabel} 0 120u 100% 30u "安装后会为当前账户创建登录启动任务。$\r$\n请保持 Clash 运行并关闭设置弹窗；可保持后台或最小化状态，使用同一个管理员账户安装。"
  Pop $R0
  nsDialogs::Show
FunctionEnd
Function BrowseSteam
  nsDialogs::SelectFolderDialog "选择 Steam 安装目录" $SteamDir
  Pop $R0
  ${If} $R0 != error
    ${NSD_SetText} $SteamEdit $R0
  ${EndIf}
FunctionEnd
Function BrowseClash
  nsDialogs::SelectFolderDialog "选择 Clash 配置目录" $ClashBase
  Pop $R0
  ${If} $R0 != error
    ${NSD_SetText} $ClashEdit $R0
  ${EndIf}
FunctionEnd
Function BrowseCore
  nsDialogs::SelectFileDialog open $CoreFile "可执行文件 (*.exe)|*.exe"
  Pop $R0
  ${If} $R0 != ""
    ${NSD_SetText} $CoreEdit $R0
  ${EndIf}
FunctionEnd
Function ValidatePaths
  Call SaveOptions
  Call EmptyResult
  nsExec::ExecToStack /TIMEOUT=45000 '"$PowerShell" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "$PLUGINSDIR\Manage.ps1" -Action Validate -InstallRoot "$INSTDIR" -Options "$OptionsFile" -Result "$ResultFile"'
  Pop $R0
  Pop $R1
  ReadINIStr $R2 $ResultFile "Result" "OK"
  ${If} $R0 != "0"
  ${OrIf} $R2 != "1"
    ReadINIStr $R3 $ResultFile "Result" "Message"
    ${If} $R3 == ""
      StrCpy $R3 "无法完成安装检查，请确认路径和管理员权限。"
    ${EndIf}
    !insertmacro WriteErrorToStderr
    IfSilent +2
      MessageBox MB_ICONSTOP "$R3"
    SetErrorLevel 1
    StrCpy $R0 "1"
  ${Else}
    StrCpy $R0 "0"
  ${EndIf}
FunctionEnd
Function PathsLeave
  ${NSD_GetText} $SteamEdit $SteamDir
  ${NSD_GetText} $ClashEdit $ClashBase
  ${NSD_GetText} $CoreEdit $CoreFile
  Call ValidatePaths
  ${If} $R0 != "0"
    Abort
  ${EndIf}
FunctionEnd
Section "安装"
  AddSize 40000
  Call ValidatePaths
  ${If} $R0 != "0"
    Abort
  ${EndIf}
  ; PrepareUpgrade creates a complete backup before any installed file is
  ; overwritten and stops the old worker so its executable is not locked.
  Call EmptyResult
  nsExec::ExecToStack /TIMEOUT=600000 '"$PowerShell" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "$PLUGINSDIR\Manage.ps1" -Action PrepareUpgrade -InstallRoot "$INSTDIR" -Options "$OptionsFile" -Result "$ResultFile"'
  Pop $R0
  Pop $R1
  ReadINIStr $UpgradeBackup $ResultFile "Result" "UpgradeBackup"
  ReadINIStr $R2 $ResultFile "Result" "OK"
  ReadINIStr $FailureMessage $ResultFile "Result" "Message"
  Call SaveOptions
  ${If} $R0 != "0"
  ${OrIf} $R2 != "1"
    ${If} $FailureMessage == ""
      StrCpy $FailureMessage "无法准备升级备份，安装未继续。"
    ${EndIf}
    Call ReportInstallFailure
    Abort
  ${EndIf}
  StrCpy $FailureMessage ""
  ClearErrors
  SetOutPath $INSTDIR
  StrCpy $FilesStaged "1"
  SetOverwrite on
  File "payload\SteamDownloadBypass.exe"
  File "payload\Manage.ps1"
  File "payload\seed-domains.json"
  File "payload\ThirdPartyNotices.txt"
  File "payload\使用说明.txt"
  ; Retained with recovery data if installation rollback cannot finish.
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  ${If} ${Errors}
    StrCpy $FailureMessage "程序文件未能完整写入，安装已停止。"
    Call ReportInstallFailure
    Abort
  ${EndIf}
  Call EmptyResult
  nsExec::ExecToStack /TIMEOUT=600000 '"$PowerShell" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "$PLUGINSDIR\Manage.ps1" -Action Install -InstallRoot "$INSTDIR" -Options "$OptionsFile" $UpgradeSwitch -Result "$ResultFile"'
  Pop $R0
  Pop $R1
  ReadINIStr $R2 $ResultFile "Result" "OK"
  ${If} $R0 != "0"
  ${OrIf} $R2 != "1"
    ReadINIStr $FailureMessage $ResultFile "Result" "Message"
    Call ReportInstallFailure
    Abort
  ${EndIf}
  ReadINIStr $DataRoot $ResultFile "Result" "DataRoot"
  ClearErrors
  WriteRegStr HKCU "Software\SteamDownloadBypass" "InstallRoot" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass" "DisplayName" "Steam 下载直连助手"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass" "DisplayVersion" "4.2.0"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass" "InstallLocation" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass" "UninstallString" '$\"$INSTDIR\Uninstall.exe$\"'
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass" "QuietUninstallString" '$\"$INSTDIR\Uninstall.exe$\" /S'
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass" "NoRepair" 1
  ${If} ${Errors}
    StrCpy $FailureMessage "安装信息未能完整写入。"
    Call ReportInstallFailure
    Abort
  ${EndIf}
  ${GetSize} "$INSTDIR" "/S=0K" $R0 $R1 $R2
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass" "EstimatedSize" $R0
  CreateDirectory "$SMPROGRAMS\Steam 下载直连助手"
  CreateShortcut "$SMPROGRAMS\Steam 下载直连助手\使用说明.lnk" "$INSTDIR\使用说明.txt"
  CreateShortcut "$SMPROGRAMS\Steam 下载直连助手\卸载.lnk" "$INSTDIR\Uninstall.exe"
  ${If} ${Errors}
    StrCpy $FailureMessage "安装信息或开始菜单入口未能完整写入。"
    Call ReportInstallFailure
    Abort
  ${EndIf}
  StrCpy $InstalledOK "1"
  SetErrorLevel 0
SectionEnd
Function .onInstFailed
  ${If} $InstalledOK != "1"
  ${AndIf} $UpgradeBackup != ""
    ; Never use first-install cleanup on an existing installation, including a
    ; partially prepared upgrade. The new manager owns restoration decisions.
    Call ReportInstallFailure
    Return
  ${EndIf}
  ${If} $InstalledOK != "1"
  ${AndIf} $FilesStaged == "1"
    ReadINIStr $R8 $ResultFile "Result" "KeepFiles"
    ${If} $R8 == "1"
      Return
    ${EndIf}
    ; Retain recovery data if the manager could not complete its rollback.
    IfFileExists "$INSTDIR\data\." 0 +2
      Return
    ; SetOutPath also selects the process working directory. Leave the install
    ; directory before removing it, otherwise Windows can keep it locked.
    SetOutPath "$PLUGINSDIR"
    Delete "$INSTDIR\SteamDownloadBypass.exe"
    Delete "$INSTDIR\MihomoValidator.exe"
    Delete "$INSTDIR\Manage.ps1"
    Delete "$INSTDIR\seed-domains.json"
    Delete "$INSTDIR\ThirdPartyNotices.txt"
    Delete "$INSTDIR\使用说明.txt"
    Delete "$INSTDIR\installation.json"
    Delete "$INSTDIR\Uninstall.exe"
    RMDir "$INSTDIR"
  ${EndIf}
FunctionEnd
Function un.onInit
  System::Call 'kernel32::CreateMutexW(p 0,i 0,w "Local\SteamDownloadBypassInstaller") p .r0 ?e'
  Pop $R1
  ${If} $R1 == 183
    MessageBox MB_ICONSTOP "另一个安装或卸载程序正在运行。"
    Abort
  ${EndIf}
  SetRegView 64
  SetShellVarContext current
  StrCpy $PowerShell "$WINDIR\Sysnative\WindowsPowerShell\v1.0\powershell.exe"
  InitPluginsDir
  StrCpy $ResultFile "$PLUGINSDIR\uninstall-result.ini"
  FileOpen $R9 $ResultFile w
  FileWriteUTF16LE /BOM $R9 "[Result]$\r$\n"
  FileClose $R9
FunctionEnd
Section "Uninstall"
  DetailPrint "正在检查 Clash 状态，等待后台同步结束并清理配置；请勿中途启动、退出 Clash 或强制结束正在保存的进程。"
  nsExec::ExecToStack /TIMEOUT=900000 '"$PowerShell" -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "$INSTDIR\Manage.ps1" -Action Uninstall -InstallRoot "$INSTDIR" -Result "$ResultFile"'
  Pop $R0
  Pop $R1
  ReadINIStr $R2 $ResultFile "Result" "OK"
  ${If} $R0 != "0"
  ${OrIf} $R2 != "1"
    ReadINIStr $R3 $ResultFile "Result" "Message"
    !insertmacro WriteErrorToStderr
    IfSilent +2
      MessageBox MB_ICONSTOP "$R3"
    SetErrorLevel 1
    Abort
  ${EndIf}
  SetOutPath "$PLUGINSDIR"
  DeleteRegKey HKCU "Software\SteamDownloadBypass"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SteamDownloadBypass"
  Delete "$SMPROGRAMS\Steam 下载直连助手\使用说明.lnk"
  Delete "$SMPROGRAMS\Steam 下载直连助手\卸载.lnk"
  RMDir "$SMPROGRAMS\Steam 下载直连助手"
  Delete "$INSTDIR\SteamDownloadBypass.exe"
  Delete "$INSTDIR\MihomoValidator.exe"
  Delete "$INSTDIR\Manage.ps1"
  Delete "$INSTDIR\seed-domains.json"
  Delete "$INSTDIR\ThirdPartyNotices.txt"
  Delete "$INSTDIR\使用说明.txt"
  Delete "$INSTDIR\installation.json"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
SectionEnd

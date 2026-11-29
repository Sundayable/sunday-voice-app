Unicode true
ManifestDPIAware true
RequestExecutionLevel user
Name "Sunday Voice for Windows Beta"
OutFile "${OUTPUT}"
InstallDir "$LOCALAPPDATA\Programs\Sundayable\Sunday Voice"
InstallDirRegKey HKCU "Software\Sundayable\SundayVoiceWindows" "InstallDirectory"
Icon "..\App\SundayVoice.ico"
UninstallIcon "..\App\SundayVoice.ico"
SetCompressor /SOLID lzma
VIProductVersion "${VERSION}.0"
VIAddVersionKey "ProductName" "Sunday Voice for Windows Beta"
VIAddVersionKey "CompanyName" "Sundayable Inc."
VIAddVersionKey "FileDescription" "Sunday Voice Windows Beta Installer"
VIAddVersionKey "FileVersion" "${VERSION}"
VIAddVersionKey "LegalCopyright" "Sundayable Inc."

!include "MUI2.nsh"
!define MUI_ABORTWARNING
!define MUI_FINISHPAGE_RUN "$INSTDIR\SundayVoice.exe"
!insertmacro MUI_PAGE_WELCOME
!insertmacro MUI_PAGE_INSTFILES
!insertmacro MUI_PAGE_FINISH
!insertmacro MUI_UNPAGE_CONFIRM
!insertmacro MUI_UNPAGE_INSTFILES
!insertmacro MUI_LANGUAGE "English"
!insertmacro MUI_LANGUAGE "Korean"

LangString Running ${LANG_ENGLISH} "Quit Sunday Voice from its tray menu and run the installer again."
LangString Running ${LANG_KOREAN} "시스템 트레이에서 Sunday Voice를 종료한 뒤 설치 프로그램을 다시 실행해 주세요."

!macro AbortIfRunning
  System::Call 'kernel32::OpenMutexW(i 0x00100000, i 0, w "Local\Sundayable.SundayVoice.Windows")p.r0'
  StrCmp $0 0 +4
  System::Call 'kernel32::CloseHandle(p r0)'
  MessageBox MB_OK|MB_ICONEXCLAMATION "$(Running)" /SD IDOK
  Abort
!macroend

Function .onInit
  !insertmacro AbortIfRunning
FunctionEnd

Function un.onInit
  !insertmacro AbortIfRunning
FunctionEnd

Section "Install"
  SetShellVarContext current
  SetOutPath "$INSTDIR"
  File /r "${PUBLISH}\*.*"
  WriteUninstaller "$INSTDIR\Uninstall.exe"
  CreateDirectory "$SMPROGRAMS\Sundayable"
  CreateShortcut "$SMPROGRAMS\Sundayable\Sunday Voice.lnk" "$INSTDIR\SundayVoice.exe"
  WriteRegStr HKCU "Software\Sundayable\SundayVoiceWindows" "InstallDirectory" "$INSTDIR"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SundayVoiceWindows" "DisplayName" "Sunday Voice for Windows Beta"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SundayVoiceWindows" "DisplayVersion" "${VERSION}"
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SundayVoiceWindows" "Publisher" "Sundayable Inc."
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SundayVoiceWindows" "UninstallString" '"$INSTDIR\Uninstall.exe"'
  WriteRegStr HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SundayVoiceWindows" "DisplayIcon" "$INSTDIR\SundayVoice.exe"
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SundayVoiceWindows" "NoModify" 1
  WriteRegDWORD HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SundayVoiceWindows" "NoRepair" 1
  WriteRegStr HKCU "Software\Classes\ca.sundayable.sunday-voice" "" "URL:Sunday Voice"
  WriteRegStr HKCU "Software\Classes\ca.sundayable.sunday-voice" "URL Protocol" ""
  WriteRegStr HKCU "Software\Classes\ca.sundayable.sunday-voice\shell\open\command" "" '"$INSTDIR\SundayVoice.exe" "%1"'
SectionEnd

Section "Uninstall"
  SetShellVarContext current
  Delete "$SMPROGRAMS\Sundayable\Sunday Voice.lnk"
  RMDir "$SMPROGRAMS\Sundayable"
  ReadRegStr $0 HKCU "Software\Classes\ca.sundayable.sunday-voice\shell\open\command" ""
  StrCmp $0 '"$INSTDIR\SundayVoice.exe" "%1"' 0 +2
  DeleteRegKey HKCU "Software\Classes\ca.sundayable.sunday-voice"
  DeleteRegValue HKCU "Software\Microsoft\Windows\CurrentVersion\Run" "SundayVoice"
  DeleteRegKey HKCU "Software\Sundayable\SundayVoiceWindows"
  DeleteRegKey HKCU "Software\Microsoft\Windows\CurrentVersion\Uninstall\SundayVoiceWindows"
  !include "${REMOVEFILES}"
  Delete "$INSTDIR\Uninstall.exe"
  RMDir "$INSTDIR"
SectionEnd

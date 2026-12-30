#define MyAppName "Local AI"
#ifndef AppVersion
  #define AppVersion "2.4.0"
#endif
#ifndef AppArch
  #define AppArch "x64"
#endif
#ifndef StageDir
  #define StageDir "..\..\build\win-x64\stage"
#endif
#ifndef WebView2Bootstrapper
  #define WebView2Bootstrapper "..\..\build\win-x64\deps\MicrosoftEdgeWebview2Setup.exe"
#endif
#ifndef OutputDirPath
  #define OutputDirPath "..\..\dist"
#endif

[Setup]
AppId={{8E9B7D4E-428C-46B7-A660-1C37E249D112}
AppName={#MyAppName}
AppVersion={#AppVersion}
AppVerName={#MyAppName} {#AppVersion}
AppPublisher=Local AI
AppPublisherURL=https://github.com/cauvang32/local-ai-mac
AppSupportURL=https://github.com/cauvang32/local-ai-mac/issues
DefaultDirName={autopf}\{#MyAppName}
DefaultGroupName={#MyAppName}
DisableProgramGroupPage=yes
LicenseFile=..\..\LICENSE
OutputDir={#OutputDirPath}
OutputBaseFilename=LocalAI-Windows-{#AppArch}-Setup
SetupIconFile=..\LocalAI\Assets\LocalAI.ico
UninstallDisplayIcon={app}\LocalAI.exe
Compression=lzma2/max
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=dialog
MinVersion=10.0.18362
#if AppArch == "arm64"
ArchitecturesAllowed=arm64
ArchitecturesInstallIn64BitMode=arm64
#else
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
#endif
AppMutex=Local\dev.quocanh.LocalAI.SingleInstance
CloseApplications=yes
RestartApplications=no

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional icons:"; Flags: unchecked
Name: "autostart"; Description: "Launch silently in System Tray when Windows starts"; GroupDescription: "System integration:"; Flags: unchecked
Name: "explorermenu"; Description: "Add Local AI to Windows Explorer right-click menu (Scan / Explain / Add Folder)"; GroupDescription: "System integration:"

[Files]
Source: "{#StageDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#WebView2Bootstrapper}"; DestDir: "{tmp}"; Flags: deleteafterinstall; Check: NeedsWebView2

[Icons]
Name: "{autoprograms}\{#MyAppName}"; Filename: "{app}\LocalAI.exe"
Name: "{autodesktop}\{#MyAppName}"; Filename: "{app}\LocalAI.exe"; Tasks: desktopicon

[Registry]
; Custom localai:// URI protocol (per-user)
Root: HKCU; Subkey: "Software\Classes\localai"; ValueType: string; ValueName: ""; ValueData: "URL:Local AI Protocol"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\localai"; ValueType: string; ValueName: "URL Protocol"; ValueData: ""
Root: HKCU; Subkey: "Software\Classes\localai\DefaultIcon"; ValueType: string; ValueName: ""; ValueData: """{app}\LocalAI.exe"",0"
Root: HKCU; Subkey: "Software\Classes\localai\shell\open\command"; ValueType: string; ValueName: ""; ValueData: """{app}\LocalAI.exe"" ""%1"""

; Optional Launch at Sign-in
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "LocalAI"; ValueData: """{app}\LocalAI.exe"" --background"; Tasks: autostart; Flags: uninsdeletevalue

; Optional Explorer Right-Click Context Menu
Root: HKCU; Subkey: "Software\Classes\*\shell\LocalAI_Scan"; ValueType: string; ValueName: ""; ValueData: "Scan with Local AI (OCR)"; Tasks: explorermenu; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\*\shell\LocalAI_Scan"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\LocalAI.exe"",0"; Tasks: explorermenu
Root: HKCU; Subkey: "Software\Classes\*\shell\LocalAI_Scan\command"; ValueType: string; ValueName: ""; ValueData: """{app}\LocalAI.exe"" --scan-file ""%1"""; Tasks: explorermenu

Root: HKCU; Subkey: "Software\Classes\*\shell\LocalAI_Explain"; ValueType: string; ValueName: ""; ValueData: "Explain with Local AI"; Tasks: explorermenu; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\*\shell\LocalAI_Explain"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\LocalAI.exe"",0"; Tasks: explorermenu
Root: HKCU; Subkey: "Software\Classes\*\shell\LocalAI_Explain\command"; ValueType: string; ValueName: ""; ValueData: """{app}\LocalAI.exe"" --explain-file ""%1"""; Tasks: explorermenu

Root: HKCU; Subkey: "Software\Classes\Directory\shell\LocalAI_Index"; ValueType: string; ValueName: ""; ValueData: "Add Folder to Local AI My Files"; Tasks: explorermenu; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\Directory\shell\LocalAI_Index"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\LocalAI.exe"",0"; Tasks: explorermenu
Root: HKCU; Subkey: "Software\Classes\Directory\shell\LocalAI_Index\command"; ValueType: string; ValueName: ""; ValueData: """{app}\LocalAI.exe"" --index-folder ""%1"""; Tasks: explorermenu

Root: HKCU; Subkey: "Software\Classes\Directory\Background\shell\LocalAI_Index"; ValueType: string; ValueName: ""; ValueData: "Add Folder to Local AI My Files"; Tasks: explorermenu; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\Directory\Background\shell\LocalAI_Index"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\LocalAI.exe"",0"; Tasks: explorermenu
Root: HKCU; Subkey: "Software\Classes\Directory\Background\shell\LocalAI_Index\command"; ValueType: string; ValueName: ""; ValueData: """{app}\LocalAI.exe"" --index-folder ""%V"""; Tasks: explorermenu

[Run]
Filename: "{tmp}\MicrosoftEdgeWebview2Setup.exe"; Parameters: "/silent /install"; StatusMsg: "Installing Microsoft Edge WebView2 Runtime..."; Check: NeedsWebView2; Flags: waituntilterminated
Filename: "{app}\LocalAI.exe"; Description: "Launch {#MyAppName}"; Flags: nowait postinstall skipifsilent

[Code]
const
  WebView2ClientGuid = '{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}';

function HasWebView2Key(RootKey: Integer; const SubKey: String): Boolean;
var
  Ver: String;
begin
  Result := RegQueryStringValue(RootKey, SubKey, 'pv', Ver) and (Ver <> '') and (Ver <> '0.0.0.0');
end;

function NeedsWebView2(): Boolean;
begin
  Result := not (
    HasWebView2Key(HKLM, 'SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\' + WebView2ClientGuid) or
    HasWebView2Key(HKLM, 'SOFTWARE\Microsoft\EdgeUpdate\Clients\' + WebView2ClientGuid) or
    HasWebView2Key(HKCU, 'Software\Microsoft\EdgeUpdate\Clients\' + WebView2ClientGuid)
  );
end;

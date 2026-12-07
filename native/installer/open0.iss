; SPDX-License-Identifier: Apache-2.0
; Open0 for Windows installer (Inno Setup 6). Per-user: no admin prompt.
;   iscc /DAppVersion=0.1.0 /DBuildDir=..\target\release native\installer\open0.iss

#ifndef AppVersion
  #define AppVersion "0.1.0"
#endif
#ifndef BuildDir
  #define BuildDir "..\target\release"
#endif

[Setup]
; Never change AppId: it ties upgrades and the uninstaller to this app.
AppId={{6F1E0B2A-3C55-4E0B-9A41-0C0DE0A0F001}
AppName=Open0
AppVersion={#AppVersion}
AppPublisher=Open0
AppPublisherURL=https://open0.dev
AppSupportURL=https://open0.dev
DefaultDirName={autopf}\Open0
DefaultGroupName=Open0
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
PrivilegesRequiredOverridesAllowed=
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
OutputDir=Output
OutputBaseFilename=Open0-Setup-{#AppVersion}
SetupIconFile=open0.ico
UninstallDisplayIcon={app}\open0.ico
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
CloseApplications=yes
LicenseFile=..\..\LICENSE

[Files]
Source: "{#BuildDir}\open0-helper.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#BuildDir}\libtailcat.dll"; DestDir: "{app}"; Flags: ignoreversion
Source: "open0.ico"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autodesktop}\Open0"; Filename: "{app}\open0-helper.exe"; IconFilename: "{app}\open0.ico"
Name: "{autoprograms}\Open0"; Filename: "{app}\open0-helper.exe"; IconFilename: "{app}\open0.ico"

[Run]
Filename: "{app}\open0-helper.exe"; Description: "Open Open0"; Flags: nowait postinstall skipifsilent
; After an automatic update (a silent install), start the new version again.
Filename: "{app}\open0-helper.exe"; Parameters: "--background"; Flags: nowait skipifnotsilent

[UninstallRun]
Filename: "{cmd}"; Parameters: "/C taskkill /IM open0-helper.exe /F"; Flags: runhidden; RunOnceId: "StopOpen0"

[Registry]
; The app adds this value when the user says yes to opening at sign-in; the uninstaller removes it.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "Open0"; Flags: uninsdeletevalue dontcreatekey

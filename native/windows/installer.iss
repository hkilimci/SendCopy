; Makes build\SendCopy-Setup.exe from the folder that build.ps1 makes. Needs Inno Setup 6.
; It installs only for the current user, so it needs no administrator. The result is not signed.
#define Root "..\.."

[Setup]
AppId={{6F0C1B52-3C1B-4E1B-9C55-0E8E3B8F7A41}
AppName=SendCopy
AppVersion=1.0.0
AppPublisher=Hasan Harun Kilimci
DefaultDirName={localappdata}\Programs\SendCopy
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0.17763
CloseApplications=force
OutputDir=build
OutputBaseFilename=SendCopy-Setup
SetupIconFile=App\Assets\SendCopy.ico
UninstallDisplayIcon={app}\SendCopy.exe
WizardStyle=modern
Compression=lzma2/max
SolidCompression=yes

[Files]
Source: "build\x64\*"; DestDir: "{app}"; Excludes: "*.pdb"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#Root}\LICENSE"; DestDir: "{app}"; DestName: "LICENSE.txt"; Flags: ignoreversion
Source: "{#Root}\THIRD-PARTY-NOTICES.md"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{autoprograms}\SendCopy"; Filename: "{app}\SendCopy.exe"

[Registry]
; The app writes this entry itself when the user turns on "Start at sign-in".
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "SendCopy"; Flags: uninsdeletevalue dontcreatekey

[Run]
Filename: "{app}\SendCopy.exe"; Description: "Start SendCopy"; Flags: nowait postinstall skipifsilent

[UninstallRun]
; The history and the settings in %LOCALAPPDATA%\SendCopy stay.
Filename: "{sys}\taskkill.exe"; Parameters: "/f /im SendCopy.exe"; Flags: runhidden; RunOnceId: "Close"
Filename: "{app}\SendCopy.exe"; Parameters: "--remove-explorer-menu"; RunOnceId: "ExplorerMenu"

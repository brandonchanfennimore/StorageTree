; Makes StorageTree-Setup.exe. Run through build.ps1 -Setup, which sets Version and Out.
#define IconName "StorageTree.ico"

[Setup]
AppId={{A8A19845-8687-4432-8E3E-100DEDF4C50F}
AppName=StorageTree
AppVersion={#Version}
AppPublisherURL=https://github.com/brandonchanfennimore/StorageTree
VersionInfoVersion={#Version}
; For this user only, so no administrator rights are needed.
PrivilegesRequired=lowest
DefaultDirName={localappdata}\Programs\StorageTree
DisableProgramGroupPage=yes
; Windows 10 version 1903, the first with .NET Framework 4.8 built in.
MinVersion=10.0.18362
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; Setup and uninstall ask to close StorageTree when it is running.
AppMutex=StorageTree.Running
CloseApplications=yes
RestartApplications=no
SetupIconFile=AppIcon.ico
UninstallDisplayIcon={app}\{#IconName}
; Tells Windows to reload icons. Otherwise it can keep showing the old one after an update.
ChangesAssociations=yes
WizardStyle=modern
OutputDir={#Out}
OutputBaseFilename=StorageTree-Setup

[Files]
Source: "{#Out}\StorageTree.exe"; DestDir: "{app}"; Flags: ignoreversion
; Windows remembers icons by file name, so give this a new name whenever the icon changes.
Source: "AppIcon.ico"; DestDir: "{app}"; DestName: "{#IconName}"; Flags: ignoreversion

[Tasks]
Name: desktop; Description: "Add a shortcut to the desktop"; Flags: unchecked

[Icons]
Name: "{userprograms}\StorageTree"; Filename: "{app}\StorageTree.exe"; IconFilename: "{app}\{#IconName}"
Name: "{userdesktop}\StorageTree"; Filename: "{app}\StorageTree.exe"; IconFilename: "{app}\{#IconName}"; Tasks: desktop

[Registry]
Root: HKCU; Subkey: "Software\StorageTree"; Flags: dontcreatekey uninsdeletekey

[Run]
Filename: "{app}\StorageTree.exe"; Description: "Open StorageTree"; Flags: nowait postinstall skipifsilent
; After an update from inside the app, or install.ps1. /OPEN=0 turns it off.
Filename: "{app}\StorageTree.exe"; Flags: nowait; Check: OpenAfterSilent

[Code]
function OpenAfterSilent: Boolean;
begin
  Result := WizardSilent and (ExpandConstant('{param:OPEN|1}') = '1');
end;

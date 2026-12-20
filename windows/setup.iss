[Setup]
AppId={{38DEA17C-3672-4CC1-82AC-17D3D2561FF3}
AppName=栖台 Perch
SetupIconFile={#Payload}\runtime\brand\perch.ico
AppVersion={#Version}
VersionInfoVersion={#Version}.0
AppPublisher=HuaWorks
AppPublisherURL=https://github.com/HuaWorks/perch
DefaultDirName={localappdata}\Programs\Agent Daily Tools
DisableDirPage=yes
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputDir={#Output}
OutputBaseFilename=Perch-{#Version}-Windows-x64-Setup
Compression=lzma2/fast
SolidCompression=yes
UninstallDisplayIcon={app}\Perch.exe
CloseApplications=yes
RestartApplications=no
WizardStyle=modern

[Files]
Source: "{#Payload}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[InstallDelete]
Type: files; Name: "{userprograms}\Agent Daily Tools.lnk"

[Icons]
Name: "{userprograms}\栖台 Perch"; Filename: "{app}\Perch.exe"

[Run]
Filename: "{app}\Perch.exe"; Description: "启动栖台 Perch"; Flags: nowait postinstall skipifsilent
Filename: "{app}\Perch.exe"; Flags: nowait; Check: RestartAfterUpdate

[Code]
function RestartAfterUpdate: Boolean;
begin
  Result := WizardSilent and (ExpandConstant('{param:RELAUNCH|0}') = '1');
end;

; Per-user installer for PureRead. Independent AppId & install path from Recording.

#ifndef AppVersion
  #define AppVersion "1.0.0"
#endif
#ifndef AppBuild
  #define AppBuild "5"
#endif
#ifndef BuildDir
  #define BuildDir "..\app\build\windows\x64\runner\Release"
#endif
#ifndef PublishDir
  #define PublishDir "..\dist\pureread-" + AppVersion + "-build" + AppBuild
#endif

[Setup]
AppId={{C8A4E910-5B2F-4D7A-9E3C-1F6A8B2D4E90}
AppName=PureRead
AppVersion={#AppVersion}
VersionInfoVersion={#AppVersion}.{#AppBuild}
AppPublisher=PureRead
DefaultDirName={localappdata}\Programs\PureRead
DefaultGroupName=PureRead
DisableProgramGroupPage=yes
PrivilegesRequired=lowest
OutputDir={#PublishDir}
OutputBaseFilename=PureRead-windows-setup
SetupIconFile=..\app\windows\runner\resources\app_icon.ico
Compression=lzma2/ultra64
InternalCompressLevel=ultra64
LZMAUseSeparateProcess=yes
SolidCompression=yes
WizardStyle=modern
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
UninstallDisplayIcon={app}\pureread.exe
SetupLogging=yes

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
Name: "{autoprograms}\PureRead"; Filename: "{app}\pureread.exe"

[Run]
Filename: "{app}\pureread.exe"; Description: "启动 PureRead"; Flags: nowait postinstall skipifsilent

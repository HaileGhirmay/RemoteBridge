; RemoteBridge installer for Windows 11 (Inno Setup 6.3 or later).
;
; Per user, no administrator rights. Built by .github/workflows/release.yml;
; by hand, after `cargo build --release -p rb-host-app -p rb-native-host`:
;   iscc /DAppVersion=0.1.0 installer\remotebridge.iss
;
; /DExtensionIds=<id>[,<id>] links the published browser extension(s) to the
; host. Leave it out until the stores have assigned the ids.

#ifndef AppVersion
  #error Pass /DAppVersion=<version>
#endif
#ifndef NumericVersion
  #define NumericVersion "0.0.0"
#endif
#ifndef ExtensionIds
  #define ExtensionIds ""
#endif
#ifndef BinDir
  #define BinDir "..\target\release"
#endif

[Setup]
AppId={{7B1E5C0A-52C4-4C57-9E0B-6B5B2E1D9F34}
AppName=RemoteBridge
AppVersion={#AppVersion}
AppPublisher=RemoteBridge
AppPublisherURL=https://remotebridge.floot.app
VersionInfoVersion={#NumericVersion}
PrivilegesRequired=lowest
MinVersion=10.0.22000
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
; Fixed: the browser extension's shim looks for the host exactly here.
DefaultDirName={localappdata}\RemoteBridge
DisableDirPage=yes
UsePreviousAppDir=no
DisableProgramGroupPage=yes
; The running host holds this mutex. Setup and uninstall ask the person to quit
; it from the tray, and never end a live session themselves.
AppMutex=RemoteBridgeHost
CloseApplications=no
SetupIconFile=remotebridge.ico
UninstallDisplayIcon={app}\remotebridge.ico
OutputDir=..\dist-installer
OutputBaseFilename=RemoteBridge-Setup-{#AppVersion}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Tasks]
Name: autostart; Description: "Start RemoteBridge when I sign in to Windows"

[InstallDelete]
; Left over from installing by unzipping.
Type: files; Name: "{app}\README.txt"

[Files]
Source: "{#BinDir}\rb-host.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "{#BinDir}\rb-native-host.exe"; DestDir: "{app}"; Flags: ignoreversion
Source: "..\tools\install-native-host.ps1"; DestDir: "{app}"; Flags: ignoreversion
Source: "remotebridge.ico"; DestDir: "{app}"; Flags: ignoreversion

[Icons]
Name: "{userprograms}\RemoteBridge"; Filename: "{app}\rb-host.exe"; Parameters: "--open-window"; IconFilename: "{app}\remotebridge.ico"

[Registry]
; The same value `rb-host autostart on|off` manages.
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: string; ValueName: "RemoteBridge"; ValueData: """{app}\rb-host.exe"" run"; Tasks: autostart
Root: HKCU; Subkey: "Software\Microsoft\Windows\CurrentVersion\Run"; ValueType: none; ValueName: "RemoteBridge"; Flags: deletevalue; Tasks: not autostart

[Run]
Filename: "{app}\rb-host.exe"; Parameters: "--open-window"; Description: "Start RemoteBridge now"; Flags: postinstall nowait skipifsilent; Check: IsRegistered

[UninstallDelete]
Type: files; Name: "{app}\rb-host.version"
Type: filesandordirs; Name: "{app}\logs"
Type: filesandordirs; Name: "{app}\native-messaging"
Type: dirifempty; Name: "{app}"

[Code]
const
  RunKey = 'Software\Microsoft\Windows\CurrentVersion\Run';
  ChromeKey = 'Software\Google\Chrome\NativeMessagingHosts\com.remotebridge.host';
  EdgeKey = 'Software\Microsoft\Edge\NativeMessagingHosts\com.remotebridge.host';

var
  RegisterPage: TInputQueryWizardPage;

function RunHost(const Params: String): Boolean;
var
  Code: Integer;
begin
  Result := Exec(ExpandConstant('{app}\rb-host.exe'), Params, '', SW_HIDE,
    ewWaitUntilTerminated, Code) and (Code = 0);
end;

function IsRegistered: Boolean;
begin
  Result := RunHost('is-enrolled');
end;

procedure InitializeWizard;
begin
  { After the files are in place, so a wrong code can simply be tried again. }
  RegisterPage := CreateInputQueryPage(wpInstalling,
    'Register this PC', 'Connect this PC to your RemoteBridge account',
    'Sign in at remotebridge.floot.app, open My devices, choose Register a device, ' +
    'and type the 8-digit code here. Codes last 15 minutes.' + #13#10#13#10 +
    'To do this later, leave the code empty and run this installer again.');
  RegisterPage.Add('Code:', False);
  RegisterPage.Add('Name for this PC:', False);
  RegisterPage.Values[1] := GetComputerNameString;
end;

function ShouldSkipPage(PageID: Integer): Boolean;
begin
  Result := (PageID = RegisterPage.ID) and (WizardSilent or IsRegistered);
end;

procedure CurPageChanged(CurPageID: Integer);
begin
  if CurPageID = RegisterPage.ID then begin
    WizardForm.BackButton.Visible := False;
    WizardForm.CancelButton.Visible := False;
  end;
end;

{ Codes are often typed or pasted as "1234 5678". }
function DigitsOf(const Text: String): String;
var
  I: Integer;
begin
  Result := '';
  for I := 1 to Length(Text) do
    if (Text[I] <> ' ') and (Text[I] <> '-') then
      Result := Result + Text[I];
end;

function IsCode(const Text: String): Boolean;
var
  I: Integer;
begin
  Result := Length(Text) = 8;
  for I := 1 to Length(Text) do
    if (Text[I] < '0') or (Text[I] > '9') then
      Result := False;
end;

function NextButtonClick(CurPageID: Integer): Boolean;
var
  Code, Name: String;
begin
  Result := True;
  if (CurPageID <> RegisterPage.ID) or WizardSilent then
    Exit;
  Code := DigitsOf(RegisterPage.Values[0]);
  if Code = '' then
    Exit;
  if not IsCode(Code) then begin
    MsgBox('The code is 8 digits.', mbError, MB_OK);
    Result := False;
    Exit;
  end;
  { Quotes and backslashes would break the command line. }
  Name := RegisterPage.Values[1];
  StringChangeEx(Name, '"', '', True);
  StringChangeEx(Name, '\', '', True);
  Name := Trim(Name);
  if (Name = '') or (Length(Name) > 60) then begin
    MsgBox('Give this PC a name of 1 to 60 characters.', mbError, MB_OK);
    Result := False;
    Exit;
  end;
  WizardForm.NextButton.Enabled := False;
  try
    Result := RunHost('enroll ' + Code + ' --name "' + Name + '"');
  finally
    WizardForm.NextButton.Enabled := True;
  end;
  if not Result then
    MsgBox('This PC could not be registered.' + #13#10#13#10 +
      'Check the internet connection, or get a new code from My devices: each code ' +
      'works once and lasts 15 minutes. An account can have 3 devices.' + #13#10#13#10 +
      'Details are in ' + ExpandConstant('{app}\logs\rb-host.log'), mbError, MB_OK);
end;

procedure LinkExtension(const Ids: String);
var
  Rest, Origins, Path, Manifest: String;
  P: Integer;
begin
  Rest := Ids + ',';
  Origins := '';
  P := Pos(',', Rest);
  while P > 0 do begin
    if P > 1 then begin
      if Origins <> '' then
        Origins := Origins + ', ';
      Origins := Origins + '"chrome-extension://' + Copy(Rest, 1, P - 1) + '/"';
    end;
    Delete(Rest, 1, P);
    P := Pos(',', Rest);
  end;
  Path := ExpandConstant('{app}\rb-native-host.exe');
  StringChangeEx(Path, '\', '\\', True);
  Manifest := ExpandConstant('{app}\native-messaging\com.remotebridge.host.json');
  ForceDirectories(ExtractFileDir(Manifest));
  if not SaveStringsToUTF8FileWithoutBOM(Manifest, [
      '{',
      '  "name": "com.remotebridge.host",',
      '  "description": "RemoteBridge host status and open (status and open only)",',
      '  "path": "' + Path + '",',
      '  "type": "stdio",',
      '  "allowed_origins": [' + Origins + ']',
      '}'], False) then begin
    Log('could not write ' + Manifest);
    Exit;
  end;
  RegWriteStringValue(HKCU, ChromeKey, '', Manifest);
  RegWriteStringValue(HKCU, EdgeKey, '', Manifest);
end;

procedure CurStepChanged(CurStep: TSetupStep);
begin
  if CurStep <> ssPostInstall then
    Exit;
  { Read by the extension's shim; the host rewrites it on every start. }
  SaveStringToFile(ExpandConstant('{app}\rb-host.version'), '{#AppVersion}' + #13#10, False);
  { Without published ids, leave a link made by install-native-host.ps1 alone. }
  if '{#ExtensionIds}' <> '' then
    LinkExtension('{#ExtensionIds}');
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
begin
  if CurUninstallStep = usUninstall then begin
    if not RunHost('forget') then
      SuppressibleMsgBox('The device key could not be deleted from this PC. Remove this ' +
        'device under My devices on remotebridge.floot.app so the key stops working.',
        mbError, MB_OK, IDOK);
    { Also when it was switched on later with `rb-host autostart on`. }
    RegDeleteValue(HKCU, RunKey, 'RemoteBridge');
    RegDeleteKeyIncludingSubkeys(HKCU, ChromeKey);
    RegDeleteKeyIncludingSubkeys(HKCU, EdgeKey);
  end;
  if (CurUninstallStep = usPostUninstall) and not UninstallSilent then
    MsgBox('RemoteBridge was removed from this PC.' + #13#10#13#10 +
      'The device is still listed on your account. Remove it under My devices on ' +
      'remotebridge.floot.app.', mbInformation, MB_OK);
end;

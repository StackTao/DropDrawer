#define AppExe "dropdrawer_app.exe"

[Setup]
#ifdef SignedRelease
SignTool=dropdrawer
SignedUninstaller=yes
#endif
AppId={{E250749F-4BC6-4861-B9C9-A8EF61FE76F9}
AppName=DropDrawer
AppVersion={#AppVersion}
CloseApplications=yes
RestartApplications=no
DefaultDirName={localappdata}\Programs\DropDrawer
UninstallDisplayIcon={app}\{#AppExe}
PrivilegesRequired=lowest
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible
MinVersion=10.0
OutputDir=..\..\dist
OutputBaseFilename=DropDrawer-Windows-x64-Setup
SetupIconFile=..\..\app\windows\runner\resources\app_icon.ico
Compression=lzma2
SolidCompression=yes
WizardStyle=modern

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional icons:"; Flags: unchecked

[Files]
#ifdef SignedRelease
Source: "..\..\dist\DropDrawer.Explorer.msix"; DestDir: "{app}"; MinVersion: 10.0.22000; Flags: ignoreversion
#endif
Source: "..\..\app\build\windows\x64\runner\Release\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs

[Icons]
; The app ID lets Windows show DropDrawer's toasts (toast.h kAppId).
Name: "{autoprograms}\DropDrawer"; Filename: "{app}\{#AppExe}"; WorkingDir: "{app}"; AppUserModelID: "DropDrawer.Desktop"
Name: "{autodesktop}\DropDrawer"; Filename: "{app}\{#AppExe}"; WorkingDir: "{app}"; Tasks: desktopicon
; "Send to" passes every selected file; a running DropDrawer takes them over (main.cpp).
Name: "{usersendto}\DropDrawer"; Filename: "{app}\{#AppExe}"; Parameters: "--add"; WorkingDir: "{app}"

[Registry]
; Right-click entry for files and folders (Windows 11: under "Show more options").
Root: HKCU; Subkey: "Software\Classes\*\shell\DropDrawer"; ValueType: string; ValueName: ""; ValueData: "DropDrawer"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\*\shell\DropDrawer"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\{#AppExe}"",0"
Root: HKCU; Subkey: "Software\Classes\*\shell\DropDrawer\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExe}"" --add ""%1"""
Root: HKCU; Subkey: "Software\Classes\Directory\shell\DropDrawer"; ValueType: string; ValueName: ""; ValueData: "DropDrawer"; Flags: uninsdeletekey
Root: HKCU; Subkey: "Software\Classes\Directory\shell\DropDrawer"; ValueType: string; ValueName: "Icon"; ValueData: """{app}\{#AppExe}"",0"
Root: HKCU; Subkey: "Software\Classes\Directory\shell\DropDrawer\command"; ValueType: string; ValueName: ""; ValueData: """{app}\{#AppExe}"" --add ""%1"""

; Toasts: Windows looks the app ID up here for the name it shows (toast.h).
Root: HKCU; Subkey: "Software\Classes\AppUserModelId\DropDrawer.Desktop"; ValueType: string; ValueName: "DisplayName"; ValueData: "DropDrawer"; Flags: uninsdeletekey

#ifdef SignedRelease
[UninstallRun]
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; Parameters: "-NoProfile -NonInteractive -Command ""Get-AppxPackage -Name DropDrawer.Explorer | Remove-AppxPackage"""; Flags: runhidden waituntilterminated; MinVersion: 10.0.22000; RunOnceId: "DropDrawerExplorer"
#endif

[Run]
#ifdef SignedRelease
Filename: "{sys}\WindowsPowerShell\v1.0\powershell.exe"; WorkingDir: "{app}"; Parameters: "-NoProfile -NonInteractive -Command ""Add-AppxPackage -Path .\DropDrawer.Explorer.msix -ExternalLocation (Get-Location).Path"""; Flags: runhidden waituntilterminated; MinVersion: 10.0.22000
#endif
Filename: "{app}\{#AppExe}"; Description: "Launch DropDrawer"; Flags: nowait postinstall skipifsilent
; In-app updates run this installer with /SILENT /UPDATE=1; start the new version afterwards.
Filename: "{app}\{#AppExe}"; Flags: nowait; Check: IsInAppUpdate

[Code]
const
  SYNCHRONIZE = $00100000;
  WAIT_OBJECT_0 = $00000000;

function IsInAppUpdate: Boolean;
begin
  Result := ExpandConstant('{param:UPDATE|0}') = '1';
end;

function FindDrawerWindow(ClassName, WindowName: String): HWND;
  external 'FindWindowW@user32.dll stdcall';
function GetWindowThreadProcessId(hWnd: HWND; var lpdwProcessId: DWORD): DWORD;
  external 'GetWindowThreadProcessId@user32.dll stdcall';
function OpenProcess(dwDesiredAccess: DWORD; bInheritHandle: Integer; dwProcessId: DWORD): THandle;
  external 'OpenProcess@kernel32.dll stdcall';
function WaitForSingleObject(hHandle: THandle; dwMilliseconds: DWORD): DWORD;
  external 'WaitForSingleObject@kernel32.dll stdcall';
function CloseProcessHandle(hObject: THandle): Integer;
  external 'CloseHandle@kernel32.dll stdcall';

function CloseInstalledHelpers: Boolean;
var
  ResultCode: Integer;
  Command: String;
begin
  Result := True;
  if not FileExists(ExpandConstant('{app}\dropdrawer-push.exe')) then Exit;
  { Only the installed MCP server may be stopped. A CLI transfer, or a helper
    running from another installation, must not be killed by image name. }
  Command := '-NoProfile -NonInteractive -Command "' +
    '$ErrorActionPreference = ''Stop''; $exe = Join-Path $PWD ''dropdrawer-push.exe''; ' +
    '$helpers = @(Get-CimInstance Win32_Process -Filter ''Name = ''''dropdrawer-push.exe'''''' | ' +
    'Where-Object { $_.ExecutablePath -eq $exe }); ' +
    'if ($helpers | Where-Object { $_.CommandLine -notmatch ''\s+mcp\s*$'' }) { exit 1 }; ' +
    'foreach ($helper in $helpers) { ' +
    '$p = Get-Process -Id $helper.ProcessId -ErrorAction SilentlyContinue; ' +
    'if ($p -and $p.Path -eq $exe -and !$p.HasExited) { $p.Kill(); $p.WaitForExit(5000) | Out-Null } }"';
  Result := Exec(ExpandConstant('{sys}\WindowsPowerShell\v1.0\powershell.exe'), Command,
    ExpandConstant('{app}'), SW_HIDE, ewWaitUntilTerminated, ResultCode) and (ResultCode = 0);
end;

function CloseRunningDrawer: String;
var
  Wnd: HWND;
  Pid: DWORD;
  Proc: THandle;
  Attempt: Integer;
begin
  Result := '';
  if not CloseInstalledHelpers then
  begin
    Result := 'Please finish any active DropDrawer CLI transfer and retry.';
    Exit;
  end;

  Proc := 0;
  Pid := 0;
  for Attempt := 1 to 50 do
  begin
    Wnd := FindDrawerWindow('FLUTTER_RUNNER_WIN32_WINDOW', 'DropDrawer');
    if (Wnd <> 0) and (Proc = 0) then
    begin
      GetWindowThreadProcessId(Wnd, Pid);
      if Pid <> 0 then
        Proc := OpenProcess(SYNCHRONIZE, 0, Pid);
    end;
    if Wnd <> 0 then
      { Same quit message as the tray menu, including previously installed versions. }
      PostMessage(Wnd, $8002, 0, 0);

    if Proc <> 0 then
    begin
      if WaitForSingleObject(Proc, 100) = WAIT_OBJECT_0 then
      begin
        CloseProcessHandle(Proc);
        Proc := 0;
        if not CheckForMutexes('Local\DropDrawer') then Exit;
      end;
    end
    else
    begin
      if not CheckForMutexes('Local\DropDrawer') then Exit;
      Sleep(100);
    end;
  end;

  { A timeout must not terminate another installation or an active transfer. }
  if Proc <> 0 then
  begin
    WaitForSingleObject(Proc, 5000);
    CloseProcessHandle(Proc);
    Proc := 0;
  end;

  for Attempt := 1 to 30 do
  begin
    if not CheckForMutexes('Local\DropDrawer') then Exit;
    Sleep(100);
  end;
  Result := 'Please quit DropDrawer from its tray menu and retry.';
end;

function PrepareToInstall(var NeedsRestart: Boolean): String;
begin
  Result := CloseRunningDrawer;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  CloseError: String;
begin
  if CurUninstallStep = usUninstall then
  begin
    CloseError := CloseRunningDrawer;
    if CloseError <> '' then RaiseException(CloseError);
  end;
  if CurUninstallStep = usPostUninstall then
  begin
    RegDeleteValue(HKEY_CURRENT_USER, 'Software\Microsoft\Windows\CurrentVersion\Run', 'DropDrawer');
    RegDeleteKeyIncludingSubkeys(HKEY_CURRENT_USER, 'Software\DropDrawer');
  end;
end;

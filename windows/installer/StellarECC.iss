#pragma code_page(65001)

#ifndef AppVersion
  #define AppVersion "0.1.1"
#endif
#ifndef BuildDir
  #define BuildDir "build\windows\x64\runner\Release"
#endif
#ifndef VCRedistPath
  #define VCRedistPath "vc_redist.x64.exe"
#endif

[Setup]
AppId={{A2218824-27B4-4F54-A72B-F199E7D4F028}
AppName=Stellar
AppVersion={#AppVersion}
AppPublisher=I-WORKS
SetupIconFile=..\runner\resources\app_icon.ico
WizardSmallImageFile=StellarWizardLogo.bmp
DefaultDirName={autopf}\Stellar ECC
DefaultGroupName=Stellar
UsePreviousGroup=no
UninstallDisplayIcon={app}\stellar_ecc.exe
OutputDir=..\..\dist
OutputBaseFilename=StellarECCSetup-{#AppVersion}-x64
ArchitecturesAllowed=x64
ArchitecturesInstallIn64BitMode=x64
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=admin
CloseApplications=yes
RestartApplications=no

[Files]
Source: "{#BuildDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#VCRedistPath}"; DestDir: "{tmp}"; DestName: "vc_redist.x64.exe"; Flags: deleteafterinstall

[InstallDelete]
Type: files; Name: "{autoprograms}\Stellar🔒\Stellar🔒.lnk"
Type: dirifempty; Name: "{autoprograms}\Stellar🔒"
Type: files; Name: "{group}\Stellar🔒.lnk"
Type: files; Name: "{autodesktop}\Stellar🔒.lnk"; Tasks: desktopicon

[Icons]
Name: "{group}\Stellar"; Filename: "{app}\stellar_ecc.exe"; AppUserModelID: "IWorks.StellarECC"
Name: "{autodesktop}\Stellar"; Filename: "{app}\stellar_ecc.exe"; Tasks: desktopicon

[Tasks]
Name: "desktopicon"; Description: "Create a &desktop shortcut"; GroupDescription: "Additional icons:"

[Run]
Filename: "{tmp}\vc_redist.x64.exe"; Parameters: "/install /quiet /norestart"; StatusMsg: "Installing Microsoft Visual C++ runtime..."; Flags: runhidden waituntilterminated
Filename: "{app}\stellar_ecc.exe"; Description: "Launch Stellar"; Flags: postinstall nowait skipifsilent

[Code]
var
  DeleteStellarUserData: Boolean;

function InitializeUninstall(): Boolean;
var
  StellarDataDir: String;
begin
  StellarDataDir := ExpandConstant('{userappdata}\I-WORKS\Stellar ECC');
  DeleteStellarUserData := False;
  // Automated maintenance must retain every profile without a prompt.
  if (not UninstallSilent) and DirExists(StellarDataDir) then
    DeleteStellarUserData := SuppressibleMsgBox(
      'Do you also want to permanently erase Stellar local data, including encrypted messages, attachments, and device keys? This cannot be undone.',
      mbConfirmation,
      MB_YESNO or MB_DEFBUTTON2, IDNO) = IDYES;
  Result := True;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  StartupCommand: String;
  StellarDataDir: String;
begin
  if CurUninstallStep = usPostUninstall then
  begin
    if RegQueryStringValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Run', 'Stellar', StartupCommand) and
       (CompareText(StartupCommand, '"' + ExpandConstant('{app}\stellar_ecc.exe') + '" --startup') = 0) then
      RegDeleteValue(HKCU, 'Software\Microsoft\Windows\CurrentVersion\Run', 'Stellar');
    RegDeleteKeyIncludingSubkeys(HKCU, 'Software\Classes\AppUserModelId\IWorks.StellarECC');
  end;
  if (CurUninstallStep = usPostUninstall) and DeleteStellarUserData then
  begin
    StellarDataDir := ExpandConstant('{userappdata}\I-WORKS\Stellar ECC');
    if DirExists(StellarDataDir) then
      DelTree(StellarDataDir, True, True, True);
  end;
end;

# Test a newly built Inno Setup package on a fresh, disposable Windows runner.
[CmdletBinding()]
param(
    [string]$Installer = (Join-Path $PSScriptRoot '..\dist\StellarECCSetup-0.2.3-x64.exe'),
    [string]$PreviousInstaller
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or ![Environment]::Is64BitProcess -or $env:GITHUB_ACTIONS -ne 'true' -or
    $env:RUNNER_ENVIRONMENT -ne 'github-hosted') { throw 'Requires disposable GitHub-hosted Windows x64.' }
$principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
if (!$principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Inno requires an admin runner.' }

$setup = (Resolve-Path -LiteralPath $Installer).ProviderPath
if ([IO.Path]::GetFileName($setup) -ne 'StellarECCSetup-0.2.3-x64.exe') { throw 'Unexpected installer.' }
if ($PreviousInstaller) {
    $previous = (Resolve-Path -LiteralPath $PreviousInstaller).ProviderPath
    # Only the published windows-test-0.1.16-56 installer may be run as the predecessor.
    if ((Get-FileHash -Algorithm SHA256 -LiteralPath $previous).Hash -ne 'ac2aee15b78f4a9bf2c9c2b58c35df663f6dccf82651e74aca3f585f4c875332') {
        throw 'Unexpected previous installer digest.'
    }
}
$root = Split-Path -Parent $PSScriptRoot
$smoke = (Resolve-Path -LiteralPath (Join-Path $root 'windows/tests/background_smoke.ps1')).ProviderPath
$bundle = Join-Path $root 'build/windows/x64/runner/Release'
$app = Join-Path ([Environment]::GetFolderPath('ProgramFiles')) 'Stellar ECC'
$exe = Join-Path $app 'stellar_ecc.exe'
$uninstaller = Join-Path $app 'unins000.exe'
$programs = [Environment]::GetFolderPath('CommonPrograms')
$desktop = [Environment]::GetFolderPath('CommonDesktopDirectory')
$menuLink = Join-Path $programs 'Stellar\Stellar.lnk'
$deskLink = Join-Path $desktop 'Stellar.lnk'
$uninstallKey = 'Microsoft\Windows\CurrentVersion\Uninstall\{A2218824-27B4-4F54-A72B-F199E7D4F028}_is1'
$registration = "HKLM:\SOFTWARE\$uninstallKey"
$toast = 'HKCU:\Software\Classes\AppUserModelId\IWorks.StellarECC'
$login = 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Run'
$command = '"' + $exe + '" --startup'
$dataDirs = @("$env:APPDATA\I-WORKS\Stellar", "$env:APPDATA\I-WORKS\Stellar ECC")
$quiet = @('/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART')
$installArgs = $quiet + @('/SP-', '/NOCLOSEAPPLICATIONS', '/TASKS=desktopicon', '/RESTARTEXITCODE=3010')

function Get-StellarLogin {
    [Microsoft.Win32.Registry]::GetValue($login, 'Stellar', $null)
}

function Assert-StellarStopped {
    if (Get-Process -Name stellar_ecc -ErrorAction SilentlyContinue) { throw 'Unexpected running Stellar instance.' }
}

# Refuse existing installations, earlier names affected by [InstallDelete], or user state.
Assert-StellarStopped
if ($null -ne (Get-StellarLogin)) { throw 'Existing Stellar startup entry.' }
$protected = @($registration, "HKLM:\SOFTWARE\WOW6432Node\$uninstallKey", "HKCU:\SOFTWARE\$uninstallKey",
    $toast, $app, "$programs\Stellar", "$programs\Stellar🔒", $deskLink, "$desktop\Stellar🔒.lnk",
    "$env:LOCALAPPDATA\I-WORKS\Stellar", "$env:LOCALAPPDATA\I-WORKS\Stellar ECC") + $dataDirs
foreach ($item in $protected) {
    if (Test-Path -LiteralPath $item) { throw 'Existing Stellar install, shortcut or profile. Use a fresh job.' }
}

function Invoke-StellarSetup([string]$File, [string[]]$Flags, [string]$Stage) {
    Write-Host "Stellar setup phase: $Stage"
    $child = Start-Process -FilePath $File -ArgumentList $Flags -WorkingDirectory $root -PassThru
    try {
        if (!$child.WaitForExit(240000)) {
            if (!$child.HasExited) { $child.Kill($true) }
            throw "$Stage timed out. Check for an unexpected interactive prompt."
        }
        if ($child.ExitCode -ne 0) { throw "$Stage failed (exit $($child.ExitCode))." }
    } finally {
        $child.Dispose()
    }
}

function Assert-StellarInstalled([string]$Version = '0.2.3') {
    Assert-StellarStopped
    if ($null -ne (Get-StellarLogin)) { throw 'Setup enabled login without consent.' }
    $entry = Get-ItemProperty -LiteralPath $registration
    if ($entry.DisplayVersion -ne $Version -or $entry.Publisher -ne 'I-WORKS' -or
        $entry.UninstallString.Trim('"') -ne $uninstaller -or !(Test-Path -LiteralPath $uninstaller -PathType Leaf)) {
        throw 'Unexpected uninstall registration, publisher or version.'
    }
    foreach ($file in 'stellar_ecc.exe', 'flutter_windows.dll', 'audioplayers_windows_plugin.dll', 'data\app.so') {
        $installed = Join-Path $app $file
        $source = Join-Path $bundle $file
        if (!(Test-Path -LiteralPath $installed -PathType Leaf)) { throw "Missing installed component $file" }
        if ($Version -eq '0.2.3' -and (Test-Path -LiteralPath $source -PathType Leaf) -and
            (Get-FileHash -LiteralPath $installed).Hash -ne (Get-FileHash -LiteralPath $source).Hash) {
            throw "Installed component differs from the release build: $file"
        }
    }
    $shell = New-Object -ComObject WScript.Shell
    foreach ($link in $menuLink, $deskLink) {
        if (!(Test-Path -LiteralPath $link -PathType Leaf) -or $shell.CreateShortcut($link).TargetPath -ne $exe) {
            throw 'Missing or incorrect Start menu or desktop shortcut.'
        }
    }
    Write-Host "PASS Stellar $Version release files, shortcuts and uninstall entry."
}

function Test-InstalledStellar {
    # Fresh PowerShell session per test, so the C# window probe is not redefined.
    pwsh -NoProfile -NonInteractive -File $smoke -Exe $exe
    if ($LASTEXITCODE -ne 0) { throw 'Installed Stellar failed its window and tray lifecycle.' }
    Assert-StellarStopped
    if ((Get-ItemPropertyValue -LiteralPath $toast -Name DisplayName) -ne 'Stellar') {
        throw 'Missing notification identity after startup.'
    }
}

function Assert-StellarMarkers {
    foreach ($dir in $dataDirs) {
        if ([IO.File]::ReadAllText((Join-Path $dir $marker)) -cne $marker) { throw 'QA profile marker lost.' }
    }
}

function Invoke-StellarCycle([switch]$Upgrade) {
    $marker = 'qa-' + [guid]::NewGuid().ToString('N')
    $seededLogin = $false
    $uninstallAttempted = $false
    try {
        if ($Upgrade) {
            Invoke-StellarSetup $previous $installArgs 'install prior 0.1.16'
            Assert-StellarInstalled '0.1.16'
        } else {
            Invoke-StellarSetup $setup $installArgs 'clean install'
            Assert-StellarInstalled
            Test-InstalledStellar
        }
        foreach ($dir in $dataDirs) {
            [void][IO.Directory]::CreateDirectory($dir)
            [IO.File]::WriteAllText((Join-Path $dir $marker), $marker)
        }

        $phase = if ($Upgrade) { 'upgrade 0.1.16 to 0.2.3' } else { 'same-version reinstall' }
        Invoke-StellarSetup $setup $installArgs $phase
        Assert-StellarInstalled
        Assert-StellarMarkers
        Test-InstalledStellar
        Assert-StellarMarkers
        Write-Host "PASS $phase preserved both synthetic profiles and the installed app still starts."

        if ($null -ne (Get-StellarLogin)) { throw 'Unexpected startup entry.' }
        [Microsoft.Win32.Registry]::SetValue($login, 'Stellar', $command)
        $seededLogin = $true
        if ((Get-StellarLogin) -ne $command) { throw 'Could not set the QA login fixture.' }
        $uninstallAttempted = $true
        Invoke-StellarSetup $uninstaller $quiet 'silent uninstall'
        $watch = [Diagnostics.Stopwatch]::StartNew()
        while ((Test-Path -LiteralPath $app) -and $watch.Elapsed.TotalSeconds -lt 20) { Start-Sleep -Milliseconds 250 }
        Assert-StellarStopped
        foreach ($item in $app, $registration, $menuLink, $deskLink, $toast) {
            if (Test-Path -LiteralPath $item) { throw "Uninstall left a Stellar component: $item" }
        }
        if ($null -ne (Get-StellarLogin)) { throw 'Uninstall left the test login entry.' }
        Assert-StellarMarkers
        Write-Host 'PASS Silent uninstall removed app, shortcuts, registration, startup and toast identity. Both QA profiles retained.'
    } finally {
        # Never launch an executable read from registry data or delete profile contents.
        if ($seededLogin -and (Get-StellarLogin) -eq $command) {
            Remove-ItemProperty -LiteralPath 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run' -Name Stellar
        }
        # Move only profile folders absent on entry and tagged by this run. The
        # disposable VM discards these fixtures. Keep the original paths reusable.
        foreach ($dir in $dataDirs) {
            $tag = Join-Path $dir $marker
            if ((Test-Path -LiteralPath $tag -PathType Leaf) -and [IO.File]::ReadAllText($tag) -ceq $marker) {
                [IO.Directory]::Move($dir, "$dir.$marker")
            }
        }
        if (!$uninstallAttempted -and (Test-Path -LiteralPath $uninstaller -PathType Leaf)) {
            try { Invoke-StellarSetup $uninstaller $quiet 'cleanup after failure' }
            catch { Write-Warning 'Cleanup did not finish. Discard this unsuccessful VM.' }
        }
    }
}

if ($PreviousInstaller) { Invoke-StellarCycle -Upgrade }
Invoke-StellarCycle

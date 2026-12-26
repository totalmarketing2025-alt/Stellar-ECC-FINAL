# Run against the uninstalled Release bundle on a clean Windows test runner.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Exe)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$binary = (Resolve-Path -LiteralPath $Exe).ProviderPath
$workingDir = Split-Path -Parent $binary
$launched = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$runKey = 'HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Run'

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;

public static class StellarWindowProbe {
    private delegate bool Callback(IntPtr window, IntPtr param);

    [DllImport("user32.dll")] private static extern bool EnumWindows(Callback cb, IntPtr param);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int GetClassName(IntPtr window, StringBuilder name, int length);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string name, string title);
    public static bool HasTray() { return FindWindow("Shell_TrayWnd", null) != IntPtr.Zero; }
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr window);
    [DllImport("user32.dll")] public static extern bool ShowWindowAsync(IntPtr window, int code);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern bool PostMessage(IntPtr window, uint msg, IntPtr w, IntPtr l);

    // MainWindowHandle stops identifying the window once it is hidden.
    public static IntPtr[] Windows(int processId) {
        var found = new List<IntPtr>();
        EnumWindows(delegate(IntPtr window, IntPtr param) {
            uint owner;
            GetWindowThreadProcessId(window, out owner);
            if (owner == processId) {
                var name = new StringBuilder(256);
                GetClassName(window, name, name.Capacity);
                if (name.ToString() == "FLUTTER_RUNNER_WIN32_WINDOW") found.Add(window);
            }
            return true;
        }, IntPtr.Zero);
        return found.ToArray();
    }
}
'@

function Get-StellarRunEntry {
    [Microsoft.Win32.Registry]::GetValue($runKey, 'Stellar', $null)
}
$initialEntry = Get-StellarRunEntry

function Assert-StellarStartupUnchanged {
    if ($initialEntry -cne (Get-StellarRunEntry)) {
        throw 'The app changed the Stellar login setting without user opt-in.'
    }
}

function Start-StellarTestProcess([switch]$AtLogin) {
    $options = @{ FilePath = $binary; WorkingDirectory = $workingDir; PassThru = $true }
    if ($AtLogin) { $options.ArgumentList = '--startup' }
    $child = Start-Process @options
    $launched.Add($child)
    return $child
}

function Wait-StellarWindow {
    param(
        [System.Diagnostics.Process]$Owner,
        [ValidateSet('open','hidden')][string]$State,
        [IntPtr]$Original = [IntPtr]::Zero,
        [int]$Seconds = 15
    )
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        if ($Owner.HasExited) {
            throw "Stellar exited with code $($Owner.ExitCode) while waiting for $State."
        }
        $handles = [StellarWindowProbe]::Windows($Owner.Id)
        if ($handles.Length -gt 1) { throw 'More than one Flutter window in the primary process.' }
        if ($handles.Length -eq 1) {
            $window = $handles[0]
            if ($Original -ne [IntPtr]::Zero -and $window -ne $Original) {
                throw 'The original Stellar window was replaced.'
            }
            $visible = [StellarWindowProbe]::IsWindowVisible($window)
            $iconic = [StellarWindowProbe]::IsIconic($window)
            if (($State -eq 'open' -and $visible -and !$iconic) -or
                ($State -eq 'hidden' -and !$visible)) {
                Assert-StellarStartupUnchanged
                return $window
            }
        }
        Start-Sleep -Milliseconds 200
    } while ($timer.Elapsed.TotalSeconds -lt $Seconds)
    throw "Timed out waiting for $State on process $($Owner.Id)."
}

function Test-StellarReactivation([System.Diagnostics.Process]$Owner, [IntPtr]$Window) {
    $secondary = Start-StellarTestProcess
    if (!$secondary.WaitForExit(15000) -or $secondary.ExitCode -ne 0) {
        throw 'Second launch did not exit cleanly after requesting activation.'
    }
    [void](Wait-StellarWindow $Owner open $Window)
    Write-Host 'PASS Second launch restored the original window and exited.'
}

function Stop-StellarTestProcess([System.Diagnostics.Process]$Owner, [IntPtr]$Window) {
    # Same exit command as the tray menu. WM_CLOSE must only hide the window.
    if (![StellarWindowProbe]::PostMessage($Window, 0x8022, [IntPtr]::Zero, [IntPtr]::Zero)) {
        throw 'Could not request explicit tray exit.'
    }
    if (!$Owner.WaitForExit(15000) -or $Owner.ExitCode -ne 0) {
        throw 'The tray Exit command did not terminate Stellar cleanly.'
    }
    Assert-StellarStartupUnchanged
    Write-Host 'PASS Explicit tray exit terminated the primary process.'
}

try {
    if (![StellarWindowProbe]::HasTray()) {
        Write-Host 'Starting Explorer on the Windows test runner.'
        try {
            Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe')
        } catch {
            Write-Warning "Explorer could not be started. $_"
        }
        for ($i = 0; $i -lt 40 -and ![StellarWindowProbe]::HasTray(); $i++) {
            Start-Sleep -Milliseconds 500
        }
    }
    if ([StellarWindowProbe]::HasTray()) {
        Write-Host 'Shell_TrayWnd detected. Checking window lifecycle with Explorer.'
    } else {
        Write-Warning 'No Shell_TrayWnd. Checking hidden-window fallback only. The tray icon cannot be verified on this machine.'
    }

    $primary = Start-StellarTestProcess
    $hwnd = Wait-StellarWindow $primary open -Seconds 45
    Write-Host 'PASS Normal startup opened one Stellar window.'
    [void][StellarWindowProbe]::ShowWindowAsync($hwnd, 6) # SW_MINIMIZE
    [void](Wait-StellarWindow $primary hidden $hwnd)
    Start-Sleep -Seconds 3
    [void](Wait-StellarWindow $primary hidden $hwnd)
    Write-Host 'PASS Minimize hid the window and preserved the process.'
    Test-StellarReactivation $primary $hwnd
    if (![StellarWindowProbe]::PostMessage($hwnd, 0x0010, [IntPtr]::Zero, [IntPtr]::Zero)) {
        throw 'Could not send WM_CLOSE.'
    }
    [void](Wait-StellarWindow $primary hidden $hwnd)
    Start-Sleep -Seconds 2
    [void](Wait-StellarWindow $primary hidden $hwnd)
    Write-Host 'PASS Closing the window left Stellar running in the background.'
    Test-StellarReactivation $primary $hwnd
    Stop-StellarTestProcess $primary $hwnd

    $startup = Start-StellarTestProcess -AtLogin
    $hwnd = Wait-StellarWindow $startup hidden -Seconds 45
    # Check again after the first rendered frame, not only during startup.
    Start-Sleep -Seconds 6
    [void](Wait-StellarWindow $startup hidden $hwnd)
    Write-Host 'PASS Startup launch remained hidden.'
    # Simulate an automatic resume followed by user activity. This checks
    # window state only. Relay recovery is tested with a loopback server.
    foreach ($kind in @(18, 7)) {
        if (![StellarWindowProbe]::PostMessage($hwnd, 0x0218, [IntPtr]$kind, [IntPtr]::Zero)) {
            throw 'Could not send power resume.'
        }
    }
    Start-Sleep -Seconds 1
    [void](Wait-StellarWindow $startup hidden $hwnd)
    Write-Host 'PASS Resume broadcasts kept the background window hidden.'
    Test-StellarReactivation $startup $hwnd
    Stop-StellarTestProcess $startup $hwnd
    Write-Host 'PASS Login preference unchanged.'
} finally {
    foreach ($child in $launched) {
        if (!$child.HasExited) {
            $child.Kill()
            [void]$child.WaitForExit(5000)
        }
        $child.Dispose()
    }
}

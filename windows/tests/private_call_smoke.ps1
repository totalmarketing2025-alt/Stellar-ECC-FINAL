# Exercise the native plugins on the disposable hosted runner only. No signing,
# installation, production registration or connection to the Stellar services.
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (!$IsWindows -or $env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted') {
    throw 'This check is only for disposable GitHub-hosted Windows runners.'
}
$release = (Resolve-Path 'build/windows/x64/runner/Release').ProviderPath
$env:STELLAR_QA_SQLCIPHER = (Resolve-Path (Join-Path $release 'sqlite3.dll')).ProviderPath
$originalPath = $env:PATH
try {
    # Put the packaged database library before unrelated SQLite installations.
    $env:PATH = "$release;$originalPath"
    $suites = @(
        'test/security'
        'test/windows_notifications_test.dart'
        'test/windows_startup_tile_test.dart'
        'test/windows_relay_resume_test.dart'
        'test/call_signal_authenticator_test.dart'
        'test/call_signal_router_test.dart'
        'test/direct_call_recovery_test.dart'
        'test/group_call_membership_isolation_test.dart'
        'test/group_call_protocol_test.dart'
        'test/group_call_security_limits_test.dart'
    )
    flutter test --no-pub --reporter expanded --concurrency=2 @suites
    if ($LASTEXITCODE -ne 0) { throw 'Windows Flutter tests failed.' }
} finally {
    $env:PATH = $originalPath
}

# Use tracked sources and the same resolved packages in a separate build tree.
# Leave the release target, CMake paths, installer and upload inputs untouched.
$root = Join-Path $env:RUNNER_TEMP ("qa-" + [guid]::NewGuid().ToString('N').Substring(0, 12))
$src = Join-Path $root 'src'
$archive = Join-Path $root 'src.zip'
New-Item -ItemType Directory -Path $root | Out-Null
git archive --format=zip --output=$archive HEAD -- assets lib windows pubspec.yaml l10n.yaml
if ($LASTEXITCODE -ne 0) { throw 'Could not prepare the Windows probe sources.' }
Expand-Archive -LiteralPath $archive -DestinationPath $src
Copy-Item -LiteralPath 'pubspec.lock' -Destination $src -Force
Push-Location $src
try {
    flutter pub get --offline
    if ($LASTEXITCODE -ne 0) { throw 'Could not resolve the local probe packages.' }
    flutter build windows --debug --no-pub --target=windows/tests/private_call_probe.dart
    if ($LASTEXITCODE -ne 0) { throw 'Could not build the native Windows probe.' }
    $bundle = (Resolve-Path 'build/windows/x64/runner/Debug').ProviderPath
    $env:STELLAR_QA_RESULT = Join-Path $root 'status.txt'
    $process = Start-Process -FilePath (Join-Path $bundle 'stellar_ecc.exe') -ArgumentList '--startup' -WorkingDirectory $bundle -PassThru
    try {
        if (!$process.WaitForExit(90000)) {
            throw 'Native Windows privacy check exceeded 90 seconds.'
        }
        $stage = 'startup'
        if (Test-Path -LiteralPath $env:STELLAR_QA_RESULT) {
            $status = Get-Content -Raw -LiteralPath $env:STELLAR_QA_RESULT
            if ($status -cin @('sqlcipher','secure-storage','private-webrtc','passed')) { $stage = $status }
        }
        if ($process.ExitCode -ne 0 -or $stage -cne 'passed') {
            throw "Native Windows privacy check failed at $stage."
        }
        Write-Host 'PASS Packaged SQLCipher and temporary Windows secure-storage record.'
        Write-Host 'PASS Native WebRTC offer/answer with no direct ICE candidates when TURN is unavailable.'
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
} finally {
    Pop-Location
    # RUNNER_TEMP is automatically discarded. Do not recursively delete the
    # Flutter plugin links in the temporary copy or touch the release tree.
}

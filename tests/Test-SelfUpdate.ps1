[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$repository = 'SandrikPff/Zapret_app_Pff'
$expected = (Select-Xml -LiteralPath (Join-Path $PSScriptRoot '../src/Zapret_app_Pff/Zapret_app_Pff.csproj') -XPath '/Project/PropertyGroup/Version').Node.InnerText
$release = Invoke-RestMethod "https://api.github.com/repos/$repository/releases/latest"
if ($release.tag_name -ne "v$expected") {
    throw "Expected stable release v$expected, GitHub returned $($release.tag_name)."
}

$root = Join-Path $env:ProgramFiles 'Zapret_app_Pff'
if (Test-Path -LiteralPath $root) {
    throw 'The self-update check requires a fresh Windows runner.'
}
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$data = Join-Path $root "data/$sid"
$settings = Join-Path $data 'settings.json'
$installed = Join-Path $root 'app/Zapret_app_Pff.exe'
New-Item -ItemType Directory -Path $data -Force | Out-Null
@{
    UpdateTestInitialized = $true
    AutoUpdate = $false
    AutoUpdateApp = $true
    DisableUpdateNotices = $true
    AutoTest = $false
    StartInTray = $false
    AutoConnect = $false
    AutoRecover = $false
    Accent = '#3A7BD5'
} | ConvertTo-Json | Set-Content -LiteralPath $settings -Encoding utf8NoBOM

$setup = Join-Path $env:RUNNER_TEMP 'Zapret_app_Pff-test.exe'
$betaUrl = "https://github.com/$repository/releases/download/v1.1.0-test.1/Zapret_app_Pff.exe"
Invoke-WebRequest -Uri $betaUrl -OutFile $setup -TimeoutSec 90
if ((Get-FileHash -LiteralPath $setup).Hash -ne 'f2d1537ff53a3ed4f4101777efa48e559a1de2906b3d907ed6ccea86fae3cd8b') {
    throw 'Unexpected checksum for the test installer.'
}
try {
    $installer = Start-Process -FilePath $setup -PassThru
    if (!$installer.WaitForExit(60000)) {
        throw 'Test installer timed out.'
    }
    if ($installer.ExitCode) {
        throw "Test installer exited with code $($installer.ExitCode)."
    }
    $initial = [Diagnostics.FileVersionInfo]::GetVersionInfo($installed).FileVersion
    if ($initial -ne '1.1.0.0') {
        throw "Expected to start at 1.1.0.0, installed $initial."
    }
    Write-Host "Started with installed version $initial."

    $deadline = (Get-Date).AddMinutes(4)
    $startupTask = $null
    do {
        Start-Sleep -Seconds 2
        if (!(Test-Path -LiteralPath $installed)) { continue }
        $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($installed).FileVersion
        $running = Get-Process -Name 'Zapret_app_Pff' -ErrorAction SilentlyContinue |
            Where-Object { $_.Path -eq $installed }
        $startupTask = Get-ScheduledTask -TaskName "Zapret_app_Pff-$sid" -ErrorAction SilentlyContinue
        if ($version -eq "$expected.0" -and $running -and $startupTask) { break }
    } while ((Get-Date) -lt $deadline)

    $settingsAfter = Get-Content -Raw -LiteralPath $settings | ConvertFrom-Json
    $registered = Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Zapret_app_Pff' 'DisplayVersion'
    if ($version -ne "$expected.0" -or !$running -or $registered -ne $expected) {
        throw "Self-update failed. Installed $version, registered $registered, running $($running.Id)."
    }
    if (!$startupTask -or $startupTask.State -eq 'Disabled' -or
        $startupTask.Actions.Execute -ne $installed -or $startupTask.Actions.Arguments -ne '--tray') {
        throw 'The new installation did not register the expected tray startup task.'
    }
    if (!$settingsAfter.AutoUpdate -or !$settingsAfter.AutoUpdateApp -or $settingsAfter.DisableUpdateNotices -or
        !$settingsAfter.AutoTest -or !$settingsAfter.StartInTray -or !$settingsAfter.AutoConnect -or
        !$settingsAfter.AutoRecover -or $settingsAfter.UpdateTestInitialized -or $settingsAfter.Accent -ne '#3A7BD5') {
        throw 'Settings were not migrated from the test installation as expected.'
    }
    Write-Host "Self-update passed. The application installed $expected from GitHub and relaunched."
}
finally {
    $log = Join-Path $data 'pilot.log'
    if (Test-Path -LiteralPath $log) {
        Get-Content -LiteralPath $log -Tail 30
    }
}

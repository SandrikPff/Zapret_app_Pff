[CmdletBinding()]
param([string]$CandidateInstaller)

$ErrorActionPreference = 'Stop'
$repository = 'SandrikPff/Zapret_app_Pff'
$expected = (Select-Xml -LiteralPath (Join-Path $PSScriptRoot '../src/Zapret_app_Pff/Zapret_app_Pff.csproj') -XPath '/Project/PropertyGroup/Version').Node.InnerText
$manual = ![string]::IsNullOrEmpty($CandidateInstaller)
if (!$manual) {
    $release = Invoke-RestMethod "https://api.github.com/repos/$repository/releases/latest"
    if ($release.tag_name -ne "v$expected") {
        throw "Expected stable release v$expected, GitHub returned $($release.tag_name)."
    }
}

$root = Join-Path $env:ProgramFiles 'Zapret_app_Pff'
if (Test-Path -LiteralPath $root) {
    throw 'The upgrade check requires a fresh Windows runner.'
}
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$data = Join-Path $root "data/$sid"
$settings = Join-Path $data 'settings.json'
$installed = Join-Path $root 'app/Zapret_app_Pff.exe'
New-Item -ItemType Directory -Path $data -Force | Out-Null
@{
    AutoUpdate = $false
    AutoUpdateApp = !$manual
    DisableUpdateNotices = $true
    AutoTest = $false
    StartInTray = $true
    AutoConnect = $false
    AutoRecover = $false
    Accent = '#3A7BD5'
} | ConvertTo-Json | Set-Content -LiteralPath $settings -Encoding utf8NoBOM

function Invoke-Installer([string]$Path) {
    $installer = Start-Process -FilePath $Path -PassThru
    if (!$installer.WaitForExit(60000)) {
        throw "Installer timed out: $Path"
    }
    if ($installer.ExitCode) {
        throw "Installer exited with code $($installer.ExitCode): $Path"
    }
}

function Get-AppProcess {
    Get-Process -Name 'Zapret_app_Pff' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -eq $installed } | Select-Object -First 1
}

function Wait-ForExitEvent {
    $deadline = (Get-Date).AddSeconds(30)
    do {
        $request = $null
        if ([Threading.EventWaitHandle]::TryOpenExisting('Global\Zapret_app_Pff.Exit', [ref]$request)) {
            return $request
        }
        Start-Sleep -Milliseconds 250
    } while ((Get-Date) -lt $deadline)
    throw 'The app did not create its graceful exit event.'
}

$setup = Join-Path $env:RUNNER_TEMP 'Zapret_app_Pff-1.1.3.exe'
Invoke-WebRequest -Uri "https://github.com/$repository/releases/download/v1.1.3/Zapret_app_Pff.exe" -OutFile $setup -TimeoutSec 90
if ((Get-FileHash -LiteralPath $setup).Hash -ne '0454332927cd11f6c8c3e48022d006463a894226aabb7bb3979117aeeb4d50cc') {
    throw 'Unexpected checksum for the previous stable installer.'
}
try {
    Invoke-Installer $setup
    $initial = [Diagnostics.FileVersionInfo]::GetVersionInfo($installed).FileVersion
    if ($initial -ne '1.1.3.0') {
        throw "Expected to start at 1.1.3.0, installed $initial."
    }
    Write-Host "Started with installed version $initial."
    if ($manual) {
        $previousProcess = Get-AppProcess
        if (!$previousProcess) {
            throw 'The previous version did not start.'
        }
        $request = Wait-ForExitEvent
        try { [void]$request.Set() }
        finally { $request.Dispose() }
        if (!$previousProcess.WaitForExit(25000)) {
            throw 'The previous version did not exit.'
        }
        Invoke-Installer (Resolve-Path -LiteralPath $CandidateInstaller).Path
    }

    $deadline = (Get-Date).AddMinutes(4)
    $startupTask = $null
    do {
        Start-Sleep -Seconds 2
        if (!(Test-Path -LiteralPath $installed)) { continue }
        $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($installed).FileVersion
        $running = Get-AppProcess
        $startupTask = Get-ScheduledTask -TaskName "Zapret_app_Pff-$sid" -ErrorAction SilentlyContinue
        if ($version -eq "$expected.0" -and $running -and $startupTask) { break }
    } while ((Get-Date) -lt $deadline)

    $settingsAfter = Get-Content -Raw -LiteralPath $settings | ConvertFrom-Json
    $registered = Get-ItemPropertyValue 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Zapret_app_Pff' 'DisplayVersion'
    if ($version -ne "$expected.0" -or !$running -or $registered -ne $expected) {
        throw "Upgrade failed. Installed $version, registered $registered, running $($running.Id)."
    }
    if (!$startupTask -or $startupTask.State -eq 'Disabled' -or
        $startupTask.Actions.Execute -ne $installed -or $startupTask.Actions.Arguments -ne '--tray') {
        throw 'The new installation did not retain the expected tray startup task.'
    }
    if ($settingsAfter.AutoUpdate -or $settingsAfter.AutoUpdateApp -ne (!$manual) -or !$settingsAfter.DisableUpdateNotices -or
        $settingsAfter.AutoTest -or !$settingsAfter.StartInTray -or $settingsAfter.AutoConnect -or
        $settingsAfter.AutoRecover -or $settingsAfter.Accent -ne '#3A7BD5') {
        throw 'The upgrade did not retain the saved preferences.'
    }
    if ($manual) {
        Write-Host "Manual upgrade passed. The installer launched version $expected with the saved preferences."
        & (Join-Path $PSScriptRoot 'Test-Tray.ps1') -Executable $installed -Process $running
    }
    else {
        Write-Host "Self-update passed. The application installed $expected from GitHub and relaunched."
    }
}
finally {
    $log = Join-Path $data 'pilot.log'
    if (Test-Path -LiteralPath $log) {
        Get-Content -LiteralPath $log -Tail 30
    }
}

[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Executable,
    [Parameter(Mandatory)][Diagnostics.Process]$Process
)

$ErrorActionPreference = 'Stop'
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class TrayCheck
{
    [StructLayout(LayoutKind.Sequential)]
    private struct Identifier
    {
        public uint Size;
        public IntPtr Window;
        public uint Id;
        public Guid Guid;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Rect
    {
        public int Left, Top, Right, Bottom;
    }

    [DllImport("shell32.dll")]
    private static extern int Shell_NotifyIconGetRect(ref Identifier identifier, out Rect bounds);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr FindWindow(string className, string title);

    public static bool TaskbarReady => FindWindow("Shell_TrayWnd", null) != IntPtr.Zero;

    public static bool AppIconRegistered()
    {
        var id = new Identifier
        {
            Size = (uint)Marshal.SizeOf(typeof(Identifier)),
            Guid = new Guid("8818CF29-11F3-47D9-90F2-EE0EA2C91357")
        };
        return Shell_NotifyIconGetRect(ref id, out _) == 0;
    }
}
'@

$request = [Threading.EventWaitHandle]::OpenExisting('Global\Zapret_app_Pff.Exit')
try { [void]$request.Set() }
finally { $request.Dispose() }
if (!$Process.WaitForExit(25000)) {
    throw 'The app did not exit for the tray startup check.'
}

$trayProcess = Start-Process -FilePath $Executable -ArgumentList '--tray' -PassThru
if (![TrayCheck]::TaskbarReady) {
    Start-Process -FilePath (Join-Path $env:WINDIR 'explorer.exe')
}
$deadline = (Get-Date).AddSeconds(35)
do {
    if ($trayProcess.HasExited) {
        throw 'The app terminated while starting in tray mode.'
    }
    if ([TrayCheck]::AppIconRegistered()) {
        Write-Host 'Explorer confirmed the notification icon after startup with --tray.'
        return
    }
    Start-Sleep -Seconds 1
} while ((Get-Date) -lt $deadline)
if ([TrayCheck]::TaskbarReady) {
    throw 'Explorer is running, but the notification icon is missing.'
}

$trayProcess.Refresh()
if ($trayProcess.MainWindowHandle -eq 0) {
    throw 'The taskbar is unavailable and the app did not show its fallback window.'
}
Write-Host 'Explorer is unavailable in this session. The app opened the fallback window.'

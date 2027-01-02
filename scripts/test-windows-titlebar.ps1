# Opens the packaged app and checks that its content starts below the titlebar.
param([Parameter(Mandatory)][string]$Zip, [string]$Screenshot)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class Win {
    [StructLayout(LayoutKind.Sequential)] public struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)] public struct Point { public int X, Y; }
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr window, out Rect rect);
    [DllImport("user32.dll")] public static extern bool ClientToScreen(IntPtr window, ref Point point);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int index);
}
'@
[Win]::SetProcessDPIAware() | Out-Null
$directory = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
Expand-Archive $Zip $directory
$app = Start-Process (Join-Path $directory 'oars-native-windows\bin\oars-native.exe') -PassThru
try {
    for ($i = 0; $i -lt 60 -and $app.MainWindowHandle -eq 0; $i++) {
        Start-Sleep -Milliseconds 500
        $app.Refresh()
    }
    $window = $app.MainWindowHandle
    if ($window -eq 0) { throw 'The app did not open a window' }
    foreach ($state in 'restored', 'maximized') {
        [Win]::ShowWindow($window, $(if ($state -eq 'maximized') { 3 } else { 9 })) | Out-Null
        [Win]::SetForegroundWindow($window) | Out-Null
        Start-Sleep 3
        $outer = New-Object Win+Rect
        $content = New-Object Win+Point
        [Win]::GetWindowRect($window, [ref]$outer) | Out-Null
        [Win]::ClientToScreen($window, [ref]$content) | Out-Null
        if ($Screenshot) {
            $bitmap = New-Object System.Drawing.Bitmap ([Win]::GetSystemMetrics(0)), ([Win]::GetSystemMetrics(1))
            [System.Drawing.Graphics]::FromImage($bitmap).CopyFromScreen(0, 0, 0, 0, $bitmap.Size)
            $bitmap.Save("$Screenshot-$state.png")
        }
        $caption = $content.Y - $outer.Top
        "$state`: content starts $caption px below the window's top edge"
        # SM_CYCAPTION: the height of a standard caption.
        if ($caption -lt [Win]::GetSystemMetrics(4)) { throw "The app draws under the $state titlebar" }
    }
} finally {
    Stop-Process $app -Force -ErrorAction SilentlyContinue
}

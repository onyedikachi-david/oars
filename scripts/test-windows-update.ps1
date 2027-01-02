# Installs an older release, then updates it with the app's own install helper.
param([Parameter(Mandatory)][string]$Packages, [string]$From = '0.9.0')
$ErrorActionPreference = 'Stop'
$helper = Get-Content -Raw (Join-Path $PSScriptRoot '..\app\native\src\core\update_install\install.ps1')
$powershell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$root = Join-Path $env:LOCALAPPDATA 'Oars'
$exe = Join-Path $root 'bin\oars-native.exe'
$work = Join-Path $env:RUNNER_TEMP 'oars update test'
New-Item -ItemType Directory -Force $work | Out-Null

Expand-Archive (Join-Path $Packages 'oars-native-windows-x86_64.zip') (Join-Path $work 'new') -Force
$expected = (Get-FileHash (Join-Path $work 'new\oars-native-windows\bin\oars-native.exe')).Hash

function Assert($condition, $message) { if (-not $condition) { throw $message } }

function Install($kind, $file) {
    if ($kind -eq 'msi') {
        $result = Start-Process msiexec.exe -ArgumentList ('/i "' + $file + '" /qn /norestart') -Wait -PassThru
    } else {
        $result = Start-Process $file -ArgumentList '/S' -Wait -PassThru
    }
    Assert ($result.ExitCode -eq 0) "$kind install failed: $($result.ExitCode)"
}

function AssertKind($kind) {
    $env:OARS_TEST_KIND = $kind
    $env:OARS_TEST_EXE = $exe
    $core = Join-Path $PSScriptRoot '..\app\native\src\core\updater.zig'
    $options = Join-Path $work 'options.zig'
    Set-Content $options 'pub const version: []const u8 = "0.0.1";'
    zig test --dep build_options "-Mroot=$core" "-Mbuild_options=$options" -lc --test-filter 'the install location'
    Assert ($LASTEXITCODE -eq 0) "The app does not recognize a $kind install"
}

function Update($kind, $file, $relaunch = '0') {
    # Stands in for a running Oars that exits shortly after starting the helper.
    $app = Start-Process $powershell -ArgumentList '-NoProfile -Command Start-Sleep 3' -PassThru -WindowStyle Hidden
    $env:OARS_UPDATE_PID = $app.Id
    $env:OARS_UPDATE_KIND = $kind
    $env:OARS_UPDATE_FILE = $file
    $env:OARS_UPDATE_TARGET = $root
    $env:OARS_UPDATE_EXE = $exe
    $env:OARS_UPDATE_DIR = $work
    $env:OARS_UPDATE_VERSION = '9.9.9'
    $env:OARS_UPDATE_RELAUNCH = $relaunch
    # ArgumentList passes the script the way the app does: one quoted argument.
    $info = [System.Diagnostics.ProcessStartInfo]::new($powershell)
    $info.UseShellExecute = $false
    foreach ($argument in '-NoProfile', '-NonInteractive', '-Command', $helper) { $info.ArgumentList.Add($argument) }
    $process = [System.Diagnostics.Process]::Start($info)
    Assert ($process.WaitForExit(180000)) 'The helper did not finish'
    return $process.ExitCode
}

# Stands in for an open Oars window.
$deferred = Join-Path $work 'install-deferred'
$window = Join-Path $work 'window.exe'
Set-Content (Join-Path $work 'window.zig') @'
extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
pub fn main() void {
    Sleep(300000);
}
'@
zig build-exe (Join-Path $work 'window.zig') "-femit-bin=$window"
Assert ($LASTEXITCODE -eq 0) 'Could not build the stand-in window'

foreach ($kind in 'msi', 'nsis') {
    $suffix = if ($kind -eq 'msi') { 'windows-x86_64.msi' } else { 'windows-x86_64-setup.exe' }
    $old = Join-Path $work "old-$suffix"
    Invoke-WebRequest "https://github.com/onyedikachi-david/oars/releases/download/v$From/oars-native-v$From-$suffix" -OutFile $old
    Install $kind $old
    Assert ((Get-FileHash $exe).Hash -ne $expected) 'The old and new builds are the same'

    $bad = Join-Path $work "bad-$suffix"
    Set-Content $bad 'not an installer'
    Assert ((Update $kind $bad) -ne 0) "$kind accepted a broken package"
    Assert ((Get-Content (Join-Path $work 'install-failed')) -eq '9.9.9') 'A failed install was not recorded'
    Assert (Test-Path $exe) 'A failed install removed the app'

    $new = Join-Path $work "new-$suffix"
    Copy-Item (Join-Path $Packages "oars-native-$suffix") $new

    # With another window open, a restart reopens Oars and keeps the request.
    Copy-Item $exe "$exe.saved"
    Copy-Item $window $exe -Force
    Start-Process $exe -WindowStyle Hidden
    Assert ((Update $kind $new '1') -eq 0) "$kind restart with another window failed"
    $windows = @(Get-Process -Name 'oars-native')
    Assert ($windows.Count -eq 2) "Expected Oars to reopen, found $($windows.Count) windows"
    Assert (Test-Path $new) 'The waiting package was removed'
    Assert ((Get-Content $deferred) -eq '9.9.9') 'The restart request was not kept'
    $windows | Stop-Process -Force
    $windows | Wait-Process -ErrorAction SilentlyContinue
    Move-Item "$exe.saved" $exe -Force

    Assert ((Update $kind $new) -eq 0) "$kind update failed"
    Assert ((Get-FileHash $exe).Hash -eq $expected) "$kind update did not replace the app"
    Assert (-not (Test-Path $new)) 'The installed package was not cleaned up'
    Assert (-not (Test-Path (Join-Path $work 'install-failed'))) 'The failure marker was not cleared'
    Assert (-not (Test-Path $deferred)) 'The restart request was not cleared'
    AssertKind $kind

    if ($kind -eq 'msi') {
        # The UpgradeCode from packaging/windows/oars.wxs finds every installed version.
        $installer = New-Object -ComObject WindowsInstaller.Installer
        $installed = @($installer.RelatedProducts('{A9F7D2E4-6B31-4C8E-9D15-2F4A8C7B1E03}'))
        Assert ($installed.Count -eq 1) "Expected one installed Oars, found $($installed.Count)"
        $perMachine = $installer.ProductInfo($installed[0], 'AssignmentType')
        Assert ($perMachine -eq '0') 'The MSI installed for all users, so updates would need an administrator'
        $result = Start-Process msiexec.exe -ArgumentList ('/x ' + $installed[0] + ' /qn') -Wait -PassThru
        Assert ($result.ExitCode -eq 0) 'Uninstall failed'

        Copy-Item (Join-Path $work 'new\oars-native-windows') $root -Recurse -Force
        AssertKind 'portable'
        Remove-Item $root -Recurse -Force
    }
    Write-Host "$kind update: ok"
}

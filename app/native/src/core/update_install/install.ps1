# Runs after Oars exits. All input arrives in OARS_UPDATE_* variables.
$ErrorActionPreference = 'Stop'
$file = $env:OARS_UPDATE_FILE
$exe = $env:OARS_UPDATE_EXE
$marker = Join-Path $env:OARS_UPDATE_DIR 'install-failed'
$deferred = Join-Path $env:OARS_UPDATE_DIR 'install-deferred'
$relaunch = $env:OARS_UPDATE_RELAUNCH -eq '1'
$version = $env:OARS_UPDATE_VERSION
$code = 0
$owned = $false
try {
    $app = Get-Process -Id ([int]$env:OARS_UPDATE_PID) -ErrorAction SilentlyContinue
    if ($app -and -not $app.WaitForExit(120000)) { throw 'Oars did not exit' }

    # Two closing windows each start a helper, and only one may run the installer.
    $mutex = New-Object System.Threading.Mutex($false, 'Local\OarsNativeUpdate')
    try { $owned = $mutex.WaitOne(180000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { throw 'Another update is still running' }

    # Nothing to install: another window is still open, so the package waits for
    # the last one to close, or the other helper has already installed it.
    $others = Get-Process -Name 'oars-native' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe }
    if ($others -or -not (Test-Path -LiteralPath $file)) {
        $result = $null
        # Oars reads this when it reopens, and installs the update on its next exit.
        if ($others -and $relaunch) { Set-Content -LiteralPath $deferred -Value $version -NoNewline -Encoding Ascii }
    } elseif ($env:OARS_UPDATE_KIND -eq 'msi') {
        $quote = [string][char]34
        $log = Join-Path $env:OARS_UPDATE_DIR 'install.log'
        $arguments = '/i ' + $quote + $file + $quote + ' /passive /norestart REINSTALLMODE=amus /l*v ' + $quote + $log + $quote
        $result = Start-Process -FilePath 'msiexec.exe' -ArgumentList $arguments -Wait -PassThru
    } else {
        # NSIS takes /D last and unquoted, even when the path has spaces.
        $result = Start-Process -FilePath $file -ArgumentList ('/S /D=' + $env:OARS_UPDATE_TARGET) -Wait -PassThru
    }
    if ($result) {
        if ($result.ExitCode -notin 0, 1641, 3010) { throw ('Installer exit code ' + $result.ExitCode) }
        Remove-Item -LiteralPath $file, $marker, $deferred -Force -ErrorAction SilentlyContinue
    }
} catch {
    Remove-Item -LiteralPath $deferred -Force -ErrorAction SilentlyContinue
    Set-Content -LiteralPath $marker -Value $version -NoNewline -Encoding Ascii
    $code = 1
} finally {
    if ($owned) { $mutex.ReleaseMutex() }
}
if ($relaunch -and (Test-Path -LiteralPath $exe)) {
    Remove-Item Env:OARS_UPDATE_*
    Start-Process -FilePath $exe
}
exit $code

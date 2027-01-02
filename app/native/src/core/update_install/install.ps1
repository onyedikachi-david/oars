# Runs after Oars exits. All input arrives in OARS_UPDATE_* variables.
$ErrorActionPreference = 'Stop'
$file = $env:OARS_UPDATE_FILE
$exe = $env:OARS_UPDATE_EXE
$marker = Join-Path $env:OARS_UPDATE_DIR 'install-failed'
$relaunch = $env:OARS_UPDATE_RELAUNCH -eq '1'
$version = $env:OARS_UPDATE_VERSION
$code = 0
try {
    $app = Get-Process -Id ([int]$env:OARS_UPDATE_PID) -ErrorAction SilentlyContinue
    if ($app -and -not $app.WaitForExit(120000)) { throw 'Oars did not exit' }

    # Another window of the same installation is open. Its own exit installs the update.
    $others = Get-Process -Name 'oars-native' -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe }
    if ($others) { exit 0 }

    if ($env:OARS_UPDATE_KIND -eq 'msi') {
        $quote = [string][char]34
        $log = Join-Path $env:OARS_UPDATE_DIR 'install.log'
        $arguments = '/i ' + $quote + $file + $quote + ' /passive /norestart REINSTALLMODE=amus /l*v ' + $quote + $log + $quote
        $result = Start-Process -FilePath 'msiexec.exe' -ArgumentList $arguments -Wait -PassThru
    } else {
        # NSIS takes /D last and unquoted, even when the path has spaces.
        $result = Start-Process -FilePath $file -ArgumentList ('/S /D=' + $env:OARS_UPDATE_TARGET) -Wait -PassThru
    }
    if ($result.ExitCode -notin 0, 1641, 3010) { throw ('Installer exit code ' + $result.ExitCode) }
    Remove-Item -LiteralPath $file, $marker -Force -ErrorAction SilentlyContinue
} catch {
    Set-Content -LiteralPath $marker -Value $version -NoNewline -Encoding Ascii
    $code = 1
}
if ($relaunch -and (Test-Path -LiteralPath $exe)) {
    Remove-Item Env:OARS_UPDATE_*
    Start-Process -FilePath $exe
}
exit $code

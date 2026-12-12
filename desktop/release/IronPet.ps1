# Starts the ironpet host in the background, then the desktop app. The app talks to the host on 127.0.0.1.
#
# The first start has no pairing, so the host runs with --auto-allow (it accepts it on 127.0.0.1 only) and the app pairs with
# the link the host prints. Later starts run the host without --auto-allow and the app reuses its stored pairing.
# The host's output goes to %LOCALAPPDATA%\IronPet\host.log.
param([string[]]$AppArgs = @())
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = if ($env:IRONPET_ROOT) { $env:IRONPET_ROOT } else { Join-Path $env:LOCALAPPDATA 'IronPet' }
New-Item -ItemType Directory -Force -Path $root | Out-Null
$log = Join-Path $root 'host.log'
$errLog = Join-Path $root 'host.err.log'
$pairingFile = Join-Path (Join-Path $env:APPDATA 'IronPet') 'desktop-pairing.json'

$link = $null
if (-not (Get-Process -Name 'IronPetHost' -ErrorAction SilentlyContinue)) {
    $hostArgs = @()
    if (-not (Test-Path $pairingFile)) { $hostArgs += '--auto-allow' }
    $startArgs = @{
        FilePath = Join-Path $here 'IronPetHost.exe'
        WindowStyle = 'Hidden'
        RedirectStandardOutput = $log
        RedirectStandardError = $errLog
        PassThru = $true
    }
    if ($hostArgs.Count -gt 0) { $startArgs.ArgumentList = $hostArgs }
    $hostProcess = Start-Process @startArgs
    # The host prints "ironpet host listening ..." and, on the first start, "pairing loopback <link>" once it serves requests.
    $deadline = (Get-Date).AddSeconds(30)
    while ((Get-Date) -lt $deadline) {
        if ($hostProcess.HasExited) { break }
        $text = if (Test-Path $log) { Get-Content -Raw $log } else { '' }
        if ($text -match 'pairing loopback (ironpet://\S+)') { $link = $Matches[1]; break }
        Start-Sleep -Milliseconds 200
    }
}

$app = Join-Path $here 'ironpet.exe'
if ($link -and -not (Test-Path $pairingFile)) { $AppArgs = @('--pair', $link) + $AppArgs }
$appProcess = if ($AppArgs.Count -gt 0) { Start-Process -FilePath $app -ArgumentList $AppArgs -PassThru } else { Start-Process -FilePath $app -PassThru }
"$(Get-Date -Format o) started ironpet.exe, process $($appProcess.Id)" | Add-Content -Path (Join-Path $root 'launcher.log')

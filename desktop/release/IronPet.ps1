# Starts the desktop app, ironpet.exe, with the arguments given. The app starts IronPetHost.exe itself (output in
# %LOCALAPPDATA%\IronPet\host.log), pairs with it on the first start and starts it again if it stops.
param([string[]]$AppArgs = @())
$ErrorActionPreference = 'Stop'

$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$app = Join-Path $here 'ironpet.exe'
$appProcess = if ($AppArgs.Count -gt 0) { Start-Process -FilePath $app -ArgumentList $AppArgs -PassThru } else { Start-Process -FilePath $app -PassThru }
$root = if ($env:IRONPET_ROOT) { $env:IRONPET_ROOT } else { Join-Path $env:LOCALAPPDATA 'IronPet' }
New-Item -ItemType Directory -Force -Path $root | Out-Null
"$(Get-Date -Format o) started ironpet.exe, process $($appProcess.Id)" | Add-Content -Path (Join-Path $root 'launcher.log')

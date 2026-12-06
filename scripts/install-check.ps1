# Installs, starts and removes Wonder Comet on a Windows runner the way a person would,
# from the real WonderComet-Setup.exe. One phase per workflow step, so each has its own time limit.
#
#   install-check.ps1 -Phase install -Installer <path to WonderComet-Setup.exe>
#   install-check.ps1 -Phase launch      # start with a throwaway profile, wait for health, quit, ports released
#   install-check.ps1 -Phase uninstall   # run the uninstaller, confirm the program is gone
param(
  [Parameter(Mandatory = $true)][ValidateSet('install', 'launch', 'uninstall')][string]$Phase,
  [string]$Installer = ''
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$work = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { $env:TEMP }
$profileDir = Join-Path $work 'wc-install-profile'
$ports = 47820, 47821

function Get-Entry {
  Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall' -ErrorAction SilentlyContinue |
    ForEach-Object { Get-ItemProperty $_.PSPath } | Where-Object { $_.DisplayName -like 'Wonder Comet*' } | Select-Object -First 1
}
function Get-InstallFolder($entry) {
  if ($entry.InstallLocation) { return $entry.InstallLocation.Trim('"') }
  if ($entry.DisplayIcon) { return Split-Path (($entry.DisplayIcon -split ',')[0].Trim('"')) }
  if ($entry.UninstallString -match '"([^"]+)"') { return Split-Path $Matches[1] }
  throw 'The installed-programs entry does not say where Wonder Comet is.'
}
function Test-PortFree([int]$port) {
  $listener = New-Object Net.Sockets.TcpListener ([Net.IPAddress]::Loopback, $port)
  try { $listener.Start(); $listener.Stop(); return $true } catch { return $false }
}
function Wait-Until([scriptblock]$test, [int]$seconds, [string]$what) {
  $deadline = (Get-Date).AddSeconds($seconds)
  while ((Get-Date) -lt $deadline) { if (& $test) { return }; Start-Sleep -Seconds 2 }
  throw "Timed out after $seconds s waiting for $what."
}
function Get-Health([string]$url) {
  try { return Invoke-RestMethod -Uri $url -TimeoutSec 5 } catch { return $null }
}

if ($Phase -eq 'install') {
  if (-not (Test-Path -LiteralPath $Installer)) { throw "Installer not found: $Installer" }
  if (Get-Entry) { throw 'Wonder Comet is already installed on this machine; this check needs a clean one.' }
  Write-Host ('Installer: {0:N0} MB' -f ((Get-Item -LiteralPath $Installer).Length / 1MB))
  $started = Get-Date
  $setup = Start-Process -FilePath $Installer -ArgumentList '/S' -PassThru
  if (-not $setup.WaitForExit(8 * 60 * 1000)) { $setup.Kill(); throw 'The installer was still running after 8 minutes.' }
  if ($setup.ExitCode -ne 0) { throw "The installer exited with code $($setup.ExitCode)." }
  # The setup program can hand over to a copy of itself; wait for the entry it writes last.
  Wait-Until { [bool](Get-Entry) } 120 'the installed-programs entry'
  $entry = Get-Entry
  $folder = Get-InstallFolder $entry
  $exe = Join-Path $folder 'WonderComet.exe'
  if (-not (Test-Path -LiteralPath $exe)) { throw "Installed, but $exe is missing." }
  if (-not (Test-Path -LiteralPath (Join-Path $folder 'resources\stack\stack.json'))) { throw 'Installed, but the local editor (resources\stack) is missing.' }
  if (-not $entry.UninstallString) { throw 'Installed, but there is no uninstaller entry.' }
  Write-Host ("Installed Wonder Comet {0} to {1} in {2:N0} s" -f $entry.DisplayVersion, $folder, ((Get-Date) - $started).TotalSeconds)
  if (Get-Process WonderComet -ErrorAction SilentlyContinue) { throw 'A silent install must not start the program.' }
  exit 0
}

if ($Phase -eq 'launch') {
  $entry = Get-Entry
  if (-not $entry) { throw 'Wonder Comet is not installed.' }
  $exe = Join-Path (Get-InstallFolder $entry) 'WonderComet.exe'
  foreach ($port in $ports) { if (-not (Test-PortFree $port)) { throw "Port $port is already in use before starting." } }
  New-Item -ItemType Directory -Force $profileDir | Out-Null
  $app = Start-Process -FilePath $exe -ArgumentList "--user-data-dir=`"$profileDir`"" -PassThru
  Write-Host "Started $exe (process $($app.Id)) with profile $profileDir"
  try {
    $ready = { param($h) $h -and $h.edition -eq 'desktop' -and $h.renderer -eq $true -and $h.worker_ready -eq $true }
    Wait-Until {
      if ($app.HasExited) { throw "Wonder Comet exited with code $($app.ExitCode) before it was ready." }
      (& $ready (Get-Health 'http://127.0.0.1:47821/api/health')) -and (& $ready (Get-Health 'http://127.0.0.1:47820/api/health'))
    } 420 'the API and studio health endpoints'
    Write-Host ('API health:    ' + (Get-Health 'http://127.0.0.1:47821/api/health' | ConvertTo-Json -Compress))
    Write-Host ('Studio health: ' + (Get-Health 'http://127.0.0.1:47820/api/health' | ConvertTo-Json -Compress))
    $page = Invoke-WebRequest -Uri 'http://127.0.0.1:47820/studio' -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 30 -ErrorAction SilentlyContinue
    if (-not $page -or [int]$page.StatusCode -ge 400) { throw "The studio page did not answer (status $([int]$page.StatusCode))." }
    Write-Host "Studio page answered $([int]$page.StatusCode)."
    if (Test-Path (Join-Path $profileDir 'data')) { Write-Host 'The throwaway profile holds the library.' }
    else { Write-Host '::warning::The library was not created in the throwaway profile folder.' }

    # Quit the way a person does: close the window. Never a forced stop, which would hide a shutdown fault.
    $main = Get-Process -Id $app.Id
    $main.Refresh()
    Wait-Until { $main.Refresh(); $main.MainWindowHandle -ne [IntPtr]::Zero } 60 'the main window'
    if (-not $main.CloseMainWindow()) { throw 'The main window did not accept the close request.' }
    if (-not $app.WaitForExit(90 * 1000)) { throw 'Wonder Comet was still running 90 s after its window was closed.' }
    Write-Host "Wonder Comet quit with code $($app.ExitCode)."
    Wait-Until { (Test-PortFree 47820) -and (Test-PortFree 47821) } 30 'ports 47820 and 47821 to be released'
    Write-Host 'Both ports are released.'
    $left = Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith((Split-Path $exe), [StringComparison]::OrdinalIgnoreCase) }
    if ($left) { throw ('Processes from the installed program are still running: ' + (($left | ForEach-Object { "$($_.Name) ($($_.ProcessId))" }) -join ', ')) }
    if ($app.ExitCode -ne 0) { throw "Wonder Comet quit with code $($app.ExitCode)." }
  } finally {
    # Leave nothing running on a failure, so the uninstall step and the runner are not held up.
    Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -and $_.ExecutablePath.StartsWith((Split-Path $exe), [StringComparison]::OrdinalIgnoreCase) } |
      ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
  }
  exit 0
}

if ($Phase -eq 'uninstall') {
  $entry = Get-Entry
  if (-not $entry) { throw 'Wonder Comet is not installed.' }
  $folder = Get-InstallFolder $entry
  if ($entry.UninstallString -notmatch '"([^"]+)"') { throw "Unexpected uninstall command: $($entry.UninstallString)" }
  $uninstaller = $Matches[1]
  if (-not (Test-Path -LiteralPath $uninstaller)) { throw "The uninstaller is missing: $uninstaller" }
  # /currentuser matches the per-user install; the uninstaller copies itself to a temporary folder and
  # returns at once, so the result is judged by what is left, not by its exit.
  $process = Start-Process -FilePath $uninstaller -ArgumentList '/currentuser', '/S' -PassThru
  if (-not $process.WaitForExit(5 * 60 * 1000)) { $process.Kill(); throw 'The uninstaller was still running after 5 minutes.' }
  Wait-Until { -not (Get-Entry) -and -not (Test-Path -LiteralPath (Join-Path $folder 'WonderComet.exe')) } 300 'the program to be removed'
  Write-Host "Uninstalled: $folder no longer holds the program and the installed-programs entry is gone."
  foreach ($port in $ports) { if (-not (Test-PortFree $port)) { throw "Port $port is still in use after uninstalling." } }
  exit 0
}

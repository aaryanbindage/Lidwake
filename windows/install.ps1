# Installs LidWake for Windows for the current user. No admin rights needed.
#   double-click windows\install.cmd, or:
#   powershell -ExecutionPolicy Bypass -File windows\install.ps1
#   straight from GitHub:  irm https://raw.githubusercontent.com/aaryanbindage/Lidwake/main/windows/install.ps1 | iex
#   $env:LIDWAKE_UPDATE = '1'   quiet reinstall for updates (keeps your settings)
#   $env:RELAY_URL = 'https://x.onrender.com'   use your own relay for the remote control link
#   $env:PUBLIC = 'cloudflare' | 'tailscale' | 'off'   other ways to reach the page (default: the relay)
#   $env:REMOTE = '0'           skip the remote control server
#
# Puts lidwake.ps1, the tray app and the remote control server (lidwaked) in
# %LOCALAPPDATA%\Programs\LidWake, a `lidwake` command on your PATH, and sign-in
# entries for the tray app, lidwaked, and a safety check that restores the lid close
# action if a session ever died.

$ErrorActionPreference = 'Stop'
$repo = 'aaryanbindage/Lidwake'
$dest = Join-Path $env:LOCALAPPDATA 'Programs\LidWake'
$bin = Join-Path $dest 'bin'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$quiet = $env:LIDWAKE_UPDATE -eq '1'
function Step([string]$m) { if (-not $quiet) { Write-Host "-> $m" } }

$src = $PSScriptRoot
$tmp = $null
$version = $null
if (-not $src -or -not (Test-Path -LiteralPath (Join-Path $src 'lidwake.ps1'))) {
  # Run from the web: fetch the repo first.
  Step "Downloading LidWake from github.com/$repo"
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  $tmp = Join-Path $env:TEMP ('lidwake-' + [guid]::NewGuid().ToString('N'))
  $null = New-Item -ItemType Directory -Path $tmp
  $zip = Join-Path $tmp 'lidwake.zip'
  Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/$repo/archive/refs/heads/main.zip" -OutFile $zip
  Expand-Archive -LiteralPath $zip -DestinationPath $tmp
  $src = Join-Path $tmp 'Lidwake-main\windows'
  try { $version = (Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/$repo/commits/main" -TimeoutSec 15).sha } catch {}
}
if (-not $version) {
  try {
    $ErrorActionPreference = 'Continue'
    $v = & git -C $src rev-parse HEAD 2>$null
    if ($LASTEXITCODE -eq 0 -and $v) { $version = ([string]$v).Trim() }
  } catch {} finally { $ErrorActionPreference = 'Stop' }
}
if (-not $version) { $version = 'unknown' }

# The tray app and lidwaked run the old scripts; a running session is left alone (it
# already has its code loaded and keeps working).
function Stop-Tray {
  Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like '*LidWakeTray.ps1*' -or $_.CommandLine -like '*lidwaked.ps1*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

Step "Installing to $dest"
Stop-Tray
$null = New-Item -ItemType Directory -Force -Path $bin
foreach ($f in 'lidwake.ps1', 'LidWakeTray.ps1', 'lidwaked.ps1', 'uninstall.ps1') {
  Copy-Item -LiteralPath (Join-Path $src $f) -Destination (Join-Path $dest $f) -Force
}
Copy-Item -LiteralPath (Join-Path (Split-Path $src) 'remote\index.html') -Destination (Join-Path $dest 'index.html') -Force
$shim = "@echo off`r`n""%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"" -NoLogo -NoProfile -ExecutionPolicy Bypass -File ""%~dp0..\lidwake.ps1"" %*`r`nexit /b %ERRORLEVEL%`r`n"
[IO.File]::WriteAllText((Join-Path $bin 'lidwake.cmd'), $shim, (New-Object Text.ASCIIEncoding))
[IO.File]::WriteAllText((Join-Path $dest 'version'), $version + "`r`n")
Get-ChildItem -LiteralPath $dest -Recurse -File | Unblock-File -ErrorAction SilentlyContinue

Step 'Adding the lidwake command to your PATH'
$envKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
$userPath = [string]$envKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
if (-not (($userPath -split ';') -contains $bin)) {
  $new = (($userPath.TrimEnd(';') + ';' + $bin).TrimStart(';'))
  $envKey.SetValue('Path', $new, [Microsoft.Win32.RegistryValueKind]::ExpandString)
  # Tell Explorer so new terminals see it (setting any user variable broadcasts the change).
  [Environment]::SetEnvironmentVariable('LIDWAKE_PATH_REFRESH', '1', 'User')
  [Environment]::SetEnvironmentVariable('LIDWAKE_PATH_REFRESH', $null, 'User')
}
$envKey.Close()
if (-not (($env:Path -split ';') -contains $bin)) { $env:Path = $env:Path.TrimEnd(';') + ';' + $bin }

Step 'Adding the tray app and the sign-in safety check'
$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$trayCmd = '"{0}" -NoLogo -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "{1}"' -f $ps, (Join-Path $dest 'LidWakeTray.ps1')
$recoverCmd = '"{0}" -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{1}" recover' -f $ps, (Join-Path $dest 'lidwake.ps1')
Set-ItemProperty -Path $run -Name 'LidWake' -Value $trayCmd
Set-ItemProperty -Path $run -Name 'LidWakeRecover' -Value $recoverCmd

# Can this account change the lid close action? (Some work PCs lock power settings.)
. (Join-Path $dest 'lidwake.ps1')
$script:Self = Join-Path $dest 'lidwake.ps1'
$scheme = Get-ActiveScheme
$lid = Get-LidActions $scheme
if ($null -eq $lid) {
  Write-Host '! This PC has no lid close setting (a desktop?). LidWake can still keep it awake, but there is no lid to handle.'
} elseif (-not (Set-LidActions $scheme $lid[0] $lid[1])) {
  Write-Host "! powercfg couldn't change the lid close action - your organization may manage power settings."
  Write-Host '  LidWake needs that to keep the PC awake with the lid closed.'
}

# Remote control: keep the mode and relay chosen earlier (e.g. tailscale) unless told otherwise.
$remoteCmd = '"{0}" -NoLogo -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{1}"' -f $ps, (Join-Path $dest 'lidwaked.ps1')
if ($env:REMOTE -eq '0') {
  Set-Config 'REMOTE' '0'
  Remove-ItemProperty -Path $run -Name 'LidWakeRemote' -ErrorAction SilentlyContinue
} else {
  if ((Get-Config 'REMOTE') -eq '0') { Set-Config 'REMOTE' '1' }
  Set-ItemProperty -Path $run -Name 'LidWakeRemote' -Value $remoteCmd
  Initialize-RemoteKeys
  $mode = $env:PUBLIC
  if (-not $mode) { $mode = Get-Config 'PUBLIC' }
  if (-not $mode) { $mode = 'relay' }
  $relay = $env:RELAY_URL
  Step "Remote control: $mode"
  try { Set-Public $mode $relay }
  catch {
    Write-Host "! couldn't turn on '$mode' ($($_.Exception.Message -replace '^lidwake: ', ''))"
    Write-Host "  The page works on this PC for now. Retry later with: lidwake remote --public $mode"
    Set-Public 'off' ''
  }
}

Start-Process -FilePath $ps -WindowStyle Hidden -ArgumentList ('-NoLogo -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $dest 'LidWakeTray.ps1'))
if ($tmp) { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

if ($quiet) { Write-Host "LidWake updated to $($version.Substring(0, [Math]::Min(7, $version.Length)))."; return }
Write-Host ''
Write-Host 'Done. LidWake is in the tray (cup icon; it may be under the ^ arrow - drag it out to keep it visible).'
Write-Host 'In a NEW terminal, try:   lidwake start --for 30m -b    then close the lid.'
Write-Host 'Claude Code:              lidwake claude-hook --install'
if ($env:REMOTE -ne '0') {
  Write-Host ''
  Invoke-Remote @()
  if ((Get-Config 'PUBLIC') -eq 'relay') {
    Write-Host ''
    Write-Host '-> Opening the remote page. Sign in or create an account there to add this PC to it;'
    Write-Host '   after that, signing in on any device takes you straight to this PC.'
    try { Start-Process (Get-RemoteLink) } catch {}
  }
}

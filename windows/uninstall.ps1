# Removes everything install.ps1 added and makes sure closing the lid sleeps the PC again.
#   powershell -ExecutionPolicy Bypass -File windows\uninstall.ps1

$ErrorActionPreference = 'Continue'
$dest = Join-Path $env:LOCALAPPDATA 'Programs\LidWake'
$bin = Join-Path $dest 'bin'
$state = Join-Path $env:LOCALAPPDATA 'LidWake'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'

$lw = Join-Path $dest 'lidwake.ps1'
if (-not (Test-Path -LiteralPath $lw)) { $lw = Join-Path $PSScriptRoot 'lidwake.ps1' }
if (Test-Path -LiteralPath $lw) {
  & $ps -NoLogo -NoProfile -ExecutionPolicy Bypass -File $lw stop
  & $ps -NoLogo -NoProfile -ExecutionPolicy Bypass -File $lw remote --public off *> $null   # also turns off Tailscale Funnel
}

$run = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
foreach ($n in 'LidWake', 'LidWakeRecover', 'LidWakeRemote') { Remove-ItemProperty -Path $run -Name $n -ErrorAction SilentlyContinue }
Get-CimInstance Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
  Where-Object { $_.CommandLine -like '*LidWakeTray.ps1*' -or $_.CommandLine -like '*lidwaked.ps1*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Get-CimInstance Win32_Process -Filter "Name = 'cloudflared.exe'" -ErrorAction SilentlyContinue |
  Where-Object { $_.CommandLine -like '*--url http://127.0.0.1:*' } |
  ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

$envKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
$userPath = [string]$envKey.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
$kept = @($userPath -split ';' | Where-Object { $_ -and $_ -ne $bin })
if ($kept.Count -ne @($userPath -split ';' | Where-Object { $_ }).Count) {
  $envKey.SetValue('Path', ($kept -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
  [Environment]::SetEnvironmentVariable('LIDWAKE_PATH_REFRESH', '1', 'User')
  [Environment]::SetEnvironmentVariable('LIDWAKE_PATH_REFRESH', $null, 'User')
}
$envKey.Close()

if (Test-Path -LiteralPath (Join-Path $state 'lid-backup')) {
  Write-Host "! Couldn't put the lid close action back. Set it in Control Panel > Power Options >"
  Write-Host "  Choose what closing the lid does. (Kept $state\lid-backup for reference.)"
  Get-ChildItem -LiteralPath $state -Exclude 'lid-backup' | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
} else {
  Remove-Item -LiteralPath $state -Recurse -Force -ErrorAction SilentlyContinue
}
Set-Location $env:USERPROFILE
Remove-Item -LiteralPath $dest -Recurse -Force -ErrorAction SilentlyContinue

Write-Host 'LidWake removed. If you installed the Claude Code Stop hook, delete it from ~/.claude/settings.json'
Write-Host '(a backup from before it was added is at ~/.claude/settings.json.lidwake-backup).'

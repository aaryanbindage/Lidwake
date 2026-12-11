# lidwake for Windows - keep a laptop running with the lid closed until an event
# happens: Claude finishes, the battery runs low, a process exits, a timer ends...
#
# Windows sleeps on lid close because of the power plan's "lid close action". A
# session sets that action to "Do nothing" (powercfg, no admin needed) and holds a
# SetThreadExecutionState request so idle sleep can't kick in either. The original
# lid action is saved first and put back when the session ends - or, if the session
# process is killed, by `lidwake recover` (run by the tray app and at sign-in).
#
# A session's end conditions live in a file that the session re-reads every few
# seconds, so they can be added/removed/extended while it runs - from this CLI or
# the tray app (which dot-sources this file to reuse its functions).
#
# Keep this file pure ASCII: Windows PowerShell 5.1 reads BOM-less scripts as ANSI.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off

$script:Self = $PSCommandPath
$script:StateDir = Join-Path $env:LOCALAPPDATA 'LidWake'
$script:PidFile = Join-Path $StateDir 'session.pid'          # pid<TAB>process start time (ticks)
$script:StartedFile = Join-Path $StateDir 'session.started'
$script:CondFile = Join-Path $StateDir 'conditions'          # id<TAB>type<TAB>arg<TAB>label
$script:NextIdFile = Join-Path $StateDir 'next_id'
$script:ThenFile = Join-Path $StateDir 'then'
$script:DisplayFile = Join-Path $StateDir 'display'          # "on" keeps the screen lit during a session
$script:LastFile = Join-Path $StateDir 'last'                # epoch<TAB>reason
$script:SigDir = Join-Path $StateDir 'signals'
$script:LidBackupFile = Join-Path $StateDir 'lid-backup'     # scheme<TAB>ac<TAB>dc: lid actions to put back
$script:LogFile = Join-Path $StateDir 'lidwake.log'
$script:ConfigFile = Join-Path $StateDir 'config'            # KEY=value lines: NTFY_URL, FAKE_LOCK, DISPLAY, PUBLIC, ...
$script:TokenFile = Join-Path $StateDir 'remote.token'
$script:RelaySecretFile = Join-Path $StateDir 'relay.secret'   # proves this PC's identity to the relay
$script:RelayKeyFile = Join-Path $StateDir 'relay.key'         # end-to-end encryption key (never sent to the relay)
$script:PublicUrlFile = Join-Path $StateDir 'public.url'       # internet address of the web page, if enabled
$script:RemotePidFile = Join-Path $StateDir 'lidwaked.pid'
$script:RemoteLogFile = Join-Path $StateDir 'lidwaked.log'
# Relay used when none is given (the same hosted one the Mac version uses).
$script:DefaultRelayUrl = 'https://lidwake-relay.onrender.com'
$script:Poll = 5
$script:PowerCfg = Join-Path $env:SystemRoot 'System32\powercfg.exe'
$script:PowerShellExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$script:SubButtons = '4f971e89-eebd-4455-a8de-9e59040e7347'  # SUB_BUTTONS
$script:LidAction = '5ca83367-6e45-459f-a27b-476b1d01c936'   # LIDACTION (0 = do nothing)
$script:SayErr = $false
$script:Finished = $false
$script:WasAC = $false
$script:PipePid = $null

if (-not (Test-Path -LiteralPath $SigDir)) { $null = New-Item -ItemType Directory -Force -Path $SigDir }
Add-Type -AssemblyName System.Windows.Forms

$script:Usage = @'
lidwake - keep your Windows laptop awake with the lid closed until something happens

Session:
  lidwake start [events] [options]   start (ends at the FIRST event that happens)
  lidwake add [events] [options]     add events to the running session
  lidwake remove ID                  remove an event (IDs from `lidwake status`)
  lidwake extend ID DURATION         push a timer back, e.g. extend 3 30m
  lidwake set then ACTION            change what happens at the end
  lidwake set display on|off         keep the display on (or let it sleep) during the session
  lidwake stop                       end now, allow sleep, do nothing else
  lidwake end                        end now and run the --then action
  lidwake status [--short|--json]
  COMMAND | lidwake [options]        stay awake until COMMAND finishes (output passes through)

Events (combine any):
  --claude             Claude Code finishes a reply (needs the hook, see claude-hook)
  --pid PID            process PID exits
  --process NAME       all processes named NAME exit (e.g. --process ffmpeg)
  --for DURATION       time passes: 90m, 2h, 1h30m (bare number = minutes)
  --at HH:MM           clock time reached
  --file PATH          PATH appears
  --cmd "COMMAND"      COMMAND (run by cmd.exe) exits 0 - checked every 5s, keep it quick
  --signal NAME        `lidwake signal NAME` is run
  --unplug             power adapter disconnected

Options:
  --battery N          end when battery <= N% (default 10, 0 = off)
  --max DURATION       safety limit (default 12h unless --for/--at given, 0 = none)
  --then ACTION        afterwards: sleep (default), hibernate, shutdown, none
  --display            keep the display on too (it normally turns off when idle)
  -b, --background     run in the background (closing the terminal doesn't end it)

Other:
  lidwake signal NAME              fire a signal (used by the Claude hook)
  lidwake claude-hook [--install]  show / install the Claude Code Stop hook
  lidwake remote [--url|--open|--new-token|--restart]  remote control web address
  lidwake remote --public relay URL|cloudflare|tailscale|off   reach it from anywhere
  lidwake remote --lan on|off      also serve the page to your local network
  lidwake recover                  restore the lid close action if a session died
  lidwake version                  the installed version (git commit)

Examples:
  lidwake start --claude -b
  lidwake start --for 2h --display -b
  lidwake start --process ffmpeg --battery 20 --then shutdown
  lidwake add --for 1h
  python train.py | lidwake --then shutdown
'@

# ---- helpers -------------------------------------------------------------------

function Fail([string]$msg) { throw "lidwake: $msg" }

function Say([string]$s) {
  if ($script:SayErr) { [Console]::Error.WriteLine($s) } else { [Console]::Out.WriteLine($s) }
}

function Get-Text([string]$path) {
  if (Test-Path -LiteralPath $path) { return ([IO.File]::ReadAllText($path)).Trim() }
  return $null
}
function Set-Text([string]$path, [string]$text) { [IO.File]::WriteAllText($path, $text + "`r`n") }
function Remove-Quiet([string[]]$paths) {
  foreach ($p in $paths) { Remove-Item -LiteralPath $p -Force -ErrorAction SilentlyContinue }
}
function Clear-Signals { Get-ChildItem -LiteralPath $SigDir -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue }

function Now { return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
function Format-Clock([long]$epoch) { return [DateTimeOffset]::FromUnixTimeSeconds($epoch).LocalDateTime.ToString('HH:mm') }

function Write-Log([string]$msg) {
  $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
  try { [IO.File]::AppendAllText($LogFile, $line + "`r`n") } catch {}
  if ($script:Foreground) { [Console]::Error.WriteLine($line) }
}

function Get-Config([string]$key) {
  if (-not (Test-Path -LiteralPath $ConfigFile)) { return $null }
  $v = $null
  foreach ($l in [IO.File]::ReadAllLines($ConfigFile)) { if ($l.StartsWith("$key=")) { $v = $l.Substring($key.Length + 1) } }
  return $v
}
function Set-Config([string]$key, [string]$value) {
  $lines = @()
  if (Test-Path -LiteralPath $ConfigFile) { $lines = @([IO.File]::ReadAllLines($ConfigFile) | Where-Object { -not $_.StartsWith("$key=") }) }
  $lines += "$key=$value"
  [IO.File]::WriteAllLines($ConfigFile, [string[]]$lines)
}

# A toast on this PC, plus a push to your phone if NTFY_URL is set in the config.
function Send-Notify([string]$msg) {
  try {
    $null = [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    $null = [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>LidWake</text><text>$([Security.SecurityElement]::Escape($msg))</text></binding></visual></toast>")
    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show((New-Object Windows.UI.Notifications.ToastNotification $xml))
  } catch {}
  $url = Get-Config 'NTFY_URL'
  if ($url) {
    try {
      [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
      $null = Invoke-WebRequest -UseBasicParsing -Uri $url -Method Post -TimeoutSec 10 -Headers @{ Title = 'LidWake' } -Body ([Text.Encoding]::UTF8.GetBytes($msg))
    } catch {}
  }
}

# ---- power ---------------------------------------------------------------------

function Get-PowerStatus { return [System.Windows.Forms.SystemInformation]::PowerStatus }
function Test-OnAC { return (Get-PowerStatus).PowerLineStatus -ne [System.Windows.Forms.PowerLineStatus]::Offline }
function Get-BatteryPct {
  $p = Get-PowerStatus
  if (($p.BatteryChargeStatus -band [System.Windows.Forms.BatteryChargeStatus]::NoSystemBattery) -ne 0) { return $null }
  if ($p.BatteryLifePercent -gt 1) { return $null }   # 255 = unknown
  return [int][Math]::Round($p.BatteryLifePercent * 100)
}

# powercfg, with its stderr kept away from $ErrorActionPreference = Stop.
function Invoke-PowerCfg {
  $ErrorActionPreference = 'Continue'
  $out = & $PowerCfg @args 2>$null
  $script:PowerCfgExit = $LASTEXITCODE
  return $out
}

function Get-ActiveScheme {
  $out = (Invoke-PowerCfg /getactivescheme) -join ' '
  if ($out -match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}') { return $Matches[0].ToLower() }
  return $null
}

# @(ac, dc) lid close actions of a scheme, or $null if it has none. The labels around
# the values are translated, so only the hex numbers are used: AC comes before DC.
function Get-LidActions([string]$scheme) {
  if (-not $scheme) { return $null }
  $out = (Invoke-PowerCfg /query $scheme $SubButtons $LidAction) -join "`n"
  $vals = @([regex]::Matches($out, '0x([0-9a-fA-F]{8})') | ForEach-Object { [Convert]::ToInt32($_.Groups[1].Value, 16) })
  if ($vals.Count -lt 2) { return $null }
  return @($vals[$vals.Count - 2], $vals[$vals.Count - 1])
}

function Set-LidActions([string]$scheme, [int]$ac, [int]$dc) {
  $null = Invoke-PowerCfg /setacvalueindex $scheme $SubButtons $LidAction $ac; $ok = $PowerCfgExit -eq 0
  $null = Invoke-PowerCfg /setdcvalueindex $scheme $SubButtons $LidAction $dc; $ok = $ok -and $PowerCfgExit -eq 0
  if ($scheme -eq (Get-ActiveScheme)) { $null = Invoke-PowerCfg /setactive $scheme; $ok = $ok -and $PowerCfgExit -eq 0 }
  return $ok
}

function Read-LidBackup {
  if (-not (Test-Path -LiteralPath $LidBackupFile)) { return @() }
  return @([IO.File]::ReadAllLines($LidBackupFile) | Where-Object { $_ } | ForEach-Object {
    $f = $_.Split("`t"); [pscustomobject]@{ Scheme = $f[0]; AC = [int]$f[1]; DC = [int]$f[2] } })
}

# True when closing the lid won't sleep the PC (or it has no lid setting at all).
function Test-LidSleepDisabled {
  $v = Get-LidActions (Get-ActiveScheme)
  return ($null -eq $v) -or ($v[0] -eq 0 -and $v[1] -eq 0)
}

# Sets the active plan's lid action to "Do nothing", saving what it was. Works per plan,
# so switching power plans mid-session is handled (each plan's original is saved once).
# A plan that's already "Do nothing" is yours and is left alone.
function Disable-LidSleep {
  $s = Get-ActiveScheme
  if (-not $s) { return $false }
  $v = Get-LidActions $s
  if ($null -eq $v) { return $true }
  if ($v[0] -eq 0 -and $v[1] -eq 0) { return $true }
  if (-not (Read-LidBackup | Where-Object { $_.Scheme -eq $s })) {
    [IO.File]::AppendAllText($LidBackupFile, ("{0}`t{1}`t{2}`r`n" -f $s, $v[0], $v[1]))
  }
  return (Set-LidActions $s 0 0)
}

function Restore-LidSleep {
  $ok = $true
  foreach ($b in (Read-LidBackup)) { if (-not (Set-LidActions $b.Scheme $b.AC $b.DC)) { $ok = $false } }
  if ($ok) { Remove-Quiet $LidBackupFile }
  return $ok
}

function Initialize-PowerApi {
  if ('LidWakePower' -as [type]) { return }
  Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class LidWakePower {
    [DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint flags);
    [DllImport("powrprof.dll", SetLastError = true)] public static extern bool SetSuspendState(bool hibernate, bool forceCritical, bool disableWakeEvent);
}
'@
}

# ES_CONTINUOUS | ES_SYSTEM_REQUIRED (| ES_DISPLAY_REQUIRED while "display" is on).
# Re-applied every poll so `lidwake set display` works mid-session.
function Sync-Awake {
  $flags = [uint32]2147483649
  if ((Get-Text $DisplayFile) -eq 'on') { $flags = [uint32]2147483651 }
  $null = [LidWakePower]::SetThreadExecutionState($flags)
}

# ---- parsing -------------------------------------------------------------------

# Durations: 90s, 45m, 2h, 1h30m; a bare number means minutes. $null if invalid.
function ConvertTo-Seconds([string]$s) {
  if ($s -match '^\d+$') { return [long]$s * 60 }
  $total = [long]0
  while ($s -match '^(\d+)([hms])(.*)$') {
    $n = [long]$Matches[1]; $u = $Matches[2]; $s = $Matches[3]
    switch ($u) { 'h' { $total += $n * 3600 } 'm' { $total += $n * 60 } 's' { $total += $n } }
  }
  if ($s -ne '' -or $total -le 0) { return $null }
  return $total
}

function ConvertTo-AtEpoch([string]$s) {
  if ($s -notmatch '^\d{1,2}:\d{2}$') { return $null }
  try { $t = [datetime]::ParseExact($s, 'H:mm', [Globalization.CultureInfo]::InvariantCulture) } catch { return $null }
  $e = ([DateTimeOffset]$t).ToUnixTimeSeconds()
  if ($e -le (Now)) { $e += 86400 }
  return $e
}

function Get-ProcessSafe([int]$id) { return Get-Process -Id $id -ErrorAction SilentlyContinue }
function Get-ProcessName([string]$n) { if ($n.ToLower().EndsWith('.exe')) { $n = $n.Substring(0, $n.Length - 4) }; return $n }

function Read-Args($argv) {
  $p = @{ Parsed = New-Object System.Collections.ArrayList; Then = $null; Bg = $false; Batt = $null; Max = $null; Timer = $false; Display = $null }
  if ($script:PipePid) { $null = $p.Parsed.Add(@('pipe', [string]$script:PipePid, 'Piped command finishes')) }
  $i = 0
  while ($i -lt $argv.Count) {
    $a = [string]$argv[$i]
    # (no `switch` here: `continue` inside a switch wouldn't continue this loop)
    if ($a -eq '-b' -or $a -eq '--background') { $p.Bg = $true; $i++; continue }
    if ($a -eq '--claude') { $null = $p.Parsed.Add(@('signal', 'claude', 'Claude finishes a reply')); $i++; continue }
    if ($a -eq '--unplug') { $null = $p.Parsed.Add(@('unplug', '-', 'Charger is unplugged')); $i++; continue }
    if ($a -eq '--display') { $p.Display = 'on'; $i++; continue }
    $v =if ($i + 1 -lt $argv.Count) { [string]$argv[$i + 1] } else { '' }
    if (-not $v) { Fail "$a needs a value" }
    if ($v.Contains("`t") -or $v.Contains("`n")) { Fail "values can't contain tabs or newlines" }
    switch ($a) {
      '--signal' {
        if ($v -notmatch '^[A-Za-z0-9_-]+$') { Fail "bad signal name: $v" }
        $null = $p.Parsed.Add(@('signal', $v, "Signal '$v'")) }
      '--pid' {
        $proc = $null
        if ($v -match '^\d+$') { $proc = Get-ProcessSafe ([int]$v) }
        if (-not $proc) { Fail "no process with pid $v" }
        $null = $p.Parsed.Add(@('pid', $v, "Process $v ($($proc.ProcessName)) exits")) }
      '--process' {
        $n = Get-ProcessName $v
        if (-not (Get-Process -Name $n -ErrorAction SilentlyContinue)) { Fail "no running process named '$v'" }
        $null = $p.Parsed.Add(@('process', $n, "'$n' exits")) }
      '--file' { $null = $p.Parsed.Add(@('file', $v, "$v appears")) }
      '--cmd' { $null = $p.Parsed.Add(@('cmd', $v, "``$v`` succeeds")) }
      '--for' {
        $d = ConvertTo-Seconds $v; if ($null -eq $d) { Fail "bad duration: $v" }
        $null = $p.Parsed.Add(@('deadline', [string]((Now) + $d), 'Timer')); $p.Timer = $true }
      '--at' {
        $d = ConvertTo-AtEpoch $v; if ($null -eq $d) { Fail "bad time (use HH:MM): $v" }
        $null = $p.Parsed.Add(@('deadline', [string]$d, 'Clock time')); $p.Timer = $true }
      '--battery' {
        if ($v -notmatch '^\d+$' -or [int]$v -gt 100) { Fail "bad battery %: $v" }
        $p.Batt = [int]$v }
      '--max' {
        if ($v -eq '0') { $p.Max = [long]0 } else { $p.Max = ConvertTo-Seconds $v; if ($null -eq $p.Max) { Fail "bad duration: $v" } } }
      '--then' {
        if ($v -notin 'sleep', 'hibernate', 'shutdown', 'none') { Fail '--then must be sleep, hibernate, shutdown or none' }
        $p.Then = $v }
      default { Fail "unknown option: $a (see: lidwake help)" }
    }
    $i += 2
  }
  return $p
}

# ---- condition file ------------------------------------------------------------

# The tray app and terminals can change the events at once; this keeps their
# read-modify-write steps (and event IDs) from colliding.
function Invoke-Locked([scriptblock]$body) {
  $m = New-Object System.Threading.Mutex($false, 'Local\LidWake.conditions')
  $owned = $false
  try {
    try { $owned = $m.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Fail 'the event list is busy - try again' }
    . $body
  } finally {
    if ($owned) { $m.ReleaseMutex() }
    $m.Dispose()
  }
}

function Get-Conditions {
  if (-not (Test-Path -LiteralPath $CondFile)) { return @() }
  return @([IO.File]::ReadAllLines($CondFile) | Where-Object { $_ } | ForEach-Object {
    $f = $_.Split("`t")
    if ($f.Count -ge 4) { [pscustomobject]@{ Id = [int]$f[0]; Type = $f[1]; Arg = $f[2]; Label = $f[3] } } })
}

function Set-Conditions($list) {
  $lines = @($list | ForEach-Object { '{0}{4}{1}{4}{2}{4}{3}' -f $_.Id, $_.Type, $_.Arg, $_.Label, "`t" })
  $tmp = "$CondFile.tmp.$PID"
  [IO.File]::WriteAllLines($tmp, [string[]]$lines)
  Move-Item -LiteralPath $tmp -Destination $CondFile -Force
}

function Add-Conditions($items) {   # items: @(type, arg, label) arrays
  foreach ($it in $items) {
    $id = Get-Text $NextIdFile
    if ($id -notmatch '^\d+$') { $id = '1' }
    Set-Text $NextIdFile ([string]([int]$id + 1))
    [IO.File]::AppendAllText($CondFile, ('{0}{4}{1}{4}{2}{4}{3}' -f $id, $it[0], $it[1], $it[2], "`t") + "`r`n")
  }
}

function Remove-ConditionType([string]$type) { Set-Conditions @(Get-Conditions | Where-Object { $_.Type -ne $type }) }

function Set-Battery([int]$pct) {
  Remove-ConditionType 'battery'
  if ($pct -gt 0) { Add-Conditions @(, @('battery', [string]$pct, "Battery drops to $pct%")) }
}

function Set-Limit([long]$secs) {
  Remove-ConditionType 'limit'
  if ($secs -gt 0) { Add-Conditions @(, @('limit', [string]((Now) + $secs), 'Safety limit')) }
}

# Starting (or lowering the limit) below the battery limit would end the session and
# sleep the PC a second later, so refuse instead.
function Test-BatteryLimit([int]$limit) {
  if ($limit -le 0 -or (Test-OnAC)) { return }
  $pct = Get-BatteryPct
  if ($null -ne $pct -and $pct -le $limit) {
    Fail "the battery is at $pct%, at or below the $limit% limit - plug in, or use a lower --battery (0 = off)"
  }
}

# Runs a --cmd check with cmd.exe, output discarded; $true if it exited 0 within a minute.
function Test-Command([string]$command) {
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
  $psi.Arguments = '/d /s /c "' + $command + '"'
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  try {
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Close()
    $null = $p.StandardOutput.ReadToEndAsync(); $null = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(60000)) { try { $p.Kill() } catch {}; return $false }
    return $p.ExitCode -eq 0
  } catch { return $false }
}

# The reason the session should end, or $null.
function Get-EndReason {
  if (Test-Path -LiteralPath (Join-Path $SigDir 'force')) { return 'ended on request' }
  $now = Now
  if (Test-OnAC) { $script:WasAC = $true }
  foreach ($c in (Get-Conditions)) {
    $r = $null
    switch ($c.Type) {
      'signal' {
        if (Test-Path -LiteralPath (Join-Path $SigDir $c.Arg)) {
          if ($c.Arg -eq 'claude') { $r = 'Claude finished its reply' } else { $r = "signal '$($c.Arg)' received" }
        } }
      'pid' { if (-not (Get-ProcessSafe ([int]$c.Arg))) { $r = "process $($c.Arg) exited" } }
      'pipe' { if (-not (Get-ProcessSafe ([int]$c.Arg))) { $r = 'the piped command finished' } }
      'process' { if (-not (Get-Process -Name $c.Arg -ErrorAction SilentlyContinue)) { $r = "'$($c.Arg)' exited" } }
      'file' { if (Test-Path -LiteralPath $c.Arg) { $r = "$($c.Arg) appeared" } }
      'cmd' { if (Test-Command $c.Arg) { $r = "command succeeded: $($c.Arg)" } }
      { $_ -in 'deadline', 'limit' } { if ($now -ge [long]$c.Arg) { $r = "$($c.Label) reached" } }
      'unplug' { if ($script:WasAC -and -not (Test-OnAC)) { $r = 'charger unplugged' } }
      'battery' {
        if (-not (Test-OnAC)) {
          $pct = Get-BatteryPct
          if ($null -ne $pct -and $pct -le [int]$c.Arg) { $r = "battery at $pct%" }
        } }
    }
    if ($r) { return $r }
  }
  return $null
}

# ---- session lifecycle ---------------------------------------------------------

function Read-SessionPid {
  $t = Get-Text $PidFile
  if (-not $t) { return $null }
  $f = $t.Split("`t")
  if ($f[0] -notmatch '^\d+$') { return $null }
  $ticks = $null
  if ($f.Count -gt 1 -and $f[1] -match '^\d+$') { $ticks = [long]$f[1] }
  return [pscustomobject]@{ Pid = [int]$f[0]; Ticks = $ticks }
}

function Write-SessionPid([int]$id) {
  $ticks = ''
  try { $ticks = [string](Get-Process -Id $id).StartTime.ToUniversalTime().Ticks } catch {}
  Set-Text $PidFile ("{0}`t{1}" -f $id, $ticks)
}

# Only the session itself counts: the PID must still belong to the same process
# (same start time), not something that reused it.
function Test-Running {
  $s = Read-SessionPid
  if (-not $s) { return $false }
  $p = Get-ProcessSafe $s.Pid
  if (-not $p) { return $false }
  if ($null -eq $s.Ticks) { return $true }
  try { return $p.StartTime.ToUniversalTime().Ticks -eq $s.Ticks } catch { return $true }
}

function Assert-Running { if (-not (Test-Running)) { Fail 'no session running - use: lidwake start' } }

function Complete-Session([string]$reason, [string]$action) {
  $script:Finished = $true
  try { $null = [LidWakePower]::SetThreadExecutionState([uint32]2147483648) } catch {}
  if (-not (Restore-LidSleep)) { Write-Log 'WARNING: could not restore the lid close action; run: lidwake recover' }
  Set-Text $LastFile ("{0}`t{1}" -f (Now), $reason)
  Remove-Quiet @($PidFile, $StartedFile, $CondFile)
  Clear-Signals
  Write-Log "ended: $reason (then: $action)"
  switch ($action) {
    'sleep' { Send-Notify "Ended: $reason - going to sleep"; $null = [LidWakePower]::SetSuspendState($false, $false, $false) }
    'hibernate' { Send-Notify "Ended: $reason - hibernating"; $null = [LidWakePower]::SetSuspendState($true, $false, $false) }
    'shutdown' { Send-Notify "Ended: $reason - shutting down"; & (Join-Path $env:SystemRoot 'System32\shutdown.exe') /s /t 0 }
    default { Send-Notify "Ended: $reason" }
  }
}

function Invoke-Session {
  Write-SessionPid $PID
  Remove-Quiet $StartedFile
  Initialize-PowerApi
  if (-not (Disable-LidSleep)) {
    $null = Restore-LidSleep
    Remove-Quiet @($PidFile, $StartedFile)
    Fail "couldn't change the lid close action with powercfg (is it managed by your organization?)"
  }
  $null = [LidWakePower]::SetThreadExecutionState([uint32]2147483649)
  # Written only now: `start -b` waits for it, so it never reports success before the lid is handled.
  Set-Text $StartedFile ([string](Now))
  $script:Finished = $false
  $script:WasAC = $false
  try {
    $summary = (@(Get-Conditions | ForEach-Object { $_.Label }) -join ', ')
    $display = Get-Text $DisplayFile; if (-not $display) { $display = 'off' }
    Write-Log "started (pid $PID): until $(if ($summary) { $summary } else { 'lidwake stop' }); then $(Get-Text $ThenFile); display $display"
    Send-Notify "Staying awake with the lid closed until: $(if ($summary) { $summary } else { 'you stop it' })"
    $reason = $null; $action = $null; $next = [long]0; $reasserted = $false
    while ($true) {
      if (Test-Path -LiteralPath (Join-Path $SigDir 'stop')) { $reason = 'stopped manually'; $action = 'none'; break }
      if (Test-Path -LiteralPath (Join-Path $SigDir 'force')) { $reason = 'ended on request'; break }
      $now = Now
      if ($now -ge $next) {
        $next = $now + $Poll
        Sync-Awake
        # Something else (a settings change, another tool) set the lid back to sleep.
        if (-not (Test-LidSleepDisabled)) {
          if (Disable-LidSleep) {
            if (-not $reasserted) { Write-Log 'the lid close action was changed by something else; set it to "Do nothing" again' }
            $reasserted = $true
          } else { Write-Log "WARNING: the lid close action was changed and couldn't be set back" }
        }
        $reason = Get-EndReason
        if ($reason) { break }
      }
      Start-Sleep -Milliseconds 1000   # short, so stop/end react within a second
    }
    if (-not $action) { $action = Get-Text $ThenFile; if (-not $action) { $action = 'sleep' } }
    Complete-Session $reason $action
  } finally {
    # Ctrl-C in a foreground session
    if (-not $script:Finished) { Complete-Session 'stopped manually' 'none' }
  }
}

function Invoke-Start($argv) {
  $p = Read-Args $argv
  $m = New-Object System.Threading.Mutex($false, 'Local\LidWake.start')
  $owned = $false
  try {
    try { $owned = $m.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
    if (-not $owned) { Fail 'another start is in progress' }
    if (Test-Running) { Fail 'a session is already running - use: lidwake add / lidwake stop' }
    Invoke-Recover
    $batt = 10; if ($null -ne $p.Batt) { $batt = $p.Batt }
    Test-BatteryLimit $batt

    Set-Conditions @()
    Clear-Signals
    Add-Conditions $p.Parsed
    Set-Battery $batt
    if ($null -ne $p.Max) { Set-Limit $p.Max } elseif (-not $p.Timer) { Set-Limit 43200 }
    Set-Text $ThenFile $(if ($p.Then) { $p.Then } else { 'sleep' })
    Set-Text $DisplayFile $(if ($p.Display) { $p.Display } else { 'off' })

    if ($p.Bg) {
      Start-Process -FilePath $PowerShellExe -WindowStyle Hidden `
        -ArgumentList ('-NoLogo -NoProfile -ExecutionPolicy Bypass -File "{0}" _run' -f $script:Self)
      $ok = $false
      for ($i = 0; $i -lt 60; $i++) {
        if ((Test-Running) -and (Test-Path -LiteralPath $StartedFile)) { $ok = $true; break }
        Start-Sleep -Milliseconds 250
      }
      if (-not $ok) { Fail "failed to start - see $LogFile" }
      Say 'LidWake is keeping this PC awake with the lid closed. Events:'
      Write-Conditions
      Say 'Stop with: lidwake stop'
      return
    }
    Write-SessionPid $PID
  } finally {
    if ($owned) { $m.ReleaseMutex() }
    $m.Dispose()
  }
  $script:Foreground = $true
  Invoke-Session
}

function Invoke-Add($argv) {
  Assert-Running
  $p = Read-Args $argv
  if ($p.Parsed.Count -eq 0 -and $null -eq $p.Batt -and $null -eq $p.Max -and -not $p.Then -and -not $p.Display) {
    Fail 'nothing to add (see: lidwake help)'
  }
  if ($null -ne $p.Batt) { Test-BatteryLimit $p.Batt }
  Invoke-Locked {
    # A signal fired before this event existed must not end the session the moment it's added.
    foreach ($it in $p.Parsed) { if ($it[0] -eq 'signal') { Remove-Quiet (Join-Path $SigDir $it[1]) } }
    Add-Conditions $p.Parsed
    if ($null -ne $p.Batt) { Set-Battery $p.Batt }
    if ($null -ne $p.Max) { Set-Limit $p.Max }
  }
  if ($p.Then) { Set-Text $ThenFile $p.Then }
  if ($p.Display) { Set-Text $DisplayFile $p.Display }
  Write-Log "updated events: $($argv -join ' ')"
  Write-Conditions
}

function Invoke-Remove([string]$id) {
  Assert-Running
  if ($id -notmatch '^\d+$' -or -not (Get-Conditions | Where-Object { $_.Id -eq [int]$id })) { Fail "no event #$id (see: lidwake status)" }
  Invoke-Locked { Set-Conditions @(Get-Conditions | Where-Object { $_.Id -ne [int]$id }) }
  Write-Log "removed event #$id"
}

function Invoke-Extend([string]$id, [string]$duration) {
  Assert-Running
  if ($id -notmatch '^\d+$' -or -not (Get-Conditions | Where-Object { $_.Id -eq [int]$id -and $_.Type -in 'deadline', 'limit' })) {
    Fail "event #$id isn't a timer"
  }
  $d = ConvertTo-Seconds $duration
  if ($null -eq $d) { Fail "bad duration: $duration" }
  Invoke-Locked {
    $now = Now
    $list = @(Get-Conditions)
    foreach ($c in $list) { if ($c.Id -eq [int]$id) { $c.Arg = [string]([Math]::Max([long]$c.Arg, $now) + $d) } }
    Set-Conditions $list
  }
  Write-Log "extended event #$id by $duration"
}

function Invoke-Set([string]$what, [string]$value) {
  if ($what -eq 'display') {
    if ($value -notin 'on', 'off') { Fail 'usage: lidwake set display on|off' }
    Set-Text $DisplayFile $value
    Write-Log "display set to $value"
    return
  }
  if ($what -ne 'then') { Fail 'usage: lidwake set then sleep|hibernate|shutdown|none  |  lidwake set display on|off' }
  if ($value -notin 'sleep', 'hibernate', 'shutdown', 'none') { Fail 'action must be sleep, hibernate, shutdown or none' }
  Set-Text $ThenFile $value
  Write-Log "then-action set to $value"
}

function Wait-Stopped {
  for ($i = 0; $i -lt 30; $i++) { if (-not (Test-Running)) { return $true }; Start-Sleep -Milliseconds 500 }
  return $false
}

function Invoke-Stop {
  if (Test-Running) {
    Set-Text (Join-Path $SigDir 'stop') ''
    if (-not (Wait-Stopped)) {
      $s = Read-SessionPid
      if ($s) { Stop-Process -Id $s.Pid -Force -ErrorAction SilentlyContinue }
      Write-Log 'stop: the session did not end in time; killed it'
    }
  }
  Invoke-Recover
  Remove-Quiet (Join-Path $SigDir 'stop')
  Say 'LidWake stopped; closing the lid sleeps the PC again.'
}

function Invoke-End {
  Assert-Running
  Set-Text (Join-Path $SigDir 'force') ''
  if (-not (Wait-Stopped)) { Fail "session didn't end - try: lidwake stop" }
  Say 'Session ended.'
}

# `COMMAND | lidwake [options]`: the event is this reader process exiting, which
# happens when COMMAND closes its output. Ctrl-C stops the session if the pipe
# started it, or just drops the pipe's event from a session that was running.
function Invoke-Pipe($argv) {
  if ($argv -contains '-b' -or $argv -contains '--background') { Fail "a pipe can't run in the background" }
  $script:PipePid = $PID
  $script:SayErr = $true
  $own = $false
  if (Test-Running) { Invoke-Add $argv } else { Invoke-Start (@('--background') + @($argv)); $own = $true }
  $done = $false
  try {
    $in = [Console]::OpenStandardInput()
    $out = [Console]::OpenStandardOutput()
    $buf = New-Object byte[] 65536
    $outOk = $true
    while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
      if ($outOk) { try { $out.Write($buf, 0, $n); $out.Flush() } catch { $outOk = $false } }  # `| more` closed: keep draining
    }
    $done = $true
  } finally {
    if (-not $done) {
      if ($own) { Invoke-Stop }
      else {
        Invoke-Locked { Set-Conditions @(Get-Conditions | Where-Object { -not ($_.Type -eq 'pipe' -and $_.Arg -eq [string]$PID) }) }
        [Console]::Error.WriteLine('lidwake: dropped the pipe event')
      }
    }
  }
}

# ---- status --------------------------------------------------------------------

function Get-ConditionDetail($c) {
  if ($c.Type -in 'deadline', 'limit') {
    $left = [Math]::Max([long]$c.Arg - (Now), 0)
    return ('at {0} ({1}h {2:00}m left)' -f (Format-Clock ([long]$c.Arg)), [Math]::Floor($left / 3600), [Math]::Floor(($left % 3600) / 60))
  }
  return ''
}

function Write-Conditions {
  $list = @(Get-Conditions)
  if ($list.Count -eq 0) { Say '  (none - runs until you stop it)'; return }
  foreach ($c in $list) { Say (('  #{0,-3} {1} {2}' -f $c.Id, $c.Label, (Get-ConditionDetail $c)).TrimEnd()) }
}

# Everything the tray app and `status --json` show. -Quick skips the powercfg check.
function Get-LidWakeStatus([switch]$Quick) {
  $active = Test-Running
  $started = $null
  if ($active) { $t = Get-Text $StartedFile; if ($t -match '^\d+$') { $started = [long]$t } }
  $then = Get-Text $ThenFile; if (-not $then) { $then = 'sleep' }
  $conds = @()
  if ($active) {
    $conds = @(Get-Conditions | ForEach-Object { [pscustomobject][ordered]@{ id = $_.Id; type = $_.Type; arg = $_.Arg; label = $_.Label } })
  }
  $last = $null
  $l = Get-Text $LastFile
  if ($l) { $f = $l.Split("`t", 2); if ($f.Count -eq 2 -and $f[0] -match '^\d+$') { $last = [pscustomobject][ordered]@{ at = [long]$f[0]; reason = $f[1] } } }
  $sd = $null
  if (-not $Quick) { $sd = [bool](Test-LidSleepDisabled) }
  return [pscustomobject][ordered]@{
    active = $active; started = $started; now = (Now); then = $then
    display = ($active -and (Get-Text $DisplayFile) -eq 'on')
    battery = (Get-BatteryPct); ac = [bool](Test-OnAC); sleepDisabled = $sd
    host = $env:COMPUTERNAME; os = 'windows'; conditions = $conds; last = $last
  }
}

function Invoke-Status([string]$mode) {
  switch ($mode) {
    '--json' { Say (ConvertTo-Json -InputObject (Get-LidWakeStatus) -Depth 5 -Compress); return }
    '--short' {
      if (Test-Running) { Say ("active`t" + (@(Get-Conditions | ForEach-Object { $_.Label }) -join ', ')) } else { Say 'idle' }
      return
    }
  }
  if (Test-Running) {
    Say "Active since $(Format-Clock ([long](Get-Text $StartedFile))) - ends at the first of:"
    Write-Conditions
    Say "Then: $(Get-Text $ThenFile)"
    $d = Get-Text $DisplayFile; if (-not $d) { $d = 'off' }
    Say "Display: $d (lidwake set display on|off)"
  } else {
    Say 'Idle - the PC sleeps normally when the lid closes.'
    $l = Get-Text $LastFile
    if ($l) { $f = $l.Split("`t", 2); if ($f.Count -eq 2) { Say "Last session ended $(Format-Clock ([long]$f[0])): $($f[1])" } }
  }
  $pct = Get-BatteryPct
  if ($null -ne $pct) { Say "Battery: $pct% ($(if (Test-OnAC) { 'on AC' } else { 'on battery' }))" }
  $v = Get-LidActions (Get-ActiveScheme)
  if ($null -eq $v) { Say 'Lid close action: none (no lid setting on this PC)' }
  else {
    $names = @{ 0 = 'do nothing'; 1 = 'sleep'; 2 = 'hibernate'; 3 = 'shut down' }
    Say "Lid close action: $($names[$v[0]]) when plugged in, $($names[$v[1]]) on battery"
  }
}

# ---- misc ----------------------------------------------------------------------

function Invoke-Signal([string]$name) {
  if ($name -notmatch '^[A-Za-z0-9_-]+$') { Fail 'usage: lidwake signal NAME' }
  if (-not (Test-Running)) { return }   # no session: nothing to do (keeps the Claude hook silent)
  # Only when the session waits for this signal: otherwise the file would linger and end the
  # session the moment that event is added later (every Claude Code chat fires `claude`).
  if (-not (Get-Conditions | Where-Object { $_.Type -eq 'signal' -and $_.Arg -eq $name })) { return }
  Set-Text (Join-Path $SigDir $name) ''
}

function Invoke-Recover([string]$mode) {
  if (Test-Running) { return }
  if ($mode -eq '--if-crashed') {
    # The tray app's watchdog: act only on a session of ours that died without cleaning
    # up, never on a "Do nothing" lid action you set yourself.
    if (-not (Test-Path -LiteralPath $PidFile)) { return }
    $s = Read-SessionPid
    Write-Log "recover: the session (pid $(if ($s) { $s.Pid } else { '?' })) died without ending"
    Send-Notify "LidWake's session stopped unexpectedly; closing the lid sleeps the PC again"
  }
  Remove-Quiet @($PidFile, $StartedFile)
  if (Test-Path -LiteralPath $LidBackupFile) {
    if (Restore-LidSleep) { Write-Log 'recover: restored the lid close action left by a dead session' }
    else { Write-Log 'recover: WARNING: could not restore the lid close action' }
  }
}

function Get-HookCommand {
  # Claude Code runs hooks through Git Bash on Windows, so forward slashes and double quotes.
  return ('powershell -NoProfile -ExecutionPolicy Bypass -File "{0}" signal claude' -f ($script:Self -replace '\\', '/'))
}

function Invoke-ClaudeHook([string]$mode) {
  $settings = Join-Path $HOME '.claude\settings.json'
  $cmd = Get-HookCommand
  if ($mode -ne '--install') {
    Say "Add this Stop hook to $settings (or run: lidwake claude-hook --install):"
    Say ''
    Say (ConvertTo-Json -Depth 6 -InputObject ([pscustomobject]@{ hooks = [pscustomobject]@{ Stop = @([pscustomobject]@{ hooks = @([pscustomobject]@{ type = 'command'; command = $cmd }) }) } }))
    return
  }
  $dir = Split-Path $settings
  if (-not (Test-Path -LiteralPath $dir)) { $null = New-Item -ItemType Directory -Force -Path $dir }
  $cfg = [pscustomobject]@{}
  if (Test-Path -LiteralPath $settings) {
    Copy-Item -LiteralPath $settings -Destination "$settings.lidwake-backup" -Force
    $text = [IO.File]::ReadAllText($settings)
    if ($text.Trim()) {
      try { $cfg = $text | ConvertFrom-Json } catch { Fail "couldn't read $settings as JSON: $($_.Exception.Message)" }
    }
  }
  if (-not ($cfg.PSObject.Properties.Name -contains 'hooks') -or $null -eq $cfg.hooks) {
    $cfg | Add-Member -NotePropertyName hooks -NotePropertyValue ([pscustomobject]@{}) -Force
  }
  $stop = @()
  if ($cfg.hooks.PSObject.Properties.Name -contains 'Stop' -and $null -ne $cfg.hooks.Stop) { $stop = @($cfg.hooks.Stop) }
  foreach ($g in $stop) { foreach ($h in @($g.hooks)) { if ($h -and $h.command -eq $cmd) { Say "Claude Code Stop hook already installed in $settings"; return } } }
  $stop += [pscustomobject]@{ hooks = @([pscustomobject]@{ type = 'command'; command = $cmd }) }
  $cfg.hooks | Add-Member -NotePropertyName Stop -NotePropertyValue $stop -Force
  [IO.File]::WriteAllText($settings, (ConvertTo-Json -InputObject $cfg -Depth 32), (New-Object Text.UTF8Encoding $false))
  Say "Claude Code Stop hook installed in $settings"
}

# ---- remote control ------------------------------------------------------------

function New-RandomBytes([int]$n) {
  $b = New-Object byte[] $n
  $rng = New-Object Security.Cryptography.RNGCryptoServiceProvider
  $rng.GetBytes($b); $rng.Dispose()
  return , $b
}
function ConvertTo-Hex([byte[]]$bytes) { return (-join ($bytes | ForEach-Object { $_.ToString('x2') })) }

# The web page's access token, the relay identity secret and the end-to-end key.
# -New rotates the token and the key (old links stop working); the secret stays, so the
# relay device ID (and accounts' saved entries) keep pointing at this PC.
function Initialize-RemoteKeys([switch]$New) {
  if ($New -or -not (Get-Text $TokenFile)) { Set-Text $TokenFile (ConvertTo-Hex (New-RandomBytes 16)) }
  if (-not (Get-Text $RelaySecretFile)) { Set-Text $RelaySecretFile (ConvertTo-Hex (New-RandomBytes 32)) }
  if ($New -or -not (Get-Text $RelayKeyFile)) {
    Set-Text $RelayKeyFile ([Convert]::ToBase64String((New-RandomBytes 32)).TrimEnd('=').Replace('+', '-').Replace('/', '_'))
  }
}

function Get-RelayDeviceId {
  $sha = [Security.Cryptography.SHA256]::Create()
  $h = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes([string](Get-Text $RelaySecretFile)))
  $sha.Dispose()
  return (ConvertTo-Hex $h).Substring(0, 32)
}

function Get-RemotePort { $p = Get-Config 'REMOTE_PORT'; if ($p -match '^\d+$') { return [int]$p }; return 7878 }

# This PC's address on the local network (no packet is sent: UDP connect just picks a route).
function Get-LanIP {
  try {
    $s = New-Object Net.Sockets.Socket([Net.Sockets.AddressFamily]::InterNetwork, [Net.Sockets.SocketType]::Dgram, [Net.Sockets.ProtocolType]::Udp)
    $s.Connect('8.8.8.8', 53)
    $ip = $s.LocalEndPoint.Address.ToString()
    $s.Close()
    return $ip
  } catch { return $null }
}

function Find-Program([string]$name, [string[]]$paths) {
  $c = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  foreach ($p in $paths) { if ($p -and (Test-Path -LiteralPath $p)) { return $p } }
  return $null
}
function Find-Cloudflared {
  return Find-Program 'cloudflared.exe' @("$env:ProgramFiles\cloudflared\cloudflared.exe", "${env:ProgramFiles(x86)}\cloudflared\cloudflared.exe",
    "$env:LOCALAPPDATA\Microsoft\WinGet\Links\cloudflared.exe")
}
function Find-Tailscale { return Find-Program 'tailscale.exe' @("$env:ProgramFiles\Tailscale\tailscale.exe") }

function Get-RemoteProcess {
  $t = Get-Text $RemotePidFile
  if ($t -notmatch '^\d+$') { return $null }
  $p = Get-CimInstance Win32_Process -Filter "ProcessId = $t" -ErrorAction SilentlyContinue
  if ($p -and $p.CommandLine -like '*lidwaked.ps1*') { return $p }
  return $null
}

# cloudflared outlives a killed lidwaked; stop the ones that tunnel to our port.
function Stop-OrphanTunnels {
  $port = Get-RemotePort
  Get-CimInstance Win32_Process -Filter "Name = 'cloudflared.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like "*--url http://127.0.0.1:$port*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

function Stop-Remote {
  $p = Get-RemoteProcess
  if ($p) { Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue }
  Stop-OrphanTunnels
  Remove-Quiet $RemotePidFile
}

function Start-Remote {
  if ((Get-Config 'REMOTE') -eq '0') { return }
  $d = Join-Path (Split-Path $script:Self) 'lidwaked.ps1'
  if (-not (Test-Path -LiteralPath $d)) { return }
  Start-Process -FilePath $PowerShellExe -WindowStyle Hidden -ArgumentList ('-NoLogo -NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $d)
}

function Restart-Remote { Stop-Remote; Start-Sleep -Milliseconds 300; Start-Remote }

# Public (internet) access: lidwaked runs the relay client or a Cloudflare quick tunnel
# itself (and writes the tunnel's URL to PublicUrlFile); Tailscale Funnel is set up here.
function Set-Public([string]$mode, [string]$relayUrl) {
  $ErrorActionPreference = 'Continue'   # native tools' stderr isn't an error here; Fail still throws
  $name = $null
  switch ($mode) {
    'relay' {
      $url = $relayUrl
      if (-not $url) { $url = Get-Config 'RELAY_URL' }
      if (-not $url) { $url = $DefaultRelayUrl }
      $url = $url.TrimEnd('/')
      if ($url -notmatch '^https://[^/#?]+$') { Fail 'usage: lidwake remote --public relay https://your-relay.onrender.com' }
      Say "Checking $url (a sleeping Render free instance can take a minute to wake)..."
      $ok = $false
      try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
        $null = Invoke-WebRequest -UseBasicParsing -Uri "$url/healthz" -TimeoutSec 90
        $ok = $true
      } catch {}
      if (-not $ok) { Fail "no LidWake relay answering at $url" }
      Set-Config 'RELAY_URL' $url
    }
    'cloudflare' {
      if (-not (Find-Cloudflared)) { Fail "cloudflared isn't installed - run: winget install --id Cloudflare.cloudflared" }
    }
    'tailscale' {
      $ts = Find-Tailscale
      if (-not $ts) { Fail "Tailscale isn't installed - get it at https://tailscale.com/download/windows and sign in" }
      & $ts funnel --bg (Get-RemotePort)
      if ($LASTEXITCODE -ne 0) { Fail "couldn't enable Tailscale Funnel - approve it via the link above, then retry" }
      try { $name = ([string]((& $ts status --json --peers=false) -join "`n" | ConvertFrom-Json).Self.DNSName).TrimEnd('.') } catch {}
      if (-not $name) { Fail "couldn't read this PC's Tailscale name" }
    }
    'off' { }
    default { Fail 'usage: lidwake remote --public relay URL|cloudflare|tailscale|off' }
  }
  if ((Get-Config 'PUBLIC') -eq 'tailscale' -and $mode -ne 'tailscale') {
    $ts = Find-Tailscale
    if ($ts) { $null = & $ts funnel reset 2>&1 }
  }
  Set-Config 'PUBLIC' $mode
  Remove-Quiet $PublicUrlFile
  if ($mode -eq 'tailscale') { Set-Text $PublicUrlFile "https://$name/" }
  Restart-Remote
  if ($mode -eq 'cloudflare') {
    Say 'Starting Cloudflare tunnel...'
    for ($i = 0; $i -lt 30; $i++) { if (Get-Text $PublicUrlFile) { break }; Start-Sleep -Milliseconds 500 }
  }
}

# The link to open the remote page with, from anywhere if public access is on.
function Get-RemoteLink {
  Initialize-RemoteKeys
  $mode = Get-Config 'PUBLIC'
  if ($mode -eq 'relay' -and (Get-Config 'RELAY_URL')) {
    return '{0}/#d={1}&k={2}' -f (Get-Config 'RELAY_URL').TrimEnd('/'), (Get-RelayDeviceId), (Get-Text $RelayKeyFile)
  }
  $pub = Get-Text $PublicUrlFile
  if ($pub) { return "$pub#t=$(Get-Text $TokenFile)" }
  return "http://127.0.0.1:$(Get-RemotePort)/#t=$(Get-Text $TokenFile)"
}

function Invoke-Remote($argv) {
  $argv = @($argv)
  $a0 = ''; if ($argv.Count -gt 0) { $a0 = [string]$argv[0] }
  $a1 = ''; if ($argv.Count -gt 1) { $a1 = [string]$argv[1] }
  $a2 = ''; if ($argv.Count -gt 2) { $a2 = [string]$argv[2] }
  switch ($a0) {
    '--new-token' {
      Initialize-RemoteKeys -New
      Restart-Remote
      Say 'New token and encryption key created; old links stop working.'
    }
    '--public' { Set-Public $a1 $a2 }
    '--restart' { Restart-Remote; Say 'Restarted the remote server.'; return }
    '--lan' {
      if ($a1 -notin 'on', 'off') { Fail 'usage: lidwake remote --lan on|off' }
      Set-Config 'REMOTE_LAN' $(if ($a1 -eq 'on') { '1' } else { '0' })
      Restart-Remote
      if ($a1 -eq 'on') { Say 'If Windows asks whether PowerShell may use your network, allow it on private networks.' }
    }
    { $_ -in '--url', '--open' } {
      $link = Get-RemoteLink
      if ($a0 -eq '--url') { Say $link; return }
      Start-Process $link
      if ((Get-Config 'PUBLIC') -eq 'relay') { Say 'Opened the remote page. Sign in there (or create an account) to save this PC to it.' }
      return
    }
    '' { }
    default { Fail 'usage: lidwake remote [--url|--open|--new-token|--restart|--public MODE|--lan on|off]' }
  }
  Initialize-RemoteKeys
  $token = Get-Text $TokenFile
  $port = Get-RemotePort
  $mode = Get-Config 'PUBLIC'; if (-not $mode) { $mode = 'off' }
  $pub = Get-Text $PublicUrlFile
  Say 'From any device, anywhere:'
  if ($mode -eq 'relay') {
    Say "  $(Get-RemoteLink)"
    Say "  (permanent link, end-to-end encrypted - the relay can't read or send commands)"
  } elseif ($pub) {
    Say "  $pub#t=$token"
    if ($mode -eq 'cloudflare') { Say '  (Cloudflare quick-tunnel address - it changes when the PC restarts)' }
  } elseif ($mode -eq 'off') {
    Say '  off - enable with: lidwake remote --public relay'
    Say '        (or: --public cloudflare, --public tailscale)'
  } else {
    Say "  tunnel is starting or failing - see $RemoteLogFile"
  }
  if ((Get-Config 'REMOTE_LAN') -eq '1') {
    $ip = Get-LanIP
    Say 'On the same network:'
    Say "  http://$(if ($ip) { $ip } else { $env:COMPUTERNAME })`:$port/#t=$token"
  } else {
    Say "On this PC: http://127.0.0.1:$port/#t=$token   (local network: lidwake remote --lan on)"
  }
  Say "Links contain your access token - don't share them. Reset: lidwake remote --new-token"
  if (-not (Get-RemoteProcess)) { Say "Note: the remote server (lidwaked) isn't running - run: lidwake remote --restart" }
}

function Invoke-Main($argv) {
  $argv = @($argv)
  # Something piped in and no subcommand (or just options): the pipe is the event.
  if ([Console]::IsInputRedirected -and ($argv.Count -eq 0 -or ($argv[0] -like '-*' -and $argv[0] -notin '-h', '--help'))) {
    Invoke-Pipe $argv; return
  }
  $cmd = 'help'; if ($argv.Count -gt 0) { $cmd = [string]$argv[0] }
  $rest = @(); if ($argv.Count -gt 1) { $rest = @($argv[1..($argv.Count - 1)]) }
  $a1 = ''; if ($rest.Count -gt 0) { $a1 = [string]$rest[0] }
  $a2 = ''; if ($rest.Count -gt 1) { $a2 = [string]$rest[1] }
  switch ($cmd) {
    'pipe' { Invoke-Pipe $rest }
    'start' { Invoke-Start $rest }
    'add' { Invoke-Add $rest }
    { $_ -in 'remove', 'rm' } { Invoke-Remove $a1 }
    'extend' { Invoke-Extend $a1 $a2 }
    'set' { Invoke-Set $a1 $a2 }
    'stop' { Invoke-Stop }
    'end' { Invoke-End }
    'status' { Invoke-Status $a1 }
    'signal' { Invoke-Signal $a1 }
    'claude-hook' { Invoke-ClaudeHook $a1 }
    'recover' { Invoke-Recover $a1 }
    'remote' { Invoke-Remote $rest }
    'version' { $v = Get-Text (Join-Path (Split-Path $script:Self) 'version'); if ($v) { Say $v } else { Say 'unknown' } }
    '_run' { Invoke-Session }
    '_notify' { Send-Notify $a1 }
    { $_ -in 'help', '-h', '--help' } { Say $script:Usage }
    default { [Console]::Error.WriteLine($script:Usage); exit 1 }
  }
}

# Dot-sourced by the tray app: just define the functions.
if ($MyInvocation.InvocationName -eq '.') { return }

try {
  Invoke-Main $args
} catch {
  $msg = $_.Exception.Message
  if (-not $msg.StartsWith('lidwake:')) { $msg = "lidwake: $msg" }
  [Console]::Error.WriteLine($msg)
  if ($args.Count -gt 0 -and $args[0] -eq '_run') { Write-Log "session failed: $msg" }
  exit 1
}
exit 0

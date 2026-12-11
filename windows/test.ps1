# Tests for LidWake on Windows (run by .github/workflows/windows.yml, or by hand):
#   powershell -ExecutionPolicy Bypass -File windows\test.ps1
# Uses a throwaway LOCALAPPDATA and USERPROFILE. Every session uses --then none, so the
# machine never sleeps; the real lid close action is changed during a session and is
# checked to be put back afterwards.

$ErrorActionPreference = 'Stop'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$lw = Join-Path $PSScriptRoot 'lidwake.ps1'
$sandbox = Join-Path $env:TEMP ('lidwake-test-' + [guid]::NewGuid().ToString('N'))
$null = New-Item -ItemType Directory -Path (Join-Path $sandbox 'appdata'), (Join-Path $sandbox 'home')
$realAppData = $env:LOCALAPPDATA
$env:LOCALAPPDATA = Join-Path $sandbox 'appdata'
$env:USERPROFILE = Join-Path $sandbox 'home'
$state = Join-Path $env:LOCALAPPDATA 'LidWake'
$script:fails = 0

function Check([string]$name, [bool]$ok, [string]$detail = '') {
  if ($ok) { Write-Host "PASS  $name" } else { Write-Host "FAIL  $name $detail"; $script:fails++ }
}

function LW {
  $ErrorActionPreference = 'Continue'
  $out = & $ps -NoLogo -NoProfile -ExecutionPolicy Bypass -File $lw @args 2>&1 | ForEach-Object { "$_" }
  $script:code = $LASTEXITCODE
  return ($out -join "`n")
}

# A plain HTTP call that returns @(status, body) instead of throwing on 4xx.
function Http([string]$method, [string]$url, [string]$token, [string]$body) {
  $req = [Net.HttpWebRequest]::Create($url)
  $req.Method = $method
  $req.Timeout = 60000
  if ($token) { $req.Headers['Authorization'] = "Bearer $token" }
  if ($body) {
    $req.ContentType = 'application/json'
    $b = [Text.Encoding]::UTF8.GetBytes($body)
    $req.ContentLength = $b.Length
    $st = $req.GetRequestStream(); $st.Write($b, 0, $b.Length); $st.Close()
  }
  try { $res = $req.GetResponse() } catch {
    $e = $_.Exception
    while ($e -and -not ($e -is [Net.WebException])) { $e = $e.InnerException }
    if (-not $e -or -not $e.Response) { return @(0, "$($_.Exception.Message)") }
    $res = $e.Response
  }
  $r = New-Object IO.StreamReader($res.GetResponseStream())
  $t = $r.ReadToEnd(); $code = [int]$res.StatusCode; $res.Close()
  return @($code, $t)
}

function Status { return (LW status --json) | ConvertFrom-Json }
function Wait-Idle { for ($i = 0; $i -lt 40; $i++) { if (-not (Status).active) { return $true }; Start-Sleep -Milliseconds 500 }; return $false }
function Last-Reason { return ([IO.File]::ReadAllText((Join-Path $state 'last'))).Split("`t")[1].Trim() }

# Read the lid action with the same functions lidwake uses.
. $lw
$scheme = Get-ActiveScheme
$lidBefore = Get-LidActions $scheme
Write-Host "active scheme: $scheme   lid action (ac, dc): $(if ($lidBefore) { $lidBefore -join ', ' } else { 'none on this machine' })"
# CI machines have no lid; an admin runner can still give the power plan the setting.
if ($null -eq $lidBefore -and $env:CI) {
  $null = Invoke-PowerCfg -attributes $SubButtons $LidAction -ATTRIB_HIDE
  $null = Set-LidActions $scheme 1 1
  $lidBefore = Get-LidActions $scheme
  Write-Host "CI: gave the plan a lid setting: $(if ($lidBefore) { $lidBefore -join ', ' } else { 'not possible here' })"
}
$hasLid = $null -ne $lidBefore
$lidOriginal = $lidBefore
# Make sure a session has something to change and restore.
if ($hasLid -and $lidBefore[0] -eq 0 -and $lidBefore[1] -eq 0) { $null = Set-LidActions $scheme 1 1; $lidBefore = @(1, 1) }
function Lid-Restored { if (-not $hasLid) { return $true }; $v = Get-LidActions (Get-ActiveScheme); return $v[0] -eq $lidBefore[0] -and $v[1] -eq $lidBefore[1] }

try {
  # --- scripts parse, tray C# compiles under Windows PowerShell 5.1 (C# 5) ---
  foreach ($f in Get-ChildItem -LiteralPath $PSScriptRoot -Filter *.ps1) {
    $errs = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
    Check "parses: $($f.Name)" ($errs.Count -eq 0) (($errs | ForEach-Object { $_.ToString() }) -join '; ')
    $bytes = [IO.File]::ReadAllBytes($f.FullName)
    Check "ascii: $($f.Name)" (-not ($bytes | Where-Object { $_ -gt 127 }))
  }
  $env:LIDWAKE_TRAY_CHECK = '1'
  $ErrorActionPreference = 'Continue'
  $out = & $ps -NoLogo -NoProfile -STA -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'LidWakeTray.ps1') 2>&1 | ForEach-Object { "$_" }
  Check 'tray compiles' ($LASTEXITCODE -eq 0 -and ($out -join ' ') -match 'tray: compiled') ($out -join "`n")
  $ErrorActionPreference = 'Stop'
  Remove-Item Env:\LIDWAKE_TRAY_CHECK
  $env:LIDWAKE_REMOTE_CHECK = '1'
  $ErrorActionPreference = 'Continue'
  $out = & $ps -NoLogo -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'lidwaked.ps1') 2>&1 | ForEach-Object { "$_" }
  $ErrorActionPreference = 'Stop'
  Check 'lidwaked compiles' ($LASTEXITCODE -eq 0 -and ($out -join ' ') -match 'lidwaked: compiled') ($out -join "`n")
  Remove-Item Env:\LIDWAKE_REMOTE_CHECK

  # --- basics ---
  $o = LW help; Check 'help' ($code -eq 0 -and $o -match 'lidwake start')
  $s = Status; Check 'status --json idle' (-not $s.active -and $s.PSObject.Properties.Name -contains 'conditions')
  $o = LW bogus; Check 'unknown command fails' ($code -ne 0)
  $o = LW start --for nonsense --then none -b; Check 'bad duration refused' ($code -ne 0 -and $o -match 'bad duration')
  $o = LW start --pid 999999 --then none -b; Check 'missing pid refused' ($code -ne 0 -and $o -match 'no process')
  $o = LW start --then never -b; Check 'bad --then refused' ($code -ne 0)

  # --- a session: lid action changed, events editable, stop restores ---
  $o = LW start --for 1h --signal ping --then none -b
  Check 'start -b' ($code -eq 0 -and $o -match 'keeping this PC awake') $o
  $s = Status
  Check 'status active' ($s.active -and $s.then -eq 'none')
  Check 'events: timer, signal, battery' ((@($s.conditions | ForEach-Object type) -join ',') -eq 'deadline,signal,battery') (@($s.conditions | ForEach-Object type) -join ',')
  if ($hasLid) {
    Start-Sleep -Seconds 1
    $v = Get-LidActions (Get-ActiveScheme)
    Check 'lid action set to do nothing' ($v[0] -eq 0 -and $v[1] -eq 0) ($v -join ',')
    Check 'lid backup written' (Test-Path (Join-Path $state 'lid-backup'))
  }
  $o = LW start --for 1h --then none -b; Check 'second start refused' ($code -ne 0 -and $o -match 'already running')
  $timer = @($s.conditions | Where-Object type -eq 'deadline')[0]
  $o = LW extend $timer.id 30m
  $s2 = Status
  $t2 = @($s2.conditions | Where-Object type -eq 'deadline')[0]
  Check 'extend +30m' ([long]$t2.arg - [long]$timer.arg -eq 1800) "$($timer.arg) -> $($t2.arg)"
  $o = LW add --claude --display; Check 'add --claude --display' ($code -eq 0)
  $s = Status
  Check 'claude event added' (@($s.conditions | Where-Object { $_.type -eq 'signal' -and $_.arg -eq 'claude' }).Count -eq 1)
  Check 'display on' ($s.display -eq $true)
  $sig = @($s.conditions | Where-Object { $_.arg -eq 'ping' })[0]
  $o = LW remove $sig.id; Check 'remove' (-not (@((Status).conditions | Where-Object { $_.arg -eq 'ping' })).Count)
  $o = LW signal ping; Check 'unwatched signal ignored' (-not (Test-Path (Join-Path $state 'signals\ping')))
  $o = LW set then none; Check 'set then' ($code -eq 0)
  $o = LW status; Check 'status text' ($o -match 'Active since' -and $o -match 'Claude finishes')
  $o = LW stop
  Check 'stop' ($code -eq 0 -and -not (Status).active)
  Check 'stop: lid action restored' (Lid-Restored)
  Check 'stop: reason' ((Last-Reason) -eq 'stopped manually') (Last-Reason)

  # --- signal ends the session ---
  $o = LW start --claude --then none -b
  $o = LW signal claude
  Check 'claude signal ends it' (Wait-Idle)
  Check 'signal reason' ((Last-Reason) -eq 'Claude finished its reply') (Last-Reason)
  Check 'signal: lid restored' (Lid-Restored)

  # --- timer, file and cmd events ---
  $o = LW start --for 5s --then none -b
  Check 'timer ends it' (Wait-Idle)
  Check 'timer reason' ((Last-Reason) -eq 'Timer reached') (Last-Reason)
  $flag = Join-Path $sandbox 'flag.txt'
  $o = LW start --file $flag --then none -b
  Start-Sleep -Seconds 2; Check 'file: still running' ((Status).active)
  Set-Content -Path $flag -Value x
  Check 'file event ends it' (Wait-Idle)
  $o = LW start --cmd "if exist $flag exit /b 0" --then none -b   # no spaces in the path; 5.1 mangles quotes in native args
  Check 'cmd event ends it' (Wait-Idle)
  Check 'cmd reason' ((Last-Reason) -like 'command succeeded*') (Last-Reason)

  # --- process events ---
  $np = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32\ping.exe') -ArgumentList '-n 600 127.0.0.1' -WindowStyle Hidden -PassThru
  $o = LW start --pid $np.Id --then none -b
  Check 'pid event label' ($o -match 'PING' -or $o -match 'ping') $o
  Stop-Process -Id $np.Id -Force
  Check 'pid exit ends it' (Wait-Idle)

  # --- end runs the then-action ---
  $o = LW start --then none -b
  $o = LW end
  Check 'end' ($code -eq 0 -and (Last-Reason) -eq 'ended on request') (Last-Reason)

  # --- crash recovery ---
  $o = LW start --for 1h --then none -b
  $sp = [int]([IO.File]::ReadAllText((Join-Path $state 'session.pid')).Split("`t")[0])
  Stop-Process -Id $sp -Force
  Start-Sleep -Seconds 1
  Check 'killed session not active' (-not (Status).active)
  if ($hasLid) { Check 'lid still do-nothing after kill' (-not (Lid-Restored)) }
  $o = LW recover --if-crashed
  Check 'recover --if-crashed restores lid' (Lid-Restored)
  Check 'recover clears pid file' (-not (Test-Path (Join-Path $state 'session.pid')))
  $o = LW recover --if-crashed; Check 'recover is a no-op when idle' ($code -eq 0)

  # --- a "Do nothing" setting that was the user's own is left alone ---
  if ($hasLid) {
    $null = Set-LidActions (Get-ActiveScheme) 0 0
    $o = LW start --then none -b; $o = LW stop
    $v = Get-LidActions (Get-ActiveScheme)
    Check "user's own do-nothing kept" ($v[0] -eq 0 -and $v[1] -eq 0) ($v -join ',')
    $null = Set-LidActions (Get-ActiveScheme) $lidBefore[0] $lidBefore[1]
  }

  # --- pipe: output passes through, session ends when the command finishes ---
  $ErrorActionPreference = 'Continue'
  $piped = cmd /c "echo hello-from-pipe& ping -n 3 127.0.0.1 >nul& echo bye" | & $ps -NoLogo -NoProfile -ExecutionPolicy Bypass -File $lw --then none 2>$null
  $ErrorActionPreference = 'Stop'
  Check 'pipe passes output through' ((($piped | Out-String) -match 'hello-from-pipe') -and (($piped | Out-String) -match 'bye')) ($piped | Out-String)
  Check 'pipe end ends session' (Wait-Idle)
  Check 'pipe reason' ((Last-Reason) -eq 'the piped command finished') (Last-Reason)

  # --- concurrent adds don't collide ---
  $o = LW start --then none -b
  $jobs = 1..6 | ForEach-Object { Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}" add --signal s{1}' -f $lw, $_) }
  $jobs | ForEach-Object { $_.WaitForExit() }
  $ids = @((Status).conditions | ForEach-Object id)
  Check 'concurrent adds: all there, ids unique' (@((Status).conditions | Where-Object { $_.arg -like 's*' -and $_.type -eq 'signal' }).Count -eq 6 -and ($ids | Sort-Object -Unique).Count -eq $ids.Count) ($ids -join ',')
  $o = LW stop

  # --- Claude Code hook install ---
  $o = LW claude-hook --install
  $cfg = Get-Content -Raw (Join-Path $env:USERPROFILE '.claude\settings.json') | ConvertFrom-Json
  Check 'claude-hook installed' (@($cfg.hooks.Stop).Count -eq 1 -and @($cfg.hooks.Stop)[0].hooks[0].command -match 'signal claude')
  $o = LW claude-hook --install
  Check 'claude-hook idempotent' ($o -match 'already installed')

  # --- remote control, direct: the page and the token-protected API ---
  Set-Config 'REMOTE_PORT' '17878'
  Set-Config 'PUBLIC' 'off'
  $daemonArgs = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f (Join-Path $PSScriptRoot 'lidwaked.ps1')
  $script:daemon = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -ArgumentList $daemonArgs
  $base = 'http://127.0.0.1:17878'
  $r = @(0, '')
  for ($i = 0; $i -lt 60 -and $r[0] -ne 200; $i++) { Start-Sleep -Milliseconds 500; $r = Http GET "$base/" }
  Check 'remote: serves the page' ($r[0] -eq 200 -and $r[1] -match 'LidWake') "$($r[0])"
  $token = Get-Text $TokenFile
  $r = Http GET "$base/api/status"; Check 'remote: no token -> 401' ($r[0] -eq 401) "$($r[0])"
  $r = Http GET "$base/api/status" 'nope'; Check 'remote: wrong token -> 401' ($r[0] -eq 401) "$($r[0])"
  $r = Http GET "$base/api/status" $token
  $j = $r[1] | ConvertFrom-Json
  Check 'remote: status' ($r[0] -eq 200 -and $j.os -eq 'windows' -and $j.active -eq $false) "$($r[0]) $($r[1])"
  $r = Http POST "$base/api/start" $token '{"args":["--for","1h","--then","none"]}'
  $j = $r[1] | ConvertFrom-Json
  Check 'remote: start' ($r[0] -eq 200 -and $j.active -eq $true) "$($r[0]) $($r[1])"
  $r = Http POST "$base/api/add" $token '{"args":["--cmd","calc"]}'
  Check 'remote: --cmd refused' ($r[0] -eq 400 -and $r[1] -match 'remotely') "$($r[0]) $($r[1])"
  $tid = @($j.conditions | Where-Object type -eq 'deadline')[0].id
  $r = Http POST "$base/api/extend" $token ('{"id":' + $tid + ',"by":"30m"}')
  Check 'remote: extend' ($r[0] -eq 200) "$($r[0]) $($r[1])"
  $r = Http POST "$base/api/add" $token '{"args":["--claude"]}'
  Check 'remote: add' ($r[0] -eq 200 -and $r[1] -match 'Claude finishes') "$($r[0]) $($r[1])"
  $r = Http POST "$base/api/then" $token '{"action":"hibernate"}'
  Check 'remote: then hibernate' ($r[0] -eq 200 -and ($r[1] | ConvertFrom-Json).then -eq 'hibernate') "$($r[0]) $($r[1])"
  $null = Http POST "$base/api/then" $token '{"action":"none"}'
  $r = Http POST "$base/api/stop" $token '{}'
  Check 'remote: stop' ($r[0] -eq 200 -and ($r[1] | ConvertFrom-Json).active -eq $false) "$($r[0]) $($r[1])"
  $r = Http POST "$base/api/nope" $token '{}'; Check 'remote: unknown endpoint -> 404' ($r[0] -eq 404) "$($r[0])"
  $o = LW remote --url; Check 'remote --url' ($o.Trim() -eq "$base/#t=$token") $o
  $o = LW remote; Check 'remote shows server running' ($o -match 'On this PC' -and $o -notmatch "isn't running") $o
  Stop-Process -Id $script:daemon.Id -Force

  # --- remote control through a relay (the real relay/server.js, end-to-end encrypted) ---
  $node = Get-Command node -ErrorAction SilentlyContinue
  if (-not $node) { Write-Host 'SKIP  relay tests (no node)' } else {
    $env:PORT = '17999'
    $script:relayProc = Start-Process -FilePath $node.Source -ArgumentList 'relay\server.js' -WorkingDirectory (Split-Path $PSScriptRoot) -WindowStyle Hidden -PassThru
    Remove-Item Env:\PORT
    $r = @(0, '')
    for ($i = 0; $i -lt 40 -and $r[0] -ne 200; $i++) { Start-Sleep -Milliseconds 500; $r = Http GET 'http://127.0.0.1:17999/healthz' }
    Check 'relay: running' ($r[0] -eq 200) "$($r[0])"
    Set-Config 'PUBLIC' 'relay'
    Set-Config 'RELAY_URL' 'http://127.0.0.1:17999'
    $script:daemon = Start-Process -FilePath $ps -WindowStyle Hidden -PassThru -ArgumentList $daemonArgs
    $link = (LW remote --url).Trim()
    Check 'relay link has device id and key' ($link -match '^http://127\.0\.0\.1:17999/#d=([0-9a-f]{32})&k=([A-Za-z0-9_-]{43})$') $link
    $d = $Matches[1]; $k = $Matches[2]
    Check 'relay device id = sha256(secret)' ($d -eq (Get-RelayDeviceId))
    $ErrorActionPreference = 'Continue'
    $out = & $node.Source (Join-Path $PSScriptRoot 'test-relay.js') 'http://127.0.0.1:17999' $d $k 2>&1 | ForEach-Object { "$_" }
    $ErrorActionPreference = 'Stop'
    $out | ForEach-Object { Write-Host $_ }
    $script:fails += @($out | Where-Object { $_ -like 'FAIL*' }).Count
    if ($LASTEXITCODE -ne 0 -and -not ($out | Where-Object { $_ -like 'FAIL*' })) { Check 'relay test ran' $false ($out -join "`n") }
    Stop-Process -Id $script:daemon.Id -Force
    Stop-Process -Id $script:relayProc.Id -Force
    $log = Get-Text $RemoteLogFile
    if ($log) { Write-Host "lidwaked log:`n$log" }
  }

  Check 'lid action back to how it started' (Lid-Restored)
} finally {
  if ($script:daemon) { Stop-Process -Id $script:daemon.Id -Force -ErrorAction SilentlyContinue }
  if ($script:relayProc) { Stop-Process -Id $script:relayProc.Id -Force -ErrorAction SilentlyContinue }
  $ErrorActionPreference = 'Continue'
  & $ps -NoProfile -ExecutionPolicy Bypass -File $lw stop *> $null
  if ($hasLid) { $null = Set-LidActions $scheme $lidOriginal[0] $lidOriginal[1] }
  $env:LOCALAPPDATA = $realAppData
  Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host ''
if ($script:fails -gt 0) { Write-Host "$script:fails FAILED"; exit 1 }
Write-Host 'all passed'

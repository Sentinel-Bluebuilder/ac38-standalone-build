# --- direct/windows/ci/walk.ps1: the Windows standalone live proof on a GitHub Actions runner ---
#
# Runs ON the runner (windows-2022, x64, administrator), from the repo root, in Windows PowerShell 5.1.
# Spends devnet money from the WALK_KEY wallet: one step at a time, >= 7 s between signing steps.
#
#   $env:KEYFILE=<owner key file, ACL: runner user + SYSTEM + Administrators only>  $env:TO=<close-all address>
#   $env:EV=<evidence dir>  $env:BUNDLE_DIR=<unpacked standalone-windows-amd64>  or  $env:BUNDLE_URL=<release dir>
#   $env:PROTOCOLS='wireguard amneziawg openvpn v2ray xray hysteria2'   (the first one gets the full walk)
#   $env:ESCROW=<base units per session> (default 5000000 = 5 tDVPN; faults gets the same, explicitly)  $env:FAULTS=1 (default) runs direct\faults.ps1 after the run; CLOSE_WAIT_MAX=9000 s for the 2 h close grace
#
# Order (the same as direct/macos/ci/walk.sh):
#   install -> fund-device -> fund-request (stops the sessions if the wallet cannot pay them all)
#   -> full walk on the first protocol (connect, status, disconnect)
#   -> connect + disconnect on each other protocol
#   -> faults.ps1
#   -> one session through the MCP server (vpn_up, vpn_agent_status, vpn_down; MCP=0 leaves it out)
#   -> close-all (starts the closes, stops with close-wait) -> wait out the grace -> close-all until ok -> read back 0.
# The runner's link to GitHub: GUARD_IPS = every remote IPv4 the runner processes hold
# open plus the Actions hosts, so connect.ps1 routes them outside the tunnel; kill_switch stays 'off' (install
# default). egress.txt records GitHub reachability before the run, inside each session and after each disconnect;
# a session that loses GitHub is disconnected at once.
# Every step: $EV\<NN>-<name>.{cmd,out,err,rc}. .out is the stdout (its last line is the step's JSON).
#   $EV\steps.jsonl: one line per step {n,name,rc,ok,code,money,json}. $EV\ips.jsonl, routes-*.txt, egress.txt.
#   $EV\RESULT.md is the table. The key never enters $EV: the scan at the end deletes the evidence and fails the
#   run if any file holds key bytes.
$ErrorActionPreference = 'Continue'   # the run never stops early: close-all must always be reached (native stderr under 2>&1 throws with Stop in 5.1)
Set-StrictMode -Version 1   # unset variables only: rows from the daemon and the registry may lack a property
# the service's own Environment (REG_MULTI_SZ), or nothing when the service or the value does not exist yet
function Get-SvcEnv {
  $o = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\sentinel-dvpnd$c1' -ErrorAction SilentlyContinue
  if ($o -and $o.PSObject.Properties['Environment']) { return @($o.Environment) }
  return @()
}

foreach ($v in 'KEYFILE', 'TO') { if (-not [Environment]::GetEnvironmentVariable($v)) { [Console]::Error.WriteLine("$v must be set"); exit 3 } }
if (-not ($env:BUNDLE_DIR -or $env:BUNDLE_URL)) { [Console]::Error.WriteLine('set BUNDLE_DIR or BUNDLE_URL'); exit 3 }
$EV = if ($env:EV) { $env:EV } else { Join-Path (Get-Location) 'evidence' }
$PROTOCOLS = if ($env:PROTOCOLS) { @($env:PROTOCOLS -split '\s+' | Where-Object { $_ }) } else { @('wireguard', 'amneziawg', 'openvpn', 'v2ray', 'xray', 'hysteria2') }
$FAULTS = if ($env:FAULTS) { $env:FAULTS } else { '1' }
$CLOSE_WAIT_MAX = if ($env:CLOSE_WAIT_MAX) { [int]$env:CLOSE_WAIT_MAX } else { 9000 }
$TX_GAP = if ($env:TX_GAP) { [int]$env:TX_GAP } else { 7 }
# one 100 MB block per session is plenty for connect + IP check + disconnect: 10 tDVPN covers nodes up to 100 tDVPN/GB
$ESCROW = if ($env:ESCROW) { $env:ESCROW } else { '5000000' }
$PS = Join-Path $PSHOME 'powershell.exe'
$utf8 = New-Object System.Text.UTF8Encoding($false)
[void](New-Item -ItemType Directory -Force -Path $EV)
$steps = Join-Path $EV 'steps.jsonl'
[System.IO.File]::WriteAllText($steps, '', $utf8)
$script:N = 0; $script:FAILS = 0; $script:LAST = $null; $script:RC = 0; $script:FAULT_DEPOSITS = ''; $script:LEFTOVER_LINES = @()
function Add-Ev([string]$file, [string]$text) { [System.IO.File]::AppendAllText((Join-Path $EV $file), $text + "`n", $utf8) }

# --- the runner's own link: hosts to keep outside the tunnel, and the reachability check ---
$ACTIONS_HOSTS = @('github.com', 'api.github.com', 'pipelines.actions.githubusercontent.com', 'results-receiver.actions.githubusercontent.com',
  'broker.actions.githubusercontent.com', 'run-actions-1-azure-eastus.actions.githubusercontent.com', 'productionresultssa0.blob.core.windows.net')
function Get-RunnerGuardIps {
  $ips = @()
  $pids = @(Get-Process -Name 'Runner.Listener', 'Runner.Worker', 'Runner.Common' -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
  foreach ($c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)) {
    if ($pids -contains $c.OwningProcess) { $ips += $c.RemoteAddress }
  }
  foreach ($h in $ACTIONS_HOSTS) {
    try { $ips += @([System.Net.Dns]::GetHostAddresses($h) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.IPAddressToString }) }
    catch { Add-Ev 'egress.txt' "dns $h failed: $($_.Exception.Message)" }
  }
  return @($ips | Where-Object { $_ -match '^([0-9]{1,3}\.){3}[0-9]{1,3}$' -and $_ -notmatch '^(127|10|169\.254|192\.168)\.' } | Select-Object -Unique)
}
# Test-Egress <label>: GitHub reachable from the runner? One line in egress.txt; returns $true when api.github.com answers
function Test-Egress([string]$label) {
  $code = (& curl.exe -s -o NUL -w '%{http_code}' --max-time 15 https://api.github.com/zen 2>&1 | Out-String).Trim()
  $pipe = Test-NetConnection -ComputerName 'pipelines.actions.githubusercontent.com' -Port 443 -InformationLevel Quiet -WarningAction SilentlyContinue
  $ok = ($code -eq '200')
  Add-Ev 'egress.txt' ('{0} {1,-28} api.github.com={2} pipelines:443={3}' -f (Get-Date).ToUniversalTime().ToString('HH:mm:ssZ'), $label, $code, $pipe)
  Write-Host "    egress $label api=$code pipelines=$pipe"
  return $ok
}

# Invoke-WalkStep <name> <signs> <script> [args] [env]: run one direct\ script in a child PowerShell, keep everything,
# never stop the run on a failure. With <node exe>, <script> is a .mjs in direct\windows\ci instead
function Invoke-WalkStep([string]$Name, [bool]$Signs, [string]$ScriptName, [string[]]$ScriptArgs = @(), [hashtable]$Vars = @{}, [string]$NodeExe = '') {
  $script:N++
  $f = Join-Path $EV ('{0:d2}-{1}' -f $script:N, $Name)
  $envText = (@($Vars.GetEnumerator() | Where-Object { $_.Key -ne 'KEYFILE' } | ForEach-Object { "`$env:$($_.Key)='$($_.Value)'; " }) -join '')
  if ($Vars.ContainsKey('KEYFILE')) { $envText = "`$env:KEYFILE=<key file>; $envText" }
  $line = if ($NodeExe) { "node direct\windows\ci\$ScriptName.mjs" } else { "powershell -NoProfile -ExecutionPolicy Bypass -File direct\$ScriptName.ps1" }
  [System.IO.File]::WriteAllText("$f.cmd", "$envText$line $($ScriptArgs -join ' ')`n", $utf8)
  Write-Host "=== $($script:N) $Name"
  $saved = @{}
  foreach ($k in $Vars.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, [string]$Vars[$k]) }
  $rc = 1
  try {
    $exe = if ($NodeExe) { $NodeExe } else { $PS }
    $argv = if ($NodeExe) { @("direct\windows\ci\$ScriptName.mjs") + $ScriptArgs } else { @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "direct\$ScriptName.ps1") + $ScriptArgs }
    $p = Start-Process -FilePath $exe -ArgumentList $argv -RedirectStandardOutput "$f.out" -RedirectStandardError "$f.err" -NoNewWindow -Wait -PassThru
    $rc = $p.ExitCode
  } catch {
    Add-Ev 'walk-errors.txt' "$Name could not start: $($_.Exception.Message)"
  } finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  }
  [System.IO.File]::WriteAllText("$f.rc", "$rc`n", $utf8)
  $lines = @()
  if (Test-Path -LiteralPath "$f.out") { $lines = @([System.IO.File]::ReadAllLines("$f.out") | Where-Object { $_.Trim() }) }
  $last = if ($lines.Count) { $lines[-1] } else { '' }
  $j = $null
  if ($last) { try { $j = $last | ConvertFrom-Json } catch { Write-Host "    last line is not JSON: $($_.Exception.Message)" } }
  $row = [ordered]@{ n = $script:N; name = $Name; rc = $rc; ok = $false; code = 'no-json'; money = ''; json = $null }
  if ($j) {
    $row.ok = [bool]($j.PSObject.Properties['ok'] -and $j.ok)
    $row.code = if ($j.PSObject.Properties['code']) { [string]$j.code } else { '' }
    $row.money = if ($j.PSObject.Properties['money']) { [string]$j.money } else { '' }
    $row.json = $j
  }
  [System.IO.File]::AppendAllText($steps, (($row | ConvertTo-Json -Compress -Depth 20) + "`n"), $utf8)
  Write-Host "    rc=$rc ok=$($row.ok) code=$($row.code) money=$($row.money)"
  if ($rc -ne 0) { $script:FAILS++ }
  if ($Signs) { Start-Sleep -Seconds $TX_GAP }   # devnet rule: >= 7 s between transactions
  $script:LAST = $j; $script:RC = $rc
}
function Save-Routes([string]$file, [string]$title) {
  $t = "## $title`n" + (route.exe print -4 | Out-String) + (Get-NetAdapter | Format-Table -AutoSize Name, InterfaceDescription, Status | Out-String)
  Add-Ev $file $t
}
function Get-Field($j, [string]$k) { if ($j -and $j.PSObject.Properties[$k]) { return $j.$k } else { return $null } }

# --- the daemon under test must be the bundle's: a reinstall in between (a faults case did that on Linux) would make
# every later proof a proof of another program ---
. (Join-Path $PSScriptRoot 'daemon-hash.ps1')   # Get-BundleDaemonSha, Get-ServiceDaemon; the static job runs the same file
$script:DAEMON_SHA = ''
# Test-Daemon <label>: one line in daemon.txt; $true when the running daemon (or, before its first start, the service's
# program) is the bundle's. $false counts as a failed step.
function Test-Daemon([string]$label) {
  $exe = ''; $got = ''; $how = 'unread'
  try { $d = Get-ServiceDaemon; $exe = $d.exe; $how = $d.how; $got = $d.sha
  } catch { Add-Ev 'walk-errors.txt' "daemon hash ${label}: $($_.Exception.Message)" }
  $ok = [bool]($got -and $script:DAEMON_SHA -and $got -ceq $script:DAEMON_SHA)
  $line = "{0} {1,-26} {2} {3} sha256={4} {5}" -f (Get-Date).ToUniversalTime().ToString('HH:mm:ssZ'), $label, $how, $(if ($exe) { $exe } else { '(no program found)' }), $(if ($got) { $got } else { 'unread' }), $(if ($ok) { 'PASS: the bundle''s' } else { "FAIL: the bundle's is $(if ($script:DAEMON_SHA) { $script:DAEMON_SHA } else { 'unread' })" })
  Add-Ev 'daemon.txt' $line; Write-Host "    daemon $line"
  if (-not $ok) { $script:FAILS++; $script:DAEMON_BAD += "daemon check failed: $label" }
  return $ok
}
$script:DAEMON_BAD = @()

# --- 0. before anything: the runner's link and the hosts to guard ---
$guard = Get-RunnerGuardIps
$env:GUARD_IPS = $guard -join ' '
Add-Ev 'egress.txt' "guard ips ($($guard.Count)): $($env:GUARD_IPS)"
[void](Test-Egress 'before')
Save-Routes 'routes-before.txt' 'before install'

# --- 1. install ---
$ienv = @{ KEYFILE = $env:KEYFILE }
if ($env:BUNDLE_DIR) { $ienv.BUNDLE_DIR = $env:BUNDLE_DIR } else { $ienv.BUNDLE_URL = $env:BUNDLE_URL }
Invoke-WalkStep install $false install @() $ienv
# the install's machine state, for the PROOF row (no key material: paths, services, adapters)
$st = New-Object System.Text.StringBuilder
[void]$st.AppendLine('## %ProgramFiles%\Agentic Privacy')
[void]$st.AppendLine((Get-ChildItem -Recurse "$env:ProgramFiles\Agentic Privacy" -File -ErrorAction SilentlyContinue | Select-Object -First 80 | Format-Table -AutoSize FullName, Length | Out-String))
[void]$st.AppendLine('## sc qc / qfailure'); [void]$st.AppendLine((sc.exe qc 'sentinel-dvpnd$c1' | Out-String)); [void]$st.AppendLine((sc.exe qfailure 'sentinel-dvpnd$c1' | Out-String))
[void]$st.AppendLine('## service Environment')
[void]$st.AppendLine(((Get-SvcEnv) | Out-String))
[void]$st.AppendLine('## config kill_switch'); [void]$st.AppendLine((Select-String -Path 'C:\ProgramData\sentinel-dvpn\c1\config.toml' -Pattern '^kill_switch' -ErrorAction SilentlyContinue | Out-String))
$tap = Join-Path $env:ProgramFiles 'OpenVPN\bin\tapctl.exe'
if (Test-Path -LiteralPath $tap) { [void]$st.AppendLine('## tapctl list'); [void]$st.AppendLine((& $tap list 2>&1 | Out-String)) }
[void]$st.AppendLine('## group sentinel-dvpn'); [void]$st.AppendLine((net.exe localgroup sentinel-dvpn 2>&1 | Out-String))
[System.IO.File]::WriteAllText((Join-Path $EV 'install-state.txt'), $st.ToString(), $utf8)

# --- the daemon's RPC: it reads [rpc] url / ws_url from config.toml, not the environment (as macos/ci/walk.sh) ---
# Set-TomlRpc <text> <https url>: the text with both [rpc] values replaced, or $null unless each was there exactly once
function Set-TomlRpc([string]$toml, [string]$https) {
  if ($https -notmatch '^https?://[^''\s]+$') { return $null }
  $wss = $https -replace '^https:', 'wss:' -replace '^http:', 'ws:'
  $inRpc = $false; $hits = @{ url = 0; ws_url = 0 }
  $outRows = foreach ($line in ($toml -split "`n")) {
    $bare = $line.TrimEnd("`r"); $cr = $line.Substring($bare.Length)
    if ($bare -match '^\s*\[') { $inRpc = ($bare.Trim() -eq '[rpc]') }
    if ($inRpc -and $bare -match '^(url|ws_url)\s*=') {
      $key = $Matches[1]; $hits[$key]++
      "$key = '$(if ($key -eq 'url') { $https } else { $wss })'$cr"
    } else { $line }
  }
  if ($hits.url -ne 1 -or $hits.ws_url -ne 1) { return $null }
  return ($outRows -join "`n")
}
$script:RPC_SET = $false
if ($script:RC -eq 0 -and $env:RPC_URL) {
  $cfgPath = 'C:\ProgramData\sentinel-dvpn\c1\config.toml'
  try {
    $newToml = Set-TomlRpc ([System.IO.File]::ReadAllText($cfgPath)) $env:RPC_URL
    if ($newToml) { [System.IO.File]::WriteAllText($cfgPath, $newToml, $utf8); $script:RPC_SET = $true }
  } catch { Add-Ev 'walk-errors.txt' "daemon config rpc: $($_.Exception.GetType().Name)" }
  Add-Ev 'rpc.txt' $(if ($script:RPC_SET) { 'rpc: the daemon config uses the RPC_URL secret (value not recorded)' } else { 'rpc: could not set [rpc] url/ws_url in the daemon config; the daemon stays on the public RPC' })
} else { Add-Ev 'rpc.txt' 'rpc: public devnet RPC (no RPC_URL secret, or install failed)' }

if ($script:RC -eq 0) {
  try { $script:DAEMON_SHA = Get-BundleDaemonSha } catch { Add-Ev 'walk-errors.txt' "bundle daemon hash: $($_.Exception.Message)" }
  # --- 2. money ---
  Invoke-WalkStep fund-device $true fund-device @('--sol', '0.03', '--yes')
  # after fund-device: fund-request wants SOL on both keys.
  # enough for every deposit of this run, or none is opened: one ESCROW per protocol, one for the MCP
  # session, and one the funded faults cases must find in the wallet (they spend only fees)
  $need = [long]$ESCROW * ($PROTOCOLS.Count + $(if ($env:MCP -ne '0') { 1 } else { 0 }) + $(if ($FAULTS -eq '1') { 1 } else { 0 }))
  Invoke-WalkStep fund-request $false fund-request @() @{ MIN_DVPN = $need; WANT_DVPN = $need; ESCROW = $ESCROW }
  if ((Get-Field $script:LAST 'code') -eq 'not-funded') {
    Add-Ev 'walk-errors.txt' "the wallet cannot pay the $need base units this run needs: no session, no faults, only close-all"
    $PROTOCOLS = @(); $FAULTS = '0'; $env:MCP = '0'
  }

  # --- 3. the proof run: the first protocol in full, then connect + disconnect for the rest ---
  $first = $true
  foreach ($p in $PROTOCOLS) {
    $cell = @{ PROTOCOL = $p; ESCROW = $ESCROW }
    if ($p -eq 'openvpn' -and $env:OPENVPN_NODE) { $cell.NODE = $env:OPENVPN_NODE; if ($env:OPENVPN_MAX_PRICE) { $cell.MAX_PRICE = $env:OPENVPN_MAX_PRICE } }
    if (-not (Test-Daemon "before $p")) { Add-Ev 'walk-errors.txt' "$p not run: the daemon is not the bundle's"; continue }   # no deposit on an unknown daemon
    # rpc-busy with money none (public devnet RPC 429s runner IPs): the same connect again after 30, 60, 120 s
    Invoke-WalkStep "connect-$p" $true connect @('--yes') $cell
    foreach ($w in 30, 60, 120) {
      if ($script:RC -eq 0 -or (Get-Field $script:LAST 'code') -ne 'rpc-busy' -or (Get-Field $script:LAST 'money') -ne 'none') { break }
      Add-Ev 'walk-errors.txt' "connect-$p rpc-busy (money none): again in $w s"; Start-Sleep -Seconds $w
      Invoke-WalkStep "connect-$p-again" $true connect @('--yes') $cell
    }
    # proof that the daemon starts with that config: the service state after its first start
    if ($first -and $script:RPC_SET) {
      $dsvc = Get-Service -Name 'sentinel-dvpnd$c1' -ErrorAction SilentlyContinue
      $kept = [System.IO.File]::ReadAllText($cfgPath).Contains($env:RPC_URL)
      Add-Ev 'rpc.txt' "rpc: after the first connect the service is $(if ($dsvc) { $dsvc.Status } else { 'missing' }); config still holds the private RPC: $kept; connect code: '$(Get-Field $script:LAST 'code')'"
    }
    if ($script:RC -eq 0 -and $script:LAST) {
      $ip = [ordered]@{ protocol = $p }
      foreach ($k in 'beforeIp', 'exitIp', 'nodeIp', 'node', 'session', 'channel', 'proxy') { $ip[$k] = Get-Field $script:LAST $k }
      $ip.ipChanged = [bool]($ip.exitIp -and $ip.beforeIp -and $ip.exitIp -ne $ip.beforeIp)
      Add-Ev 'ips.jsonl' ($ip | ConvertTo-Json -Compress)
      Save-Routes 'routes-connected.txt' $p
      $linked = Test-Egress "in-session $p"
      if (-not $linked) { Add-Ev 'walk-errors.txt' "$p session cut the runner's link to GitHub: disconnecting at once" }
      elseif ($first) { Invoke-WalkStep "status-$p" $false status }
    }
    [void](Test-Daemon "after $p")   # the process that carried the session
    Invoke-WalkStep "disconnect-$p" $false disconnect
    Save-Routes 'routes-after.txt' "after $p"
    [void](Test-Egress "after $p")
    $first = $false
  }

  # --- 4. faults (its shims block every client start and every sendTransaction: no deposit can open; the live
  # writes are fees). ESCROW is passed explicitly anyway, and the owner's channels are counted before and after:
  # any channel faults opened is listed in RESULT.md and the close-all below covers every channel of the owner.
  if ($FAULTS -eq '1') {
    $cli = Join-Path $env:ProgramFiles 'Agentic Privacy\bin\sentinel-dvpn.exe'   # by path: this process still has the PATH from before install
    $own = ''
    try { $own = [string]((& $cli key show owner 2>$null | Out-String) | ConvertFrom-Json).public_key } catch { Add-Ev 'walk-errors.txt' "key show owner: $($_.Exception.Message)" }
    function Get-OwnerChannels {   # the owner's channel addresses (a top-level JSON array: foreach unrolls it on 5.1)
      if (-not $own) { return @('unread') }   # never 0: an unknown count must not look like "no deposit"
      $t = & $cli channel search --owner $own 2>$null | Out-String
      try { return @(foreach ($c in ($t | ConvertFrom-Json)) { [string]$c.address }) } catch { Add-Ev 'walk-errors.txt' "channel search: $($_.Exception.Message)"; return @('unread') }
    }
    $chBefore = @(Get-OwnerChannels)
    Invoke-WalkStep faults $true faults @() @{ LOG = (Join-Path $EV 'faults.log'); ESCROW = $ESCROW }
    $chAfter = @(Get-OwnerChannels)
    $opened = @($chAfter | Where-Object { $chBefore -notcontains $_ })
    $script:FAULT_DEPOSITS = if ($chBefore -contains 'unread' -or $chAfter -contains 'unread') { 'faults deposits: NOT READ (see walk-errors.txt); close-all below closes every channel of the owner' } else { "faults deposits: owner channels before $($chBefore.Count), after $($chAfter.Count), opened by faults $($opened.Count)$(if ($opened.Count) { ': ' + ($opened -join ', ') } else { '' }) (ESCROW $ESCROW base units); close-all below closes every channel of the owner" }
    Add-Ev 'faults-deposits.txt' $script:FAULT_DEPOSITS
  }

  # --- 4b. the same session through the MCP server. After faults, because vpn_down starts the close of every deposit ---
  if ($env:MCP -ne '0' -and -not (Test-Daemon 'before mcp')) { Add-Ev 'walk-errors.txt' "mcp not run: the daemon is not the bundle's" }
  elseif ($env:MCP -ne '0') {
    $nodeCmd = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $nodeExe = if ($nodeCmd) { $nodeCmd.Source } else { 'node-not-found.exe' }   # no Node: the step fails and says so
    Invoke-WalkStep mcp $true mcp-walk @("`"$EV`"", $PROTOCOLS[0]) @{ ESCROW = $ESCROW } $nodeExe
    [void](Test-Egress 'after mcp'); [void](Test-Daemon 'after mcp')
  }

  # --- 5. close-all: the first run starts the closes and stops with close-wait; wait out the grace ---
  Invoke-WalkStep close-all-1 $true close-all @('--to', $env:TO, '--yes')
  $t0 = Get-Date; $i = 2; $busy = 0
  # close-wait: wait out the grace (600 s steps); rpc-busy: again after 30, 60, 120 s, then every 120 s (both bounded)
  while ($script:RC -ne 0 -and (Get-Field $script:LAST 'code') -in 'close-wait', 'rpc-busy') {
    if (((Get-Date) - $t0).TotalSeconds -ge $CLOSE_WAIT_MAX) { Add-Ev 'walk-errors.txt' "close-all not done after $CLOSE_WAIT_MAX s"; break }
    if ((Get-Field $script:LAST 'code') -eq 'rpc-busy') {
      $w = @(30, 60, 120)[[Math]::Min($busy, 2)]; $busy++
      Add-Ev 'walk-errors.txt' "close-all rpc-busy (try $busy): again in $w s"; Start-Sleep -Seconds $w
    } else { Start-Sleep -Seconds 600 }
    Invoke-WalkStep "close-all-$i" $true close-all @('--to', $env:TO, '--yes'); $i++
  }
  # close-all finished: the rescue step has nothing to do (it reads this marker)
  if ($script:RC -eq 0) { [System.IO.File]::WriteAllText((Join-Path $EV '.closed'), (Get-Date).ToUniversalTime().ToString('s') + "Z`n", $utf8) }
  Invoke-WalkStep balances-after $false fund-request   # read back: both keys at 0 (not-funded, exit 4: expected)
  # leftovers of an earlier, stopped run (LEFTOVER): after close-all each must be gone (closed) from the chain.
  # Read from parsed RPC fields (getAccountInfo .result.value), never by matching text.
  foreach ($ch in @("$env:LEFTOVER" -split '\s+' | Where-Object { $_ })) {
    $rpcUrl = if ($env:RPC_URL) { $env:RPC_URL } else { 'https://api.devnet.solana.com' }
    $state = 'unread'
    try {
      $body = '{"jsonrpc":"2.0","id":1,"method":"getAccountInfo","params":["' + $ch + '",{"encoding":"base64","commitment":"confirmed"}]}'
      $res = Invoke-RestMethod -Uri $rpcUrl -Method Post -ContentType 'application/json' -Body $body -TimeoutSec 30
      $state = if ($null -eq $res.result) { 'unread (no result)' } elseif ($null -eq $res.result.value) { 'closed by close-all (account gone)' } else { "STILL OPEN ($($res.result.value.lamports) lamports)" }
    } catch { $state = "unread: $($_.Exception.Message)" }
    $script:LEFTOVER_LINES += "leftover channel $ch (an earlier run stopped before its close-all): $state"
    Add-Ev 'leftover.txt' $script:LEFTOVER_LINES[-1]
  }
  if ($script:RC -eq 4) { $script:FAILS-- }
}
[void](Test-Egress 'end')

# --- 6. key scan: no file in $EV may hold key bytes (the array's first numbers, or the whole file) ---
$raw = ([System.IO.File]::ReadAllText($env:KEYFILE)) -replace '\s', ''
$probe = $raw.Substring(0, [Math]::Min(40, $raw.Length))
$leak = @(Get-ChildItem -LiteralPath $EV -Recurse -File | Where-Object {
    $c = ([System.IO.File]::ReadAllText($_.FullName)) -replace '\s', ''
    $c.Contains($probe) -or $c.Contains($raw)
  })
$raw = $null; $probe = $null
if ($leak.Count) {
  Write-Host "KEY MATERIAL FOUND IN EVIDENCE ($($leak.Count) files): deleting the evidence, failing the run"
  Remove-Item -LiteralPath $EV -Recurse -Force
  exit 5
}

# --- 7. summary ---
$md = New-Object System.Text.StringBuilder
[void]$md.AppendLine('| # | step | rc | ok | code | money |'); [void]$md.AppendLine('|---|---|---|---|---|---|')
foreach ($l in [System.IO.File]::ReadAllLines($steps)) {
  if (-not $l) { continue }
  $r = $l | ConvertFrom-Json
  [void]$md.AppendLine("| $($r.n) | $($r.name) | $($r.rc) | $($r.ok) | $($r.code) | $($r.money) |")
}
$ipsFile = Join-Path $EV 'ips.jsonl'
if (Test-Path -LiteralPath $ipsFile) {
  [void]$md.AppendLine(''); [void]$md.AppendLine('| protocol | before | exit | changed | proxy |'); [void]$md.AppendLine('|---|---|---|---|---|')
  foreach ($l in [System.IO.File]::ReadAllLines($ipsFile)) {
    if (-not $l) { continue }
    $r = $l | ConvertFrom-Json
    [void]$md.AppendLine("| $($r.protocol) | $($r.beforeIp) | $($r.exitIp) | $($r.ipChanged) | $($r.proxy) |")
  }
}
if ($script:FAULT_DEPOSITS) { [void]$md.AppendLine(''); [void]$md.AppendLine($script:FAULT_DEPOSITS) }
[void]$md.AppendLine(''); [void]$md.AppendLine($(if ($script:DAEMON_BAD.Count) { $script:DAEMON_BAD -join '; ' } else { "daemon: every check in daemon.txt found the bundle's sentinel-dvpnd.exe ($($script:DAEMON_SHA))" }))
foreach ($l in $script:LEFTOVER_LINES) { [void]$md.AppendLine(''); [void]$md.AppendLine($l) }
[System.IO.File]::WriteAllText((Join-Path $EV 'RESULT.md'), $md.ToString(), $utf8)
Write-Host $md.ToString()
Write-Host "failed steps: $($script:FAILS)"
if ($script:FAILS -eq 0) { exit 0 } else { exit 1 }

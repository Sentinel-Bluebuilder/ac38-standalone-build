# --- direct\faults.ps1: drive every failure of the Windows direct\ scripts once, check it against DIRECT.md ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\faults.ps1    # repo root, administrator, installed box
#
# The Windows twin of direct/faults.sh. Each case makes one fault happen, runs one script, and checks its last
# JSON line:
#   - "code" is the one expected, and it is listed in docs/DIRECT-REFERENCE.md's Path B code table
#   - the exit matches the exit table (6 only when money is none, else 1)
#   - "money" is one of none/open/unclear/refund, and "moneyNote" is not empty
#   - "next" is not empty, has no <placeholder>, parses as PowerShell, and every command in it exists
#   - the whole line matches its JSON Schema (direct/schema/: failure, preview, or <step>.json)
# Faults come from real conditions where that is safe (no key, a key others can read, not funded, a bogus node,
# a corrupted bundle, the daemon stopped, a bogus RPC URL) and otherwise from PATH shims (sentinel-dvpn.cmd,
# sentinel-dvpnd.cmd, curl.cmd in a temp folder put first on PATH) that return the upstream error text seen live.
# NO MONEY MOVES: the shims block every `sentinel-dvpn client start` and every sendTransaction. The one live
# write is the grant-cap check: two `grant update-grant` calls (+1 base unit, then back), 2 fees of 5000 lamports.
# FX_NO_LIVE_WRITE=1 skips it, for a wallet that may only preview.
# IT CHANGES THE BOX: it stops and restarts the daemon service (an active session ends). Run it on a test box.
# Prints one line per case, then {"ok":...,"step":"faults","pass":N,"fail":M,"log":...}. Exit 0 all pass, 1 any fail.
$ErrorActionPreference = 'Stop'
foreach ($a in $args) {
  if ("$a" -eq '--help' -or "$a" -eq '-h') {
    foreach ($l in [System.IO.File]::ReadAllLines($PSCommandPath) | Select-Object -Skip 1) { if ($l -notmatch '^#') { break }; [Console]::Out.WriteLine(($l -replace '^# ?', '')) }
    [Console]::Out.WriteLine('{"ok":true,"step":"help","next":"powershell -NoProfile -ExecutionPolicy Bypass -File direct\\faults.ps1"}'); exit 0
  }
}
$repo = Split-Path -Parent $PSScriptRoot
Set-Location -LiteralPath $repo
$DOC = 'docs\DIRECT-REFERENCE.md'
if (-not (Test-Path -LiteralPath $DOC)) {
  [Console]::Error.WriteLine('docs\DIRECT-REFERENCE.md not found next to direct\: this copy is incomplete')
  [Console]::Out.WriteLine('{"ok":false,"step":"faults","code":"usage","money":"none","moneyNote":"Nothing was paid.","error":"docs\\DIRECT-REFERENCE.md not found next to direct\\: this copy is incomplete; no case has run","next":"Get-ChildItem -Name"}')
  exit 3
}
. (Join-Path $PSScriptRoot 'soltx.ps1')
$psExe = (Get-Process -Id $PID).Path
$INSTANCE = if ($env:INSTANCE) { $env:INSTANCE } else { 'c1' }
$SERVICE = 'sentinel-dvpnd$' + $INSTANCE
$FX = Join-Path $env:TEMP ('fx-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
[void](New-Item -ItemType Directory -Force -Path "$FX\bin", "$FX\nohome", "$FX\emptykit")
$LOG = if ($env:LOG) { $env:LOG } else { 'faults-' + [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ') + '.log' }   # LOG=<path>: where the log goes (CI evidence)
$script:PASS = 0; $script:FAILN = 0; $script:LastErr = ''; $script:LastOut = ''   # the last child run, for failure lines
$RPCU = if ($env:RPC_URL) { $env:RPC_URL } else { 'https://api.devnet.solana.com' }
# a shell opened before install.ps1 lacks the kit's bin folder on its PATH (install puts it on the machine PATH)
$kitBin = Join-Path $(if ($env:KIT_DIR) { $env:KIT_DIR } else { Join-Path $env:ProgramFiles 'Agentic Privacy' }) 'bin'
if ((Test-Path -LiteralPath $kitBin) -and (($env:PATH -split ';') -notcontains $kitBin)) { $env:PATH = "$env:PATH;$kitBin" }
foreach ($tool in 'sentinel-dvpn', 'sentinel-dvpnd') {
  if (-not (Get-Command $tool -CommandType Application -ErrorAction SilentlyContinue)) {
    [Console]::Error.WriteLine("$tool not found on PATH: run install.ps1 first")
    [Console]::Out.WriteLine('{"ok":false,"step":"faults","code":"tool-missing","money":"none","moneyNote":"Nothing was paid.","error":"' + $tool + ' not found on PATH","next":"powershell -NoProfile -ExecutionPolicy Bypass -File direct\\install.ps1"}'); exit 3
  }
}
$REAL_DVPN = (Get-Command sentinel-dvpn -CommandType Application | Select-Object -First 1).Source
$REAL_DVPND = (Get-Command sentinel-dvpnd -CommandType Application | Select-Object -First 1).Source
$REAL_CURL = "$env:SystemRoot\System32\curl.exe"
function Log([string]$l) { [Console]::Out.WriteLine($l); [System.IO.File]::AppendAllText(([System.IO.Path]::Combine($repo, $LOG)), "$l`r`n", (New-Object System.Text.UTF8Encoding($false))) }
function Real([string]$exe, [string[]]$a) {   # a real tool, outside the shims: stdout text ('' on failure, logged)
  $ErrorActionPreference = 'Continue'   # 5.1: native stderr under Stop is a terminating error
  $o = & $exe @a 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) { [Console]::Error.WriteLine("$exe $($a -join ' ') failed: $o"); return '' }
  return $o.Trim()
}
# PS 5.1 ConvertFrom-Json emits a JSON array as ONE object: foreach unrolls it into its elements
function ConvertFrom-JsonList([string]$t) { foreach ($e in ($t | ConvertFrom-Json)) { $e } }
function Rpc([string]$body) {
  $f = Join-Path $FX 'rpc.json'; [System.IO.File]::WriteAllText($f, $body)
  $o = & $REAL_CURL -s -m 20 $RPCU -H 'content-type: application/json' --data-binary "@$f" | Out-String
  try { return ($o | ConvertFrom-Json) } catch { [Console]::Error.WriteLine("RPC not JSON: $o"); return $null }
}

# --- a --to that holds tDVPN, and a fresh wallet with none ---
# HOLDER=<address>: use it, no lookup. Else two lookups, each with 10/20/40 s backoff and the raw reply logged on failure:
#   1. getTokenLargestAccounts on the mint, then the owner of the largest account (some public RPCs refuse it);
#   2. the mint's recent transactions: an on-curve owner with a positive tDVPN balance after the transaction.
$MINT = 'Hen2LVP6KooGaXEvdSyCHWghsEY4gLLn7wix8z6zHFSa'
function Show-RpcMiss([string]$what, $reply) {
  $t = if ($null -eq $reply) { '(no JSON reply)' } else { ($reply | ConvertTo-Json -Compress -Depth 6) }
  [Console]::Error.WriteLine("holder lookup ($what) on ${RPCU}: $($t.Substring(0, [Math]::Min(300, $t.Length)))")
}
$OWNER = ((Real $REAL_DVPN @('key', 'show', 'owner')) | ConvertFrom-Json).public_key
$DEVICE = ((Real $REAL_DVPND @('key', 'show', 'operator', '--instance', $INSTANCE)) | ConvertFrom-Json).public_key
# the run's own keys are never the holder: close-all refuses --to its own owner (its own deposits are often the newest transactions)
function Test-NotSelf([string]$a) {
  if ($a -and $a -cne $OWNER -and $a -cne $DEVICE) { return $true }
  [Console]::Error.WriteLine("holder lookup: skipped $a (this run's own key)"); return $false
}
# an old transaction's balance proves nothing about now (a swept wallet has none): read the candidate's accounts
$script:HELD = @{}
function Test-HoldsNow([string]$a) {
  if ($script:HELD.ContainsKey($a)) { return $script:HELD[$a] }
  $r = Rpc "{`"jsonrpc`":`"2.0`",`"id`":1,`"method`":`"getTokenAccountsByOwner`",`"params`":[`"$a`",{`"mint`":`"$MINT`"},{`"encoding`":`"jsonParsed`"}]}"
  if (-not ($r -and $r.result)) { Show-RpcMiss 'getTokenAccountsByOwner' $r; return $false }   # not read: not remembered, the next round asks again
  $sum = [decimal]0
  foreach ($x in @($r.result.value | Where-Object { $_ })) { $sum += [decimal]$x.account.data.parsed.info.tokenAmount.amount }
  $script:HELD[$a] = ($sum -gt 0)
  if ($sum -le 0) { [Console]::Error.WriteLine("holder lookup: skipped $a (holds no tDVPN now)") }
  return $script:HELD[$a]
}
function Find-HolderLargest {
  $la = Rpc "{`"jsonrpc`":`"2.0`",`"id`":1,`"method`":`"getTokenLargestAccounts`",`"params`":[`"$MINT`"]}"
  if (-not ($la -and $la.result -and @($la.result.value).Count)) { Show-RpcMiss 'getTokenLargestAccounts' $la; return '' }
  $ai = Rpc "{`"jsonrpc`":`"2.0`",`"id`":1,`"method`":`"getAccountInfo`",`"params`":[`"$($la.result.value[0].address)`",{`"encoding`":`"jsonParsed`"}]}"
  if (-not ($ai -and $ai.result -and $ai.result.value)) { Show-RpcMiss 'getAccountInfo' $ai; return '' }
  $who = [string]$ai.result.value.data.parsed.info.owner
  if (Test-NotSelf $who) { return $who }
  return ''
}
function Find-HolderRecent {
  $sg = Rpc "{`"jsonrpc`":`"2.0`",`"id`":1,`"method`":`"getSignaturesForAddress`",`"params`":[`"$MINT`",{`"limit`":15}]}"
  if (-not ($sg -and $sg.result)) { Show-RpcMiss 'getSignaturesForAddress' $sg; return '' }
  foreach ($s in @($sg.result | Where-Object { -not $_.err })) {
    $tx = Rpc "{`"jsonrpc`":`"2.0`",`"id`":1,`"method`":`"getTransaction`",`"params`":[`"$($s.signature)`",{`"encoding`":`"json`",`"maxSupportedTransactionVersion`":1}]}"
    if (-not ($tx -and $tx.result)) { Show-RpcMiss 'getTransaction' $tx; continue }
    foreach ($b in @($tx.result.meta.postTokenBalances)) {
      if ($b.mint -ne $MINT -or -not $b.owner) { continue }
      if ([decimal]$b.uiTokenAmount.amount -le 0) { continue }
      if ((Test-OnCurve ([string]$b.owner)) -and (Test-NotSelf ([string]$b.owner)) -and (Test-HoldsNow ([string]$b.owner))) { return [string]$b.owner }
    }
    Start-Sleep -Milliseconds 400
  }
  return ''
}
$HOLDER = if ($env:HOLDER) { $env:HOLDER } else { '' }
foreach ($wait in 10, 20, 40, 0) {
  if ($HOLDER) { break }
  $HOLDER = Find-HolderLargest
  if (-not $HOLDER) { $HOLDER = Find-HolderRecent }
  if (-not $HOLDER -and $wait) { [Console]::Error.WriteLine("no tDVPN holder found yet; retrying in $wait s"); Start-Sleep -Seconds $wait }
}
if (-not $HOLDER) {
  [Console]::Error.WriteLine("cannot find a tDVPN holder on $RPCU for the close-all cases (set HOLDER=<a wallet that holds tDVPN>)")
  [Console]::Out.WriteLine('{"ok":false,"step":"faults","code":"rpc-unavailable","money":"none","moneyNote":"Nothing was paid.","error":"no tDVPN holder found for the close-all cases","next":"Start-Sleep -Seconds 60; powershell -NoProfile -ExecutionPolicy Bypass -File direct\\faults.ps1"}'); exit 6
}
$rnd = New-Object byte[] 32; [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($rnd)
$NO_TA = ConvertTo-Base58 (Get-Ed25519Public $rnd)
$OWNER_KEY = Join-Path $env:USERPROFILE '.sentinel-dvpn\keys\owner.json'
[Console]::Error.WriteLine("close-all cases use --to $HOLDER; fresh address $NO_TA")

# --- what this box can run: cases that need a funded owner or the running daemon skip (counted, never a PASS) ---
# faults.sh's own rule: run on an installed box with the daemon running and a funded key. A CI runner with a new,
# empty key has neither, so those cases skip here and run in the funded walk job.
$MIN_OWNER_LAMPORTS = 10000000L; $MIN_DEVICE_LAMPORTS = 3000000L   # 0.01 SOL for fees + rent; 0.003 SOL: the device pays the channel rent
function Get-Bal([string]$who) {
  try { return ((Real $REAL_DVPN @('wallet', 'balance', '--owner', $who)) | ConvertFrom-Json) } catch { [Console]::Error.WriteLine("wallet balance $who not JSON: $($_.Exception.Message)"); return $null }
}
$ob = Get-Bal $OWNER; $db = Get-Bal $DEVICE
$FUNDED = [bool]($ob -and $db -and [long]$ob.lamports -ge $MIN_OWNER_LAMPORTS -and [long]$ob.dvpn_base_units -gt 0 -and [long]$db.lamports -ge $MIN_DEVICE_LAMPORTS)
$svc = Get-Service -Name "sentinel-dvpnd`$$INSTANCE" -ErrorAction SilentlyContinue
$DAEMON_UP = [bool]($svc -and $svc.Status -eq 'Running')
$NEED_WHY = @{
  funded = "owner $(if ($ob) { "$($ob.lamports) lamports, $($ob.dvpn_base_units) base units" } else { 'balance unread' }); device $(if ($db) { "$($db.lamports) lamports" } else { 'balance unread' }); needs >= $MIN_OWNER_LAMPORTS + tDVPN / >= $MIN_DEVICE_LAMPORTS"
  daemon = "service sentinel-dvpnd`$$INSTANCE is $(if ($svc) { $svc.Status } else { 'not installed' })"
}
$script:SKIPN = 0
function Test-Need([string]$name, [string]$need) {   # $true: run the case; $false: logged as SKIP with the reason
  $have = if ($need -eq 'funded') { $FUNDED } else { $DAEMON_UP }
  if ($have) { return $true }
  $script:SKIPN++
  Log ('{0,-22} SKIP: needs {1} ({2})' -f $name, $need, $NEED_WHY[$need])
  return $false
}
[Console]::Error.WriteLine("funded: $FUNDED ($($NEED_WHY.funded)); daemon: $DAEMON_UP ($($NEED_WHY.daemon))")

# --- shims: a .cmd on PATH runs a PowerShell shim, which answers from FX_* or runs the real tool ---
$shimDvpn = @'
$all = $args -join ' '
if ($all -like '*client start*') {
  if ($env:FX_START_OUT) { [Console]::Out.WriteLine($env:FX_START_OUT); exit 0 }
  [Console]::Error.WriteLine($(if ($env:FX_START_ERR) { $env:FX_START_ERR -replace '\\n', "`n" } else { 'error: faults shim: client start blocked' })); exit 1
}
if ($env:FX_SEQ_MATCH -and $all -like "*$($env:FX_SEQ_MATCH)*") {
  $n = 0; if (Test-Path -LiteralPath $env:FX_SEQ_FILE) { $n = [int][System.IO.File]::ReadAllText($env:FX_SEQ_FILE) }
  [System.IO.File]::WriteAllText($env:FX_SEQ_FILE, "$($n + 1)")
  [Console]::Out.WriteLine($(if ($n -eq 0) { $env:FX_SEQ_OUT1 } else { $env:FX_SEQ_OUT2 })); exit 0
}
if ($env:FX_APPROVE_ERR -and $all -like '*wallet approve-delegate*') { [Console]::Error.WriteLine($env:FX_APPROVE_ERR); exit 1 }
if ($env:FX_MATCH2 -and $all -like "*$($env:FX_MATCH2)*") { [Console]::Out.WriteLine($env:FX_OUT2); exit 0 }
if ($env:FX_MATCH -and $all -like "*$($env:FX_MATCH)*") {
  if ($env:FX_OUT) { [Console]::Out.WriteLine($env:FX_OUT); exit 0 }
  [Console]::Error.WriteLine(($env:FX_ERR -replace '\\n', "`n")); exit 1
}
& $env:FX_REAL @args; exit $LASTEXITCODE
'@
$shimCurl = @'
$all = $args -join ' '; $body = ''
foreach ($a in $args) { if ("$a".StartsWith('@') -and (Test-Path -LiteralPath "$a".Substring(1))) { $body = [System.IO.File]::ReadAllText("$a".Substring(1)) } }
if ($body -match 'sendTransaction' -and $env:FX_CURL_SEND_LOST) { exit 28 }   # curl's timeout: no body
if ($body -match 'getMinimumBalanceForRentExemption' -and $env:FX_CURL_RENT) {   # "201=847175,299=..." or fail (no answer)
  if ($env:FX_CURL_RENT -eq 'fail') { [Console]::Error.WriteLine('curl: (7) Failed to connect to the RPC'); exit 7 }
  if ($body -match '"params":\[(\d+)\]') { foreach ($kv in $env:FX_CURL_RENT.Split(',')) { $q = $kv.Split('='); if ($q[0] -eq $Matches[1]) { [Console]::Out.WriteLine("{`"jsonrpc`":`"2.0`",`"result`":$($q[1]),`"id`":1}"); exit 0 } } }
}
if ($body -match 'getBalance' -and $env:FX_CURL_BAL) { [Console]::Out.WriteLine("{`"jsonrpc`":`"2.0`",`"result`":{`"value`":$($env:FX_CURL_BAL)},`"id`":1}"); exit 0 }
if ($body -match 'getTokenAccountsByOwner' -and $env:FX_CURL_TACCTS) { [Console]::Out.WriteLine($env:FX_CURL_TACCTS); exit 0 }
if ($body -match 'sendTransaction') { if ($env:FX_CURL_SEND) { [Console]::Out.WriteLine($env:FX_CURL_SEND) } else { [Console]::Out.WriteLine('{"error":{"code":-32002,"message":"faults shim: send blocked"}}') }; exit 0 }
if ($body -match 'getSignatureStatuses' -and $env:FX_CURL_STATUS) { [Console]::Out.WriteLine($env:FX_CURL_STATUS); exit 0 }
if ($all -match 'ipify|ifconfig\.me' -and $env:FX_IPIFY_SEQ) {   # "before,after,...": one address per read, the last one stays
  $n = 0; if (Test-Path -LiteralPath $env:FX_IPIFY_FILE) { $n = [int][System.IO.File]::ReadAllText($env:FX_IPIFY_FILE) }
  [System.IO.File]::WriteAllText($env:FX_IPIFY_FILE, "$($n + 1)")
  $q = $env:FX_IPIFY_SEQ.Split(','); [Console]::Out.WriteLine($q[[Math]::Min($n, $q.Count - 1)]); exit 0
}
if ($all -match 'ipify|ifconfig\.me' -and $env:FX_IPIFY) { [Console]::Out.WriteLine($env:FX_IPIFY); exit 0 }
if ($env:FX_REL -and $all -match 'https://fx\.invalid/(\S+)') {
  $src = Join-Path $env:FX_REL $Matches[1]; $o = [array]::IndexOf($args, '-o')
  if (-not (Test-Path -LiteralPath $src)) { [Console]::Error.WriteLine("curl: (22) The requested URL returned error: 404"); exit 22 }
  Copy-Item -LiteralPath $src -Destination $args[$o + 1] -Force; exit 0
}
& $env:FX_REAL_CURL @args; exit $LASTEXITCODE
'@
[System.IO.File]::WriteAllText("$FX\bin\shim-dvpn.ps1", $shimDvpn)
[System.IO.File]::WriteAllText("$FX\bin\shim-curl.ps1", $shimCurl)
foreach ($t in @(@('sentinel-dvpn', 'shim-dvpn.ps1', "set FX_REAL=$REAL_DVPN"), @('sentinel-dvpnd', 'shim-dvpn.ps1', "set FX_REAL=$REAL_DVPND"), @('curl', 'shim-curl.ps1', ''))) {
  $setLine = if ($t[2]) { "@$($t[2])`r`n" } else { '' }
  [System.IO.File]::WriteAllText("$FX\bin\$($t[0]).cmd", "@echo off`r`n$setLine`"$psExe`" -NoProfile -ExecutionPolicy Bypass -File `"$FX\bin\$($t[1])`" %*`r`nexit /b %ERRORLEVEL%`r`n")
}
$env:FX_REAL_CURL = $REAL_CURL
$PATH0 = $env:PATH
$env:PATH = "$FX\bin;$PATH0"

# --- DIRECT-REFERENCE.md lookups ---
$docLines = [System.IO.File]::ReadAllLines((Join-Path $repo $DOC))
function Get-DocExit([string]$code, [string]$money) {   # as faults.sh doc_exit: 3 and 6 hold only with money none, else 1
  foreach ($n in 3, 4, 5, 6) {
    if (@($docLines | Where-Object { $_ -match "^\| $n \|" -and $_.Contains("``$code``") }).Count) { if (($n -eq 6 -or $n -eq 3) -and $money -ne 'none') { return 1 }; return $n }
  }
  # not in the exit table: the code table's own "exit N" for it (e.g. unsupported-arch), else 1
  $row = @($docLines | Where-Object { $_.StartsWith("| ``$code`` |") }) | Select-Object -First 1
  if ($row -and $row -match 'exit ([0-9])') { return [int]$Matches[1] }
  return 1
}
function Test-DocCode([string]$code) {
  $in = $false
  foreach ($l in $docLines) {
    if ($l -match '^\| Path B `code` \|') { $in = $true; continue }
    if ($in -and $l -eq '') { break }
    if ($in -and $l.Contains("``$code``")) { return $true }
  }
  return $false
}
# Test-Runnable <next>: one PowerShell line that parses, has no <placeholder>, and names only commands that exist
function Test-Runnable([string]$n) {
  if (-not $n -or $n -match '[<>]') { return $false }
  $tok = $null; $err = $null
  $ast = [System.Management.Automation.Language.Parser]::ParseInput($n, [ref]$tok, [ref]$err)
  if ($err.Count) { return $false }
  foreach ($c in $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] }, $true)) {
    $name = $c.GetCommandName()
    if (-not $name) { return $false }
    if ($name -in 'powershell', 'pwsh') {
      $els = @($c.CommandElements | ForEach-Object { $_.Extent.Text })
      $fi = [Array]::IndexOf($els, '-File')
      if ($fi -lt 0 -or -not (Test-Path -LiteralPath (Join-Path $repo $els[$fi + 1]))) { return $false }
      continue
    }
    if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { return $false }
  }
  return $true
}
# --- schema check: the keywords direct/schema uses (validate.py's subset) ---
function Test-Type($v, [string]$t) {
  switch ($t) {
    'integer' { return ($v -is [int] -or $v -is [long]) }
    'number' { return ($v -is [int] -or $v -is [long] -or $v -is [double] -or $v -is [decimal]) }
    'string' { return ($v -is [string]) }
    'boolean' { return ($v -is [bool]) }
    'array' { return ($v -is [array]) }
    'object' { return ($v -is [System.Management.Automation.PSCustomObject]) }
    'null' { return ($null -eq $v) }
  }
  return $false
}
function Test-Schema($v, $s, [string]$path) {
  $props = @($s.PSObject.Properties.Name)
  if ($props -contains 'const' -and -not ("$v" -ceq "$($s.const)" -and ($v -is [bool]) -eq ($s.const -is [bool]))) { return "$path`: $v is not $($s.const)" }
  if ($props -contains 'enum' -and @($s.enum | Where-Object { "$_" -ceq "$v" }).Count -eq 0) { return "$path`: $v not in enum" }
  if ($props -contains 'type') { $ts = @($s.type); if (-not @($ts | Where-Object { Test-Type $v $_ }).Count) { return "$path`: $v is not $($ts -join '/')" } }
  if ($v -is [string]) {
    if ($props -contains 'minLength' -and $v.Length -lt $s.minLength) { return "$path`: empty" }
    if ($props -contains 'pattern' -and $v -cnotmatch $s.pattern) { return "$path`: '$v' does not match $($s.pattern)" }
  }
  if (($v -is [int] -or $v -is [long]) -and $props -contains 'minimum' -and $v -lt $s.minimum) { return "$path`: $v below $($s.minimum)" }
  if ($v -is [array] -and $props -contains 'items') { for ($i = 0; $i -lt $v.Count; $i++) { $e = Test-Schema $v[$i] $s.items "$path[$i]"; if ($e) { return $e } } }
  if ($v -is [System.Management.Automation.PSCustomObject]) {
    $have = @($v.PSObject.Properties.Name)
    foreach ($k in @($s.required)) { if ($k -and $have -notcontains $k) { return "$path`: missing $k" } }
    $sp = if ($props -contains 'properties') { $s.properties } else { $null }
    foreach ($k in $have) {
      if ($sp -and @($sp.PSObject.Properties.Name) -contains $k) { $e = Test-Schema $v.$k $sp.$k "$path.$k"; if ($e) { return $e } }
      elseif ($props -contains 'additionalProperties' -and $s.additionalProperties -eq $false) { return "$path`: unexpected field $k" }
    }
  }
  return $null
}
function Test-Line([string]$line) {   # '' when the line matches its schema and its next is runnable, else the first problem
  try { $j = $line | ConvertFrom-Json } catch { return "not JSON: $line" }
  if ($j -isnot [System.Management.Automation.PSCustomObject]) { return 'not a JSON object' }
  $names = @($j.PSObject.Properties.Name)
  $name = if ($j.step -in 'faults', 'build' -and $names -notcontains 'code') { $j.step } elseif ($j.needsConfirm) { 'preview' } elseif ($j.ok -eq $false) { 'failure' } else { [string]$j.step }
  $p = Join-Path $repo "direct\schema\$name.json"
  if ($name -notmatch '^[a-z-]+$' -or -not (Test-Path -LiteralPath $p)) { return "no schema for step $name" }
  $e = Test-Schema $j ([System.IO.File]::ReadAllText($p) | ConvertFrom-Json) $name
  if ($e) { return $e }
  foreach ($f in 'next', 'then') { if ($names -contains $f -and $null -ne $j.$f -and -not (Test-Runnable ($j.$f -replace '\s+#.*$', ''))) { return "$f not runnable: $($j.$f)" } }
  return ''
}

# --- runners ---
# Invoke-Fx <env hashtable> <script> <args>: run one script in a child PowerShell with the shims; @{ rc; last; err }
function Invoke-Fx([hashtable]$envs, [string]$script, [string[]]$a = @()) {
  $saved = @{}
  foreach ($k in $envs.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); [Environment]::SetEnvironmentVariable($k, [string]$envs[$k]) }
  try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $psExe
    $file = @("direct\$script.ps1"); if ($envs.FX_ROUTE_SEQ) { $file = @("$FX\bin\session.ps1") + $file }   # with the session stand-ins
    $psi.Arguments = (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File') + $file + $a | ForEach-Object { if ("$_" -match '[\s"]' -or "$_" -eq '') { '"' + ("$_" -replace '"', '\"') + '"' } else { "$_" } }) -join ' '
    $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.WorkingDirectory = $repo
    foreach ($k in $envs.Keys) { if ([string]$envs[$k] -ceq '<empty>') { $psi.EnvironmentVariables[$k] = '' } }   # set but empty
    $p = [System.Diagnostics.Process]::Start($psi)
    $et = $p.StandardError.ReadToEndAsync(); $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    $last = @($out -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
    $script:LastErr = "$($et.Result)"; $script:LastOut = $out
    return @{ rc = $p.ExitCode; last = "$last"; err = $et.Result; out = $out }
  } finally {
    foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k]) }
  }
}
function Add-Result([string]$name, [string]$why, [string]$detail) {
  if (-not $why) { $script:PASS++; $v = 'PASS' } else { $script:FAILN++; $v = "FAIL:$why" }
  Log ('{0,-22} {1} | {2}' -f $name, $detail, $v)
  if ($why) {   # a failure carries the child's own words: its stderr tail (the "unexpected error ... At line" text) and stdout lines before the JSON
    $e = @($script:LastErr -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 6) -join ' // '
    $o = @($script:LastOut -split "`r?`n" | Where-Object { $_.Trim() } | Select-Object -Last 3 | Select-Object -First 2) -join ' // '
    Log ("    stderr: " + $e.Substring(0, [Math]::Min(900, $e.Length)))
    Log ("    stdout: " + $o.Substring(0, [Math]::Min(300, $o.Length)))
  }
}
function Read-Field([string]$line, [string]$f) { try { return [string](($line | ConvertFrom-Json).$f) } catch { return '' } }
# Test-Case <case> <want code> <rc> <last line>: the checker
function Test-Case([string]$name, [string]$want, [int]$rc, [string]$line) {
  $code = Read-Field $line code; $money = Read-Field $line money; $note = Read-Field $line moneyNote; $next = Read-Field $line next
  $why = ''
  if ($code -ne $want) { $why += " code=$code(want $want);" }
  if (-not (Test-DocCode $code)) { $why += ' code not in DIRECT-REFERENCE.md table;' }
  $dx = Get-DocExit $code $money
  if ($rc -ne $dx) { $why += " exit=$rc(DIRECT-REFERENCE.md says $dx);" }
  if ($money -notin 'none', 'open', 'unclear', 'refund') { $why += " money=$money;" }
  if (-not $note) { $why += ' no moneyNote;' }
  $sv = Test-Line $line; if ($sv) { $why += " schema: $sv;" }
  Add-Result $name $why ('code={0,-20} exit={1} money={2,-7} next={3}' -f $code, $rc, $money, $next)
}
function Fx([string]$name, [string]$want, [hashtable]$envs, [string]$script, [string[]]$a = @()) { $r = Invoke-Fx $envs $script $a; Test-Case $name $want $r.rc $r.last; return $r }
function OkCase([string]$name, [int]$wx, [string]$grep, [hashtable]$envs, [string]$script, [string[]]$a = @()) {
  $r = Invoke-Fx $envs $script $a; $why = ''
  if ($r.rc -ne $wx) { $why += " exit=$($r.rc)(want $wx);" }
  if ($grep -and $r.err -notmatch [regex]::Escape($grep)) { $why += " stderr lacks '$grep';" }
  $sv = Test-Line $r.last; if ($sv) { $why += " schema: $sv;" }
  if ($name -like 'help*' -and (Read-Field $r.last step) -ne 'help') { $why += ' last line is not the help JSON;' }
  Add-Result $name $why ("exit=$($r.rc) last=$("$($r.last)".Substring(0, [Math]::Min(120, "$($r.last)".Length)))")
  return $r
}
# Sj <case> <test {param($j)}> ...: a look-only answer (exit 0) that passes its schema and the test
function Sj([string]$name, [scriptblock]$test, [hashtable]$envs, [string]$script, [string[]]$a = @()) {
  $r = Invoke-Fx $envs $script $a; $why = ''
  if ($r.rc -ne 0) { $why += " exit=$($r.rc)(want 0);" }
  $sv = Test-Line $r.last; if ($sv) { $why += " schema: $sv;" }
  $ok = $false; try { $ok = [bool](& $test ($r.last | ConvertFrom-Json)) } catch { $why += " test threw: $($_.Exception.Message);" }
  if (-not $ok) { $why += " test failed: $test;" }
  Add-Result $name $why ("exit=$($r.rc) last=$("$($r.last)".Substring(0, [Math]::Min(120, "$($r.last)".Length)))")
}
# Pv <case> <test {param($j)}> ...: a preview (exit 2) that passes preview.json and the test on payees, fee, rent
function Pv([string]$name, [scriptblock]$test, [hashtable]$envs, [string]$script, [string[]]$a = @()) {
  $r = Invoke-Fx $envs $script $a; $why = ''
  if ($r.rc -ne 2) { $why += " exit=$($r.rc)(want 2);" }
  $sv = Test-Line $r.last; if ($sv) { $why += " schema: $sv;" }
  $ok = $false; try { $ok = [bool](& $test ($r.last | ConvertFrom-Json)) } catch { $why += " test threw: $($_.Exception.Message);" }
  if (-not $ok) { $why += " payees fail: $test;" }
  Add-Result $name $why ("exit=$($r.rc) fee=$(Read-Field $r.last feeLamports) rent=$(Read-Field $r.last rentLamports)")
}
# Cl <case> <want code> <money> <error text>: classify alone (every program-error row)
function Cl([string]$name, [string]$want, [string]$m, [string]$e) {
  $env:FX_E = $e; $env:FX_M = $m
  try {
    $cmd = '$ScriptFile = ''' + (Join-Path $repo 'direct\connect.ps1') + '''; $ScriptArgs = @(); $STEP = ''classify''; . ''' + (Join-Path $repo 'direct\lib.ps1') + '''; Invoke-Classify $env:FX_E $env:FX_M'
    $ErrorActionPreference = 'Continue'
    $o = & $psExe -NoProfile -ExecutionPolicy Bypass -Command $cmd 2>$null | Out-String
    $rc = $LASTEXITCODE
  } finally { Remove-Item Env:\FX_E, Env:\FX_M -ErrorAction Ignore }
  $script:CL_LAST = [string](@($o -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1)
  Test-Case $name $want $rc $script:CL_LAST
}

$E429 = 'error: searching accounts: (*jsonrpc.RPCError)(0x30)({\n Code: (int) 429,\n Message: (string) (len=31) "Connection rate limits exceeded",\n Data: (interface {}) <nil>\n})'
$EREFUSED = 'error: fetching config: rpc call getAccountInfo() on http://127.0.0.1:9: Post "http://127.0.0.1:9": dial tcp 127.0.0.1:9: connectex: No connection could be made because the target machine actively refused it.'
$EPIPE = 'error: calling daemon: open \\.\pipe\ProtectedPrefix\Administrators\sentinel-dvpn\c1: The system cannot find the file specified.'
$nodesNow = @(ConvertFrom-JsonList (Real $REAL_DVPN @('node', 'search', '--service', 'wireguard', '--live')))
# the cheapest live node that lists ONLY wireguard, has a price, and that `node show` still finds on chain
# (search can list a node whose account is gone; connect then ends node-gone and the price cases fail)
$NODE_OK = ''
$cands = @(@($nodesNow) | Where-Object {
    $m = 0L; [void][long]::TryParse("$($_.value.protocols)", [ref]$m)
    ("$($_.value.channel_price_per_gb)" -match '^[1-9][0-9]*$') -and $m -gt 0 -and (($m -band ($m - 1)) -eq 0) } |
  Sort-Object { [long]$_.value.channel_price_per_gb } | Select-Object -First 5)
foreach ($c in $cands) {
  $a = [string]$c.address
  $shown = @(Real $REAL_DVPN @('node', 'show', $a)) -join "`n"
  $sj = $null; try { $sj = $shown | ConvertFrom-Json } catch { Log "node show $a  not JSON, skipped: $($shown.Substring(0, [Math]::Min(200, $shown.Length)))" }
  if ($sj -and "$($sj.value.channel_price_per_gb)" -match '^[1-9][0-9]*$') { $NODE_OK = $a; break }
  Log "node $a  listed live but node show has no priced account; next candidate"
}
if (-not $NODE_OK) { Write-Output '{"ok":false,"step":"faults","error":"no live, priced, wireguard-only node that node show finds"}'; exit 1 }
$none = @{}
Log "faults.ps1 $([DateTime]::UtcNow.ToString('s'))Z on $env:COMPUTERNAME; PowerShell $($PSVersionTable.PSVersion); node $NODE_OK"

# --- usage, help, parse ---
[void](Fx usage-sol usage $none fund-device @('--sol', 'abc'))
[void](Fx usage-cli usage @{ FX_MATCH = 'program params'; FX_ERR = 'error: unknown flag: --bogus' } refund)
foreach ($s in 'refund', 'install', 'connect', 'close-all', 'status', 'selftest') { [void](OkCase "help-$s" 0 '' $none $s @('--help')) }
$hf = & $psExe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'direct\faults.ps1') --help | Select-Object -Last 1
Add-Result help-faults $(if ((Read-Field $hf step) -eq 'help') { '' } else { ' no help JSON' }) 'faults.ps1 --help prints help, runs nothing'
[void](Fx usage-instance usage @{ INSTANCE = 'c1;x' } connect)
[void](Fx unsupported-os unsupported-os @{ FX_OS = '1' } connect)
[void](OkCase help-on-other-os 0 '' @{ FX_OS = '1' } install @('--help'))
[void](Fx usage-protocol usage @{ PROTOCOL = 'pptp' } connect)
[void](Fx protocol-missing protocol-missing @{ KIT_DIR = "$FX\emptykit"; PROTOCOL = 'v2ray' } connect)
# parse-all: every .ps1 parses (PowerShell parser) and is ASCII only (5.1 reads a file without a BOM as cp1252)
$why = ''
foreach ($f in Get-ChildItem -LiteralPath (Join-Path $repo 'direct') -Filter '*.ps1') {
  $tok = $null; $err = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tok, [ref]$err)
  if ($err.Count) { $why += " $($f.Name):parse($($err[0].Message));" }
  if (@([System.IO.File]::ReadAllBytes($f.FullName) | Where-Object { $_ -gt 127 }).Count) { $why += " $($f.Name):non-ASCII;" }
}
Add-Result parse-all $why "$(@(Get-ChildItem -LiteralPath (Join-Path $repo 'direct') -Filter '*.ps1').Count) files: PowerShell parser + ASCII only"
$r = Invoke-Fx @{ INSTANCE = 'fxzz' } fund-request
Test-Case instance-carry no-device $r.rc $r.last
Add-Result instance-carry-next $(if ((Read-Field $r.last next) -match "env:INSTANCE='fxzz'") { '' } else { ' next drops INSTANCE=fxzz' }) (Read-Field $r.last next)
[void](Fx tool-missing tool-missing @{ PATH = "$env:SystemRoot\System32;$env:SystemRoot"; KIT_DIR = "$FX\emptykit" } disconnect)

# --- keys ---
[void](Fx no-key no-wallet @{ USERPROFILE = "$FX\nohome" } fund-request)
$r = Invoke-Fx @{ USERPROFILE = "$FX\nohome" } connect
Add-Result no-key-next $(if ((Read-Field $r.last next) -match 'KEYFILE=.*install\.ps1') { '' } else { ' next is not a KEYFILE install' }) (Read-Field $r.last next)
[void](Fx no-device no-device @{ FX_MATCH = 'key show operator'; FX_ERR = 'error: key "operator" not found' } fund-request)
[void](Fx keyfile-missing keyfile-missing @{ OWNER_KEYFILE = "$FX\none.json" } fund-request)
[void](Fx keyfile-missing-kf keyfile-missing @{ KEYFILE = "$FX\none.json" } connect)
# a copy of the owner key that Users (S-1-5-32-545) can read: the warning, the preview warning, then insecure-key
$open = "$FX\owner-open.json"; Copy-Item -LiteralPath $OWNER_KEY -Destination $open
& icacls.exe $open /grant '*S-1-5-32-545:R' | Out-Null
if (Test-Need key-acl-open funded) { [void](OkCase key-acl-open 0 'readable by' @{ OWNER_KEYFILE = $open; MIN_DVPN = '1'; MIN_OWNER_SOL = '1'; MIN_DEVICE_SOL = '1' } fund-request) }
Pv key-open-warnings { param($j) @($j.warnings).Count -eq 1 -and $j.warnings[0] -match 'icacls' } @{ OWNER_KEYFILE = $open } connect
[void](Fx insecure-key insecure-key @{ OWNER_KEYFILE = $open } connect @('--yes'))
# the key that signs must be the owner of the instance (its config): with another one connect stops before the preview and
# before anything is signed; getting money back still works
$fs = New-Object byte[] 32; [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($fs)
[byte[]]$fp = Get-Ed25519Public $fs
[System.IO.File]::WriteAllText("$FX\k-foreign.json", '[' + ((@($fs) + @($fp)) -join ',') + ']')
$fAddr = ConvertTo-Base58 $fp
$fKey = @{ FX_MATCH = 'key show owner'; FX_OUT = "{`"public_key`":`"$fAddr`"}" }   # the CLI's own key is another one
foreach ($w in @('connect-foreign-key', $fKey), @('connect-owner-keyfile', @{ OWNER_KEYFILE = "$FX\k-foreign.json" })) {
  $r = Fx $w[0] wrong-account $w[1] connect @('--yes')
  $er = [string](Read-Field $r.last error)
  $signed = $r.err -match 'open-grant|approve-delegate|client start|sendTransaction'
  Add-Result "$($w[0])-text" $(if ($er.Contains($fAddr) -and $er -match 'belongs to owner [1-9A-HJ-NP-Za-km-z]{32,44}' -and -not $signed) { '' } else { " signed=$signed $er;" }) 'both addresses named, no signing command ran'
}
Pv connect-owner-same { param($j) $j.needsConfirm -eq $true } @{ OWNER_KEYFILE = $OWNER_KEY } connect
Pv refund-foreign-key { param($j) $j.needsConfirm -eq $true } ($fKey + @{ FX_MATCH2 = 'channel search'; FX_OUT2 = '[{"address":"FaultsChannelA","value":{"status":0,"escrow":5000000,"redeemed":0}}]' }) refund
[void](Fx insecure-key-fund insecure-key @{ OWNER_KEYFILE = $open } fund-device @('--sol', '0.001', '--yes'))

# --- funding ---
[void](Fx unfunded-dvpn not-funded @{ MIN_DVPN = '999000000000' } fund-request)
[void](Fx fundreq-search-429 rpc-busy @{ FX_MATCH = 'node search'; FX_ERR = $E429 } fund-request)
[void](Fx fundreq-balance-down rpc-unavailable @{ FX_MATCH = 'wallet balance'; FX_ERR = 'error: dial tcp: connection refused' } fund-request)
# the minimum is one deposit at the node connect takes, never at a cheaper multi-protocol node connect skips
function Get-FxMinimum([string]$err) { if ($err -match 'minimum ([0-9.]+) tDVPN \(one deposit;') { return [long]([decimal]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) * 1000000) } return -1L }
$plain = @{ NODE = ''; MAX_PRICE = ''; ESCROW = ''; ALLOWANCE = ''; UNITS = ''; MIN_DVPN = ''; WANT_DVPN = '' }   # unset: the defaults
$fxNodes = '[' + ((@(63, 2000), @(1, 50000000), @(1, 50000000), @(1, 60000000) | ForEach-Object { '{"address":"FaultsShimNode","value":{"protocols":' + $_[0] + ',"channel_price_per_gb":' + $_[1] + '}}' }) -join ',') + ']'
$r = Invoke-Fx ($plain + @{ FX_MATCH = 'node search'; FX_OUT = $fxNodes }) fund-request
$m = Get-FxMinimum $r.err
Add-Result fundreq-min-single $(if ($m -eq 50000000) { '' } else { ' want 50000000;' }) "minimum=$m with a 2000 base units multi-protocol node in the list"
# fundreq-min-is-pick: with the same environment, the minimum equals the deposit in connect's preview (live nodes)
function Test-MinIsPick([string]$name, [hashtable]$envs, [bool]$last = $true) {   # $false: no preview from this node, try another
  $e = $plain.Clone(); foreach ($k in $envs.Keys) { $e[$k] = $envs[$k] }
  $m = Get-FxMinimum (Invoke-Fx $e fund-request).err
  $r = Invoke-Fx $e connect; $dep = -2L
  if ($r.err -match 'spend from open channel') { Log ('{0,-22} SKIP: connect reuses an open channel, so its preview has no deposit' -f $name); $script:SKIPN++; return $true }
  $pd = @(); try { $pd = @(($r.last | ConvertFrom-Json).payees | Where-Object { $_.role -eq 'deposit' }) } catch { Log "    ${name}: connect's last line is not JSON: $($_.Exception.Message)" }
  if ($pd.Count) { $dep = [long]$pd[0].baseUnits }
  # a funded run: the real grant has less left than this deposit, so connect names the deposit in its refusal instead
  elseif ($r.last -match '"code":"spending-limit"' -and $r.last -match 'grant allowance \d+ .{1,8} escrow (\d+)') { $dep = [long]$Matches[1] }
  elseif (-not $last) { return $false }
  Add-Result $name $(if ($m -gt 0 -and $m -eq $dep) { '' } else { " they differ (connect code $(Read-Field $r.last code));" }) "minimum=$m, connect preview deposit=$dep"
  return $true
}
[void](Test-MinIsPick fundreq-min-is-pick @{})
[void](Test-MinIsPick fundreq-min-escrow @{ ESCROW = '5000000' })
# NODE + MAX_PRICE: the dearest live nodes, so the price is not the default pick's; the first with a preview counts
$liveJson = Real $REAL_DVPN @('node', 'search', '--service', 'wireguard', '--live'); $liveAt = $liveJson.IndexOf('[')   # Real adds stderr to the text: the list starts at its [
$dear = @($(if ($liveAt -ge 0) { ConvertFrom-JsonList $liveJson.Substring($liveAt) }) | Where-Object { $_ -and "$($_.value.channel_price_per_gb)" -match '^[0-9]+$' } | Sort-Object { [long]$_.value.channel_price_per_gb } -Descending | Select-Object -First 4)
if (-not $dear.Count) { Add-Result fundreq-min-node ' no live node to test with;' '' }
for ($di = 0; $di -lt $dear.Count; $di++) {
  $dp = ([decimal][long]$dear[$di].value.channel_price_per_gb / 1000000).ToString('0.######', [Globalization.CultureInfo]::InvariantCulture)
  if (Test-MinIsPick fundreq-min-node @{ NODE = [string]$dear[$di].address; MAX_PRICE = $dp } ($di -eq $dear.Count - 1)) { Log "    fundreq-min-node ran at $dp tDVPN/GB (node $($di + 1) of $($dear.Count))"; break }
}
# less than one GB but at least the first 100 MB block (fake balances, fake single-protocol nodes at 50 tDVPN/GB:
# block 5 tDVPN): next is a smaller ESCROW, not a wait. Below one block, or with --wait / MIN_DVPN / ESCROW: a wait
$fxOne = '[{"address":"FaultsShimNode","value":{"protocols":1,"channel_price_per_gb":50000000}}]'
function Get-SmallFirst([string]$name, [long]$od, [hashtable]$more, [string[]]$a = @()) {
  $e = $plain.Clone(); foreach ($k in $more.Keys) { $e[$k] = $more[$k] }
  $e.FX_MATCH = 'wallet balance'; $e.FX_OUT = "{`"dvpn_base_units`":$od,`"lamports`":900000000}"; $e.FX_MATCH2 = 'node search'; $e.FX_OUT2 = $fxOne
  return (Fx $name not-funded $e fund-request $a)
}
$r = Get-SmallFirst fundreq-small-first 6000000 @{ NODE = ''; MAX_PRICE = '60' }
$nx = [string](Read-Field $r.last next)
Add-Result fundreq-small-first-next $(if ($nx -match "^\`$env:ESCROW='5000000'; .*fund-request\.ps1`$" -and $nx.Contains("`$env:MAX_PRICE='60'") -and (Read-Field $r.last error) -match 'small first deposit') { '' } else { " next=$nx;" }) $nx
foreach ($w in @('fundreq-below-block', 4000000, @{}), @('fundreq-small-min', 6000000, @{ MIN_DVPN = '50000000' }), @('fundreq-small-escrow', 6000000, @{ ESCROW = '50000000' })) {
  $r = Get-SmallFirst $w[0] $w[1] $w[2]
  $nx = [string](Read-Field $r.last next)
  Add-Result "$($w[0])-next" $(if ($nx -match 'fund-request\.ps1 --wait$' -and $nx -notmatch "ESCROW='5000000'") { '' } else { " next=$nx;" }) $nx
}
# a new install: the device has 0 SOL. The owner can cover its share: small deposit, then fund-device; else wait
foreach ($w in @('fundreq-small-nosol', 900000000, '', "^\`$env:ESCROW='5000000'; .*fund-request\.ps1`$"),
    @('fundreq-small-chain', 900000000, '5000000', "^\`$env:ESCROW='5000000'; .*fund-device\.ps1 --sol 0\.02 --yes.*fund-request\.ps1"),
    @('fundreq-small-poor', 25004999, '', 'fund-request\.ps1 --wait$')) {
  $e = $plain.Clone(); $e.MAX_PRICE = '60'; $e.ESCROW = $w[2]
  $e.FX_SEQ_MATCH = 'node search'; $e.FX_SEQ_FILE = "$FX\nodes.n"; $e.FX_SEQ_OUT1 = $fxOne; $e.FX_SEQ_OUT2 = $fxOne
  $e.FX_MATCH2 = "--owner $DEVICE"; $e.FX_OUT2 = '{"dvpn_base_units":0,"lamports":0}'
  $e.FX_MATCH = 'wallet balance'; $e.FX_OUT = "{`"dvpn_base_units`":6000000,`"lamports`":$($w[1])}"
  $r = Fx $w[0] not-funded $e fund-request
  $nx = [string](Read-Field $r.last next)
  Add-Result "$($w[0])-next" $(if ($nx -match $w[3]) { '' } else { " next=$nx;" }) $nx
}
# the grant cap in deposits: 10 only for the default cap (preview with no grant: 6 tDVPN cap, 5 tDVPN deposits)
Pv cap-room-one { param($j) $j.what.Contains('room for 1 deposit of 5 tDVPN') -and -not $j.what.Contains('10 deposits') } @{ NODE = $NODE_OK; MAX_PRICE = '500'; ESCROW = '5000000'; ALLOWANCE = '6000000'; FX_MATCH = 'grant search'; FX_OUT = '[]'; FX_MATCH2 = 'channel search'; FX_OUT2 = '[]' } connect
Pv cap-room-default { param($j) $j.what.Contains('10 deposits at this price') } @{ NODE = $NODE_OK; MAX_PRICE = '500'; ESCROW = '5000000'; ALLOWANCE = ''; FX_MATCH = 'grant search'; FX_OUT = '[]'; FX_MATCH2 = 'channel search'; FX_OUT2 = '[]' } connect
# fund-device's next and then: the function it calls, with this run's settings (its success path needs a real send)
$env:ESCROW = '5000000'; $env:ALLOWANCE = '6000000'; $env:PROTOCOL = 'v2ray'
try {
  $cmd = '$ScriptFile = ''' + (Join-Path $repo 'direct\fund-device.ps1') + '''; $ScriptArgs = @(); $STEP = ''fund-device''; . ''' + (Join-Path $repo 'direct\lib.ps1') + '''; Get-ConnectNext; Get-ConnectNext ''--yes'''
  $o = @(& $psExe -NoProfile -ExecutionPolicy Bypass -Command $cmd)
} finally { Remove-Item Env:\ESCROW, Env:\ALLOWANCE, Env:\PROTOCOL -ErrorAction Ignore }
$bad = @($o | Where-Object { -not ($_.Contains("`$env:ESCROW='5000000'") -and $_.Contains("`$env:ALLOWANCE='6000000'") -and $_.Contains("`$env:PROTOCOL='v2ray'")) })
$fd = [System.IO.File]::ReadAllText((Join-Path $repo 'direct\fund-device.ps1'))
Add-Result fund-device-carry $(if ($o.Count -eq 2 -and -not $bad.Count -and $o[1].EndsWith('connect.ps1 --yes') -and $fd.Contains('Out-Summary fund-device (Get-ConnectNext) ([ordered]@{ then = (Get-ConnectNext ''--yes'')')) { '' } else { " $($o -join ' | ');" }) 'next and then keep the settings'
[void](Fx fundreq-max-price-bad usage @{ MAX_PRICE = 'abc' } fund-request)

[void](Fx unfunded-sol not-funded $none fund-device @('--sol', '1', '--yes'))
[void](Fx device-sol device-sol @{ FX_START_ERR = 'error: Transaction simulation failed: InvalidAccountForFee' } connect @('--yes'))

# --- daemon ---
if (Test-Need daemon-pipe daemon) { [void](Fx daemon-pipe daemon-unavailable @{ FX_MATCH = 'client sessions'; FX_ERR = $EPIPE } disconnect) }
[void](Fx status-pipe daemon-unavailable @{ FX_MATCH = 'client sessions'; FX_ERR = $EPIPE } status)
& sc.exe stop $SERVICE | Out-Null; try { (Get-Service -Name $SERVICE).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30)) } catch { Log "daemon stop wait: $($_.Exception.Message)" }
[void](Fx status-daemon-down daemon-unavailable $none status)
[void](OkCase daemon-down-disc 0 'no active session' $none disconnect)
[void](OkCase daemon-down-refd 0 '' @{ FX_MATCH = 'search --owner'; FX_OUT = '[]' } refund)
& sc.exe start $SERVICE | Out-Null; for ($i = 0; $i -lt 30 -and (Get-Service -Name $SERVICE).Status -ne 'Running'; $i++) { Start-Sleep -Seconds 1 }

# --- RPC and sends ---
[void](Fx rpc-429-read rpc-busy @{ FX_MATCH = 'program params'; FX_ERR = $E429 } refund)
if (Test-Need rpc-429-start funded) { [void](Fx rpc-429-start rpc-busy @{ FX_START_ERR = $E429 } connect @('--yes')) }
if (Test-Need escrow-below-min funded) { [void](Fx escrow-below-min escrow-below-minimum @{ FX_START_ERR = 'error: opening channel: channel escrow below node minimum' } connect @('--yes')) }
$rt = Join-Path $env:LOCALAPPDATA "sentinel-direct\routes-$INSTANCE"
Add-Result escrow-min-routes $(if (Test-Path -LiteralPath $rt) { " $rt still lists routes" } else { '' }) 'routes file after the failed start'
[void](Fx rpc-refused rpc-unavailable @{ FX_MATCH = 'program params'; FX_ERR = $EREFUSED } refund)
[void](Fx rpc-bogus-url rpc-unavailable @{ RPC_URL = 'http://127.0.0.1:9' } fund-device @('--sol', '0.001'))
if (Test-Need rpc-429-send funded) { [void](Fx rpc-429-send rpc-busy @{ FX_CURL_SEND = '{"error":{"code":429,"message":"Too Many Requests"}}' } fund-device @('--sol', '0.001', '--yes')) }
if (Test-Need send-refused funded) { [void](Fx send-refused unknown @{ FX_CURL_SEND = '{"error":{"code":-32002,"message":"Transaction simulation failed"}}' } fund-device @('--sol', '0.001', '--yes')) }
if (Test-Need tx-mismatch funded) { [void](Fx tx-mismatch tx-mismatch @{ FX_TAMPER = '1' } fund-device @('--sol', '0.001', '--yes')) }
if (Test-Need send-unconfirmed funded) { [void](Fx send-unconfirmed unknown @{ FX_CURL_SEND = '{"result":"FaultsShimSignature1111111111111111111111111"}'; FX_CURL_STATUS = '{"result":{"value":[null]}}' } fund-device @('--sol', '0.001', '--yes')) }
# a lost answer to sendTransaction is not a refusal: the transaction may have landed, so never "money none, rerun"
function Sent([string]$name, [string]$wantMoney, [string]$text, [hashtable]$envs) {   # a fund-device send that ends unknown
  if (-not (Test-Need $name funded)) { return }
  $r = Fx $name unknown $envs fund-device @('--sol', '0.001', '--yes')
  $why = ''; $nx = Read-Field $r.last next
  if ((Read-Field $r.last money) -ne $wantMoney) { $why += " money is not $wantMoney;" }
  if (-not (Read-Field $r.last error).Contains($text)) { $why += " error lacks '$text';" }
  if (-not $nx -or $nx -match 'fund-device') { $why += ' next is a resend;' }
  Add-Result "$name-money" $why "money=$wantMoney, next is not a resend"
}
$noStatus = '{"result":{"value":[null]}}'
Sent send-empty-reply unclear 'not known whether it landed' @{ FX_CURL_SEND_LOST = '1'; FX_CURL_STATUS = $noStatus }
Sent send-html-reply unclear 'not known whether it landed' @{ FX_CURL_SEND = '<html><body>502 Bad Gateway</body></html>'; FX_CURL_STATUS = '<html>502</html>' }
Sent send-failed-chain none 'landed but failed on chain' @{ FX_CURL_SEND_LOST = '1'; FX_CURL_STATUS = '{"result":{"value":[{"confirmationStatus":"confirmed","err":{"InstructionError":[0,{"Custom":1}]}}]}}' }
Sent send-32603-unknown unclear 'not known whether it landed' @{ FX_CURL_SEND = '{"error":{"code":-32603,"message":"Internal error at slot 4290"}}'; FX_CURL_STATUS = $noStatus }
if (Test-Need send-lost-landed funded) { [void](OkCase send-lost-landed 0 'it may have landed' @{ FX_CURL_SEND_LOST = '1'; FX_CURL_STATUS = '{"result":{"value":[{"confirmationStatus":"confirmed","err":null}]}}' } fund-device @('--sol', '0.001', '--yes')) }
# a gateway's internal error after it passed the transaction on: not a refusal either
if (Test-Need send-32603-landed funded) { [void](OkCase send-32603-landed 0 'it may have landed' @{ FX_CURL_SEND = '{"error":{"code":-32603,"message":"Internal error"}}'; FX_CURL_STATUS = '{"result":{"value":[{"confirmationStatus":"confirmed","err":null}]}}' } fund-device @('--sol', '0.001', '--yes')) }
# W30 offline: the message soltx.ps1 built passes its own check and fails one amount or recipient off (sol and token)
$kp = New-Object byte[] 32; [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($kp)
$W30S = ConvertTo-Base58 (Get-Ed25519Public $kp); $BH = '11111111111111111111111111111111'
$T22 = 'TokenzQdBNbLqP5VEhdkAS6EPFLC1PHnBqCXEpPxuEb'; $MNT = 'Hen2LVP6KooGaXEvdSyCHWghsEY4gLLn7wix8z6zHFSa'
function W30([string]$name, [string]$kind, [string[]]$build, [string[]]$other) {
  $m = New-SolMessage $W30S $BH (Get-SolIxs $W30S $kind $build)
  $own = (Test-SolMessage $m $W30S $kind $build).ok; $bad = Test-SolMessage $m $W30S $kind $other
  Add-Result $name $(if ($own -and -not $bad.ok) { '' } else { " own=$own other=$($bad.ok)" }) $bad.text.Substring(0, [Math]::Min(110, $bad.text.Length))
}
W30 w30-sol-amount sol @($HOLDER, '1000000') @($HOLDER, '1000001')
W30 w30-sol-to sol @($HOLDER, '1000000') @($NO_TA, '1000000')
W30 w30-token-amount token @($NO_TA, $MNT, $HOLDER, '5000', '6', $T22, $HOLDER) @($NO_TA, $MNT, $HOLDER, '5001', '6', $T22, $HOLDER)
W30 w30-token-rent token @($NO_TA, $MNT, $HOLDER, '5000', '6', $T22, $HOLDER) @($NO_TA, $MNT, $HOLDER, '5000', '6', $T22, $NO_TA)
Add-Result ed25519-rfc8032 $(if (Test-Ed25519) { '' } else { ' RFC 8032 test 1 not reproduced' }) "PowerShell $($PSVersionTable.PSVersion) signer"

# --- nodes ---
$BOGUS_NODE = ('1' * 31) + '2'
[void](Fx node-bogus node-gone @{ NODE = $BOGUS_NODE } connect)
[void](Fx node-offline node-offline @{ NODE = $NODE_OK; FX_MATCH = 'node show'; FX_OUT = '{"value":{"uri":"https://faults.invalid:20000","channel_price_per_gb":2000}}' } connect)
[void](Fx no-nodes no-nodes @{ FX_MATCH = 'node search --service wireguard'; FX_OUT = '[]' } connect)
[void](Fx price-cap-auto price-cap @{ MAX_PRICE = '0.001' } connect)
[void](Fx price-cap-node price-cap @{ MAX_PRICE = '0.001'; NODE = $NODE_OK } connect)
[void](Fx usage-max-price usage @{ MAX_PRICE = 'abc' } connect)
[void](Fx usage-unknown-flag usage $none connect @('--bogus'))
[void](Fx usage-stray-arg usage $none refund @('yes'))
[void](Fx usage-bare-sol usage $none fund-device @('--sol'))
[void](Fx usage-selftest-flag usage $none selftest @('--bogus'))
[void](Fx usage-selftest-hold usage @{ HOLD = 'abc' } selftest)
[void](Fx usage-sol-empty usage $none fund-device @('--sol='))
if (Test-Need sol-equals-form funded) { [void](OkCase sol-equals-form 2 '' $none fund-device @('--sol=0.001')) }
[void](Fx usage-escrow usage @{ ESCROW = 'abc' } connect)
[void](Fx usage-escrow-zero usage @{ ESCROW = '0' } connect)
[void](Fx escrow-too-small escrow-too-small @{ ESCROW = '1'; NODE = $NODE_OK } connect)
[void](Fx usage-node usage @{ NODE = 'not-a-node' } connect)
[void](Fx usage-units usage @{ UNITS = '1.5' } connect)
[void](Fx close-all-no-to usage $none close-all)
[void](Fx close-all-bad-to usage $none close-all @('--to', 'nope'))
[void](OkCase close-all-dry 2 '' $none close-all @('--to', $HOLDER))
if (Test-Need close-all-no-ta funded) { [void](Fx close-all-no-ta no-token-account $none close-all @('--to', $NO_TA)) }
[void](Fx close-all-sysvar usage $none close-all @('--to', 'SysvarC1ock11111111111111111111111111111111'))
[void](Fx close-all-program usage $none close-all @('--to', 'J52dyXW3a6mkatvrQct3fo6dA9vqUtcsdBt5gGqrTBXs'))
$pda = [string](@(ConvertFrom-JsonList (Real $REAL_DVPN @('channel', 'search', '--owner', $OWNER))) | Select-Object -First 1).address
if ($pda) { [void](Fx close-all-pda usage $none close-all @('--to', $pda)) }
$pdaOk = if ($pda) { -not (Test-OnCurve $pda) } else { $true }
Add-Result oncurve $(if ((Test-OnCurve $W30S) -and $pdaOk) { '' } else { ' a fresh key off the curve, or a channel PDA on it' }) "fresh key on the curve; channel PDA $(if ($pda) { $pda } else { '(none)' }) off it"
[void](OkCase market-preview 2 'market: ' $none connect)
# the auto-pick either opens a new channel (deposit + channel rent) or spends from an open one to that node
# (no deposit, no rent): both are right; which one depends on what the wallet already holds
# rent: stubbed answers to getMinimumBalanceForRentExemption for the sizes the scripts ask (FX_CURL_RENT=fail: no answer)
$RENT_STUB = '201=847175,299=1099525,117=630875'
Pv payees-connect { param($j) if ($j.what -match 'spend from open channel') { @($j.payees).Count -eq 0 -and $j.rentLamports -eq 0 } else { @($j.payees | Where-Object { $_.role -eq 'deposit' -and $_.payer -eq 'owner' -and $_.baseUnits -gt 0 -and $_.comesBack -eq 'unspent-part' }).Count -and @($j.payees | Where-Object { $_.role -eq 'rent' -and $_.payer -eq 'device' -and $_.lamports -eq 1099525 }).Count -and $j.feeLamports -ge 5000 } } @{ FX_CURL_RENT = $RENT_STUB } connect
# the grant landed but the approval did not: connect reads both, and signs the one that is missing.
# 'grant s' answers grant search and grant show alike (one record, with an address and an allowance)
function Dg([string]$name, [scriptblock]$test, [string]$delegate, [string]$amount) {
  Pv $name $test @{ NODE = $NODE_OK; MAX_PRICE = '500'; FX_MATCH = 'grant s'; FX_OUT = '[{"address":"FaultsGrantA","value":{"allowance":900000000000}}]'; FX_MATCH2 = 'channel search'; FX_OUT2 = '[]'
    FX_CURL_TACCTS = "{`"result`":{`"value`":[{`"account`":{`"data`":{`"parsed`":{`"info`":{`"delegate`":$delegate,`"delegatedAmount`":{`"amount`":`"$amount`"}}}}}}]}}" } connect
}
# a grant with 1 tDVPN left, a deposit of 50: the next raises the cap to the deposit, not to 6
$r = Invoke-Fx @{ NODE = $NODE_OK; MAX_PRICE = '500'; ESCROW = '50000000'; ALLOWANCE = ''; UNITS = ''; FX_MATCH = 'grant s'; FX_OUT = '[{"address":"FaultsGrantA","value":{"allowance":1000000}}]'; FX_MATCH2 = 'channel search'; FX_OUT2 = '[]' } connect
Test-Case raise-cap-short spending-limit $r.rc $r.last
$rn = [string](Read-Field $r.last next)
Add-Result raise-cap-covers $(if ($rn -match '--allowance 50000000\b' -and $rn -match '--amount-base-units 50000000\b') { '' } else { " next=$rn;" }) 'the raised cap covers the deposit'
$dgYes = { param($j) $j.what.StartsWith('approve delegate 900000000000 base units') -and $j.feeLamports -eq 10000 }
$pdel = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $repo 'direct\lib.ps1')), "PROGRAM_DELEGATE \} else \{ '([1-9A-HJ-NP-Za-km-z]{32,44})' \}").Groups[1].Value
Dg delegate-missing $dgYes 'null' '0'
Dg delegate-other $dgYes '"FaultsOtherDelegate"' '900000000000'
Dg delegate-used-up $dgYes "`"$pdel`"" '1'
Dg delegate-enough { param($j) -not $j.what.Contains('approve delegate') -and $j.feeLamports -eq 5000 } "`"$pdel`"" '900000000000'
$r = Invoke-Fx @{ FX_MATCH = 'grant search'; FX_OUT = '[]'; FX_MATCH2 = 'grant open-grant'; FX_OUT2 = '{}'; FX_APPROVE_ERR = 'error: something nobody has seen' } connect @('--yes')
Test-Case approve-fails unknown $r.rc $r.last
Add-Result approve-fails-note $(if ((Read-Field $r.last money) -ceq 'none' -and (Read-Field $r.last moneyNote) -match 'This run opened the grant') { '' } else { " $($r.last);" }) 'the note says the grant was paid for'
# an open channel of another device key is not usable here: a new deposit, and the preview names the other one
$FX_OTHER = '{"address":"FaultsOtherChan","value":{"status":0,"escrow":5000000,"redeemed":0,"voucher_signer":"FaultsOldDevice"}}'
$FX_MINE = '{"address":"FaultsMyChan","value":{"status":0,"escrow":5000000,"redeemed":0,"voucher_signer":"' + $DEVICE + '"}}'
Pv channel-other-device { param($j) $j.what -notmatch 'spend from open channel' -and $j.what.Contains('FaultsOtherChan belongs to another device key') -and @($j.payees | Where-Object { $_.role -eq 'deposit' -and $_.baseUnits -gt 0 }).Count -eq 1 } @{ FX_MATCH = 'channel search'; FX_OUT = "[$FX_OTHER]" } connect
Pv channel-own-picked { param($j) $j.what.Contains('spend from open channel FaultsMyChan') -and @($j.payees | Where-Object { $_.role -eq 'deposit' }).Count -eq 0 } @{ FX_MATCH = 'channel search'; FX_OUT = "[$FX_OTHER,$FX_MINE]" } connect
Pv grant-cap-default { param($j) $e = (@($j.payees | Where-Object { $_.role -eq 'deposit' }) | Select-Object -First 1).baseUnits; $(if ($null -eq $e) { $j.what -match 'open grant cap [0-9]+ \+ delegate [0-9]+ base units' } else { $j.what.Contains("open grant cap $($e * 10) + delegate $($e * 10) base units") }) -and @($j.payees | Where-Object { $_.lamports -eq 847175 }).Count } @{ FX_MATCH = 'grant search'; FX_OUT = '[]'; FX_CURL_RENT = $RENT_STUB } connect
if (Test-Need payees-fund-dev funded) { Pv payees-fund-dev { param($j) @($j.payees).Count -eq 1 -and $j.payees[0].role -eq 'transfer' -and $j.payees[0].payer -eq 'owner' -and $j.payees[0].lamports -eq 1000000 -and $j.feeLamports -eq 5000 -and $j.rentLamports -eq 0 } $none fund-device @('--sol', '0.001') }
$CH_OPEN = '2' + ('1' * 42); $CH_DUE = '3' + ('1' * 42)
$FX_REFUND_CH = "[{`"address`":`"$CH_OPEN`",`"value`":{`"status`":0,`"escrow`":2000,`"redeemed`":0,`"close_started_at`":0}},{`"address`":`"$CH_DUE`",`"value`":{`"status`":1,`"escrow`":1000000,`"redeemed`":12,`"close_started_at`":1}}]"
Pv payees-refund { param($j) @($j.payees | Where-Object { $_.role -eq 'refund' -and $_.payer -eq 'program' -and $_.baseUnits -eq 999988 }).Count -and @($j.payees | Where-Object { $_.lamports -eq 1099525 }).Count -and $j.feeLamports -ge 15000 -and $j.rentLamports -eq 0 } @{ FX_MATCH = 'channel search'; FX_OUT = $FX_REFUND_CH; FX_CURL_RENT = $RENT_STUB; FX_CURL_BAL = '0' } refund
# --revoke closes every grant of the owner, a replaced device's too, and names each one (no channels here, so nothing waits)
Pv revoke-all-grants { param($j) $j.what.Contains('close grant FaultsGrantA (another device: FaultsOldDevice') -and $j.what.Contains('close grant FaultsGrantB') -and @($j.payees | Where-Object { $_.role -eq 'refund' -and $_.lamports -eq 2 * 847175 }).Count -and $j.feeLamports -ge 15000 } @{
  FX_MATCH = 'grant search'; FX_OUT = '[{"address":"FaultsGrantA","value":{"grantee":"FaultsOldDevice"}},{"address":"FaultsGrantB","value":{"grantee":"FaultsDevice"}}]'; FX_MATCH2 = 'channel search'; FX_OUT2 = '[]'; FX_CURL_RENT = $RENT_STUB; FX_CURL_BAL = '0' } refund @('--revoke')
# the real CLI takes --granter alone (no --grantee) and answers JSON: refund --revoke depends on it
$gAll = Real $REAL_DVPN @('grant', 'search', '--granter', $OWNER); $gWhy = ''; $gN = 0
if (-not "$gAll".Trim()) { $gWhy = ' no answer;' } else { try { $gN = @(ConvertFrom-JsonList $gAll | Where-Object { $_ }).Count } catch { $gWhy = " not JSON: $($_.Exception.Message);" } }
Add-Result grant-search-all $gWhy "grants of this owner: $gN"
Pv rent-read { param($j) $j.rentSource.StartsWith('read from the network now: grant 847175, channel 1099525, user account 630875 lamports') -and @($j.payees | Where-Object { $_.role -eq 'rent' -and $_.lamports -eq 847175 }).Count } @{ FX_MATCH = 'grant search'; FX_OUT = '[]'; FX_CURL_RENT = $RENT_STUB } connect
Pv rent-fallback { param($j) $j.rentSource.StartsWith('measured on devnet 2026-11-20 (the network did not answer): grant 1671320, channel 2169160, user account 1244600 lamports') -and @($j.payees | Where-Object { $_.role -eq 'rent' -and $_.lamports -eq 1671320 }).Count } @{ FX_MATCH = 'grant search'; FX_OUT = '[]'; FX_CURL_RENT = 'fail' } connect
Pv rent-user-back { param($j) @($j.payees | Where-Object { $_.role -eq 'rent' -and $_.to -like 'new user account*' -and $_.lamports -eq 630875 -and $_.comesBack -eq 'yes' -and $_.payer -eq 'device' }).Count -eq 1 } @{ FX_MATCH = 'user search'; FX_OUT = '[]'; FX_MATCH2 = 'channel search'; FX_OUT2 = '[]'; FX_CURL_RENT = $RENT_STUB } connect
# a preview that opens nothing asks the network too: it must not say "did not answer" without asking
Pv rent-read-transfer { param($j) $j.rentSource.StartsWith('read from the network now: grant 847175') -and $j.rentLamports -eq 0 } @{ FX_CURL_RENT = $RENT_STUB; FX_CURL_BAL = '900000000' } fund-device @('--sol', '0.001')
$FX_DUE_ONLY = "[{`"address`":`"$CH_DUE`",`"value`":{`"status`":1,`"escrow`":1000000,`"redeemed`":12,`"close_started_at`":1}}]"
# refund: an old channel holds the old rent; the preview gives what it really holds (getBalance), not today's amount
Pv refund-held-rent { param($j) @($j.payees | Where-Object { $_.role -eq 'refund' -and $_.to -eq $DEVICE -and $_.lamports -eq 2169160 }).Count -ge 1 -and $j.rentSource.Contains('refunds: the lamports each closing account holds now, else the amount above') } @{ FX_MATCH = 'channel search'; FX_OUT = $FX_DUE_ONLY; FX_CURL_RENT = $RENT_STUB; FX_CURL_BAL = '2169160' } refund
# refund: the last withdraw (no channel left open or waiting) closes the user account; its rent goes to the device
Pv refund-user-rent { param($j) $j.what.Contains('withdraw user balance') -and @($j.payees | Where-Object { $_.role -eq 'refund' -and $_.to -eq $DEVICE -and $_.lamports -eq 630875 -and $_.comesBack -eq 'yes' }).Count -eq 1 } @{ FX_MATCH = 'channel search'; FX_OUT = $FX_DUE_ONLY; FX_MATCH2 = 'user search'; FX_OUT2 = '[{"address":"FaultsUserAcct","value":{"balance":5}}]'; FX_CURL_RENT = $RENT_STUB; FX_CURL_BAL = '0' } refund
if (Test-Need payees-close-all funded) { Pv payees-close-all { param($j) @($j.payees | Where-Object { $_.role -eq 'transfer' -and $_.to -eq $HOLDER }).Count -ge 1 -and $j.feeLamports -ge 5000 } $none close-all @('--to', $HOLDER) }
# two tDVPN token accounts on the owner: the preview sends both balances and both rents
$fxTa = '{"pubkey":"FaultsShimTokenAccount%N","account":{"owner":"TokenProgram","lamports":%L,"data":{"parsed":{"info":{"tokenAmount":{"amount":"%A","decimals":6}}}}}}'
$fxTas = '{"result":{"value":[' + $fxTa.Replace('%N', '1').Replace('%L', '2000').Replace('%A', '1000000') + ',' + $fxTa.Replace('%N', '2').Replace('%L', '3000').Replace('%A', '2000000') + ']}}'
if (Test-Need close-all-2-accounts funded) { Pv close-all-2-accounts { param($j) @($j.payees | Where-Object { $_.role -eq 'transfer' -and $_.to -eq $HOLDER -and $_.baseUnits -eq 3000000 -and $_.lamports -eq 5000 }).Count -eq 1 } @{ FX_CURL_TACCTS = $fxTas } close-all @('--to', $HOLDER) }

# --- sessions and tunnel ---
if (Test-Need session-active-refd daemon) {
  $r = Fx session-active-refd session-active @{ FX_MATCH = 'client sessions'; FX_OUT = '{"sessions":[{"id":"fx-1","status":"active"}]}' } refund
  Add-Result session-active-look $(if ((Read-Field $r.last next) -match 'direct\\status\.ps1$') { '' } else { ' next is not status.ps1' }) (Read-Field $r.last next)
} else { $script:SKIPN++; Log 'session-active-look   SKIP: needs daemon (follows session-active-refd)' }
if (Test-Need status-none daemon) { Sj status-none { param($j) $j.connected -eq $false -and $null -eq $j.next -and $null -eq $j.session -and $null -eq $j.exitIp } @{ FX_MATCH = 'client sessions'; FX_OUT = '{"sessions":[]}' } status }
if (Test-Need status-ended daemon) { Sj status-ended { param($j) $j.connected -eq $false -and $null -eq $j.next } @{ FX_MATCH = 'client sessions'; FX_OUT = '{"sessions":[{"id":"fx-0","status":"ended","node":"N0"}]}' } status }
[void](Fx usage-status-flag usage $none status @('--yes'))
if (Test-Need tunnel-failed funded) { [void](Fx tunnel-failed tunnel-failed @{ FX_START_OUT = '{"session":{"id":"fx-s","channel":"FaultsShimChannel"}}' } connect @('--yes')) }
# --- did traffic really move into the tunnel? a changed public IP alone is no proof ---
# connect --yes end to end on fakes (no funds, daemon, route or public IP of this box): a fake grant, node and open
# channel, so nothing is signed; session.ps1 stands in for the daemon check, the host routes and Find-NetRoute
[System.IO.File]::WriteAllText("$FX\bin\session.ps1", @'
# aliases win over the functions lib.ps1 defines and over module commands
function global:Get-FxRunning { return $true }
function global:Get-FxNothing { }
function global:Get-FxGateway { return [pscustomobject]@{ ifIndex = 7; NextHop = '192.0.2.1' } }
function global:Get-FxRoute {   # FX_ROUTE_SEQ "normal,tunnel,...": one per read, the first is the read before the start
  $n = 0; if (Test-Path -LiteralPath $env:FX_ROUTE_FILE) { $n = [int][System.IO.File]::ReadAllText($env:FX_ROUTE_FILE) }
  [System.IO.File]::WriteAllText($env:FX_ROUTE_FILE, "$($n + 1)")
  $q = $env:FX_ROUTE_SEQ.Split(','); $w = $q[[Math]::Min($n, $q.Count - 1)]
  if ($w -eq 'fail') { throw 'faults: no route answer' }
  $i = @{ normal = @(7, 'FxEthernet'); vpn = @(8, 'FxOtherVpn'); tunnel = @(9, 'dvpn-fx') }[$w]
  [pscustomobject]@{ InterfaceIndex = $i[0]; InterfaceAlias = $i[1]; IPAddress = '192.0.2.10' }
  [pscustomobject]@{ InterfaceIndex = $i[0]; InterfaceAlias = $i[1]; NextHop = '0.0.0.0' }
}
Set-Alias -Scope Global Test-DaemonRunning Get-FxRunning
if ($env:FX_MATCH -ne 'client sessions') { Set-Alias -Scope Global Get-ActiveSession Get-FxNothing }
Set-Alias -Scope Global Get-DefaultRoute Get-FxGateway
Set-Alias -Scope Global Add-HostRoute Get-FxNothing
Set-Alias -Scope Global Find-NetRoute Get-FxRoute
$rest = @($args | Select-Object -Skip 1)   # an array: splatting one string would pass its characters
& (Join-Path (Get-Location).Path $args[0]) @rest
exit $LASTEXITCODE
'@)
$FX_BEFORE = '203.0.113.10'; $FX_NODEIP = '198.51.100.7'
# Ex <case> <public IPs read> <routes read> <test on the last line> [more env]
function Ex([string]$name, [string]$ips, [string]$routes, [int]$wx, [scriptblock]$test, [hashtable]$more = @{}) {
  foreach ($f in 'ip.n', 'route.n', 'grant.n') { if (Test-Path -LiteralPath "$FX\$f") { Remove-Item -LiteralPath "$FX\$f" -Force } }
  $e = $plain.Clone()
  $e.NODE = $NO_TA; $e.MAX_PRICE = '60'; $e.PROTOCOL = 'wireguard'   # an address shape the schema takes
  $e.FX_SEQ_MATCH = 'grant s'; $e.FX_SEQ_FILE = "$FX\grant.n"   # grant search, then grant show
  $e.FX_SEQ_OUT1 = '[{"address":"FaultsGrant1","value":{}}]'; $e.FX_SEQ_OUT2 = '{"address":"FaultsGrant1","value":{"allowance":50000000}}'
  $e.FX_MATCH2 = 'node show'; $e.FX_OUT2 = "{`"address`":`"$NO_TA`",`"value`":{`"protocols`":1,`"channel_price_per_gb`":50000000,`"uri`":`"https://${FX_NODEIP}:8447`"}}"
  $e.FX_MATCH = 'channel search'; $e.FX_OUT = "[$($FX_MINE.Replace('FaultsMyChan', $NO_TA))]"
  $e.FX_START_OUT = "{`"session`":{`"id`":`"fx-s`",`"channel`":`"$NO_TA`",`"service`":`"wireguard`"}}"
  $e.FX_IPIFY_SEQ = $ips; $e.FX_IPIFY_FILE = "$FX\ip.n"; $e.FX_ROUTE_SEQ = $routes; $e.FX_ROUTE_FILE = "$FX\route.n"
  foreach ($k in $more.Keys) { $e[$k] = $more[$k] }
  $r = Invoke-Fx $e connect @('--yes'); $why = ''
  if (Test-Path -LiteralPath $rt) { Remove-Item -LiteralPath $rt -Force }   # the stand-in added no route
  if ($r.rc -ne $wx) { $why += " exit=$($r.rc)(want $wx);" }
  $sv = Test-Line $r.last; if ($sv) { $why += " schema: $sv;" }
  $j = $null; $ok = $false; try { $j = $r.last | ConvertFrom-Json; $ok = [bool](& $test $j) } catch { $why += " test threw: $($_.Exception.Message);" }
  if (-not $ok) { $why += " last line: $($r.last);" }
  Add-Result $name $why ("exit=$($r.rc) code=$($j.code) money=$($j.money) exitIp=$($j.exitIp) note=$($j.note)$($j.error)")
}
$isFail = { param($j) $j.code -eq 'tunnel-failed' -and $j.money -eq 'open' }
Ex rotate-no-tunnel "$FX_BEFORE,203.0.113.11" 'normal' 1 { param($j) (& $isFail $j) -and $j.error -ceq 'exit IP changed from 203.0.113.10 to 203.0.113.11, but traffic still leaves by the normal interface FxEthernet; it is not going through the node (wireguard)' }
Ex rotate-route-unread "$FX_BEFORE,203.0.113.11" 'normal,fail' 1 { param($j) (& $isFail $j) -and $j.error -ceq 'exit IP changed from 203.0.113.10 to 203.0.113.11, but the route to 1.1.1.1 cannot be read; it is not proven that traffic goes through the node (wireguard)' }
Ex rotate-other-vpn "$FX_BEFORE,203.0.113.11" 'vpn' 1 { param($j) (& $isFail $j) -and $j.error.Contains('the normal interface FxOtherVpn;') }
Ex exit-same-ip $FX_BEFORE 'normal,tunnel' 1 { param($j) (& $isFail $j) -and $j.error.StartsWith('exit IP is 203.0.113.10 (before: 203.0.113.10)') }
# the node's own address is proof by itself: ok even when the route cannot be read
Ex exit-node-ip "$FX_BEFORE,$FX_NODEIP" 'normal,fail' 0 { param($j) $j.ok -and $j.systemWide -is [bool] -and -not $j.systemWide -and $j.exitIp -eq $FX_NODEIP -and $j.nodeIp -eq $FX_NODEIP -and $null -eq $j.note }
Ex exit-node-wide "$FX_BEFORE,$FX_NODEIP" 'normal,tunnel' 0 { param($j) $j.ok -and $j.systemWide -eq $true -and $null -eq $j.note }
Ex exit-other-tunnel "$FX_BEFORE,198.51.100.99" 'normal,tunnel' 0 { param($j) $j.ok -and $j.systemWide -eq $true -and $j.exitIp -eq '198.51.100.99' -and $j.note -ceq "exit IP 198.51.100.99 is not the node's listed address 198.51.100.7; traffic leaves by interface dvpn-fx" }
# the IP rotates first, the tunnel comes up a read later
Ex exit-late-tunnel "$FX_BEFORE,203.0.113.11,$FX_NODEIP" 'normal' 0 { param($j) $j.ok -and $j.exitIp -eq $FX_NODEIP -and $null -eq $j.note }
Ex exit-late-route "$FX_BEFORE,203.0.113.11,198.51.100.99" 'normal,normal,tunnel' 0 { param($j) $j.ok -and $j.exitIp -eq '198.51.100.99' -and $j.note }
# V2Ray, Xray: the read through the SOCKS port proves the session; systemWide says whether the route moved too. Windows
# does move it (whole-device mode is the daemon's default here), a proxy-only session does not
$fxV2 = @{ PROTOCOL = 'v2ray'; FX_START_OUT = "{`"session`":{`"id`":`"fx-s`",`"channel`":`"$NO_TA`",`"service`":`"v2ray`",`"proxy_endpoint`":`"127.0.0.1:1080`"}}" }
Ex exit-proxy-wide "$FX_BEFORE,198.51.100.99" 'normal,tunnel' 0 { param($j) $j.ok -and $j.systemWide -eq $true -and $j.protocol -eq 'v2ray' -and $j.proxy -eq '127.0.0.1:1080' -and $null -eq $j.note } $fxV2
Ex exit-proxy-only "$FX_BEFORE,198.51.100.99" 'normal' 0 { param($j) $j.ok -and $j.systemWide -is [bool] -and -not $j.systemWide -and $j.proxy -eq '127.0.0.1:1080' } $fxV2
# a session the daemon calls active: connect (alreadyConnected) and status say connected only with the same proof
$fxAct = @{ FX_MATCH = 'client sessions'; FX_OUT = "{`"sessions`":[{`"id`":`"fx-0`",`"status`":`"ended`"},{`"id`":`"fx-1`",`"status`":`"active`",`"node`":`"$NO_TA`",`"service`":`"wireguard`",`"channel`":`"$NO_TA`"}]}"; FX_IPIFY = '203.0.113.9' }
function Act([string]$name, [string]$script, [string]$route, [string]$nodeIp, [int]$wx, [scriptblock]$test, [hashtable]$more = @{}) {
  if (Test-Path -LiteralPath "$FX\route.n") { Remove-Item -LiteralPath "$FX\route.n" -Force }
  $e = $plain.Clone(); foreach ($k in $fxAct.Keys) { $e[$k] = $fxAct[$k] }
  $e.FX_ROUTE_SEQ = $route; $e.FX_ROUTE_FILE = "$FX\route.n"; foreach ($k in $more.Keys) { $e[$k] = $more[$k] }
  if ($nodeIp) { [void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $rt)); [System.IO.File]::WriteAllLines($rt, [string[]]@($nodeIp)) }
  $r = Invoke-Fx $e $script; $why = ''
  if (Test-Path -LiteralPath $rt) { Remove-Item -LiteralPath $rt -Force }
  if ($r.rc -ne $wx) { $why += " exit=$($r.rc)(want $wx);" }
  $sv = Test-Line $r.last; if ($sv) { $why += " schema: $sv;" }
  $ok = $false; try { $ok = [bool](& $test ($r.last | ConvertFrom-Json)) } catch { $why += " test threw: $($_.Exception.Message);" }
  if (-not $ok) { $why += " last line: $($r.last);" }
  Add-Result $name $why "exit=$($r.rc) exitIp=$(Read-Field $r.last exitIp) $(Read-Field $r.last error)"
}
$isOpen = { param($j) $j.code -eq 'tunnel-failed' -and $j.money -eq 'open' -and $j.moneyNote.StartsWith('A deposit is open for session fx-1. If this run started it:') -and $j.next -match 'disconnect\.ps1  # only if this run started the session$' }
$stillOut = 'session fx-1 is active (public IP 203.0.113.9), but traffic still leaves by the normal interface FxEthernet; it is not going through the node'
Act already-no-tunnel connect normal '' 1 { param($j) (& $isOpen $j) -and $j.error -ceq $stillOut }
Act status-no-tunnel status normal '' 1 { param($j) (& $isOpen $j) -and $j.error -ceq $stillOut }
Act status-route-unread status fail '' 1 { param($j) (& $isOpen $j) -and $j.error.EndsWith('but the route to 1.1.1.1 cannot be read; it is not proven that traffic goes through the node') }
Act already-connected connect tunnel '' 0 { param($j) $j.ok -and $j.alreadyConnected -and $j.systemWide -eq $true -and $j.exitIp -eq '203.0.113.9' }
Act already-node-ip connect normal '203.0.113.9' 0 { param($j) $j.ok -and $j.alreadyConnected -and $j.systemWide -is [bool] -and -not $j.systemWide }
Act status-connected status tunnel '' 0 { param($j) $j.connected -and $j.session -eq 'fx-1' -and $j.node -eq $NO_TA -and $j.protocol -eq 'wireguard' -and $j.channel -eq $NO_TA -and $j.exitIp -eq '203.0.113.9' -and $j.next -match 'disconnect\.ps1  # only if this run started' }
Act status-ip-page status tunnel '' 0 { param($j) $j.connected -and $null -eq $j.exitIp } @{ FX_IPIFY = '<html>"rate limited"</html>' }
Act status-proxy status normal '' 0 { param($j) $j.connected -and $j.exitIp -eq '203.0.113.9' } @{ FX_OUT = '{"sessions":[{"id":"fx-1","status":"active","node":"N1","service":"v2ray","channel":"C1","proxy_endpoint":"127.0.0.1:1080"}]}' }
# the real Find-NetRoute answers in the shape Get-PublicRoute reads
$o = & $psExe -NoProfile -ExecutionPolicy Bypass -Command ('$ScriptFile = ''x''; $ScriptArgs = @(); $STEP = ''connect''; . ''' + (Join-Path $repo 'direct\lib.ps1') + '''; $r = Get-PublicRoute; [string]$r.index + ''|'' + $r.name')
Add-Result route-real $(if ("$o" -match '^[1-9][0-9]*\|\S') { '' } else { " got: $o;" }) "interface $o"
# node-unreachable (connect.sh 69137c0): the node's session API times out after the deposit opened
$EUNREACH = 'error: opening session: Post "https://192.0.2.7:8447/v1/sessions": performing request: context deadline exceeded (Client.Timeout exceeded while awaiting headers)'
$openCh = '[{"address":"FaultsOpenChan1","value":{"status":0,"node":"FaultsNode1","voucher_signer":"' + $DEVICE + '"}}]'
# the node is silent and the only open channel is another device's: that is not this run's deposit, so its fate stays unclear
if (Test-Need node-silent-other-device funded) {
  Remove-Item -LiteralPath "$FX\seq-3" -ErrorAction Ignore
  $r = Invoke-Fx @{ FX_START_ERR = $EUNREACH; FX_SEQ_MATCH = 'channel search'; FX_SEQ_OUT1 = '[]'; FX_SEQ_OUT2 = "[$FX_OTHER]"; FX_SEQ_FILE = "$FX\seq-3" } connect @('--yes')
  Test-Case node-silent-other-device rpc-unavailable $r.rc $r.last
  Add-Result node-silent-other-line $(if ((Read-Field $r.last money) -ceq 'unclear') { '' } else { ' money not unclear;' }) "money=$(Read-Field $r.last money)"
}
if (Test-Need node-unreachable funded) {
  Remove-Item -LiteralPath "$FX\seq-1" -ErrorAction Ignore
  $r = Invoke-Fx @{ FX_START_ERR = $EUNREACH; FX_SEQ_MATCH = 'channel search'; FX_SEQ_OUT1 = '[]'; FX_SEQ_OUT2 = $openCh; FX_SEQ_FILE = "$FX\seq-1" } connect @('--yes')
  Test-Case node-unreachable node-unreachable $r.rc $r.last
  $nu = @(); if ((Read-Field $r.last money) -ne 'open') { $nu += 'money not open' }; if ((Read-Field $r.last next) -notmatch 'refund\.ps1') { $nu += 'next is not refund.ps1' }; if ((Read-Field $r.last error) -notmatch 'FaultsOpenChan1') { $nu += 'error does not name the channel' }
  Add-Result node-unreachable-line $(if ($nu.Count) { ' ' + ($nu -join '; ') } else { '' }) "money=$(Read-Field $r.last money) next=$(Read-Field $r.last next)"
}
if (Test-Need node-silent-no-channel funded) {
  Remove-Item -LiteralPath "$FX\seq-2" -ErrorAction Ignore
  $r = Invoke-Fx @{ FX_START_ERR = $EUNREACH; FX_SEQ_MATCH = 'channel search'; FX_SEQ_OUT1 = '[]'; FX_SEQ_OUT2 = '[]'; FX_SEQ_FILE = "$FX\seq-2" } connect @('--yes')
  $c = Read-Field $r.last code
  Add-Result node-silent-no-channel $(if ($c -eq 'node-unreachable') { ' gave node-unreachable with no open channel' } elseif ((Read-Field $r.last money) -eq 'none' -and $c -ne 'rpc-unavailable') { " money none on a failed start (code $c)" } else { '' }) "code=$c money=$(Read-Field $r.last money)"
}
[void](OkCase tunnel-cleanup 0 '' $none disconnect)
[void](OkCase ipify-page 0 '' @{ FX_IPIFY = '<html><b>"rate limited"</b></html>' } disconnect)
[void](Fx usage-disconnect-flag usage $none disconnect @('--bogus'))

# --- install: every refusal comes before anything is installed ---
# a fake release (served by the curl shim at https://fx.invalid/) and fake unpacked bundles (BUNDLE_DIR)
$rel = "$FX\rel"; $bdl = "$FX\bdl"; [void](New-Item -ItemType Directory -Force -Path $rel, "$bdl\bin")
[System.IO.File]::WriteAllText("$bdl\bin\sentinel-dvpnd.exe", 'planted')
function Get-FxSha([string]$p) { return (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() }
[void](Fx skip-protocols-bad usage @{ SKIP_PROTOCOLS = 'wireguard-ish' } install)
[void](Fx bundle-no-sums usage @{ BUNDLE_DIR = $bdl } install)
[System.IO.File]::WriteAllText("$bdl\SHA256SUMS", ('0' * 64) + "  bin/sentinel-dvpnd.exe`n")
[void](Fx bundle-mismatch checksum-mismatch @{ BUNDLE_DIR = $bdl } install)
[System.IO.File]::WriteAllText("$bdl\SHA256SUMS", (Get-FxSha "$bdl\bin\sentinel-dvpnd.exe") + "  bin/sentinel-dvpnd.exe`n" + ('0' * 64) + "  bin/sentinel-dvpn.exe`n")
[void](Fx bundle-listed-absent checksum-mismatch @{ BUNDLE_DIR = $bdl } install)   # a listed file that is not there is never skipped
[System.IO.File]::WriteAllText("$bdl\SHA256SUMS", (Get-FxSha "$bdl\bin\sentinel-dvpnd.exe") + "  bin/sentinel-dvpnd.exe`n")
[System.IO.File]::WriteAllText("$bdl\bin\extra.dll", 'unlisted')
[void](Fx bundle-unlisted checksum-mismatch @{ BUNDLE_DIR = $bdl } install)   # a file SHA256SUMS does not list was never checked
Remove-Item -LiteralPath "$bdl\bin\extra.dll"
[void](Fx bundle-incomplete install-failed @{ BUNDLE_DIR = $bdl } install)      # all listed and right, but no CLI / v2ray / ...
Compress-Archive -Path "$bdl\*" -DestinationPath "$rel\standalone-windows-amd64.zip" -Force
[System.IO.File]::WriteAllText("$rel\SHA256SUMS", ('1' * 64) + "  standalone-windows-amd64.zip`n")
[void](Fx checksum-bundle checksum-mismatch @{ BUNDLE_URL = 'https://fx.invalid'; FX_REL = $rel } install)
[System.IO.File]::WriteAllText("$rel\SHA256SUMS", ('1' * 64) + "  standalone-linux-amd64.tar.gz`n")
[void](Fx release-lists-none checksum-mismatch @{ BUNDLE_URL = 'https://fx.invalid'; FX_REL = $rel } install)
# BUNDLE_SUMS_SHA256: another hash refuses the downloaded SHA256SUMS; the right hash gets past that check (here to
# "lists no single"), and both errors carry checksum-mismatch, so the error text tells them apart
$r = Fx bundle-pin-mismatch checksum-mismatch @{ BUNDLE_URL = 'https://fx.invalid'; FX_REL = $rel; BUNDLE_SUMS_SHA256 = ('0' * 64) } install
Add-Result bundle-pin-mismatch-text $(if ((Read-Field $r.last error) -match 'not BUNDLE_SUMS_SHA256') { '' } else { ' refused for another reason' }) (Read-Field $r.last error)
$r = Fx bundle-pin-empty checksum-mismatch @{ BUNDLE_URL = 'https://fx.invalid'; FX_REL = $rel; BUNDLE_SUMS_SHA256 = '<empty>' } install
Add-Result bundle-pin-empty-text $(if ((Read-Field $r.last error) -match 'not BUNDLE_SUMS_SHA256=;') { '' } else { ' refused for another reason' }) (Read-Field $r.last error)
$r = Fx bundle-pin-right checksum-mismatch @{ BUNDLE_URL = 'https://fx.invalid'; FX_REL = $rel; BUNDLE_SUMS_SHA256 = (Get-FileHash -Algorithm SHA256 -LiteralPath "$rel\SHA256SUMS").Hash } install
Add-Result bundle-pin-right-text $(if ((Read-Field $r.last error) -match 'lists no single') { '' } else { ' the right hash did not pass' }) (Read-Field $r.last error)
# direct\RELEASE (get.ps1 writes it): a plain rerun uses that release and its pin, never the default release
$rfn = "$FX\RELEASE"; $pin7 = '7'.PadLeft(64, '0')
function Set-ReleaseFile([string]$t) { [System.IO.File]::WriteAllText($rfn, $t) }
Set-ReleaseFile "https://fx.invalid/none`n$pin7`n"
$r = Fx release-file-used download-failed @{ BUNDLE_URL = ''; BUNDLE_DIR = ''; RELEASE_FILE = $rfn; FX_REL = $rel } install
$rn = Read-Field $r.last next
Add-Result release-file-next $(if ($rn.Contains('https://fx.invalid/none') -and $rn.Contains($pin7)) { '' } else { " next=$rn;" }) 'the retry keeps the URL and the pin'
# a first install with the kill switch on that fails half way: the retry must still ask for on
$r = Fx retry-kill-switch download-failed @{ KILL_SWITCH = 'on'; BUNDLE_URL = ''; BUNDLE_DIR = ''; RELEASE_FILE = $rfn; FX_REL = $rel } install
$rn = [string](Read-Field $r.last next)
Add-Result retry-kill-switch-next $(if ($rn.Contains("`$env:KILL_SWITCH='on'; ")) { '' } else { " next=$rn;" }) 'the retry keeps KILL_SWITCH=on'
Set-ReleaseFile "https://fx.invalid`n$pin7`n"
$r = Fx release-file-pin checksum-mismatch @{ BUNDLE_URL = ''; BUNDLE_DIR = ''; RELEASE_FILE = $rfn; FX_REL = $rel } install
[void](Fx release-file-override download-failed @{ BUNDLE_URL = 'https://fx.invalid/none'; BUNDLE_DIR = ''; RELEASE_FILE = $rfn; FX_REL = $rel } install)   # BUNDLE_URL wins over the file
Set-ReleaseFile "https://fx.invalid`n"
[void](Fx release-file-one-line usage @{ BUNDLE_URL = ''; BUNDLE_DIR = ''; RELEASE_FILE = $rfn } install)
Set-ReleaseFile "http://fx.invalid/x; id`n$pin7`n"
[void](Fx release-file-bad-url usage @{ BUNDLE_URL = ''; BUNDLE_DIR = ''; RELEASE_FILE = $rfn } install)
[void](Fx bundle-url-http usage @{ BUNDLE_URL = 'http://fx.invalid' } install)
[void](Fx release-404 download-failed @{ BUNDLE_URL = 'https://fx.invalid/none'; FX_REL = $rel } install)
Copy-Item -LiteralPath $OWNER_KEY -Destination "$FX\k-same.json"
[System.IO.File]::WriteAllText("$FX\k-bad.json", '[1,2]')
$ok64 = New-Object byte[] 32; [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($ok64)
[byte[]]$okPub = Get-Ed25519Public $ok64   # a typed variable: @(Get-Ed25519Public ...) would be ONE element holding a byte[]
[System.IO.File]::WriteAllText("$FX\k-other.json", '[' + ((@($ok64) + @($okPub)) -join ',') + ']')
# a rerun never turns a kill switch off by a typo, and never reuses an instance for another owner (BUNDLE_DIR = nothing
# there: should a check be missing, the run still stops before it installs)
[void](Fx kill-switch-bad usage @{ KILL_SWITCH = 'ON'; BUNDLE_DIR = "$FX\none" } install)
$icfg = Join-Path $env:ProgramData 'sentinel-dvpn\c1\config.toml'
if (Test-Path -LiteralPath $icfg) {
  $ih = (Get-FileHash -Algorithm SHA256 -LiteralPath $icfg).Hash
  $r = Fx instance-owner-differs wrong-account @{ OWNER = $NO_TA; KEYFILE = ''; BUNDLE_DIR = "$FX\none" } install
  $io = [regex]::Match([System.IO.File]::ReadAllText($icfg), '(?m)^owner\s*=\s*.([1-9A-HJ-NP-Za-km-z]{32,44})').Groups[1].Value
  $er = [string](Read-Field $r.last error)
  Add-Result instance-owner-text $(if ($io -and $er.Contains($io) -and $er.Contains($NO_TA) -and (Get-FileHash -Algorithm SHA256 -LiteralPath $icfg).Hash -eq $ih) { '' } else { " $er;" }) 'both addresses named, config unchanged'
} else { Log 'instance-owner-differs  SKIP: no instance c1 here'; $script:SKIPN++ }
[void](Fx keyfile-open key-unsafe @{ KEYFILE = $open } install)
[void](Fx keyfile-not-a-key usage @{ KEYFILE = "$FX\k-bad.json" } install)
[void](Fx keyfile-install-none keyfile-missing @{ KEYFILE = "$FX\k-none.json" } install)
[void](Fx keyfile-owner-differs wrong-account @{ KEYFILE = "$FX\k-same.json"; OWNER = $NO_TA } install)
[void](Fx keyfile-other-key wrong-account @{ KEYFILE = "$FX\k-other.json" } install)
[void](OkCase keyfile-same 3 'already holds' @{ KEYFILE = "$FX\k-same.json"; BUNDLE_DIR = "$FX\none" } install)   # kept, then stops at BUNDLE_DIR (usage): nothing reinstalled

# --- classify: every program / daemon error row ---
Cl cl-spending-limit spending-limit none 'Error Code: AmountExceedsAllowance. Error Number: 6024'
Cl cl-protocol-missing protocol-missing none 'calling daemon: starting wireguard client: binary not found: wg-quick'
Cl cl-protocol-unclear protocol-missing unclear 'calling daemon: rpc error: code = Unknown desc = missing on PATH: [hysteria2]'
Cl cl-broken-pipe rpc-unavailable none 'Post "https://api.devnet.solana.com": write tcp 192.0.2.4:50000->198.51.100.4:443: wsasend: broken pipe: EOF'   # not the daemon pipe
Cl cl-daemon-pipe daemon-unavailable none 'open \\.\pipe\ProtectedPrefix\Administrators\sentinel-dvpn\c1: The system cannot find the file specified.'
Cl cl-device-permission device-permission none 'Error Code: PermissionNotGranted. Error Number: 6046'
Cl cl-service-down service-down none 'Error Code: OperationPaused. Error Number: 6001'
Cl cl-node-gone node-gone none 'Error Code: NodeNotListed. Error Number: 6015'
Cl cl-node-stale node-stale none 'Error Code: NodeNotLive. Error Number: 6016'
Cl cl-price-changed price-changed none 'Error Code: NodePriceChanged. Error Number: 6017'
Cl cl-close-wait close-wait none 'Error Code: GraceNotElapsed. Error Number: 6035'
Cl cl-not-closing not-closing none 'Error Code: ChannelNotClosing. Error Number: 6033'
Cl cl-deposit-unusable deposit-unusable none 'Error Code: ChannelNotOpen. Error Number: 6032'
Cl cl-nothing-withdraw nothing-to-withdraw none 'Error Code: BalanceZero. Error Number: 6023'
Cl cl-insufficient not-funded none 'Transfer: insufficient lamports 100, need 2169160'
Cl cl-session-active session-active none 'calling daemon: a session is already active'
Cl cl-no-session no-session none 'calling daemon: no active session'
Cl cl-wrong-account wrong-account none 'Error Code: ConstraintSeeds. Error Number: 2006'
Cl cl-daemon-unclear daemon-unavailable unclear $EPIPE
Cl cl-429-unclear rpc-busy unclear 'Code: (int) 429, Message: Connection rate limits exceeded'
Cl cl-timeout-none rpc-unavailable none 'context deadline exceeded'
Cl cl-timeout-unclear rpc-unavailable unclear 'context deadline exceeded'
Cl cl-unknown-none unknown none 'something nobody has seen'
Cl cl-unknown-unclear unknown unclear 'something nobody has seen'
# a number inside an amount is not a program error, and a deposit already known is never talked away
# ClM <case> <want code> <money in> <money out> <error text>
function ClM([string]$name, [string]$want, [string]$m, [string]$mOut, [string]$e) {
  Cl $name $want $m $e
  $got = Read-Field $script:CL_LAST money
  Add-Result "$name-money" $(if ($got -ceq $mOut) { '' } else { " money=$got(want $mOut);" }) "money $m -> $got"
}
ClM cl-amount-unclear unknown unclear unclear 'opening session: escrow 16000000 of 20060012 base units, node answered 500'
ClM cl-amount-429 unknown unclear unclear 'opening session: escrow 14290000 base units, node answered 500'
ClM cl-429-in-signature unknown unclear unclear 'transaction 5h429Kq429XyZ outcome unknown'
ClM cl-indeterminate unknown unclear unclear 'indeterminate: transaction 5hKqXyZ sent; last poll: Code: (int) 429'
ClM cl-indeterminate-none unknown none unclear 'transaction 5h429KqXyZ: outcome is indeterminate: context deadline exceeded'
ClM cl-429-json rpc-busy unclear unclear 'rpc answered {"code":429,"message":"slow down"}'
ClM cl-http-401 unknown unclear unclear 'Post "https://rpc.example": 401 Unauthorized'
ClM cl-hex-code device-permission unclear none 'Transaction simulation failed: Error processing Instruction 1: custom program error: 0x1770'
ClM cl-custom-json spending-limit unclear none 'simulate: error {"InstructionError":[1,{"Custom":6024}]}'
ClM cl-custom-go spending-limit unclear none 'Err: map[InstructionError: [(json.Number) (len=1) "1", map[string]interface {}) { "Custom": (json.Number) (len=4) "6024" }]'
ClM cl-go-unauthorized device-permission unclear none 'opening channel: Unauthorized (6000): the signer may not do this'
ClM cl-go-node-stale node-stale unclear none 'opening channel: NodeNotLive (6016): the node has no recent heartbeat'
ClM cl-go-401 unknown unclear unclear 'rpc answered Unauthorized (401): no key'
ClM cl-port-in-parens unknown unclear unclear 'node answered on port (6000): bad request'
ClM cl-voucher-signer deposit-unusable refund refund 'calling daemon: rpc error: code = FailedPrecondition desc = failed precondition: the operator key is not the voucher signer of this channel'
ClM cl-voucher-unclear deposit-unusable unclear none 'calling daemon: rpc error: code = FailedPrecondition desc = failed precondition: the operator key is not the voucher signer of this channel'
ClM cl-keeps-open node-stale open open 'Error Code: NodeNotLive. Error Number: 6016'
ClM cl-keeps-refund session-active refund refund 'calling daemon: a session is already active'
ClM cl-node-text-unclear node-gone unclear unclear 'opening session: node not found'

# --- live: is update-grant --allowance absolute? (the spending-limit next relies on it) ---
$env:PATH = $PATH0
$g = [string](@(ConvertFrom-JsonList (Real $REAL_DVPN @('grant', 'search', '--granter', $OWNER, '--grantee', $DEVICE))) | Select-Object -First 1).address
if ($g -and $env:FX_NO_LIVE_WRITE -eq '1') { Log 'update-grant-absolute  skipped: FX_NO_LIVE_WRITE=1 (it signs two update-grant transactions)' }
elseif ($g) {
  $j1 = ((Real $REAL_DVPN @('grant', 'show', $g)) | ConvertFrom-Json).value; $a0 = [long]$j1.allowance
  [void](Real $REAL_DVPN @('grant', 'update-grant', '--grant', $g, '--allowance', "$($a0 + 1)")); Start-Sleep -Seconds 8
  $b = [long]((Real $REAL_DVPN @('grant', 'show', $g)) | ConvertFrom-Json).value.allowance
  [void](Real $REAL_DVPN @('grant', 'update-grant', '--grant', $g, '--allowance', "$a0")); Start-Sleep -Seconds 8
  $j3 = ((Real $REAL_DVPN @('grant', 'show', $g)) | ConvertFrom-Json).value
  $same = (($j1 | ConvertTo-Json -Compress) -eq ($j3 | ConvertTo-Json -Compress))
  Add-Result update-grant-absolute $(if ($b -eq $a0 + 1 -and $same) { '' } else { ' not absolute, or other grant fields changed' }) "allowance $a0 -> $($a0 + 1) gives $b -> back gives $($j3.allowance)"
} else { Log 'update-grant-absolute  skipped: no grant' }

Log 'not driven (code-read only): a kill mid-connect/mid-refund (Stop-Process runs no finally block; Ctrl+C does and prints interrupted), needs-root (needs a non-admin token), Start-Daemon start/pipe failures (only before a grant exists), a real bundle install (the live proof does it)'
Remove-Item -LiteralPath $FX -Recurse -Force
$ok = ($FAILN -eq 0)   # skips are not failures, and are never counted as passes: the summary names them
$nx = if ($ok) { 'powershell -NoProfile -ExecutionPolicy Bypass -File direct\selftest.ps1' } else { "Select-String -Path $LOG -Pattern 'FAIL'" }
Log (([ordered]@{ ok = $ok; step = 'faults'; pass = $PASS; fail = $FAILN; skip = $SKIPN; log = $LOG; next = $nx }) | ConvertTo-Json -Compress)
if ($ok) { exit 0 } else { exit 1 }

# --- direct/lib.ps1: shared helpers for the Windows direct\ scripts (dot-sourced, not run) ---
#
# The Windows twin of direct/lib.sh. Every script prints each raw command on stderr as "+ <command>" before
# it runs it, so you can copy any step and run it by hand. The LAST stdout line is always one JSON object:
#   success: {"ok":true,"step":"...","next":"...", ...}
#   failure: {"ok":false,"step":"...","code":"...","money":"...","moneyNote":"...","error":"...","next":"..."}
#   preview: {"ok":false,"needsConfirm":true,"step":"...","what":"...","next":"<same command> --yes"}
# Exit codes (the same as Path A and direct/*.sh):
#   0 ok - 1 failed (default) - 2 needs --yes - 3 usage - 4 needs you or your funder - 5 refused for safety
#   6 network / RPC and no deposit can be open
# "next" is ONE PowerShell command line (5.1 and 7): steps are joined with "; " and a step that must only
# run after the one before succeeded is wrapped as "a; if ($?) { b }" (5.1 has no &&).
# Each script, before dot-sourcing this file, sets:
#   $ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = '<step>'
# and then runs its body inside Invoke-Direct { ... }.
# No python3, openssl or jq: JSON is ConvertFrom-Json / ConvertTo-Json, signing is direct\soltx.ps1,
# HTTP is curl.exe (in Windows 10 1803 and later), as in lib.sh so the fault shims work the same.
# ASCII only: Windows PowerShell 5.1 reads a script without a BOM as cp1252.

$ErrorActionPreference = 'Stop'
Set-StrictMode -Off
$script:HERE = $PSScriptRoot
. (Join-Path $HERE 'soltx.ps1')

$script:E_OTHER = 1; $script:E_CONFIRM = 2; $script:E_USAGE = 3; $script:E_OPERATOR = 4; $script:E_SAFETY = 5; $script:E_NETWORK = 6
$script:LineDone = $false     # the last JSON line was printed (success, failure, preview or help)
$script:LastRun = ''          # the last raw command, for the backstop line
$script:MONEY_STATE = 'none'  # what is at risk if the script dies here; connect raises it before client start
$script:ExitExtra = $null     # cleanup a script adds (a scriptblock run on a non-zero end)
$script:Inv = [Globalization.CultureInfo]::InvariantCulture
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) }
catch { [Console]::Error.WriteLine("note: console output encoding left as is ($($_.Exception.Message))") }

# --- settings (env vars, as in the contract) ---
$script:INSTANCE_SET = -not [string]::IsNullOrEmpty($env:INSTANCE)
$script:INSTANCE = if ($INSTANCE_SET) { $env:INSTANCE } else { 'c1' }
$script:NODE_RPC = if ($env:RPC_URL) { $env:RPC_URL } else { 'https://api.devnet.solana.com' }
if ($env:RPC_URL) { $env:SENTINEL_DVPN_RPC_URL = $env:RPC_URL }   # the upstream CLI reads this one
$script:PROTOCOLS = @('wireguard', 'amneziawg', 'openvpn', 'v2ray', 'xray', 'hysteria2')
$script:PROTOCOL = if ($env:PROTOCOL) { $env:PROTOCOL } else { 'wireguard' }
$script:DEVICE_KEY_NAME = 'operator'
$script:SERVICE = 'sentinel-dvpnd$' + $INSTANCE
$script:DAEMON_HOME = Join-Path $env:ProgramData "sentinel-dvpn\$INSTANCE"
$script:DAEMON_LOG = Join-Path $DAEMON_HOME 'daemon.log'
$script:PIPE = "ProtectedPrefix\Administrators\sentinel-dvpn\$INSTANCE"
$script:PF = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
$script:KIT = if ($env:KIT_DIR) { $env:KIT_DIR } else { Join-Path $PF 'Agentic Privacy' }
$script:KIT_BIN = Join-Path $KIT 'bin'
$script:OWNER_KEY_DEFAULT = Join-Path $env:USERPROFILE '.sentinel-dvpn\keys\owner.json'
$script:ROUTES = Join-Path $env:LOCALAPPDATA "sentinel-direct\routes-$INSTANCE"
# the kit's bin folder is on the machine PATH after install, but not yet in a shell opened before it
# always: install.ps1 creates the folder later in the same run, and its own next steps call the tools from it
if (($env:PATH -split ';') -notcontains $KIT_BIN) { $env:PATH = "$env:PATH;$KIT_BIN" }

# --- how to run a script again: "next" lines use the same PowerShell this one runs in ---
$script:PSRUN = if ($PSVersionTable.PSEdition -eq 'Core') { 'pwsh -NoProfile -ExecutionPolicy Bypass -File' } else { 'powershell -NoProfile -ExecutionPolicy Bypass -File' }
function D([string]$name, [string]$rest = '') {   # D connect '--yes' -> "powershell ... -File direct\connect.ps1 --yes"
  $c = "$PSRUN direct\$name.ps1"; if ($rest) { $c = "$c $rest" }; return $c
}
function Q([string]$s) { return "'" + ($s -replace "'", "''") + "'" }   # a PowerShell single-quoted literal
function Unset([string]$var) { return "Remove-Item Env:\$var -ErrorAction Ignore" }
function SetEnv([string]$var, [string]$val) { return ('$env:' + $var + '=' + (Q $val)) }
function Then([string]$a, [string]$b) { return ($a + '; if ($?) { ' + $b + ' }') }   # b only if a succeeded

$script:SCRIPT_NAME = [System.IO.Path]::GetFileNameWithoutExtension($ScriptFile)
$script:CMD_BASE = D $SCRIPT_NAME
$cmdArgs = @($ScriptArgs | ForEach-Object { if ("$_" -match '^[A-Za-z0-9._=/:-]+$') { "$_" } else { Q "$_" } })
$script:CMD = (@($CMD_BASE) + $cmdArgs) -join ' '
# the plan variables a next must carry (a fresh process, a runner step or an MCP call has none of this window's env):
# each one that is set AND valid, so a usage next that unsets a bad one still works
$carry = @()
foreach ($v in 'NODE', 'PROTOCOL', 'MAX_PRICE', 'ESCROW', 'ALLOWANCE', 'UNITS') {
  $x = [Environment]::GetEnvironmentVariable($v)
  if (-not $x) { continue }
  $valid = switch ($v) {
    'NODE' { $x -match '^[1-9A-HJ-NP-Za-km-z]{32,44}$' }
    'PROTOCOL' { $PROTOCOLS -contains $x }
    'MAX_PRICE' { $x -match '^([0-9]+([.][0-9]{1,6})?|[.][0-9]{1,6})$' -and $x -match '[1-9]' }
    default { $x -match '^[1-9][0-9]{0,18}$' }
  }
  if ($valid) { $carry += (SetEnv $v $x) }
}
$script:CARRY_ENV = $carry -join '; '
if ($CARRY_ENV) { $script:CMD = "$CARRY_ENV; $CMD" }

# carry <next>: when you set INSTANCE, a next that runs a direct\ script keeps it
function Get-Carry([string]$n) {
  if (-not $INSTANCE_SET -or -not $n -or $n -notmatch 'direct\\' -or $n -match 'env:INSTANCE') { return $n }
  return (SetEnv INSTANCE $INSTANCE) + '; ' + $n
}
# Get-ConnectNext [--yes]: connect with this run's settings (NODE, PROTOCOL, MAX_PRICE, ESCROW, ALLOWANCE, UNITS, INSTANCE),
# the ones the balances and the deposit were counted for
function Get-ConnectNext([string]$a = '') {
  $n = if ($a) { D connect $a } else { D connect }
  if ($CARRY_ENV) { $n = "$CARRY_ENV; $n" }
  return (Get-Carry $n)
}
# Get-DepositRoom <cap> <deposit>: how a grant cap reads in deposits (10 for the default cap)
function Get-DepositRoom([long]$cap, [long]$dep) {
  if (-not $env:ALLOWANCE) { return '10 deposits at this price' }
  $n = [long][Math]::Floor($cap / [Math]::Max(1L, $dep))
  return "room for $n deposit$(if ($n -ne 1) { 's' }) of $(Format-Tdvpn $dep) tDVPN"
}

# --- output ---
function Write-Note([string]$m) { [Console]::Error.WriteLine($m) }
function Write-Cmd([string]$c) { [Console]::Error.WriteLine("+ $c"); $script:LastRun = $c }
function ConvertTo-JLine($o) { return ($o | ConvertTo-Json -Compress -Depth 12) }
function Out-Line($o) {
  [Console]::Out.WriteLine((ConvertTo-JLine $o)); [Console]::Out.Flush(); $script:LineDone = $true
}
$script:PAID_NOTE = ''   # what this run already signed and paid in SOL: replaces "Nothing was paid." when money is none
function Get-MoneyNote([string]$cls) {
  switch ($cls) {
    'none' { if ($PAID_NOTE) { return $PAID_NOTE }; return 'Nothing was paid.' }
    'open' { return "A deposit may be open: sentinel-dvpn channel search --owner <owner> lists it; $(D refund '--yes') closes it." }
    'unclear' { return 'It is not known whether a deposit was opened: sentinel-dvpn channel search --owner <owner> lists it.' }
    'refund' { return "No new money was spent; the unused part of a deposit is still held: $(D refund '--yes') returns it." }
  }
  return 'Nothing was paid.'
}
# Fail <exit> <code> <message> <next> [money: none|open|unclear|refund] [moneyNote]
function Fail([int]$x, [string]$code, [string]$msg, [string]$next, [string]$money = 'none', [string]$note = '') {
  if (-not $note) { $note = Get-MoneyNote $money }
  Write-Note "error: $msg"
  if ($x -ne 0 -and $ExitExtra) { & $ExitExtra }
  Out-Line ([ordered]@{ ok = $false; step = $STEP; code = $code; money = $money; moneyNote = $note; error = (Get-Squash $msg 900); next = (Get-Carry $next) })
  exit $x
}
# Summary <step> <next> [ordered extra fields]: the success line, exit 0 by the caller
function Out-Summary([string]$step, [string]$next, $extra = $null) {
  $o = [ordered]@{ ok = $true; step = $step; next = (Get-Carry $next) }
  if ($extra) { foreach ($k in $extra.Keys) { $o[$k] = $extra[$k] } }
  Out-Line $o
}
# squash <error text>: the whole error on one line (a multi-line RPC error keeps its "Code: 429")
function Get-Squash([string]$t, [int]$max = 600) {
  $s = ($t -replace '(?m)^error: ', '' -replace '[\r\n\t]+', ' ' -replace ' {2,}', ' ').Trim()
  if ($s.Length -gt $max) { $s = $s.Substring(0, $max) }
  return $s
}

# --- the body runner: the backstop line when a script stops without one ---
function Invoke-Direct([scriptblock]$body) {
  $ok = $false
  try {
    Assert-Start
    & $body
    $ok = $true
  } catch {
    $e = $_
    Write-Note "unexpected error: $($e.Exception.Message) at $($e.InvocationInfo.PositionMessage)"
    if ($ExitExtra) { & $ExitExtra }
    $nx = if ($MONEY_STATE -eq 'none') { "Select-String -Path docs\DIRECT-REFERENCE.md -Pattern 'If something fails' -Context 0,14" } else { D refund }
    if ($SENT_NEXT) { $nx = $SENT_NEXT }   # stopped while a sent transaction was unconfirmed: look before a rerun
    $mn = if ($SENT_NOTE) { $SENT_NOTE } else { Get-MoneyNote $MONEY_STATE }
    Out-Line ([ordered]@{ ok = $false; step = $STEP; code = 'unknown'; money = $MONEY_STATE; moneyNote = $mn
        error = (Get-Squash "stopped at: $(if ($LastRun) { $LastRun } else { 'start' }): $($e.Exception.Message)"); next = (Get-Carry $nx) })
    exit 1
  } finally {
    if (-not $LineDone) {   # Ctrl+C (PowerShell runs finally on a stop): coded interrupted, next = the same command
      # (but a look at the balances when a sent transaction was not confirmed yet)
      $nx = if ($SENT_NEXT) { $SENT_NEXT } else { $CMD }
      $mn = if ($SENT_NOTE) { $SENT_NOTE } else { Get-MoneyNote $MONEY_STATE }
      Out-Line ([ordered]@{ ok = $false; step = $STEP; code = 'interrupted'; money = $MONEY_STATE; moneyNote = $mn
          error = "stopped during: $(if ($LastRun) { $LastRun } else { 'start' })"; next = (Get-Carry $nx) })
    }
  }
}

# --- running programs: separate stdout and stderr, Windows argument quoting, shims on PATH win ---
function ConvertTo-ArgString([string]$a) {
  if ($a -ne '' -and $a -notmatch '[\s"]') { return $a }
  $sb = New-Object System.Text.StringBuilder; [void]$sb.Append('"'); $bs = 0
  foreach ($ch in $a.ToCharArray()) {
    if ($ch -eq '\') { $bs++; continue }
    if ($ch -eq '"') { [void]$sb.Append('\' * (2 * $bs + 1)).Append('"') } else { [void]$sb.Append('\' * $bs).Append($ch) }
    $bs = 0
  }
  [void]$sb.Append('\' * (2 * $bs)).Append('"')
  return $sb.ToString()
}
function Format-Cmd([string]$exe, [string[]]$argv) { return ((@($exe) + @($argv | ForEach-Object { ConvertTo-ArgString $_ })) -join ' ') }
function Resolve-Tool([string]$name) {
  $c = Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  return $null
}
# Invoke-Native <exe> <args>: @{ code; out; err }. Never throws on a non-zero exit.
function Invoke-Native([string]$exe, [string[]]$argv = @()) {
  $path = Resolve-Tool $exe
  if (-not $path) { return @{ code = 9009; out = ''; err = "$exe not found on PATH" } }
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $line = ($argv | ForEach-Object { ConvertTo-ArgString $_ }) -join ' '
  if ($path -match '\.(cmd|bat)$') { $psi.FileName = "$env:SystemRoot\System32\cmd.exe"; $psi.Arguments = '/d /s /c "' + (ConvertTo-ArgString $path) + ' ' + $line + '"' }
  else { $psi.FileName = $path; $psi.Arguments = $line }
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.RedirectStandardInput = $true
  $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8; $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
  $p = [System.Diagnostics.Process]::Start($psi)
  $p.StandardInput.Close()
  $errTask = $p.StandardError.ReadToEndAsync()
  $out = $p.StandardOutput.ReadToEnd()
  $p.WaitForExit()
  return @{ code = $p.ExitCode; out = $out.TrimEnd(); err = $errTask.Result.TrimEnd() }
}
function Write-Err([string]$t) { if ($t) { [Console]::Error.WriteLine($t) } }

# Invoke-Run <exe> <args>: print, run, echo its stderr; returns @{ code; out; err }
function Invoke-Run([string]$exe, [string[]]$argv = @()) {
  Write-Cmd (Format-Cmd $exe $argv)
  $r = Invoke-Native $exe $argv
  Write-Err $r.err
  return $r
}
# Invoke-Step <exit> <code> <next> <money> <exe> <args>: a guarded run; on failure the JSON line names the code,
# the command, its last stderr lines and the next command. Its stdout goes to stderr (a log, not a value).
function Invoke-Step([int]$x, [string]$code, [string]$next, [string]$money, [string]$exe, [string[]]$argv = @()) {
  $r = Invoke-Run $exe $argv
  Write-Err $r.out
  if ($r.code -ne 0) {
    $tail = (@(($r.err + "`n" + $r.out).Trim() -split "`r?`n") | Select-Object -Last 3) -join ' '
    Fail $x $code "$(Format-Cmd $exe $argv) failed (exit $($r.code)): $(Get-Squash $tail)" $next $money
  }
}
# 429 only as a number of its own ("Code: (int) 429", "status 429"), not inside an amount, an address or a signature.
# "indeterminate": the transaction was sent and its fate is not known, so it is never a retry, whatever else it says.
function Test-RpcBusy([string]$t) {
  if ($t -cmatch '[Ii]ndeterminate') { return $false }
  return ($t -cmatch 'Too Many Requests|too many requests|Too many requests|rate limit|(^|[^0-9A-Za-z.])429([^0-9A-Za-z]|$)')
}
# Get-ProgCode <error text>: the program's error number as text, from the forms the RPC and the tools print:
# "Error Number: N", "custom program error: 0xHEX", {"Custom":N} (also as Go prints it: "Custom": (json.Number) (len=4) "N"),
# and the SDK's own "Name (N): message". Else ''.
function Get-ProgCode([string]$t) {
  if ($t -cmatch '(?s).*Error Number: ?([0-9]+)') { return $Matches[1] }
  if ($t -cmatch '(?s).*(?:^|[^A-Za-z])[A-Z][A-Za-z]+ \(([0-9]{4,5})\): ') { return $Matches[1] }   # capital first: not "port (6000): "
  if ($t -cmatch '(?s).*custom program error: ?0x([0-9a-fA-F]{1,8})') { return [string][Convert]::ToInt64($Matches[1], 16) }
  if ($t -cmatch '(?s).*[^A-Za-z]Custom[^A-Za-z0-9]{1,6}(?:\([A-Za-z0-9.]+\) ?)?(?:\(len=[0-9]+\) ?)?"?([0-9]+)') { return $Matches[1] }
  return ''
}
# Invoke-Try <money if it fails in an unknown way> <exe> <args>: stdout on success; a failure is classified.
# A 429 on a call that cannot have paid anything (money none) is retried once after 30 s.
function Invoke-Try([string]$m, [string]$exe, [string[]]$argv = @()) {
  $n = 0
  while ($true) {
    $r = Invoke-Run $exe $argv
    if ($r.code -eq 0) { return $r.out }
    if ($m -eq 'none' -and $n -eq 0 -and (Test-RpcBusy $r.err)) {
      $n = 1; Write-Note 'RPC busy (429): retrying once in 30 s'; Start-Sleep -Seconds 30; continue
    }
    $t = if ($r.err) { $r.err } else { "$(Format-Cmd $exe $argv) failed (exit $($r.code))" }
    Invoke-Classify (Get-Squash $t) $m
  }
}
# Invoke-TryRaw <exe> <args>: run once; @{ ok; out; err } (no classify)
function Invoke-TryRaw([string]$exe, [string[]]$argv = @()) {
  $r = Invoke-Run $exe $argv
  return @{ ok = ($r.code -eq 0); out = $r.out; err = $(if ($r.err) { $r.err } else { "exit $($r.code)" }) }
}
# Read-Json <text> <what>: the parsed object, or a coded failure (never a silent null)
# PS 5.1 ConvertFrom-Json emits a JSON array as ONE object: foreach unrolls it into its elements
function ConvertFrom-JsonList([string]$t) { foreach ($e in ($t | ConvertFrom-Json)) { $e } }
function Read-Json([string]$t, [string]$what, [string]$money = 'none') {
  try { return ($t | ConvertFrom-Json) }
  catch { Fail $E_OTHER unknown "$what answered something that is not JSON: $(Get-Squash $t 200) ($($_.Exception.Message))" $CMD $money }
}

# Get-DelegateLeft <owner>: base units the program may still move out of the owner's token accounts (0: no approval, or it
# is for someone else); $null when it could not be read. A grant alone opens no deposit: this must cover it too.
$script:PROGRAM_DELEGATE = if ($env:PROGRAM_DELEGATE) { $env:PROGRAM_DELEGATE } else { 'Cu5vofxVQgZXRVwfBqApw84ZWy1hjhDmHkznyDr6TRiQ' }   # the program's authority account for PROGRAM_ID
function Get-DelegateLeft([string]$who) {
  foreach ($w in 5, 0) {
    $j = Get-Rpc getTokenAccountsByOwner "[`"$who`",{`"mint`":`"$MINT`"},{`"encoding`":`"jsonParsed`",`"commitment`":`"confirmed`"}]"
    if ($j -and $j.result -and @($j.result.value | Where-Object { $_ }).Count) {
      $max = 0L
      foreach ($v in $j.result.value) {
        $i = $v.account.data.parsed.info
        if ([string]$i.delegate -ceq $PROGRAM_DELEGATE -and [long]$i.delegatedAmount.amount -gt $max) { $max = [long]$i.delegatedAmount.amount }
      }
      return $max
    }
    if ($w) { Start-Sleep -Seconds $w }
  }
  Write-Note "could not read the program's approval on $who from $NODE_RPC"
  return $null
}

# Select-OpenChannel <channels> <device>: the address of the first open channel this device can spend from, or ''.
# Only its voucher signer can: an open channel of another device key (a reinstall, another machine) is refused by the daemon.
function Select-OpenChannel($chs, [string]$device) {
  return [string](@($chs | Where-Object { $_.value.status -eq 0 -and [string]$_.value.voucher_signer -ceq $device }) | Select-Object -First 1).address
}

# --- classify: upstream error -> code / exit / money / next (the table in docs/DIRECT-REFERENCE.md) ---
# A program error or a failed simulation is all-or-nothing: no tDVPN moved, so money = none.
# A daemon / network / unknown error after the command may have reached the chain keeps $m.
function Invoke-Classify([string]$t, [string]$m = 'none') {
  $check = D refund
  # proof that this call moved no tDVPN turns unclear into none ($z); a deposit already known (open, refund) is never talked away
  $z = if ($m -in 'open', 'refund') { $m } else { 'none' }
  $xu = if ($z -eq 'none') { $E_USAGE } else { $E_OTHER }   # exit 3 only with money none
  $pc = Get-ProgCode $t   # program errors by number only where one is printed as such: "escrow 16000000" is not error 6000
  if ($t -cmatch '[Ii]ndeterminate') {   # the SDK sent the transaction and could not learn its fate: never none, never a rerun
    Fail $E_OTHER unknown $t $check $(if ($m -eq 'none') { 'unclear' } else { $m })
  }
  if ($t -cmatch 'InvalidAccountForFee') { Fail $E_OTHER device-sol $t (Then (D fund-device '--sol 0.02 --yes') $CMD) $z }
  if ($t -cmatch 'insufficient lamports|insufficient funds') { Fail $E_OPERATOR not-funded $t (D fund-request) $z }
  if ($pc -eq '6024' -or $t -cmatch 'AmountExceedsAllowance') { Fail $E_OPERATOR spending-limit $t (Get-RaiseCapCmd) $z }
  if ($pc -in '6045', '6046', '6047', '6000' -or $t -cmatch 'GrantExpired|PermissionNotGranted|GrantTargetMismatch|Error Code: Unauthorized') {
    Fail $E_OTHER device-permission $t (Then (D refund '--revoke --yes') (D connect '--yes')) $z }
  if ($pc -eq '6001' -or $t -cmatch 'OperationPaused') { Fail $E_OTHER service-down $t 'sentinel-dvpn program status' $z }
  if ($pc -in '6015', '6042' -or $t -cmatch 'NodeNotListed|NodeReopened') { Fail $E_OTHER node-gone $t ((Unset NODE) + '; ' + (D connect)) $z }
  if ($pc -eq '6016' -or $t -cmatch 'NodeNotLive') { Fail $E_OTHER node-stale $t ((Unset NODE) + '; ' + (D connect)) $z }
  if ($pc -eq '6017' -or $t -cmatch 'NodePriceChanged') { Fail $E_OTHER price-changed $t $CMD $z }
  if ($pc -eq '6035' -or $t -cmatch 'GraceNotElapsed') { Fail $E_OTHER close-wait $t (D refund) refund }
  if ($pc -eq '6033' -or $t -cmatch 'ChannelNotClosing') { Fail $E_OTHER not-closing $t (D refund '--yes') refund }
  if ($pc -eq '6032' -or $t -cmatch 'ChannelNotOpen') { Fail $E_OTHER deposit-unusable $t (D connect '--yes') refund }
  if ($pc -eq '6023' -or $t -cmatch 'BalanceZero') { Fail $E_OTHER nothing-to-withdraw $t (D refund) refund }
  if ($t -cmatch 'escrow below node minimum') { Fail $xu escrow-below-minimum $t ((Unset ESCROW) + '; ' + (D connect)) $z }
  if ($t -cmatch 'binary not found|missing on PATH|executable file not found') {   # go-sdk ErrBinaryNotFound / preflight
    if ($m -eq 'none') { Fail $E_USAGE protocol-missing $t (Then (D install) $CMD) none }
    Fail $E_OTHER protocol-missing $t (Then (D install) $check) $m
  }
  if ($t -cmatch 'a session is already active') { Fail $E_OTHER session-active $t (D status) $z }
  if ($t -cmatch 'no active session') { Fail $E_OTHER no-session $t "sentinel-dvpn client sessions --instance $INSTANCE" $z }
  if ($t -cmatch 'accepts .* arg|unknown flag|unknown command|is required|required flag') {
    if ($m -eq 'none') { Fail $E_USAGE usage $t "$CMD_BASE --help" none }
    Fail $E_OTHER usage $t $check $m
  }
  if ($pc -in '2006', '2012' -or $t -cmatch 'ConstraintSeeds|ConstraintAddress') {
    Fail $E_OTHER wrong-account $t "Select-String -Path docs\DIRECT-REFERENCE.md -Pattern 'wrong-account' -Context 0,1" $z }
  if ($t -cmatch 'not the voucher signer') { Fail $E_OTHER deposit-unusable $t $check $z }   # the channel belongs to another device key
  if ($t -cmatch '\\\\\.\\pipe\\|ProtectedPrefix\\Administrators\\sentinel-dvpn|All pipe instances are busy|code = Unavailable|calling daemon|daemon unavailable') {
    if ($m -eq 'none') { Fail $E_OTHER daemon-unavailable $t (Then "sc.exe start '$SERVICE'" $CMD) none }
    Fail $E_OTHER daemon-unavailable $t $check $m
  }
  if (Test-RpcBusy $t) {
    if ($m -eq 'none') { Fail $E_NETWORK rpc-busy $t ('Start-Sleep -Seconds 30; ' + $CMD) none }
    Fail $E_OTHER rpc-busy $t $check $m
  }
  if ($t -cmatch 'timeout|deadline exceeded|DeadlineExceeded|no such host|dial tcp|connection refused|EOF|actively refused') {
    if ($m -eq 'none') { Fail $E_NETWORK rpc-unavailable $t ('Start-Sleep -Seconds 60; ' + $CMD) none }
    Fail $E_OTHER rpc-unavailable $t $check $m
  }
  if ($t -cmatch 'fetching node|node not found') {
    if ($m -eq 'none') { Fail $E_OTHER node-gone $t ((Unset NODE) + '; ' + (D connect)) none }
    Fail $E_OTHER node-gone $t $check $m
  }
  if ($m -eq 'none') { Fail $E_OTHER unknown $t "Select-String -Path docs\DIRECT-REFERENCE.md -Pattern 'If something fails' -Context 0,14" none }
  Fail $E_OTHER unknown $t $check $m
}
# the exact owner commands that raise the grant cap by ALLOWANCE (default 5 tDVPN), and at least to the deposit connect
# wants: a smaller raise would be refused again
$script:CAP_NEED = 0L
function Get-RaiseCapCmd {
  $left = 0L; if ($script:LEFT) { $left = [long]$script:LEFT }
  $add = 5000000L; if ($env:ALLOWANCE) { $add = [long]$env:ALLOWANCE }
  $new = [Math]::Max($left + $add, [long]$script:CAP_NEED)
  if ($script:GRANT) {
    return (Then (Then "sentinel-dvpn grant update-grant --grant $($script:GRANT) --allowance $new" "sentinel-dvpn wallet approve-delegate --amount-base-units $new") $CMD)
  }
  return (Then (D refund '--revoke --yes') (D connect '--yes'))
}

# need <tool>: tool-missing (exit 3) whose next installs it
function Assert-Tool([string]$name) {
  if (Resolve-Tool $name) { return }
  $nx = switch ($name) {
    { $_ -in 'sentinel-dvpn', 'sentinel-dvpnd' } { D install; break }
    'curl' { 'winget install --id cURL.cURL -e'; break }   # Windows 10 1803+ ships curl.exe in System32
    default { "Get-Command $name -All" }
  }
  Fail $E_USAGE tool-missing "$name not found on PATH" $nx none
}
function Test-Admin {
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  return (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}
# Assert-Admin: needs-root (exit 3): the daemon pipe, the device key and route changes are admin-only on Windows
function Assert-Admin {
  if (Test-Admin) { return }
  $full = Join-Path $HERE "$SCRIPT_NAME.ps1"
  $argList = (@('-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $full) + @($ScriptArgs) | ForEach-Object { Q "$_" }) -join ','
  Fail $E_USAGE needs-root "run this from an administrator PowerShell (the daemon pipe, the device key and routes are admin-only)" `
    "Start-Process powershell -Verb RunAs -ArgumentList $argList" none
}

# Assert-Start: the start checks (INSTANCE, --help, OS, PROTOCOL). A function, called first inside Invoke-Direct:
# an exit at the top level of this dot-sourced file leaves only lib.ps1, and the script body would then run
# (run 48821919292: --help printed its JSON, then the body ran with half of lib defined)
function Assert-Start {
# INSTANCE goes into paths, the service name and every next: letters, digits, - and _ only
if ($INSTANCE -notmatch '^[A-Za-z0-9_-]+$') {
  $script:INSTANCE_SET = $false
  Fail $E_USAGE usage "INSTANCE must be letters, digits, - or _ (got $INSTANCE)" ((Unset INSTANCE) + '; ' + $CMD) none
}

# --help / -h on any script: print its header comment, then one JSON line whose next is the preview to run
foreach ($a in @($ScriptArgs)) {
  if ("$a" -eq '--help' -or "$a" -eq '-h') {
    foreach ($l in [System.IO.File]::ReadAllLines($ScriptFile) | Select-Object -Skip 1) {
      if ($l -notmatch '^#') { break }
      [Console]::Out.WriteLine(($l -replace '^# ?', ''))
    }
    $hn = switch ($SCRIPT_NAME) { 'install' { D install } 'close-all' { D refund } default { $CMD_BASE } }
    Out-Line ([ordered]@{ ok = $true; step = 'help'; next = (Get-Carry $hn) })
    exit 0
  }
}

# --- Windows only (pwsh on Linux or macOS: use the .sh scripts); --help above still works there ---
if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT -or $env:FX_OS) {
  Fail $E_OTHER unsupported-os "this host is not Windows: direct\*.ps1 are the Windows scripts; nothing was run" "sh direct/$SCRIPT_NAME.sh" none
}

# PROTOCOL drives node search --service <PROTOCOL>; anything else is usage
if ($PROTOCOLS -notcontains $PROTOCOL) {
  Fail $E_USAGE usage "PROTOCOL must be one of $($PROTOCOLS -join ', ') (got $PROTOCOL)" ((Unset PROTOCOL) + '; ' + $CMD) none
}

}   # end Assert-Start

# --- confirm gate: anything that signs previews first ---
$script:YES = ($env:YES -eq '1')
$script:ARG = @{}
# Read-Args <bool flags> <value flags>: --yes/-y, the script's own flags ("--revoke", "--sol --to"); a value flag
# takes "--sol 0.02" or "--sol=0.02" and sets $ARG['sol']. Anything else: usage (exit 3)
function Read-Args([string[]]$bools = @(), [string[]]$vals = @()) {
  $want = ''
  foreach ($a in @($ScriptArgs)) {
    $a = "$a"
    if ($want) {
      if ($a.StartsWith('-')) { Fail $E_USAGE usage "$want needs a value" "$CMD_BASE --help" none }
      $ARG[$want.Substring(2)] = $a; $want = ''; continue
    }
    if ($a -eq '--yes' -or $a -eq '-y') { $script:YES = $true; continue }
    if ($a -match '^(--[^=]+)=(.*)$') {
      $f = $Matches[1]; $v = $Matches[2]
      if ($vals -notcontains $f) { Fail $E_USAGE usage "unknown option $f" "$CMD_BASE --help" none }
      if (-not $v) { Fail $E_USAGE usage "$f needs a value" "$CMD_BASE --help" none }
      $ARG[$f.Substring(2)] = $v; continue
    }
    if ($vals -contains $a) { $want = $a; continue }
    if ($bools -contains $a) { $ARG[$a.Substring(2)] = $true; continue }
    Fail $E_USAGE usage "unknown option or argument: $a" "$CMD_BASE --help" none
  }
  if ($want) { Fail $E_USAGE usage "$want needs a value" "$CMD_BASE --help" none }
}

# --- who gets paid: every preview lists it ---
# rent: Read-Rent asks the network (getMinimumBalanceForRentExemption) for each account size before a preview lists
# it; if the network does not answer, these devnet 2026-11-20 amounts stay (higher than today's, so a preview never
# asks for too little). It never fails a run. Sizes: grant 201 bytes, channel 299, user account 117.
$script:RENT_GRANT = 1671320L; $script:RENT_CHANNEL = 2169160L; $script:RENT_USER = 1244600L
$script:RENT_READ = $false; $script:RENT_TRIED = $false; $script:RENT_HELD = ''
function Read-Rent {
  if ($script:RENT_TRIED) { return }
  $script:RENT_TRIED = $true
  $v = @{}
  foreach ($k in @(@('grant', 201), @('channel', 299), @('user', 117))) {
    $j = Get-Rpc getMinimumBalanceForRentExemption "[$($k[1])]"
    if (-not $j -or "$($j.result)" -notmatch '^[1-9][0-9]*$') { Write-Note "rent: the network gave no amount for $($k[1]) bytes; the preview uses the devnet 2026-11-20 amounts"; return }
    $v[$k[0]] = [long]$j.result
  }
  $script:RENT_GRANT = $v['grant']; $script:RENT_CHANNEL = $v['channel']; $script:RENT_USER = $v['user']; $script:RENT_READ = $true
}
function Get-RentSource {
  $n = "grant $RENT_GRANT, channel $RENT_CHANNEL, user account $RENT_USER lamports"
  $s = if ($RENT_READ) { "read from the network now: $n" } else { "measured on devnet 2026-11-20 (the network did not answer): $n" }
  if ($RENT_HELD) { $s += "; $RENT_HELD" }
  return $s
}
# Get-HeldRent <account> <fallback>: the lamports an account holds now (an old account can hold the old amount)
function Get-HeldRent([string]$addr, [long]$fallback) {
  $l = Get-Lamports $addr
  if ($null -ne $l -and $l -gt 0) { return [long]$l }
  return $fallback
}
$script:PROGRAM_ID = if ($env:PROGRAM_ID) { $env:PROGRAM_ID } else { 'J52dyXW3a6mkatvrQct3fo6dA9vqUtcsdBt5gGqrTBXs' }
$script:MINT = if ($env:MINT) { $env:MINT } else { 'Hen2LVP6KooGaXEvdSyCHWghsEY4gLLn7wix8z6zHFSa' }
$script:PAYEES = New-Object System.Collections.ArrayList
$script:FEE_TX = 0; $script:RENT = 0L; $script:FEE_NOTE = ''
# Add-Payee <role> <to> <tDVPN base units> <lamports> <comes back: yes|no|unspent-part|yours> <payer: owner|device|program>
function Add-Payee([string]$role, [string]$to, [long]$units, [long]$lamports, [string]$back, [string]$payer) {
  [void]$PAYEES.Add([ordered]@{ role = $role; to = $to; payer = $payer; baseUnits = $units; tdvpn = (Format-Tdvpn $units); lamports = $lamports; comesBack = $back })
  if ($role -eq 'rent') { $script:RENT += $lamports }
}
function Add-FeeTx([int]$n) { $script:FEE_TX += $n }
# Confirm <what> <command to repeat>: the preview line (exit 2) with what, payees, fee and rent
function Confirm([string]$what, [string]$again) {
  if ($YES) { return }
  Read-Rent   # no-op when the script has read it; else rentSource would say the network did not answer, unasked
  $o = [ordered]@{ ok = $false; needsConfirm = $true; step = $STEP; what = $what; payees = @($PAYEES); feeLamports = [long]($FEE_TX * 5000)
    feeSource = "fixed: 5000 lamports per signature, $FEE_TX transaction(s) with one signature each$(if ($FEE_NOTE) { "; $FEE_NOTE" })"
    rentLamports = $RENT; rentSource = (Get-RentSource) }
  $km = Get-KeyModeProblem
  if ($km) { $o['warnings'] = @("$km; --yes refuses (insecure-key) until then") }
  $o['next'] = (Get-Carry "$again --yes")
  Out-Line $o
  exit $E_CONFIRM
}

# --- market numbers: read from the live node list, never fixed ---
$script:FALLBACK_PRICE = 50000000L
$script:UNITS = if ($env:UNITS) { $env:UNITS } else { '1' }
function Get-Price($n) {   # $null when a node has no numeric price (never 0: [long]$null is 0)
  $v = $n.value.channel_price_per_gb
  if ($null -eq $v -or "$v" -notmatch '^[0-9]+$') { return $null }
  return [long]$v
}
# Get-Market <nodes>: P50, P75 (prices above 10 x p50 dropped), NMATCH; fewer than 3: P75 = FALLBACK_PRICE
function Get-Market($nodes) {
  $prices = @(@($nodes) | ForEach-Object { Get-Price $_ } | Where-Object { $null -ne $_ } | Sort-Object)
  $p50 = 0L; if ($prices.Count) { $p50 = [long]$prices[[Math]::Floor(($prices.Count - 1) / 2)] }
  $k = @($prices | Where-Object { $_ -le 10 * $p50 })
  $p75 = 0L; if ($k.Count) { $p75 = [long]$k[[Math]::Ceiling($k.Count * 0.75) - 1] }
  if ($k.Count -lt 3) { $p75 = $FALLBACK_PRICE }
  return @{ P50 = $p50; P75 = $p75; N = $k.Count }
}
# Test-SingleProtocol <node>: its on-chain protocols mask has exactly one bit set. Client start has no protocol flag, so a
# node listing several picks one itself. Only "one bit" is tested: live masks do not follow the upstream bit order
function Test-SingleProtocol($n) {
  $m = 0L
  try { $m = [long]$n.value.protocols } catch { return $false }
  return ($m -gt 0 -and ($m -band ($m - 1)) -eq 0)
}
# the cheapest node priced at or below the cap: @{ address; price } or $null
function Get-CheapestUnder($nodes, [long]$cap) {
  $n = @(@($nodes) | Where-Object { $null -ne (Get-Price $_) -and (Get-Price $_) -le $cap } | Sort-Object { Get-Price $_ } | Select-Object -First 1)
  if (-not $n.Count) { return $null }
  return @{ address = [string]$n[0].address; price = (Get-Price $n[0]) }
}
# Get-Pick <nodes> <cap>: the node connect.ps1 takes: @{ address; price; single } or $null. Single-protocol nodes come
# first; a multi-protocol node only when none of those is at or under the cap. fund-request.ps1's minimum uses it too
function Get-Pick($nodes, [long]$cap) {
  $p = Get-CheapestUnder @(@($nodes) | Where-Object { Test-SingleProtocol $_ }) $cap
  if ($p) { $p.single = $true; return $p }
  $p = Get-CheapestUnder $nodes $cap
  if ($p) { $p.single = $false }
  return $p
}
function Format-Tdvpn([long]$b) { return ([decimal]$b / 1000000).ToString('0.######', $Inv) }
function ConvertTo-BaseUnits([string]$t) { return [long][Math]::Round([decimal]::Parse($t, $Inv) * 1000000) }
function Format-Sol([long]$l) { return ([decimal]$l / 1000000000).ToString('0.000000000', $Inv) }
# Assert-Plan: NODE, MAX_PRICE, ESCROW, ALLOWANCE and UNITS, for connect.ps1 and fund-request.ps1
function Assert-Plan {
  # settings are checked before anything is read or signed (usage, exit 3)
  foreach ($p in @(@('ESCROW', 'a whole number of base units above 0'), @('ALLOWANCE', 'a whole number of base units above 0'), @('UNITS', 'a whole number of GB above 0'))) {
    $v = [Environment]::GetEnvironmentVariable($p[0])
    if ($v -and $v -notmatch '^[1-9][0-9]*$') { Fail $E_USAGE usage "$($p[0]) must be $($p[1]) (got $v)" ((Unset $p[0]) + '; ' + (D $SCRIPT_NAME)) none }
  }
  if ($env:NODE -and $env:NODE -notmatch '^[1-9A-HJ-NP-Za-km-z]{32,44}$') { Fail $E_USAGE usage "NODE is not a base58 node address: $env:NODE" ((Unset NODE) + '; ' + (D $SCRIPT_NAME)) none }
  if ($env:MAX_PRICE -and ($env:MAX_PRICE -notmatch '^([0-9]+([.][0-9]{1,6})?|[.][0-9]{1,6})$' -or (ConvertTo-BaseUnits $env:MAX_PRICE) -le 0)) {
    Fail $E_USAGE usage "MAX_PRICE must be tDVPN per GB above 0, up to 6 decimals (got $env:MAX_PRICE)" ((Unset MAX_PRICE) + '; ' + (D $SCRIPT_NAME)) none
  }
}
# Get-PriceCap <market>: MAX_PRICE, else p75, never below ALLOWANCE / 10 per unit
function Get-PriceCap($mk) {
  if ($env:MAX_PRICE) { return (ConvertTo-BaseUnits $env:MAX_PRICE) }
  $cap = [long]$mk.P75
  if ($env:ALLOWANCE) { $cap = [Math]::Max($cap, [long][Math]::Floor([long]$env:ALLOWANCE / 10 / [long]$UNITS)) }
  return $cap
}
# Get-PlannedDeposit <nodes> <market>: the deposit connect.ps1's preview shows in this same environment, as
# @{ deposit; price }: NODE's price or Get-Pick's under the cap, x UNITS, or ESCROW. Where connect.ps1 would stop and
# name a setting to change (price-cap, escrow-too-small), it is the deposit after that change, and stderr says so
function Get-PlannedDeposit($nodes, $mk) {
  $cap = Get-PriceCap $mk
  if ($env:NODE) {
    $price = Get-Price (Read-Json (Invoke-Try none sentinel-dvpn @('node', 'show', $env:NODE)) 'node show')
    if ($null -eq $price) { Fail $E_OTHER node-gone "node $env:NODE has no price in its account" ((Unset NODE) + '; ' + (D $SCRIPT_NAME)) none }
  } else {
    $pick = Get-Pick $nodes $cap
    if ($pick) { $price = $pick.price }
    else {
      $low = (@($nodes | ForEach-Object { Get-Price $_ } | Where-Object { $null -ne $_ } | Measure-Object -Minimum)).Minimum
      $price = if ($null -ne $low) { [long]$low } else { Write-Note "no live $PROTOCOL node with a price: counting with $(Format-Tdvpn $mk.P75) tDVPN/GB"; [long]$mk.P75 }
    }
  }
  if ($price -gt $cap) { Write-Note "note: $(Format-Tdvpn $price) tDVPN/GB is above the cap $(Format-Tdvpn $cap); connect.ps1 stops with price-cap until MAX_PRICE=$(Format-Tdvpn $price)" }
  $deposit = $price * [long]$UNITS
  if ($env:ESCROW) {
    $deposit = [long]$env:ESCROW; $first = [long][Math]::Floor(($price + 9) / 10)
    if ($deposit -lt $first) { Write-Note "note: ESCROW=$env:ESCROW is below the node's first block, $first base units; connect.ps1 stops with escrow-too-small"; $deposit = $first }
  }
  return @{ deposit = [long]$deposit; price = [long]$price }
}

# --- keys ---
function Get-OwnerKeyFile { if ($env:OWNER_KEYFILE) { return $env:OWNER_KEYFILE } return $OWNER_KEY_DEFAULT }
# Get-KeyModeProblem: empty, or one sentence when the owner key file is readable by another account
# (the Windows twin of "mode other than 600/400": an Allow ACE with read rights for anyone but you, SYSTEM, Administrators)
function Get-KeyModeProblem([string]$f = (Get-OwnerKeyFile)) {
  if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { return '' }
  $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  $ok = @($me, 'S-1-5-18', 'S-1-5-32-544', 'S-1-3-0')
  $acl = Get-Acl -LiteralPath $f
  $who = @()
  foreach ($r in $acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier])) {
    if ($r.AccessControlType -ne 'Allow') { continue }
    $mask = [long]$r.FileSystemRights
    if (($mask -band 0x1) -eq 0 -and ($mask -band 0x80000000L) -eq 0 -and ($mask -band 0x10000000L) -eq 0) { continue }
    if ($ok -notcontains $r.IdentityReference.Value) { $who += $r.IdentityReference.Value }
  }
  if (-not $who.Count) { return '' }
  return "owner key $f is readable by $(($who | Select-Object -Unique) -join ', ') (a plain secret key); fix: $(Get-KeyFixCmd $f)"
}
function Get-KeyFixCmd([string]$f) {
  $me = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
  return "icacls $(Q $f) /inheritance:r /grant:r '*${me}:F' '*S-1-5-18:F' '*S-1-5-32-544:F'"
}
# Get-OwnerAddress: KEYFILE / OWNER_KEYFILE naming no file -> keyfile-missing; no key -> no-wallet;
# a key file others can read: a warning (the preview carries it); with --yes: insecure-key (exit 5)
function Get-OwnerAddress {
  foreach ($kv in 'OWNER_KEYFILE', 'KEYFILE') {
    $kp = [Environment]::GetEnvironmentVariable($kv)
    if ($kp -and -not (Test-Path -LiteralPath $kp -PathType Leaf)) {
      Fail $E_OPERATOR keyfile-missing "$kv=$kp is not a file; nothing was read or signed, and the default owner key is not used in its place" `
        "Get-ChildItem $(Q (Split-Path -Parent $kp))" none
    }
  }
  $km = Get-KeyModeProblem
  if ($km) {
    Write-Note "warning: $km"
    if ($YES) { Fail $E_SAFETY insecure-key "$km. Refused before anything was signed" ((Get-KeyFixCmd (Get-OwnerKeyFile)) + '; ' + $CMD) none }
  }
  $a = ''
  $r = Invoke-Native sentinel-dvpn @('key', 'show', 'owner')
  if ($r.code -eq 0) { try { $a = [string]($r.out | ConvertFrom-Json).public_key } catch { Write-Note "key show owner: not JSON: $($_.Exception.Message)" } }
  if (-not $a) {
    Fail $E_OPERATOR no-wallet "no owner key ($(Get-OwnerKeyFile)). Have a funded key file? next imports it (only you may read it; put its path in KEYFILE). No key at all: install.ps1 makes a new one" `
      ((SetEnv KEYFILE 'C:\path\to\your-key.json') + '; ' + (D install)) none
  }
  return $a
}
# Get-InstanceOwner <what was not done>: the owner named in the instance's config.toml; '' when there is no config.
# A config that cannot be read, or names no owner, is refused: never taken for a match
$script:INSTANCE_CFG = Join-Path $DAEMON_HOME 'config.toml'
function Get-InstanceOwner([string]$not) {
  if (-not (Test-Path -LiteralPath $INSTANCE_CFG -PathType Leaf)) { return '' }
  $why = 'it has no readable owner line'
  try {
    $m = [regex]::Match([System.IO.File]::ReadAllText($INSTANCE_CFG), '(?m)^owner\s*=\s*[''"]([1-9A-HJ-NP-Za-km-z]{32,44})[''"]')
    if ($m.Success) { return $m.Groups[1].Value }
  } catch { $why = $_.Exception.Message }
  Fail $E_OTHER install-failed "cannot read the owner of instance $INSTANCE from $INSTANCE_CFG ($why); $not" "Get-Content -LiteralPath $(Q $INSTANCE_CFG)" none
}
# Get-DeviceAddress: the daemon's device key; missing -> no-device (install did not finish)
function Get-DeviceAddress {
  $a = ''
  $r = Invoke-Native sentinel-dvpnd @('key', 'show', $DEVICE_KEY_NAME, '--instance', $INSTANCE)
  if ($r.code -eq 0) { try { $a = [string]($r.out | ConvertFrom-Json).public_key } catch { Write-Note "key show $DEVICE_KEY_NAME`: not JSON: $($_.Exception.Message)" } }
  if (-not $a) { Fail $E_OTHER no-device "no device key in instance $INSTANCE (sentinel-dvpnd key show $DEVICE_KEY_NAME failed: $(Get-Squash $r.err 200))" (D install) none }
  return $a
}

# --- the daemon: a Windows service; the CLI reaches it over a named pipe (admin, or the sentinel-dvpn group) ---
function Test-Pipe {
  try { return (@([System.IO.Directory]::GetFiles('\\.\pipe\') | Where-Object { $_ -like "*$PIPE" }).Count -gt 0) }
  catch { Write-Note "pipe list unreadable ($($_.Exception.Message)); trusting the service state"; return $true }
}
function Test-DaemonRunning {
  $s = Get-Service -Name $SERVICE -ErrorAction SilentlyContinue
  return ($s -and $s.Status -eq 'Running' -and (Test-Pipe))
}
function Invoke-Dclient([string]$m, [string[]]$argv) { return (Invoke-Try $m sentinel-dvpn (@('client') + $argv)) }
function Get-DaemonLogTail([int]$n = 20) {
  if (Test-Path -LiteralPath $DAEMON_LOG) { return ((Get-Content -LiteralPath $DAEMON_LOG -Tail $n) -join "`n") }
  return ''
}
# Start-Daemon: start the service (after the grant) and wait up to DAEMON_WAIT (30) s for its pipe.
# Not up: the log says why; a 429 there is rpc-busy (exit 6), anything else daemon-unavailable.
function Start-Daemon([string]$note = '') {
  if (Test-DaemonRunning) { return }
  $wait = 30; if ($env:DAEMON_WAIT) { $wait = [int]$env:DAEMON_WAIT }
  $r = Invoke-Run sc.exe @('start', $SERVICE)
  Write-Err $r.out
  $started = ($r.code -eq 0 -or $r.out -match '1056')   # 1056: already running
  if (-not $started) { Write-Note "service start failed (exit $($r.code)): waiting up to $wait s for the recovery restart" }
  for ($i = 0; $i -lt $wait; $i++) { if (Test-DaemonRunning) { return }; Start-Sleep -Seconds 1 }
  $logTail = Get-DaemonLogTail
  $logCmd = "Get-Content $(Q $DAEMON_LOG) -Tail 20"
  if (Test-RpcBusy $logTail) { Fail $E_NETWORK rpc-busy "the daemon could not start: the public RPC is rate-limiting (429): $logCmd" ('Start-Sleep -Seconds 30; ' + $CMD) none $note }
  if (-not $started) { Fail $E_OTHER daemon-unavailable "the daemon did not start: $(Get-Squash ($r.out + ' ' + $logTail) 400)" $logCmd none $note }
  Fail $E_OTHER daemon-unavailable "the daemon service runs but its pipe \\.\pipe\$PIPE did not appear" $logCmd none $note
}
function Get-ActiveSession([string]$m = 'none') {
  if (-not (Test-DaemonRunning)) { return $null }
  $j = Read-Json (Invoke-Dclient $m @('sessions', '--instance', $INSTANCE)) 'client sessions' $m
  return (@($j.sessions) | Where-Object { $_ -and $_.status -eq 'active' } | Select-Object -First 1)
}

# --- network ---
# Get-PublicIp [seconds] [socks host:port]: this box's public IPv4, or "unknown" (an error page is never an address)
function Get-PublicIp([int]$sec = 10, [string]$socks = '') {
  # api.ipify.org, then https://ifconfig.me/ip when ipify gives no address (a throttled or error page). IPIFY_URL: only that URL
  $urls = if ($env:IPIFY_URL) { @($env:IPIFY_URL) } else { @('https://api.ipify.org', 'https://ifconfig.me/ip') }
  foreach ($url in $urls) {
    $argv = @('-s', '-4', '-m', "$sec")
    if ($socks) { $argv += @('--socks5-hostname', $socks) }
    $r = Invoke-Native curl ($argv + @($url))
    $ip = "$($r.out)".Trim()
    if ($ip -match '^([0-9]{1,3}\.){3}[0-9]{1,3}$') { return $ip }
    Write-Note "public IP: no address from $url"
  }
  return 'unknown'
}
# Get-PublicRoute: the interface that traffic to a public address leaves by now: @{ index; name }, or $null (unreadable)
function Get-PublicRoute {
  try {
    $r = @(Find-NetRoute -RemoteIPAddress '1.1.1.1' -ErrorAction Stop | Where-Object { $_.InterfaceIndex }) | Select-Object -Last 1
    if ($r) { return @{ index = [int]$r.InterfaceIndex; name = [string]$r.InterfaceAlias } }
    Write-Note 'route to 1.1.1.1: no interface in the answer'
  } catch { Write-Note "route to 1.1.1.1: $(Get-Squash $_.Exception.Message 200)" }
  return $null
}
# Test-Tunnel <exit IP> <socks> <node IP> <normal interface indexes>: does this box's traffic go through the session?
# A changed public IP alone proves nothing: on a network with several public IPs it changes without a tunnel.
# Returns @{ state; route; why }, state: proxy (read through the session's proxy) | node (the node's own address) |
# tunnel (public traffic leaves by another interface than the normal ones): proof; normal | unread (the route): none, why says it
function Test-Tunnel([string]$ip, [string]$socks, [string]$nodeIp, [int[]]$normal) {
  if ($socks) { return @{ state = 'proxy' } }
  if ($nodeIp -and $ip -eq $nodeIp) { return @{ state = 'node' } }
  $r = Get-PublicRoute
  if (-not $r -or -not $normal.Count) { return @{ state = 'unread'; why = 'the route to 1.1.1.1 cannot be read; it is not proven that traffic goes through the node' } }
  if ($normal -contains $r.index) { return @{ state = 'normal'; route = $r; why = "traffic still leaves by the normal interface $($r.name); it is not going through the node" } }
  return @{ state = 'tunnel'; route = $r }
}
# Test-SystemWide <normal interface indexes>: does the whole device use the session (public traffic leaves by another
# interface)? Read, not guessed from the protocol: on Windows V2Ray and Xray make a tunnel adapter too, next to their
# SOCKS port. $false when the route cannot be read
function Test-SystemWide([int[]]$normal) {
  $r = Get-PublicRoute
  return [bool]($r -and $normal.Count -and $normal -notcontains $r.index)
}
# Assert-SessionTunnel <session> <public IP> <socks>: the daemon's "active" is not yet a tunnel; never say connected when
# traffic leaves by the normal interface. The node IP is the first route the last connect of this instance saved
function Assert-SessionTunnel($s, [string]$ip, [string]$socks) {
  $nodeIp = if (Test-Path -LiteralPath $ROUTES) { [string](@([System.IO.File]::ReadAllLines($ROUTES)) | Select-Object -First 1) } else { '' }
  $gw = Get-DefaultRoute
  $t = Test-Tunnel $ip $socks $nodeIp $(if ($gw) { @([int]$gw.ifIndex) } else { @() })
  if (-not $t.why) { return }
  Fail $E_OTHER tunnel-failed "session $($s.id) is active (public IP $ip), but $($t.why)" ((D disconnect) + '  # only if this run started the session') open `
    "A deposit is open for session $($s.id). If this run started it: $(D disconnect), then $(D refund '--yes') closes it. One it did not start belongs to someone else: leave it."
}
# Read-Exit <before> <socks> <node IP> <normal interface indexes>: the exit IP after a session starts, checked with
# Test-Tunnel: @{ ip; state; route; why }, state also same (no new address). Up to 3 reads, 5 s apart, while nothing
# proves the tunnel: it may need a few more seconds, or a read is throttled
function Read-Exit([string]$before, [string]$socks, [string]$nodeIp, [int[]]$normal) {
  for ($n = 1; $n -le 3; $n++) {
    $ip = Get-PublicIp 10 $socks
    $t = if ($ip -eq 'unknown' -or $ip -eq $before) { @{ state = 'same' } } else { Test-Tunnel $ip $socks $nodeIp $normal }
    if ($t.state -in 'node', 'proxy', 'tunnel') { break }
    if ($n -lt 3) { Write-Note "exit IP read $n of 3: $ip (before: $before)$(if ($t.why) { ", but $($t.why)" }); reading again in 5 s"; Start-Sleep -Seconds 5 }
  }
  $t.ip = $ip
  return $t
}
# Invoke-SolRpc <json>: one JSON-RPC call to NODE_RPC, the parsed reply or $null (the caller codes the failure)
function Invoke-SolRpc([string]$body) {
  $f = [System.IO.Path]::GetTempFileName()
  try {
    [System.IO.File]::WriteAllText($f, $body, (New-Object System.Text.UTF8Encoding($false)))
    $r = Invoke-Native curl @('-s', '-m', '20', $NODE_RPC, '-H', 'content-type: application/json', '--data-binary', "@$f")
  } finally { Remove-Item -LiteralPath $f -Force }
  if ($r.code -ne 0 -or -not $r.out) { Write-Note "RPC ${NODE_RPC}: curl exit $($r.code) $(Get-Squash $r.err 200)"; return $null }
  try { return ($r.out | ConvertFrom-Json) } catch { Write-Note "RPC $NODE_RPC answered non-JSON: $(Get-Squash $r.out 200)"; return $null }
}
function Get-Rpc([string]$method, [string]$params = '[]') { return (Invoke-SolRpc "{`"jsonrpc`":`"2.0`",`"id`":1,`"method`":`"$method`",`"params`":$params}") }
function Get-Lamports([string]$addr) {
  $j = Get-Rpc getBalance "[`"$addr`",{`"commitment`":`"confirmed`"}]"
  if ($j -and $null -ne $j.result) { return [long]$j.result.value }
  return $null
}
# Get-ChainNow: the chain's clock (block time of the latest confirmed slot); the local clock if the RPC has none
function Get-ChainNow {
  $s = Get-Rpc getSlot '[{"commitment":"confirmed"}]'
  if ($s -and $s.result) {
    $t = Get-Rpc getBlockTime "[$($s.result)]"
    if ($t -and $t.result) { return [long]$t.result }
  }
  return [long][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
}

# --- own signer: build, check (W30), sign (soltx.ps1) and send one transaction; no Solana CLI, no app ---
# Send-SolTx <keyfile> <signer> <money if it fails after sending> <describe> <kind> <args...>
# Sets $TX_SIG once confirmed; any failure ends the script coded.
$script:PREVIEW_CHECK = $false
$script:SENT_NEXT = ''; $script:SENT_NOTE = ''   # set while a sent transaction is not confirmed yet
function Send-SolTx([string]$keyFile, [string]$from, [string]$money, [string]$what, [string]$kind, [string[]]$rest) {
  $bh = Get-Rpc getLatestBlockhash '[{"commitment":"confirmed"}]'
  $bhv = if ($bh -and $bh.result) { [string]$bh.result.value.blockhash } else { '' }
  if (-not $bhv) { Fail $E_NETWORK rpc-unavailable "cannot read a recent blockhash from $NODE_RPC" ('Start-Sleep -Seconds 60; ' + $CMD) none }
  try {
    $k = Read-KeyFile $keyFile
    $seed = [byte[]]$k[0..31]; $pub = [byte[]]$k[32..63]
    if ((ConvertTo-Base58 $pub) -ne $from) { throw "key file public key does not match $from" }
    $msg = New-SolMessage $from $bhv (Get-SolIxs $from $kind $rest)
  } catch { Fail $E_OTHER unknown "could not build: $what ($($_.Exception.Message))" 'sentinel-dvpn key show owner' none }
  if ($env:FX_TAMPER -eq '1') { $msg[$msg.Length - 8] = $msg[$msg.Length - 8] -bxor 1 }   # faults.ps1 only: the W30 check must catch it
  # W30: decode the message from its bytes and compare it with the intended send before anything is signed
  $chk = Test-SolMessage $msg $from $kind $rest
  if (-not $chk.ok) { Fail $E_SAFETY tx-mismatch "the built transaction differs from the intended send ($what): $($chk.text); nothing was signed or sent" $CMD none }
  if ($PREVIEW_CHECK -and $kind -eq 'sol') {
    $hit = @($PAYEES | Where-Object { $_.role -eq 'transfer' -and $_.to -eq $rest[0] -and $_.lamports -eq [long]$rest[1] })
    if (-not $hit.Count) { Fail $E_SAFETY tx-mismatch "the built transfer ($($rest[1]) lamports to $($rest[0])) is not a payee the preview showed; nothing was signed or sent" $CMD none }
  }
  Write-Note $chk.text
  if (-not (Test-Ed25519)) { Fail $E_OTHER unknown 'the PowerShell ed25519 signer failed its RFC 8032 self-check on this host; not signing' "$PSRUN direct\soltx.ps1 selfcheck" none }
  if ((ConvertTo-Hex (Get-Ed25519Public $seed)) -ne (ConvertTo-Hex $pub)) { Fail $E_OTHER unknown 'the key file seed derives a different public key; not signing' 'sentinel-dvpn key show owner' none }
  $sig = Invoke-Ed25519Sign $seed $msg
  [Array]::Clear($seed, 0, $seed.Length); [Array]::Clear($k, 0, $k.Length)
  $tx = [Convert]::ToBase64String((Join-Bytes ([byte[]]@(1)) $sig $msg))
  # the signature is known before anything is sent: whatever sendTransaction answers, this is what to look for
  $script:TX_SIG = ConvertTo-Base58 $sig
  Write-Note "+ sendTransaction ($what) signature $TX_SIG"
  # from here until the answer is known, a stop must not say "nothing paid, run it again" (Invoke-Direct reads these)
  $prev = $MONEY_STATE; $script:MONEY_STATE = $money
  $script:SENT_NEXT = D fund-request
  $script:SENT_NOTE = "It is not known whether transaction $TX_SIG landed: read the balances (fund-request.ps1) before you rerun."
  $res = Get-Rpc sendTransaction "[`"$tx`",{`"encoding`":`"base64`",`"preflightCommitment`":`"confirmed`"}]"
  # refused, nothing paid = only an error code that proves the transaction was never passed on: -32002 (preflight),
  # -32600 / -32601 / -32602 (bad request), 429 (rate limit); never by text. Anything else (no reply, an HTML page, another
  # code such as a gateway's -32603) may have landed, so the signature is polled; so does "already been processed"
  $err = if ($res -and $res.error) { Get-Squash (ConvertTo-JLine $res.error) 300 } else { '' }
  $ec = if ($err) { [string]$res.error.code } else { '' }
  if ($ec -in '-32002', '-32600', '-32601', '-32602', '429' -and $err -notmatch 'already been processed|AlreadyProcessed') {
    $script:MONEY_STATE = $prev; $script:SENT_NEXT = ''; $script:SENT_NOTE = ''
    if ($ec -eq '429') { Fail $E_NETWORK rpc-busy $err ('Start-Sleep -Seconds 30; ' + $CMD) none }
    Fail $E_OTHER unknown "sendTransaction refused ($what): $err" $CMD none
  }
  if (-not $res -or $res.result -isnot [string]) {
    Write-Note "sendTransaction gave no usable reply ($(if ($err) { $err } else { 'see above' })): it may have landed; looking for $TX_SIG"
  }
  for ($i = 0; $i -lt 30; $i++) {   # a read that fails or is not JSON is only a missed read
    $st = Get-Rpc getSignatureStatuses "[[`"$TX_SIG`"]]"
    $v = if ($st -and $st.result -and $st.result.value) { @($st.result.value)[0] } else { $null }
    if ($v -and [string]$v.confirmationStatus -in 'confirmed', 'finalized') {
      if ($null -ne $v.err) {
        Fail $E_OTHER unknown "transaction $TX_SIG ($what) landed but failed on chain: $(Get-Squash (ConvertTo-JLine $v.err) 200)" $SENT_NEXT none 'Nothing was moved; only the transaction fee was paid.'
      }
      $script:MONEY_STATE = $prev; $script:SENT_NEXT = ''; $script:SENT_NOTE = ''
      return
    }
    Start-Sleep -Seconds 2
  }
  Fail $E_OTHER unknown "sent $TX_SIG ($what): not known whether it landed (not confirmed within 60 s)" $SENT_NEXT $money $SENT_NOTE
}

# --- protocol programs: where each one is after install.ps1 ---
function Get-ProtocolProgram([string]$p) {
  switch ($p) {
    'wireguard' { return (Join-Path $PF 'WireGuard\wireguard.exe') }
    'amneziawg' { return (Join-Path $PF 'AmneziaWG\amneziawg.exe') }
    'openvpn' { return (Join-Path $PF 'OpenVPN\bin\openvpn.exe') }
    'v2ray' { return (Join-Path $KIT_BIN 'v2ray\v2ray.exe') }
    'xray' { return (Join-Path $KIT_BIN 'xray\xray.exe') }
    'hysteria2' { return (Join-Path $KIT_BIN 'hysteria2\hysteria2.exe') }
  }
}
# Get-SvcPath: the PATH install.ps1 writes into the service (UPSTREAM-GAPS #18); the doctor check runs with it
function Get-SvcPath {
  $sys = $env:SystemRoot
  $dirs = @('v2ray', 'xray', 'hysteria2' | ForEach-Object { Join-Path $KIT_BIN $_ })
  $dirs += @((Join-Path $PF 'WireGuard'), (Join-Path $PF 'AmneziaWG'), (Join-Path $PF 'OpenVPN\bin'), $KIT_BIN)
  $dirs += @("$sys\System32", $sys, "$sys\System32\Wbem", "$sys\System32\WindowsPowerShell\v1.0")
  return ($dirs -join ';')
}
# Get-DoctorGaps <protocol...>: the daemon's own view (sentinel-dvpnd doctor, run with the service PATH). Returns
# @{ rows = <bool: the doctor printed JSON rows>; gaps = @('<protocol>: <detail>', ...) } for the listed protocols.
# doctor exits non-zero before the grant exists ("preflight failed: grant") yet prints its rows first: read whatever the exit
function Get-DoctorGaps([string[]]$want) {
  $res = @{ rows = $false; gaps = @() }
  $d = Get-Command sentinel-dvpnd -ErrorAction SilentlyContinue
  if (-not $d) { Write-Note 'doctor: sentinel-dvpnd not on PATH'; return $res }
  $sp = Get-SvcPath
  Write-Cmd "`$env:PATH='$sp'; sentinel-dvpnd doctor --instance $INSTANCE"
  $old = $env:PATH
  try { $env:PATH = $sp; $r = Invoke-Native $d.Source @('doctor', '--instance', $INSTANCE) } finally { $env:PATH = $old }
  if ($r.code -ne 0) { Write-Note "doctor exited $($r.code) (expected before the grant exists); reading its rows" }
  $txt = "$($r.out)"
  $i = $txt.IndexOf('[')
  if ($i -lt 0) { Write-Note 'doctor printed no rows'; return $res }
  try { $rows = @(ConvertFrom-JsonList $txt.Substring($i)) } catch { Write-Note "doctor rows are not JSON: $($_.Exception.Message)"; return $res }
  # the doctor prints service_binaries_<p> / service_userspace_<p> only for a program it cannot find (none = all found)
  $res.rows = $true
  foreach ($row in $rows) {
    if ("$($row.name)" -notmatch '^service_(binaries|userspace)_(.+)$') { continue }
    $p = $Matches[2]
    if ($want -contains $p) { $res.gaps += "${p}: $($row.detail)" }
  }
  return $res
}
# Assert-Protocol: protocol-missing (exit 3, money none) when the daemon cannot run PROTOCOL here. Two layers, as lib.sh:
#   1. the program file (cheap, no daemon); 2. the daemon's doctor rows service_binaries_<p> / service_userspace_<p>.
#   No doctor rows (a busy RPC) does not block: a failed session start is classified as protocol-missing too.
function Assert-Protocol([string]$p = $PROTOCOL) {
  $nx = Then (D install) $CMD
  $exe = Get-ProtocolProgram $p
  if (-not (Test-Path -LiteralPath $exe -PathType Leaf)) {
    Fail $E_USAGE protocol-missing "the $p program is not installed ($exe not found). Nothing was signed" $nx none
  }
  $g = Get-DoctorGaps @($p)
  if (-not $g.rows) { Write-Note 'protocol check: the daemon''s own check is skipped (no doctor rows)'; return }
  if ($g.gaps.Count) { Fail $E_USAGE protocol-missing "the daemon cannot run $($g.gaps -join '; '). Nothing was signed" $nx none }
  Write-Note "protocol ${p}: the daemon finds its programs"
}

# --- routes: the node and the remote-session client stay outside the tunnel ---
function Get-DefaultRoute {
  $best = $null; $bestMetric = [int]::MaxValue
  foreach ($r in @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -AddressFamily IPv4 -ErrorAction SilentlyContinue)) {
    $if = Get-NetIPInterface -InterfaceIndex $r.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue
    $ad = Get-NetAdapter -InterfaceIndex $r.ifIndex -ErrorAction SilentlyContinue
    if ($ad -and $ad.Name -match '^(dvpn-|hy2-)') { continue }   # a tunnel's own default route
    if ($r.NextHop -eq '0.0.0.0') { continue }
    $m = $r.RouteMetric + $(if ($if) { $if.InterfaceMetric } else { 0 })
    if ($m -lt $bestMetric) { $best = $r; $bestMetric = $m }
  }
  return $best
}
# Get-GuardIps: the IPv4 addresses of this box's remote sessions (SSH, RDP, WinRM), so a tunnel never cuts them
function Get-GuardIps {
  $ips = @()
  if ($env:SSH_CONNECTION) { $ips += ($env:SSH_CONNECTION -split ' ')[0] }
  # GUARD_IPS='a.b.c.d e.f.g.h': more IPv4 hosts kept outside the tunnel (a CI runner's own control connections)
  if ($env:GUARD_IPS) { $ips += @($env:GUARD_IPS -split '[\s,]+' | Where-Object { $_ }) }
  foreach ($c in @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -in 22, 3389, 5985, 5986 })) {
    $ips += $c.RemoteAddress
  }
  return @($ips | Where-Object { $_ -match '^([0-9]{1,3}\.){3}[0-9]{1,3}$' -and $_ -notmatch '^127\.' } | Select-Object -Unique)
}
function Add-HostRoute([string]$ip, $gw) {
  [void](Invoke-Native route.exe @('delete', $ip))   # replace: an old one may point elsewhere
  $r = Invoke-Run route.exe @('add', $ip, 'mask', '255.255.255.255', $gw.NextHop, 'metric', '1', 'if', "$($gw.ifIndex)")
  $seen = Get-NetRoute -DestinationPrefix "$ip/32" -AddressFamily IPv4 -ErrorAction SilentlyContinue
  if (-not $seen) {
    Fail $E_OTHER route-failed "route add $ip via $($gw.NextHop) did not take: $(Get-Squash ($r.out + ' ' + $r.err) 200)" (Then 'route print -4' $CMD) none
  }
}
function Remove-HostRoutes {
  if (-not (Test-Path -LiteralPath $ROUTES)) { return }
  foreach ($ip in [System.IO.File]::ReadAllLines($ROUTES)) {
    if (-not $ip) { continue }
    $r = Invoke-Run route.exe @('delete', $ip)
    if ($r.out -notmatch 'OK') { Write-Note "route $ip was already gone ($(Get-Squash $r.out 120))" }
  }
  Remove-Item -LiteralPath $ROUTES -Force
}
# Get-TunnelAdapter: the dvpnd tunnel adapter that is still up, or $null (names differ per protocol)
function Get-TunnelAdapter {
  return (@(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue | Where-Object { ($_.Name -like 'dvpn-*' -or $_.Name -eq 'hy2-client') -and $_.Status -eq 'Up' }) | Select-Object -First 1)
}

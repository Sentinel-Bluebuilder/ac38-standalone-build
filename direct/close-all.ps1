# --- direct\close-all.ps1: end a box in one command: refund, revoke, sweep both keys, read back to 0 (Windows) ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\close-all.ps1 --to <address>          # DRY (exit 2)
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\close-all.ps1 --to <address> --yes    # does it
#
# Run it from an administrator PowerShell. Steps (each prints its raw commands):
#   1. disconnect.ps1                 stop any session
#   2. refund.ps1 --revoke --yes      close what is due, withdraw, then close the grant and revoke the delegate.
#                                     If a close is still in its 2 h wait, it stops with close-wait and the time
#   3. sweep the owner key: for each tDVPN token account, all its tDVPN (Token-2022 transferChecked) and close it
#      (its ~0.002 SOL rent goes to --to) in one transaction; check that none is left; then all SOL but the
#      5000-lamport fee, to --to
#   4. sweep the device key: all SOL but one fee, to --to (signed from the daemon home's key file, read in place)
#   5. reads both balances back and checks 0 SOL and 0 tDVPN
# The sends are built and signed here, like fund-device.ps1: direct\soltx.ps1 (PowerShell only) makes the
# message, checks it against the intended send (W30) and signs it (ed25519); curl.exe sends it to the RPC.
# --to must already hold a tDVPN token account (no-token-account otherwise, before any send).
# The device's user account rent comes back to the device on refund's last withdraw (no channel open or waiting),
# so step 4 sweeps it with the rest.
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'close-all'
. (Join-Path $PSScriptRoot 'lib.ps1')
Invoke-Direct {
  Read-Args @() @('--to')
  $to = [string]$ARG['to']
  Assert-Tool sentinel-dvpn; Assert-Tool curl
  if (-not $to) { Fail $E_USAGE usage '--to <address> is required: where the funds go' (D close-all '--help') none }
  if ($to -notmatch '^[1-9A-HJ-NP-Za-km-z]{32,44}$') { Fail $E_USAGE usage "--to is not a base58 Solana address: $to" (D close-all '--help') none }
  # --to must be a wallet someone can sign for: not a sysvar, not a program, not an off-curve (PDA) address
  if ($to -like 'Sysvar*') { Fail $E_USAGE usage "--to $to is a sysvar, not a wallet" (D close-all '--help') none }
  $onCurve = $false
  try { $onCurve = Test-OnCurve $to } catch { Fail $E_USAGE usage "--to is not a 32-byte address: $to ($($_.Exception.Message))" (D close-all '--help') none }
  if (-not $onCurve) { Fail $E_USAGE usage "--to $to is not a wallet key (off the ed25519 curve: a program-derived account nobody can sign for)" (D close-all '--help') none }
  $ai = Get-Rpc getAccountInfo "[`"$to`",{`"encoding`":`"base64`"}]"
  if ($ai -and $ai.result -and $ai.result.value -and $ai.result.value.executable) { Fail $E_USAGE usage "--to $to is a program, not a wallet" (D close-all '--help') none }
  Assert-Admin

  $ownerKey = Get-OwnerKeyFile
  $deviceKey = Join-Path $DAEMON_HOME "keys\$DEVICE_KEY_NAME.json"
  $FEE = 5000L
  $owner = Get-OwnerAddress
  $device = Get-DeviceAddress
  if ($to -eq $owner -or $to -eq $device) { Fail $E_USAGE usage '--to must be another address, not this box''s own key' (D close-all '--help') none }

  function Get-Bal([string]$a) { return (Read-Json (Invoke-Try none sentinel-dvpn @('wallet', 'balance', '--owner', $a)) 'wallet balance') }
  # Get-TokenAccounts <owner>: one @{ pubkey; program; amount; decimals; lamports } per tDVPN token account it has
  # (a wallet can have several; none: nothing). Call it inside @( ). An RPC that does not answer ends the script
  function Get-TokenAccounts([string]$who) {
    $j = Get-Rpc getTokenAccountsByOwner "[`"$who`",{`"mint`":`"$MINT`"},{`"encoding`":`"jsonParsed`",`"commitment`":`"confirmed`"}]"
    if (-not $j -or -not $j.result -or $j.result.value -isnot [array]) { Fail $E_NETWORK rpc-unavailable "cannot read the token accounts of $who from $NODE_RPC" ('Start-Sleep -Seconds 60; ' + $CMD) none }
    foreach ($v in $j.result.value) {
      $ta = $v.account.data.parsed.info.tokenAmount
      @{ pubkey = [string]$v.pubkey; program = [string]$v.account.owner; amount = [string]$ta.amount; decimals = [string]$ta.decimals; lamports = [long]$v.account.lamports }
    }
  }

  # the tDVPN needs a token account at --to: checked before anything is signed
  if (@(Get-TokenAccounts $owner).Count -and -not @(Get-TokenAccounts $to).Count) {
    Fail $E_OPERATOR no-token-account "$to has no tDVPN token account to receive the owner's tDVPN" (D close-all '--help') none `
      'Nothing was paid. Pass a --to that already holds tDVPN (your funder''s wallet does).'
  }
  $psExe = (Get-Process -Id $PID).Path
  function Invoke-Sub([string]$name, [string[]]$a) {   # one direct\ script in a child PowerShell: its last JSON line
    $r = Invoke-Run $psExe (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $HERE "$name.ps1")) + $a)
    $last = @($r.out -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
    Write-Note $r.out
    try { return ($last | ConvertFrom-Json) } catch { Write-Note "$name.ps1 printed no JSON line: $($_.Exception.Message)"; return $null }
  }

  # --- dry run: everything it would do ---
  if (-not $YES) {
    $rp = Invoke-Sub refund @('--revoke')
    $ob = Get-Bal $owner; $db = Get-Bal $device
    $od = [long]$ob.dvpn_base_units; $ol = [long]$ob.lamports; $dl = [long]$db.lamports
    $rw = if ($rp -and $rp.what) { [string]$rp.what } elseif ($rp -and $rp.next) { [string]$rp.next } else { 'nothing' }
    if ($rp -and $rp.payees) { $script:RENT_HELD = 'refunds: the lamports each closing account holds now, else the amount above'; foreach ($p in @($rp.payees)) { [void]$PAYEES.Add([ordered]@{ role = $p.role; to = $p.to; payer = $p.payer; baseUnits = [long]$p.baseUnits; tdvpn = [string]$p.tdvpn; lamports = [long]$p.lamports; comesBack = $p.comesBack }) } }
    if ($rp -and $rp.feeLamports) { Add-FeeTx ([int]([long]$rp.feeLamports / 5000)) }
    $tas = @(Get-TokenAccounts $owner)
    if ($tas.Count) {   # every token account: transferChecked + closeAccount, its tDVPN and its rent
      $od = 0L; $tr = 0L; foreach ($ta in $tas) { $od += [long]$ta.amount; $tr += $ta.lamports }
      Add-Payee transfer $to $od $tr no owner; Add-FeeTx $tas.Count
    }
    if ($ol -gt 2 * $FEE) { Add-Payee transfer $to 0 ($ol - 2 * $FEE) no owner; Add-FeeTx 1 }
    if ($dl -gt $FEE) { Add-Payee transfer $to 0 ($dl - $FEE) no device; Add-FeeTx 1 }
    $script:FEE_NOTE = 'the SOL sends are the balances read now minus their own fee; step 2''s rent refunds add to them'
    Confirm ("1. disconnect any session; 2. refund + revoke: $rw; 3. send owner $(Format-Tdvpn $od) tDVPN + its token account rent + about $(Format-Sol ($ol - 2 * $FEE)) SOL " +
      "(the SOL after step 2 refunds rent, minus fees) to $to (signed here: soltx.ps1); 4. send device about $(Format-Sol ($dl - $FEE)) SOL to $to; 5. read back to 0. " +
      "If a close is still in its 2 h wait, --yes stops at step 2 (close-wait) before sending anything. Now: owner $od tDVPN base units + $ol lamports, device $dl lamports") `
      (D close-all "--to $to")
  }

  # --- 1 + 2: session, refund, revoke ---
  $d1 = Invoke-Sub disconnect @()
  if (-not $d1 -or -not $d1.ok) {
    Fail $E_OTHER $(if ($d1 -and $d1.code) { [string]$d1.code } else { 'step-failed' }) 'disconnect did not finish' $(if ($d1 -and $d1.next) { [string]$d1.next } else { D disconnect }) refund
  }
  $r1 = Invoke-Sub refund @('--revoke', '--yes')
  if (-not $r1 -or -not $r1.ok) {
    Fail $E_OTHER $(if ($r1 -and $r1.code) { [string]$r1.code } else { 'step-failed' }) 'refund did not finish' $(if ($r1 -and $r1.next) { [string]$r1.next } else { D refund }) refund
  }
  if ($r1.closeAfter) {
    $after = [DateTimeOffset]::Parse([string]$r1.closeAfter, $Inv)
    $wait = [long]($after - [DateTimeOffset]::UtcNow).TotalSeconds + 30; if ($wait -le 0) { $wait = 30 }
    Fail $E_OTHER close-wait "a channel close is still in its wait until $($r1.closeAfter); nothing was swept yet" "Start-Sleep -Seconds $wait; $(D close-all "--to $to --yes")" refund
  }
  $script:MONEY_STATE = 'none'

  # --- 3. owner: all tDVPN (transferChecked) + close its token account (rent to --to), then all SOL ---
  $sigs = [ordered]@{}
  foreach ($ta in @(Get-TokenAccounts $owner)) {
    $dst = $ta.pubkey
    if ([long]$ta.amount -gt 0) {
      $tt = @(Get-TokenAccounts $to) | Select-Object -First 1   # any one of --to's accounts can receive it
      if (-not $tt) { Fail $E_OPERATOR no-token-account "$to has no tDVPN token account to receive $(Format-Tdvpn ([long]$ta.amount)) tDVPN" (D close-all '--help') none `
          "Nothing more was sent. The refund and revoke are done; the tDVPN in $($ta.pubkey) is still on the owner key." }
      $dst = $tt.pubkey
    }
    Send-SolTx $ownerKey $owner none "transferChecked $($ta.amount) base units $($ta.pubkey) -> $dst + closeAccount $($ta.pubkey) (rent to $to)" `
      token @($ta.pubkey, $MINT, $dst, $ta.amount, $ta.decimals, $ta.program, $to)
    Write-Note "swept token account $($ta.pubkey): $TX_SIG"
    $sigs['owner-tdvpn'] = $TX_SIG; Start-Sleep -Seconds 7   # the JSON line carries the last one; stderr has them all
  }
  # before the SOL goes (it pays the fees): no tDVPN token account may be left
  $left = @(Get-TokenAccounts $owner)
  if ($left.Count) {
    Fail $E_OTHER sweep-incomplete "the owner still has a tDVPN token account: $($left[0].pubkey) with $($left[0].amount) base units; its SOL was not sent yet" `
      ('Start-Sleep -Seconds 30; ' + (D close-all "--to $to --yes")) none 'No deposit is open; what is left is still on this box''s keys and a rerun sends it.'
  }
  $ol = [long](Get-Bal $owner).lamports
  if ($ol -gt $FEE) {
    Send-SolTx $ownerKey $owner none "System transfer $($ol - $FEE) lamports $owner -> $to" sol @($to, "$($ol - $FEE)")
    $sigs['owner-sol'] = $TX_SIG; Start-Sleep -Seconds 7
  }

  # --- 4. device: all SOL, signed with the daemon home's key file (admin-only; never copied) ---
  $dl = [long](Get-Bal $device).lamports
  if ($dl -gt $FEE) {
    if (-not (Test-Path -LiteralPath $deviceKey -PathType Leaf)) { Fail $E_OTHER no-device "device key file $deviceKey not found" "Get-ChildItem $(Q (Join-Path $DAEMON_HOME 'keys'))" none }
    Send-SolTx $deviceKey $device none "System transfer $($dl - $FEE) lamports $device -> $to" sol @($to, "$($dl - $FEE)")
    $sigs['device-sol'] = $TX_SIG; Start-Sleep -Seconds 7
  }

  # --- 5. read back ---
  $ob = Get-Bal $owner; $db = Get-Bal $device
  $od = [long]$ob.dvpn_base_units; $ol = [long]$ob.lamports; $dl = [long]$db.lamports
  if ($od -ne 0 -or $ol -ne 0 -or $dl -ne 0) {
    Fail $E_OTHER sweep-incomplete "after the sweep: owner $od tDVPN base units + $ol lamports, device $dl lamports" (D close-all "--to $to --yes") none `
      'No deposit is open; what is left is still on this box''s keys and a rerun sends it.'
  }
  $extra = [ordered]@{ note = 'done: both keys are empty; the box can be deleted (fund-request.ps1 reads the balances back)' }
  foreach ($k in $sigs.Keys) { $extra[$k] = $sigs[$k] }
  $extra['to'] = $to; $extra['owner'] = $owner; $extra['device'] = $device
  $extra['ownerLamports'] = 0; $extra['ownerTdvpn'] = 0; $extra['deviceLamports'] = 0
  Out-Summary close-all (D fund-request) $extra
  exit 0
}

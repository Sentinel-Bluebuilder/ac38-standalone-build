# --- direct\refund.ps1: get unspent escrow back, step by step; safe to run again (Windows) ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\refund.ps1                    # PREVIEW: what is due now, exit 2
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\refund.ps1 --yes              # does it, then says when to run it again
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\refund.ps1 --revoke --yes     # also closes every grant of the owner (this device's,
#       and any left by a lost or replaced device key) + revokes the delegate
#
# The money path (docs/DIRECT-REFERENCE.md, step 8 "Refund"):
#   1. start close  : sentinel-dvpn channel start-close-channel --channel <ch>   (open channels)
#   2. wait         : the program's channel_close_grace_seconds (7200 s = 2 h on devnet), so the node can
#                     still redeem the vouchers you signed
#   3. close        : sentinel-dvpn channel close-channel --channel <ch>; unspent escrow goes to your user
#                     balance; the channel's rent goes back to its rent payer (the device key)
#   4. withdraw     : sentinel-dvpn user withdraw-user-balance; user balance -> your token account
# Signs with the owner key. Do not pass --grant here: the grant is for the device key (ConstraintSeeds 2006).
# Run it from an administrator PowerShell (it reads the device key and the daemon's sessions).
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'refund'
. (Join-Path $PSScriptRoot 'lib.ps1')
Invoke-Direct {
  Read-Args @('--revoke')
  $revoke = [bool]$ARG['revoke']
  Assert-Tool sentinel-dvpn; Assert-Tool curl
  Assert-Admin
  $self = if ($revoke) { D refund '--revoke' } else { D refund }

  $owner = Get-OwnerAddress
  $device = Get-DeviceAddress
  $grace = [long](Read-Json (Invoke-Try none sentinel-dvpn @('program', 'params')) 'program params').channel_close_grace_seconds
  $now = Get-ChainNow   # the chain's clock decides when a close is due, not this box's

  if (Get-ActiveSession none) {
    Fail $E_OTHER session-active 'a session is active; its channel cannot be closed cleanly. It may be another run''s: look before you end it' (D status) none
  }

  # --- plan (read-only) ---
  $chs = @(Read-Json (Invoke-Try none sentinel-dvpn @('channel', 'search', '--owner', $owner)) 'channel search' | Where-Object { $_ })
  $toStart = @($chs | Where-Object { $_.value.status -eq 0 } | ForEach-Object { [string]$_.address })
  $due = @($chs | Where-Object { $_.value.status -eq 1 -and ([long]$_.value.close_started_at + $grace) -le $now })
  $toClose = @($due | ForEach-Object { [string]$_.address })
  $waits = @($chs | Where-Object { $_.value.status -eq 1 -and ([long]$_.value.close_started_at + $grace) -gt $now } | ForEach-Object { [long]$_.value.close_started_at + $grace })
  $waiting = if ($waits.Count) { ($waits | Measure-Object -Minimum).Minimum } else { 0 }
  $escrowStart = [long](@($chs | Where-Object { $_.value.status -eq 0 } | ForEach-Object { [long]$_.value.escrow - [long]$_.value.redeemed }) | Measure-Object -Sum).Sum
  $escrowClose = [long](@($due | ForEach-Object { [long]$_.value.escrow - [long]$_.value.redeemed }) | Measure-Object -Sum).Sum
  function Get-UserBalance([string]$m) {
    $u = @(Read-Json (Invoke-Try $m sentinel-dvpn @('user', 'search', '--owner', $owner)) 'user search' $m | Where-Object { $_ })
    if ($u.Count -and $null -ne $u[0].value.balance) { return [long]$u[0].value.balance }
    return 0L
  }
  $bal = Get-UserBalance none
  # every grant the owner gave, not only this device's: an old device's grant would keep its permission and its rent
  $grants = @()
  $userAcct = [string](@(Read-Json (Invoke-Try none sentinel-dvpn @('user', 'search', '--owner', $owner)) 'user search' | Where-Object { $_ }) | Select-Object -First 1).address
  if ($revoke) { $grants = @(Read-Json (Invoke-Try none sentinel-dvpn @('grant', 'search', '--granter', $owner)) 'grant search' | Where-Object { $_ -and $_.address }) }

  $waitUntil = if ($toStart.Count) { $now + $grace } else { 0 }
  if ($waiting -gt 0 -and ($waitUntil -eq 0 -or $waiting -lt $waitUntil)) { $waitUntil = $waiting }   # the earliest due

  # the success line while a close is still in its wait: next sleeps until the EARLIEST due (chain clock + 5 s)
  function Out-WaitLine {
    $when = [DateTimeOffset]::FromUnixTimeSeconds($waitUntil).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv)
    $list = @($chs | Where-Object { $_.value.status -le 1 } | ForEach-Object {
        $t = if ($_.value.status -eq 1) { [long]$_.value.close_started_at } else { $now }
        [ordered]@{ channel = [string]$_.address; closeAfter = [DateTimeOffset]::FromUnixTimeSeconds($t + $grace).UtcDateTime.ToString('yyyy-MM-ddTHH:mm:ssZ', $Inv) } })
    $n = $waitUntil - (Get-ChainNow) + 5; if ($n -le 5) { $n = 5 }
    Out-Summary refund "Start-Sleep -Seconds $n; $self --yes" ([ordered]@{ closeAfter = $when; channels = @($list); userBalance = $bal })
    exit 0
  }

  $what = ''
  foreach ($c in $toStart) { $what += "start close $c; " }
  foreach ($c in $toClose) { $what += "close $c; " }
  if ($toStart.Count) { $what += "(up to $escrowStart base units come back after the 2 h wait) " }
  if ($toClose.Count) { $what += "(up to $escrowClose base units move to your user balance, minus what the node redeems) " }
  if ($bal -gt 0 -or $toClose.Count) { $what += 'withdraw user balance to your wallet; ' }
  if ($revoke -and $waitUntil -eq 0) {
    if (-not $grants.Count) { $what += 'no grant to close; ' }
    foreach ($g in $grants) {
      $to = if ($g.value.grantee) { [string]$g.value.grantee } else { 'unknown' }
      $what += "close grant $($g.address) ($(if ($to -ceq $device) { 'this device' } else { "another device: $to" }); rent back to owner); "
    }
    $what += 'revoke delegate; '
  }

  if (-not $what) {
    if ($waitUntil -gt 0) { Out-WaitLine }
    Out-Summary refund (D connect) ([ordered]@{ note = 'done: nothing left locked'; userBalance = $bal })
    exit 0
  }
  # who gets what back, and the fees: rent as each closing account holds it now, else today's rent (Read-Rent)
  Read-Rent
  $script:RENT_HELD = 'refunds: the lamports each closing account holds now (getBalance), else the amount above'
  Add-FeeTx $toStart.Count; Add-FeeTx $toClose.Count   # one start-close-channel / close-channel each, signed by the owner
  if ($toClose.Count) {
    Add-Payee refund $owner $escrowClose 0 unspent-part program
    Add-Payee refund $device 0 ([long](@($toClose | ForEach-Object { Get-HeldRent $_ $RENT_CHANNEL }) | Measure-Object -Sum).Sum) yes program
  }
  if ($bal -gt 0 -or $toClose.Count) { Add-FeeTx 1 }   # withdraw-user-balance
  if ($bal -gt 0) { Add-Payee refund $owner $bal 0 yes program }
  # the last withdraw (no channel left open or waiting) closes the user account: its rent goes to the device
  if ($userAcct -and ($bal -gt 0 -or $toClose.Count) -and -not $toStart.Count -and -not $waits.Count) { Add-Payee refund $device 0 (Get-HeldRent $userAcct $RENT_USER) yes program }
  if ($revoke -and $waitUntil -eq 0) {
    Add-FeeTx ($grants.Count + 1)   # one grant close-grant each + wallet revoke-delegate
    if ($grants.Count) { Add-Payee refund $owner 0 ([long](@($grants | ForEach-Object { Get-HeldRent ([string]$_.address) $RENT_GRANT }) | Measure-Object -Sum).Sum) yes program }
  }
  if ($toStart.Count) { $script:FEE_NOTE = "starting a close returns nothing yet: up to $escrowStart base units come back on the run after the 2 h wait" }
  Confirm $what $self
  $script:MONEY_STATE = 'refund'   # a stop from here leaves deposits closing or in the user balance: run refund.ps1 again

  # --- do it (7 s between transactions of one wallet) ---
  foreach ($c in $toStart) { Write-Err (Invoke-Try refund sentinel-dvpn @('channel', 'start-close-channel', '--channel', $c)); Start-Sleep -Seconds 7 }
  foreach ($c in $toClose) { Write-Err (Invoke-Try refund sentinel-dvpn @('channel', 'close-channel', '--channel', $c)); Start-Sleep -Seconds 7 }
  if ($toStart.Count) {
    # the chain stamps close_started_at at the start transaction's block time: read the real ones
    $now = Get-ChainNow
    $chs = @(Read-Json (Invoke-Try refund sentinel-dvpn @('channel', 'search', '--owner', $owner)) 'channel search' refund | Where-Object { $_ })
    $ws = @($chs | Where-Object { $_.value.status -le 1 } | ForEach-Object { $(if ($_.value.status -eq 1) { [long]$_.value.close_started_at } else { $now }) + $grace } | Where-Object { $_ -gt $now })
    $waitUntil = if ($ws.Count) { ($ws | Measure-Object -Minimum).Minimum } else { 0 }
  }
  $bal = Get-UserBalance none
  if ($bal -gt 0) {
    Write-Err (Invoke-Try refund sentinel-dvpn @('user', 'withdraw-user-balance'))
    $bal = 0L
    Start-Sleep -Seconds 7
  }
  if ($waitUntil -gt 0) { Out-WaitLine }

  if ($revoke) {
    foreach ($g in $grants) { Write-Err (Invoke-Try none sentinel-dvpn @('grant', 'close-grant', '--grant', [string]$g.address)); Start-Sleep -Seconds 7 }
    Write-Err (Invoke-Try none sentinel-dvpn @('wallet', 'revoke-delegate'))
  }
  $w = Read-Json (Invoke-Try none sentinel-dvpn @('wallet', 'balance')) 'wallet balance'
  Out-Summary refund (D connect) ([ordered]@{ note = 'done: nothing left locked'; dvpn_base_units = $w.dvpn_base_units; lamports = $w.lamports })
  exit 0
}

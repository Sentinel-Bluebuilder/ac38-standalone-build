# --- direct\fund-request.ps1: print the one funding message to send, then read both balances back (Windows) ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\fund-request.ps1           # message + balances
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\fund-request.ps1 --wait    # also waits (up to 30 min)
#
# Run it from an administrator PowerShell (the device key lives in the admin-only daemon home).
# Two addresses need money, and you ask for both in ONE message:
#   owner  (your wallet key):  tDVPN to spend + about 0.01 SOL for the grant / user / delegate rent
#   device (the daemon's key): about 0.03 SOL; it pays every transaction fee and the channel rent.
#                              That rent comes back to the device when the channel closes.
# Market numbers come from the live nodes of PROTOCOL (default wireguard).
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'fund-request'
. (Join-Path $PSScriptRoot 'lib.ps1')
Invoke-Direct {
  Read-Args @('--wait')
  Assert-Plan   # the same settings and checks as connect.ps1
  Assert-Tool sentinel-dvpn; Assert-Tool curl
  Assert-Admin

  # minimum = the deposit connect.ps1's preview shows in this environment (NODE, MAX_PRICE, ESCROW, UNITS, PROTOCOL);
  # ask = two deposits, at p75 or the planned price, whichever is higher. MIN_DVPN / WANT_DVPN set them outright
  $nodes = @(Read-Json (Invoke-Try none sentinel-dvpn @('node', 'search', '--service', $PROTOCOL, '--live')) 'node search' | Where-Object { $_ })
  $mk = Get-Market $nodes
  $plan = Get-PlannedDeposit $nodes $mk
  $ask = if ($env:ESCROW) { $plan.deposit } else { [Math]::Max([long]$mk.P75, $plan.price) * [long]$UNITS }
  $wantDvpn = if ($env:WANT_DVPN) { [long]$env:WANT_DVPN } else { 2 * $ask }
  $minDvpn = if ($env:MIN_DVPN) { [long]$env:MIN_DVPN } else { $plan.deposit }
  Write-Note "market: $($mk.N) $PROTOCOL nodes, p75 $(Format-Tdvpn $mk.P75) tDVPN/GB; ask $(Format-Tdvpn $wantDvpn) tDVPN, minimum $(Format-Tdvpn $minDvpn) tDVPN ($(if ($env:MIN_DVPN) { 'MIN_DVPN' } else { "one deposit; the node's price is $(Format-Tdvpn $plan.price) tDVPN/GB, $UNITS GB" }))"
  $carryEnv = if ($CARRY_ENV) { "$CARRY_ENV; " } else { '' }   # connect must run with the settings this minimum was counted for
  $minOwnerSol = if ($env:MIN_OWNER_SOL) { [long]$env:MIN_OWNER_SOL } else { 5000000L }
  $minDeviceSol = if ($env:MIN_DEVICE_SOL) { [long]$env:MIN_DEVICE_SOL } else { 10000000L }

  $owner = Get-OwnerAddress
  $device = Get-DeviceAddress

  [Console]::Out.WriteLine(@"
---- send this to whoever funds you ----
Please fund my Sentinel devnet client (Solana devnet):
  owner  $owner : $(Format-Tdvpn $wantDvpn) tDVPN (mint $MINT) + 0.01 SOL
  device $device : 0.03 SOL
----------------------------------------
Read back with plain JSON-RPC (lamports):
  curl.exe -s $NODE_RPC -H "content-type: application/json" -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getBalance\",\"params\":[\"$owner\"]}'
  curl.exe -s $NODE_RPC -H "content-type: application/json" -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getBalance\",\"params\":[\"$device\"]}'
"@)

  $script:bal = @{}
  function Test-Funded {
    $o = Read-Json (Invoke-Try none sentinel-dvpn @('wallet', 'balance', '--owner', $owner)) 'wallet balance'
    $d = Read-Json (Invoke-Try none sentinel-dvpn @('wallet', 'balance', '--owner', $device)) 'wallet balance'
    foreach ($n in $o.dvpn_base_units, $o.lamports, $d.lamports) {
      if ("$n" -notmatch '^[0-9]+$') { Fail $E_NETWORK rpc-unavailable "could not read the balances (got owner '$(ConvertTo-JLine $o)', device '$(ConvertTo-JLine $d)')" ('Start-Sleep -Seconds 60; ' + $CMD) none }
    }
    $script:bal = @{ od = [long]$o.dvpn_base_units; ol = [long]$o.lamports; dl = [long]$d.lamports }
    Write-Note "owner $owner -> dvpn_base_units=$($bal.od) lamports=$($bal.ol); device $device -> lamports=$($bal.dl)"
    return ($bal.od -ge $minDvpn -and $bal.ol -ge $minOwnerSol -and $bal.dl -ge $minDeviceSol)
  }
  $funded = [ordered]@{ then = (Get-Carry ($carryEnv + (D connect '--yes'))); owner = $owner; device = $device; funded = $true }
  if (Test-Funded) { Out-Summary fund-request ($carryEnv + (D connect)) $funded; exit 0 }
  if ($ARG['wait']) {
    for ($i = 0; $i -lt 60; $i++) {
      Start-Sleep -Seconds 30
      if (Test-Funded) { Out-Summary fund-request ($carryEnv + (D connect)) $funded; exit 0 }
    }
  }
  # the owner alone holds enough tDVPN and SOL for both keys: move the device's share yourself
  $next = $carryEnv + (D fund-request '--wait')
  $small = ''
  # less than the planned deposit, but at least the node's first 100 MB block: a smaller first deposit works now,
  # instead of waiting for money that may never come. Not with --wait, MIN_DVPN or ESCROW: those were chosen. The SOL must
  # be there: both minimums met, or a short device (0 on a new install) whose share the owner can cover: the next run
  # then names fund-device.ps1
  $block = [long][Math]::Floor(($plan.price + 9) / 10)
  if (-not $ARG['wait'] -and -not $env:MIN_DVPN -and -not $env:ESCROW -and $block -gt 0 -and $bal.od -ge $block -and $bal.od -lt $minDvpn -and $bal.ol -ge $minOwnerSol -and ($bal.dl -ge $minDeviceSol -or $bal.ol -ge ($minOwnerSol + 20000000 + 5000))) {
    $next = (SetEnv ESCROW "$block") + '; ' + $carryEnv + (D fund-request)
    $small = "; that is enough for a small first deposit: ESCROW=$block base units ($(Format-Tdvpn $block) tDVPN, the node's first 100 MB block)"
  }
  if ($bal.od -ge $minDvpn -and $bal.dl -lt $minDeviceSol -and $bal.ol -ge ($minOwnerSol + 20000000 + 5000)) { $next = $carryEnv + (Then (D fund-device '--sol 0.02 --yes') (D fund-request)) }
  Write-Note "error: not funded yet"
  Out-Line ([ordered]@{ ok = $false; step = 'fund-request'; code = 'not-funded'; money = 'none'; moneyNote = 'Nothing was paid.'
      error = "owner $($bal.od) tDVPN base units + $($bal.ol) lamports (minimum $minDvpn + $minOwnerSol), device $($bal.dl) lamports (wants $minDeviceSol)$small"
      owner = $owner; device = $device; funded = $false; next = (Get-Carry $next) })
  exit $E_OPERATOR
}

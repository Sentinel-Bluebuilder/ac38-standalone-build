# --- direct\windows\ci\rescue-device.ps1: a run that died before close-all finished: device SOL -> owner key ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\windows\ci\rescue-device.ps1   # repo root, admin
#
# The runner (and the daemon's device key with it) is gone when the job ends. If close-all did not sweep the
# device, its SOL would be lost (a cancelled run lost 0.0283 devnet SOL this way). This sends all of it, less one
# 5000-lamport fee, to the OWNER key, which can recover it later from any box (close-all / refund with the owner
# key). It signs only that one System transfer, with lib.ps1's Send-SolTx (decode-and-compare before signing),
# from the device key file in the admin-only daemon home. tDVPN in open channels is not touched: refund.ps1 with
# the owner key gets it. After a finished close-all the device holds at most dust, so this sends nothing.
# Balances are read from parsed RPC fields (getBalance .result.value), never by matching text.
# Last stdout line: one JSON object, as every direct\ script. Exit 0 also when there was nothing to send.
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'rescue-device'
. (Join-Path $PSScriptRoot '..\..\lib.ps1')
Invoke-Direct {
  Assert-Tool sentinel-dvpn; Assert-Tool curl
  $FEE = 5000L
  $owner = Get-OwnerAddress
  $device = Get-DeviceAddress
  $deviceKey = Join-Path $DAEMON_HOME "keys\$DEVICE_KEY_NAME.json"
  $dl = Get-Lamports $device
  if ($null -eq $dl) { Fail $E_NETWORK rpc-unavailable "cannot read the device balance ($device) from $NODE_RPC" ('Start-Sleep -Seconds 30; ' + $CMD) none }
  if ($dl -le $FEE) {
    Write-Note "device $device holds $dl lamports (fee $FEE): nothing to send"
    Out-Summary rescue-device (D fund-request) ([ordered]@{ note = "device holds $dl lamports: nothing to send"; device = $device; owner = $owner; sentLamports = 0 })
    exit 0
  }
  if (-not (Test-Path -LiteralPath $deviceKey)) { Fail $E_OTHER no-device "the device key $deviceKey is not here: its $dl lamports cannot be sent" "Get-Item $(Q $deviceKey)" none }
  $send = $dl - $FEE   # all of it: a System account at 0 lamports is simply closed, so no rent-exempt rest is needed
  Write-Note "device $device`: $dl lamports; sending $send to owner $owner"
  Send-SolTx $deviceKey $device unclear "System transfer $send lamports $device -> $owner (rescue)" sol @($owner, "$send")
  $after = Get-Lamports $device
  Out-Summary rescue-device (D fund-request) ([ordered]@{ note = 'device SOL sent back to the owner key; tDVPN in open channels comes back with refund.ps1 from the owner key'; device = $device; owner = $owner; sentLamports = $send; deviceLamportsAfter = $after; signature = $TX_SIG })
  exit 0
}

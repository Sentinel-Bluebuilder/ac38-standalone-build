# --- direct\fund-device.ps1: send SOL from your owner key to the daemon's device key (Windows) ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\fund-device.ps1                   # PREVIEW (exit 2)
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\fund-device.ps1 --sol 0.02 --yes
#
# The device key pays every daemon fee and the channel rent (about 0.0011 SOL per new channel on devnet now; the rent comes back
# to the device when the channel closes). The upstream tools have no SOL transfer, so this script builds one
# plain System Program transfer itself (direct\soltx.ps1, PowerShell only: base58, the message bytes and the
# ed25519 signature; nothing is downloaded). Before signing it decodes the message from its bytes and compares
# it with the intended send and the preview's payee (W30), and it sends only to the device address the daemon
# itself reports. Run it from an administrator PowerShell (the device key lives in the admin-only daemon home).
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'fund-device'
. (Join-Path $PSScriptRoot 'lib.ps1')
Invoke-Direct {
  Read-Args @() @('--sol')
  $sol = if ($ARG['sol']) { $ARG['sol'] } else { '0.02' }
  Assert-Tool sentinel-dvpn; Assert-Tool curl
  $lamports = 0L
  $v = [decimal]0
  if (-not [decimal]::TryParse($sol, [Globalization.NumberStyles]::AllowDecimalPoint, $Inv, [ref]$v) -or $v -le 0 -or $v -gt 1) {
    Fail $E_USAGE usage "--sol must be a number above 0 and at most 1 (got $sol)" (D fund-device '--sol 0.02') none
  }
  $lamports = [long]($v * 1000000000)
  Assert-Admin

  $owner = Get-OwnerAddress   # keyfile-missing, no-wallet and insecure-key (--yes) come first
  $okf = Get-OwnerKeyFile
  if (-not (Test-Path -LiteralPath $okf -PathType Leaf)) {
    Fail $E_OPERATOR no-wallet "owner key file $okf not readable: this script signs with that file" ((SetEnv KEYFILE 'C:\path\to\your-key.json') + '; ' + (D install)) none
  }
  $device = Get-DeviceAddress
  $ob = Get-Lamports $owner; $db = Get-Lamports $device
  if ($null -eq $ob) { Fail $E_NETWORK rpc-unavailable "cannot read the owner balance from $NODE_RPC" ('Start-Sleep -Seconds 60; ' + $CMD) none }
  Write-Note "owner $owner`: $ob lamports; device $device`: $(if ($null -ne $db) { $db } else { '?' }) lamports"
  $need = $lamports + 5000
  if ($ob -lt $need) { Fail $E_OPERATOR not-funded "the owner has $ob lamports, needs $need ($lamports + 5000 fee)" (D fund-request) none }

  Add-Payee transfer $device 0 $lamports yours owner
  Add-FeeTx 1   # one System Program transfer, signed by the owner
  $script:FEE_NOTE = 'the device is your own key; it spends this SOL on fees and rent'
  Confirm "send $lamports lamports ($sol SOL) from owner $owner to device $device (fee 5000 lamports)" (D fund-device "--sol $sol")

  $script:PREVIEW_CHECK = $true   # W30: the signed transfer must equal the preview's payee (to, lamports)
  Send-SolTx $okf $owner unclear "System transfer $lamports lamports $owner -> $device" sol @($device, "$lamports")
  $db2 = Get-Lamports $device
  Out-Summary fund-device (Get-ConnectNext) ([ordered]@{ then = (Get-ConnectNext '--yes'); signature = $TX_SIG; lamports = $lamports; device = $device; deviceLamports = $db2 })
  exit 0
}

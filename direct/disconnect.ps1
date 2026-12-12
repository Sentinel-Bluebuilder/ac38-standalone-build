# --- direct\disconnect.ps1: stop the active session and remove the route exceptions (Windows) ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\disconnect.ps1    # signs nothing on chain, no --yes
#
# Run it from an administrator PowerShell (the daemon pipe and route.exe are admin-only).
# Stopping a session does NOT close its channel: the unspent escrow stays locked in the channel until
# refund.ps1 (start close, wait 2 h, close, withdraw). You can reconnect to the same node and keep spending
# from it with connect.ps1.
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'disconnect'
. (Join-Path $PSScriptRoot 'lib.ps1')
Invoke-Direct {
  Read-Args
  $script:MONEY_STATE = 'refund'   # stopping keeps the channel deposit: refund.ps1 returns it
  Assert-Tool sentinel-dvpn; Assert-Tool curl
  Assert-Admin

  $session = ''; $spent = 0L
  $s = Get-ActiveSession none
  if ($s) {
    $session = [string]$s.id
    $out = Invoke-Dclient none @('stop', '--instance', $INSTANCE, $session)
    Write-Note $out
    try { $o = $out | ConvertFrom-Json; if ($null -ne $o.session.spent) { $spent = [long]$o.session.spent } }
    catch { Write-Note "client stop answered non-JSON; spent read as 0: $($_.Exception.Message)" }
  } else {
    Write-Note 'no active session'
  }
  Remove-HostRoutes

  Start-Sleep -Seconds 2
  $ip = Get-PublicIp 10
  $ad = Get-TunnelAdapter
  if ($ad) {
    Fail $E_OTHER tunnel-closing "interface $($ad.Name) is still up after stop" "Restart-Service -Name '$SERVICE'" refund `
      "No new money was spent ($spent base units used so far); the unused escrow is still held: $(D refund '--yes') returns it."
  }
  Out-Summary disconnect (D refund) ([ordered]@{ alternatives = @((Get-Carry (D connect))); note = 'refund.ps1 gets the unspent escrow back; connect.ps1 starts a new session; spent is measured use: the node may collect up to the 100 MB blocks already signed'
      session = $session; spent = $spent; ip = $ip; tunnel = 'down' })
  exit 0
}

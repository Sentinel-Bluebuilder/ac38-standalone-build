# --- direct\status.ps1: is a session connected on this box? Look only (Windows) ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\status.ps1    # signs nothing, sends nothing, pays nothing
#
# Reads the daemon's own session list (sentinel-dvpn client sessions, a read-only query over the daemon's named
# pipe: an administrator PowerShell, or a member of the sentinel-dvpn group) and, when a session is active, this
# box's public IP (through the session's SOCKS port for V2Ray/Xray). It never stops, starts or changes anything.
# The last stdout line is JSON:
#   {"ok":true,"step":"status","connected":true|false,"session":...|null,"node":...|null,"protocol":...|null,
#    "channel":...|null,"exitIp":...|null,"next":...|null,"onlyIf":...}
# next is null when nothing is connected. When a session is active, next is disconnect.ps1 followed by
# "# only if this run started the session": a session this run did not start belongs to someone else.
# Exit: 0 an answer (connected or not) - 1 the daemon cannot be read (daemon-unavailable), or a session is active but
# this box's traffic does not go through it (tunnel-failed) - 3 usage.
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'status'
. (Join-Path $PSScriptRoot 'lib.ps1')
Invoke-Direct {
  Read-Args
  if ($YES) { Fail $E_USAGE usage 'status.ps1 only looks: it signs nothing, so it takes no --yes' (D status) none }
  Assert-Tool sentinel-dvpn; Assert-Tool curl

  if (-not (Test-DaemonRunning)) {
    Fail $E_OTHER daemon-unavailable "the daemon $SERVICE is not running, so its sessions cannot be read" "sc.exe start '$SERVICE'" none
  }
  $raw = Invoke-Dclient none @('sessions', '--instance', $INSTANCE)
  try { $j = $raw | ConvertFrom-Json }
  catch { Fail $E_OTHER daemon-unavailable "the daemon answered the session list with something that is not JSON: $(Get-Squash $raw 200)" "Restart-Service -Name '$SERVICE'" none }
  $s = @($j.sessions) | Where-Object { $_ -and $_.status -eq 'active' } | Select-Object -First 1

  if (-not $s) {
    Out-Line ([ordered]@{ ok = $true; step = 'status'; connected = $false; session = $null; node = $null; protocol = $null; channel = $null
        exitIp = $null; next = $null; onlyIf = "nothing is connected on instance $INSTANCE" })
    exit 0
  }
  $proxy = "$($s.proxy_endpoint)$($s.proxyEndpoint)"
  # a proxy session: the exit IP is what goes through the proxy, read whatever the direct read gave
  $ip = if ($proxy) { Get-PublicIp 10 $proxy } else { Get-PublicIp 10 }
  Assert-SessionTunnel $s $ip $proxy
  function Jv($v) { if ($v -and "$v" -ne 'unknown') { return "$v" } return $null }
  Out-Line ([ordered]@{ ok = $true; step = 'status'; connected = $true; session = (Jv $s.id); node = (Jv $s.node); protocol = (Jv $s.service)
      channel = (Jv $s.channel); exitIp = (Jv $ip); next = ((Get-Carry (D disconnect)) + '  # only if this run started the session')
      onlyIf = 'this run started the session; one it did not start belongs to someone else: leave it' })
  exit 0
}

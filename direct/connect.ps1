# --- direct\connect.ps1: connect through a Sentinel node with the CLI and our daemon only (Windows) ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\connect.ps1          # PREVIEW: what it would sign, exit 2
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\connect.ps1 --yes    # does it (or $env:YES='1')
#   $env:PROTOCOL='v2ray'; powershell -NoProfile -ExecutionPolicy Bypass -File direct\connect.ps1 --yes
#
# Run it from an administrator PowerShell (the daemon pipe and route.exe are admin-only).
# Steps (each raw command is printed before it runs):
#   1. grant: the daemon's device key may spend for your owner key only through an on-chain grant. If none
#      exists, opens one capped at ALLOWANCE (default 10 deposits at the picked node's price) and approves the
#      same amount as the token delegate. The cap is the most the device can ever lock in channels
#   2. node: NODE, or the cheapest live node of PROTOCOL (wireguard, amneziawg, openvpn, v2ray, xray, hysteria2;
#      default wireguard) at or below the price cap: MAX_PRICE (tDVPN/GB), else p75 of the live nodes
#      (50 tDVPN/GB when fewer than 3). Above the cap: price-cap (exit 4). The protocol's program must be
#      installed (protocol-missing, exit 3, before anything is signed)
#   3. route exceptions: the node's own IP and every remote-session client of this box (SSH, RDP, WinRM)
#      go via the normal gateway (route add <ip> mask 255.255.255.255 <gateway>), so the tunnel never cuts them
#   4. client start: reuses your open channel to that node, else opens a new one with ESCROW (default the node
#      price x UNITS, UNITS=1 GB). Always passed: the config default is 1000 tDVPN
#   5. checks the exit IP (through the session's SOCKS port when it has one) and whether the whole device uses the
#      session (systemWide: V2Ray and Xray too make a tunnel adapter on Windows), and prints
#      {"ok","exitIp","protocol","next",...}
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'connect'
. (Join-Path $PSScriptRoot 'lib.ps1')
Invoke-Direct {
  Read-Args
  Assert-Plan
  Assert-Tool sentinel-dvpn; Assert-Tool curl
  Assert-Admin
  Assert-Protocol

  $PERMISSIONS = '788529152'                       # 0x2f000000: the client permissions the daemon's doctor asks for
  $ANY_TARGET = '11111111111111111111111111111111'
  $units = [long]$UNITS
  $self = if ($CARRY_ENV) { "$CARRY_ENV; " + (D connect) } else { D connect }   # the --yes run pays exactly the plan shown

  $owner = Get-OwnerAddress
  $device = Get-DeviceAddress
  # The daemon deposits from the tokens of the owner in ITS config, whatever key signs here. With another key this run
  # would sign a grant that the daemon never uses: refused before the preview, and so before anything is signed.
  # Only here: refund, disconnect, status and close-all must keep working in that state
  $instOwner = Get-InstanceOwner 'nothing was signed'
  if (-not $instOwner) { Fail $E_OTHER install-failed "cannot read the owner of instance $INSTANCE from $INSTANCE_CFG (no such file); nothing was signed" (D install) none }
  # the CLI signs with its own key file and does not read OWNER_KEYFILE: another key there is refused, not ignored
  $signer = $owner
  if ($env:OWNER_KEYFILE) {
    try { $signer = Get-KeyFileAddress $env:OWNER_KEYFILE }
    catch { Fail $E_USAGE usage "OWNER_KEYFILE=$env:OWNER_KEYFILE is not a 64-number Solana keypair array; nothing was signed" "(Get-Item $(Q $env:OWNER_KEYFILE)).Length" none }
  }
  foreach ($k in $signer, $owner) {
    if ($k -cne $instOwner) { Fail $E_OTHER wrong-account "instance $INSTANCE ($INSTANCE_CFG) belongs to owner $instOwner, but your key is $k; nothing was signed. Put the key file of $instOwner back at $OWNER_KEY_DEFAULT" 'sentinel-dvpn key show owner' none }
  }

  # --- plan (read-only) ---
  $sj = Get-ActiveSession none
  if ($sj) {   # already connected: nothing to do, nothing signed (ok, not a failure)
    $proxy = "$($sj.proxy_endpoint)$($sj.proxyEndpoint)"
    $exitIp = Get-PublicIp 10 $proxy
    Assert-SessionTunnel $sj $exitIp $proxy
    $gw = Get-DefaultRoute
    Out-Summary connect (D disconnect) ([ordered]@{ alreadyConnected = $true; note = "session $($sj.id) was already active; nothing was signed"
        systemWide = (Test-SystemWide $(if ($gw) { @([int]$gw.ifIndex) } else { @() })); exitIp = $exitIp; beforeIp = ''; nodeIp = ''; node = [string]$sj.node; session = [string]$sj.id; channel = [string]$sj.channel; protocol = [string]$sj.service })
    exit 0
  }

  # market: cap = MAX_PRICE, else p75 of the live nodes of PROTOCOL (50 tDVPN/GB when < 3), never below ALLOWANCE / 10
  # per unit; escrow = node price x UNITS; grant cap = 10 escrows
  $nodes = @(Read-Json (Invoke-Try none sentinel-dvpn @('node', 'search', '--service', $PROTOCOL, '--live')) 'node search' | Where-Object { $_ })
  $mk = Get-Market $nodes
  $priceCap = Get-PriceCap $mk
  Write-Note "market: $($mk.N) $PROTOCOL nodes, p50 $(Format-Tdvpn $mk.P50) / p75 $(Format-Tdvpn $mk.P75) tDVPN/GB; cap $(Format-Tdvpn $priceCap) tDVPN/GB x $units GB"

  $grants = @(Read-Json (Invoke-Try none sentinel-dvpn @('grant', 'search', '--granter', $owner, '--grantee', $device)) 'grant search' | Where-Object { $_ })
  $script:GRANT = if ($grants.Count) { [string]$grants[0].address } else { '' }
  $script:LEFT = ''
  if ($GRANT) { $script:LEFT = [string](Read-Json (Invoke-Try none sentinel-dvpn @('grant', 'show', $GRANT)) 'grant show').value.allowance }

  $node = $env:NODE
  if (-not $node) {
    if (-not $nodes.Count) {
      # no-nodes, per protocol: next names a protocol that has live nodes (read only, nothing signed)
      $other = ''
      foreach ($p in $PROTOCOLS) {
        if ($p -eq $PROTOCOL) { continue }
        $r = Invoke-Native sentinel-dvpn @('node', 'search', '--service', $p, '--live')
        if ($r.code -eq 0) { try { if (@(ConvertFrom-JsonList $r.out | Where-Object { $_ }).Count) { $other = $p; break } } catch { Write-Note "node search $p`: not JSON" } }
      }
      $nx = if ($other) { (SetEnv PROTOCOL $other) + '; ' + (D connect) } else { 'Start-Sleep -Seconds 60; ' + $CMD }
      Fail $E_OTHER no-nodes "no live $PROTOCOL node found$(if ($other) { "; $other has live nodes" })" $nx none
    }
    # a node's protocols mask can list several; client start has no protocol flag, so on such a node the NODE picks the
    # protocol. Single-protocol nodes come first; a multi-protocol node only when none of those is at or under the cap
    $pick = Get-Pick $nodes $priceCap
    if ($pick -and -not $pick.single) { Write-Note "warning: no single-protocol $PROTOCOL node at or under the cap; $($pick.address) lists several protocols and picks one itself (checked after start: protocol-mismatch)" }
    if (-not $pick) {
      $low = (@($nodes | ForEach-Object { Get-Price $_ } | Where-Object { $null -ne $_ } | Measure-Object -Minimum)).Minimum
      Fail $E_OPERATOR price-cap "cheapest $PROTOCOL node above the cap: $(Format-Tdvpn $low) tDVPN/GB (cap $(Format-Tdvpn $priceCap)); set MAX_PRICE=$(Format-Tdvpn $low)" `
        ((SetEnv MAX_PRICE (Format-Tdvpn $low)) + '; ' + (D connect)) none
    }
    $node = $pick.address
  }
  $nodej = Read-Json (Invoke-Try none sentinel-dvpn @('node', 'show', $node)) 'node show'
  if (-not (Test-SingleProtocol $nodej)) { Write-Note "warning: node $node lists several protocols (mask $($nodej.value.protocols)); it picks one itself (checked after start: protocol-mismatch)" }
  $uri = [string]$nodej.value.uri
  $price = Get-Price $nodej
  if ($null -eq $price) { Fail $E_OTHER node-gone "node $node has no price in its account" ((Unset NODE) + '; ' + (D connect)) none }
  if ($price -gt $priceCap) {
    Fail $E_OPERATOR price-cap "node $node costs $(Format-Tdvpn $price) tDVPN/GB, above the cap $(Format-Tdvpn $priceCap); set MAX_PRICE=$(Format-Tdvpn $price)" `
      ((SetEnv MAX_PRICE (Format-Tdvpn $price)) + '; ' + (SetEnv NODE $node) + '; ' + (D connect)) none
  }
  # escrow-too-small: the node takes its first block (100 MB = a tenth of the GB price) at connect
  $minEscrow = [long][Math]::Floor(($price + 9) / 10)
  if ($env:ESCROW -and [long]$env:ESCROW -lt $minEscrow) {
    Fail $E_USAGE escrow-too-small "ESCROW=$env:ESCROW base units is below this node's first 100 MB block, $minEscrow base units ($(Format-Tdvpn $minEscrow) tDVPN at $(Format-Tdvpn $price) tDVPN/GB); nothing was signed" `
      ((SetEnv ESCROW "$minEscrow") + '; ' + (SetEnv NODE $node) + '; ' + (D connect)) none
  }
  $escrow = if ($env:ESCROW) { [long]$env:ESCROW } else { $price * $units }
  $allowance = if ($env:ALLOWANCE) { [long]$env:ALLOWANCE } else { 10 * $escrow }   # default grant cap: 10 deposits at this price
  if (-not $LEFT) { $script:LEFT = "$allowance" }
  Write-Note "grant cap $(Format-Tdvpn $allowance) tDVPN ($(if ($GRANT) { "grant $GRANT has $(Format-Tdvpn ([long]$LEFT)) left" } else { "new grant: $(Get-DepositRoom $allowance $escrow); ALLOWANCE=<base units> sets another" }))"
  $hostName = ($uri -replace '^https?://', '' -replace '/.*$', '' -replace ':[0-9]+$', '')
  $nodeIp = ''
  if ($hostName -match '^([0-9]{1,3}\.){3}[0-9]{1,3}$') { $nodeIp = $hostName }
  else {
    try { $nodeIp = [string](@([System.Net.Dns]::GetHostAddresses($hostName) | Where-Object { $_.AddressFamily -eq 'InterNetwork' })[0]) }
    catch { Write-Note "cannot resolve $hostName`: $($_.Exception.Message)" }
  }
  if (-not $nodeIp) { Fail $E_OTHER node-offline "cannot resolve node host $hostName" ((Unset NODE) + '; ' + (D connect)) none }

  $chs = @(Read-Json (Invoke-Try none sentinel-dvpn @('channel', 'search', '--owner', $owner, '--node', $node)) 'channel search' | Where-Object { $_ })
  $channel = Select-OpenChannel $chs $device
  $other = if ($channel) { '' } else { [string](@($chs | Where-Object { $_.value.status -eq 0 }) | Select-Object -First 1).address }
  $script:CAP_NEED = [long]$escrow
  if (-not $channel -and [long]$LEFT -lt $escrow) { Fail $E_OPERATOR spending-limit "grant allowance $LEFT < escrow $escrow" (Get-RaiseCapCmd) none }

  # the grant can exist without its approval (a run that stopped between the two): sign only the missing one
  $approve = 0L
  if ($GRANT -and -not $channel) {
    $deleg = Get-DelegateLeft $owner
    if ($null -eq $deleg) { Write-Note 'warning: going on without knowing the approval; if it is missing, the deposit is refused' }
    elseif ($deleg -lt $escrow) { $approve = [long]$LEFT }
  }

  Read-Rent   # today's rent for the accounts this preview may open
  $what = ''
  if ($approve) {
    $what = "approve delegate $approve base units ($(Format-Tdvpn $approve) tDVPN = what grant $GRANT has left; the wallet's approval now covers $(Format-Tdvpn $deleg), too little for this deposit); "
    Add-FeeTx 1   # wallet approve-delegate, signed by the owner
  }
  if (-not $GRANT) {
    $what = "open grant cap $allowance + delegate $allowance base units ($(Format-Tdvpn $allowance) tDVPN = $(Get-DepositRoom $allowance $escrow), a running total that closes do not give back; ALLOWANCE=<base units> sets another) (owner pays $(Format-Sol $RENT_GRANT) SOL rent, back on close-grant); "
    Add-Payee rent "new grant account (program $PROGRAM_ID)" 0 $RENT_GRANT yes owner
    Add-FeeTx 2   # grant open-grant + wallet approve-delegate, both signed by the owner
  }
  if ($channel) {
    $what += "spend from open channel $channel to node $node ($price base units/GB, $PROTOCOL; no new deposit)"
    $script:FEE_NOTE = "reusing channel $channel sends no new transaction; the node redeems your signed vouchers itself"
  } else {
    $what += "deposit $escrow base units ($(Format-Tdvpn $escrow) tDVPN = $units GB) into a new channel to node $node ($(Format-Tdvpn $price) tDVPN/GB, $PROTOCOL; device pays $(Format-Sol $RENT_CHANNEL) SOL rent, back on close)"
    if ($other) { $what += "; the open deposit in channel $other belongs to another device key and cannot be used here: $(D refund '--yes') gets it back" }
    Add-Payee deposit $node $escrow 0 unspent-part owner
    Add-Payee rent "new channel account (program $PROGRAM_ID)" 0 $RENT_CHANNEL yes device
    $users = @(Read-Json (Invoke-Try none sentinel-dvpn @('user', 'search', '--owner', $owner)) 'user search' | Where-Object { $_ })
    if (-not $users.Count) { Add-Payee rent "new user account (program $PROGRAM_ID)" 0 $RENT_USER yes device }   # back to the device on the last withdraw (no channel open)
    Add-FeeTx 1   # the daemon's channel open, signed and paid by the device
    $script:FEE_NOTE = 'the node is paid only what it redeems from the escrow; the rest comes back through refund.ps1'
  }
  Confirm $what $self

  # --- 1. grant + delegate ---
  if (-not $GRANT) {
    [void](Invoke-Try none sentinel-dvpn @('grant', 'open-grant', '--grantee', $device, '--target', $ANY_TARGET, '--permissions', $PERMISSIONS, '--never-expires', '--allowance', "$allowance"))
    $script:PAID_NOTE = "No tDVPN was paid and no deposit is open. This run opened the grant (about $(Format-Sol $RENT_GRANT) SOL rent plus a fee); it stays, and the next connect signs the approval that is missing. close-all.ps1 returns the rent."
    Start-Sleep -Seconds 7   # 7 s between transactions of one wallet
    [void](Invoke-Try none sentinel-dvpn @('wallet', 'approve-delegate', '--amount-base-units', "$allowance"))
    $script:PAID_NOTE = "No tDVPN was paid and no deposit is open. This run signed the grant and the delegate (about $(Format-Sol $RENT_GRANT) SOL rent plus two fees); they stay for the next connect, and close-all.ps1 returns the rent."
  } elseif ($approve) {
    [void](Invoke-Try none sentinel-dvpn @('wallet', 'approve-delegate', '--amount-base-units', "$approve"))
    $script:PAID_NOTE = 'No tDVPN was paid and no deposit is open. This run signed the approval (one fee, 0.000005 SOL); it stays for the next connect.'
  }

  # --- 2. daemon: starts only once the grant exists ---
  Start-Daemon $PAID_NOTE

  # --- 2b. OpenVPN needs its "OpenVPN Wintun" adapter (UPSTREAM-GAPS #27/#57: an AmneziaWG or Xray session can delete it) ---
  if ($PROTOCOL -eq 'openvpn') {
    $tapctl = Join-Path $PF 'OpenVPN\bin\tapctl.exe'
    $l = Invoke-Native $tapctl @('list')
    if ("$($l.out)$($l.err)" -notmatch 'OpenVPN Wintun') {
      Invoke-Step $E_USAGE protocol-missing (Then (D install) $CMD) none $tapctl @('create', '--hwid', 'wintun', '--name', 'OpenVPN Wintun')
    }
  }

  # --- 3. route exceptions ---
  $gw = Get-DefaultRoute
  if (-not $gw) { Fail $E_OTHER route-failed 'no IPv4 default route: the node route cannot be added' 'Get-NetRoute -DestinationPrefix 0.0.0.0/0' none }
  [void](New-Item -ItemType Directory -Force -Path (Split-Path -Parent $ROUTES))
  $script:ExitExtra = { Remove-HostRoutes }   # a failure from here on removes the routes this run added
  $kept = @()
  foreach ($ip in @(@($nodeIp) + @(Get-GuardIps) | Select-Object -Unique)) {
    Add-HostRoute $ip $gw
    $kept += $ip
    [System.IO.File]::WriteAllLines($ROUTES, [string[]]$kept)
  }
  $beforeIp = Get-PublicIp 10
  # the interfaces public traffic uses without this session: the default route's, and the one in use now (another VPN's)
  $normalIf = @([int]$gw.ifIndex); $r0 = Get-PublicRoute
  if ($r0) { $normalIf += $r0.index }
  # from here a deposit may open: a stop without a JSON line reports money as unclear
  $script:MONEY_STATE = if ($channel) { 'refund' } else { 'unclear' }

  # --- 4. start ---
  # if client start fails, no tunnel is up: remove the routes added above so nothing is left behind
  $script:ExitExtra = { Remove-HostRoutes }
  if ($channel) {
    $out = Invoke-Dclient refund @('start', '--instance', $INSTANCE, '--node', $node, '--channel', $channel)
  } else {
    # one retry on a public-RPC 429, and only after checking whether the first try opened a channel
    $r1 = Invoke-TryRaw sentinel-dvpn @('client', 'start', '--instance', $INSTANCE, '--node', $node, '--new-channel', '--mode', 'voucher', '--escrow-base-units', "$escrow")
    if ($r1.ok) { $out = $r1.out }
    else {
      # node-unreachable (as connect.sh 69137c0): the node's session API did not answer, yet the deposit may be open
      if (-not (Test-RpcBusy $r1.err) -and $r1.err -match '/v1/sessions' -and $r1.err -match 'deadline exceeded|Timeout exceeded|timed out|connection refused|no route to host') {
        $chs3 = @(Read-Json (Invoke-Try unclear sentinel-dvpn @('channel', 'search', '--owner', $owner, '--node', $node)) 'channel search' unclear | Where-Object { $_ })
        $left = Select-OpenChannel $chs3 $device
        if ($left) {
          Fail $E_OTHER node-unreachable "node $node did not answer its session API ($(Get-Squash $r1.err 300)); the deposit is open in channel $left" (D refund) open `
            "A deposit is open in channel ${left}: refund --yes starts its close, and the unused part comes back after the 2 h close wait. Pick another node with NODE=."
        }
      }
      if (-not (Test-RpcBusy $r1.err)) { Invoke-Classify (Get-Squash $r1.err) unclear }
      Write-Note 'RPC busy (429) on client start: checking for a channel, then retrying once in 30 s'
      Start-Sleep -Seconds 30
      $chs2 = @(Read-Json (Invoke-Try unclear sentinel-dvpn @('channel', 'search', '--owner', $owner, '--node', $node)) 'channel search' unclear | Where-Object { $_ })
      $opened = Select-OpenChannel $chs2 $device
      if ($opened) {
        Write-Note "the first try opened channel $opened; reusing it"
        $out = Invoke-Dclient refund @('start', '--instance', $INSTANCE, '--node', $node, '--channel', $opened)
      } else {
        $out = Invoke-Dclient unclear @('start', '--instance', $INSTANCE, '--node', $node, '--new-channel', '--mode', 'voucher', '--escrow-base-units', "$escrow")
      }
    }
  }
  Write-Note $out
  $script:ExitExtra = $null   # the session is up: the routes are now disconnect.ps1's to remove
  $so = Read-Json $out 'client start' open
  $session = [string]$so.session.id; $channel = [string]$so.session.channel
  $proxy = "$($so.session.proxy_endpoint)$($so.session.proxyEndpoint)"
  $script:MONEY_STATE = 'open'   # the session runs on a funded channel

  # the protocol the session really runs (the node's handshake decides it): the start answer, else the session list
  $run = [string]$so.session.service
  # the session list fills what the start answer left out: the protocol, and the SOCKS endpoint of a V2Ray/Xray session
  $needProxy = (-not $proxy -and $PROTOCOL -in 'v2ray', 'xray')
  if (-not $run -or $needProxy) {
    $sl = Read-Json (Invoke-Dclient open @('sessions', '--instance', $INSTANCE)) 'client sessions' open
    $entry = @($sl.sessions) | Where-Object { $_ -and [string]$_.id -eq $session } | Select-Object -First 1
    if (-not $run -and $entry) { $run = [string]$entry.service }
    if ($needProxy -and $entry) { $proxy = "$($entry.proxy_endpoint)$($entry.proxyEndpoint)" }
  }
  if ($run -and $run -ne $PROTOCOL) {
    Fail $E_OTHER protocol-mismatch "node $node started a $run session, not $PROTOCOL (it lists several protocols and picks one itself)" `
      (Then (D disconnect) (D refund)) open "A deposit is open in channel $channel`: $(D disconnect), then $(D refund '--yes') closes it. To get $PROTOCOL, connect without NODE= (single-protocol nodes come first)."
  }
  if (-not $run) { Write-Note "warning: the daemon did not name the session's protocol; reporting the one asked for, $PROTOCOL"; $run = $PROTOCOL }

  # --- 5. exit IP (V2Ray, Xray: through the session's SOCKS port, which proves the session; systemWide then says whether
  # the rest of this box's traffic goes through it too) ---
  Start-Sleep -Seconds 3
  if ($proxy) { Write-Note "the session has a SOCKS proxy at $proxy; every exit IP read goes through it" }
  $exit = Read-Exit $beforeIp $proxy $nodeIp $normalIf   # up to 3 reads, 5 s apart
  $exitIp = $exit.ip
  if ($exit.state -notin 'node', 'proxy', 'tunnel') {
    $why = if ($exit.why) { "exit IP changed from $beforeIp to $exitIp, but $($exit.why) ($run)" }
    else { "exit IP is $exitIp (before: $beforeIp); traffic is not going through the node ($PROTOCOL$(if ($proxy) { ", proxy $proxy" }))" }
    Fail $E_OTHER tunnel-failed $why `
      (Then (D disconnect) (D refund)) open "A deposit is open in channel $channel`: $(D disconnect), then $(D refund '--yes') closes it."
  }
  $extra = [ordered]@{ systemWide = (Test-SystemWide $normalIf); exitIp = $exitIp; beforeIp = $beforeIp; nodeIp = $nodeIp; node = $node; session = $session; channel = $channel; protocol = $run }
  if ($proxy) { $extra['proxy'] = $proxy }
  if ($exit.state -eq 'tunnel') { $extra['note'] = "exit IP $exitIp is not the node's listed address $nodeIp; traffic leaves by interface $($exit.route.name)" }
  Out-Summary connect (D disconnect) $extra
  exit 0
}

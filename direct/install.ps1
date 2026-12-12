# --- direct\install.ps1: install the Agentic Privacy client kit on Windows (no app), all 6 protocols ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\install.ps1      # the release bundle, checked
#   $env:BUNDLE_DIR='C:\dl\standalone-windows-amd64'; powershell ... -File direct\install.ps1   # unpacked, offline
#   $env:KEYFILE='C:\keys\owner.json'; powershell -NoProfile -ExecutionPolicy Bypass -File direct\install.ps1
#
# Run it from an administrator PowerShell (5.1 or 7). Each command is printed before it runs; safe to run again.
# What it does, in order:
#   0. KEYFILE=<path>: use an owner key file you already have (checked before anything is installed: a 64-number
#      Solana keypair array that no other account can read); copied to %USERPROFILE%\.sentinel-dvpn\keys\owner.json
#   1. the bundle standalone-windows-amd64.zip (release direct-v2, or BUNDLE_URL; contract "Bundles"): its SHA-256 from
#      the release SHA256SUMS (or BUNDLE_DIR, unpacked), then every inner file against its own SHA256SUMS (a file missing, differing or
#      unlisted refuses the install). bin\ (patched sentinel-dvpnd, sentinel-dvpn CLI, pipe-bridge) goes to
#      %ProgramFiles%\Agentic Privacy\bin (on the machine PATH); v2ray\, xray\, hysteria2\ under it
#   2. the driver programs from the bundle's deps\, also pinned here by SHA-256 + Authenticode signer (the same as
#      Windows app's pins): WireGuard 1.1.1, AmneziaWG 3.1.0, OpenVPN 2.6.23 (2.6, not 2.7: a known upstream gap, 2.7 has no Wintun),
#      plus the "OpenVPN Wintun" adapter. No internet needed for them (a missing deps\ file falls back to its pinned URL)
#   3. the owner key: KEYFILE, OWNER=<address>, or the one you have; none: sentinel-dvpn key new owner
#   4. sentinel-dvpnd init --instance c1 (client role): the DEVICE key, a second key that signs and pays fees for
#      the daemon. Your owner key never enters the daemon
#   5. kill_switch = 'off' in the instance config (the default 'on' cuts RDP/SSH on a remote box, and with
#      WireGuard on Windows it can leave the box offline: a known upstream gap). KILL_SWITCH=on or =off writes that
#      value; without it, a rerun leaves the value of an existing instance as it is
#   6. the service sentinel-dvpnd$c1 (sentinel-dvpnd service install), delayed automatic start (a known upstream gap: plain automatic start times out at boot),
#      restart on failure, and its own PATH with bin\v2ray, bin\xray, bin\hysteria2 (a known upstream gap).
#      Not started here: the daemon refuses to start until the grant exists; connect.ps1 starts it
#   7. adds you to the sentinel-dvpn group, so a non-admin shell can read the daemon (status.ps1) after a new sign-in
# With neither BUNDLE_DIR nor BUNDLE_URL set, but direct\RELEASE there (get.ps1 wrote it: line 1 the release URL, line 2
# the SHA-256 of its SHA256SUMS), that release and that hash are used. RELEASE_FILE=<path> names another such file.
# Env: BUNDLE_DIR, BUNDLE_URL, BUNDLE_SUMS_SHA256 (refuse a downloaded SHA256SUMS with another hash), SKIP_PROTOCOLS, KEYFILE, OWNER, KILL_SWITCH=on or off, INSTANCE (default c1), KIT_DIR (default
#      %ProgramFiles%\Agentic Privacy).
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'install'
. (Join-Path $PSScriptRoot 'lib.ps1')

# the release the contract names ("Bundles"); RELEASE_URL overrides it
$RELEASE_URL = if ($env:RELEASE_URL) { $env:RELEASE_URL } else { 'https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/releases/download/direct-v2' }
$BUNDLE_NAME = 'standalone-windows-amd64.zip'

# --- pinned protocol programs: x64, the same as the Windows app's pins; change both together ---
$DEPS = @(
  @{ name = 'wireguard'; kind = 'msi'; file = 'wireguard-amd64-1.1.1.msi'; version = '1.1.1'; signer = 'WireGuard LLC'
    url = 'https://download.wireguard.com/windows-client/wireguard-amd64-1.1.1.msi'; sha256 = '7bfed60ad61b785c914b38b61555a975488e1d3ec472dbfb2fcdf498fca75242' },
  @{ name = 'amneziawg'; kind = 'msi'; file = 'amneziawg-amd64-3.1.0.msi'; version = '3.1.0'; signer = 'Privacy Technologies OU'
    url = 'https://github.com/amnezia-vpn/amneziawg-windows-client/releases/download/3.1.0/amneziawg-amd64-3.1.0.msi'; sha256 = 'a1b48ea8699cd347832a3691d832004574ef8ad65bcf887611ac8acb99b7de8b' },
  @{ name = 'openvpn'; kind = 'msi'; file = 'OpenVPN-2.6.23-I002-amd64.msi'; version = '2.6.23'; signer = 'OpenVPN Inc.'
    url = 'https://swupdate.openvpn.net/community/releases/OpenVPN-2.6.23-I002-amd64.msi'; sha256 = '31809e97debe44c12be06ed892c2a43e55b67b31cb852827b7ec8f2d6c0b8dc6' },
  @{ name = 'hysteria2'; kind = 'exe'; file = 'hysteria-windows-amd64.exe'; version = '2.13.0'; dest = 'hysteria2\hysteria2.exe'
    url = 'https://github.com/apernet/hysteria/releases/download/app/v2.13.0/hysteria-windows-amd64.exe'; sha256 = '162ef8fe55dc7ec810dda662908f8e65ec36bd6da39cb87c3bd66184ab68f067' },
  @{ name = 'v2ray'; kind = 'zip'; file = 'v2ray-windows-64.zip'; version = '5.53.0'; dest = 'v2ray'; files = @('v2ray.exe', 'geoip.dat', 'geosite.dat')
    url = 'https://github.com/v2fly/v2ray-core/releases/download/v5.53.0/v2ray-windows-64.zip'; sha256 = '46ee170d031ea3be79cc583e61e6335a612e4c87925deed2a7179b0a5fb79f60' },
  @{ name = 'xray'; kind = 'zip'; file = 'Xray-windows-64.zip'; version = '26.3.27'; dest = 'xray'; files = @('xray.exe', 'geoip.dat', 'geosite.dat')
    url = 'https://github.com/XTLS/Xray-core/releases/download/v26.3.27/Xray-windows-64.zip'; sha256 = 'd004c39288ce9ada487c6f398c7c545f7d749e44bdfdd59dbc9f865afba4e1ad' },
  @{ name = 'wintun'; kind = 'zip'; file = 'wintun-0.14.1.zip'; version = '0.14.1'; dest = 'xray'; files = @('wintun/bin/amd64/wintun.dll', 'wintun/LICENSE.txt')
    url = 'https://www.wintun.net/builds/wintun-0.14.1.zip'; sha256 = '07c256185d6ee3652e09fa55c0b673e2624b565e02c4b9091c79ca7d2f24ef51' }
)

Invoke-Direct {
  Read-Args
  Assert-Admin
  Assert-Tool curl
  # a PowerShell 7 parent leaks its module path into 5.1, and the security cmdlets fail to load
  if ($PSVersionTable.PSEdition -ne 'Core') { $env:PSModulePath = [Environment]::GetEnvironmentVariable('PSModulePath', 'Machine') }
  $again = D install
  $osArch = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
  if ($osArch -ne 'AMD64') { Fail $E_USAGE unsupported-arch "this PC is ${osArch}: the standalone bundle is built for windows-amd64 only; nothing installed. Use the app (Path A): https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet" "Select-String -Path docs\DIRECT-REFERENCE.md -Pattern unsupported-arch" none }
  $SKIP = @("$env:SKIP_PROTOCOLS" -split '\s+' | Where-Object { $_ })
  foreach ($sp in $SKIP) { if ($PROTOCOLS -notcontains $sp) { Fail $E_USAGE usage "SKIP_PROTOCOLS names ${sp}: not one of $($PROTOCOLS -join ' ')" ((Unset SKIP_PROTOCOLS) + '; ' + $again) none } }
  $WANT = @($PROTOCOLS | Where-Object { $SKIP -notcontains $_ })

  if ($env:KILL_SWITCH -and $env:KILL_SWITCH -cnotin 'on', 'off') { Fail $E_USAGE usage "KILL_SWITCH=$env:KILL_SWITCH is not on or off; nothing was changed" ((Unset KILL_SWITCH) + '; ' + $again) none }
  # a retry keeps the choice: in a fresh shell a first install with on would otherwise end up off
  if ($env:KILL_SWITCH) { $again = (SetEnv KILL_SWITCH $env:KILL_SWITCH) + '; ' + $again }
  # direct\RELEASE: the release these scripts came with. A rerun without BUNDLE_URL / BUNDLE_DIR uses it, with its pin:
  # the default release below could put other binaries over the installed ones
  $relFile = if ($env:RELEASE_FILE) { $env:RELEASE_FILE } else { Join-Path $HERE 'RELEASE' }
  if (-not $env:BUNDLE_URL -and -not $env:BUNDLE_DIR -and (Test-Path -LiteralPath $relFile)) {
    $rf = @()
    try { $rf = @([System.IO.File]::ReadAllLines($relFile)) } catch { Write-Note "$relFile could not be read: $($_.Exception.Message)" }
    if ($rf.Count -ne 2 -or $rf[0] -cnotmatch '^https://[A-Za-z0-9._~:/%-]+$' -or $rf[1] -cnotmatch '^[0-9a-f]{64}$') {
      Fail $E_USAGE usage "$relFile is damaged (line 1 must be the release URL, line 2 a SHA-256); nothing installed. Run get.ps1 again, or set BUNDLE_URL" "Get-Content -LiteralPath $(Q $relFile)" none
    }
    $env:BUNDLE_URL = $rf[0]; $env:BUNDLE_SUMS_SHA256 = $rf[1]
    Write-Note "using the release these scripts came with: $env:BUNDLE_URL"
  }

  function Get-Sha([string]$p) { return (Get-FileHash -LiteralPath $p -Algorithm SHA256).Hash.ToLowerInvariant() }
  $work = Join-Path $env:TEMP ("agentic-privacy-install-" + [guid]::NewGuid().ToString('N'))
  [void](New-Item -ItemType Directory -Force -Path $work)
  $script:WORK = $work
  $script:ExitExtra = { if ($script:WORK -and (Test-Path -LiteralPath $script:WORK)) { Remove-Item -LiteralPath $script:WORK -Recurse -Force } }

  # an existing instance belongs to the owner in its config: its device key and deposits hang on that owner, so it is
  # never made again for another one. Checked before anything is changed
  $cfg = $INSTANCE_CFG
  $instOwner = Get-InstanceOwner 'nothing was changed'
  function Assert-InstanceOwner([string]$addr, [string]$from, [string]$note = 'Nothing was changed.') {
    if (-not $instOwner -or $addr -ceq $instOwner) { return }
    Fail $E_OTHER wrong-account "instance $INSTANCE ($cfg) belongs to owner $instOwner, but this run's owner ($from) is $addr. Put the key file of $instOwner back at $ownerDest" 'sentinel-dvpn key show owner' none $note
  }

  # --- 0. KEYFILE: an owner key file you already have (checked before anything is installed) ---
  $ownerDest = $OWNER_KEY_DEFAULT
  $owner = if ($env:OWNER) { $env:OWNER } else { '' }
  if ($env:KEYFILE) {
    $kf = $env:KEYFILE
    if (-not (Test-Path -LiteralPath $kf -PathType Leaf)) {
      Fail $E_OPERATOR keyfile-missing "KEYFILE=$kf is not a file; nothing was installed, and no new key is made in its place" "Get-ChildItem $(Q (Split-Path -Parent $kf))" none
    }
    $km = Get-KeyModeProblem $kf
    if ($km) { Fail $E_SAFETY key-unsafe "KEYFILE=$kf can be read by other accounts (it is a plain secret key): $km" ((Get-KeyFixCmd $kf) + '; ' + $again) none }
    $kaddr = ''
    try { $kaddr = Get-KeyFileAddress $kf } catch { Fail $E_USAGE usage "KEYFILE=$kf is not a 64-number Solana keypair array" "(Get-Item $(Q $kf)).Length" none }
    if ($owner -and $owner -ne $kaddr) { Fail $E_OTHER wrong-account "KEYFILE=$kf is $kaddr, but OWNER=$owner" $again none }
    Assert-InstanceOwner $kaddr "KEYFILE=$kf"
    if (Test-Path -LiteralPath $ownerDest -PathType Leaf) {
      $have = 'unreadable'
      try { $have = Get-KeyFileAddress $ownerDest } catch { Write-Note "existing owner key unreadable: $($_.Exception.Message)" }
      if ($have -ne $kaddr) { Fail $E_OTHER wrong-account "$ownerDest already holds owner $have, not $kaddr; it is never overwritten" 'sentinel-dvpn key show owner' none 'Nothing was changed. Move that file away yourself if you mean to replace it.' }
      Write-Note "KEYFILE: $ownerDest already holds $kaddr; keeping it"
    } else {
      $kdir = Split-Path -Parent $ownerDest
      Write-Cmd "New-Item -ItemType Directory -Force -Path $(Q $kdir)"; [void](New-Item -ItemType Directory -Force -Path $kdir)
      Write-Cmd "Copy-Item -LiteralPath $(Q $kf) -Destination $(Q $ownerDest)"; Copy-Item -LiteralPath $kf -Destination $ownerDest
      Invoke-Step $E_OTHER install-failed $again none icacls.exe @($ownerDest, '/inheritance:r', '/grant:r', "*$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value):F", '*S-1-5-18:F', '*S-1-5-32-544:F')
    }
    $owner = $kaddr
  } elseif ($owner) { Assert-InstanceOwner $owner 'OWNER' }
  elseif ($instOwner) {
    if (Test-Path -LiteralPath $ownerDest -PathType Leaf) {
      $have = ''
      try { $have = Get-KeyFileAddress $ownerDest } catch { Write-Note "owner key not read here ($($_.Exception.Message)); its address is compared again below" }
      if ($have) { Assert-InstanceOwner $have $ownerDest }
    } else {
      Fail $E_OPERATOR no-wallet "instance $INSTANCE belongs to owner $instOwner, and there is no owner key at $ownerDest; a new key would not fit this instance, so none was made. Import that owner's key file: next does it (put its path in KEYFILE)" ((SetEnv KEYFILE 'C:\path\to\your-key.json') + '; ' + $again) none 'Nothing was changed.'
    }
  }

  # --- 1. the bundle (contract "Bundles"): every file checked against its SHA-256 before anything is installed ---
  #   BUNDLE_DIR=<dir>  an unpacked bundle you already have (bin\, v2ray\, xray\, hysteria2\, deps\, SHA256SUMS)
  #   BUNDLE_URL=<url>  a release dir with SHA256SUMS + standalone-windows-amd64.zip (default: the direct-v2 release)
  if ($env:BUNDLE_DIR) {
    $root = $env:BUNDLE_DIR.TrimEnd('\')
    if (-not (Test-Path -LiteralPath (Join-Path $root 'SHA256SUMS') -PathType Leaf)) { Fail $E_USAGE usage "BUNDLE_DIR=$root has no SHA256SUMS" "Get-ChildItem $(Q $root)" none }
  } else {
    $burl = if ($env:BUNDLE_URL) { $env:BUNDLE_URL.TrimEnd('/') } else { $RELEASE_URL }
    if ($burl -notmatch '^https://') { Fail $E_USAGE usage "BUNDLE_URL=$burl is not an https URL" ((Unset BUNDLE_URL) + '; ' + $again) none }
    # a retry keeps the bundle and its pin: in a fresh shell it would otherwise take the default release, unpinned
    if ($env:BUNDLE_SUMS_SHA256) { $again = (SetEnv BUNDLE_SUMS_SHA256 $env:BUNDLE_SUMS_SHA256) + '; ' + $again }
    if ($env:BUNDLE_URL) { $again = (SetEnv BUNDLE_URL $env:BUNDLE_URL) + '; ' + $again }
    $relSums = Join-Path $work 'release-SHA256SUMS'
    Invoke-Step $E_NETWORK download-failed ('Start-Sleep -Seconds 60; ' + $again) none curl @('-fsSL', '-o', $relSums, "$burl/SHA256SUMS")
    # BUNDLE_SUMS_SHA256 (get.ps1 passes the hash written into it): this must be the very SHA256SUMS of that release.
    # Set but empty is refused too (Test-Path Env: does not see an empty variable in 5.1)
    if ([Environment]::GetEnvironmentVariables().Contains('BUNDLE_SUMS_SHA256')) {
      $sumsGot = Get-Sha $relSums
      if ($sumsGot -ne "$env:BUNDLE_SUMS_SHA256".Trim()) { Fail $E_SAFETY checksum-mismatch "$burl/SHA256SUMS has SHA-256 $sumsGot, not BUNDLE_SUMS_SHA256=$env:BUNDLE_SUMS_SHA256; nothing installed" "curl.exe -fsSL $burl/SHA256SUMS" none }
    }
    $hit = @([System.IO.File]::ReadAllLines($relSums) | Where-Object { $_ -match "^[0-9a-f]{64}\s+\*?$([regex]::Escape($BUNDLE_NAME))$" })
    if ($hit.Count -ne 1) { Fail $E_SAFETY checksum-mismatch "$burl/SHA256SUMS lists no single $BUNDLE_NAME; nothing installed" "curl.exe -fsSL $burl/SHA256SUMS" none }
    $zipSha = ($hit[0] -split '\s+')[0]
    $zip = Join-Path $work $BUNDLE_NAME
    Invoke-Step $E_NETWORK download-failed ('Start-Sleep -Seconds 60; ' + $again) none curl @('-fsSL', '-o', $zip, "$burl/$BUNDLE_NAME")
    Write-Cmd "Get-FileHash -Algorithm SHA256 $(Q $zip)"
    $got = Get-Sha $zip
    if ($got -ne $zipSha) { Fail $E_SAFETY checksum-mismatch "$BUNDLE_NAME has SHA-256 $got, not $zipSha from $burl/SHA256SUMS; nothing installed" ('Start-Sleep -Seconds 60; ' + $again) none }
    $root = Join-Path $work 'bundle'
    Write-Cmd "Expand-Archive -LiteralPath $(Q $zip) -DestinationPath $(Q $root)"
    Expand-Archive -LiteralPath $zip -DestinationPath $root -Force
  }
  # the archive's own SHA256SUMS lists every file by relative path: a listed file missing, a hash that differs,
  # or a file it does not list all refuse the install (an unlisted file was never checked)
  $sums = Join-Path $root 'SHA256SUMS'
  if (-not (Test-Path -LiteralPath $sums -PathType Leaf)) { Fail $E_SAFETY checksum-mismatch 'the bundle has no SHA256SUMS at its top; not installed' $again none }
  $listed = @{}
  foreach ($line in [System.IO.File]::ReadAllLines($sums)) {
    if (-not $line.Trim()) { continue }
    if ($line -notmatch '^([0-9a-f]{64})\s+\*?(.+)$') { Fail $E_SAFETY checksum-mismatch "the bundle's SHA256SUMS has a line that is not sha256sum format: $line" $again none }
    $rel = ($Matches[2].Trim() -replace '^\./', '')
    $f = Join-Path $root ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Fail $E_SAFETY checksum-mismatch "SHA256SUMS lists $rel but the bundle has no such file; not installed" $again none }
    if ((Get-Sha $f) -ne $Matches[1]) { Fail $E_SAFETY checksum-mismatch "SHA-256 mismatch on $rel in the bundle; not installed" $again none }
    $listed[$rel.ToLowerInvariant()] = $true
  }
  # .NET enumeration keeps the root exactly as given: Get-ChildItem expands an 8.3 short TEMP (RUNNER~1) to the long
  # name, and cutting its FullName by the short root length gives a wrong relative path
  foreach ($full in [System.IO.Directory]::EnumerateFiles($root, '*', [System.IO.SearchOption]::AllDirectories)) {
    $rel = $full.Substring($root.Length).TrimStart('\') -replace '\\', '/'
    if ($rel -ne 'SHA256SUMS' -and -not $listed.ContainsKey($rel.ToLowerInvariant())) { Fail $E_SAFETY checksum-mismatch "the bundle holds $rel, which its SHA256SUMS does not list; not installed" $again none }
  }
  foreach ($rel in 'bin/sentinel-dvpnd.exe', 'bin/sentinel-dvpn.exe', 'bin/pipe-bridge.exe', 'v2ray/v2ray.exe', 'xray/xray.exe', 'hysteria2/hysteria2.exe') {
    if (-not $listed.ContainsKey($rel)) { Fail $E_OTHER install-failed "the bundle has no $rel (contract: bin\, v2ray\, xray\, hysteria2\, deps\)" $again none }
  }
  $dvpnd = Get-Item -LiteralPath (Join-Path $root 'bin\sentinel-dvpnd.exe')
  $cli = Get-Item -LiteralPath (Join-Path $root 'bin\sentinel-dvpn.exe')
  $bridge = Get-Item -LiteralPath (Join-Path $root 'bin\pipe-bridge.exe')
  # a running service holds the daemon file open: stop it first (a re-install over a live session ends it)
  $svc = Get-Service -Name $SERVICE -ErrorAction SilentlyContinue
  $wasRunning = ($svc -and $svc.Status -ne 'Stopped')
  if ($wasRunning) {
    $svcPid = [int](Get-CimInstance Win32_Service -Filter "Name='$SERVICE'").ProcessId
    Invoke-Step $E_OTHER install-failed "Get-Service -Name '$SERVICE'" none sc.exe @('stop', $SERVICE)
    (Get-Service -Name $SERVICE).WaitForStatus('Stopped', [TimeSpan]::FromSeconds(30))
    # "Stopped" can come a moment before the process is gone, and until then its file cannot be replaced
    for ($n = 0; $n -lt 30 -and $svcPid -and (Get-Process -Id $svcPid -ErrorAction SilentlyContinue); $n++) { Start-Sleep -Seconds 1 }
  }
  [void](New-Item -ItemType Directory -Force -Path $KIT_BIN)
  foreach ($exe in $dvpnd, $cli, $bridge) {
    Write-Cmd "Copy-Item -LiteralPath $(Q $exe.FullName) -Destination $(Q $KIT_BIN)"
    Copy-Item -LiteralPath $exe.FullName -Destination $KIT_BIN -Force
  }
  $bundleDeps = Join-Path $root 'deps'

  # --- 2. protocol programs ---
  function Get-Dep($d) {   # the dependency file, checked: the bundle's copy first, else the pinned URL
    $p = Join-Path $bundleDeps $d.file
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
      $p = Join-Path $work $d.file
      Invoke-Step $E_NETWORK download-failed ('Start-Sleep -Seconds 60; ' + $again) none curl @('-fsSL', '-o', $p, $d.url)
    }
    $h = Get-Sha $p
    if ($h -ne $d.sha256) { Fail $E_SAFETY checksum-mismatch "$($d.file): SHA-256 $h, pinned $($d.sha256); not installed" $again none }
    if ($d.signer) {
      $sig = Get-AuthenticodeSignature -LiteralPath $p
      if ($sig.Status -ne 'Valid' -or $sig.SignerCertificate.Subject -notlike "*$($d.signer)*") {
        Fail $E_SAFETY checksum-mismatch "$($d.file): signature $($sig.Status) by '$($sig.SignerCertificate.Subject)', wanted $($d.signer); not installed" $again none
      }
    }
    return $p
  }
  function Install-Msi($d, [string[]]$props) {
    $p = Get-Dep $d
    $log = Join-Path $KIT "msi-$($d.name).log"
    $r = Invoke-Run msiexec.exe (@('/i', $p, '/qn', '/norestart', '/l*v', $log) + $props)
    if ($r.code -notin 0, 3010, 1641) { Fail $E_OTHER install-failed "msiexec $($d.file) exit $($r.code) (log $log)" $again none }
    if ($r.code -ne 0) { Write-Note "$($d.name): installed; Windows asks for a restart (exit $($r.code))" }
  }
  function Add-MachinePath([string]$dir) {   # raw registry value, so other entries stay unexpanded (as the Windows app does)
    $reg = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
    try {
      $raw = [string]$reg.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
      $parts = @($raw -split ';' | Where-Object { $_ -ne '' })
      if ($parts | Where-Object { $_.TrimEnd('\') -ieq $dir.TrimEnd('\') }) { return }
      Write-Cmd "machine PATH += $dir"
      $reg.SetValue('Path', (($parts + $dir) -join ';'), [Microsoft.Win32.RegistryValueKind]::ExpandString)
    } finally { $reg.Close() }
  }
  $byName = @{}; foreach ($d in $DEPS) { $byName[$d.name] = $d }
  # WireGuard + AmneziaWG: ADDLOCAL is required (a plain silent install selects nothing and exits 0)
  foreach ($spec in @(@{ n = 'wireguard'; exe = (Get-ProtocolProgram wireguard); mgr = 'WireGuardManager' }, @{ n = 'amneziawg'; exe = (Get-ProtocolProgram amneziawg); mgr = 'AmneziaWGManager' })) {
    if ($SKIP -contains $spec.n) { Write-Note "$($spec.n): skipped (SKIP_PROTOCOLS)"; continue }
    $d = $byName[$spec.n]
    $have = $null
    if (Test-Path -LiteralPath $spec.exe) { $have = (Get-Item -LiteralPath $spec.exe).VersionInfo.ProductVersion }
    $older = $false
    if ($have) { try { $older = ([version]$have -lt [version]$d.version) } catch { Write-Note "$($spec.n): unreadable version '$have'"; $older = $true } }
    if ($have -and -not $older) { Write-Note "$($spec.n) $have present" }
    else {
      Install-Msi $d @('DO_NOT_LAUNCH=1', 'ADDLOCAL=WireGuardFeature')
      if (-not (Test-Path -LiteralPath $spec.exe)) { Fail $E_OTHER install-failed "$($spec.n): msiexec finished but $($spec.exe) is missing" $again none }
    }
    $m = Get-Service -Name $spec.mgr -ErrorAction SilentlyContinue
    if ($m -and $m.Status -eq 'Running') { Write-Cmd "Stop-Service -Name $($spec.mgr)"; Stop-Service -Name $spec.mgr -Force }   # the GUI's manager is not needed
    Add-MachinePath (Split-Path -Parent $spec.exe)
  }
  # OpenVPN 2.6 + its Wintun adapter (2.7 removed Wintun: a known upstream gap)
  if ($SKIP -contains 'openvpn') { Write-Note 'openvpn: skipped (SKIP_PROTOCOLS)' } else {
  $ovExe = Get-ProtocolProgram openvpn
  if (Test-Path -LiteralPath $ovExe) {
    $vline = (Invoke-Native $ovExe @('--version')).out -split "`r?`n" | Select-Object -First 1
    if ($vline -match 'OpenVPN 2\.([7-9]|[1-9][0-9])\.') {
      Fail $E_OTHER install-failed "OpenVPN $($Matches[0]) is installed; 2.7 removed Wintun, which the daemon needs (a known upstream gap). Uninstall it, then run install.ps1 again" 'appwiz.cpl' none
    }
    Write-Note "openvpn present: $vline"
  } else {
    Install-Msi $byName['openvpn'] @('ADDLOCAL=OpenVPN.Service,OpenVPN,OpenSSL,Drivers,Drivers.TAPWindows6,Drivers.Wintun,Drivers.OvpnDco')
    if (-not (Test-Path -LiteralPath $ovExe)) { Fail $E_OTHER install-failed "openvpn: msiexec finished but $ovExe is missing" $again none }
  }
  $tapctl = Join-Path $PF 'OpenVPN\bin\tapctl.exe'
  $tl = Invoke-Native $tapctl @('list')
  if ("$($tl.out)" -notmatch 'OpenVPN Wintun') { Invoke-Step $E_OTHER install-failed $again none $tapctl @('create', '--hwid', 'wintun', '--name', 'OpenVPN Wintun') }
  }
  # V2Ray, Xray (with Wintun for its whole-device mode), Hysteria2: the bundle's folders (checked above), copied whole
  foreach ($n in 'v2ray', 'xray', 'hysteria2') {
    if ($SKIP -contains $n) { Write-Note "${n}: skipped (SKIP_PROTOCOLS)"; continue }
    $dest = Join-Path $KIT_BIN $n
    [void](New-Item -ItemType Directory -Force -Path $dest)
    Write-Cmd "Copy-Item -Path $(Q (Join-Path $root "$n\*")) -Destination $(Q $dest) -Recurse -Force"
    Copy-Item -Path (Join-Path $root "$n\*") -Destination $dest -Recurse -Force
  }
  # the one protocol program the Windows app pins as a bare file: Hysteria2 must be exactly that build
  if ($SKIP -notcontains 'hysteria2') {
  $hy = Get-Sha (Join-Path $KIT_BIN 'hysteria2\hysteria2.exe')
  if ($hy -ne $byName['hysteria2'].sha256) { Fail $E_SAFETY checksum-mismatch "hysteria2.exe SHA-256 $hy, pinned $($byName['hysteria2'].sha256); not installed" $again none }
  }
  Add-MachinePath $KIT_BIN
  foreach ($p in $WANT) { if (-not (Test-Path -LiteralPath (Get-ProtocolProgram $p) -PathType Leaf)) { Fail $E_OTHER install-failed "$p program missing after install: $(Get-ProtocolProgram $p)" $again none } }
  Invoke-Step $E_OTHER install-failed $again none sentinel-dvpn @('version')

  # --- 3. owner address ---
  if (-not $owner) {
    $r = Invoke-Native sentinel-dvpn @('key', 'show', 'owner')
    if ($r.code -eq 0) { try { $owner = [string]($r.out | ConvertFrom-Json).public_key } catch { Write-Note "key show owner: not JSON: $($_.Exception.Message)" } }
    if (-not $owner) {
      # first run: create the owner (wallet) key, a plain file under %USERPROFILE%\.sentinel-dvpn\keys
      $r = Invoke-Run sentinel-dvpn @('key', 'new', 'owner', '--unencrypted')
      if ($r.code -eq 0) { try { $owner = [string]($r.out | ConvertFrom-Json).public_key } catch { Write-Note "key new owner: not JSON: $($_.Exception.Message)" } }
      if ($owner) {
        Write-Note "created owner key $ownerDest`: never print it, never commit it; back it up (only you may read the copy):"
        Write-Note "  Copy-Item $(Q $ownerDest) D:\safe\place\owner.json"
      }
    }
  }
  if (-not $owner) { Fail $E_OPERATOR no-wallet 'no owner key: KEYFILE=<your key file>, OWNER=<address>, or let install.ps1 make one (sentinel-dvpn key new owner failed above)' $again none }

  # --- 4. daemon instance ---
  Assert-InstanceOwner $owner 'the owner key' 'Nothing was paid. The programs were installed again; the instance was not changed.'   # a key that only the CLI could read
  $created = $false
  if (-not (Test-Path -LiteralPath $cfg -PathType Leaf)) {
    Invoke-Step $E_OTHER install-failed $again none sentinel-dvpnd @('init', '--instance', $INSTANCE, '--owner', $owner, '--plain-key')
    $created = $true
  } else {
    Write-Note "instance $INSTANCE already exists ($cfg); keeping it"
  }

  # --- 5. kill switch: the value keeps its quotes (unquoted, the daemon fails: toml unexpected character) ---
  $ksWant = if ($env:KILL_SWITCH) { $env:KILL_SWITCH } elseif ($created) { 'off' } else { '' }   # '': keep what is there
  $text = [System.IO.File]::ReadAllText($cfg)
  if ($text -notmatch '(?m)^kill_switch\s*=') { Fail $E_OTHER install-failed "$cfg has no kill_switch line" "Get-Content $(Q $cfg)" none }
  if ($ksWant) {
    Write-Cmd "set kill_switch = '$ksWant' in $cfg"
    $text = [regex]::Replace($text, '(?m)^kill_switch\s*=[^\r\n]*', "kill_switch = '$ksWant'")
    try { [System.IO.File]::WriteAllText($cfg, $text, (New-Object System.Text.UTF8Encoding($false))) }
    catch {
      # the instance is there now, so a plain rerun would keep the daemon's own default, on: this retry names the value
      Fail $E_OTHER install-failed "could not write kill_switch = '$ksWant' to ${cfg}: $($_.Exception.Message)" ((SetEnv KILL_SWITCH $ksWant) + '; ' + (D install)) none
    }
  }
  $ks = [regex]::Match([System.IO.File]::ReadAllText($cfg), '(?m)^kill_switch\s*=\s*[''"]?([^''"\s#]*)').Groups[1].Value   # as it is in the file now
  Write-Note "kill_switch = '$ks'$(if (-not $ksWant) { ' (kept; KILL_SWITCH=on or off changes it)' })"

  # --- 6. service: registered, delayed automatic start, restart policy, its own PATH; not started here ---
  if (-not (Get-Service -Name $SERVICE -ErrorAction SilentlyContinue)) {
    Invoke-Step $E_OTHER install-failed "sentinel-dvpnd doctor --instance $INSTANCE" none sentinel-dvpnd @('service', 'install', '--instance', $INSTANCE)
  }
  Invoke-Step $E_OTHER install-failed $again none sc.exe @('config', $SERVICE, 'start=', 'delayed-auto')
  Invoke-Step $E_OTHER install-failed $again none sc.exe @('failureflag', $SERVICE, '1')
  Invoke-Step $E_OTHER install-failed $again none sc.exe @('failure', $SERVICE, 'reset=', '3600', 'actions=', 'restart/5000/restart/30000/restart/300000')
  $svcPath = Get-SvcPath
  Write-Cmd "service $SERVICE Environment = PATH=$svcPath"
  New-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Services\$SERVICE" -Name Environment -PropertyType MultiString -Value @("PATH=$svcPath") -Force | Out-Null
  # restart only if it ran before this install (config change); otherwise connect.ps1 starts it once the grant exists
  if ($wasRunning) { Start-Daemon }

  # --- 7. pipe access for a non-admin shell (effective at the next sign-in) ---
  $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
  $ErrorActionPreference = 'Continue'
  $add = Invoke-Run net.exe @('localgroup', 'sentinel-dvpn', $user, '/add')
  $ErrorActionPreference = 'Stop'
  if ($add.code -ne 0 -and "$($add.out)$($add.err)" -notmatch '1378') { Fail $E_OTHER install-failed "could not add $user to the sentinel-dvpn group: $(Get-Squash ($add.out + ' ' + $add.err) 200)" "net localgroup sentinel-dvpn $(Q $user) /add" none }

  # --- 8. the daemon's own check: does it find every protocol's programs? ---
  $g = Get-DoctorGaps $WANT
  if (-not $g.rows) { Write-Note "warning: the daemon's doctor gave no rows; protocol programs were not checked by the daemon (connect.ps1 checks again)" }
  elseif ($g.gaps.Count) {
    Fail $E_USAGE protocol-missing "installed, but the daemon cannot run: $($g.gaps -join '; '). Leave a protocol out with SKIP_PROTOCOLS" $again none
  } else { Write-Note "protocols: the daemon finds the programs of: $($WANT -join ' ')" }

  & $ExitExtra; $script:ExitExtra = $null
  $device = Get-DeviceAddress
  Out-Summary install (D fund-request) ([ordered]@{ note = "protocols ready: $($WANT -join ' '). kit in $KIT; kill switch: $ks. The daemon starts in connect.ps1, once the grant exists. Run the scripts from an administrator PowerShell; a non-admin shell reads the daemon after the next sign-in (sentinel-dvpn group)"
      owner = $owner; device = $device; instance = $INSTANCE })
  exit 0
}

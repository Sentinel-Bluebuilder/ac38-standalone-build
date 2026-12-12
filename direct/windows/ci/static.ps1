# --- direct/windows/ci/static.ps1: the Windows static proof on a GitHub Actions runner ---
#
# Runs ON the runner (windows-2022, x64, administrator), from the repo root, in Windows PowerShell 5.1.
# No secret, no money: the owner key install.ps1 makes here is new and empty, and faults.ps1 blocks every send.
#
#   $env:BUNDLE_DIR=<unpacked standalone-windows-amd64>  or  $env:BUNDLE_URL=<release dir>   $env:EV=<evidence dir>
#
# Order: parse + ASCII of every direct\*.ps1 -> soltx.ps1 selfcheck (RFC 8032 test 1) -> install.ps1 (bundle checks,
# the 3 MSIs, the 3 folders, service, doctor) -> the daemon's doctor rows for all 6 protocols -> faults.ps1.
# Each step: $EV\<NN>-<name>.{out,err,rc}; $EV\RESULT.md is the table. Exit 0 only when every step passed.
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 1   # unset variables only: rows from the daemon and the registry may lack a property
# the service's own Environment (REG_MULTI_SZ), or nothing when the service or the value does not exist yet
function Get-SvcEnv {
  $o = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\sentinel-dvpnd$c1' -ErrorAction SilentlyContinue
  if ($o -and $o.PSObject.Properties['Environment']) { return @($o.Environment) }
  return @()
}
if (-not ($env:BUNDLE_DIR -or $env:BUNDLE_URL)) { [Console]::Error.WriteLine('set BUNDLE_DIR or BUNDLE_URL'); exit 3 }
$EV = if ($env:EV) { $env:EV } else { Join-Path (Get-Location) 'evidence-static' }
$PS = Join-Path $PSHOME 'powershell.exe'
$utf8 = New-Object System.Text.UTF8Encoding($false)
[void](New-Item -ItemType Directory -Force -Path $EV)
$script:N = 0; $script:ROWS = @(); $script:FAILS = 0

# Invoke-StaticStep <name> <want rc> <argv> [<exe>]: one child (default powershell.exe), outputs kept
function Invoke-StaticStep([string]$Name, [int]$Want, [string[]]$Argv, [string]$Exe = '') {
  $script:N++
  $f = Join-Path $EV ('{0:d2}-{1}' -f $script:N, $Name)
  Write-Host "=== $($script:N) $Name"
  $rc = 1
  try {
    $file = if ($Exe) { $Exe } else { $PS }
    $full = if ($Exe) { $Argv } else { @('-NoProfile', '-ExecutionPolicy', 'Bypass') + $Argv }
    $p = Start-Process -FilePath $file -ArgumentList $full `
      -RedirectStandardOutput "$f.out" -RedirectStandardError "$f.err" -NoNewWindow -Wait -PassThru
    $rc = $p.ExitCode
  } catch { [System.IO.File]::AppendAllText("$f.err", "could not start: $($_.Exception.Message)`n", $utf8) }
  [System.IO.File]::WriteAllText("$f.rc", "$rc`n", $utf8)
  $last = ''
  if (Test-Path -LiteralPath "$f.out") { $l = @([System.IO.File]::ReadAllLines("$f.out") | Where-Object { $_.Trim() }); if ($l.Count) { $last = $l[-1] } }
  $pass = ($rc -eq $Want)
  if (-not $pass) { $script:FAILS++ }
  $script:ROWS += "| $($script:N) | $Name | $rc | $Want | $(if ($pass) { 'PASS' } else { 'FAIL' }) | $(($last -replace '\|', '/').Substring(0, [Math]::Min(160, $last.Length))) |"
  Write-Host "    rc=$rc want=$Want"
}

# --- 1. parse + ASCII (PS 5.1 reads a BOM-less file as cp1252: any byte > 127 is a bug) ---
$chk = Join-Path $EV 'parse.txt'
$bad = 0
foreach ($f in Get-ChildItem -Path direct\*.ps1, direct\windows\ci\*.ps1) {
  $t = $null; $e = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$t, [ref]$e)
  $hi = @([System.IO.File]::ReadAllBytes($f.FullName) | Where-Object { $_ -gt 127 }).Count
  [System.IO.File]::AppendAllText($chk, ('{0,-20} parse-errors={1} non-ascii={2}' -f $f.Name, $e.Count, $hi) + "`n", $utf8)
  if ($e.Count -or $hi) { $bad++ }
}
$script:N++
$script:ROWS += "| $($script:N) | parse-ascii | $bad | 0 | $(if ($bad) { 'FAIL' } else { 'PASS' }) | see parse.txt |"
if ($bad) { $script:FAILS++ }

# --- 2. the signer's own gate: RFC 8032 test 1 (and an on-curve check of a known address) ---
Invoke-StaticStep soltx-selfcheck 0 @('-File', 'direct\soltx.ps1', 'selfcheck')

# --- 3. install from the bundle (a new, empty owner key: no money) ---
Invoke-StaticStep install 0 @('-File', 'direct\install.ps1')

# --- 4. the daemon's own view of all 6 protocols (doctor rows, read whatever the exit) ---
# The doctor prints service_binaries_<p> / service_userspace_<p> only for a program it cannot find, so "no such row"
# proves nothing unless the same doctor DOES print one when a program is missing: 4b removes the xray folder from
# the PATH and must see service_binaries_xray (the negative control).
$doc = Join-Path $EV 'doctor.txt'
$six = @('wireguard', 'amneziawg', 'openvpn', 'v2ray', 'xray', 'hysteria2')
# PS 5.1 ConvertFrom-Json emits a JSON array as ONE object: foreach unrolls it into its elements
function ConvertFrom-JsonList([string]$t) { foreach ($e in ($t | ConvertFrom-Json)) { $e } }
function Invoke-Doctor([string]$label, [string]$path) {   # @{ ok = <printed JSON rows>; gaps = @('<p>: <detail>'); err = '' }
  $res = @{ ok = $false; gaps = @(); err = '' }
  try {
    $d = Get-Command sentinel-dvpnd -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $dPath = if ($d) { $d.Source } else { Join-Path $env:ProgramFiles 'Agentic Privacy\bin\sentinel-dvpnd.exe' }
    if (-not (Test-Path -LiteralPath $dPath)) { $res.err = 'sentinel-dvpnd not installed'; return $res }
    $old = $env:PATH; $eap = $ErrorActionPreference
    try {
      $env:PATH = $path
      $ErrorActionPreference = 'Continue'   # PS 5.1: native stderr must not throw
      $out = & $dPath doctor --instance c1 2>$null | Out-String   # stdout only: the rows (stderr holds "preflight failed: grant")
    } finally { $env:PATH = $old; $ErrorActionPreference = $eap }
    [System.IO.File]::AppendAllText($doc, "## $label`nPATH: $path`n$out`n", $utf8)
    $i = $out.IndexOf('[')
    if ($i -lt 0) { $res.err = 'doctor printed no rows'; return $res }
    $docRows = @(ConvertFrom-JsonList $out.Substring($i))
    $res.ok = $true
    foreach ($r in $docRows) { if ("$($r.name)" -match '^service_(binaries|userspace)_(.+)$') { $res.gaps += "$($Matches[2]): $($r.detail)" } }
    [System.IO.File]::AppendAllText($doc, "rows: $(@($docRows | ForEach-Object { "$($_.name)" }) -join ', ')`ngaps: $($res.gaps -join '; ')`n`n", $utf8)
  } catch { $res.err = "doctor check failed: $($_.Exception.Message)" }
  return $res
}
$sp = @(Get-SvcEnv | Where-Object { $_ -like 'PATH=*' } | ForEach-Object { $_.Substring(5) }) | Select-Object -First 1
if (-not $sp) { $sp = $env:PATH }
# 4a. the service PATH: rows, and no protocol gap
$g = Invoke-Doctor 'service PATH' $sp
$bad4 = if ($g.err) { $g.err } elseif ($g.gaps.Count) { $g.gaps -join '; ' } else { '' }
$script:N++
$script:ROWS += "| $($script:N) | doctor-6-protocols | $(if ($bad4) { 1 } else { 0 }) | 0 | $(if ($bad4) { 'FAIL' } else { 'PASS' }) | $(if ($bad4) { $bad4 -replace '\|', '/' } else { 'no service_binaries/userspace row for ' + ($six -join ' ') }) |"
if ($bad4) { $script:FAILS++ }
# 4b. negative control: the same PATH without the xray folder must give service_binaries_xray
$noX = (@($sp -split ';' | Where-Object { $_ -and $_ -notmatch '\\xray\\?$' })) -join ';'
$neg = Invoke-Doctor 'negative control: no xray folder' $noX   # not $n: names ignore case, $n is $script:N
$hit = @($neg.gaps | Where-Object { $_ -like 'xray:*' })
$bad4b = if ($neg.err) { $neg.err } elseif (-not $hit.Count) { 'no service_binaries_xray row without xray on the PATH: the doctor does not check protocol programs here' } else { '' }
$script:N++
$script:ROWS += "| $($script:N) | doctor-negative-control | $(if ($bad4b) { 1 } else { 0 }) | 0 | $(if ($bad4b) { 'FAIL' } else { 'PASS' }) | $(if ($bad4b) { $bad4b -replace '\|', '/' } else { ($hit[0] -replace '\|', '/') }) |"
if ($bad4b) { $script:FAILS++ }

# --- 4b. installer reruns: the kill switch and the instance's owner survive them ---
if ($env:BUNDLE_URL) { Invoke-StaticStep rerun 0 @('-File', 'direct\windows\ci\rerun-check.ps1') }
else { $script:ROWS += '| - | rerun | - | - | NOT RUN | needs BUNDLE_URL |' }

# --- 5. faults.ps1 (no money moves; the live update-grant case skips itself: no grant on this key) ---
$env:LOG = Join-Path $EV 'faults.log'
Invoke-StaticStep faults 0 @('-File', 'direct\faults.ps1')
Invoke-StaticStep 'daemon-hash' 0 @('-File', 'direct\windows\ci\daemon-hash.ps1', '-Check')   # after faults: no case may have replaced the bundle's daemon

# --- 6. the MCP server over stdio: previews and refusals only (no yes:true anywhere) ---
$node = Get-Command node -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
$nodeExe = if ($node) { $node.Source } else { 'node-not-found.exe' }   # no Node: the step fails and says so
Invoke-StaticStep mcp 0 @('direct\windows\ci\mcp-check.mjs', "`"$EV`"") $nodeExe

# --- 7. last, because it removes the install: the documented uninstall commands, then a plain install.ps1 from direct\RELEASE ---
if ($env:GET_RELEASE) { Invoke-StaticStep uninstall 0 @('-File', 'direct\windows\ci\uninstall-check.ps1') }
else { $script:ROWS += '| - | uninstall | - | - | NOT RUN | needs GET_RELEASE |' }

# --- summary ---
$md = @('| # | step | rc | want | result | last line |', '|---|---|---|---|---|---|') + $script:ROWS
[System.IO.File]::WriteAllText((Join-Path $EV 'RESULT.md'), (($md -join "`n") + "`n"), $utf8)
$md | ForEach-Object { Write-Host $_ }
Write-Host "failed steps: $($script:FAILS)"
if ($script:FAILS -eq 0) { exit 0 } else { exit 1 }

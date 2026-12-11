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

# Invoke-StaticStep <name> <want rc> <argv for powershell.exe>: one child, outputs kept
function Invoke-StaticStep([string]$Name, [int]$Want, [string[]]$Argv) {
  $script:N++
  $f = Join-Path $EV ('{0:d2}-{1}' -f $script:N, $Name)
  Write-Host "=== $($script:N) $Name"
  $rc = 1
  try {
    $p = Start-Process -FilePath $PS -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass') + $Argv) `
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
$doc = Join-Path $EV 'doctor.txt'
$d = Get-Command sentinel-dvpnd -CommandType Application -ErrorAction SilentlyContinue
if (-not $d) { $d = Get-Item -LiteralPath (Join-Path $env:ProgramFiles 'Agentic Privacy\bin\sentinel-dvpnd.exe') -ErrorAction SilentlyContinue }
$six = @('wireguard', 'amneziawg', 'openvpn', 'v2ray', 'xray', 'hysteria2')
$gaps = @('no doctor')
try { if ($d) {
  $svc = (Get-SvcEnv)
  $sp = @($svc | Where-Object { $_ -like 'PATH=*' } | ForEach-Object { $_.Substring(5) }) | Select-Object -First 1
  $dPath = if ($d -is [System.IO.FileInfo]) { $d.FullName } else { $d.Source }
  $old = $env:PATH; $eap = $ErrorActionPreference
  try {
    if ($sp) { $env:PATH = $sp }
    $ErrorActionPreference = 'Continue'   # PS 5.1: a native exe writing to stderr under 2>&1 would otherwise throw
    $out = & $dPath doctor --instance c1 2>$null | Out-String   # stdout only: the rows (stderr holds "preflight failed: grant")
  } finally { $env:PATH = $old; $ErrorActionPreference = $eap }
  [System.IO.File]::WriteAllText($doc, "service PATH: $sp`n$out", $utf8)
  $i = $out.IndexOf('[')
  $gaps = @()
  if ($i -lt 0) { $gaps = @('doctor printed no rows') } else {
    try {
      $rows = @($out.Substring($i) | ConvertFrom-Json)
      foreach ($r in $rows) { if ("$($r.name)" -match '^service_(binaries|userspace)_(.+)$' -and $six -contains $Matches[2]) { $gaps += "$($Matches[2]): $($r.detail)" } }
      $seen = @($rows | ForEach-Object { "$($_.name)" } | Where-Object { $_ -match '^service_' })
      [System.IO.File]::AppendAllText($doc, "`nservice rows: $($seen -join ', ')`ngaps: $($gaps -join '; ')`n", $utf8)
    } catch { $gaps = @("doctor rows are not JSON: $($_.Exception.Message)") }
  }
} } catch { $gaps = @("doctor check failed: $($_.Exception.Message)") }
$script:N++
$script:ROWS += "| $($script:N) | doctor-6-protocols | $($gaps.Count) | 0 | $(if ($gaps.Count) { 'FAIL' } else { 'PASS' }) | $(($gaps -join '; ') -replace '\|', '/') |"
if ($gaps.Count) { $script:FAILS++ }

# --- 5. faults.ps1 (no money moves; the live update-grant case skips itself: no grant on this key) ---
$env:LOG = Join-Path $EV 'faults.log'
Invoke-StaticStep faults 0 @('-File', 'direct\faults.ps1')

# --- summary ---
$md = @('| # | step | rc | want | result | last line |', '|---|---|---|---|---|---|') + $script:ROWS
[System.IO.File]::WriteAllText((Join-Path $EV 'RESULT.md'), (($md -join "`n") + "`n"), $utf8)
$md | ForEach-Object { Write-Host $_ }
Write-Host "failed steps: $($script:FAILS)"
if ($script:FAILS -eq 0) { exit 0 } else { exit 1 }

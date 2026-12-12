# --- direct/windows/ci/rerun-check.ps1: what a second install.ps1 may and may not change ---
# For a throwaway runner, after a first install without KILL_SWITCH. No money: the owner key is new and empty.
# Last stdout line: JSON; exit 0 only when every check passed.
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { [Console]::Error.WriteLine('only for a GitHub Actions runner: it moves the owner key and edits the config'); exit 3 }
if (-not $env:BUNDLE_URL) { [Console]::Error.WriteLine('set BUNDLE_URL'); exit 3 }
$script:PASS = 0; $script:FAIL = 0; $script:K = 0
function Check([string]$name, [bool]$ok, [string]$saw = '') {
  if ($ok) { $script:PASS++ } else { $script:FAIL++ }
  Write-Output ("{0,-26} {1} {2}" -f $name, $(if ($ok) { 'PASS' } else { 'FAIL' }), $saw)
}
$utf8 = New-Object System.Text.UTF8Encoding($false)
$cfg = "$env:ProgramData\sentinel-dvpn\c1\config.toml"
$key = "$env:USERPROFILE\.sentinel-dvpn\keys\owner.json"
$kit = "$env:ProgramFiles\Agentic Privacy\bin"
$tmp = Join-Path $env:TEMP 'rerun-check'
[void](New-Item -ItemType Directory -Force -Path $tmp)
function Get-Ks { return [regex]::Match([System.IO.File]::ReadAllText($cfg), '(?m)^kill_switch\s*=\s*(.*?)\s*$').Groups[1].Value }
function Get-State { return (@($cfg, "$kit\sentinel-dvpnd.exe", "$kit\sentinel-dvpn.exe") | ForEach-Object { "$((Get-FileHash -Algorithm SHA256 -LiteralPath $_).Hash) $((Get-Item -LiteralPath $_).LastWriteTimeUtc.Ticks)" }) -join ' ' }
function Invoke-Install([hashtable]$set) {
  $script:K++
  foreach ($n in 'KILL_SWITCH', 'OWNER', 'KEYFILE') { [Environment]::SetEnvironmentVariable($n, $(if ($set.ContainsKey($n)) { $set[$n] } else { $null })) }
  $o = "$tmp\$($script:K)"
  $p = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'direct\install.ps1' -RedirectStandardOutput "$o.out" -RedirectStandardError "$o.err" -NoNewWindow -Wait -PassThru
  foreach ($n in 'KILL_SWITCH', 'OWNER', 'KEYFILE') { [Environment]::SetEnvironmentVariable($n, $null) }
  if ($env:EV) { foreach ($x in 'out', 'err') { Copy-Item -LiteralPath "$o.$x" -Destination (Join-Path $env:EV "rerun-$($script:K).$x") } }
  $l = @([System.IO.File]::ReadAllLines("$o.out") | Where-Object { $_.Trim() })[-1]
  return @{ rc = $p.ExitCode; j = ($l | ConvertFrom-Json) }
}
function Invoke-Direct([string]$script, [string[]]$a) {   # connect or refund, with no setting but this machine's files
  $script:K++; $o = "$tmp\$($script:K)-$script"
  $p = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "direct\$script.ps1") + $a) -RedirectStandardOutput "$o.out" -RedirectStandardError "$o.err" -NoNewWindow -Wait -PassThru
  if ($env:EV) { foreach ($x in 'out', 'err') { Copy-Item -LiteralPath "$o.$x" -Destination (Join-Path $env:EV "rerun-$($script:K)-$script.$x") } }
  $l = @([System.IO.File]::ReadAllLines("$o.out") | Where-Object { $_.Trim() })[-1]
  return @{ rc = $p.ExitCode; j = ($l | ConvertFrom-Json); err = [System.IO.File]::ReadAllText("$o.err") }
}
# Test-Ks <name> <settings> <value in the config, with its quotes>: the install passes and its note gives that value
function Test-Ks([string]$name, [hashtable]$set, [string]$want) {
  $r = Invoke-Install $set; $now = Get-Ks
  Check $name ($r.rc -eq 0 -and $now -ceq $want -and "$($r.j.note)".Contains("kill switch: $($want.Trim("'")).")) "exit $($r.rc), config $now"
}

Check first-install-off ((Get-Ks) -ceq "'off'") (Get-Ks)
Test-Ks switch-on @{ KILL_SWITCH = 'on' } "'on'"
Test-Ks rerun-keeps-on @{} "'on'"
[System.IO.File]::WriteAllText($cfg, ([System.IO.File]::ReadAllText($cfg) -replace "(?m)^kill_switch = 'on'", "kill_switch = 'persist'"), $utf8)
Check edited-persist ((Get-Ks) -ceq "'persist'") (Get-Ks)
Test-Ks rerun-keeps-persist @{} "'persist'"
Test-Ks switch-off @{ KILL_SWITCH = 'off' } "'off'"
Test-Ks rerun-keeps-off @{} "'off'"

# refusals: the config, the kit's programs and their write times stay as they are
$instOwner = [regex]::Match([System.IO.File]::ReadAllText($cfg), '(?m)^owner\s*=\s*.([1-9A-HJ-NP-Za-km-z]{32,44})').Groups[1].Value
$other = [string]((& "$kit\sentinel-dvpn.exe" key new rerun-other --unencrypted | Out-String) | ConvertFrom-Json).public_key
$otherFile = "$env:USERPROFILE\.sentinel-dvpn\keys\rerun-other.json"
Check two-owners ($instOwner -and $other -and $instOwner -cne $other)
function Test-Refusal([string]$name, [hashtable]$set, [int]$rc, [string]$code, [string[]]$names) {
  $before = Get-State; $r = Invoke-Install $set
  $said = @($names | Where-Object { -not "$($r.j.error)".Contains($_) }).Count -eq 0
  Check $name ($r.rc -eq $rc -and $r.j.code -ceq $code -and $r.j.money -ceq 'none' -and $said -and (Get-State) -ceq $before) "exit $($r.rc) $($r.j.code), both named $said, unchanged $((Get-State) -ceq $before)"
}
Test-Refusal switch-typo @{ KILL_SWITCH = 'ON' } 3 usage @('KILL_SWITCH=ON')
Test-Refusal owner-differs @{ OWNER = $other } 1 wrong-account @($instOwner, $other)
$icacls = & icacls.exe $otherFile /inheritance:r /grant:r "*$([Security.Principal.WindowsIdentity]::GetCurrent().User.Value):F" '*S-1-5-18:F' '*S-1-5-32-544:F'
if ($LASTEXITCODE -ne 0) { throw "icacls failed: $icacls" }
# the owner key away: KEYFILE of another owner must not be copied into its place, and no new key may be made
Move-Item -LiteralPath $key -Destination "$key.away"
try {
  Test-Refusal keyfile-differs @{ KEYFILE = $otherFile } 1 wrong-account @($instOwner, $other)
  Check keyfile-not-copied (-not (Test-Path -LiteralPath $key))
  Test-Refusal no-key @{} 4 no-wallet @($instOwner)
  Check no-key-none-made (-not (Test-Path -LiteralPath $key))
  Copy-Item -LiteralPath $otherFile -Destination $key
  Test-Refusal local-key-differs @{} 1 wrong-account @($instOwner, $other)
  # connect with the other key really in place, then refund, which must still answer
  $c = Invoke-Direct connect @('--yes')
  Check connect-foreign ($c.rc -eq 1 -and $c.j.code -ceq 'wrong-account' -and $c.j.money -ceq 'none' -and "$($c.j.error)".Contains($instOwner) -and "$($c.j.error)".Contains($other) -and $c.err -notmatch 'open-grant|approve-delegate|client start') "exit $($c.rc) $($c.j.code)"
  $c = Invoke-Direct refund @()
  Check refund-foreign ($c.rc -in 0, 2 -and $c.j.code -cne 'wrong-account') "exit $($c.rc) $($c.j.code) $($c.j.note)"
  Remove-Item -LiteralPath $key -Force
} finally { Move-Item -LiteralPath "$key.away" -Destination $key -Force; Remove-Item -LiteralPath $otherFile -Force }
Test-Ks same-owner-still-ok @{ OWNER = $instOwner } "'off'"

$c = Invoke-Direct connect @()
Check connect-own-preview ($c.rc -eq 2 -and $c.j.needsConfirm -eq $true) "exit $($c.rc) $($c.j.code)"
$good = [System.IO.File]::ReadAllText($cfg)
try {
  [System.IO.File]::WriteAllText($cfg, ($good -replace '(?m)^owner\s*=[^\r\n]*', "owner = ''"), $utf8)
  $c = Invoke-Direct connect @('--yes')
  Check connect-owner-unread ($c.rc -eq 1 -and $c.j.code -ceq 'install-failed' -and $c.j.money -ceq 'none' -and $c.err -notmatch 'open-grant|approve-delegate|client start') "exit $($c.rc) $($c.j.code)"
  Test-Refusal install-owner-unread @{} 1 install-failed @('config.toml')
} finally { [System.IO.File]::WriteAllText($cfg, $good, $utf8) }

Write-Output ('{"ok":' + $(if ($script:FAIL) { 'false' } else { 'true' }) + ',"step":"rerun-check","pass":' + $script:PASS + ',"fail":' + $script:FAIL + '}')
if ($script:FAIL) { exit 1 } else { exit 0 }

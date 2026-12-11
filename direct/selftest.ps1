# --- direct\selftest.ps1: run the standalone steps end to end on a FRESH Windows box ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\selftest.ps1 2>&1 | Tee-Object selftest.log
#
# Run it from an administrator PowerShell, with BUNDLE / BUNDLE_SHA256 set (see install.ps1).
# install -> fund-request --wait (send the printed message to your funder) -> connect (PROTOCOL, default
# wireguard) -> hold HOLD seconds (default 120, exit IP checked every 15 s) -> disconnect -> refund (starts
# the close; run refund.ps1 again after the time it prints). Stops at the first failing step.
# Every step's JSON line is printed; the last line is {"ok","step":"selftest","next",...}.
# SELFTEST_STAGE=0 skips install (an installed box).
$ScriptFile = $PSCommandPath; $ScriptArgs = $args; $STEP = 'selftest'
. (Join-Path $PSScriptRoot 'lib.ps1')
Invoke-Direct {
  Read-Args   # an unknown flag is usage (exit 3) before anything runs: this run pays a deposit
  $hold = if ($null -ne $env:HOLD) { $env:HOLD } else { '120' }
  if ($hold -notmatch '^[0-9]+$') { Fail $E_USAGE usage "HOLD must be whole seconds (got $hold)" ((Unset HOLD) + '; ' + (D selftest)) none }
  $hold = [int]$hold
  Assert-Admin
  $psExe = (Get-Process -Id $PID).Path

  # Invoke-Stage <name> <args>: run one script, print its JSON line; on failure pass its code, money and next through
  function Invoke-Stage([string]$name, [string[]]$a = @()) {
    Write-Note "---- $name ----"
    $r = Invoke-Run $psExe (@('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $HERE "$name.ps1")) + $a)
    Write-Err (@($r.out -split "`r?`n") | Select-Object -SkipLast 1 | Out-String).TrimEnd()
    $line = @($r.out -split "`r?`n" | Where-Object { $_.Trim() }) | Select-Object -Last 1
    [Console]::Out.WriteLine($line)
    $j = $null
    try { $j = $line | ConvertFrom-Json } catch { Write-Note "$name printed no JSON line: $($_.Exception.Message)" }
    if ($j -and $j.ok -eq $true) { return $j }
    $ic = if ($j -and $j.code) { [string]$j.code } else { 'step-failed' }
    $im = if ($j -and $j.money) { [string]$j.money } elseif ($name -eq 'connect') { 'unclear' } else { 'none' }
    $inx = if ($j -and $j.next) { [string]$j.next } else { D $name }
    Fail $E_OTHER $ic "selftest stopped at $name`: $(if ($j) { $ic } else { 'no JSON line' })" $inx $im
  }

  if ($env:SELFTEST_STAGE -ne '0') { [void](Invoke-Stage install) }
  [void](Invoke-Stage fund-request @('--wait'))
  $c = Invoke-Stage connect @('--yes')
  $proxy = if ($c.proxy) { [string]$c.proxy } else { '' }
  $script:MONEY_STATE = 'refund'
  for ($t = 15; $t -le $hold; $t += 15) {
    Start-Sleep -Seconds 15
    $s = Get-ActiveSession refund
    $ip = Get-PublicIp 10 $proxy
    Write-Note "hold t=${t}s active=$(if ($s) { 1 } else { 0 }) exitIp=$ip"
    if (-not $s) {
      Fail $E_OTHER session-dropped "the session dropped at ${t}s of ${hold}s (node $($c.node)); see 'connection lost' in docs/DIRECT-REFERENCE.md" (Then (D disconnect) (D refund)) refund
    }
  }
  [void](Invoke-Stage disconnect)
  $rl = Invoke-Stage refund @('--yes')   # its next is the exact wait + rerun
  Out-Summary selftest ([string]$rl.next) ([ordered]@{ note = "the session held on $PROTOCOL; refund started the close: next waits for it, then refunds"; held = $hold })
  exit 0
}

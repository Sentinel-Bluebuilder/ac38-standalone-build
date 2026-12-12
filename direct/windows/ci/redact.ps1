# --- direct\windows\ci\redact.ps1: take the private RPC URL out of the evidence before it is published ---
#
#   $env:RPC_SECRET=<the RPC URL>  $env:EV=<evidence folder>
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\windows\ci\redact.ps1
#
# Artifacts and step summaries are public and GitHub masks only its logs. This replaces the URL (https, wss) AND the bare
# key inside it (every query value, and a long last path part) with *** in every evidence file, then reads every
# file again as raw bytes (also as UTF-16) and fails if any of them is still there. A planted control file proves
# that the replacement ran. On any failure the evidence folder is removed and the exit is 1: the workflow uploads
# and summarises only after this step succeeded. It never prints a needle.
$ErrorActionPreference = 'Stop'
$evDir = $env:EV
$secret = "$env:RPC_SECRET".Trim()
if (-not $secret) { Write-Host 'no WALK_RPC_URL: nothing to redact'; exit 0 }
if (-not (Test-Path -LiteralPath $evDir)) { Write-Host 'no evidence folder: nothing to redact'; exit 0 }
$latin = [System.Text.Encoding]::GetEncoding(28591)   # one char per byte: any file survives a read + write unchanged

function Get-Needles([string]$url) {
  $set = New-Object System.Collections.ArrayList
  [void]$set.Add($url); [void]$set.Add($url.TrimEnd('/'))
  # the daemon's ws_url is the same address with wss:// (or ws://)
  $ws = $url -replace '^https:', 'wss:' -replace '^http:', 'ws:'
  [void]$set.Add($ws); [void]$set.Add($ws.TrimEnd('/'))
  foreach ($m in [regex]::Matches($url, '[?&][^=&#]+=([^&#]+)')) { [void]$set.Add($m.Groups[1].Value) }
  $path = ($url -replace '[?#].*$', '').TrimEnd('/')
  $tail = ($path -split '/')[-1]
  if ($path -match '^[a-z]+://[^/]+/' -and $tail.Length -ge 16) { [void]$set.Add($tail) }
  foreach ($x in @($set)) { [void]$set.Add([Uri]::UnescapeDataString($x)); [void]$set.Add([Uri]::EscapeDataString($x)) }
  return @($set | Where-Object { $_.Length -ge 8 } | Sort-Object -Unique | Sort-Object { $_.Length } -Descending)
}
function Get-Wide([string]$s) { return $latin.GetString([System.Text.Encoding]::Unicode.GetBytes($s)) }   # the same text in a UTF-16 file
function Test-Holds([string]$raw, [string[]]$list) {
  foreach ($x in $list) {
    if ($raw.IndexOf($x, [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
    if ($raw.IndexOf((Get-Wide $x), [StringComparison]::OrdinalIgnoreCase) -ge 0) { return $true }
  }
  return $false
}

try {
  $needles = @(Get-Needles $secret)
  if (-not $needles.Count) { throw 'no needle could be made from the RPC URL' }
  # the control: every needle, as plain bytes and as UTF-16
  $ctl = Join-Path $evDir 'redact-control.txt'
  $plain = ($needles -join "`n") + "`n"
  [System.IO.File]::WriteAllText($ctl, $plain + (Get-Wide $plain), $latin)
  if (-not (Test-Holds ([System.IO.File]::ReadAllText($ctl, $latin)) $needles)) { throw 'the control file does not hold the needles: the check cannot see them' }

  $changed = 0
  $files = @([System.IO.Directory]::EnumerateFiles($evDir, '*', [System.IO.SearchOption]::AllDirectories))
  foreach ($file in $files) {
    $before = $latin.GetString([System.IO.File]::ReadAllBytes($file)); $text = $before
    foreach ($x in $needles) {
      $text = [regex]::Replace($text, [regex]::Escape($x), '***', 'IgnoreCase')
      $text = [regex]::Replace($text, [regex]::Escape((Get-Wide $x)), (Get-Wide '***'), 'IgnoreCase')
    }
    if ($text -cne $before) { [System.IO.File]::WriteAllBytes($file, $latin.GetBytes($text)); $changed++ }
  }
  if ($changed -lt 1) { throw 'the control file was not redacted' }
  $bad = @($files | Where-Object { Test-Holds ($latin.GetString([System.IO.File]::ReadAllBytes($_))) $needles })
  if ($bad.Count) { throw "still present in $($bad.Count) file(s)" }
  Remove-Item -LiteralPath $ctl -Force
  Write-Host "redacted: $($changed - 1) evidence file(s) changed, $($files.Count - 1) checked, 0 still hold the URL or its key"
  exit 0
} catch {
  Write-Host "::error::redaction failed at line $($_.InvocationInfo.ScriptLineNumber): the evidence is removed, nothing is uploaded"
  Remove-Item -LiteralPath $evDir -Recurse -Force
  exit 1
}

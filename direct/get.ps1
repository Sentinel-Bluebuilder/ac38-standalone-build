# --- get.ps1: one-line install of the standalone Agentic Privacy tools (Windows x64, no app) ---
#
#   In PowerShell started with "Run as administrator":
#   irm https://github.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/releases/download/direct-v2/get.ps1 | iex
#
# or read it first: irm <same URL> -OutFile get.ps1, then: powershell -NoProfile -ExecutionPolicy Bypass -File get.ps1
#
# What it does:
#   1. downloads this release's SHA256SUMS and checks it against the hash written into this file
#   2. downloads the scripts (agentic-privacy-direct.zip), checks them, unpacks them into .\agentic-privacy
#      ($env:DIR to choose another place)
#   3. runs direct\install.ps1, which downloads the Windows bundle and checks every file in it
# Nothing is paid. Solana devnet only. The last line on stdout is install.ps1's JSON line.
# Plain ASCII, PowerShell 5.1. KEYFILE, OWNER, SKIP_PROTOCOLS, KILL_SWITCH and INSTANCE pass through the environment.

& {
  Set-StrictMode -Version 2
  $ErrorActionPreference = 'Stop'
  $release = '@@RELEASE@@'
  $sumsSha = '@@SUMS_SHA@@'
  $again = "irm $release/get.ps1 | iex"
  # true only for `powershell -File get.ps1`: an exit code is safe there; under iex an "exit" would close the window
  $asFile = [bool]($PSCommandPath -and (Split-Path -Leaf $PSCommandPath) -eq 'get.ps1')
  # an elevated window opens in C:\Windows\System32: never unpack there
  $base = (Get-Location).ProviderPath
  if ($base.StartsWith($env:SystemRoot, [StringComparison]::OrdinalIgnoreCase)) { $base = $env:USERPROFILE }
  $dir = if ($env:DIR) { $env:DIR } else { Join-Path $base 'agentic-privacy' }

  # One JSON line on stdout, like every script in direct\ (docs/DIRECT-REFERENCE.md); exit codes as there.
  function Stop-Get([int]$rc, [string]$code, [string]$msg, [string]$next) {
    [Console]::Error.WriteLine("error: $msg")
    [ordered]@{ ok = $false; step = 'get'; code = $code; money = 'none'; moneyNote = 'Nothing was paid.'; error = $msg; next = $next } |
      ConvertTo-Json -Compress | Write-Output
    if ($asFile) { exit $rc }
    throw "get.ps1 stopped: $code"
  }
  function Get-Sha([string]$f) { (Get-FileHash -Algorithm SHA256 -LiteralPath $f).Hash.ToLowerInvariant() }

  if (-not [Environment]::Is64BitOperatingSystem -or $env:PROCESSOR_ARCHITECTURE -eq 'ARM64') {
    Stop-Get 3 unsupported-arch 'no standalone build for this CPU (Windows x64 only): use the app' 'irm https://raw.githubusercontent.com/Sentinel-Bluebuilder/agentic-privacy-solana-devnet/main/install.ps1 | iex'
  }
  $id = [Security.Principal.WindowsIdentity]::GetCurrent()
  if (-not (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Stop-Get 3 needs-root 'run this in PowerShell started with "Run as administrator"; set KEYFILE and your other settings again in that window' "Start-Process powershell -Verb RunAs -ArgumentList '-NoExit','-NoProfile','-ExecutionPolicy','Bypass','-Command','$again'"
  }

  # a git clone holds the same files: replacing direct\ there would delete someone's uncommitted work
  if (Test-Path -LiteralPath (Join-Path $dir '.git')) {
    Stop-Get 3 usage "$dir is a git clone; choose another folder with `$env:DIR" "`$env:DIR = Join-Path `$env:USERPROFILE 'agentic-privacy'; $again"
  }

  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  $tmp = Join-Path $env:TEMP ('agentic-privacy-get-' + [guid]::NewGuid().ToString('N'))
  [void](New-Item -ItemType Directory -Path $tmp)
  try {
    $old = $ProgressPreference; $ProgressPreference = 'SilentlyContinue'   # 5.1's progress bar makes downloads crawl
    foreach ($f in 'SHA256SUMS', 'agentic-privacy-direct.zip') {
      try { Invoke-WebRequest -UseBasicParsing -Uri "$release/$f" -OutFile (Join-Path $tmp $f) }
      catch { Stop-Get 6 download-failed "could not download $release/$f ($($_.Exception.Message))" $again }
    }
    $ProgressPreference = $old
    $sums = Join-Path $tmp 'SHA256SUMS'
    if ((Get-Sha $sums) -cne $sumsSha) { Stop-Get 5 checksum-mismatch 'SHA256SUMS differs from the hash in get.ps1; nothing installed' $again }
    $want = ''
    foreach ($l in [System.IO.File]::ReadAllLines($sums)) {
      $p = $l -split '\s+', 2
      if ($p.Count -eq 2 -and $p[1] -ceq 'agentic-privacy-direct.zip') { $want = $p[0]; break }
    }
    $zip = Join-Path $tmp 'agentic-privacy-direct.zip'
    if (-not $want -or (Get-Sha $zip) -cne $want) { Stop-Get 5 checksum-mismatch 'agentic-privacy-direct.zip differs from SHA256SUMS; nothing installed' $again }
    try {
      # an older copy of these scripts goes first, so no file that this release dropped stays behind
      if ((Test-Path -LiteralPath (Join-Path $dir 'direct\install.ps1')) -and (Test-Path -LiteralPath (Join-Path $dir 'direct\soltx.ps1'))) {
        Remove-Item -LiteralPath (Join-Path $dir 'direct') -Recurse -Force -ErrorAction Stop
      }
      Expand-Archive -LiteralPath $zip -DestinationPath $dir -Force -ErrorAction Stop
      # a later plain install.ps1 uses this same release (line 1: its URL, line 2: the SHA-256 of its SHA256SUMS)
      [System.IO.File]::WriteAllText((Join-Path $dir 'direct\RELEASE'), "$release`n$sumsSha`n", [System.Text.Encoding]::ASCII)
    } catch { Stop-Get 1 unknown "could not unpack the scripts into $dir ($($_.Exception.Message))" $again }
  } finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }

  [Console]::Error.WriteLine("scripts are in $dir; installing")
  Set-Location -LiteralPath $dir
  # BUNDLE_SUMS_SHA256: install.ps1 downloads SHA256SUMS itself and must get this same file
  $oldUrl = $env:BUNDLE_URL; $oldSums = $env:BUNDLE_SUMS_SHA256
  $env:BUNDLE_URL = $release; $env:BUNDLE_SUMS_SHA256 = $sumsSha
  $rc = 1; $out = New-Object System.Collections.Generic.List[string]
  $ErrorActionPreference = 'Continue'   # install.ps1 logs to stderr; under Stop, 5.1 would end at its first line
  try {
    & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File direct\install.ps1 | ForEach-Object { $out.Add([string]$_) }
    $rc = $LASTEXITCODE
  } finally { $env:BUNDLE_URL = $oldUrl; $env:BUNDLE_SUMS_SHA256 = $oldSums }   # $null removes the variable
  $last = if ($out.Count) { $out[$out.Count - 1] } else { '' }
  if (-not $last.StartsWith('{"ok":')) {
    foreach ($l in $out) { [Console]::Error.WriteLine($l) }
    Stop-Get $(if ($rc) { $rc } else { 1 }) install-failed 'the installer did not finish' $again
  }
  # the next commands run from $dir, and the caller's shell may not be there: put the Set-Location into "next"
  $cd = (ConvertTo-Json -Compress "Set-Location -LiteralPath '$($dir.Replace("'", "''"))'; ").Trim('"')
  $i = $last.IndexOf('"next":"')
  if ($i -ge 0) { $last = $last.Insert($i + 8, $cd) }
  for ($k = 0; $k -lt $out.Count - 1; $k++) { Write-Output $out[$k] }
  Write-Output $last
  if ($rc -eq 0) { [Console]::Error.WriteLine("run every next command from: cd $dir") }
  if ($asFile) { exit $rc }
}

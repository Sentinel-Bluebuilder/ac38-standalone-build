# --- direct/windows/ci/daemon-hash.ps1: is the installed daemon the bundle's? ---
#   . daemon-hash.ps1                                defines Get-BundleDaemonSha and Get-ServiceDaemon (walk.ps1)
#   powershell -File daemon-hash.ps1 -Check          compares the two; exit 0 only when they are equal (static.ps1)
# Needs BUNDLE_DIR or BUNDLE_URL, as the install had it. Reads only.
param([switch]$Check)
$ErrorActionPreference = 'Stop'

function Get-BundleDaemonSha {   # sentinel-dvpnd.exe's hash from the bundle's own SHA256SUMS; the zip is checked first
  if ($env:BUNDLE_DIR) { $lines = [System.IO.File]::ReadAllLines((Join-Path $env:BUNDLE_DIR 'SHA256SUMS')) }
  else {
    $d = Join-Path $env:TEMP 'walk-bundle'; [void](New-Item -ItemType Directory -Force -Path $d)
    $u = $env:BUNDLE_URL.TrimEnd('/'); $n = 'standalone-windows-amd64.zip'
    foreach ($x in 'SHA256SUMS', $n) { & curl.exe -fsSL --retry 3 -o (Join-Path $d $x) "$u/$x"; if ($LASTEXITCODE -ne 0) { throw "download of $x failed (curl $LASTEXITCODE)" } }
    $want = @([System.IO.File]::ReadAllLines((Join-Path $d 'SHA256SUMS')) | Where-Object { $_ -match "^[0-9a-f]{64}\s+\*?$([regex]::Escape($n))$" })
    if ($want.Count -ne 1 -or (Get-FileHash -Algorithm SHA256 -LiteralPath (Join-Path $d $n)).Hash -ne ($want[0] -split '\s+')[0]) { throw "$n does not match its release SHA256SUMS" }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $z = [System.IO.Compression.ZipFile]::OpenRead((Join-Path $d $n))
    try {
      $e = @($z.Entries | Where-Object { ($_.FullName -replace '\\', '/') -match '^(\./)?SHA256SUMS$' }) | Select-Object -First 1
      if (-not $e) { throw 'the bundle has no SHA256SUMS at its top' }
      $sr = New-Object System.IO.StreamReader($e.Open()); try { $lines = $sr.ReadToEnd() -split "`r?`n" } finally { $sr.Dispose() }
    } finally { $z.Dispose(); Remove-Item -LiteralPath $d -Recurse -Force }
  }
  $hit = @($lines | Where-Object { $_ -match '^[0-9a-f]{64}\s+\*?(\./)?bin/sentinel-dvpnd\.exe$' })
  if ($hit.Count -ne 1) { throw 'the bundle SHA256SUMS lists no single bin/sentinel-dvpnd.exe' }
  return ($hit[0] -split '\s+')[0]
}

# Get-ServiceDaemon: the program of the running service, or its registered one before the first start
function Get-ServiceDaemon {
  $r = @{ exe = ''; how = 'no service'; sha = '' }
  $s = Get-CimInstance Win32_Service -Filter "Name='sentinel-dvpnd`$c1'"
  if (-not $s) { return $r }
  $r.how = 'running'
  if ($s.ProcessId) { $r.exe = [string](Get-CimInstance Win32_Process -Filter "ProcessId=$($s.ProcessId)").ExecutablePath }
  if (-not $r.exe) { $r.how = "service $($s.State)"; if ("$($s.PathName)" -match '^"([^"]+)"|^(\S+)') { $r.exe = "$($Matches[1])$($Matches[2])" } }
  if ($r.exe) { $r.sha = (Get-FileHash -Algorithm SHA256 -LiteralPath $r.exe).Hash.ToLowerInvariant() }
  return $r
}

if ($Check) {
  $want = Get-BundleDaemonSha
  $d = Get-ServiceDaemon
  $ok = [bool]($want -and $d.sha -ceq $want)
  [ordered]@{ ok = $ok; step = 'daemon-hash'; program = $d.exe; state = $d.how; sha256 = $d.sha; bundle = $want } | ConvertTo-Json -Compress
  if ($ok) { exit 0 } else { exit 1 }
}

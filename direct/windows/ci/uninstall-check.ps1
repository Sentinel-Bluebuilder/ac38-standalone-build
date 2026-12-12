# --- direct/windows/ci/uninstall-check.ps1: the documented uninstall commands, run as written, then a plain reinstall ---
# For a throwaway runner only: it removes the kit, the service and the DEVICE key. It refuses to run elsewhere.
# close-all.ps1 (the first documented step) is not run here: this machine's wallet is empty and has nothing open.
# Afterwards this repo's get.ps1 installs the release in GET_RELEASE (its two placeholders filled in, as release.sh does),
# and then this repo's install.ps1 runs plain, with nothing set but the direct\RELEASE that get.ps1 wrote.
# Last stdout line: JSON; exit 0 only when every check passed.
$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { [Console]::Error.WriteLine('only for a GitHub Actions runner: it deletes the device key'); exit 3 }
if (-not $env:GET_RELEASE) { [Console]::Error.WriteLine('set GET_RELEASE'); exit 3 }
$script:PASS = 0; $script:FAIL = 0
function Check([string]$name, [bool]$ok, [string]$saw = '') {
  if ($ok) { $script:PASS++ } else { $script:FAIL++ }
  Write-Output ("{0,-24} {1} {2}" -f $name, $(if ($ok) { 'PASS' } else { 'FAIL' }), $saw)
}
$ENVKEY = 'SYSTEM\CurrentControlSet\Control\Session Manager\Environment'
function Get-RawPath {
  $k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey($ENVKEY)
  try { return @{ text = [string]$k.GetValue('Path', '', 'DoNotExpandEnvironmentNames'); kind = [string]$k.GetValueKind('Path') } } finally { $k.Close() }
}
$kitBin = "$env:ProgramFiles\Agentic Privacy\bin"
$ownerKey = "$env:USERPROFILE\.sentinel-dvpn\keys\owner.json"
$tapctl = "$env:ProgramFiles\OpenVPN\bin\tapctl.exe"
$user = "$env:USERDOMAIN\$env:USERNAME"
$keyBefore = (Get-FileHash -Algorithm SHA256 -LiteralPath $ownerKey).Hash
$pathBefore = Get-RawPath

# a check that cannot fail proves nothing: everything below must be there first
Check before-service ([bool](Get-Service -Name 'sentinel-dvpnd$c1' -ErrorAction SilentlyContinue))
Check before-kit (Test-Path -LiteralPath "$kitBin\sentinel-dvpnd.exe")
Check before-instance (Test-Path -LiteralPath "$env:ProgramData\sentinel-dvpn\c1\config.toml")
Check before-adapter ((& $tapctl list | Out-String) -match 'OpenVPN Wintun')
Check before-path (@($pathBefore.text -split ';') -contains $kitBin)
Check before-group ((net.exe localgroup sentinel-dvpn | Out-String) -match [regex]::Escape($env:USERNAME))

# --- the commands, as documented ---
$ErrorActionPreference = 'Continue'   # stderr of a program is not an error in 5.1; each exit code is checked instead
& "$env:ProgramFiles\Agentic Privacy\bin\sentinel-dvpnd.exe" service uninstall --instance c1 2>&1 | ForEach-Object { "  $_" }
Check cmd-service ($LASTEXITCODE -eq 0) "exit $LASTEXITCODE"
$ErrorActionPreference = 'Stop'
Remove-Item -LiteralPath "$env:ProgramData\sentinel-dvpn\c1" -Recurse -Force
Remove-Item -LiteralPath "$env:ProgramFiles\Agentic Privacy" -Recurse -Force
if (Test-Path -LiteralPath "$env:LOCALAPPDATA\sentinel-direct") { Remove-Item -LiteralPath "$env:LOCALAPPDATA\sentinel-direct" -Recurse -Force }
$k = [Microsoft.Win32.Registry]::LocalMachine.OpenSubKey('SYSTEM\CurrentControlSet\Control\Session Manager\Environment', $true)
$k.SetValue('Path', ((("" + $k.GetValue('Path', '', 'DoNotExpandEnvironmentNames')) -split ';' | Where-Object { $_ -and $_ -ne "$env:ProgramFiles\Agentic Privacy\bin" }) -join ';'), 'ExpandString')
$k.Close()
# the desktop app has an adapter of the same name and may use the same group: both go only when no instance is left
function Remove-Shared {
  $ErrorActionPreference = 'Continue'
  if (-not (Get-ChildItem -LiteralPath "$env:ProgramData\sentinel-dvpn" -Directory -Force -ErrorAction SilentlyContinue)) {
    & "$env:ProgramFiles\OpenVPN\bin\tapctl.exe" delete "OpenVPN Wintun" 2>&1 | ForEach-Object { "  $_" }
    net localgroup sentinel-dvpn "$env:USERDOMAIN\$env:USERNAME" /delete 2>&1 | ForEach-Object { "  $_" }
  }
}
Write-Output "  left in ProgramData\sentinel-dvpn: $(@(Get-ChildItem -LiteralPath "$env:ProgramData\sentinel-dvpn" -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name }) -join ' ')"
# first with another instance present (a folder stands in for the app's c0): nothing shared may go
$other = "$env:ProgramData\sentinel-dvpn\c0"
[void](New-Item -ItemType Directory -Force -Path $other)
Remove-Shared
Check other-adapter-kept ((& $tapctl list | Out-String) -match 'OpenVPN Wintun')
Check other-group-kept ((net.exe localgroup sentinel-dvpn | Out-String) -match [regex]::Escape($env:USERNAME))
Remove-Item -LiteralPath $other -Recurse -Force
Remove-Shared

# --- what is left ---
Check gone-service (-not (Get-Service -Name 'sentinel-dvpnd$c1' -ErrorAction SilentlyContinue))
Check gone-kit (-not (Test-Path -LiteralPath "$env:ProgramFiles\Agentic Privacy"))
Check gone-instance (-not (Test-Path -LiteralPath "$env:ProgramData\sentinel-dvpn\c1"))
Check gone-adapter (-not ((& $tapctl list | Out-String) -match 'OpenVPN Wintun'))
Check gone-group (-not ((net.exe localgroup sentinel-dvpn | Out-String) -match [regex]::Escape($env:USERNAME)))
$pathAfter = Get-RawPath
$want = @($pathBefore.text -split ';' | Where-Object { $_ -and $_ -ne $kitBin }) -join ';'
Check path-only-kit-gone ($pathAfter.text -ceq $want -and $pathAfter.kind -eq 'ExpandString') "entries $(@($pathBefore.text -split ';').Count) -> $(@($pathAfter.text -split ';').Count), $($pathAfter.kind)"
Check owner-key-kept ((Get-FileHash -Algorithm SHA256 -LiteralPath $ownerKey).Hash -eq $keyBefore)

# --- get.ps1 for GET_RELEASE, then a plain install.ps1 of this repo ---
$url = $env:GET_RELEASE.TrimEnd('/')
$tmp = Join-Path $env:TEMP 'uninstall-check'
[void](New-Item -ItemType Directory -Force -Path $tmp)
& curl.exe -fsSL --retry 3 -o "$tmp\SHA256SUMS" "$url/SHA256SUMS"
if ($LASTEXITCODE -ne 0) { throw "download of SHA256SUMS failed (curl $LASTEXITCODE)" }
$sumsSha = (Get-FileHash -Algorithm SHA256 -LiteralPath "$tmp\SHA256SUMS").Hash.ToLowerInvariant()
$get = [System.IO.File]::ReadAllText((Join-Path (Get-Location).Path 'direct\get.ps1')).Replace('@@RELEASE@@', $url).Replace('@@SUMS_SHA@@', $sumsSha)
[System.IO.File]::WriteAllText("$tmp\get.ps1", $get, [System.Text.Encoding]::ASCII)
$full = Join-Path (Get-Location).Path 'direct\RELEASE'
if (Test-Path -LiteralPath $full) { throw "$full is already there" }
$ps = Join-Path $PSHOME 'powershell.exe'
foreach ($n in 'BUNDLE_URL', 'BUNDLE_DIR', 'BUNDLE_SUMS_SHA256', 'RELEASE_FILE') { if (Test-Path "Env:\$n") { Remove-Item "Env:\$n" } }
$env:DIR = "$tmp\kit"
$ErrorActionPreference = 'Continue'
$out = @(& $ps -NoProfile -ExecutionPolicy Bypass -File "$tmp\get.ps1" 2> "$tmp\get.err"); $rc = $LASTEXITCODE
$ErrorActionPreference = 'Stop'
Check get ($rc -eq 0 -and "$($out[-1])".StartsWith('{"ok":true')) "exit $rc $($out[-1])"
$wrote = "$tmp\kit\direct\RELEASE"
$isThere = Test-Path -LiteralPath $wrote
Check get-wrote-release ($isThere -and [System.IO.File]::ReadAllText($wrote) -ceq "$url`n$sumsSha`n")
$rc = 1; $out = @('not run: no RELEASE file')
if ($isThere) {
  Copy-Item -LiteralPath $wrote -Destination $full
  # the daemon goes first, so the one found afterwards is the one this install put there
  Remove-Item -LiteralPath "$kitBin\sentinel-dvpnd.exe" -Force
  try {
    $ErrorActionPreference = 'Continue'
    $out = @(& $ps -NoProfile -ExecutionPolicy Bypass -File direct\install.ps1 2> "$tmp\install.err"); $rc = $LASTEXITCODE
  } finally { $ErrorActionPreference = 'Stop'; Remove-Item -LiteralPath $full -Force }
}
Check reinstall ($rc -eq 0 -and "$($out[-1])".StartsWith('{"ok":true')) "exit $rc $($out[-1])"
$said = if (Test-Path -LiteralPath "$tmp\install.err") { [System.IO.File]::ReadAllText("$tmp\install.err") } else { '' }
Check reinstall-from-release ($said.Contains("using the release these scripts came with: $url"))
$env:BUNDLE_URL = $url   # daemon-hash.ps1 compares with this release's own bundle
Check reinstall-owner-kept ((Get-FileHash -Algorithm SHA256 -LiteralPath $ownerKey).Hash -eq $keyBefore)
$h = @(& $ps -NoProfile -ExecutionPolicy Bypass -File direct\windows\ci\daemon-hash.ps1 -Check)
Check reinstall-daemon ($LASTEXITCODE -eq 0) "$($h[-1])"

Write-Output ('{"ok":' + $(if ($script:FAIL) { 'false' } else { 'true' }) + ',"step":"uninstall-check","pass":' + $script:PASS + ',"fail":' + $script:FAIL + '}')
if ($script:FAIL) { exit 1 } else { exit 0 }

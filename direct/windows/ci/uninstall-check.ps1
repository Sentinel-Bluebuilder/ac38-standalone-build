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
# Invoke-Child <script> <name>: stdout lines back; stderr in $tmp\<name>.err and the evidence. Start-Process keeps stderr
# as it came (5.1's own 2> breaks long lines)
function Invoke-Child([string]$file, [string]$name) {
  $p = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$file`"") `
    -RedirectStandardOutput "$tmp\$name.out" -RedirectStandardError "$tmp\$name.err" -NoNewWindow -Wait -PassThru
  $script:CHILD_RC = $p.ExitCode
  if ($env:EV) { foreach ($x in 'out', 'err') { Copy-Item -LiteralPath "$tmp\$name.$x" -Destination (Join-Path $env:EV "uninstall-$name.$x") } }
  return @([System.IO.File]::ReadAllLines("$tmp\$name.out") | Where-Object { $_.Trim() })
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
Check before-group-listed ((net.exe localgroup | Out-String) -match '(?m)^\*sentinel-dvpn\s*$')
Check before-group ((net.exe localgroup sentinel-dvpn | Out-String) -match [regex]::Escape($env:USERNAME))

# a second real instance, as the desktop app has one: what both use must survive the first uninstall
$tmp = Join-Path $env:TEMP 'uninstall-check'
[void](New-Item -ItemType Directory -Force -Path $tmp)
Copy-Item -LiteralPath "$kitBin\sentinel-dvpnd.exe" -Destination "$tmp\sentinel-dvpnd.exe"   # the kit folder is gone when c0 goes
$owner = [string]((& "$kitBin\sentinel-dvpn.exe" key show owner | Out-String) | ConvertFrom-Json).public_key
$ErrorActionPreference = 'Continue'
& "$tmp\sentinel-dvpnd.exe" init --instance c0 --owner $owner --plain-key 2>&1 | ForEach-Object { "  $_" }
& "$tmp\sentinel-dvpnd.exe" service install --instance c0 2>&1 | ForEach-Object { "  $_" }
$ErrorActionPreference = 'Stop'
Check before-other ([bool](Get-Service -Name 'sentinel-dvpnd$c0' -ErrorAction SilentlyContinue))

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
# the desktop app uses an adapter of the same name: it goes only when no other instance's service is left
# (the sentinel-dvpn group needs no command: "service uninstall" deletes it by the same rule)
function Remove-Adapter {
  $ErrorActionPreference = 'Continue'
  if (-not (Get-Service -Name 'sentinel-dvpnd$*')) { & "$env:ProgramFiles\OpenVPN\bin\tapctl.exe" delete "OpenVPN Wintun" 2>&1 | ForEach-Object { "  $_" } }
}
Remove-Adapter
Check other-adapter-kept ((& $tapctl list | Out-String) -match 'OpenVPN Wintun')
Check other-group-kept ((net.exe localgroup sentinel-dvpn | Out-String) -match [regex]::Escape($env:USERNAME))
Check other-service-kept ([bool](Get-Service -Name 'sentinel-dvpnd$c0' -ErrorAction SilentlyContinue))
Check other-home-kept (Test-Path -LiteralPath "$env:ProgramData\sentinel-dvpn\c0\config.toml")
$ErrorActionPreference = 'Continue'
& "$tmp\sentinel-dvpnd.exe" service uninstall --instance c0 2>&1 | ForEach-Object { "  $_" }
$ErrorActionPreference = 'Stop'
Remove-Item -LiteralPath "$env:ProgramData\sentinel-dvpn\c0" -Recurse -Force
Remove-Adapter

# --- what is left ---
Check gone-service (-not (Get-Service -Name 'sentinel-dvpnd$c1' -ErrorAction SilentlyContinue))
Check gone-kit (-not (Test-Path -LiteralPath "$env:ProgramFiles\Agentic Privacy"))
Check gone-instance (-not (Test-Path -LiteralPath "$env:ProgramData\sentinel-dvpn\c1"))
Check gone-adapter (-not ((& $tapctl list | Out-String) -match 'OpenVPN Wintun'))
Check gone-group (-not ((net.exe localgroup | Out-String) -match '(?m)^\*sentinel-dvpn\s*$'))
$pathAfter = Get-RawPath
$want = @($pathBefore.text -split ';' | Where-Object { $_ -and $_ -ne $kitBin }) -join ';'
Check path-only-kit-gone ($pathAfter.text -ceq $want -and $pathAfter.kind -eq 'ExpandString') "entries $(@($pathBefore.text -split ';').Count) -> $(@($pathAfter.text -split ';').Count), $($pathAfter.kind)"
Check owner-key-kept ((Get-FileHash -Algorithm SHA256 -LiteralPath $ownerKey).Hash -eq $keyBefore)

# --- get.ps1 for GET_RELEASE, then a plain install.ps1 of this repo ---
$url = $env:GET_RELEASE.TrimEnd('/')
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
$out = @(Invoke-Child "$tmp\get.ps1" get); $rc = $script:CHILD_RC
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
    $out = @(Invoke-Child direct\install.ps1 install); $rc = $script:CHILD_RC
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

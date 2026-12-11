# --- direct/soltx.ps1: build, check and sign one Solana transaction, in PowerShell only (Windows twin of soltx.py) ---
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\soltx.ps1 pubkey <keyfile>     # the key file's address
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\soltx.ps1 oncurve <address>    # exit 0 if a wallet key
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\soltx.ps1 selfcheck            # RFC 8032 test 1, exit 0/1
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\soltx.ps1 build <keyfile> <signer> <blockhash> <msg.bin> sol|token <args...>
#   powershell -NoProfile -ExecutionPolicy Bypass -File direct\soltx.ps1 check <msg.bin> <signer> sol|token <args...>
#
# sol   <to> <lamports>: one System Program transfer.
# token <source token account> <mint> <destination token account> <amount> <decimals> <token program> <rent to>:
#       Token(-2022) transferChecked of <amount> base units (skipped when 0), then closeAccount of the source,
#       whose rent lamports go to <rent to>. One transaction, one signature.
#
# Windows has no python3 or openssl by default, so the ed25519 signature is computed here with
# System.Numerics.BigInteger and .NET SHA-512 (RFC 8032, section 5.1.6). Before any signature the signer runs
# RFC 8032 test 1 and refuses to sign if it does not reproduce the published signature; it also derives the
# public key from the seed and refuses if it differs from the key file's second half.
# lib.ps1 dot-sources this file; run directly, it is the CLI above. ASCII only: PowerShell 5.1 reads cp1252.

$script:BI = [System.Numerics.BigInteger]
$script:B58A = '123456789' + 'ABCDEFGHJKLMNPQRSTUVWXYZ' + 'abcdefghijkmnopqrstuvwxyz'

# --- bytes ---
function ConvertTo-Hex([byte[]]$b) { return (($b | ForEach-Object { $_.ToString('x2') }) -join '') }
function ConvertFrom-Hex([string]$h) {
  $out = New-Object byte[] ($h.Length / 2)
  for ($i = 0; $i -lt $out.Length; $i++) { $out[$i] = [Convert]::ToByte($h.Substring(2 * $i, 2), 16) }
  return , $out
}
function Join-Bytes {
  $l = New-Object 'System.Collections.Generic.List[byte]'
  foreach ($a in $args) { if ($null -ne $a) { $l.AddRange([byte[]]$a) } }
  return , $l.ToArray()
}
function Get-Sha512([byte[]]$data) {
  $h = [System.Security.Cryptography.SHA512]::Create()
  try { return , $h.ComputeHash($data) } finally { $h.Dispose() }
}

# --- base58 ---
function ConvertTo-Base58([byte[]]$b) {
  $n = $BI::Zero
  foreach ($x in $b) { $n = $BI::Add($BI::Multiply($n, 256), $x) }
  $s = New-Object System.Text.StringBuilder
  while ($n.Sign -gt 0) {
    $r = $BI::Remainder($n, 58)
    $n = $BI::Divide($n, 58)
    [void]$s.Insert(0, $B58A[[int]$r])
  }
  foreach ($x in $b) { if ($x -eq 0) { [void]$s.Insert(0, '1') } else { break } }
  return $s.ToString()
}
function ConvertFrom-Base58([string]$s, [int]$want = 32) {
  $n = $BI::Zero
  foreach ($c in $s.ToCharArray()) {
    $i = $B58A.IndexOf($c)
    if ($i -lt 0) { throw "not base58: $s" }
    $n = $BI::Add($BI::Multiply($n, 58), $i)
  }
  $big = New-Object 'System.Collections.Generic.List[byte]'
  while ($n.Sign -gt 0) { $big.Insert(0, [byte][int]$BI::Remainder($n, 256)); $n = $BI::Divide($n, 256) }
  $lead = 0; foreach ($c in $s.ToCharArray()) { if ($c -eq '1') { $lead++ } else { break } }
  $out = Join-Bytes (New-Object byte[] $lead) $big.ToArray()
  if ($want -gt 0 -and $out.Length -ne $want) { throw "not a $want-byte address: $s" }
  return , $out
}

# --- key file: a 64-number JSON array (seed, then public key), as solana-keygen and sentinel-dvpn write it ---
function Read-KeyFile([string]$path) {
  $j = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
  $arr = @($j)
  if ($arr.Count -ne 64) { throw 'not a 64-number Solana keypair array' }
  $b = New-Object byte[] 64
  for ($i = 0; $i -lt 64; $i++) {
    $v = $arr[$i]
    if (-not ($v -is [int] -or $v -is [long]) -or $v -lt 0 -or $v -gt 255) { throw 'not a 64-number Solana keypair array' }
    $b[$i] = [byte]$v
  }
  return , $b
}
function Get-KeyFileAddress([string]$path) {
  $k = Read-KeyFile $path
  return ConvertTo-Base58 ([byte[]]$k[32..63])
}

# --- ed25519 (RFC 8032), extended coordinates ---
$script:EdP = $BI::Subtract($BI::Pow(2, 255), 19)
$script:EdL = $BI::Add($BI::Pow(2, 252), $BI::Parse('27742317777372353535851937790883648493'))
function Edm($x) { $r = $BI::Remainder($x, $EdP); if ($r.Sign -lt 0) { $r = $BI::Add($r, $EdP) }; return $r }
function Edinv($x) { return $BI::ModPow($x, $BI::Subtract($EdP, 2), $EdP) }
$script:EdD = Edm ($BI::Multiply(-121665, (Edinv 121666)))
$script:EdD2 = Edm ($BI::Multiply($EdD, 2))
$script:EdSqrtM1 = $BI::ModPow(2, $BI::Divide($BI::Subtract($EdP, 1), 4), $EdP)

function ConvertFrom-LE([byte[]]$b) { return [System.Numerics.BigInteger]::new([byte[]](Join-Bytes $b ([byte[]]@(0)))) }
function ConvertTo-LE32($v) {
  $src = $v.ToByteArray(); $out = New-Object byte[] 32
  [Array]::Copy($src, $out, [Math]::Min(32, $src.Length))
  return , $out
}
# x for y on the curve with the given sign bit, or $null when y is not on it
function Get-EdX($y, [int]$sign) {
  $y2 = Edm ($BI::Multiply($y, $y))
  $u = Edm ($BI::Subtract($y2, 1)); $v = Edm ($BI::Add($BI::Multiply($EdD, $y2), 1))
  $x2 = Edm ($BI::Multiply($u, (Edinv $v)))
  if ($x2.IsZero) { if ($sign -eq 1) { return $null }; return $BI::Zero }
  $x = $BI::ModPow($x2, $BI::Divide($BI::Add($EdP, 3), 8), $EdP)
  if (-not (Edm ($BI::Subtract($BI::Multiply($x, $x), $x2))).IsZero) { $x = Edm ($BI::Multiply($x, $EdSqrtM1)) }
  if (-not (Edm ($BI::Subtract($BI::Multiply($x, $x), $x2))).IsZero) { return $null }
  if ([int]($BI::Remainder($x, 2)) -ne $sign) { $x = $BI::Subtract($EdP, $x) }
  return $x
}
$script:EdBy = Edm ($BI::Multiply(4, (Edinv 5)))
$script:EdBx = Get-EdX $EdBy 0
$script:EdB = @($EdBx, $EdBy, $BI::One, (Edm ($BI::Multiply($EdBx, $EdBy))))

function Add-EdPoint($p1, $p2) {
  $a = Edm ($BI::Multiply($BI::Subtract($p1[1], $p1[0]), $BI::Subtract($p2[1], $p2[0])))
  $b = Edm ($BI::Multiply($BI::Add($p1[1], $p1[0]), $BI::Add($p2[1], $p2[0])))
  $c = Edm ($BI::Multiply($BI::Multiply($p1[3], $EdD2), $p2[3]))
  $d = Edm ($BI::Multiply($BI::Multiply($p1[2], 2), $p2[2]))
  $e = $BI::Subtract($b, $a); $f = $BI::Subtract($d, $c); $g = $BI::Add($d, $c); $h = $BI::Add($b, $a)
  return @((Edm ($BI::Multiply($e, $f))), (Edm ($BI::Multiply($g, $h))), (Edm ($BI::Multiply($f, $g))), (Edm ($BI::Multiply($e, $h))))
}
function Get-EdMul([byte[]]$k) {   # k * B, k as 32 little-endian bytes
  $q = @($BI::Zero, $BI::One, $BI::One, $BI::Zero)
  for ($i = 255; $i -ge 0; $i--) {
    $q = Add-EdPoint $q $q
    if ((($k[$i -shr 3] -shr ($i -band 7)) -band 1) -eq 1) { $q = Add-EdPoint $q $EdB }
  }
  return , $q
}
function ConvertTo-EdBytes($pt) {
  $zi = Edinv $pt[2]
  $x = Edm ($BI::Multiply($pt[0], $zi)); $y = Edm ($BI::Multiply($pt[1], $zi))
  $out = ConvertTo-LE32 $y
  if (-not $x.IsEven) { $out[31] = $out[31] -bor 0x80 }
  return , $out
}
function Get-EdSecret([byte[]]$seed) {
  $h = Get-Sha512 $seed
  $a = [byte[]]$h[0..31]; $a[0] = $a[0] -band 248; $a[31] = ($a[31] -band 127) -bor 64
  return @{ a = $a; prefix = [byte[]]$h[32..63] }
}
function Get-Ed25519Public([byte[]]$seed) {
  $s = Get-EdSecret $seed
  return , (ConvertTo-EdBytes (Get-EdMul $s.a))
}
function Invoke-Ed25519Sign([byte[]]$seed, [byte[]]$msg) {
  $s = Get-EdSecret $seed
  $pub = ConvertTo-EdBytes (Get-EdMul $s.a)
  $r = $BI::Remainder((ConvertFrom-LE (Get-Sha512 (Join-Bytes $s.prefix $msg))), $EdL)
  $rb = ConvertTo-EdBytes (Get-EdMul (ConvertTo-LE32 $r))
  $k = $BI::Remainder((ConvertFrom-LE (Get-Sha512 (Join-Bytes $rb $pub $msg))), $EdL)
  $sv = $BI::Remainder($BI::Add($r, $BI::Multiply($k, (ConvertFrom-LE $s.a))), $EdL)
  return , (Join-Bytes $rb (ConvertTo-LE32 $sv))
}
# RFC 8032 section 7.1, TEST 1 (empty message): the signer refuses to sign unless it reproduces it
function Test-Ed25519 {
  $seed = ConvertFrom-Hex '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'
  $pub = ConvertTo-Hex (Get-Ed25519Public $seed)
  $sig = ConvertTo-Hex (Invoke-Ed25519Sign $seed (New-Object byte[] 0))
  return ($pub -eq 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a' -and
    $sig -eq 'e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b')
}
# an ed25519 public key (a wallet someone can sign for) decompresses to a curve point; a PDA does not
function Test-OnCurve([string]$addr) {
  $b = ConvertFrom-Base58 $addr
  $sign = ($b[31] -shr 7) -band 1
  $yb = [byte[]]$b.Clone(); $yb[31] = $yb[31] -band 0x7f
  $y = ConvertFrom-LE $yb
  if ($y.CompareTo($EdP) -ge 0) { return $false }
  return ($null -ne (Get-EdX $y $sign))
}

# --- message ---
function Get-ShortVec([int]$n) {
  $l = New-Object 'System.Collections.Generic.List[byte]'
  while ($true) {
    $b = $n -band 0x7f; $n = $n -shr 7
    if ($n) { $l.Add([byte]($b -bor 0x80)) } else { $l.Add([byte]$b); return , $l.ToArray() }
  }
}
function New-SolAcc([string]$a, [bool]$s, [bool]$w) { return [pscustomobject]@{ a = $a; s = $s; w = $w } }
function New-SolIx([string]$prog, [object[]]$accs, [byte[]]$data) { return [pscustomobject]@{ prog = $prog; accs = $accs; data = $data } }
function Get-LE([string]$kind, $v) {
  switch ($kind) {
    'u32' { return , [BitConverter]::GetBytes([uint32]$v) }
    'u64' { return , [BitConverter]::GetBytes([uint64]$v) }
  }
}
$script:SystemProgram = '11111111111111111111111111111111'

function Get-SolIxs([string]$signer, [string]$kind, [string[]]$rest) {
  if ($kind -eq 'sol') {
    if ($rest.Count -ne 2) { throw 'sol needs <to> <lamports>' }
    $lam = [uint64]::Parse($rest[1])
    return , @(New-SolIx $SystemProgram @((New-SolAcc $signer $true $true), (New-SolAcc $rest[0] $false $true)) (Join-Bytes (Get-LE u32 2) (Get-LE u64 $lam)))
  }
  if ($kind -eq 'token') {
    if ($rest.Count -ne 7) { throw 'token needs <source> <mint> <destination> <amount> <decimals> <program> <rent to>' }
    $src, $mint, $dst, $amt, $dec, $prog, $rentTo = $rest
    $ixs = @()
    $amount = [uint64]::Parse($amt)
    if ($amount -gt 0) {   # TokenInstruction::TransferChecked = 12: source, mint, destination, owner
      $ixs += New-SolIx $prog @((New-SolAcc $src $false $true), (New-SolAcc $mint $false $false), (New-SolAcc $dst $false $true), (New-SolAcc $signer $true $false)) (Join-Bytes ([byte[]]@(12)) (Get-LE u64 $amount) ([byte[]]@([byte]::Parse($dec))))
    }
    # TokenInstruction::CloseAccount = 9: account, rent destination, owner
    $ixs += New-SolIx $prog @((New-SolAcc $src $false $true), (New-SolAcc $rentTo $false $true), (New-SolAcc $signer $true $false)) ([byte[]]@(9))
    return , $ixs
  }
  throw "unknown kind $kind"
}

function New-SolMessage([string]$payer, [string]$blockhash, [object[]]$ixs) {
  $order = New-Object 'System.Collections.Generic.List[string]'
  $sig = @{}; $wr = @{}
  $order.Add($payer); $sig[$payer] = $true; $wr[$payer] = $true
  foreach ($ix in $ixs) {
    foreach ($acc in $ix.accs) {
      if (-not $order.Contains($acc.a)) { $order.Add($acc.a); $sig[$acc.a] = $false; $wr[$acc.a] = $false }
      $sig[$acc.a] = $sig[$acc.a] -or $acc.s; $wr[$acc.a] = $wr[$acc.a] -or $acc.w
    }
    if (-not $order.Contains($ix.prog)) { $order.Add($ix.prog); $sig[$ix.prog] = $false; $wr[$ix.prog] = $false }
  }
  $signers = @($order | Where-Object { $sig[$_] })
  if ($signers.Count -ne 1 -or $signers[0] -ne $payer) { throw 'only the payer may sign' }
  $rest = @($order | Select-Object -Skip 1)
  $keys = @($payer) + @($rest | Where-Object { $wr[$_] }) + @($rest | Where-Object { -not $wr[$_] })
  $roUnsigned = @($keys | Select-Object -Skip 1 | Where-Object { -not $wr[$_] }).Count
  $l = New-Object 'System.Collections.Generic.List[byte]'
  $l.AddRange([byte[]]@(1, 0, [byte]$roUnsigned)); $l.AddRange((Get-ShortVec $keys.Count))
  foreach ($k in $keys) { $l.AddRange((ConvertFrom-Base58 $k)) }
  $l.AddRange((ConvertFrom-Base58 $blockhash)); $l.AddRange((Get-ShortVec $ixs.Count))
  foreach ($ix in $ixs) {
    $l.Add([byte][Array]::IndexOf($keys, $ix.prog)); $l.AddRange((Get-ShortVec $ix.accs.Count))
    foreach ($acc in $ix.accs) { $l.Add([byte][Array]::IndexOf($keys, $acc.a)) }
    $l.AddRange((Get-ShortVec $ix.data.Length)); $l.AddRange([byte[]]$ix.data)
  }
  return , $l.ToArray()
}

function Read-ShortVec([byte[]]$b, [ref]$i) {
  $n = 0; $s = 0
  while ($true) { $c = $b[$i.Value]; $i.Value++; $n = $n -bor (($c -band 0x7f) -shl $s); $s += 7; if (-not ($c -band 0x80)) { return $n } }
}
function Read-SolMessage([byte[]]$b) {
  $i = 3
  $nkeys = Read-ShortVec $b ([ref]$i)
  $keys = @(); for ($k = 0; $k -lt $nkeys; $k++) { $keys += ConvertTo-Base58 ([byte[]]$b[($i + 32 * $k)..($i + 32 * $k + 31)]) }
  $i += 32 * $nkeys + 32
  $nix = Read-ShortVec $b ([ref]$i)
  $ixs = @()
  for ($x = 0; $x -lt $nix; $x++) {
    $prog = $keys[$b[$i]]; $i++
    $nacc = Read-ShortVec $b ([ref]$i)
    $accs = @(); for ($a = 0; $a -lt $nacc; $a++) { $accs += $keys[$b[$i + $a]] }
    $i += $nacc
    $dlen = Read-ShortVec $b ([ref]$i)
    $data = if ($dlen -gt 0) { [byte[]]$b[$i..($i + $dlen - 1)] } else { New-Object byte[] 0 }
    $i += $dlen
    $ixs += [pscustomobject]@{ prog = $prog; accs = $accs; data = $data }
  }
  if ($i -ne $b.Length) { throw 'trailing bytes after the instructions' }
  return [pscustomobject]@{ signatures = $b[0]; signer = $keys[0]; keys = $keys; ixs = $ixs }
}
function Get-SolIxText([string]$prog, [string[]]$accs, [byte[]]$data) {
  if ($prog -eq $SystemProgram -and $data.Length -eq 12 -and [BitConverter]::ToUInt32($data, 0) -eq 2) {
    return ('System transfer {0} lamports {1} -> {2}' -f [BitConverter]::ToUInt64($data, 4), $accs[0], $accs[1])
  }
  if ($data.Length -eq 10 -and $data[0] -eq 12) {
    return ('transferChecked {0} base units {1} -> {2} (mint {3})' -f [BitConverter]::ToUInt64($data, 1), $accs[0], $accs[2], $accs[1])
  }
  if ($data.Length -eq 1 -and $data[0] -eq 9) { return ('closeAccount {0} (rent to {1})' -f $accs[0], $accs[1]) }
  return ('program {0} accounts {1} data {2}' -f $prog, ($accs -join ','), (ConvertTo-Hex $data))
}
# W30: decode the message that will be signed, from its bytes, and compare every field with the intended send.
# Returns @{ ok; text }: ok false = any difference, and the caller signs nothing.
function Test-SolMessage([byte[]]$msg, [string]$signer, [string]$kind, [string[]]$rest) {
  $m = Read-SolMessage $msg
  $want = Get-SolIxs $signer $kind $rest
  $bad = @()
  if ($m.signatures -ne 1 -or $m.signer -ne $signer) { $bad += ('signer: message {0} ({1} signatures), wanted {2} alone' -f $m.signer, $m.signatures, $signer) }
  if ($m.ixs.Count -ne $want.Count) { $bad += ('instructions: message has {0}, wanted {1}' -f $m.ixs.Count, $want.Count) }
  for ($n = 0; $n -lt [Math]::Min($m.ixs.Count, $want.Count); $n++) {
    $g = $m.ixs[$n]; $w = $want[$n]; $wa = @($w.accs | ForEach-Object { $_.a })
    $same = ($g.prog -eq $w.prog) -and (($g.accs -join ',') -eq ($wa -join ',')) -and ((ConvertTo-Hex $g.data) -eq (ConvertTo-Hex $w.data))
    if (-not $same) { $bad += ('instruction {0}: message "{1}", wanted "{2}"' -f $n, (Get-SolIxText $g.prog $g.accs $g.data), (Get-SolIxText $w.prog $wa $w.data)) }
  }
  if ($bad.Count) { return @{ ok = $false; text = ($bad -join '; ') } }
  return @{ ok = $true; text = ('checked: ' + ((@($m.ixs | ForEach-Object { Get-SolIxText $_.prog $_.accs $_.data })) -join '; ') + " (signer $($m.signer))") }
}

# --- CLI (not when dot-sourced) ---
if ($MyInvocation.InvocationName -eq '.') { return }
$ErrorActionPreference = 'Stop'
try {
  $cmd = if ($args.Count) { [string]$args[0] } else { '' }
  switch ($cmd) {
    'pubkey' { [Console]::Out.WriteLine((Get-KeyFileAddress $args[1])); exit 0 }
    'oncurve' { if (Test-OnCurve $args[1]) { exit 0 } else { exit 1 } }
    'selfcheck' { if (Test-Ed25519) { [Console]::Out.WriteLine('ok: RFC 8032 test 1'); exit 0 } else { [Console]::Out.WriteLine('FAIL: RFC 8032 test 1'); exit 1 } }
    'check' {
      $r = Test-SolMessage ([System.IO.File]::ReadAllBytes($args[1])) $args[2] $args[3] ([string[]]@($args | Select-Object -Skip 4))
      [Console]::Out.WriteLine($r.text); if ($r.ok) { exit 0 } else { exit 1 }
    }
    'build' {   # build <keyfile> <signer> <blockhash> <msg.bin> <kind> <args...>: the message only, unsigned
      $k = Read-KeyFile $args[1]
      if ((ConvertTo-Base58 ([byte[]]$k[32..63])) -ne $args[2]) { throw "key file public key does not match $($args[2])" }
      $ixs = Get-SolIxs $args[2] $args[5] ([string[]]@($args | Select-Object -Skip 6))
      [System.IO.File]::WriteAllBytes($args[4], (New-SolMessage $args[2] $args[3] $ixs))
      exit 0
    }
    default { [Console]::Error.WriteLine('usage: soltx.ps1 pubkey|oncurve|selfcheck|check|build ...'); exit 3 }
  }
} catch {
  [Console]::Error.WriteLine("soltx.ps1 $cmd failed: $($_.Exception.Message)")
  exit 1
}

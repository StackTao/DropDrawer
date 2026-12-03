param([string]$AssetDirectory, [string]$SkillDirectory)
$ErrorActionPreference = 'Stop'
$nativeArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$arch = switch ($nativeArch) { 'AMD64' { 'x64' } 'ARM64' { 'arm64' } default { $nativeArch } }
if ($arch -notin 'x64','arm64') { throw "Unsupported CPU: $arch" }
$name = "dropdrawer-windows-$arch.exe"
$tmp = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString()))
try {
    $exe = Join-Path $tmp.FullName $name
    foreach ($file in $name, "$name.sha256") {
        $target = Join-Path $tmp.FullName $file
        if ($AssetDirectory) { Copy-Item -LiteralPath (Join-Path $AssetDirectory $file) -Destination $target }
        else { Invoke-WebRequest -UseBasicParsing "https://github.com/StackTao/DropDrawer/releases/latest/download/$file" -OutFile $target }
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($exe)
    try { $digest = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $stream.Dispose(); $sha.Dispose() }
    if ((Get-Content -Raw -LiteralPath "$exe.sha256").TrimEnd() -cne "$digest  $name") { throw 'CLI checksum mismatch' }
    $options = @('install')
    if ($SkillDirectory) { $options += @('--skill-dir', $SkillDirectory) }
    & $exe @options
    if ($LASTEXITCODE -ne 0) { throw "CLI installer exited with $LASTEXITCODE" }
} finally {
    Remove-Item -Recurse -Force -LiteralPath $tmp.FullName
}

param([string]$AssetDirectory, [string]$SkillDirectory)
$ErrorActionPreference = 'Stop'
$nativeArch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
$arch = switch ($nativeArch) { 'AMD64' { 'x64' } 'ARM64' { 'arm64' } default { $nativeArch } }
if ($arch -notin 'x64','arm64') { throw "Unsupported CPU: $arch" }
$name = "dropdrawer-windows-$arch.exe"
$tmp = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString()))
try {
    $exe = Join-Path $tmp.FullName $name
    $archive = Join-Path $tmp.FullName 'DropDrawer-CLI.zip'
    foreach ($file in 'DropDrawer-CLI.zip', 'SHA256SUMS.txt') {
        $target = Join-Path $tmp.FullName $file
        if ($AssetDirectory) { Copy-Item -LiteralPath (Join-Path $AssetDirectory $file) -Destination $target }
        else { Invoke-WebRequest -UseBasicParsing "https://github.com/StackTao/DropDrawer/releases/latest/download/$file" -OutFile $target }
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    $stream = [IO.File]::OpenRead($archive)
    try { $digest = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '').ToLowerInvariant() }
    finally { $stream.Dispose(); $sha.Dispose() }
    if ((Get-Content -LiteralPath (Join-Path $tmp.FullName 'SHA256SUMS.txt')) -cnotcontains "$digest  DropDrawer-CLI.zip") { throw 'CLI checksum mismatch' }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($archive)
    try { [IO.Compression.ZipFileExtensions]::ExtractToFile($zip.GetEntry($name), $exe) }
    finally { $zip.Dispose() }
    $options = @('install')
    if ($SkillDirectory) { $options += @('--skill-dir', $SkillDirectory) }
    & $exe @options
    if ($LASTEXITCODE -ne 0) { throw "CLI installer exited with $LASTEXITCODE" }
} finally {
    Remove-Item -Recurse -Force -LiteralPath $tmp.FullName
}

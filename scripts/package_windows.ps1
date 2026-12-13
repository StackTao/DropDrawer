# Run in pwsh 7.3+ from the checkout root after the x64 release and CRT copy.
[CmdletBinding()]
param(
    [ValidateSet('Development', 'Release', 'Store')]
    [string] $Mode = 'Development'
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$bundle = (Resolve-Path 'app/build/windows/x64/runner/Release').Path
$dist = (New-Item dist -ItemType Directory -Force).FullName
$version = (Select-String '^version:\s*([^+\s]+)\+(\d+)' app/pubspec.yaml).Matches[0].Groups
$sdk = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\makeappx.exe" |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
if (!$sdk) { throw 'Windows SDK MakeAppx is required' }
$signTool = Join-Path $sdk.DirectoryName 'signtool.exe'
$stage = New-Item -ItemType Directory -Path (Join-Path $env:TEMP ([guid]::NewGuid()))
$package = New-Item -ItemType Directory -Path (Join-Path $stage 'package')
$cert = $null
$timestamp = 'http://timestamp.digicert.com'
$inno = @("/DAppVersion=$($version[1].Value)")
function Set-ReleaseSignature($Path) {
    & $signTool sign /sha1 $cert.Thumbprint /fd SHA256 /tr $timestamp /td SHA256 $Path
    & $signTool verify /pa $Path
}
try {
    $sparse = $Mode -ne 'Store'
    if ($Mode -eq 'Release') {
        if (!$env:WINDOWS_PFX_BASE64 -or !$env:WINDOWS_PFX_PASSWORD) {
            throw 'A PFX certificate and password are required for a tagged installer'
        }
        $pfx = Join-Path $stage 'signing.pfx'
        [IO.File]::WriteAllBytes($pfx, [Convert]::FromBase64String($env:WINDOWS_PFX_BASE64))
        $password = ConvertTo-SecureString $env:WINDOWS_PFX_PASSWORD -AsPlainText -Force
        Remove-Item Env:WINDOWS_PFX_BASE64, Env:WINDOWS_PFX_PASSWORD
        $cert = Import-PfxCertificate -FilePath $pfx -Password $password -CertStoreLocation Cert:\CurrentUser\My |
            Where-Object HasPrivateKey | Select-Object -First 1
        if (!$cert) { throw 'PFX does not contain a signing identity' }
        Remove-Item $pfx
        foreach ($name in 'dropdrawer_app.exe', 'dropdrawer_p2p.dll', 'dropdrawer-push.exe', 'dropdrawer_explorer.dll') {
            Set-ReleaseSignature (Join-Path $bundle $name)
        }
        $inno += '/DSignedRelease'
        $inno += '/Sdropdrawer=$q{0}$q sign /sha1 {1} /fd SHA256 /tr {2} /td SHA256 $f' -f $signTool, $cert.Thumbprint, $timestamp
    }
    $manifest = Get-Content 'deploy/windows/AppxManifest.xml' -Raw
    if ($sparse) {
        $name = 'DropDrawer.Explorer'
        $display = 'DropDrawer'
        $publisher = if ($cert) { $cert.Subject } else { 'CN=DropDrawer Development' }
        $manifest = $manifest.Replace('@RUNTIME@', 'win32App').Replace('@ENTRY@', 'none')
        $manifest = $manifest.Replace('@EXTERNAL@', '<uap10:AllowExternalContent>true</uap10:AllowExternalContent>')
        $manifest = $manifest.Replace('@UNVIRTUALIZED@', '<rescap:Capability Name="unvirtualizedResources" />')
        $output = Join-Path $dist 'DropDrawer.Explorer.msix'
    } else {
        $name = $env:MSSTORE_IDENTITY
        $publisher = $env:MSSTORE_PUBLISHER
        $display = $env:MSSTORE_PUBLISHER_DISPLAY
        if (!$name -or !$publisher -or !$display) { throw 'Missing Microsoft Partner Center identity' }
        Copy-Item "$bundle\*" $package -Recurse
        $manifest = $manifest.Replace('@RUNTIME@', 'packagedClassicApp').Replace('@ENTRY@', 'default')
        $manifest = $manifest.Replace('@EXTERNAL@', '').Replace('@UNVIRTUALIZED@', '')
        $output = Join-Path $dist 'DropDrawer-Windows-x64.msix'
    }
    $manifest = $manifest.Replace('@NAME@', [Security.SecurityElement]::Escape($name))
    $manifest = $manifest.Replace('@DISPLAY@', [Security.SecurityElement]::Escape($display))
    $manifest = $manifest.Replace('@PUBLISHER@', [Security.SecurityElement]::Escape($publisher))
    # Reserve the fourth component for the Store and use the monotonic build number.
    $manifest.Replace('@VERSION@', "1.0.$($version[2].Value).0") |
        Set-Content (Join-Path $package 'AppxManifest.xml') -Encoding utf8
    Add-Type -AssemblyName System.Drawing
    $assets = New-Item -ItemType Directory -Path (Join-Path $package 'Assets') -Force
    $icon = [Drawing.Image]::FromFile((Resolve-Path app/assets/dropdrawer-icon.png).Path)
    try {
        foreach ($size in 44, 50, 150) {
            $logo = [Drawing.Bitmap]::new($icon, $size, $size)
            try { $logo.Save((Join-Path $assets "Logo$size.png"), [Drawing.Imaging.ImageFormat]::Png) }
            finally { $logo.Dispose() }
        }
    } finally { $icon.Dispose() }
    $pack = @('pack', '/o', '/d', $package.FullName, '/p', $output)
    if ($sparse) { $pack += '/nv' } # The executable and DLL are external.
    & $sdk.FullName @pack
    if (!$sparse) { return } # The Store signs the submitted MSIX.
    if ($cert) { Set-ReleaseSignature $output }
    & "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe" @inno 'deploy/windows/DropDrawer.iss'
    if ($cert) { & $signTool verify /pa (Join-Path $dist 'DropDrawer-Windows-x64-Setup.exe') }
} finally {
    if ($cert) { Remove-Item "Cert:\CurrentUser\My\$($cert.Thumbprint)" -DeleteKey }
    Remove-Item $stage -Recurse -Force
}

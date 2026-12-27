param(
    [Parameter(Mandatory)] [ValidatePattern('^[A-Za-z0-9.-]+$')] [string] $Identity,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $Publisher,
    [string] $PublisherDisplayName = 'SendCopy',
    [ValidatePattern('^\d+\.\d+\.\d+\.0$')] [string] $Version = '1.0.0.0'
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($PSVersionTable.PSVersion -lt [version]'7.4') { throw 'Run with PowerShell 7.4 or newer.' }
$parsedVersion = [version]$Version
$versionParts = @($parsedVersion.Major, $parsedVersion.Minor, $parsedVersion.Build)
if ($parsedVersion.Major -lt 1 -or ($versionParts | Where-Object { $_ -gt 65535 })) {
    throw 'Store version must start at 1 or higher and each part must be at most 65535.'
}

$sdkBin = "${env:ProgramFiles(x86)}\Windows Kits\10\bin"
$makeappx = Get-ChildItem $sdkBin -Directory | Sort-Object { try { [version]$_.Name } catch { [version]'0.0' } } -Descending |
    ForEach-Object { Join-Path $_.FullName 'x64\makeappx.exe' } | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $makeappx) { throw 'Windows SDK makeappx.exe was not found. Install the Windows SDK.' }

& "$PSScriptRoot/build.ps1" -Architecture x64
$output = "$PSScriptRoot/build/store"
$stage = Join-Path $output 'stage'
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item $stage -ItemType Directory -Force | Out-Null
Get-ChildItem "$PSScriptRoot/build/x64" -Force | Where-Object { $_.Extension -ne '.pdb' } |
    Copy-Item -Destination $stage -Recurse -Force
$assets = Join-Path $stage 'Assets'
New-Item $assets -ItemType Directory -Force | Out-Null
Copy-Item "$PSScriptRoot/store/Assets/*.png" $assets -Force
$root = Resolve-Path "$PSScriptRoot/../.."
Copy-Item "$root/LICENSE" "$stage/LICENSE.txt"
Copy-Item "$root/THIRD-PARTY-NOTICES.md" $stage

[xml]$manifest = Get-Content "$PSScriptRoot/store/AppxManifest.xml" -Raw
$identityNode = $manifest.DocumentElement.SelectSingleNode("*[local-name()='Identity']")
$identityNode.SetAttribute('Name', $Identity)
$identityNode.SetAttribute('Publisher', $Publisher)
$identityNode.SetAttribute('Version', $Version)
$displayNode = $manifest.DocumentElement.SelectSingleNode("*[local-name()='Properties']/*[local-name()='PublisherDisplayName']")
$displayNode.InnerText = $PublisherDisplayName
$manifest.Save("$stage/AppxManifest.xml")
$package = "$output/SendCopy_${Version}_x64.msix"
& $makeappx pack /d $stage /p $package /o
Write-Output $package

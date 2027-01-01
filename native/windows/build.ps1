# Builds the app in one folder that runs without other installations.
# Needs the .NET 10 SDK and Rust. The result is not signed.
param([ValidateSet('x64', 'arm64')] [string] $Architecture = 'x64')
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if ($PSVersionTable.PSVersion -lt [version]'7.4') { throw 'Run this with PowerShell 7.4 or newer (pwsh).' }

$root = Resolve-Path "$PSScriptRoot/../.."
$target = @{ x64 = 'x86_64-pc-windows-msvc'; arm64 = 'aarch64-pc-windows-msvc' }[$Architecture]
Push-Location "$root/rust-core"
# Put the C runtime into the core. Otherwise it needs Visual C++, which a new PC does not have.
try { cargo --config "target.$target.rustflags=['-Ctarget-feature=+crt-static']" build --locked --lib --release --target $target } finally { Pop-Location }
$core = "$root/rust-core/target/$target/release/sendcopy_core.dll"
# A RUSTFLAGS variable replaces the option above, so check the result.
if ([Text.Encoding]::Latin1.GetString([IO.File]::ReadAllBytes($core)) -match 'vcruntime\d+\w*\.dll') { throw "$core needs $($Matches[0]). Remove RUSTFLAGS and build again." }

$output = "$PSScriptRoot/build/$Architecture"
if (Test-Path $output) { Remove-Item $output -Recurse }
dotnet publish "$PSScriptRoot/App" -c Release -r "win-$Architecture" -o $output "-p:CoreLibrary=$core"
Push-Location "$root/native/mcp"
try { cargo --config "target.$target.rustflags=['-Ctarget-feature=+crt-static']" build --locked --release --target $target } finally { Pop-Location }
Copy-Item "$root/native/mcp/target/$target/release/sendcopy-mcp.exe" $output
Write-Output "$output/SendCopy.exe"

# Builds StorageTree.exe with the C# compiler that comes with Windows. Nothing to install.
#   -Version 1.2   marks a release; without it the version is 0.0, "built from source"
#   -Setup         also builds StorageTree-Setup.exe, which needs Inno Setup (https://jrsoftware.org)
param([string]$Version = '0.0', [string]$Out = $PSScriptRoot, [switch]$Setup)
$ErrorActionPreference = 'Stop'
if ($Version -notmatch '^\d+(\.\d+){1,2}$') { throw "Not a version number: $Version" }
$Out = (New-Item -ItemType Directory -Force $Out).FullName
$net = "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319"
$info = "$Out\version.cs"
"using System.Reflection; [assembly: AssemblyVersion(`"$Version`")] [assembly: AssemblyInformationalVersion(`"$Version`")]" | Set-Content -Encoding UTF8 $info
& "$net\csc.exe" /nologo /codepage:65001 /target:winexe /platform:x64 /optimize+ /warn:4 `
    "/out:$Out\StorageTree.exe" "/win32icon:$PSScriptRoot\AppIcon.ico" "/lib:$net,$net\WPF" `
    /r:System.dll /r:System.Core.dll /r:System.Web.Extensions.dll /r:System.Xaml.dll /r:WindowsBase.dll /r:PresentationCore.dll /r:PresentationFramework.dll `
    "$PSScriptRoot\StorageTree.cs" $info
$failed = $LASTEXITCODE
Remove-Item $info
if ($failed) { throw "Build failed" }
Write-Host "Built $Out\StorageTree.exe"

if ($Setup) {
    $iscc = Get-ChildItem "$env:ProgramFiles\Inno Setup *\ISCC.exe", "${env:ProgramFiles(x86)}\Inno Setup *\ISCC.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $iscc) { throw 'Inno Setup is not installed' }
    & $iscc.FullName /Qp "/DVersion=$Version" "/DOut=$Out" "$PSScriptRoot\setup.iss"
    if ($LASTEXITCODE) { throw "Building the setup failed" }
    Write-Host "Built $Out\StorageTree-Setup.exe"
}

param([Parameter(Mandatory=$true)][string]$OutputDirectory)
$ErrorActionPreference='Stop'
$out=(New-Item -ItemType Directory -Path $OutputDirectory -Force).FullName
$csc=Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$dll=Join-Path $out 'ClaudeProcessInventory.dll'
& $csc /nologo /codepage:65001 /optimize+ /target:library "/out:$dll" "$PSScriptRoot\ProcessInventory.cs"
if($LASTEXITCODE){throw 'Failed to compile the process inventory library'}
& $csc /nologo /codepage:65001 /optimize+ /target:winexe "/win32icon:$PSScriptRoot\guard-icon.ico" /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Web.Extensions.dll /r:Microsoft.CSharp.dll "/r:$dll" "/out:$out\ClaudeNetworkGuard.exe" "$PSScriptRoot\LightGuard.cs" "$PSScriptRoot\MonitorHeartbeat.cs" "$PSScriptRoot\GuardDiagnostics.cs" "$PSScriptRoot\GuardChecks.cs"
if($LASTEXITCODE){throw 'Failed to compile ClaudeNetworkGuard.exe'}

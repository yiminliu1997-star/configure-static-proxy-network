$ErrorActionPreference = 'Stop'
& "$PSScriptRoot\Build-Guard.ps1" -OutputDirectory $PSScriptRoot
New-Item -ItemType Directory -Path "$PSScriptRoot\state" -Force | Out-Null
Copy-Item "$PSScriptRoot\ClaudeNetworkGuard.exe" "$PSScriptRoot\ClaudeNetworkGuard.UI.exe" -Force

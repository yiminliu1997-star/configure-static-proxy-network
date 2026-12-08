# Read-only system discovery; all test workers, targets and reports live in a private directory.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\ProcessScanMonitor.ps1"
$sourceRoot=$AppRoot
$AppRoot=(New-Item -ItemType Directory (Join-Path $env:TEMP ('ClaudeInventoryTest-'+[guid]::NewGuid().ToString('N')))).FullName
$StateRoot=(New-Item -ItemType Directory (Join-Path $AppRoot 'state')).FullName
foreach($name in @('ClaudeNetworkGuard.exe','ClaudeProcessInventory.dll')){Copy-Item -LiteralPath (Join-Path $sourceRoot $name) -Destination $AppRoot}
$dummyPath=Join-Path $AppRoot 'node.exe'
Copy-Item -LiteralPath "$AppRoot\ClaudeNetworkGuard.exe" -Destination $dummyPath
$Config.DedicatedNode=$dummyPath
Write-Json "$AppRoot\config.json" $Config
function Assert($ok,$description){if(-not $ok){throw $description};"PASS $description"}
function Start-Dummy($file,$arguments){
 $psi=[Diagnostics.ProcessStartInfo]::new($file,$arguments)
 $psi.UseShellExecute=$false;$psi.CreateNoWindow=$true
 return [Diagnostics.Process]::Start($psi)
}
$dummy=Start-Dummy $dummyPath '--sleep'
$worker=$null
try{
 $generation=[guid]::NewGuid().ToString('N')
 $worker=Start-Dummy "$AppRoot\ClaudeNetworkGuard.exe" ("--process-inventory {0} {1} {2}" -f $dummy.Id,$dummy.StartTime.ToUniversalTime().Ticks,$generation)
 $path=Join-Path $StateRoot 'process-inventory.json'
 $timeout=[Diagnostics.Stopwatch]::StartNew()
 do{if(Test-Path $path){break};Start-Sleep -Milliseconds 50}while($timeout.Elapsed.TotalSeconds -lt 8)
 $r=Read-Json $path
 Assert ($r.Generation -eq $generation -and $r.WorkerPid -eq $worker.Id -and $r.MonitorPid -eq $dummy.Id) 'worker publishes a generation-bound snapshot'
 Assert (@($r.Snapshot.Matches|Where-Object {$_.Id -eq $dummy.Id -and $_.Path -ieq $dummyPath}).Count -eq 1) 'scan discovers owned dedicated node'
 Assert (@($r.Snapshot.Matches|Where-Object {$_.Name -eq 'node' -and $_.Path -ine $dummyPath -and $_.Path -notmatch '\\WindowsApps\\Claude_'}).Count -eq 0) 'unrelated node processes excluded'
 Assert (Is-Protected 'unknown-helper' 'C:\Program Files\WindowsApps\Claude_99_x64\app\child\unknown-helper.exe') 'unknown helper under protected package still covered'
 $uncovered='C:\Program Files\WindowsApps\Claude_99_x64\app\child\unknown-helper.exe'
 $failures=@(Check-Fast $false @([pscustomobject]@{Id=123;Name='unknown-helper';Path=$uncovered}))
 Assert ($failures -contains ("New Claude executable not covered: "+$uncovered)) 'unlisted package image detected from a completed snapshot'
 Assert (-not [ClaudeGuard.ProcessInventory]::StopExact($dummy.Id,$Config.PowerShell) -and -not $dummy.HasExited) 'wrong image cannot terminate a recycled PID'
 Stop-Protected $true @([pscustomobject]@{Id=$dummy.Id;Name='node';Path=$dummyPath})
 Assert (-not $dummy.HasExited) 'router stays available during recovery'
 Assert ([ClaudeGuard.ProcessInventory]::StopExact($dummy.Id,$dummyPath)) 'exact owned image stopped'
 Assert ($worker.WaitForExit(4000)) 'worker exits when its owner disappears'
}finally{
 foreach($p in @($worker,$dummy)){if($p){if(-not $p.HasExited){$p.Kill();$p.WaitForExit(3000)|Out-Null};$p.Dispose()}}
}

# Use real child process handles but a simulated clock and a deliberately non-reporting scanner.
function Start-InventoryWorker($Inventory,[double]$Tick){
 $Inventory.Generation=[guid]::NewGuid().ToString('N')
 $Inventory.Child=Start-Dummy "$AppRoot\ClaudeNetworkGuard.exe" '--sleep'
 $Inventory.LastAdvance=$Tick;$Inventory.Sequence=0;$Inventory.Ready=$false
}
function Publish($inventory,$generation,$sequence){
 Write-Json "$StateRoot\process-inventory.json" @{At=[datetime]::UtcNow.ToString('o');MonitorPid=$PID;WorkerPid=$inventory.Child.Id;Generation=$generation;Sequence=$sequence;Snapshot=@{Examined=1;Matches=@();Failures=@()}}
}
$inv=New-InventoryMonitor
try{
 Update-ProcessInventory $inv 0
 $oldGen=$inv.Generation
 Publish $inv $oldGen 1
 Update-ProcessInventory $inv 1
 Assert ($inv.Ready -and $inv.Updated) 'completed snapshot accepted'
 $poll=[Diagnostics.Stopwatch]::StartNew()
 Update-ProcessInventory $inv 4
 Assert ($poll.ElapsedMilliseconds -lt 1000 -and -not $inv.Updated) 'heartbeat poll returns while scanner remains blocked'
 Update-ProcessInventory $inv 11
 Assert ($inv.Retrying -and -not $inv.Fault -and -not $inv.Ready -and $inv.Generation -ne $oldGen) 'first stale inventory replaces only the test scanner'
 Publish $inv $oldGen 9
 Update-ProcessInventory $inv 12
 Assert (-not $inv.Updated -and -not $inv.Ready) 'stale generation cannot clear a pending retry'
 Publish $inv $inv.Generation 1
 Update-ProcessInventory $inv 35
 Assert ($inv.Ready -and -not $inv.Retrying -and -not $inv.Fault) 'fresh independent retry restores coverage'
 Update-ProcessInventory $inv 45
 $firstWorker=$inv.FirstAttempt
 $inv.Child.Kill();$inv.Child.WaitForExit(3000)|Out-Null
 Update-ProcessInventory $inv 55
 Assert (-not $inv.Fault -and $inv.FirstAttempt -eq $firstWorker -and $inv.RetryAt -eq 45) 'transient retry worker exit preserves the original warning and confirmation window'
 Update-ProcessInventory $inv 104.9
 Assert (-not $inv.Fault) 'full 60-second retry remains available'
 Update-ProcessInventory $inv 105
 Assert ($inv.Fault -like 'Process inventory retry failed:*') 'continued loss of coverage is a hard failure'
 $inv.Child.Kill();$inv.Child.WaitForExit(3000)|Out-Null
 Update-ProcessInventory $inv 106
 Assert (-not $inv.Child.HasExited -and $inv.Retrying) 'unexpected scanner exit is replaced'
}finally{Stop-InventoryWorker $inv}

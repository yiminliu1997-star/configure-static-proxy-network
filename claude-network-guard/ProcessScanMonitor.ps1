# The heartbeat loop only polls atomic snapshots. Only this monitor owns/restarts its child.
function New-InventoryMonitor {
 return @{
  Child=$null; ParentTicks=(Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
  Generation=''; Sequence=0; LastAdvance=0.0; Retrying=$false; RetryAt=0.0; LastIssue=''; Fault=''
  Box=$null; StepReader=$null; FastFailures=@(); FirstIssue=$null; FirstAttempt=$null; Ready=$false; Updated=$false; Report=$null; Matches=@(); Failures=@()
 }
}
function Start-InventoryWorker($Inventory,[double]$Tick){
 $generation=[guid]::NewGuid().ToString('N')
 $info=[Diagnostics.ProcessStartInfo]::new()
 $info.FileName=Join-Path $AppRoot 'ClaudeNetworkGuard.exe'
 $mode=if($script:stateFeed){'--guard-inventory'}else{'--process-inventory'}
 $info.Arguments="$mode $PID $($Inventory.ParentTicks) $generation"
 $info.WorkingDirectory=$AppRoot
 $info.UseShellExecute=$false
 $info.CreateNoWindow=$true
 $Inventory.Child=[Diagnostics.Process]::Start($info)
 $Inventory.Generation=$generation
 $Inventory.Sequence=0
 $Inventory.LastAdvance=$Tick
 $Inventory.Ready=$false
}
function Stop-InventoryWorker($Inventory){
 $child=$Inventory.Child
 if($null -ne $child){
  if(-not $child.HasExited){try{$child.Kill()}catch{if(-not $child.HasExited){throw}}}
  $child.Dispose()
  $Inventory.Child=$null
 }
}
function Update-ProcessInventory($Inventory,[double]$Tick){
 $Inventory.Updated=$false
 if($null -eq $Inventory.Child){Start-InventoryWorker $Inventory $Tick;return}
 $r=$null;$firstError=$false
 if($script:stateFeed){
  if(-not $Inventory.Box){$Inventory.Box=[ClaudeGuard.InventoryBox]::new()}
  $raw=$Inventory.Box.Read($Inventory.Child.Id,$Inventory.Generation,$Inventory.Sequence)
  if($raw){$r=$raw|ConvertFrom-Json}
 }else{$r=Read-GuardReport 'process-inventory.json' -Optional}
 if($r -and $r.Generation -eq $Inventory.Generation -and $r.MonitorPid -eq $PID -and
    $r.WorkerPid -eq $Inventory.Child.Id -and $r.Sequence -gt $Inventory.Sequence){
  $Inventory.Sequence=$r.Sequence
  if(Is-Fresh $r 10){
   $issue=[string]$r.QuickError
   if($null -eq $r.Snapshot.Matches -or $null -eq $r.Snapshot.Failures -or $r.Snapshot.Examined -lt 1 -or ($script:stateFeed -and -not $r.QuickChecked)){$issue='Invalid or incomplete process inventory'}
   $unreadable=@($r.Snapshot.Failures|Where-Object {$_})
   if($unreadable.Count){$issue=($unreadable -join '; ')}
   $Inventory.Failures=@()
   $Inventory.FastFailures=@($r.FastFailures|Where-Object {$_})
   $Inventory.Matches=@($r.Snapshot.Matches)
   $Inventory.Report=$r;$Inventory.Updated=$true
   if($issue){
    $Inventory.Ready=$false;$firstError=-not $Inventory.Retrying
    $Inventory.LastIssue=$issue
    if($firstError){$Inventory.FirstIssue=$issue}
   }else{
    $Inventory.Ready=$true;$Inventory.LastAdvance=$Tick
    if($Inventory.Retrying){Write-Event 'inventory-recovered' '已收到复查进程的新鲜清单和快检结果'}
    $Inventory.Retrying=$false;$Inventory.LastIssue='';$Inventory.Fault='';$Inventory.FirstIssue=$null;$Inventory.FirstAttempt=$null
   }
  }
 }
 $limit=if($Inventory.Retrying){60}else{10}
 $baseline=if($Inventory.Retrying){$Inventory.RetryAt}else{$Inventory.LastAdvance}
 $expired=($Tick-$baseline) -ge $limit
 if(-not $Inventory.Child.HasExited -and -not $expired -and -not $firstError){return}
 $detail=if($Inventory.Child.HasExited){"exited with code "+$Inventory.Child.ExitCode}elseif($firstError){"incomplete check"}else{"no new snapshot for "+$limit+"s"}
 $detail="ClaudeNetworkGuard PID $($Inventory.Child.Id), generation $($Inventory.Generation), "+$detail
 if($Inventory.FirstIssue){$detail+='; first check: '+$Inventory.FirstIssue}
 if($Inventory.LastIssue){$detail+='; latest check: '+$Inventory.LastIssue}
 if($script:stateFeed){
  if(-not $Inventory.StepReader){$Inventory.StepReader=[ClaudeGuard.MonitorPulseReader]::new()}
  $mark=$Inventory.StepReader.Read($Inventory.Child.Id,$Inventory.Generation)
  if($mark){$detail+='; last observed operation: '+$mark.Step}
 }
 $progress=Read-GuardReport 'inventory-progress.json' -Optional
 if($progress){
  if(($progress.Generation -eq $Inventory.Generation -and $progress.Sequence -gt $Inventory.Sequence) -or ($progress.ProgressToken -eq $Inventory.Generation -and $progress.Pid -eq $Inventory.Child.Id)){
   $detail+='; last slow operation: '+$progress.Step
  }
 }
 if($Inventory.Retrying -and -not $expired){
  Write-Event 'inventory-worker-exited' ($detail+'; replacing worker within the original verification window')
 }elseif($Inventory.Retrying){
  $Inventory.RetryAt=$Tick
  $Inventory.Fault='Process inventory retry failed: '+$detail+'; first attempt: '+$Inventory.FirstAttempt
  Write-Event 'inventory-retry-failed' $Inventory.Fault
 }else{$Inventory.RetryAt=$Tick;$Inventory.FirstAttempt=$detail;Write-Event 'inventory-warning' ('Process inventory '+$detail+'; restarting scanner for verification')}
 $Inventory.Retrying=$true
 Stop-InventoryWorker $Inventory
 Start-InventoryWorker $Inventory $Tick
}

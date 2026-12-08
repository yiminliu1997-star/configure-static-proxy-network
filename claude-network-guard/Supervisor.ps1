. "$PSScriptRoot\Common.ps1"
$mutex=[Threading.Mutex]::new($false,'Global\ClaudeNetworkGuard-Supervisor-v1')
if(-not $mutex.WaitOne(0)){exit 0}
try{
 while($true){
  try{
   $status=$null
   try{$status=Read-Json (Join-Path $StateRoot 'status.json')}catch{}
   $stale=-not (Is-Fresh $status 10)
   if((Test-Path (Join-Path $StateRoot 'armed')) -and $stale){Set-Lock 'Monitor heartbeat missing/stale (10s)';Stop-Protected $false}
   if($stale){$task=Get-ScheduledTask -TaskName $Config.GuardTask;if($task.State -ne 'Running'){Start-ScheduledTask -TaskName $Config.GuardTask}}
   Write-Json (Join-Path $StateRoot 'supervisor.json') @{At=[datetime]::UtcNow.ToString('o');Pid=$PID;SessionId=(Get-Process -Id $PID).SessionId;GuardStale=$stale}
  }catch{Write-Event 'supervisor-error' $_.Exception.Message;if(Test-Path (Join-Path $StateRoot 'armed')){Set-Lock 'Supervisor check failed';Stop-Protected $false}}
  Start-Sleep -Seconds 1
 }
}finally{$mutex.ReleaseMutex();$mutex.Dispose()}

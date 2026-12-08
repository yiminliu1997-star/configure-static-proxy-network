$guardBootstrapRole='monitor';$guardBootstrapRun=[guid]::NewGuid().ToString('N')
. "$PSScriptRoot\Common.ps1"
$mutex=[Threading.Mutex]::new($false,'Global\ClaudeNetworkGuard-Worker-v1')
if(-not $mutex.WaitOne(0)){exit 0}
$child=$null;$childAt=[datetime]::MinValue;$nextProbe=[datetime]::MinValue;$nextFast=[datetime]::MinValue;$nextRouter=[datetime]::MinValue
$recovering=$false;$recoveryAt=[datetime]::MinValue;$notice='';$report=$null;$fast=@()
$runId='';$firstTimeout='';$previousUnknown='';$extraVerification=$false;$graceThrough=-1.0;$recoveryLimit=70
$healthPath=Join-Path $StateRoot 'health.json'
. "$PSScriptRoot\ProcessScanMonitor.ps1"
$inventory=New-InventoryMonitor
$inventoryClock=[Diagnostics.Stopwatch]::StartNew()
$observations=@{Previous=0.0;Seconds=0.0;Gaps=0;LastGap=0.0}
$checkedGaps=0;$lastPeerSample=$null;$lastTrustedAt=$null;$resumeUsedAt=$null
$childSeenAt=0.0;$awaitReportAt=$null;$uncertainSince=$null;$armed=$true;$lock=$null
$supervisorMissing=$null
$supervisorWarningAt=[datetime]::MinValue
function Read-HealthState {
 if($script:healthBox -and $child -and $script:lastHealthRun -ne $runId){
  $raw=$script:healthBox.ReadOwn(0)
  if($raw){
   $v=$raw|ConvertFrom-Json
   if($v.RunId -ne $runId -or $v.Pid -ne $child.Id -or $null -eq $v.Healthy -or $null -eq $v.Checks -or ([datetime]$v.At).ToUniversalTime() -lt $childAt.AddSeconds(-2)){throw 'Probe report identity or timestamp mismatch'}
   $script:latestHealth=$v;$script:lastHealthRun=$runId;$script:healthExport.Publish($raw)
  }
 }
 if($script:latestHealth){return $script:latestHealth}
 try{$value=Read-GuardReport 'health.json';$script:healthReadPending=$false;return $value}
 catch{if(-not $script:stateFeed){throw};if(-not $script:healthReadPending){Write-Event 'health-read-warning' $_.Exception.Message};$script:healthReadPending=$true;return $null}
}
function Get-ProbeStep {
 $id=if($child){$child.Id}else{0}
 $prefix="powershell PID $id, run $runId"
 if($script:stateFeed -and $id -gt 0 -and $runId){
  $mark=$script:probeReader.Read($id,$runId)
  if($mark){return "$prefix, $($mark.Step) (since $($mark.At.ToString('o')))"}
 }
 $progress=Read-GuardReport 'probe-progress.json' -Optional
 if($progress.RunId -eq $runId){return "$prefix, $($progress.Step) (since $($progress.At))"}
 return "$prefix, PowerShell startup / probe initialization"
}
function Stop-Probe {
 if($script:child){Set-MonitorStep '停止完整检查探针';try{if(-not $script:child.HasExited){if($script:child -is [Diagnostics.Process]){$script:child.Kill()}else{Stop-Process -Id $script:child.Id -Force}}}catch{};if($script:child -is [Diagnostics.Process]){$script:child.Dispose()};$script:child=$null}
}
function Router-Quarantine {
 $task=Get-ScheduledTask -TaskName $Config.RouterTask
 if(-not $task.Actions[0].Arguments.Contains($Config.RouterLauncher)){throw 'Router task action changed; refusing to modify foreign task'}
 if($task.Settings.Enabled){Set-MonitorStep ('Disable quarantined router task '+$Config.RouterTask);Disable-ScheduledTask -TaskName $Config.RouterTask | Out-Null}
 Set-MonitorStep 'Identify quarantined router launcher via Win32_Process'
 foreach($p in @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object {$_.CommandLine -and $_.CommandLine.Contains('"'+$Config.RouterLauncher+'"')})){Set-MonitorStep ('Stop verified router launcher powershell PID '+$p.ProcessId);Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue}
}
try{
 $script:monitorPulse=New-MonitorPulse
 if($script:monitorPulse){
  Start-GuardTrace 'monitor' $script:monitorPulse.Token
  $script:commandInbox=[ClaudeGuard.GuardCommands]::new($StateRoot)
  $script:stateFeed=[ClaudeGuard.GuardFiles]::new();$script:readCache=@{};$script:healthExport=[ClaudeGuard.LatestFile]::new($healthPath)
  $script:peerReader=[ClaudeGuard.MonitorPulseReader]::new();$script:probeReader=[ClaudeGuard.ProbeProgress]::new()
  $warm=[Diagnostics.Stopwatch]::StartNew()
  do{
   $ready=$true
   foreach($name in @('armed','command.json','lock.json','health.json','supervisor.json')){
    $initial=$script:stateFeed.Poll((Join-Path $StateRoot $name),($name -in @('lock.json','health.json','supervisor.json')))
    if(-not $initial.Seen){$ready=$false}
   }
   if(-not $ready){Start-Sleep -Milliseconds 50}
  }while(-not $ready -and $warm.Elapsed.TotalSeconds -lt 2)
 }
 $monitorSession=[Diagnostics.Process]::GetCurrentProcess().SessionId
 if($script:monitorPulse -and $monitorSession -eq 0){
  try{
   $pressureStop=[Threading.ManualResetEvent]::new($false)
   $pressureWorker=[PowerShell]::Create()
   [void]$pressureWorker.AddCommand((Join-Path $AppRoot 'Watch-ResourcePressure.ps1')).AddParameter('StateDirectory',$StateRoot).AddParameter('StopSignal',$pressureStop)
   $pressureRun=$pressureWorker.BeginInvoke()
  }catch{Write-Event 'resource-sampler-warning' $_.Exception.GetBaseException().Message}
 }
 Write-Event 'started' 'Guard worker started'
 while($true){
  $now=[datetime]::UtcNow
  try{
   Set-MonitorStep '读取守护状态和控制请求'
   $armed=Test-GuardFlag 'armed'
   Set-MonitorStep 'Read persistent lock state'
   $lock=Get-ControlLock
   Set-MonitorStep 'Read health report'
   $report=Read-HealthState
   Set-MonitorStep 'Poll manual control requests'
   $cmd=Read-ControlCommand
   if($cmd){
    switch($cmd.Action){
     'lock' {if($armed){Set-Lock 'Manual emergency stop';$recovering=$false;$lock=Get-Lock;$notice='已手动锁定'}}
     'check' {$nextProbe=[datetime]::MinValue;$notice='已请求重新检查'}
     'unlock' {
      if($lock -and $armed -and (Can-Unlock $report) -and $report.Quarantined){
       $recovering=$true;$recoveryAt=$now;$recoveryLimit=70;$nextProbe=$now.AddSeconds(6);Stop-Probe
       $firstTimeout='';$graceThrough=-1.0
       Set-MonitorStep ('Enable router task for verified recovery '+$Config.RouterTask)
       Enable-ScheduledTask -TaskName $Config.RouterTask | Out-Null
       Set-MonitorStep ('Start router task for verified recovery '+$Config.RouterTask)
       Start-ScheduledTask -TaskName $Config.RouterTask
       $previousUnknown='';$extraVerification=$false
       $notice='正在验证解锁；Claude 仍被停止，仅启动路由器进行诊断'
      }else{$notice='暂不能解锁：请先修复异常，再等待一轮健康检查'}
     }
    }
    Complete-ControlCommand
   }
   Set-MonitorStep '接收独立进程扫描清单'
   $seen=Get-ObservedSeconds $observations $inventoryClock.Elapsed.TotalSeconds
   Update-ProcessInventory $inventory $seen
   if($script:stateFeed){$fast=@($inventory.FastFailures)}
   elseif($now -ge $nextFast -or ($inventory.Updated -and (-not $lock -or $recovering))){
    $fast=@(Check-Fast ([bool]$lock) $inventory.Matches)
    $nextFast=$now.AddSeconds(2)
   }
   if($armed){
    Set-MonitorStep '核对独立看守心跳'
    $supervisor=$null
    if($fast.Count){Set-Lock ($fast -join '; ');$recovering=$false}
    if($inventory.Failures.Count){Set-Lock ($inventory.Failures -join '; ');$recovering=$false}
    if($inventory.Fault){Set-Lock $inventory.Fault;$recovering=$false}
    $now=[datetime]::UtcNow
    try{$supervisor=Get-SupervisorHeartbeat}catch{}
    $peerSample=$inventoryClock.Elapsed.TotalSeconds
    $peerGap=if($null -ne $lastPeerSample){$peerSample-$lastPeerSample}else{0}
    $lastPeerSample=$peerSample
    $peerAt=[datetime]::MinValue
    if($supervisor.At){try{$peerAt=([datetime]$supervisor.At).ToUniversalTime()}catch{}}
    if(Is-Fresh $supervisor 10){
     if($null -ne $supervisorMissing){Write-Event 'supervisor-heartbeat-recovered' '独立看守心跳已恢复';$supervisorMissing=$null}
    }elseif($null -eq $supervisorMissing){
     $supervisorMissing=[Diagnostics.Stopwatch]::StartNew()
     $supervisorWarningAt=$now
     Write-Event 'supervisor-heartbeat-warning' ('独立看守 ClaudeNetworkGuard PID '+$supervisor.Pid+' 超过 10 秒，开始复核。最近步骤：'+$supervisor.Step)
    }elseif($peerGap -gt 10){
     $supervisorMissing=[Diagnostics.Stopwatch]::StartNew()
     $supervisorWarningAt=$now
     Write-Event 'supervisor-observation-gap' ("主监控两次核对看守相隔 {0:N1} 秒，重新确认心跳" -f $peerGap)
    }elseif($peerAt -gt $supervisorWarningAt -and $peerAt -le $now){
     $supervisorMissing=[Diagnostics.Stopwatch]::StartNew()
     $supervisorWarningAt=$now
     Write-Event 'supervisor-heartbeat-progress' '复核期间独立看守曾更新心跳，重新计时'
    }elseif($supervisorMissing.Elapsed.TotalSeconds -ge 60){
     Set-Lock ('Supervisor heartbeat still unavailable 60s after warning; ClaudeNetworkGuard PID '+$supervisor.Pid+'; last step '+$supervisor.Step);$recovering=$false
    }
   }
   $now=[datetime]::UtcNow
   $seen=Get-ObservedSeconds $observations $inventoryClock.Elapsed.TotalSeconds
   if($report.Healthy -and (Is-Fresh $report 75)){$lastTrustedAt=([datetime]$report.At).ToUniversalTime()}
   if($child){
    Set-MonitorStep '读取完整检查探针进程状态'
    $child.Refresh()
    $alreadyPublished=$script:stateFeed -and $report -and $script:lastHealthRun -eq $runId -and $report.Pid -eq $child.Id
    if($alreadyPublished -and -not $child.HasExited){
     if($null -eq $publishedAt){$publishedAt=$seen}
     if($seen-$publishedAt -ge 3){Set-MonitorStep ('Retire completed probe powershell PID '+$child.Id);try{$child.Kill()}catch{if(-not $child.HasExited){throw}}}
    }
    if($child.HasExited -or $alreadyPublished -and $seen-$publishedAt -ge 3){
     # The probe may have published its report after this loop's initial read.
     Set-MonitorStep '读取已退出探针的健康报告'
     $report=Read-HealthState
     $matchesRun=$report -and $report.RunId -eq $runId -and (-not $script:stateFeed -or $report.Pid -eq $child.Id)
     if($script:stateFeed -and -not $matchesRun -and $null -eq $awaitReportAt){$awaitReportAt=$seen}
     $waitForPublication=$script:stateFeed -and -not $matchesRun -and ($seen-$awaitReportAt) -lt 3
     if(-not $waitForPublication){
      $issue=if(-not $matchesRun){'exited without a report at '+(Get-ProbeStep)}elseif($report.Inconclusive){'inconclusive in powershell PID '+$child.Id+', run '+$runId+': '+($report.Failures -join '; ')}
      $unknownKey=if($matchesRun -and $report.Inconclusive){if($report.UnverifiedChecks){(@($report.UnverifiedChecks)|Sort-Object) -join '|'}else{($report.Failures -join '|')}}
      $differentIssue=$issue -and $firstTimeout -and $unknownKey -and $unknownKey -ne $previousUnknown -and -not $extraVerification
      if($differentIssue){
       $extraVerification=$true;$firstTimeout+=' | Independent probe: '+$issue;$previousUnknown=$unknownKey
       $notice='复查完成，发现另一项未确认，立即单独核实：'+$issue;Write-Event 'probe-recheck-different' $notice;$nextProbe=$now
      }elseif($issue -and -not $firstTimeout){
       $previousUnknown=$unknownKey;$extraVerification=$false
       $firstTimeout=$issue;$notice='健康检查无法确认，立即复查：'+$issue
       Write-Event 'probe-timeout-warning' $notice;$nextProbe=$now
      }else{
       if($issue -and $armed){Set-Lock ("Health probe retry $issue. First: $firstTimeout");$recovering=$false}
       elseif($firstTimeout -and $matchesRun -and $report.Healthy){$notice='超时复查已通过';Write-Event 'probe-recovered' $notice}
       $firstTimeout='';$previousUnknown='';$extraVerification=$false;$graceThrough=-1.0;$nextProbe=$now.AddSeconds(8)
      }
      if($child -is [Diagnostics.Process]){$child.Dispose()};$child=$null;$awaitReportAt=$null
     }
    }elseif(-not $alreadyPublished -and (((-not $firstTimeout) -and ($now-$childAt).TotalSeconds -gt 60) -or ($firstTimeout -and ($seen-$childSeenAt) -gt 60))){
     if($script:stateFeed){$report=Read-HealthState}
     if(-not ($script:stateFeed -and $script:lastHealthRun -eq $runId -and $report.Pid -eq $child.Id)){
     Set-MonitorStep '读取超时探针的步骤记录'
     $step=Get-ProbeStep
     Stop-Probe
     if($firstTimeout){
      $reason="Health probe timed out twice (60s each). First: $firstTimeout. Retry: $step"
      if($armed){Set-Lock $reason;$recovering=$false}
      Write-Event 'probe-retry-timeout' $reason
      $firstTimeout='';$previousUnknown='';$extraVerification=$false;$notice='健康检查复查超时：'+$step
      $graceThrough=-1.0;$nextProbe=$now.AddSeconds(2)
     }else{
      $previousUnknown='';$extraVerification=$false;$firstTimeout=$step;$notice='健康检查超过 60 秒，正在复查：'+$step
      Write-Event 'probe-timeout-warning' $notice
      if($recovering){$recoveryLimit=140}
      $nextProbe=$now
     }
     }
    }
   }
   if($armed){
    $seen=Get-ObservedSeconds $observations $inventoryClock.Elapsed.TotalSeconds
    if($observations.Gaps -gt $checkedGaps){
     $checkedGaps=$observations.Gaps
     Write-Event 'monitor-sampling-gap' ("主监控采样间隔 {0:N1} 秒，核实健康报告和探针进度" -f $observations.LastGap)
     # A previously trusted report may age out while both scheduled tasks are stalled between probes.
     # Give this report one immediate verification. A cold start or a known failure earns no grace.
     if(-not $child -and -not $firstTimeout -and $report.Healthy -and $lastTrustedAt -and -not (Is-Fresh $report 75)){
      $at=([datetime]$report.At).ToUniversalTime()
      if($at -ge $lastTrustedAt -and $at -ne $resumeUsedAt){
       $resumeUsedAt=$at;$firstTimeout='监控采样中断后健康报告过期'
       $graceThrough=$seen+65;$nextProbe=[datetime]::MinValue
       Write-Event 'probe-timeout-warning' $firstTimeout
      }
     }
    }
    $inGrace=$report -and ($report.Healthy -or $report.Inconclusive) -and ($child -or $firstTimeout) -and $seen -lt $graceThrough
    if(-not (Is-Fresh $report 75) -and -not $inGrace -and -not ($script:healthReadPending -and -not $report)){Set-Lock 'Health report missing/stale outside probe retry window';$recovering=$false}
    elseif($report -and -not $report.Healthy -and -not $report.Inconclusive){Set-Lock ($report.Failures -join '; ');$recovering=$false}
    elseif($report.Quarantined -and -not $lock){Set-Lock 'Full health report required before operation'}
   }
   Set-MonitorStep '读取锁定状态'
   $lock=Get-ControlLock
   if($armed -and $lock){
    Set-MonitorStep '执行锁定：检查和停止受保护进程'
    Stop-Protected $recovering $inventory.Matches
    if(-not $recovering -and $now -ge $nextRouter){Set-MonitorStep '执行锁定：隔离路由器任务';Router-Quarantine;$nextRouter=$now.AddSeconds(5)}
    if($recovering){
     if($now.Subtract($recoveryAt).TotalSeconds -gt $recoveryLimit){$recovering=$false;$notice='解锁超时，继续锁定';$nextRouter=[datetime]::MinValue}
     elseif($report -and -not $report.Quarantined -and ([datetime]$report.At).ToUniversalTime() -gt $recoveryAt -and (Can-Unlock $report) -and $fast.Count -eq 0 -and $inventory.Ready -and (Is-Fresh $inventory.Report 10) -and ([datetime]$inventory.Report.At).ToUniversalTime() -gt $recoveryAt){
      Remove-Item -LiteralPath (Join-Path $StateRoot 'lock.json') -Force
      if($script:stateFeed){$script:ownLock=$null;$script:lockRemovalUtc=[datetime]::UtcNow;$removedPath=Join-Path $StateRoot 'lock.json';$script:stateFeed.Invalidate($removedPath);$null=$script:stateFeed.Poll($removedPath,$true)}
      $recovering=$false;$lock=$null;$notice='已手动解锁；可自行重新打开 Claude';Write-Event 'unlocked' 'Manual unlock after fresh full health check'
     }
    }
   }
   if(-not $child -and $now -ge $nextProbe){
    Set-MonitorStep '启动完整检查探针'
    $now=[datetime]::UtcNow
    $runId=[guid]::NewGuid().ToString('N')
    if(-not $firstTimeout){
     # Only a fresh healthy baseline earns time for this probe and one retry.
     $graceThrough=if($report.Healthy -and (Is-Fresh $report 75)){$seen+130}else{-1.0}
    }
    $args=@('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$AppRoot+'\Probe.ps1"'),'-OutputPath',('"'+$healthPath+'"'),'-RunId',$runId)
    if($script:stateFeed){
     if($script:healthBox){$script:healthBox.Dispose()}
     $script:healthBox=[ClaudeGuard.InventoryBox]::CreateHealth($PID,$runId);$args+=@('-MonitorPid',$PID)
    }
    if($lock -and -not $recovering){$args+='-Quarantined'}
    $child=if($script:stateFeed){[ClaudeGuard.ProbeTools]::StartHealthProbe($Config.PowerShell,($args -join ' '),(Join-Path $StateRoot 'probe-error.log'))}else{Start-Process -FilePath $Config.PowerShell -ArgumentList $args -WindowStyle Hidden -PassThru}
    if($script:stateFeed){$script:probeReader.Watch($child.Id,$runId)}
    $publishedAt=$null
    $awaitReportAt=$null;$childAt=$now
    $childSeenAt=Get-ObservedSeconds $observations $inventoryClock.Elapsed.TotalSeconds
   }
   $mode=if(-not $armed){'OBSERVE'}elseif($lock){if($recovering){'VERIFYING_UNLOCK'}else{'LOCKED'}}elseif($firstTimeout -or -not $inventory.Ready){'CHECKING'}elseif($report -and $report.Healthy){'HEALTHY'}else{'CHECKING'}
   Set-MonitorStep '写入主监控状态和心跳'
   if($null -ne $uncertainSince){
    if($notice -eq $lastUncertaintyNotice){$notice=$noticeBeforeUncertainty}
    Write-Event 'monitor-check-recovered' 'Monitor completed a verified iteration';$uncertainSince=$null
   }
   Write-MonitorStatus @{At=[datetime]::UtcNow.ToString('o');Mode=$mode;Pid=$PID;SessionId=$monitorSession;Armed=$armed;Lock=$lock;Notice=$notice;FastFailures=@($fast);ProbeRunning=[bool]$child;ReportAt=$report.At;ExpectedExit=$report.ExpectedExit}
   Complete-StepTiming
   if($script:traceEnabled){[ClaudeGuard.GuardTrace]::Finish()}
  }catch{
   $errorStep=$script:timedStep
   if($null -eq $uncertainSince){$noticeBeforeUncertainty=$notice}
   $notice="powershell PID $PID | $errorStep | "+$_.Exception.GetBaseException().Message;$lastUncertaintyNotice=$notice
   $tick=Get-ObservedSeconds $observations $inventoryClock.Elapsed.TotalSeconds
   if($null -eq $uncertainSince){$uncertainSince=$tick;Write-Event 'monitor-check-warning' $notice}
   elseif($armed -and $tick-$uncertainSince -ge 60){Set-Lock ('Monitor verification unavailable for 60 observed seconds: '+$notice)}
   if($armed -and ($lock -or $script:ownLock)){Stop-Protected $false $inventory.Matches}
   try{Write-MonitorStatus @{At=[datetime]::UtcNow.ToString('o');Mode=$(if($lock -or $script:ownLock){'LOCKED'}else{'CHECKING'});Pid=$PID;Armed=$armed;Lock=$lock;Notice=$notice}}catch{}
  }
  Start-Sleep -Milliseconds 500
 }
}finally{if($pressureStop){[void]$pressureStop.Set()};try{Stop-InventoryWorker $inventory;Stop-Probe}finally{if($script:healthBox){$script:healthBox.Dispose()};if($script:peerReader){$script:peerReader.Dispose();$script:probeReader.Dispose()};if($script:commandInbox){$script:commandInbox.Dispose()};if($inventory.Box){$inventory.Box.Dispose()};if($inventory.StepReader){$inventory.StepReader.Dispose()};if($script:monitorPulse){$script:monitorPulse.Dispose()};$mutex.ReleaseMutex();$mutex.Dispose()}}

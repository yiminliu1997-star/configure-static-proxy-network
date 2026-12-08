# Run the monitor loop against an in-memory clock, probe and state store.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Common.ps1"
$source=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'Guard.ps1'))
$source=$source.Replace('. "$PSScriptRoot\Common.ps1"','').Replace('Global\ClaudeNetworkGuard-Worker-v1',('Local\test-probe-'+[guid]::NewGuid())).Replace('$now=[datetime]::UtcNow','$now=$script:clock')
$source=$source.Replace('[Diagnostics.Stopwatch]::StartNew()','(New-TestStopwatch)')
$source=$source.Replace('. "$PSScriptRoot\ProcessScanMonitor.ps1"','')
$monitor=[scriptblock]::Create($source)
$StateRoot=$PSScriptRoot
$AppRoot=$PSScriptRoot
$Config=@{RouterLauncher='mock-router';RouterTask='mock-task';PowerShell='mock-shell'}
function Is-Fresh($Report,$Seconds){return ($Report -and ($script:clock-$Report.At).TotalSeconds -le $Seconds)}
function New-TestStopwatch {
 $watch=[pscustomobject]@{Started=$script:clock}
 $watch | Add-Member ScriptProperty Elapsed {$script:clock-$this.Started}
 return $watch
}
function Test-Path($Path){return ((Split-Path $Path -Leaf) -in @('armed','health.json','probe-progress.json'))}
function Read-Json($Path){
 switch(Split-Path $Path -Leaf){
  'health.json' {return $script:health}
  'supervisor.json' {
   if($case -eq 'late-watch'){
    if($script:clock -ge $start.AddSeconds(59)){return @{At=$start.AddSeconds(32)}}
    return @{At=$start.AddSeconds(-12)}
   }
   if($case -in @('lost-watch','gap-lost-watch') -or ($case -eq 'slow-watch' -and $script:clock -lt $start.AddSeconds(45))){return @{At=$start.AddSeconds(-12)}}
   return @{At=$script:clock}
  }
  'probe-progress.json' {return @{RunId=$script:activeId;Step="step-$script:attempt";At=$script:clock}}
  default {throw "Unexpected read $Path"}
 }
}
function Write-Json($Path,$Value){$script:lastStatus=$Value;$script:statusWrites++}
function Write-Event($Kind,$Message){$script:events+=@([pscustomobject]@{Kind=$Kind;Message=$Message;At=$script:clock})}
function Set-Lock($Reason){if(-not $script:locked){$script:locked=@{Reason=$Reason;At=$script:clock}}}
function Get-Lock {return $script:locked}
function Set-MonitorStep($Step){}
function New-MonitorPulse {return $null}
function New-InventoryMonitor {return @{Matches=@();Failures=@();Ready=$true;Updated=$false;Fault=''}}
function Update-ProcessInventory($Inventory,$Tick){
 if($case -in @('scanner-proxy','scanner-fault')){
  $Inventory.Ready=$false
  if($case -eq 'scanner-fault' -and $Tick -ge 25){$Inventory.Fault='Process inventory retry failed: synthetic'}
 }
}
function Stop-InventoryWorker($Inventory){}
function Complete-StepTiming {}
function Check-Fast($Locked){
 if($case -eq 'gap-proxy' -and $script:clock -gt $start.AddSeconds(200)){'Missing local listener 12460'}
 if(($case -eq 'proxy' -and $script:attempt -eq 2) -or ($case -eq 'scanner-proxy' -and $script:clock -ge $start.AddSeconds(24))){'Missing local listener 12460'}
}
function Stop-Protected {}
function Get-ScheduledTask {return @{Actions=@(@{Arguments='mock-router'});Settings=@{Enabled=$false}}}
function Get-CimInstance {}
function Stop-Process {}
function Start-Process {
 param($FilePath,$ArgumentList,$WindowStyle,[switch]$PassThru,$RedirectStandardError)
 $script:attempt++
 $script:activeId=$ArgumentList[[array]::IndexOf($ArgumentList,'-RunId')+1]
 $script:launched=$script:clock
 $probe=[pscustomobject]@{HasExited=$false;Id=$script:attempt}
 $probe | Add-Member ScriptMethod Refresh {
  if($case -in @('uncertain-recovery','uncertain-twice','observed-fault') -and ($script:clock-$script:launched).TotalSeconds -ge 4){
   $this.HasExited=$true;$good=$case -eq 'uncertain-recovery' -and $script:attempt -eq 2
   $script:health=@{RunId=$script:activeId;At=$script:clock;Healthy=$good;Inconclusive=(-not $good -and $case -ne 'observed-fault');Failures=@('WFP check unavailable')}
  }
  if($case -in @('distinct-recovered','distinct-repeated') -and $script:attempt -ge 2 -and ($script:clock-$script:launched).TotalSeconds -ge 4){
   $this.HasExited=$true;$good=$case -eq 'distinct-recovered' -and $script:attempt -eq 3
   $script:health=@{RunId=$script:activeId;At=$script:clock;Healthy=$good;Inconclusive=(-not $good);UnverifiedChecks=@('upstream heartbeat');Failures=@('upstream heartbeat stale')}
  }
  if($case -eq 'gap-between' -and $script:attempt -eq 1 -and ($script:clock-$script:launched).TotalSeconds -ge 4){
   $this.HasExited=$true;$script:health=@{RunId=$script:activeId;At=$script:clock;Healthy=$true}
  }
  if($script:attempt -eq 2 -and ($script:clock-$script:launched).TotalSeconds -ge 25 -and $case -in @('recovered','crash','reset','gap-recovered','gap-between')){
   $this.HasExited=$true
   if($case -ne 'crash'){$script:health=@{RunId=$script:activeId;At=$script:clock;Healthy=$true}}
  }
 }
 return $probe
}
function Start-Sleep {
 param($Milliseconds)
 $script:clock=$script:clock.AddSeconds(1)
 $jump=if($case -eq 'gap-on-retry'){70}elseif($case -eq 'gap-between'){7}else{12}
 if($case -like 'gap-*' -and $script:clock -eq $start.AddSeconds($jump)){$script:clock=$script:clock.AddSeconds(200)}
 if($case -eq 'slow-watch' -and $script:clock -gt $start.AddSeconds(48)){throw 'end simulation'}
 if($script:locked -or ($case -in @('recovered','gap-recovered','gap-between','uncertain-recovery','distinct-recovered') -and $script:lastStatus.Notice -like '*通过*') -or ($case -eq 'reset' -and $script:attempt -eq 4)){throw 'end simulation'}
 if(($script:clock-$start).TotalSeconds -gt 410){throw 'Simulation exceeded deadline'}
}
foreach($case in @('recovered','twice','proxy','crash','stale','reset','slow-watch','lost-watch','late-watch','scanner-proxy','scanner-fault','gap-recovered','gap-between','gap-on-retry','gap-proxy','gap-lost-watch','uncertain-recovery','uncertain-twice','observed-fault','distinct-recovered','distinct-repeated')){
 $script:statusWrites=0
 $start=[datetime]::UtcNow;$script:clock=$start;$script:locked=$null;$script:attempt=0;$script:events=@();$script:lastStatus=$null
 $age=if($case -eq 'stale'){76}else{9}
 $script:health=@{At=$start.AddSeconds(-$age);Healthy=$true}
 try{. $monitor}catch{if($_.Exception.Message -ne 'end simulation'){throw}}
 $warnings=@($script:events | Where-Object Kind -eq 'probe-timeout-warning')
 if($case -notlike 'uncertain-*' -and $case -ne 'observed-fault' -and $case -notlike 'gap-*' -and $case -notin @('stale','slow-watch','lost-watch','late-watch','scanner-proxy','scanner-fault') -and ($warnings.Count -lt 1 -or $warnings[0].Message -notlike '*step-1*')){throw "Missing first step in $case"}
 switch($case){
  'distinct-recovered' {if($script:locked -or $script:attempt -ne 3 -or @($script:events|Where-Object Kind -eq 'probe-recheck-different').Count -ne 1){throw 'Different uncertainty after a timed-out probe never received independent confirmation'}}
  'distinct-repeated' {if(-not $script:locked -or $script:attempt -ne 3 -or $script:locked.Reason -notlike '*upstream heartbeat stale*'){throw 'An independently repeated uncertainty must still enforce'}}
  'uncertain-recovery' {if($script:locked -or $warnings.Count -ne 1 -or $script:attempt -ne 2){throw 'First ambiguous measurement must get a fresh probe'}}
  'uncertain-twice' {if($script:locked.Reason -notlike '*retry inconclusive*First:*' -or $script:attempt -ne 2){throw 'Repeated inability to verify was not enforced'}}
  'observed-fault' {if($script:locked.Reason -ne 'WFP check unavailable' -or $script:attempt -ne 1){throw 'Confirmed failure was improperly deferred'}}
  {$_ -in @('gap-recovered','gap-between')} {if($script:locked -or $script:attempt -ne 2 -or $warnings.Count -ne 1 -or $script:lastStatus.Mode -ne 'HEALTHY'){throw "Valid retry with an aged report failed in $case"}}
  'gap-on-retry' {if($script:locked.Reason -notlike '*timed out twice*' -or ($script:locked.At-$start).TotalSeconds -lt 322){throw 'Blind time counted against the in-flight retry'}}
  'gap-proxy' {if($script:locked.Reason -ne 'Missing local listener 12460' -or ($script:locked.At-$start).TotalSeconds -ne 212){throw 'Confirmed proxy fault during a sample gap was deferred'}}
  'gap-lost-watch' {if($script:locked.Reason -notlike 'Supervisor heartbeat still unavailable*' -or ($script:locked.At-$start).TotalSeconds -ne 272){throw 'Blind time counted against supervisor heartbeat confirmation'}}
  'scanner-proxy' {if($script:statusWrites -lt 24 -or $script:locked.Reason -ne 'Missing local listener 12460' -or ($script:locked.At-$start).TotalSeconds -ne 24){throw 'Pending scan blocked heartbeat or proxy protection'}}
  'scanner-fault' {if($script:statusWrites -lt 25 -or $script:locked.Reason -notlike 'Process inventory retry failed:*'){throw 'Loss of process coverage not enforced'}}
  'late-watch' {if($script:locked.Reason -notlike 'Supervisor heartbeat still unavailable*' -or ($script:locked.At-$start).TotalSeconds -ne 119 -or @($script:events|Where-Object Kind -eq 'supervisor-heartbeat-progress').Count -ne 1){throw 'Late supervisor progress not counted exactly once'}}
  'slow-watch' {if($script:locked -or @($script:events | Where-Object Kind -eq 'supervisor-heartbeat-warning').Count -ne 1 -or @($script:events | Where-Object Kind -eq 'supervisor-heartbeat-recovered').Count -ne 1){throw 'Short supervisor stall mishandled'}}
  'lost-watch' {if($script:locked.Reason -notlike 'Supervisor heartbeat still unavailable*' -or ($script:locked.At-$start).TotalSeconds -ne 60){throw 'Supervisor confirmation interval not enforced'}}
  'recovered' {if($script:locked -or $script:attempt -ne 2 -or $script:lastStatus.Mode -ne 'HEALTHY'){throw 'Retry did not recover'}}
  'twice' {if($script:locked.Reason -notlike '*timed out twice*step-1*step-2*' -or ($script:locked.At-$warnings[0].At).TotalSeconds -ne 61){throw 'Wrong lock time or steps'}}
  'proxy' {if($script:locked.Reason -ne 'Missing local listener 12460' -or ($script:locked.At-$warnings[0].At).TotalSeconds -gt 2){throw 'Fast check delayed'}}
  'crash' {if($script:locked.Reason -notlike '*retry exited without a report*'){throw 'Old report accepted for retry'}}
  'stale' {if($script:locked.Reason -notlike '*missing/stale*' -or $warnings.Count){throw 'Unexpected stale-report grace'}}
  'reset' {if($script:locked -or $warnings.Count -ne 2 -or $warnings[1].Message -notlike '*step-3*'){throw 'Timeout state did not reset'}}
 }
 "PASS $case"
}

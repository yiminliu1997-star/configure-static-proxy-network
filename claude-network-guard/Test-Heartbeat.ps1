# Exercise the native supervisor loop with a private mutex and state directory.
# Replace its host-facing calls before compiling the isolated executable.
$ErrorActionPreference='Stop'
. "$PSScriptRoot\Common.ps1"
$dir=New-Item -ItemType Directory (Join-Path $env:TEMP ('ClaudeHeartbeatTest-'+[guid]::NewGuid().ToString('N')))
$state=New-Item -ItemType Directory (Join-Path $dir 'state')
$code=[IO.File]::ReadAllText((Join-Path $PSScriptRoot 'LightGuard.cs'))
function Substitute($from,$to){
 if(-not $script:code.Contains($from)){throw "Fixture no longer matches: $from"}
 $script:code=$script:code.Replace($from,$to)
}
Substitute 'Global\\ClaudeNetworkGuard-Supervisor-v1' ('Local\\'+[guid]::NewGuid().ToString('N'))
Substitute 'try{Stop(cfg);}' 'try{Data.Log("fixture-stop","enforced");}'
Substitute 'StartGuard(cfg);' 'Data.Log("fixture-start","restart requested");'
Substitute 'clock.ElapsedMilliseconds' '(clock.ElapsedMilliseconds+(File.Exists(Path.Combine(Data.State,"observer-gap"))?149562L:0L))'
Substitute 'var proxy=new ProxySampler(CheckProxy);' @'
var proxy=new ProxySampler(()=>{
string scenario=File.Exists(Path.Combine(Data.State,"drop"))?"drop":"normal";
var ports=scenario=="drop"?new[]{new IPEndPoint(IPAddress.Loopback,18791)}:new[]{new IPEndPoint(IPAddress.Loopback,12460),new IPEndPoint(IPAddress.Loopback,18791)};
byte[] flags=new byte[9];flags[8]=3;
return ProxyFailure(1,"127.0.0.1:12460",flags,ports);
});
'@
$source=Join-Path $dir 'Fixture.cs'
$exe=Join-Path $dir 'Fixture.exe'
[IO.File]::WriteAllText($source,$code,[Text.UTF8Encoding]::new($true))
Copy-Item -LiteralPath "$PSScriptRoot\ClaudeProcessInventory.dll" -Destination $dir
& "$env:windir\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /codepage:65001 /target:winexe /r:System.Windows.Forms.dll /r:System.Drawing.dll /r:System.Web.Extensions.dll /r:Microsoft.CSharp.dll "/r:$dir\ClaudeProcessInventory.dll" "/out:$exe" $source "$PSScriptRoot\MonitorHeartbeat.cs" "$PSScriptRoot\GuardDiagnostics.cs" "$PSScriptRoot\GuardChecks.cs"
if($LASTEXITCODE){throw 'Fixture compilation failed'}
function Publish($name,$value){
 $file=Join-Path $state $name
 $temp=$file+'.'+[guid]::NewGuid()
 [IO.File]::WriteAllText($temp,($value | ConvertTo-Json -Compress))
 if([IO.File]::Exists($file)){
  $backup=$temp+'.bak'
  [IO.File]::Replace($temp,$file,$backup);[IO.File]::Delete($backup)
 }else{[IO.File]::Move($temp,$file)}
}
function Mark($age,$step){Publish 'monitor-progress.json' @{At=[datetime]::UtcNow.AddSeconds(-$age).ToString('o');Step=$step;Pid=123}}
function Wait-For($description,[scriptblock]$condition,$seconds=6){
 $deadline=[datetime]::UtcNow.AddSeconds($seconds)
 do{if(& $condition){return};Start-Sleep -Milliseconds 150}while([datetime]::UtcNow -lt $deadline)
 throw "Timed out waiting for $description"
}
function Read-State($file){if(Test-Path "$state\$file"){return (Read-Json "$state\$file")}}
function Phase {return (Read-State 'supervisor.json').HeartbeatPhase}
function Events($kind){Get-ChildItem $state -Filter 'events-*.jsonl' | Get-Content -Encoding UTF8 | ForEach-Object {if($_){$_ | ConvertFrom-Json}} | Where-Object Kind -eq $kind}
function No-Lock {if(Test-Path "$state\lock.json"){throw 'Unexpected lock'}}
[IO.File]::WriteAllText((Join-Path $dir 'config.json'),'{}')
$null=New-Item -ItemType File "$state\armed"
Publish 'status.json' @{At=[datetime]::UtcNow.AddMinutes(-2).ToString('o');Pid=123}
Mark 0 'check proxy settings'
$proc=Start-Process $exe -ArgumentList '--supervisor' -WindowStyle Hidden -PassThru
try{
 Wait-For 'same-process progress' {(Phase) -eq 'healthy'};No-Lock
 Mark 15 'enumerate protected processes'
 Wait-For 'first warning' {@(Events 'monitor-heartbeat-warning').Count -eq 1}
 No-Lock
 if((Events 'monitor-heartbeat-warning').Message -notlike '*enumerate protected processes*'){throw 'Missing step'}
 Mark 0 'check firewall'
 Wait-For 'recovery' {@(Events 'monitor-heartbeat-recovered').Count -eq 1};No-Lock
 'PASS short stall, step recorded, recovery without lock'
 Mark 15 'check firewall'
 Wait-For 'second warning' {@(Events 'monitor-heartbeat-warning').Count -eq 2}
 $null=New-Item -ItemType File "$state\drop"
 Wait-For 'lost proxy' {(Read-State 'lock.json').Reason -eq 'Missing local listener 12460'}
 Wait-For 'proxy enforcement' {@(Events 'fixture-stop').Count -eq 1}
 'PASS confirmed proxy loss during heartbeat grace'
 Remove-Item -LiteralPath "$state\drop","$state\lock.json"
 Mark 0 'check firewall'
 Wait-For 'fresh heartbeat' {(Phase) -eq 'healthy'}
 Mark 15 'read protected paths'
 Wait-For 'exit-test warning' {@(Events 'monitor-heartbeat-warning').Count -eq 3}
 Publish 'lock.json' @{At=[datetime]::UtcNow.ToString('o');Reason='Live:static exit: observed IP mismatch'}
 Wait-For 'independent enforcement of probe lock' {@(Events 'fixture-stop').Count -eq 2}
 'PASS independent enforcement of a confirmed exit mismatch'
 Remove-Item -LiteralPath "$state\lock.json"
 Mark 0 'check firewall'
 Wait-For 'next healthy cycle' {(Phase) -eq 'healthy'}
 Mark 15 'read firewall profiles'
 Wait-For 'persistent stall warning' {@(Events 'monitor-heartbeat-warning').Count -eq 4}
 $warn=(Events 'monitor-heartbeat-warning' | Select-Object -Last 1)
 No-Lock
 # The worker advanced after the warning; by the time the watcher sees the
 # marker it is already older than the 10-second freshness limit.
 $markerTime=([datetime]$warn.At).ToUniversalTime().AddSeconds(1)
 Wait-For 'delayed observation window' {[datetime]::UtcNow -gt $markerTime.AddSeconds(11)} 16
 Publish 'monitor-progress.json' @{At=$markerTime.ToString('o');Pid=123;Step='read firewall profiles'}
 Wait-For 'late progress recorded' {@(Events 'monitor-heartbeat-progress').Count -eq 1}
 $renewed=(Events 'monitor-heartbeat-progress' | Select-Object -Last 1)
 No-Lock
 Wait-For 'continued unresponsiveness' {(Read-State 'lock.json').Reason -like '*read firewall profiles*'} 68
 if(@(Events 'monitor-heartbeat-progress').Count -ne 1){throw 'Duplicate progress extended confirmation'}
 $delay=([datetime](Read-State 'lock.json').At-[datetime]$renewed.At).TotalSeconds
 if($delay -lt 59.9 -or $delay -gt 68){throw "Confirmation delay: $delay"}
 "PASS late progress credited once; sustained stall locked $delay seconds after recheck"
 Remove-Item -LiteralPath "$state\lock.json"
 [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes("$PSScriptRoot\ClaudeNetworkGuard.exe"))
 $script:monitorPulse=[ClaudeGuard.MonitorPulse]::new($state.FullName,$PID)
 $held=[IO.File]::Open("$state\monitor-progress.json",'Open','Read','Read')
 $heldStatus=$null
 try{
  Publish 'status.json' @{At=[datetime]::UtcNow.AddMinutes(-4).ToString('o');Pid=$PID;ProgressToken=$monitorPulse.Token}
  $heldStatus=[IO.File]::Open("$state\status.json",'Open','Read','Read')
  $timer=[Diagnostics.Stopwatch]::StartNew()
  for($n=0;$n -lt 64;$n++){
   Set-MonitorStep "fixture-step-$n"
   Write-MonitorStatus @{At=[datetime]::UtcNow.AddMinutes(-4).ToString('o');Pid=$PID;FixtureSequence=$n}
  }
  if($timer.Elapsed.TotalSeconds -gt 2){throw 'Steps blocked on diagnostic file'}
  Wait-For 'live shared progress despite a blocked progress file' {
   $v=Read-State 'supervisor.json';$v.HeartbeatPhase -in @('healthy','recovered') -and $v.ProgressSource -eq 'shared-memory' -and $v.MonitorStep -like 'fixture-step-63*'
  }
  Wait-For 'both independent journals observed file contention' {$script:monitorPulse.DiagnosticError -and $script:monitorPulse.StatusError} 8
  No-Lock
  if((Read-State 'monitor-progress.json').Step -like 'fixture-*'){throw 'Blocked diagnostic file was unexpectedly updated'}
  'PASS blocked progress and status files permit real monitor steps and cross-process heartbeat'
  $held.Dispose();$held=$null
  $heldStatus.Dispose();$heldStatus=$null
  Wait-For 'ordered diagnostic journal recovery' {(Read-State 'monitor-progress.json').Step -eq 'fixture-step-63' -and (Read-State 'status.json').FixtureSequence -eq 63}
  $beforeWarnings=@(Events 'monitor-heartbeat-warning').Count
  $replacement=[ClaudeGuard.MonitorPulse]::new($state.FullName,$PID)
  $replacement.Advance('replacement-monitor-step')
  Publish 'status.json' @{At=[datetime]::UtcNow.ToString('o');Pid=$PID;ProgressToken=$replacement.Token}
  Wait-For 'new monitor generation while predecessor heartbeat remains fresh' {(Read-State 'supervisor.json').MonitorStep -like 'replacement-monitor-step*'} 5
  if(@(Events 'monitor-heartbeat-warning').Count -ne $beforeWarnings){throw 'Healthy role handoff generated a spurious warning'}
  $script:monitorPulse.Dispose();$script:monitorPulse=$replacement
  Wait-For 'replacement progress persisted' {(Read-State 'monitor-progress.json').Step -eq 'replacement-monitor-step'}
  'PASS healthy monitor replacement changes generation without a heartbeat warning'
  $proof=(Read-State 'monitor-progress.json').At
  Wait-For 'a stopped monitor thread is stale even with a running journal' {(Read-State 'supervisor.json').GuardStale} 14
  if((Read-State 'monitor-progress.json').At -ne $proof){throw 'Journal invented progress'}
  Publish 'status.json' @{At=[datetime]::UtcNow.AddMinutes(-4).ToString('o');Pid=$PID;ProgressToken=[guid]::NewGuid().ToString('N')}
  Wait-For 'ignore wrong monitor generation' {$v=Read-State 'supervisor.json';$v.GuardStale -and $v.ProgressSource -eq 'status' -and $v.MonitorStep -notlike 'fixture-*' -and $v.MonitorStep -notlike 'replacement-monitor-step*'}
  'PASS stale shared memory, diagnostic file and previous monitor generation cannot simulate liveness'
  $null=New-Item -ItemType File "$state\observer-gap"
  Wait-For 'the original incident interval starts a new verification' {@(Events 'monitor-observation-gap').Count -gt 0}
  No-Lock
  $null=New-Item -ItemType File "$state\drop"
  Wait-For 'proxy protection after observer pause' {(Read-State 'lock.json').Reason -eq 'Missing local listener 12460'}
  'PASS 149.562-second observer gap cannot lock on return; confirmed proxy loss still locks immediately'
 }finally{if($held){$held.Dispose()};if($heldStatus){$heldStatus.Dispose()};$script:monitorPulse.Dispose();$script:monitorPulse=$null}
}finally{if(-not $proc.HasExited){$proc.Kill();$proc.WaitForExit()};$proc.Dispose()}

param([string]$OutputPath,[switch]$Quarantined,[string]$RunId,[int]$MonitorPid)
$guardBootstrapRole='probe';$guardBootstrapRun=if($RunId){$RunId}else{[guid]::NewGuid().ToString('N')}
. "$PSScriptRoot\Common.ps1"
. "$PSScriptRoot\ExitPolicy.ps1"
. "$PSScriptRoot\WebRtcChecks.ps1"
$checks=[Collections.Generic.List[object]]::new()
Start-GuardTrace 'probe' $RunId
$probePulse=if($RunId){[ClaudeGuard.MonitorPulse]::new($StateRoot,$PID,'probe',$RunId)}
function Set-ProbeStep([string]$Step,[string]$Resource='',[int]$TargetPid=0,[string]$TargetName=''){
 [ClaudeGuard.GuardTrace]::Phase($Step,$Resource,$TargetPid,$TargetName)
 if($probePulse){
  $label=$Step
  if($Resource){$label+=' | '+$Resource}
  if($TargetPid){$label+=' | '+$TargetName+' PID '+$TargetPid}
  $probePulse.Advance($label)
 }
 Start-StepTiming $Step
}
function Add-NetworkResult($Result){
 $checks.Add($Result)
 if($Result.Status -eq 'fail' -and $RunId -and (Test-Path (Join-Path $StateRoot 'armed'))){
  Set-Lock ($Result.Name+': '+$Result.Detail)
 }
}
[ClaudeGuard.ProbeTools]::RegistryDiagnostics($StateRoot)
function Add-Check($Name,$Passed,$Detail=''){$checks.Add([pscustomobject]@{Name=$Name;Status=$(if($Passed){'pass'}else{'fail'});Detail=$Detail})}
try{
 Set-ProbeStep 'Expected exit configuration' $Config.DesiredPath
 $desired=Read-Json $Config.DesiredPath
 $null=Get-ExitCheck 'Expected exit configuration' $null $desired.exitIp
 Add-Type -AssemblyName System.Net.Http
 function Fetch($Url,$Proxy,[int]$TimeoutSeconds=6){
  for($attempt=1;$attempt -le 2;$attempt++){
   Set-ProbeStep ("HTTP {0} (attempt {1}/2)" -f ([uri]$Url).GetLeftPart([UriPartial]::Path),$attempt)
   $handler=New-Object Net.Http.HttpClientHandler
   $handler.UseProxy=[bool]$Proxy
   if($Proxy){$handler.Proxy=New-Object Net.WebProxy($Proxy)}
   $client=New-Object Net.Http.HttpClient($handler)
   $client.Timeout=[timespan]::FromSeconds($TimeoutSeconds)
   try{
    return ($client.GetStringAsync($Url).GetAwaiter().GetResult() | ConvertFrom-Json)
   }catch{
    $cause=$_.Exception
    while($cause.InnerException){$cause=$cause.InnerException}
    if($cause -isnot [OperationCanceledException]){throw}
    if($attempt -eq 2){throw "Health request timed out twice ($TimeoutSeconds seconds per attempt)"}
    Write-Event 'probe-retry' ('Health request timed out; verifying again: '+([uri]$Url).Host)
   }finally{$client.Dispose();$handler.Dispose()}
  }
 }
 try{$r=Fetch $desired.exitCheck.url $desired.localProxy;Add-NetworkResult (Get-ExitCheck 'Live:static exit' $r.ip $desired.exitIp)}catch{
  $checks.Add([pscustomobject]@{Name='Live:static exit';Status='warning';Detail=('Exit check unavailable: '+$_.Exception.Message)})
 }
 if(-not $Quarantined){
  try{
   $r=Fetch 'http://127.0.0.1:18791/proxy-check' ''
   Add-NetworkResult (Get-ExitCheck 'Live:router exit' $r.exitIP $desired.exitIp)
   $port=0
   $validPort=[int]::TryParse([string]$r.proxyPeer.port,[ref]$port) -and $port -gt 0 -and $port -le 65535
   $peerStatus=if(-not $validPort){'unknown'}elseif($port -eq 12460){'pass'}else{'fail'}
   Add-NetworkResult ([pscustomobject]@{Name='Live:router proxy peer';Status=$peerStatus;Detail=('Observed port '+$r.proxyPeer.port+'; expected 12460')})
  }catch{$checks.Add([pscustomobject]@{Name='Live:router exit';Status='warning';Detail=('Exit check unavailable: '+$_.Exception.Message)})}
 }
 foreach($entry in @(@{Type='A';Server='127.0.0.1'},@{Type='AAAA';Server='::1'})){
  Set-ProbeStep ('DNS query '+$entry.Type+' via '+$entry.Server)
  try{$r=@(Resolve-DnsName example.com -Type $entry.Type -Server $entry.Server -DnsOnly -QuickTimeout -ErrorAction Stop);if(-not @($r|Where-Object IPAddress).Count){throw 'No address in DNS reply'};Add-Check ('DNS query '+$entry.Type) $true}catch{$checks.Add([pscustomobject]@{Name=('DNS query '+$entry.Type);Status='unknown';Detail=$_.Exception.Message})}
 }
 Set-ProbeStep 'Local configuration audit'
 $auditArgs=@{Root=$Config.RuntimeRoot}
 $parameters=(Get-Command $Config.AuditScript).Parameters
 if($parameters.ContainsKey('ReadProxyHeartbeat')){
  $auditArgs.ReadProxyHeartbeat={param($path)
   $feed=[ClaudeGuard.GuardFiles]::new();$budget=[Diagnostics.Stopwatch]::StartNew()
   do{$sample=$feed.Poll($path,$true);if($sample.Json){return ($sample.Json|ConvertFrom-Json)};Start-Sleep -Milliseconds 60}while($budget.ElapsedMilliseconds -lt 1600)
   throw ('Upstream heartbeat unavailable within 1.6s: '+$sample.Error)
  }
 }
 if($parameters.ContainsKey('ReadListenerImage')){$auditArgs.ReadListenerImage={param($owner) [ClaudeGuard.ProbeTools]::SocketOwnerImage([int]$owner)}}
 if($RunId -and $parameters.ContainsKey('OnStep')){
  $auditArgs.OnStep={param($step,$resource,$targetPid,$targetName) Set-ProbeStep $step $resource ([int]$targetPid) $targetName}
 }
 $base=& $Config.AuditScript @auditArgs | ConvertFrom-Json
 foreach($c in $base.Checks){
  if($Quarantined -and $c.Name -in @('Task:Claude Model Router Watchdog','Task:noninteractive Claude Model Router Watchdog','Listener:TCP18791')){$c.Status='quarantined';$c.Detail='Stopped intentionally while locked'}
  $checks.Add($c)
 }
 Set-ProbeStep 'Protected target manifest'
 $targets=(Read-Json (Join-Path $Config.RuntimeRoot 'EgressGuard\targets.json')).Targets
 Set-ProbeStep 'WebRTC policies'
 foreach($check in @(Get-WebRtcChecks)){$checks.Add($check)}
 . "$PSScriptRoot\LoopbackChecks.ps1"
 Set-ProbeStep 'Loopback filters'
 foreach($check in @(Get-LoopbackChecks)){$checks.Add($check)}
 Set-ProbeStep 'Claude desktop package discovery'
 $packages=@(Get-AppxPackage 'Claude')
 Add-Check 'Desktop package discovery' ($packages.Count -gt 0)
 Set-ProbeStep 'Enumerate installed Claude executables' $Config.CodeRoot
 $installed=@($packages | ForEach-Object {Get-ChildItem -LiteralPath (Join-Path $_.InstallLocation 'app') -Recurse -Filter *.exe -File -ErrorAction Stop | ForEach-Object {$_.FullName}})
 $installed+=@(Get-ChildItem -LiteralPath $Config.CodeRoot -Filter claude.exe -Recurse -File | ForEach-Object {$_.FullName})
 foreach($path in $installed){Add-Check ('Version coverage: '+$path) (@($targets | Where-Object {$_.Path -ieq $path}).Count -gt 0)}
 Set-ProbeStep 'Running Claude processes'
 foreach($p in @(Get-ProtectedProcesses)){Add-Check ('Running path: '+$p.Path) (@($targets | Where-Object {$_.Path -ieq $p.Path}).Count -gt 0)}
 Set-ProbeStep 'Auto-update policies'
 $policy=(Get-ItemProperty 'HKLM:\SOFTWARE\Policies\Claude' -ErrorAction Stop).disableAutoUpdates
 Add-Check 'Desktop auto-update disabled' ($policy -eq 1)
 $code=Read-Json (Join-Path $env:USERPROFILE '.claude\settings.json')
 Add-Check 'Code auto-update disabled' ($code.env.DISABLE_AUTOUPDATER -eq '1')
 }catch{$checks.Add([pscustomobject]@{Name='Probe exception';Status='unknown';Detail=([ClaudeGuard.GuardTrace]::CurrentStep+' | '+$_.Exception.GetBaseException().Message)})}
Resolve-ProxyHeartbeat $checks ([bool]$Quarantined)
$unverified=@($checks|Where-Object Status -eq 'unknown'|ForEach-Object Name)
$summary=Get-HealthSummary $checks
Set-ProbeStep 'Publishing health report' $OutputPath
foreach($warning in $summary.Warnings){$kind=if($warning -like 'Live:*'){'exit-warning'}else{'audit-warning'};Write-Event $kind $warning}
if($summary.Inconclusive -or -not $summary.Healthy){Write-Event 'probe-result-evidence' ((@($checks|Where-Object {$_.Status -in @('unknown','fail') -or $_.Name -like 'Live:*'}|ForEach-Object {$_.Name+' = '+$_.Status+' '+$_.Detail})) -join ' | ')}
$completed=@{At=[datetime]::UtcNow.ToString('o');RunId=$RunId;Healthy=$summary.Healthy;Inconclusive=$summary.Inconclusive;Quarantined=[bool]$Quarantined;ExpectedExit=$desired.exitIp;Checks=@($checks);UnverifiedChecks=$unverified;Failures=$summary.Failures;Warnings=$summary.Warnings;SessionId=(Get-Process -Id $PID).SessionId;Pid=$PID}
if($MonitorPid -gt 0 -and $RunId){
 $box=[ClaudeGuard.InventoryBox]::OpenHealthWriter($MonitorPid,$RunId)
 try{$box.Publish(($completed|ConvertTo-Json -Depth 8 -Compress),1)}finally{$box.Dispose()}
}else{Write-Json $OutputPath $completed}
if($RunId){Complete-StepTiming}
[ClaudeGuard.GuardTrace]::Finish()
[ClaudeGuard.GuardTrace]::Flush(350)
if($probePulse){$probePulse.Dispose()}

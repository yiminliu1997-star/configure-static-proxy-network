$ErrorActionPreference='Stop'
$script:AppRoot=$PSScriptRoot
$script:StateRoot=Join-Path $AppRoot 'state'
$configurationPath=Join-Path $AppRoot 'config.json'
$startupOp=$null
if($guardBootstrapRole){
 if(-not ('ClaudeGuard.GuardTrace' -as [type])){[void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $AppRoot 'ClaudeNetworkGuard.exe')))}
 [ClaudeGuard.GuardTrace]::Initialize($StateRoot,$guardBootstrapRole,$guardBootstrapRun)
 $startupOp=[ClaudeGuard.GuardTrace]::Begin('Read guard startup configuration',$configurationPath,0,$null)
}
try{$script:Config=Get-Content -LiteralPath $configurationPath -Raw -Encoding UTF8|ConvertFrom-Json}finally{if($startupOp){$startupOp.Dispose()}}
function Read-Json([string]$Path){
 $trace=if($script:traceEnabled){[ClaudeGuard.GuardTrace]::Begin('Read JSON',$Path,0,$null)}
 try{return Read-JsonCore $Path}finally{if($trace){$trace.Dispose()}}
}
function Read-JsonCore([string]$Path){
 # Replacement can briefly hide or lock the destination even with delete sharing.
 for($attempt=0;;$attempt++){
  $stream=$null
  $reader=$null
  try{
   $stream=[IO.File]::Open($Path,[IO.FileMode]::Open,[IO.FileAccess]::Read,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
   $reader=New-Object IO.StreamReader($stream,[Text.Encoding]::UTF8,$true)
   return ($reader.ReadToEnd() | ConvertFrom-Json)
  }catch{
   $cause=$_.Exception
   while($cause.InnerException){$cause=$cause.InnerException}
   $code=$cause.HResult -band 65535
   if($cause -isnot [IO.IOException] -or $code -notin @(2,32,33) -or $attempt -ge 20){throw}
  }finally{
   if($reader){$reader.Dispose()}
   if($stream){$stream.Dispose()}
  }
  Start-Sleep -Milliseconds 50
 }
}
function Write-Json([string]$Path,$Value){
 $trace=if($script:traceEnabled){[ClaudeGuard.GuardTrace]::Begin('Publish JSON',$Path,0,$null)}
 try{Write-JsonCore $Path $Value}finally{if($trace){$trace.Dispose()}}
}
function Write-JsonCore([string]$Path,$Value){
 $temp=$Path+'.'+[guid]::NewGuid().ToString('N')+'.tmp'
 [IO.File]::WriteAllText($temp,($Value | ConvertTo-Json -Depth 30),[Text.UTF8Encoding]::new($false))
 try{
  for($attempt=0;$attempt -lt 21;$attempt++){
   try{
    if(Test-Path -LiteralPath $Path){
     $backup=$Path+'.replace-'+[guid]::NewGuid().ToString('N')
     [IO.File]::Replace($temp,$Path,$backup)
     Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue
    }else{[IO.File]::Move($temp,$Path)}
    return
   }catch{
    $cause=$_.Exception;while($cause.InnerException){$cause=$cause.InnerException}
    $native=$cause.HResult -band 65535
    if($native -notin @(32,33) -or $attempt -eq 20){throw}
    # Retry only transient sharing violations for at most 1 second. Permanent failures still lock.
    Start-Sleep -Milliseconds 50
   }
  }
 }finally{if(Test-Path -LiteralPath $temp){Remove-Item -LiteralPath $temp -Force -ErrorAction SilentlyContinue}}
}
function Write-Event([string]$Kind,[string]$Message){
 if($script:traceEnabled){[ClaudeGuard.GuardTrace]::Event($Kind,$Message);return}
 # Each process has its own log, avoiding concurrent append/truncation races.
 $path=Join-Path $StateRoot ('events-'+$PID+'.jsonl')
 if((Test-Path $path) -and (Get-Item $path).Length -gt 2097152){Move-Item -LiteralPath $path -Destination ($path+'.previous') -Force}
 [IO.File]::AppendAllText($path,((@{At=[datetime]::UtcNow.ToString('o');Kind=$Kind;Message=$Message} | ConvertTo-Json -Compress)+[Environment]::NewLine),[Text.UTF8Encoding]::new($false))
}
function Import-ProcessInventory {
 if(-not ('ClaudeGuard.ProcessInventory' -as [type])){
  [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $AppRoot 'ClaudeProcessInventory.dll')))
 }
}
function Is-Protected([string]$Name,[string]$Path){
 Import-ProcessInventory
 return [ClaudeGuard.ProcessInventory]::IsProtected($Name,$Path,$Config.DedicatedNode,$Config.CodeRoot)
}
function Get-ProtectedProcesses {
 Import-ProcessInventory
 $snapshot=if($script:traceEnabled){[ClaudeGuard.ProbeTools]::Capture($Config.DedicatedNode,$Config.CodeRoot)}else{[ClaudeGuard.ProcessInventory]::Capture($Config.DedicatedNode,$Config.CodeRoot,$null)}
 if($snapshot.ElapsedMs -ge 2000){Write-Event 'process-scan-slow' ("Inventory {0} ms; list {1} ms; slowest path {2} {3} ms" -f $snapshot.ElapsedMs,$snapshot.EnumerateMs,$snapshot.Slowest,$snapshot.SlowestMs)}
 if($snapshot.Failures.Count){throw ($snapshot.Failures -join '; ')}
 return $snapshot.Matches
}
function Stop-Protected([bool]$AllowRouter=$false,[object[]]$Processes=@(Get-ProtectedProcesses)){
 Import-ProcessInventory
 foreach($p in $Processes){
  if(-not (Is-Protected ([IO.Path]::GetFileNameWithoutExtension($p.Path)) $p.Path)){continue}
  if($AllowRouter -and $p.Path -ieq $Config.DedicatedNode){continue}
  try{
   if($script:traceEnabled){Set-MonitorStep ('Stop verified '+$p.Name+' PID '+$p.Id+' | '+$p.Path)}
   if([ClaudeGuard.ProcessInventory]::StopExact($p.Id,$p.Path)){Write-Event 'terminated' ($p.Name+' PID '+$p.Id)}
  }catch{Write-Event 'termination-error' ($p.Name+' PID '+$p.Id+': '+$_.Exception.Message)}
 }
}
function Set-Lock([string]$Reason){
 $op=if($script:traceEnabled){[ClaudeGuard.GuardTrace]::Begin('Create persistent safety lock',(Join-Path $StateRoot 'lock.json'),0,$null)}
 try{New-PersistentLock $Reason}finally{if($op){$op.Dispose()}}
}
function New-PersistentLock([string]$Reason){
 $path=Join-Path $StateRoot 'lock.json'
 if(Test-Path -LiteralPath $path){return}
 $stream=$null;$record=@{At=[datetime]::UtcNow.ToString('o');Reason=$Reason}
 try{
  $stream=[IO.File]::Open($path,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
  $bytes=[Text.Encoding]::UTF8.GetBytes(($record | ConvertTo-Json))
  $stream.Write($bytes,0,$bytes.Length)
 }catch [IO.IOException]{if(-not (Test-Path $path)){throw};return}finally{if($stream){$stream.Dispose()}}
 if($script:stateFeed){$script:ownLock=$record;$script:stateFeed.Invalidate($path)}
 Write-Event 'locked' $Reason
}
function Get-Lock {if(Test-Path (Join-Path $StateRoot 'lock.json')){try{return (Read-Json (Join-Path $StateRoot 'lock.json'))}catch{return [pscustomobject]@{Reason='Lock record pending or unreadable';At=[datetime]::UtcNow.ToString('o')}}};return $null}
function Is-Fresh($Report,[int]$MaxSeconds){
 if(-not $Report -or -not $Report.At){return $false}
 try{$age=([datetime]::UtcNow-([datetime]$Report.At).ToUniversalTime()).TotalSeconds;return $age -ge -5 -and $age -le $MaxSeconds}catch{return $false}
}
function Can-Unlock($Report){return ($Report -and (Is-Fresh $Report 45) -and $Report.Healthy -eq $true)}
function Complete-StepTiming {
 if($script:stepTimer -and $script:stepTimer.IsRunning){
  $script:stepTimer.Stop()
  if($script:stepTimer.ElapsedMilliseconds -ge 2000){
   Write-Event 'slow-step' ("{0} | {1} ms" -f $script:timedStep,$script:stepTimer.ElapsedMilliseconds)
  }
 }
}
function Start-StepTiming([string]$Step){
 Complete-StepTiming
 $script:timedStep=$Step
 if($null -eq $script:stepTimer){$script:stepTimer=[Diagnostics.Stopwatch]::new()}
 $script:stepTimer.Restart()
}
function Import-GuardRuntime {
 if(-not ('ClaudeGuard.MonitorPulse' -as [type])){[void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $AppRoot 'ClaudeNetworkGuard.exe')))}
}
function Start-GuardTrace($Role,$Identity){
 Import-GuardRuntime
 Import-ProcessInventory
 [ClaudeGuard.GuardTrace]::BindInventory([ClaudeGuard.ProcessInventory].Assembly)
 [ClaudeGuard.GuardTrace]::Initialize($StateRoot,$Role,[string]$Identity)
 $script:traceEnabled=$true
}
function Read-GuardReport([string]$Name,[switch]$Optional){
 $path=Join-Path $StateRoot $Name
 if(-not $script:stateFeed){if(Test-Path $path){return Read-Json $path};return}
 $r=$script:stateFeed.Poll($path,$true)
 if($r.Json){
  if($script:readCache[$Name].Text -cne $r.Json){$script:readCache[$Name]=@{Text=$r.Json;Value=($r.Json | ConvertFrom-Json)}}
  return $script:readCache[$Name].Value
 }
 # Preserve the original producer timestamp across a transient missing/unreadable file.
 if($script:readCache[$Name]){return $script:readCache[$Name].Value}
 if(-not $Optional -and (-not $r.Seen -or $r.Error)){throw "Awaiting verified read of $Name $($r.Error)"}
}
function Test-GuardFlag([string]$Name){
 $path=Join-Path $StateRoot $Name
 if(-not $script:stateFeed){return Test-Path $path}
 $r=$script:stateFeed.Poll($path,$false)
 if(-not $r.Seen -or -not (Is-Fresh @{At=$r.Checked} 10)){throw "Cannot verify flag $Name $($r.Error)"}
 return $r.Present
}
function Read-ControlCommand {
 if($script:stateFeed){
  $raw=$script:commandInbox.Poll()
  if($raw){return ($raw|ConvertFrom-Json)}
  return
 }
 $inbox=Join-Path $StateRoot 'command.json'
 if(Test-Path $inbox){$v=Read-Json $inbox;Remove-Item -LiteralPath $inbox -Force;return $v}
}
function Complete-ControlCommand {
 if($script:stateFeed){$script:commandInbox.Acknowledge()}
}
function Get-ControlLock {
 if(-not $script:stateFeed){return Get-Lock}
 if($script:ownLock){return $script:ownLock}
 $r=$script:stateFeed.Poll((Join-Path $StateRoot 'lock.json'),$true)
 if($r.Present){$script:lockRemovalUtc=$null;if($r.Json){return ($r.Json|ConvertFrom-Json)};return @{Reason='Lock record present';At=[datetime]::UtcNow.ToString('o')}}
 # Successful deletion is a fresh observation during the handoff to the first asynchronous read.
 if(-not $r.Seen -and -not $r.Error -and $script:lockRemovalUtc -and (Is-Fresh @{At=$script:lockRemovalUtc} 2)){return $null}
 if($r.Seen -and -not $r.Error){$script:lockRemovalUtc=$null}
 if(-not $r.Seen -or -not (Is-Fresh @{At=$r.Checked} 10)){throw "Cannot verify lock state $($r.Error)"}
 return $null
}
function Get-SupervisorHeartbeat {
 if(-not $script:stateFeed){return Read-Json (Join-Path $StateRoot 'supervisor.json')}
 $peer=Read-GuardReport 'supervisor.json' -Optional
 $mark=$script:peerReader.ReadCurrent()
 if($mark -and (Is-Fresh @{At=$mark.At} 10)){
  if($peer.ProgressToken -and (Is-Fresh $peer 10)){
   $replacement=$script:peerReader.TryHandoff([int]$peer.Pid,[string]$peer.ProgressToken,$mark.At)
   if($replacement){$mark=$replacement}
  }
  return @{At=$mark.At;Pid=$script:peerReader.OwnerPid;Step=$mark.Step;Source='shared-memory'}
 }
 if($peer.ProgressToken){$mark=$script:peerReader.Read([int]$peer.Pid,[string]$peer.ProgressToken)}
 if($mark -and (!$peer.At -or $mark.At -gt ([datetime]$peer.At).ToUniversalTime())){return @{At=$mark.At;Pid=$script:peerReader.OwnerPid;Step=$mark.Step;Source='shared-memory'}}
 return $peer
}
function New-MonitorPulse {
 if(-not ('ClaudeGuard.MonitorPulse' -as [type])){
  [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $AppRoot 'ClaudeNetworkGuard.exe')))
 }
 if($guardBootstrapRole -eq 'monitor'){return [ClaudeGuard.MonitorPulse]::new($StateRoot,$PID,'monitor',$guardBootstrapRun)}
 return [ClaudeGuard.MonitorPulse]::new($StateRoot,$PID)
}
function Get-ObservedSeconds($Window,[double]$Tick){
 $gap=$Tick-$Window.Previous
 $Window.Previous=$Tick
 if($gap -gt 10){$Window.Gaps++;$Window.LastGap=$gap}
 elseif($gap -gt 0){$Window.Seconds+=$gap}
 return $Window.Seconds
}
function Write-MonitorStatus($Status){
 if($script:monitorPulse){
  $Status.ProgressToken=$script:monitorPulse.Token
  $Status.ProgressFileError=$script:monitorPulse.DiagnosticError
  $Status.StatusFileError=$script:monitorPulse.StatusError
  $script:monitorPulse.PublishStatus(($Status | ConvertTo-Json -Depth 30 -Compress))
 }else{Write-Json (Join-Path $StateRoot 'status.json') $Status}
}
function Set-MonitorStep([string]$Step){
 if($script:monitorPulse){
  $script:monitorPulse.Advance($Step)
  if($script:traceEnabled){[ClaudeGuard.GuardTrace]::Phase($Step,$null,0,$null)}
  Start-StepTiming $Step
  return
 }
 Start-StepTiming ('写入主监控步骤记录：'+$Step)
 Write-Json (Join-Path $StateRoot 'monitor-progress.json') @{At=[datetime]::UtcNow.ToString('o');Pid=$PID;Step=$Step}
 Start-StepTiming $Step
}
function Check-Fast([bool]$Locked,[object[]]$Processes){
 $fail=[Collections.Generic.List[string]]::new()
 try{
  Set-MonitorStep '快速检查：系统代理配置'
  $inet=Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
  $conn=Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings\Connections'
  if($inet.ProxyEnable -ne 1 -or $inet.ProxyServer -ne '127.0.0.1:12460' -or $conn.DefaultConnectionSettings[8] -ne 3){$fail.Add('Windows proxy changed')}
  Set-MonitorStep '快速检查：本机监听端口'
  $ports=@([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() | Where-Object {$_.Address.ToString() -in @('127.0.0.1','::1')} | ForEach-Object {$_.Port})
  foreach($port in @(12460,53)){if($ports -notcontains $port){$fail.Add('Missing local listener '+$port)}}
  if(-not $Locked -and $ports -notcontains 18791){$fail.Add('Router listener missing')}
  Set-MonitorStep '快速检查：受保护程序清单与文件'
  $targets=Read-Json (Join-Path $Config.RuntimeRoot 'EgressGuard\targets.json')
  foreach($t in $targets.Targets){if(-not (Test-Path -LiteralPath $t.Path)){$fail.Add('Protected executable removed: '+$t.Label)}}
  Set-MonitorStep '快速检查：核对进程清单中的路径'
  if(-not $PSBoundParameters.ContainsKey('Processes')){$Processes=@(Get-ProtectedProcesses)}
  $covered=@($targets.Targets.Path)
  foreach($p in $Processes){if($p.Path -notin $covered){$fail.Add('New Claude executable not covered: '+$p.Path)}}
  Set-MonitorStep '快速检查：防火墙配置'
  $fw=New-Object -ComObject HNetCfg.FwPolicy2
  foreach($profile in @(1,2,4)){if(-not $fw.FirewallEnabled($profile)){$fail.Add('Windows firewall disabled')}}
 }catch{$fail.Add('Fast check failed: '+$_.Exception.Message)}
 return $fail.ToArray()
}

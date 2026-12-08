param([switch]$Holder,[string]$Directory,[string]$Identity)
$ErrorActionPreference='Stop'
if($Holder){
 $held=[IO.File]::Open((Join-Path $Directory 'held.txt'),'Open','ReadWrite','None')
 $mutex=[Threading.Mutex]::new($true,('Local\ClaudeGuardTraceTest.'+$Identity))
 try{[IO.File]::WriteAllText((Join-Path $Directory 'ready'),[string]$PID);Start-Sleep -Seconds 35}finally{$mutex.ReleaseMutex();$mutex.Dispose();$held.Dispose()}
 return
}
. "$PSScriptRoot\Common.ps1"
$dir=(New-Item -ItemType Directory -Path (Join-Path $env:TEMP ('GuardAuditTest-'+[guid]::NewGuid().ToString('N')))).FullName
$StateRoot=$dir
$identity=[guid]::NewGuid().ToString('N')
$path=Join-Path $dir 'held.txt'
[IO.File]::WriteAllText($path,'fixture')
Start-GuardTrace 'fixture' $identity
function Wait-For([scriptblock]$test,[string]$message,[int]$ms=9000){
 $w=[Diagnostics.Stopwatch]::StartNew();do{if(& $test){return};Start-Sleep -Milliseconds 80}while($w.ElapsedMilliseconds -lt $ms);throw $message
}
function Check($ok,[string]$message){if(-not $ok){throw $message};"PASS $message"}
function StallEvents {
 $f=Join-Path $dir 'stalls.jsonl'
 if(Test-Path $f){Get-Content -LiteralPath $f -Encoding UTF8 |Where-Object {$_}|ForEach-Object {try{$_|ConvertFrom-Json}catch{}}}
}
$proc=Start-Process -FilePath $Config.PowerShell -WindowStyle Hidden -PassThru -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-File',('"'+$PSCommandPath+'"'),'-Holder','-Directory',('"'+$dir+'"'),'-Identity',$identity)
try{
 Wait-For {Test-Path -LiteralPath (Join-Path $dir 'ready')} 'holder startup'
 $op=[ClaudeGuard.GuardTrace]::Begin('Wait for controlled file',$path,$proc.Id,'powershell')
 try{
  $timer=[Diagnostics.Stopwatch]::StartNew()
  do{try{$read=[IO.File]::OpenRead($path);$read.Dispose()}catch [IO.IOException]{};Start-Sleep -Milliseconds 100
   $c=@(StallEvents|Where-Object {$_.Phase -eq 'attribution' -and $_.Step -eq 'Wait for controlled file'})
  }while(-not $c.Count -and $timer.Elapsed.TotalSeconds -lt 12)
 }finally{$op.Dispose()}
 Check ($c.Count -gt 0 -and $c[-1].Pid -eq $PID -and $c[-1].TargetPid -eq $proc.Id -and $c[-1].Resource -eq $path) 'file stall records actor, target PID, operation and path'
 Check (@($c[-1].FileUsers|Where-Object Pid -eq $proc.Id).Count -eq 1) 'Windows identifies the independent process holding the file'
 Add-Type -TypeDefinition 'using System;using System.Runtime.InteropServices;public static class FixtureWait{[DllImport("kernel32.dll")]public static extern uint WaitForSingleObject(IntPtr handle,uint milliseconds);}'
 $mx=[Threading.Mutex]::OpenExisting(('Local\ClaudeGuardTraceTest.'+$identity))
 $op=[ClaudeGuard.GuardTrace]::Begin('Wait for controlled kernel mutex','named mutex',0,$null)
 try{$acquired=[FixtureWait]::WaitForSingleObject($mx.SafeWaitHandle.DangerousGetHandle(),4200);if($acquired -eq 0){$mx.ReleaseMutex();throw 'unexpected mutex acquisition'}}finally{$op.Dispose();$mx.Dispose()}
 Wait-For {@(StallEvents|Where-Object {$_.Step -eq 'Wait for controlled kernel mutex' -and $_.Phase -eq 'attribution'}).Count} 'missing wait-chain sample'
 $chain=@(StallEvents|Where-Object {$_.Step -eq 'Wait for controlled kernel mutex' -and $_.Phase -eq 'attribution'})[-1]
 Check (@($chain.WaitChainOwners|Where-Object Pid -eq $proc.Id).Count -ge 1) 'Windows wait chain identifies the blocking process independently of the target field'
}finally{if(-not $proc.HasExited){$proc.Kill();$null=$proc.WaitForExit(2000)};$proc.Dispose()}
$events=Join-Path $dir ('events-'+$PID+'.jsonl');[IO.File]::WriteAllText($events,'')
$hold=[IO.File]::Open($events,'Open','Read','Read')
try{$w=[Diagnostics.Stopwatch]::StartNew();1..90|ForEach-Object {Write-Event 'fixture-journal' ('event '+$_)};Check ($w.Elapsed.TotalSeconds -lt 2) 'blocked event log never blocks the checking thread'
 $op=[ClaudeGuard.GuardTrace]::Begin('Independent stall journal','fixture',0,$null)
 try{Wait-For {@(StallEvents|Where-Object Step -eq 'Independent stall journal').Count} 'stall journal was blocked by normal events'}finally{$op.Dispose()}
 Check $true 'stall details remain writable during separate event-log contention'
}finally{$hold.Dispose()}
[ClaudeGuard.GuardTrace]::Flush(4000)
Check (@([IO.File]::ReadAllLines($events)|Where-Object {$_ -match 'fixture-journal'}).Count -eq 90) 'queued events survive transient sharing contention'
$run=[guid]::NewGuid().ToString('N');$reader=[ClaudeGuard.InventoryBox]::CreateHealth($PID,$run);$writer=[ClaudeGuard.InventoryBox]::OpenHealthWriter($PID,$run)
try{
 $output=Join-Path $dir 'health.json';[IO.File]::WriteAllText($output,'{"Old":true}')
 $disk=[ClaudeGuard.LatestFile]::new($output);$hold=[IO.File]::Open($output,'Open','Read','Read')
 try{
  $result='{"Healthy":true,"Sequence":1}';$writer.Publish($result,1);$disk.Publish($result)
  Check ($reader.ReadOwn(0) -eq $result) 'completed health reaches the monitor while its disk file is blocked'
  $result='{"Healthy":false,"Sequence":2}';$writer.Publish($result,2);$disk.Publish($result)
  Check ($reader.ReadOwn(1) -eq $result) 'confirmed unhealthy results also reach the monitor immediately'
 }finally{$hold.Dispose()}
 Wait-For {try{[IO.File]::ReadAllText($output) -eq $result}catch{$false}} 'health journal did not catch up'
 Check $true 'disk export converges to the latest health result'
}finally{$writer.Dispose();$reader.Dispose()}
$sample=Join-Path $dir 'sample.json';[IO.File]::WriteAllText($sample,'{"Good":1}')
$feed=[ClaudeGuard.GuardFiles]::new()
Wait-For {$feed.Poll($sample,$true).Json -eq '{"Good":1}'} 'initial background state read'
$other=Join-Path $dir 'other.json';[IO.File]::WriteAllText($other,'{"Other":true}')
$hold=[IO.File]::Open($sample,'Open','Read','None')
try{Wait-For {$feed.Poll($sample,$true).Error} 'missing controlled read error';Check ($feed.Poll($sample,$true).Json -eq '{"Good":1}') 'a failed read preserves the original successful observation';Wait-For {$feed.Poll($other,$true).Json} 'independent channel was starved'}finally{$hold.Dispose()}
Check $true 'another state file remains independently readable'
$inbox=Join-Path $dir 'command.json';$pending=Join-Path $dir 'command.pending.json'
[IO.File]::WriteAllText($pending,'{"Action":"check"}')
$hold=[IO.File]::Open($pending,'Open','Read','None')
$commands=[ClaudeGuard.GuardCommands]::new($dir)
try{
 $watch=[Diagnostics.Stopwatch]::StartNew();1..100|ForEach-Object {if($commands.Poll()){throw 'unverified command was delivered'}}
 Check ($watch.ElapsedMilliseconds -lt 1000) 'manual command sharing contention cannot block monitor polling'
 $hold.Dispose();$hold=$null
 Wait-For {$commands.Poll()} 'durable pending request was lost';$commands.Acknowledge()
 Wait-For {-not [IO.File]::Exists($pending)} 'could not acknowledge command'
 [IO.File]::WriteAllText($inbox,'{"Action":"lock"}')
 Wait-For {$commands.Poll() -match '"lock"'} 'could not claim next manual command'
 $commands.Acknowledge();Wait-For {-not [IO.File]::Exists($pending)} 'second acknowledgement failed'
 Check (-not $commands.Poll() -and -not [IO.File]::Exists($inbox)) 'pending recovery and acknowledgement deliver each manual command once'
}finally{if($hold){$hold.Dispose()};$commands.Dispose()}
$fixture=Join-Path $dir 'wfp'
$loop=New-Item -ItemType Directory -Path (Join-Path $fixture 'LoopbackGuard') -Force
$runtime=New-Item -ItemType Directory -Path (Join-Path $fixture 'runtime\EgressGuard') -Force
[IO.File]::Copy((Join-Path $PSScriptRoot 'LoopbackChecks.ps1'),(Join-Path $fixture 'LoopbackChecks.ps1'))
. (Join-Path $fixture 'LoopbackChecks.ps1')
$Config.RuntimeRoot=(Split-Path $runtime.FullName)
$targets=@(@{Label='Desktop fixture';Path='C:\fixture\desktop.exe'},@{Label='Claude Code fixture';Path='C:\fixture\code.exe'})
Write-Json (Join-Path $runtime.FullName 'targets.json') @{Targets=$targets}
$tsv=Join-Path $loop.FullName 'targets.tsv'
$rows=@(($targets[1].Path+[char]9+'12460,18791'),($targets[0].Path+[char]9+'12460'))
[IO.File]::WriteAllLines($tsv,[string[]]$rows)
$cs=Join-Path $fixture 'Fixture.cs'
[IO.File]::WriteAllText($cs,@'
using System;using System.IO;using System.Threading;
class Fixture {static int Main(){string mode=File.ReadAllText(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"mode"));
 if(mode=="slow"){Thread.Sleep(20000);return 0;}
 if(mode=="access"){Console.Error.WriteLine("WFP error=5");return 3;}
 if(mode=="different"){Console.Error.WriteLine("Installed filter differs from expected policy");return 3;}
 Console.WriteLine(new string('o',145000));Console.Error.WriteLine(new string('e',148000));Console.WriteLine("OK");return 0;}}
'@)
& (Join-Path $env:windir 'Microsoft.NET\Framework64\v4.0.30319\csc.exe') /nologo /target:exe ('/out:'+(Join-Path $loop.FullName 'LoopbackGuard.exe')) $cs
if($LASTEXITCODE){throw 'Cannot build private WFP fixture'}
$modeFile=Join-Path $loop.FullName 'mode'
function Set-ProbeStep($Step,$Resource,$TargetPid,$TargetName){[ClaudeGuard.GuardTrace]::Phase($Step,$Resource,[int]$TargetPid,$TargetName)}
foreach($mode in @('pipes','access','different','slow')){
 [IO.File]::WriteAllText($modeFile,$mode)
 $c=@(Get-LoopbackChecks);[ClaudeGuard.GuardTrace]::Finish()
 switch($mode){
  pipes {Check ($c[0].Status -eq 'pass') 'order of WFP manifest entries does not affect coverage';Check ($c[1].Status -eq 'pass') 'large stdout and stderr drain concurrently without a pipe deadlock'}
  access {Check ($c[1].Status -eq 'unknown') 'WFP access error requests a fresh verification'}
  different {Check ($c[1].Status -eq 'fail') 'observed altered WFP filter remains a hard failure'}
  slow {Check ($c[1].Status -eq 'unknown' -and $c[1].Detail -match 'PID (\d+).*12 seconds') 'a timed-out audit records the owned WFP PID and requests verification'
   $auditId=[int]$Matches[1];Check (@(StallEvents|Where-Object {$_.TargetPid -eq $auditId -and $_.Step -eq 'Wait for WFP filter audit'}).Count -gt 0) 'WFP wait is attributable before its helper is terminated'}
 }
}
[IO.File]::WriteAllText($modeFile,'pipes');[IO.File]::WriteAllLines($tsv,[string[]]@($rows[0]))
$c=@(Get-LoopbackChecks);[ClaudeGuard.GuardTrace]::Finish()
Check ($c[0].Status -eq 'fail') 'a verified missing protected WFP target still fails'
$merged=@((& (Join-Path $PSScriptRoot 'Read-Stalls.ps1') -StateDirectory $dir -Json -Last 100)|ConvertFrom-Json)
$matched=@($merged|Where-Object {$_.Step -eq 'Wait for controlled kernel mutex' -and $_.WaitChainOwners -and $_.Completed})
Check ($matched.Count -eq 1) 'read-only stall query joins wait ownership and completion in one record'
$script:stateFeed=[ClaudeGuard.GuardFiles]::new()
$script:lockRemovalUtc=[datetime]::UtcNow;$script:ownLock=$null
Check (-not (Get-ControlLock)) 'verified manual removal survives the asynchronous reader handoff'
$lockPath=Join-Path $dir 'lock.json';Write-Json $lockPath @{Reason='new independent fault';At=[datetime]::UtcNow.ToString('o')}
Wait-For {(Get-ControlLock).Reason -eq 'new independent fault'} 'a subsequent lock was not observed'
Check $true 'a newly created safety lock wins immediately on observation'
"Evidence directory $dir"

param(
 [Parameter(Mandatory=$true)][string]$StateDirectory,
 [Parameter(Mandatory=$true)][Threading.WaitHandle]$StopSignal
)
$ErrorActionPreference='Stop'
$path=Join-Path $StateDirectory 'resource-pressure.jsonl'
$utf8=[Text.UTF8Encoding]::new($false)
$clock=[Diagnostics.Stopwatch]::StartNew()
$previous=@{}
$lastProcessAt=$null
$counters=@{}
$systemCounters=[ordered]@{
 CpuPercent=@('Processor','% Processor Time','_Total')
 AvailableMiB=@('Memory','Available MBytes','')
 PagesInPerSec=@('Memory','Pages Input/sec','')
 DiskMsPerTransfer=@('PhysicalDisk','Avg. Disk sec/Transfer','_Total')
 DiskQueue=@('PhysicalDisk','Current Disk Queue Length','_Total')
}
function Write-PressureSample($sample){
 $file=[IO.FileInfo]::new($path)
 if($file.Exists -and $file.Length -ge 4194304){
  $previousLog=$path+'.previous'
  if([IO.File]::Exists($previousLog)){[IO.File]::Delete($previousLog)}
  [IO.File]::Move($path,$previousLog)
 }
 $line=ConvertTo-Json -InputObject $sample -Compress -Depth 5
 $stream=[IO.FileStream]::new($path,[IO.FileMode]::Append,[IO.FileAccess]::Write,([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
 try{$bytes=$utf8.GetBytes($line+[Environment]::NewLine);$stream.Write($bytes,0,$bytes.Length)}finally{$stream.Dispose()}
}
function Select-Leaders($entries,[string]$field){
 $entries | Where-Object {$null -ne $_.$field -and $_.$field -gt 0} | Sort-Object -Property $field -Descending | Select-Object -First 3 -Property Name,Pid,$field
}
try{
 while(-not $StopSignal.WaitOne(0)){
  $start=$clock.ElapsedMilliseconds
  $sample=[ordered]@{At=$null;PreviousAt=$lastProcessAt;MonitorPid=$PID;WindowSeconds=$null;ReadMs=$null;ProcessCount=$null}
  $errors=[Collections.Generic.List[string]]::new()
  foreach($key in $systemCounters.Keys){
   $sample[$key]=$null
   try{
    $newCounter=-not $counters.ContainsKey($key)
    if($newCounter){$k=$systemCounters[$key];$counters[$key]=[Diagnostics.PerformanceCounter]::new($k[0],$k[1],$k[2],$true)}
    $value=$counters[$key].NextValue()
    if(-not $newCounter -or $key -in @('AvailableMiB','DiskQueue')){
     if($key -eq 'DiskMsPerTransfer'){$value*=1000}
     if($value -ge 0){$sample[$key]=[math]::Round($value,2)}
    }
   }catch{$errors.Add($key+': '+$_.Exception.GetBaseException().Message);if($counters.ContainsKey($key)){$counters[$key].Dispose();$counters.Remove($key)}}
  }
  try{
   # One performance-data snapshot supplies all process counters. Start time disambiguates reused PIDs and instance names.
   $set=([Diagnostics.PerformanceCounterCategory]::new('Process')).ReadCategory()
   $captured=[datetime]::UtcNow.ToString('o')
   $ids=$set['ID Process'];$starts=$set['Elapsed Time'];$cpus=$set['% Processor Time'];$ios=$set['IO Data Bytes/sec'];$memory=$set['Private Bytes']
   $next=@{};$rows=[Collections.Generic.List[object]]::new()
   foreach($name in $ids.Keys){
    $id=[int]$ids[$name].Sample.RawValue
    if($id -le 0 -or $name -eq '_Total'){continue}
    $cpu=$cpus[$name].Sample
    $entry=@{Start=$starts[$name].Sample.RawValue;Ticks=$cpu.RawValue;Stamp=$cpu.TimeStamp100nSec;Io=$ios[$name].Sample.RawValue}
    $next[$id]=$entry
    $old=$previous[$id]
    $row=[pscustomobject]@{Name=($name -replace '#\d+$','');Pid=$id;CpuPercent=$null;IoMiBPerSec=$null;PrivateMiB=[math]::Round($memory[$name].Sample.RawValue/1MB,1)}
    if($old -and $old.Start -eq $entry.Start -and $entry.Stamp -gt $old.Stamp){
     $ticks=$entry.Stamp-$old.Stamp
     $sample.WindowSeconds=[math]::Round($ticks/10000000.0,3)
     if($entry.Ticks -ge $old.Ticks){$row.CpuPercent=[math]::Round(100.0*($entry.Ticks-$old.Ticks)/$ticks/[Environment]::ProcessorCount,2)}
     if($entry.Io -ge $old.Io){$row.IoMiBPerSec=[math]::Round(($entry.Io-$old.Io)*10000000.0/$ticks/1MB,2)}
    }
    $rows.Add($row)
   }
   $sample.ProcessCount=$rows.Count
   $sample.TopCpu=@(Select-Leaders $rows 'CpuPercent')
   $sample.TopIo=@(Select-Leaders $rows 'IoMiBPerSec')
   $sample.TopPrivateMemory=@(Select-Leaders $rows 'PrivateMiB')
   $previous=$next;$lastProcessAt=$captured;$sample.At=$captured
  }catch{$errors.Add('Process: '+$_.Exception.GetBaseException().Message)}
  if(-not $sample.At){$sample.At=[datetime]::UtcNow.ToString('o')}
  $sample.ReadMs=$clock.ElapsedMilliseconds-$start
  if($errors.Count){$sample['Errors']=$errors.ToArray()}
  try{Write-PressureSample $sample}catch [IO.IOException]{}catch [UnauthorizedAccessException]{}
  if($StopSignal.WaitOne(10000)){break}
 }
}finally{foreach($counter in $counters.Values){$counter.Dispose()}}
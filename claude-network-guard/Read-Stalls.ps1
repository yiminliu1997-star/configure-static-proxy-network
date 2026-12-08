param(
 [ValidateRange(1,8760)][int]$Hours=24,
 [ValidateRange(1,10000)][int]$Last=20,
 [switch]$Json,
 [string]$StateDirectory=(Join-Path $PSScriptRoot 'state'),
 [ValidateRange(0,86400)][double]$MinSeconds=0
)
$ErrorActionPreference='Stop'
$since=[DateTimeOffset]::UtcNow.AddHours(-$Hours)
$groups=@{}
foreach($file in @('stalls.jsonl.previous','stalls.jsonl')){
 $path=Join-Path $StateDirectory $file
 try{$stream=[IO.File]::Open($path,'Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))}
 catch [IO.FileNotFoundException]{continue}
 $reader=[IO.StreamReader]::new($stream,[Text.Encoding]::UTF8,$true)
 try{while($null -ne ($line=$reader.ReadLine())){
  try{$e=$line|ConvertFrom-Json -ErrorAction Stop;$at=if($e.At -is [datetime]){[DateTimeOffset]($e.At.ToUniversalTime())}else{[DateTimeOffset]::Parse([string]$e.At).ToUniversalTime()}}catch{continue}
  if($at -lt $since -or $e.Kind -ne 'slow-operation'){continue}
  $key="$($e.Pid)/$($e.RunId)/$($e.Operation)"
  if(-not $groups.ContainsKey($key)){
   $groups[$key]=[ordered]@{StartedUtc=$e.StartedUtc;LastSeenUtc=$at.UtcDateTime.ToString('o');Role=$e.Role;ProcessName=$e.ProcessName;Pid=$e.Pid;ThreadId=$e.ThreadId;Step=$e.Step;ParentStep=$e.ParentStep;Resource=$e.Resource;TargetPid=$e.TargetPid;TargetProcess=$e.TargetProcess;ElapsedMs=0L;Completed=$false;WaitChainStatus=$null;WaitChainOwners=@();FileUsers=@();RunId=$e.RunId}
  }
  $row=$groups[$key]
  $utc=$at.UtcDateTime.ToString('o');if($utc -gt $row.LastSeenUtc){$row.LastSeenUtc=$utc}
  $row.ElapsedMs=[Math]::Max([long]$e.ElapsedMs,[long]$row.ElapsedMs)
  if($e.Phase -eq 'completed'){$row.Completed=$true}
  if($e.WaitChainStatus){$row.WaitChainStatus=$e.WaitChainStatus}
  if($e.WaitChainOwners){$row.WaitChainOwners=@($e.WaitChainOwners)}
  if($e.FileUsers){$row.FileUsers=@($e.FileUsers)}
 }}finally{$reader.Dispose();$stream.Dispose()}
}
$result=@($groups.Values|Where-Object {$_.ElapsedMs -ge $MinSeconds*1000}|ForEach-Object {[pscustomobject]$_}|Sort-Object LastSeenUtc -Descending|Select-Object -First $Last)
# Match by measurement interval so a collector resuming after a long scheduling gap remains visible.
$windows=@(foreach($item in $result){
 if($item.ElapsedMs -ge 10000){
  $item | Add-Member -NotePropertyName ResourceSamples -NotePropertyValue ([Collections.Generic.List[object]]::new())
  [pscustomobject]@{From=[DateTimeOffset]$item.StartedUtc;Until=[DateTimeOffset]$item.LastSeenUtc;Row=$item}
 }
})
if($windows.Count){
 foreach($name in @('resource-pressure.jsonl.previous','resource-pressure.jsonl')){
  try{$file=[IO.File]::Open((Join-Path $StateDirectory $name),'Open','Read',([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))}catch [IO.FileNotFoundException]{continue}
  $reader=[IO.StreamReader]::new($file,[Text.Encoding]::UTF8,$true)
  try{while($null -ne ($line=$reader.ReadLine())){
   try{$sample=$line|ConvertFrom-Json -ErrorAction Stop;$end=[DateTimeOffset]$sample.At
    $begin=if($sample.PreviousAt){[DateTimeOffset]$sample.PreviousAt}else{$end}
   }catch{continue}
   foreach($w in $windows){if($begin -le $w.Until -and $end -ge $w.From){$w.Row.ResourceSamples.Add($sample)}}
  }}finally{$reader.Dispose();$file.Dispose()}
 }
}
if($Json){ConvertTo-Json -InputObject $result -Depth 6;return}
if(-not $result.Count){"最近 $Hours 小时的日志里没有卡顿记录。";return}
function Processes($entries){(@($entries|Where-Object {$_}|ForEach-Object {$processName=if($_.ProcessName){$_.ProcessName}else{$_.Name};"$processName (PID $($_.Pid))"}) -join ', ')}
foreach($item in $result){
 $state=if($item.Completed){'已结束'}else{'没有结束记录'}
 "{0} UTC  {1:N2} 秒  {2} / {3} PID {4}, TID {5}  [{6}]" -f ([DateTimeOffset]::Parse($item.LastSeenUtc).UtcDateTime.ToString('yyyy-MM-dd HH:mm:ss')),($item.ElapsedMs/1000),$item.Role,$item.ProcessName,$item.Pid,$item.ThreadId,$state
 '  步骤  '+$item.Step
 if($item.Resource){'  资源  '+$item.Resource}
 if($item.TargetPid){'  受检进程  '+$item.TargetProcess+' (PID '+$item.TargetPid+')'}
 if($item.WaitChainOwners){'  Windows 等待链进程  '+(Processes $item.WaitChainOwners)}
 if($item.FileUsers){'  同时打开文件的进程  '+(Processes $item.FileUsers)}
 if(-not $item.WaitChainOwners -and -not $item.FileUsers){'  Windows 等待链和文件占用记录中未识别到其他进程'}
 if($item.ResourceSamples.Count){
  $p=$item.ResourceSamples|Sort-Object DiskMsPerTransfer -Descending|Select-Object -First 1
  '  同期资源采样 {0} 次，磁盘平均延迟最高的采样结束于 {1:u} UTC' -f ([int]$item.ResourceSamples.Count),([DateTimeOffset]$p.At).UtcDateTime
  '  采样窗口 {0} 秒，磁盘 {1} ms，可用内存 {2} MiB，页读入 {3} 页/秒' -f $p.WindowSeconds,$p.DiskMsPerTransfer,$p.AvailableMiB,$p.PagesInPerSec
  '  同期 CPU 用量靠前  '+(Processes $p.TopCpu)
  '  同期读写用量靠前  '+(Processes $p.TopIo)
  '  同期专用内存靠前  '+(Processes $p.TopPrivateMemory)
 }
}

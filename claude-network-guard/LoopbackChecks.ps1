function Set-LoopbackAuditStep([string]$Step,[string]$Resource,[int]$TargetPid=0,[string]$TargetName=''){
 if(Get-Command Set-ProbeStep -CommandType Function -ErrorAction SilentlyContinue){Set-ProbeStep $Step $Resource $TargetPid $TargetName}
}
function Get-LoopbackChecks {
 $dir=Join-Path $PSScriptRoot 'LoopbackGuard'
 $tsv=Join-Path $dir 'targets.tsv'
 $manifest=Join-Path $Config.RuntimeRoot 'EgressGuard\targets.json'
 $coverage='unknown';$rules='unknown';$coverageDetail='';$detail=''
 try{
  Set-LoopbackAuditStep 'Read expected loopback coverage' $manifest
  $expected=@((Read-Json $manifest).Targets|Where-Object {$_.Label -notmatch 'Microsoft Edge|Google Chrome'}|ForEach-Object {
   $ports=if($_.Label -like 'Claude Code*' -and $_.Label -notlike '*Router*'){'12460,18791'}else{'12460'}
   $_.Path+[char]9+$ports
  }|Sort-Object)
  Set-LoopbackAuditStep 'Read WFP target list' $tsv
  $actual=@([IO.File]::ReadAllLines($tsv)|Sort-Object)
  if(-not $expected.Count){throw 'Empty expected loopback target list'}
  $diff=@(Compare-Object $expected $actual)
  $coverage=if($diff.Count -eq 0){'pass'}else{'fail'}
  $coverageDetail=if($diff){($diff|Select-Object -First 4|ForEach-Object {$_.SideIndicator+' '+$_.InputObject}) -join ' / '}else{'Verified protected executable paths and allowed TCP ports'}
 }catch{$coverageDetail=$_.Exception.GetBaseException().Message}
 try{
  $start=[Diagnostics.ProcessStartInfo]::new()
  $start.FileName=Join-Path $dir 'LoopbackGuard.exe';$start.Arguments='audit "'+$tsv+'"'
  $start.UseShellExecute=$false;$start.CreateNoWindow=$true;$start.RedirectStandardOutput=$true;$start.RedirectStandardError=$true
  Set-LoopbackAuditStep 'Start WFP filter audit' $start.FileName
  $p=[Diagnostics.Process]::Start($start)
  try{
   Set-LoopbackAuditStep 'Wait for WFP filter audit' $tsv $p.Id 'LoopbackGuard'
   $stdout=$p.StandardOutput.ReadToEndAsync();$stderr=$p.StandardError.ReadToEndAsync()
   if(-not $p.WaitForExit(12000)){try{$p.Kill()}catch{};throw "LoopbackGuard PID $($p.Id) did not finish within 12 seconds"}
   if(-not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($stdout,$stderr),1500)){throw "Output from LoopbackGuard PID $($p.Id) did not close"}
   $detail=($stdout.Result+$stderr.Result).Trim()
   if($p.ExitCode -eq 0 -and $detail -match '(?m)^OK\s*$'){$rules='pass'}
   elseif($detail -match 'Mismatch filter=|Installed filter differs|Unexpected filter count|WFP error=2150760451\b'){$rules='fail'}
   else{$detail="Unverified WFP audit (LoopbackGuard PID $($p.Id), exit $($p.ExitCode)) "+$detail}
   if($detail.Length -gt 2048){$detail=$detail.Substring(0,1024)+' ... '+$detail.Substring($detail.Length-1000)}
  }finally{$p.Dispose()}
 }catch{$detail=$_.Exception.GetBaseException().Message}
 [pscustomobject]@{Name='Loopback: protected path and allowed-port coverage';Status=$coverage;Detail=$coverageDetail}
 [pscustomobject]@{Name='Loopback: persistent WFP filters intact';Status=$rules;Detail=$detail}
}

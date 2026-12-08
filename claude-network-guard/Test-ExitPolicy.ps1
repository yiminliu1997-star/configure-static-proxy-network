$ErrorActionPreference='Stop'
. "$PSScriptRoot\ExitPolicy.ps1"
$tokens=$null;$errors=$null
$ast=[System.Management.Automation.Language.Parser]::ParseFile("$PSScriptRoot\Probe.ps1",[ref]$tokens,[ref]$errors)
if($errors){throw ($errors | Out-String)}
$add=$ast.Find({param($n)$n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-Check'},$true)
. ([scriptblock]::Create($add.Extent.Text))
$addNetwork=$ast.Find({param($n)$n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Add-NetworkResult'},$true)
. ([scriptblock]::Create($addNetwork.Extent.Text))
$RunId='isolated-test'
function Set-Lock($Reason){$script:networkLocks+=@($Reason)}
$StateRoot=Join-Path $env:TEMP ([guid]::NewGuid().ToString())
$null=New-Item -ItemType Directory -Path $StateRoot
try{
$null=New-Item -ItemType File -Path (Join-Path $StateRoot 'armed')
$source=[IO.File]::ReadAllText("$PSScriptRoot\Probe.ps1")
$start=$source.IndexOf(' try{$r=Fetch')
$end=$source.IndexOf(' foreach($entry', $start)
$exitChecks=[scriptblock]::Create($source.Substring($start,$end-$start))
$desired=[pscustomobject]@{exitCheck=@{url='https://example.invalid/ip'};exitIp='192.0.2.1';localProxy='http://127.0.0.1:12460'}
$Quarantined=$false
function Fetch($Url,$Proxy){
 if($script:scenario -eq 'timeout'){throw [TimeoutException]::new('Synthetic timeout')}
 if($script:scenario -eq 'http-error'){throw [Net.WebException]::new('Synthetic HTTP error')}
 $ip=switch($script:scenario){'mismatch'{'192.0.2.2'} 'missing'{$null} default{'192.0.2.1'}}
 $port=if($script:scenario -eq 'peer'){9999}else{12460}
 return [pscustomobject]@{ip=$ip;proxy=[pscustomobject]@{ip=$ip};exitIP=$ip;proxyPeer=[pscustomobject]@{port=$port}}
}
foreach($script:scenario in @('normal','timeout','http-error','missing','mismatch','peer','firewall')){
 $script:networkLocks=@()
 $checks=[Collections.Generic.List[object]]::new()
 . $exitChecks
 if($script:scenario -eq 'firewall'){Add-Check 'Firewall:disabled' $false}
 $summary=Get-HealthSummary $checks
 $mustLock=$script:scenario -in @('mismatch','peer','firewall')
 if((-not $summary.Healthy) -ne $mustLock){throw "Wrong lock decision: $script:scenario"}
 if(([bool]$script:networkLocks.Count) -ne ($script:scenario -in @('mismatch','peer'))){throw "Wrong immediate lock decision: $script:scenario"}
 if($script:scenario -in @('timeout','http-error','missing') -and $summary.Warnings.Count -ne 2){throw 'Both exit paths must show warnings'}
 Write-Output "PASS $script:scenario"
}
}finally{
 Remove-Item -LiteralPath (Join-Path $StateRoot 'armed') -Force
 Remove-Item -LiteralPath $StateRoot
}

foreach($case in @('stale-only','stale-router','stale-registry','absent-upstream-worker','fresh-upstream-failure','confirmed-proxy-fault')){
 $list=[Collections.Generic.List[object]]::new()
 foreach($name in @('WinINet:fixed proxy','WinINet:bypass','WinINet:no PAC','WinINet:connection flags','Listener:TCP12460','Listener:TCP18791','Task:StaticProxy-SystemProxyGuard','Task:noninteractive StaticProxy-SystemProxyGuard')){
  $status=if(($case -eq 'stale-router' -and $name -eq 'Listener:TCP18791') -or ($case -eq 'stale-registry' -and $name -eq 'WinINet:fixed proxy') -or ($case -eq 'absent-upstream-worker' -and $name -like 'Task:noninteractive*')){'unknown'}elseif($case -eq 'confirmed-proxy-fault' -and $name -eq 'Listener:TCP12460'){'fail'}else{'pass'}
  $list.Add([pscustomobject]@{Name=$name;Status=$status;Detail='fixture'})
 }
 $item=[pscustomobject]@{Name='ProxyGuard:fresh healthy heartbeat';Status=$(if($case -eq 'fresh-upstream-failure'){'fail'}else{'unknown'});Detail='257.7 seconds'}
 $list.Add($item);Resolve-ProxyHeartbeat $list $false;$summary=Get-HealthSummary $list
 if(($case -eq 'stale-only') -ne ($item.Status -eq 'warning' -and $summary.Healthy)){throw "Incorrect upstream heartbeat decision for $case"}
 if($case -in @('confirmed-proxy-fault','fresh-upstream-failure') -and ($summary.Healthy -or $summary.Inconclusive)){throw 'Confirmed fault was not enforced'}
 "PASS proxy heartbeat $case"
}

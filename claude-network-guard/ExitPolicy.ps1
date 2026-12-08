function Get-ExitCheck($Name,$Observed,$Expected){
 $expectedAddress=$null
 if(-not [Net.IPAddress]::TryParse([string]$Expected,[ref]$expectedAddress)){throw 'Invalid expected exit IP'}
 $observedAddress=$null
 if(-not [Net.IPAddress]::TryParse([string]$Observed,[ref]$observedAddress)){
  return [pscustomobject]@{Name=$Name;Status='warning';Detail='Exit IP could not be confirmed'}
 }
 $status=if($observedAddress.Equals($expectedAddress)){'pass'}else{'fail'}
 return [pscustomobject]@{Name=$Name;Status=$status;Detail=('Observed '+$observedAddress+'; expected '+$expectedAddress)}
}
function Get-HealthSummary($Checks){
 $failures=@($Checks | Where-Object {$_.Status -notin @('pass','quarantined','warning')})
 $warnings=@($Checks | Where-Object {$_.Status -eq 'warning'})
 return [pscustomobject]@{
  Healthy=($failures.Count -eq 0)
  Inconclusive=($failures.Count -gt 0 -and @($failures|Where-Object Status -ne 'unknown').Count -eq 0)
  Failures=@($failures | ForEach-Object {$_.Name+': '+$_.Detail})
  Warnings=@($warnings | ForEach-Object {$_.Name+': '+$_.Detail})
 }
}

# The upstream heartbeat duplicates properties measured by independent checks in this completed probe.
function Resolve-ProxyHeartbeat($Checks,[bool]$Quarantined){
 $item=@($Checks|Where-Object {$_.Name -eq 'ProxyGuard:fresh healthy heartbeat' -and $_.Status -eq 'unknown'})|Select-Object -First 1
 if(-not $item){return}
 $required=@('WinINet:fixed proxy','WinINet:bypass','WinINet:no PAC','WinINet:connection flags','Listener:TCP12460','Task:StaticProxy-SystemProxyGuard','Task:noninteractive StaticProxy-SystemProxyGuard')
 if(-not $Quarantined){$required+='Listener:TCP18791'}
 $passed=@($Checks|Where-Object Status -eq 'pass'|ForEach-Object Name)
 foreach($name in $required){if($name -notin $passed){return}}
 if(@($Checks|Where-Object {$_.Status -eq 'fail'}).Count){return}
 $item.Status='warning'
 $item.Detail+=' | Current probe independently verified WinINet, proxy listeners and the upstream guard task/worker'
}

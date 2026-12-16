# Step 1: enable the APIs, then create the IAP firewall rule and the jump VM.
# Anything that already exists is left as it is. DRY_RUN=1 prints the changes instead.
#
#   .\windows\1-New-JumpVm.ps1

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
. (Join-Path $PSScriptRoot 'PscTunnel.Firewall.ps1')
Assert-Settings PROJECT, NETWORK_PROJECT, REGION, ZONE, NETWORK, SUBNET
Show-Account | Out-Null
if ($S['DRY_RUN'] -eq '1') { Write-Step 'DRY_RUN=1: changes are printed, not made' }

# What already exists, read side by side.
$reads = @{
  Apis  = Start-GcloudRead services list --enabled --project $S['PROJECT'] '--format=value(config.name)'
  Rule  = Start-GcloudRead compute firewall-rules describe $S['FW_RULE'] --project $S['NETWORK_PROJECT'] '--format=value(name)'
  # Rules and policies already on the network, in case one lets IAP in without this script's rule.
  Eff   = Start-GcloudRead compute networks get-effective-firewalls $S['NETWORK'] --project $S['NETWORK_PROJECT'] --format=json
  Order = Start-GcloudRead compute networks describe $S['NETWORK'] --project $S['NETWORK_PROJECT'] '--format=value(networkFirewallPolicyEnforcementOrder)'
  Vm    = Start-GcloudRead compute instances describe $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] '--format=value(name)'
  Eps   = Start-GcloudRead compute forwarding-rules list --project $S['NETWORK_PROJECT'] --regions $S['REGION'] `
    '--filter=target~serviceAttachments' --format=json
}
$enabled = @(Receive-GcloudRead $reads.Apis | Where-Object { $_ })
$ruleExists = [bool](Receive-GcloudRead $reads.Rule)
$eff = Receive-GcloudJson $reads.Eff
$order = "$(Receive-GcloudRead $reads.Order)".Trim()
if (-not $order) { $order = 'AFTER_CLASSIC_FIREWALL' }
$vmExists = [bool](Receive-GcloudRead $reads.Vm)
$eps = @(Receive-GcloudJson $reads.Eps) | Where-Object { $_ }
$networkUrl = "projects/$($S['NETWORK_PROJECT'])/global/networks/$($S['NETWORK'])"

Write-Step "APIs in $($S['PROJECT'])"
$apis = 'compute.googleapis.com', 'iap.googleapis.com', 'oslogin.googleapis.com'
$missing = @($apis | Where-Object { $enabled -notcontains $_ })
if ($enabled.Count -eq 0) {
  Write-Caution "Couldn't list the enabled APIs (needs serviceusage.services.list); enabling all three"
  $missing = $apis
}
if ($missing.Count -eq 0) { Write-Ok 'Compute Engine, IAP and OS Login are enabled' }
else { Invoke-GcloudChange services enable @missing --project $S['PROJECT'] }

$fw = "$($S['NETWORK_PROJECT'])/$($S['FW_RULE'])"
Write-Step "Firewall rule $fw on $($S['NETWORK']): tcp:22,tcp:3389 from $IapRange to tag $($S['TAG'])"
$makeRule = $true
if ($ruleExists) {
  Write-Ok 'Already exists; left as it is'; $makeRule = $false
} elseif (-not $eff) {
  Write-Caution "Couldn't read the rules already on $($S['NETWORK']) (needs compute.networks.getEffectiveFirewalls); creating this one"
} else {
  $ssh = Resolve-Traffic $eff @{ Direction = 'INGRESS'; Peer = $IapRange; Port = 22 } @($S['TAG']) $networkUrl $order
  if ($ssh.Result -eq 'allow') {
    Write-Ok "Not needed: IAP can already reach tcp:22 on VMs tagged $($S['TAG']) ($($ssh.Rule))"
    $makeRule = $false
    $rdp = Resolve-Traffic $eff @{ Direction = 'INGRESS'; Peer = $IapRange; Port = 3389 } @($S['TAG']) $networkUrl $order
    if ($rdp.Result -ne 'allow') { Write-Caution "tcp:3389 (RDP, optional) isn't allowed: $($rdp.Result) ($($rdp.Rule))" }
  } elseif ($ssh.Rule -notlike 'implied*') {
    Write-Caution "Without this rule, tcp:22 from IAP is $($ssh.Result) ($($ssh.Rule)); 2-Test-Firewall.ps1 shows whether the new rule is enough"
  }
}
if ($makeRule) {
  Invoke-GcloudChange compute firewall-rules create $S['FW_RULE'] --project $S['NETWORK_PROJECT'] `
    --network $S['NETWORK'] --direction INGRESS --action ALLOW --rules 'tcp:22,tcp:3389' `
    --source-ranges $IapRange --target-tags $S['TAG'] --description 'IAP TCP forwarding to the PSC jump VM'
}

$subnetUri = "projects/$($S['NETWORK_PROJECT'])/regions/$($S['REGION'])/subnetworks/$($S['SUBNET'])"
Write-Step "VM $($S['VM_NAME']) in $($S['ZONE']) on $subnetUri (no external IP, no service account)"
if ($vmExists) {
  Write-Ok 'Already exists; left as it is'
} else {
  # enable-guest-attributes publishes the VM's SSH host keys, so the other scripts can check them.
  $create = @('compute', 'instances', 'create', $S['VM_NAME'], '--project', $S['PROJECT'], '--zone', $S['ZONE'],
    '--machine-type', $S['MACHINE_TYPE'], '--subnet', $subnetUri, '--no-address',
    '--image-family', $S['IMAGE_FAMILY'], '--image-project', $S['IMAGE_PROJECT'],
    '--no-service-account', '--no-scopes',
    '--shielded-secure-boot', '--shielded-vtpm', '--shielded-integrity-monitoring',
    '--metadata', 'enable-oslogin=TRUE,enable-guest-attributes=TRUE',
    '--tags', $S['TAG'], '--labels', $S['LABELS'])
  if ($S['KMS_KEY']) { $create += @('--boot-disk-kms-key', $S['KMS_KEY']) }
  Invoke-GcloudChange @create
}

Write-Step "PSC endpoints to Databricks service attachments in $($S['NETWORK_PROJECT']), $($S['REGION'])"
if (-not $eps) { Write-Caution 'None listed, or no permission to list them (compute.forwardingRules.list)' }
else {
  $rows = @(, @('NAME', 'IP_ADDRESS', 'NETWORK', 'PSC_CONNECTION_STATUS'))
  $rows += @($eps | ForEach-Object { , @("$($_.name)", "$($_.IPAddress)", ($_.network -replace '^.*/', ''), "$(Get-Prop $_ 'pscConnectionStatus')") })
  $widths = 0..2 | ForEach-Object { $i = $_; ($rows | ForEach-Object { $_[$i].Length } | Measure-Object -Maximum).Maximum }
  foreach ($r in $rows) { '  {0}  {1}  {2}  {3}' -f $r[0].PadRight($widths[0]), $r[1].PadRight($widths[1]), $r[2].PadRight($widths[2]), $r[3] }
  # Whether the firewalls let the VM send tcp:443 to the endpoints on its network.
  if ($eff) {
    foreach ($ep in @($eps | Where-Object { ($_.network -replace '^.*/', '') -eq $S['NETWORK'] -and $_.IPAddress })) {
      $v = Resolve-Traffic $eff @{ Direction = 'EGRESS'; Peer = "$($ep.IPAddress)/32"; Port = 443 } @($S['TAG']) $networkUrl $order
      $what = "tcp:443 from the VM to $($ep.IPAddress)"
      if ($v.Result -eq 'allow') { Write-Ok "$what`: allowed by $($v.Rule)" }
      else { Write-Caution "$what`: $($v.Result) ($($v.Rule)); the VM can't reach the workspace through this endpoint" }
    }
  }
}

Write-Step 'Done. Next: .\windows\2-Test-Firewall.ps1 (a new VM takes about a minute to start sshd)'

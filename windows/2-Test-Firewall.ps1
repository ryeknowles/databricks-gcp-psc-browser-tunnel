# Step 2: check that the firewalls let IAP reach the jump VM and the VM reach the inbound
# PSC endpoint. Reads the rules that apply to the VM's network interface: hierarchical
# firewall policies, VPC firewall rules and network firewall policies. Changes nothing.
#
#   .\windows\2-Test-Firewall.ps1
#
# Needs compute.instances.getEffectiveFirewalls on the VM (roles/compute.instanceAdmin.v1
# has it) and compute.forwardingRules.list on the network project for the endpoint IPs.

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
. (Join-Path $PSScriptRoot 'PscTunnel.Firewall.ps1')
Assert-Settings PROJECT, NETWORK_PROJECT, REGION, ZONE, NETWORK
Show-Account | Out-Null
$failed = 0

# The four reads don't depend on each other, so they run side by side.
$reads = @{
  Vm     = Start-GcloudRead compute instances describe $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] --format=json
  Order  = Start-GcloudRead compute networks describe $S['NETWORK'] --project $S['NETWORK_PROJECT'] '--format=value(networkFirewallPolicyEnforcementOrder)'
  Eff    = Start-GcloudRead compute instances network-interfaces get-effective-firewalls $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] --format=json
  Eps    = Start-GcloudRead compute forwarding-rules list --project $S['NETWORK_PROJECT'] --regions $S['REGION'] '--filter=target~serviceAttachments' --format=json
}
$vm = Receive-GcloudJson $reads.Vm
$order = Receive-GcloudRead $reads.Order
$eff = Receive-GcloudJson $reads.Eff
$effError = $script:GcloudError
$epList = Receive-GcloudJson $reads.Eps

Write-Step "VM $($S['VM_NAME']) in $($S['PROJECT']), $($S['ZONE'])"
if (-not $vm) { throw "VM $($S['VM_NAME']) not found; run .\windows\1-New-JumpVm.ps1 first" }
$nic = @($vm.networkInterfaces)[0]
$tags = @(Get-Prop (Get-Prop $vm 'tags') 'items') | Where-Object { $_ }
if ($vm.status -eq 'RUNNING') { Write-Ok 'Running' } else { Write-Bad "Status is $($vm.status), not RUNNING"; $failed++ }
if (-not (Get-Prop $nic 'accessConfigs')) { Write-Ok 'No external IP' } else { Write-Caution 'The VM has an external IP' }
if ($tags -contains $S['TAG']) { Write-Ok "Network tag $($S['TAG'])" } else { Write-Bad "The VM lacks the network tag $($S['TAG']) that the IAP rule targets"; $failed++ }
$meta = @{}; foreach ($i in @(Get-Prop (Get-Prop $vm 'metadata') 'items')) { if ($i) { $meta[$i.key] = $i.value } }
if ($meta['enable-oslogin'] -eq 'TRUE') { Write-Ok 'OS Login on' } else { Write-Caution 'enable-oslogin isn''t TRUE in the VM metadata (it may be set on the project)' }
$networkUrl = $nic.network
$order = "$order".Trim()
if (-not $order) { $order = 'AFTER_CLASSIC_FIREWALL' }

Write-Step 'Rules and policies that apply to the VM''s network interface'
if (-not $eff) { throw "Couldn't read the effective firewalls (needs compute.instances.getEffectiveFirewalls): $effError" }
$policies = @(Get-Prop $eff 'firewallPolicys') | Where-Object { $_ }
"  VPC firewall rules: $(@(Get-Prop $eff 'firewalls' | Where-Object { $_ }).Count)"
"  Firewall policies: $(if ($policies) { ($policies | ForEach-Object { Get-PolicyLabel $_ }) -join '; ' } else { 'none' })"
"  Network policy enforcement order: $order"

function Show-Verdict([string]$What, $Traffic, [bool]$Required) {
  $v = Resolve-Traffic $eff $Traffic $tags $networkUrl $order
  if ($v.Result -eq 'allow') { Write-Ok "$What`: allowed by $($v.Rule)" }
  elseif (-not $Required) { Write-Caution "$What`: $($v.Result) ($($v.Rule))" }
  else { Write-Bad "$What`: $($v.Result) ($($v.Rule))"; $script:failed++ }
  foreach ($t in $v.Trail) { "          $t" }
}

Write-Step "Ingress from IAP ($IapRange)"
Show-Verdict 'tcp:22 (SSH, for the tunnel)' @{ Direction = 'INGRESS'; Peer = $IapRange; Port = 22 } $true
Show-Verdict 'tcp:3389 (RDP, optional)' @{ Direction = 'INGRESS'; Peer = $IapRange; Port = 3389 } $false

Write-Step "Egress to the PSC endpoints to Databricks on $($S['NETWORK'])"
$eps = @($epList) |
  Where-Object { $_ -and ($_.network -replace '^.*/', '') -eq $S['NETWORK'] }
if (-not $eps) { Write-Caution "No PSC endpoints to service attachments found on $($S['NETWORK']) in $($S['REGION']) (or no permission to list them)" }
foreach ($ep in $eps) {
  $status = Get-Prop $ep 'pscConnectionStatus'
  if ($status -eq 'ACCEPTED') { Write-Ok "$($ep.name) $($ep.IPAddress) is ACCEPTED" }
  else { Write-Caution "$($ep.name) $($ep.IPAddress) is $status, not ACCEPTED" }
  Show-Verdict "tcp:443 to $($ep.IPAddress)" @{ Direction = 'EGRESS'; Peer = "$($ep.IPAddress)/32"; Port = 443 } $true
}

Write-Host ''
if ($failed) { Write-Bad "$failed check(s) failed"; exit 1 }
Write-Step 'Firewalls allow the tunnel. Next: .\windows\3-Test-Iam.ps1'

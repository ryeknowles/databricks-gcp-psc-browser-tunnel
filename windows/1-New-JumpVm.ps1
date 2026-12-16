# Step 1: enable the APIs, then create the IAP firewall rule and the jump VM.
# Anything that already exists is left as it is. DRY_RUN=1 prints the changes instead.
#
#   .\windows\1-New-JumpVm.ps1

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
Assert-Settings PROJECT, NETWORK_PROJECT, REGION, ZONE, NETWORK, SUBNET
Show-Account | Out-Null
if ($S['DRY_RUN'] -eq '1') { Write-Step 'DRY_RUN=1: changes are printed, not made' }

# What already exists, read side by side.
$reads = @{
  Apis = Start-GcloudRead services list --enabled --project $S['PROJECT'] '--format=value(config.name)'
  Rule = Start-GcloudRead compute firewall-rules describe $S['FW_RULE'] --project $S['NETWORK_PROJECT'] '--format=value(name)'
  Vm   = Start-GcloudRead compute instances describe $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] '--format=value(name)'
  Eps  = Start-GcloudRead compute forwarding-rules list --project $S['NETWORK_PROJECT'] --regions $S['REGION'] `
    '--filter=target~serviceAttachments' '--format=table(name,IPAddress,network.basename(),pscConnectionStatus)'
}
$enabled = @(Receive-GcloudRead $reads.Apis | Where-Object { $_ })
$ruleExists = [bool](Receive-GcloudRead $reads.Rule)
$vmExists = [bool](Receive-GcloudRead $reads.Vm)
$eps = Receive-GcloudRead $reads.Eps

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
if ($ruleExists) {
  Write-Ok 'Already exists; left as it is'
} else {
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
if ($eps) { $eps | ForEach-Object { "  $_" } } else { Write-Caution "None listed, or no permission to list them (compute.forwardingRules.list)" }

Write-Step 'Done. Next: .\windows\2-Test-Firewall.ps1 (a new VM takes about a minute to start sshd)'

# Step 7: delete the jump VM, then the firewall rule unless another VM in the project
# still carries its network tag. gcloud asks before each delete unless you pass -Yes.
#
#   .\windows\7-Remove-JumpVm.ps1
#   .\windows\7-Remove-JumpVm.ps1 -Yes -RemoveKey   # no prompts; also take the key off OS Login

param([switch]$Yes, [switch]$RemoveKey)

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
Assert-Settings PROJECT, NETWORK_PROJECT, ZONE
Show-Account | Out-Null
$quiet = @(); if ($Yes) { $quiet = @('--quiet') }

Write-Step "VM $($S['VM_NAME']) in $($S['PROJECT']), $($S['ZONE'])"
if (Get-Gcloud compute instances describe $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] '--format=value(name)') {
  Invoke-GcloudChange compute instances delete $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] @quiet
} else { Write-Ok 'Not found; nothing to delete' }

Write-Step "Firewall rule $($S['FW_RULE']) in $($S['NETWORK_PROJECT'])"
$others = @()
foreach ($p in @($S['PROJECT'], $S['NETWORK_PROJECT']) | Select-Object -Unique) {
  $others += @(Get-Gcloud compute instances list --project $p "--filter=tags.items=$($S['TAG']) AND name!=$($S['VM_NAME'])" '--format=value(name)') | Where-Object { $_ }
}
if (-not (Get-Gcloud compute firewall-rules describe $S['FW_RULE'] --project $S['NETWORK_PROJECT'] '--format=value(name)')) {
  Write-Ok 'Not found; nothing to delete'
} elseif ($others) {
  Write-Caution "Kept: these VMs also carry the tag $($S['TAG']): $($others -join ', ')"
} else {
  Invoke-GcloudChange compute firewall-rules delete $S['FW_RULE'] --project $S['NETWORK_PROJECT'] @quiet
}

$kh = Join-Path $HOME ".psc-browser-tunnel\known_hosts-$($S['VM_NAME'])"
if (Test-Path -LiteralPath $kh) {
  if ($S['DRY_RUN'] -eq '1') { Write-Host "+ Remove-Item $kh" -ForegroundColor DarkGray }
  else { Remove-Item -LiteralPath $kh; Write-Ok "Removed the VM's host keys ($kh)" }
}

if ($RemoveKey -and (Test-Path -LiteralPath "$($S['SSH_KEY']).pub")) {
  Invoke-GcloudChange compute os-login ssh-keys remove "--key-file=$($S['SSH_KEY']).pub" --project $S['PROJECT']
  # The next run adds the key again instead of trusting the record of an earlier add.
  if ($S['DRY_RUN'] -ne '1') { Remove-Item -LiteralPath (Join-Path (Get-StateDir) 'oslogin.json') -Force -ErrorAction SilentlyContinue }
} elseif ($S['OS_LOGIN_KEY_TTL']) {
  Write-Ok "The OS Login key expires on its own (OS_LOGIN_KEY_TTL=$($S['OS_LOGIN_KEY_TTL'])); -RemoveKey takes it off now"
}
Write-Step "Done. The Chrome profile in $($S['CHROME_PROFILE_DIR']) is kept; delete the folder if you don't need it"

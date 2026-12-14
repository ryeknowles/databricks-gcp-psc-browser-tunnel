# Step 3: check that your account has the permissions each script needs. Asks Google
# Cloud with testIamPermissions, so roles granted through groups, folders or the
# organization count too. Changes nothing, and doesn't need the VM to exist.
#
#   .\windows\3-Test-Iam.ps1
#
# A role granted only on the VM itself (for example roles/iap.tunnelResourceAccessor on
# one instance) doesn't show up in a project-level test; such a check shows MISSING
# although the tunnel would work.

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
Assert-Settings PROJECT, NETWORK_PROJECT, REGION, SUBNET
$account = Show-Account
$token = Get-Gcloud auth print-access-token
if (-not $token) { throw 'gcloud auth print-access-token failed; run: gcloud auth login' }
$headers = @{ Authorization = "Bearer $("$token".Trim())" }

function Test-Permissions([string]$Url, [string[]]$Permissions) {
  $body = @{ permissions = $Permissions } | ConvertTo-Json
  # Google rate-limits these calls now and then (429), for up to about a minute; wait and retry.
  $waits = @(5, 10, 20, 30)
  for ($attempt = 0; $attempt -le $waits.Count; $attempt++) {
    try {
      $r = Invoke-RestMethod -Method Post -Uri $Url -Headers $headers -ContentType 'application/json' -Body $body
      return @($r.permissions)
    } catch {
      $code = 0
      if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
      if ($code -eq 429 -and $attempt -lt $waits.Count) {
        Write-Host "  (rate-limited by Google; retrying in $($waits[$attempt]) seconds)" -ForegroundColor DarkGray
        Start-Sleep -Seconds $waits[$attempt]; continue
      }
      $detail = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
      Write-Caution "testIamPermissions on $Url failed: $detail"
      return $null
    }
  }
}

# Permission, the role that grants it, what needs it. Any one permission of a group is enough.
$vmProject = @(
  @{ P = 'compute.instances.create'; Role = 'roles/compute.instanceAdmin.v1'; For = '1-New-JumpVm' }
  @{ P = 'compute.disks.create'; Role = 'roles/compute.instanceAdmin.v1'; For = '1-New-JumpVm' }
  @{ P = 'compute.instances.setMetadata'; Role = 'roles/compute.instanceAdmin.v1'; For = '1-New-JumpVm' }
  @{ P = 'compute.instances.setTags'; Role = 'roles/compute.instanceAdmin.v1'; For = '1-New-JumpVm' }
  @{ P = 'compute.instances.setLabels'; Role = 'roles/compute.instanceAdmin.v1'; For = '1-New-JumpVm' }
  @{ P = 'compute.instances.delete'; Role = 'roles/compute.instanceAdmin.v1'; For = '7-Remove-JumpVm' }
  @{ P = 'serviceusage.services.list'; Role = 'roles/serviceusage.serviceUsageViewer'; For = '1-New-JumpVm (which APIs are on)' }
  @{ P = 'serviceusage.services.enable'; Role = 'roles/serviceusage.serviceUsageAdmin'; For = '1-New-JumpVm, only while an API is off'; Optional = $true }
  @{ P = 'compute.instances.get'; Role = 'roles/compute.viewer'; For = '2-Test-Firewall, 4 to 6' }
  @{ P = 'compute.instances.getEffectiveFirewalls'; Role = 'roles/compute.instanceAdmin.v1'; For = '2-Test-Firewall' }
  @{ P = 'compute.instances.getGuestAttributes'; Role = 'roles/compute.instanceAdmin.v1'; For = '4 to 6 (strict host key check)'; Optional = $true }
  @{ P = 'iap.tunnelInstances.accessViaIAP'; Role = 'roles/iap.tunnelResourceAccessor'; For = '4-Test-Workspace, 5-Start-Tunnel, 6' }
  @{ P = 'compute.instances.osLogin|compute.instances.osAdminLogin'; Role = 'roles/compute.osLogin or roles/compute.osAdminLogin'; For = '4-Test-Workspace, 5-Start-Tunnel, 6' }
)
$networkProject = @(
  @{ P = 'compute.firewalls.get'; Role = 'roles/compute.securityAdmin'; For = '1-New-JumpVm (does the rule exist)' }
  @{ P = 'compute.firewalls.create'; Role = 'roles/compute.securityAdmin'; For = '1-New-JumpVm' }
  @{ P = 'compute.networks.updatePolicy'; Role = 'roles/compute.securityAdmin'; For = '1-New-JumpVm (firewall rule)' }
  @{ P = 'compute.firewalls.delete'; Role = 'roles/compute.securityAdmin'; For = '7-Remove-JumpVm' }
  @{ P = 'compute.networks.get'; Role = 'roles/compute.networkViewer'; For = '2-Test-Firewall' }
  @{ P = 'compute.forwardingRules.list'; Role = 'roles/compute.networkViewer'; For = '0, 1, 2 (PSC endpoints)' }
  @{ P = 'compute.subnetworks.list'; Role = 'roles/compute.networkViewer'; For = '0-Find-Settings'; Optional = $true }
  @{ P = 'dns.managedZones.list'; Role = 'roles/dns.reader'; For = '0-Find-Settings'; Optional = $true }
  @{ P = 'dns.resourceRecordSets.list'; Role = 'roles/dns.reader'; For = '0-Find-Settings'; Optional = $true }
)

function Show-Group([string]$Title, [string]$Url, $Rows) {
  Write-Step $Title
  $all = @($Rows | ForEach-Object { $_.P -split '\|' })
  $granted = Test-Permissions $Url $all
  if ($null -eq $granted) { $script:failed++; return }
  foreach ($row in $Rows) {
    $alts = $row.P -split '\|'
    $have = @($alts | Where-Object { $granted -contains $_ })
    $line = '{0,-58} {1}' -f ($alts -join ' or '), $row.For
    if ($have) { Write-Ok "$line" }
    elseif ($row.Optional) { Write-Caution "$line  -> $($row.Role)" }
    else { Write-Bad "$line  -> $($row.Role)"; $script:failed++ }
  }
}

$failed = 0
$crm = 'https://cloudresourcemanager.googleapis.com/v1'
Show-Group "VM project $($S['PROJECT'])" "$crm/projects/$($S['PROJECT']):testIamPermissions" $vmProject
Show-Group "Network project $($S['NETWORK_PROJECT'])" "$crm/projects/$($S['NETWORK_PROJECT']):testIamPermissions" $networkProject

# compute.subnetworks.use can be granted on the subnet alone (Shared VPC), so ask the subnet.
$subnetUrl = "https://compute.googleapis.com/compute/v1/projects/$($S['NETWORK_PROJECT'])/regions/$($S['REGION'])/subnetworks/$($S['SUBNET'])/testIamPermissions"
Show-Group "Subnet $($S['SUBNET'])" $subnetUrl @(
  @{ P = 'compute.subnetworks.use'; Role = 'roles/compute.networkUser'; For = '1-New-JumpVm' }
)

# Users from outside the VM project's organization need roles/compute.osLoginExternalUser there.
Write-Step 'OS Login for users from another organization'
$org = (@(Get-Gcloud projects get-ancestors $S['PROJECT'] '--format=value(id,type)') | Where-Object { $_ -match "`torganization$" }) -replace "`t.*", ''
$domain = if ($org) { Get-Gcloud organizations describe $org '--format=value(displayName)' }
$userDomain = ($account -split '@')[-1]
if (-not $org) { Write-Caution 'No organization above the VM project; skipped' }
elseif (-not $domain) { Write-Caution "Couldn't read organization $org; if your account isn't in it, you need roles/compute.osLoginExternalUser there" }
elseif ($userDomain -eq $domain) { Write-Ok "$account is in the organization's domain $domain; not needed" }
else {
  Show-Group "Organization $org ($domain)" "$crm/organizations/$($org):testIamPermissions" @(
    # Optional: an account in one of the organization's secondary domains isn't external.
    @{ P = 'compute.oslogin.updateExternalUser'; Role = 'roles/compute.osLoginExternalUser, unless your domain belongs to this organization'; For = 'OS Login from another organization'; Optional = $true }
  )
}

Write-Host ''
if ($failed) { Write-Bad "$failed check(s) failed; grant the roles shown, or skip the scripts that need them"; exit 1 }
Write-Step 'Permissions are in place. Next: .\windows\4-Test-Workspace.ps1'

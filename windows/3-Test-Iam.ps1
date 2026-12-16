# Step 3: check that your account has the permissions the scripts need, and when it
# doesn't, print the grants that fix it with only the roles that are missing. Asks Google
# Cloud with testIamPermissions, so roles granted through groups, folders or the
# organization count too. Changes nothing, and doesn't need the VM to exist.
#
#   .\windows\3-Test-Iam.ps1                      # every script
#   .\windows\3-Test-Iam.ps1 -Scripts 4,5,6       # only what using the tunnel needs
#   .\windows\3-Test-Iam.ps1 -Member group:team@example.com   # write the fix for a group
#   .\windows\3-Test-Iam.ps1 -Terraform           # the fix as Terraform instead of gcloud
#
# The fix picks the smallest predefined roles that cover what's missing, at the narrowest
# scope: the VM project, the network project, the subnet, or the organization. Someone who
# can grant roles there runs it. A role granted only on the VM itself (for example
# roles/iap.tunnelResourceAccessor on one instance) doesn't show up in a project-level
# test, so such a check shows MISSING although the tunnel would work.

param(
  [string[]]$Scripts = @('0', '1', '2', '4', '5', '6', '7'),
  [string]$Member,
  [switch]$Terraform
)

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
. (Join-Path $PSScriptRoot 'PscTunnel.Firewall.ps1')
Assert-Settings PROJECT, NETWORK_PROJECT, REGION, SUBNET
$account = Show-Account
# These gcloud reads don't depend on each other, so they run side by side; the organization
# above the VM project matters only for the scripts that log in to the VM.
$readImpersonated = Start-GcloudRead config get-value auth/impersonate_service_account
$readToken = Start-GcloudRead auth print-access-token
$readAncestors = $null
if (@($Scripts -split ',' | Where-Object { $_.Trim() -in '4', '5', '6' }).Count) {
  $readAncestors = Start-GcloudRead projects get-ancestors $S['PROJECT'] '--format=value(id,type)'
}
# Whether 1-New-JumpVm would create its firewall rule: see the waiver below.
$checkRule = $S['NETWORK'] -and @($Scripts -split ',' | Where-Object { $_.Trim() -in '1', '7' }).Count
if ($checkRule) {
  $readRule = Start-GcloudRead compute firewall-rules describe $S['FW_RULE'] --project $S['NETWORK_PROJECT'] '--format=value(name)'
  $readEff = Start-GcloudRead compute networks get-effective-firewalls $S['NETWORK'] --project $S['NETWORK_PROJECT'] --format=json
  $readOrder = Start-GcloudRead compute networks describe $S['NETWORK'] --project $S['NETWORK_PROJECT'] '--format=value(networkFirewallPolicyEnforcementOrder)'
}
$impersonated = Receive-GcloudRead $readImpersonated
$token = Receive-GcloudRead $readToken
$ancestors = if ($readAncestors) { @(Receive-GcloudRead $readAncestors) } else { @() }
if ($impersonated) { $account = "$impersonated".Trim(); Write-Step "Impersonating $account" }
if (-not $Member) {
  $Member = if ($account -like '*.gserviceaccount.com') { "serviceAccount:$account" } else { "user:$account" }
}
if (-not $token) { throw 'gcloud auth print-access-token failed; run: gcloud auth login' }
$headers = @{ Authorization = "Bearer $("$token".Trim())" }

$scriptNames = @{ 0 = '0-Find-Settings'; 1 = '1-New-JumpVm'; 2 = '2-Test-Firewall'; 4 = '4-Test-Workspace'
  5 = '5-Start-Tunnel'; 6 = '6-Test-TrafficPath'; 7 = '7-Remove-JumpVm' }
# -Scripts 4,5,6 typed in PowerShell arrives as three values; through powershell.exe -File,
# as psc.cmd runs the scripts, it arrives as one string, "4,5,6".
$wanted = @()
foreach ($v in @($Scripts -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
  $n = 0
  if (-not [int]::TryParse($v, [ref]$n) -or -not $scriptNames.ContainsKey($n)) {
    Write-Bad "Unknown script number $v for -Scripts; use $((@($scriptNames.Keys) | Sort-Object) -join ', ')"
    exit 1
  }
  $wanted += $n
}

# What each script needs. P: the permission (a|b means either). On: where it's checked.
# Optional: the script works without it, with less. AutoStop: 'required' drops the
# Optional mark when AUTO_STOP=1; 'only' checks the permission only when AUTO_STOP=1.
$needs = @(
  @{ P = 'compute.instances.create'; On = 'vm'; S = 1 }
  @{ P = 'compute.disks.create'; On = 'vm'; S = 1 }
  @{ P = 'compute.instances.setMetadata'; On = 'vm'; S = 1 }
  @{ P = 'compute.instances.setTags'; On = 'vm'; S = 1 }
  @{ P = 'compute.instances.setLabels'; On = 'vm'; S = 1 }
  @{ P = 'serviceusage.services.list'; On = 'vm'; S = 1 }
  @{ P = 'serviceusage.services.enable'; On = 'vm'; S = 1; Optional = 'only while an API is off' }
  @{ P = 'compute.instances.delete'; On = 'vm'; S = 7 }
  @{ P = 'compute.instances.list'; On = 'vm'; S = 7 }
  @{ P = 'compute.instances.list'; On = 'net'; S = 7 }
  @{ P = 'compute.instances.get'; On = 'vm'; S = 2, 4, 5, 6, 7 }
  @{ P = 'compute.instances.getEffectiveFirewalls'; On = 'vm'; S = 2 }
  @{ P = 'compute.instances.getGuestAttributes'; On = 'vm'; S = 4, 5, 6; Optional = 'for the strict host key check' }
  @{ P = 'iap.tunnelInstances.accessViaIAP'; On = 'vm'; S = 4, 5, 6 }
  @{ P = 'compute.instances.osLogin|compute.instances.osAdminLogin'; On = 'vm'; S = 4, 5, 6 }
  @{ P = 'compute.instances.start'; On = 'vm'; S = 5; Optional = 'to open the tunnel while the VM is stopped'; AutoStop = 'required' }
  @{ P = 'compute.instances.stop'; On = 'vm'; S = 5; AutoStop = 'only' }
  @{ P = 'compute.firewalls.get'; On = 'net'; S = 1, 7 }
  @{ P = 'compute.firewalls.create'; On = 'net'; S = 1 }
  @{ P = 'compute.networks.getEffectiveFirewalls'; On = 'net'; S = 1; Optional = 'to look for a rule that already lets IAP in' }
  @{ P = 'compute.firewalls.delete'; On = 'net'; S = 7 }
  @{ P = 'compute.networks.updatePolicy'; On = 'net'; S = 1, 7 }
  @{ P = 'compute.networks.get'; On = 'net'; S = 2 }
  @{ P = 'compute.forwardingRules.list'; On = 'net'; S = 0, 1, 2 }
  @{ P = 'compute.subnetworks.list'; On = 'net'; S = 0; Optional = 'or fill in the settings by hand' }
  @{ P = 'dns.managedZones.list'; On = 'net'; S = 0; Optional = 'or fill in the settings by hand' }
  @{ P = 'dns.resourceRecordSets.list'; On = 'net'; S = 0; Optional = 'or fill in the settings by hand' }
  @{ P = 'compute.subnetworks.use'; On = 'subnet'; S = 1 }
)
# 1-New-JumpVm creates its firewall rule only when the rule doesn't exist and nothing else
# lets IAP reach tcp:22 on the tag. When it won't, it doesn't need the permissions for
# creating the rule, and when the rule doesn't exist either, 7-Remove-JumpVm won't need the
# ones for deleting it. On a Shared VPC, the network team often owns these and has made such
# a rule already.
$waive = @{}; $waiveNote = ''
if ($checkRule) {
  $ruleExists = [bool](Receive-GcloudRead $readRule)
  $eff = Receive-GcloudJson $readEff
  $order = "$(Receive-GcloudRead $readOrder)".Trim()
  if ($ruleExists) {
    $waive = @{ 'compute.firewalls.create' = @(1); 'compute.networks.updatePolicy' = @(1) }
    $waiveNote = "$($S['FW_RULE']) already exists"
  } elseif ($eff) {
    if (-not $order) { $order = 'AFTER_CLASSIC_FIREWALL' }
    $networkUrl = "projects/$($S['NETWORK_PROJECT'])/global/networks/$($S['NETWORK'])"
    $ssh = Resolve-Traffic $eff @{ Direction = 'INGRESS'; Peer = $IapRange; Port = 22 } @($S['TAG']) $networkUrl $order
    if ($ssh.Result -eq 'allow') {
      $waive = @{ 'compute.firewalls.create' = @(1); 'compute.firewalls.delete' = @(7); 'compute.networks.updatePolicy' = @(1, 7) }
      $waiveNote = "$($ssh.Rule) already lets IAP reach tcp:22 on tag $($S['TAG']), so 1-New-JumpVm creates no rule"
    }
  }
}
$waived = [ordered]@{}   # permission: the scripts it was dropped for
$needs = @(foreach ($n in $needs) {
  if ($waive.ContainsKey($n.P)) {
    $dropped = @($n.S | Where-Object { $waive[$n.P] -contains $_ -and $wanted -contains $_ })
    if ($dropped) { $waived[$n.P] = $dropped }
    $n = $n.Clone(); $n.S = @($n.S | Where-Object { $waive[$n.P] -notcontains $_ })
    if (-not $n.S) { continue }
  }
  $n
})

# With AUTO_STOP=1 the tunnel stops the VM on every close and starts it on the next open.
$autoStop = $S['AUTO_STOP'] -eq '1'
$needs = @(foreach ($n in $needs) {
  if ($n.AutoStop -eq 'only' -and -not $autoStop) { continue }
  if ($n.AutoStop -and $autoStop) { $n = $n.Clone(); $n.Remove('Optional'); $n['When'] = 'AUTO_STOP=1' }
  $n
})

# The predefined roles the fix chooses from, with the permissions above that each one has
# (from `gcloud iam roles describe`). Roles that change things come first: when one is
# needed anyway, it often covers the read permissions too.
$roles = [ordered]@{
  'roles/compute.instanceAdmin'            = 'compute.instances.create compute.disks.create compute.instances.setMetadata compute.instances.setTags compute.instances.setLabels compute.instances.delete compute.instances.start compute.instances.stop compute.instances.list compute.instances.get serviceusage.services.list compute.instances.getEffectiveFirewalls compute.instances.getGuestAttributes compute.instances.osLogin compute.instances.osAdminLogin compute.networks.get compute.subnetworks.list compute.subnetworks.use'
  'roles/compute.networkUser'              = 'compute.subnetworks.use compute.subnetworks.list compute.networks.get compute.firewalls.get serviceusage.services.list compute.networks.getEffectiveFirewalls'
  'roles/compute.securityAdmin'            = 'compute.firewalls.get compute.firewalls.create compute.firewalls.delete compute.networks.updatePolicy compute.networks.get compute.subnetworks.list compute.instances.list compute.instances.getEffectiveFirewalls serviceusage.services.list compute.networks.getEffectiveFirewalls'
  'roles/compute.osLogin'                  = 'compute.instances.osLogin compute.instances.get compute.instances.list serviceusage.services.list'
  'roles/serviceusage.serviceUsageAdmin'   = 'serviceusage.services.enable serviceusage.services.list'
  'roles/iap.tunnelResourceAccessor'       = 'iap.tunnelInstances.accessViaIAP'
  'roles/compute.osLoginExternalUser'      = 'compute.oslogin.updateExternalUser'
  'roles/compute.viewer'                   = 'compute.instances.get compute.instances.list compute.instances.getEffectiveFirewalls compute.instances.getGuestAttributes compute.firewalls.get compute.networks.get compute.forwardingRules.list compute.subnetworks.list serviceusage.services.list compute.networks.getEffectiveFirewalls'
  'roles/compute.networkViewer'            = 'compute.instances.get compute.instances.list compute.instances.getGuestAttributes compute.firewalls.get compute.networks.get compute.forwardingRules.list compute.subnetworks.list serviceusage.services.list compute.networks.getEffectiveFirewalls'
  'roles/dns.reader'                       = 'dns.managedZones.list dns.resourceRecordSets.list compute.networks.get'
  'roles/serviceusage.serviceUsageViewer'  = 'serviceusage.services.list'
}
# The one role the fix grants for each permission: a read-only role where one exists, else
# the smallest role that has it.
$roleFor = @{
  'compute.instances.create' = 'roles/compute.instanceAdmin'; 'compute.disks.create' = 'roles/compute.instanceAdmin'
  'compute.instances.setMetadata' = 'roles/compute.instanceAdmin'; 'compute.instances.setTags' = 'roles/compute.instanceAdmin'
  'compute.instances.setLabels' = 'roles/compute.instanceAdmin'; 'compute.instances.delete' = 'roles/compute.instanceAdmin'
  'compute.instances.start' = 'roles/compute.instanceAdmin'; 'compute.instances.stop' = 'roles/compute.instanceAdmin'
  'compute.subnetworks.use' = 'roles/compute.networkUser'
  'compute.firewalls.create' = 'roles/compute.securityAdmin'; 'compute.firewalls.delete' = 'roles/compute.securityAdmin'
  'compute.networks.updatePolicy' = 'roles/compute.securityAdmin'
  'compute.instances.osLogin|compute.instances.osAdminLogin' = 'roles/compute.osLogin'
  'serviceusage.services.enable' = 'roles/serviceusage.serviceUsageAdmin'
  'iap.tunnelInstances.accessViaIAP' = 'roles/iap.tunnelResourceAccessor'
  'compute.oslogin.updateExternalUser' = 'roles/compute.osLoginExternalUser'
  'compute.instances.get' = 'roles/compute.viewer'; 'compute.instances.list' = 'roles/compute.viewer'
  'compute.instances.getEffectiveFirewalls' = 'roles/compute.viewer'; 'compute.instances.getGuestAttributes' = 'roles/compute.viewer'
  'compute.networks.getEffectiveFirewalls' = 'roles/compute.networkViewer'
  'compute.firewalls.get' = 'roles/compute.networkViewer'; 'compute.networks.get' = 'roles/compute.networkViewer'
  'compute.forwardingRules.list' = 'roles/compute.networkViewer'; 'compute.subnetworks.list' = 'roles/compute.networkViewer'
  'dns.managedZones.list' = 'roles/dns.reader'; 'dns.resourceRecordSets.list' = 'roles/dns.reader'
  'serviceusage.services.list' = 'roles/serviceusage.serviceUsageViewer'
}

function Test-Permissions([string]$Url, [string[]]$Permissions) {
  $body = @{ permissions = $Permissions } | ConvertTo-Json
  # Google rate-limits these calls now and then (429), for up to about a minute; wait and retry.
  $waits = @(5, 10, 20, 30)
  for ($attempt = 0; $attempt -le $waits.Count; $attempt++) {
    try {
      $r = Invoke-RestMethod -Method Post -Uri $Url -Headers $headers -ContentType 'application/json' -Body $body
      # With none granted, the answer has no permissions field. The comma keeps an empty list
      # from turning into $null, which means the call failed.
      return ,[string[]]@($r.permissions | Where-Object { $_ })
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

# Where each kind of check goes, and how a grant there is written.
$crm = 'https://cloudresourcemanager.googleapis.com/v1'
$scopes = [ordered]@{
  vm     = @{ Title = "VM project $($S['PROJECT'])"; Url = "$crm/projects/$($S['PROJECT']):testIamPermissions"; Key = "project:$($S['PROJECT'])" }
  net    = @{ Title = "Network project $($S['NETWORK_PROJECT'])"; Url = "$crm/projects/$($S['NETWORK_PROJECT']):testIamPermissions"; Key = "project:$($S['NETWORK_PROJECT'])" }
  subnet = @{ Title = "Subnet $($S['SUBNET'])"; Url = "https://compute.googleapis.com/compute/v1/projects/$($S['NETWORK_PROJECT'])/regions/$($S['REGION'])/subnetworks/$($S['SUBNET'])/testIamPermissions"; Key = "subnet:$($S['NETWORK_PROJECT'])/$($S['REGION'])/$($S['SUBNET'])" }
}

# Users from outside the VM project's organization need roles/compute.osLoginExternalUser there.
if (@($wanted | Where-Object { $_ -in 4, 5, 6 }).Count) {
  $org = (@($ancestors) | Where-Object { $_ -match "`torganization$" }) -replace "`t.*", ''
  $domain = if ($org) { Get-Gcloud organizations describe $org '--format=value(displayName)' }
  $orgNote = if (-not $org) { 'No organization above the VM project; OS Login from another organization not checked' }
    elseif (-not $domain) { "Couldn't read organization $org; if your account isn't in it, you need roles/compute.osLoginExternalUser there" }
    elseif ($account -like '*.gserviceaccount.com' -or ($account -split '@')[-1] -eq $domain) { $null }
  if ($org -and $domain -and $account -notlike '*.gserviceaccount.com' -and ($account -split '@')[-1] -ne $domain) {
    $scopes['org'] = @{ Title = "Organization $org ($domain), for OS Login from another organization"; Url = "$crm/organizations/$($org):testIamPermissions"; Key = "organization:$org" }
    # An account in one of the organization's secondary domains isn't external, so this stays optional.
    $needs += @{ P = 'compute.oslogin.updateExternalUser'; On = 'org'; S = 4, 5, 6; Optional = 'unless your domain belongs to this organization' }
  }
}

if ($orgNote) { Write-Caution $orgNote }

$selected = @($needs | Where-Object { @($_.S | Where-Object { $wanted -contains $_ }).Count })
$missing = New-Object System.Collections.Generic.List[object]
$failed = 0
foreach ($scope in $scopes.Keys) {
  $rows = @($selected | Where-Object { $_.On -eq $scope })
  if (-not $rows) { continue }
  Write-Step $scopes[$scope].Title
  if ($scope -eq 'net' -and $waived.Count) {
    $for = (@($waived.Values | ForEach-Object { $_ }) | Sort-Object -Unique | ForEach-Object { $scriptNames[$_] }) -join ', '
    Write-Host "  Not needed for $for`: $(@($waived.Keys) -join ', ') ($waiveNote)" -ForegroundColor DarkGray
  }
  $granted = Test-Permissions $scopes[$scope].Url @($rows | ForEach-Object { $_.P -split '\|' })
  if ($null -eq $granted) { $failed++; continue }
  foreach ($row in $rows) {
    $alts = $row.P -split '\|'
    $for = (@($row.S | Where-Object { $wanted -contains $_ }) | ForEach-Object { $scriptNames[$_] }) -join ', '
    if ($row.When) { $for += " ($($row.When))" }
    $line = '{0,-58} {1}' -f ($alts -join ' or '), $for
    if (@($alts | Where-Object { $granted -contains $_ }).Count) { Write-Ok $line; continue }
    # Late: an optional start permission is fixed after the others, so its broad role
    # doesn't stand in for a read-only one.
    $missing.Add([pscustomobject]@{ P = $row.P; Scope = $scope; Optional = $row.Optional; Late = [bool]($row.Optional -and $row.AutoStop) })
    if ($row.Optional) { Write-Caution "$line ($($row.Optional))" }
    else { Write-Bad $line; $failed++ }
  }
}

# The fix: walk the missing permissions in the order of $roles and grant each one's role,
# unless a role already chosen for the same resource covers it. A grant on the network
# project also covers its subnets.
function Get-Fix($Missing, $Chosen = @()) {
  $picked = New-Object System.Collections.Generic.List[object]
  foreach ($c in $Chosen) { $picked.Add([pscustomobject]@{ Key = $c.Key; Scope = $c.Scope; Role = $c.Role; Fixes = @(); New = $false }) }
  $rank = @{}; $i = 0; foreach ($r in $roles.Keys) { $rank[$r] = $i++ }
  foreach ($m in @($Missing | Sort-Object @{ Expression = { [int]$_.Late } }, @{ Expression = { $rank[$roleFor[$_.P]] } })) {
    $keys = @($scopes[$m.Scope].Key)
    if ($m.Scope -eq 'subnet') { $keys += "project:$($S['NETWORK_PROJECT'])" }
    $alts = $m.P -split '\|'
    $hit = $null
    foreach ($g in $picked) {
      if ($keys -notcontains $g.Key) { continue }
      $rolePerms = $roles[$g.Role] -split ' '
      if (@($alts | Where-Object { $rolePerms -contains $_ }).Count) { $hit = $g; break }
    }
    if ($hit) { $hit.Fixes = @($hit.Fixes) + $alts[0]; continue }
    $picked.Add([pscustomobject]@{ Key = $scopes[$m.Scope].Key; Scope = $m.Scope; Role = $roleFor[$m.P]; Fixes = @($alts[0]); New = $true })
  }
  return @($picked | Where-Object { $_.New })
}

function Write-Fix($Fix, [string]$Title) {
  if (-not $Fix.Count) { return }
  Write-Step $Title
  foreach ($f in $Fix) {
    $what = "  # $($f.Role): $((@($f.Fixes) | Select-Object -Unique) -join ', ')"
    Write-Host $what -ForegroundColor DarkGray
    $parts = $f.Key -split '[:/]'
    if ($Terraform) {
      $name = ($f.Role -replace '^roles/', '' -replace '[^a-zA-Z0-9]', '_')
      switch ($f.Scope) {
        'subnet' { "  resource `"google_compute_subnetwork_iam_member`" `"psc_tunnel_$name`" {`n    project    = `"$($parts[1])`"`n    region     = `"$($parts[2])`"`n    subnetwork = `"$($parts[3])`"`n    role       = `"$($f.Role)`"`n    member     = `"$Member`"`n  }" }
        'org' { "  resource `"google_organization_iam_member`" `"psc_tunnel_$name`" {`n    org_id = `"$($parts[1])`"`n    role   = `"$($f.Role)`"`n    member = `"$Member`"`n  }" }
        default { "  resource `"google_project_iam_member`" `"psc_tunnel_$($name)_$($f.Scope)`" {`n    project = `"$($parts[1])`"`n    role    = `"$($f.Role)`"`n    member  = `"$Member`"`n  }" }
      }
    } else {
      switch ($f.Scope) {
        'subnet' { "  gcloud compute networks subnets add-iam-policy-binding $($parts[3]) --project $($parts[1]) --region $($parts[2]) --member=$Member --role=$($f.Role)" }
        'org' { "  gcloud organizations add-iam-policy-binding $($parts[1]) --member=$Member --role=$($f.Role) --condition=None" }
        default { "  gcloud projects add-iam-policy-binding $($parts[1]) --member=$Member --role=$($f.Role) --condition=None" }
      }
    }
  }
}

Write-Host ''
$required = @($missing | Where-Object { -not $_.Optional })
$fix = @(Get-Fix $required)
$optFix = @(Get-Fix @($missing | Where-Object { $_.Optional }) $fix)
$how = if ($Terraform) { ' (Terraform)' } else { '' }
function Format-Count([int]$n) { if ($n -eq 1) { 'this role' } else { "these $n roles" } }
Write-Fix $fix "Fix: grant $Member $(Format-Count $fix.Count), and no others$how"
Write-Fix $optFix "Optional: for the WARN lines above, also grant $(Format-Count $optFix.Count)$how"
if ($fix.Count -or $optFix.Count) {
  Write-Host '  Someone who can change IAM on those resources runs this; grants take a minute or two to apply.' -ForegroundColor DarkGray
}

if ($failed) {
  $tail = if ($fix.Count) { '; the grants above fix them' } else { '' }
  Write-Bad "$failed check(s) failed$tail"; exit 1
}
Write-Step 'Permissions are in place. Next: .\windows\4-Test-Workspace.ps1'

# Step 0: find the settings from the project that holds the inbound PSC endpoint. Reads the
# endpoints to Databricks, the subnets, and the gcp.databricks.com private zone, and prints
# a settings file. Changes nothing in Google Cloud.
#
#   .\windows\0-Find-Settings.ps1 -NetworkProject my-transit-project
#   .\windows\0-Find-Settings.ps1 -NetworkProject my-host-project -Project my-service-project -Save
#
# -NetworkProject  the project that owns the transit VPC and the endpoint (the Shared VPC host, if any)
# -Project         the project for the jump VM; defaults to -NetworkProject
# -Save            writes psc-browser-tunnel.env in the repository root, unless it exists

param(
  [Parameter(Mandatory = $true)][string]$NetworkProject,
  [string]$Project,
  [switch]$Save
)

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
if (-not $Project) { $Project = $NetworkProject }
Show-Account | Out-Null

Write-Step "PSC endpoints to Databricks service attachments in $NetworkProject"
$eps = @(Get-GcloudJson compute forwarding-rules list --project $NetworkProject '--filter=target~serviceAttachments') | Where-Object { $_ }
if (-not $eps) { throw "No PSC endpoints to service attachments in $NetworkProject (or no compute.forwardingRules.list there)" }
$rows = foreach ($e in $eps) {
  # Databricks names the front-end (inbound) attachment plproxy-..., the back-end ones ngrok-...
  $kind = if ($e.target -like '*plproxy*') { 'inbound (front end)' } elseif ($e.target -like '*ngrok*') { 'back end' } else { 'other' }
  [pscustomobject]@{
    Name = $e.name; Region = ($e.region -replace '^.*/', ''); IP = $e.IPAddress
    Network = ($e.network -replace '^.*/', ''); Status = (Get-Prop $e 'pscConnectionStatus'); Kind = $kind
  }
}
$rows | Format-Table -AutoSize | Out-String -Width 200 | ForEach-Object { $_.TrimEnd() }
$front = @($rows | Where-Object { $_.Kind -like 'inbound*' })
if (-not $front) { throw 'None of them is an inbound (front-end) endpoint; the browser tunnel needs one' }
if ($front.Count -gt 1) { Write-Caution "More than one inbound endpoint; using $($front[0].Name). Edit the settings for another." }
$fe = $front[0]
if ($fe.Status -ne 'ACCEPTED') { Write-Caution "$($fe.Name) is $($fe.Status), not ACCEPTED; register it in the Databricks account" }

Write-Step "Subnets of $($fe.Network) in $($fe.Region)"
$subnets = @(Get-GcloudJson compute networks subnets list --project $NetworkProject "--network=$($fe.Network)" "--regions=$($fe.Region)") | Where-Object { $_ }
foreach ($sn in $subnets) { "  {0,-32} {1}" -f $sn.name, $sn.ipCidrRange }
# Prefer a subnet other than the endpoint's own; any subnet in the region works.
function Test-InCidr([string]$Ip, [string]$Cidr) {
  $p = $Cidr -split '/'; $len = [int]$p[1]
  $a = ([Net.IPAddress]::Parse($Ip)).GetAddressBytes(); $b = ([Net.IPAddress]::Parse($p[0])).GetAddressBytes()
  [int64]$x = 0; [int64]$y = 0
  for ($i = 0; $i -lt 4; $i++) { $x = $x * 256 + $a[$i]; $y = $y * 256 + $b[$i] }
  [int64]$size = [math]::Pow(2, 32 - $len)
  return ([math]::Floor($x / $size) -eq [math]::Floor($y / $size))
}
$subnet = @($subnets | Where-Object { -not (Test-InCidr $fe.IP $_.ipCidrRange) }) + @($subnets) | Select-Object -First 1
if (-not $subnet) { Write-Caution "No subnet in $($fe.Region) on $($fe.Network); create one for the VM" }

Write-Step "gcp.databricks.com private zones in $NetworkProject"
$wsHosts = @(); $wsRegion = $null; $seen = @{}
$zones = @(Get-GcloudJson dns managed-zones list --project $NetworkProject '--filter=dnsName=gcp.databricks.com. AND visibility=private') | Where-Object { $_ }
if (-not $zones) { Write-Caution "None found in $NetworkProject. The zone may live in another project (bound across projects or through DNS peering); set WORKSPACE_URL by hand." }
foreach ($z in $zones) {
  $nets = @(Get-Prop (Get-Prop $z 'privateVisibilityConfig') 'networks' | Where-Object { $_ } | ForEach-Object { $_.networkUrl -replace '^.*/', '' })
  $attached = $nets -contains $fe.Network
  "  zone $($z.name), attached to: $($nets -join ', ')"
  if (-not $attached) { Write-Caution "Zone $($z.name) isn't attached to $($fe.Network), so the VM won't use it" }
  $records = @(Get-GcloudJson dns record-sets list --zone $z.name --project $NetworkProject '--filter=type=A') | Where-Object { $_ }
  foreach ($r in $records) {
    $name = $r.name.TrimEnd('.')
    $ips = @($r.rrdatas)
    $mark = if ($ips -contains $fe.IP) { '' } else { '   (not the endpoint IP)' }
    "    {0,-52} {1}{2}" -f $name, ($ips -join ', '), $mark
    $seen[$name] = $ips
    if ($ips -contains $fe.IP -and $name -match '^\d+\.\d+\.gcp\.databricks\.com$') { $wsHosts += $name }
    if ($ips -contains $fe.IP -and $name -match '^([a-z0-9-]+)\.psc-auth\.gcp\.databricks\.com$') { $wsRegion = $Matches[1] }
  }
}
foreach ($w in $wsHosts) {
  if (-not $seen.ContainsKey("dp-$w")) { Write-Caution "No A record for dp-$w; add one pointing to $($fe.IP)" }
}
if ($zones -and -not $wsRegion) { Write-Caution "No <region>.psc-auth.gcp.databricks.com record pointing to $($fe.IP); browser sign-in needs it" }
if ($wsHosts.Count -gt 1) { Write-Caution "Several workspaces use this endpoint; using $($wsHosts[0]). Edit WORKSPACE_URL for another." }

$lines = @(
  "# Found by windows\0-Find-Settings.ps1 on $(Get-Date -Format yyyy-MM-dd). Check the values, then run .\windows\1-New-JumpVm.ps1",
  "PROJECT=$Project",
  "NETWORK_PROJECT=$NetworkProject",
  "REGION=$($fe.Region)",
  "ZONE=$($fe.Region)-b",
  "NETWORK=$($fe.Network)",
  "SUBNET=$(if ($subnet) { $subnet.name } else { 'CHANGE-ME' })",
  "WORKSPACE_URL=$(if ($wsHosts) { 'https://' + $wsHosts[0] } else { 'https://CHANGE-ME.gcp.databricks.com' })"
)
if ($wsRegion -and $wsRegion -ne $fe.Region) { $lines += "WORKSPACE_REGION=$wsRegion" }

Write-Step 'Settings'
$lines | ForEach-Object { "  $_" }
if ($Save) {
  $target = Join-Path (Split-Path $PSScriptRoot -Parent) 'psc-browser-tunnel.env'
  if (Test-Path -LiteralPath $target) { Write-Caution "$target exists; not overwritten. Copy the lines above into it." }
  else { [IO.File]::WriteAllLines($target, [string[]]$lines); Write-Ok "Wrote $target" }
} else {
  Write-Step 'Run again with -Save to write them to psc-browser-tunnel.env'
}

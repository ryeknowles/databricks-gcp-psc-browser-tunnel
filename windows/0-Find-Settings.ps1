# Step 0: set up psc-browser-tunnel.env. Checks this computer for gcloud, ssh and Chrome,
# picks the gcloud account, finds the inbound PSC endpoint to Databricks (searching your
# projects when you don't name one), the subnet for the VM and the workspace URL, asks when
# there's more than one, and writes the settings file. An existing file is updated in place:
# only the values found here change, and the old file is kept as .bak. Changes nothing in
# Google Cloud.
#
#   .\windows\0-Find-Settings.ps1                         # search your projects, ask, and write
#   .\windows\0-Find-Settings.ps1 my-transit-project      # the project that holds the endpoint
#   .\windows\0-Find-Settings.ps1 my-host-project -Project my-service-project
#   .\windows\0-Find-Settings.ps1 my-transit-project -Auto -Save   # no questions: first choices
#
# -NetworkProject  the project that owns the transit VPC and the endpoint (the Shared VPC host, if any)
# -Project         the project for the jump VM; asked, with -NetworkProject as the default
# -Save            write the file without asking
# -Auto            ask nothing: take the first choice each time, and write only with -Save
# -UseFile         (setup passes it) when the file already has every required setting, offer
#                  to use it as it is; and when the search fails, offer it in place of the search

param(
  [Parameter(Position = 0)][string]$NetworkProject,
  [string]$Project,
  [switch]$Save,
  [switch]$Auto,
  [switch]$UseFile
)

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
$interactive = -not $Auto -and [Environment]::UserInteractive -and
  -not (@([Environment]::GetCommandLineArgs()) -match '^-NonI')

# Prompts. Menus go to the host so that only the answer is returned.
function Read-Choice([string]$Prompt, [object[]]$Items, [scriptblock]$Label, [int]$Default = 0) {
  $Items = @($Items | Where-Object { $null -ne $_ })
  if (-not $Items) { return $null }
  if ($Items.Count -eq 1 -or -not $interactive) { return $Items[$Default] }
  for ($i = 0; $i -lt $Items.Count; $i++) { Write-Host ('  [{0}] {1}' -f ($i + 1), (& $Label $Items[$i])) }
  while ($true) {
    $a = Read-Host "$Prompt (Enter for $($Default + 1))"
    if (-not $a) { return $Items[$Default] }
    $n = 0
    if ([int]::TryParse($a.Trim(), [ref]$n) -and $n -ge 1 -and $n -le $Items.Count) { return $Items[$n - 1] }
    Write-Caution "Type a number from 1 to $($Items.Count)"
  }
}
function Read-Value([string]$Prompt, [string]$Default) {
  if (-not $interactive) { return $Default }
  $a = Read-Host "$Prompt (Enter for $Default)"
  if ($a) { return $a.Trim() } else { return $Default }
}
function Read-YesNo([string]$Prompt) {
  if (-not $interactive) { return $false }
  $a = Read-Host "$Prompt [Y/n]"
  return (-not $a -or $a -match '^\s*y')
}

# --- This computer -----------------------------------------------------------------------
Write-Step 'This computer'
if (-not (Get-Command gcloud -ErrorAction SilentlyContinue)) {
  Write-Bad 'gcloud not found. Install the Google Cloud CLI (https://cloud.google.com/sdk/docs/install), then open a new PowerShell window.'
  exit 1
}
Write-Ok 'Google Cloud CLI'
$script:missingTools = @()
if ((Get-Command ssh -ErrorAction SilentlyContinue) -and (Get-Command ssh-keygen -ErrorAction SilentlyContinue)) { Write-Ok 'OpenSSH client' }
else {
  Write-Bad 'OpenSSH client not found. In an administrator PowerShell: Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0'
  $script:missingTools += 'the OpenSSH client'
}
$chrome = @('HKCU:', 'HKLM:') | ForEach-Object { "$_\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe" } | Where-Object { Test-Path $_ }
if ($chrome) { Write-Ok 'Google Chrome' }
else { Write-Bad 'Google Chrome not found. Install it from https://www.google.com/chrome/'; $script:missingTools += 'Google Chrome' }

# A missing OpenSSH client or Chrome doesn't stop the search, so the settings still get
# written, but the run then fails, and setup stops there.
# The next step, unless a missing tool comes first.
$next = 'Next: .\windows\3-Test-Iam.ps1 to check your roles, then .\windows\1-New-JumpVm.ps1'
function Write-Next { if (-not $script:missingTools.Count) { Write-Step $next } }

function Exit-FindSettings {
  if ($script:missingTools.Count) {
    $them = if ($script:missingTools.Count -gt 1) { 'them' } else { 'it' }
    Write-Bad "Missing: $($script:missingTools -join ' and '). The tunnel needs $them; install $them as described above, then run this again."
    exit 1
  }
  exit 0
}

# --- A settings file that's already complete --------------------------------------------
# Settings typed by hand, or found before, are used as they are when setup offers them
# (-UseFile), so a search that can't find them (an endpoint that looks like a back-end one,
# a DNS zone in another project) doesn't stop setup.
$required = 'PROJECT', 'REGION', 'NETWORK', 'SUBNET', 'WORKSPACE_URL'
$fileComplete = (Test-Path -LiteralPath $S['CONFIG_FILE']) -and
  -not @($required | Where-Object { -not $S[$_] -or $S[$_] -match 'CHANGE-ME' }).Count
$offerFile = $UseFile -and $fileComplete
# Offered before the search only when no project was named; naming one asks for a search.
$offerFirst = $offerFile -and -not $NetworkProject -and -not $Project
function Show-FileSettings {
  foreach ($k in 'PROJECT', 'NETWORK_PROJECT', 'REGION', 'ZONE', 'NETWORK', 'SUBNET', 'WORKSPACE_URL') {
    Write-Host ('  {0,-17}{1}' -f $k, $S[$k])
  }
}
# A search that fails ends here; with -UseFile and a complete file, the file can be used instead.
function Stop-Search {
  if (-not $offerFile) { exit 1 }
  Write-Step "$($S['CONFIG_FILE']) already has every required setting"
  Show-FileSettings
  if ($interactive -and -not (Read-YesNo 'Go on with these settings?')) { exit 1 }
  Write-Ok 'Using the settings in the file'
  Write-Next
  Exit-FindSettings
}

# --- gcloud account ----------------------------------------------------------------------
Write-Step 'gcloud account'
$accounts = @(Get-Gcloud auth list '--format=value(account)' | Where-Object { $_ })
if (-not $accounts -and (Read-YesNo 'No account is logged in to gcloud. Log in now (opens a browser)?')) {
  & gcloud auth login | Out-Host
  $accounts = @(Get-Gcloud auth list '--format=value(account)' | Where-Object { $_ })
}
if (-not $accounts) { Write-Bad 'Log in first: gcloud auth login'; exit 1 }
$active = if ($S['GCLOUD_ACCOUNT']) { $S['GCLOUD_ACCOUNT'] } else { "$(Get-Gcloud config get-value account)".Trim() }
$activeAt = [Math]::Max(0, [array]::IndexOf($accounts, $active))
# With the file as it is, the account is the one the other steps use: GCLOUD_ACCOUNT, or gcloud's active one.
$account = if ($offerFirst) { $accounts[$activeAt] } else {
  Read-Choice 'Account to use' $accounts { param($a) if ($a -eq $active) { "$a (active)" } else { $a } } $activeAt }
$env:CLOUDSDK_CORE_ACCOUNT = $account
Write-Ok $account

if ($offerFirst) {
  Write-Step "Settings in $($S['CONFIG_FILE'])"
  Show-FileSettings
  if (-not $interactive -or (Read-YesNo 'Use these settings? Answer n to search your projects again')) {
    Write-Ok 'Using the settings in the file'
    Write-Next
    Exit-FindSettings
  }
}

# --- Endpoints ---------------------------------------------------------------------------
# -Read: a read of the forwarding rules started earlier with Start-GcloudRead.
function Get-Endpoints([string]$InProject, $Read) {
  if (-not $Read) { $Read = Start-GcloudRead compute forwarding-rules list --project $InProject '--filter=target~serviceAttachments' --quiet --format=json }
  $eps = @(Receive-GcloudJson $Read) | Where-Object { $_ }
  # Databricks has two service attachments per region: plproxy-... (the workspace's web
  # app and REST API) and ngrok-... (the secure cluster connectivity relay). An inbound
  # endpoint goes to plproxy alone. A back-end setup has an endpoint to each, in the
  # workspace's VPC, so a plproxy endpoint on a network that also has an ngrok one is
  # taken for the back-end REST API endpoint. regional-plproxy-... endpoints aren't for the browser.
  $att = { param($x) $x.target -replace '^.*/', '' }
  $relayNets = @($eps | Where-Object { (& $att $_) -like 'ngrok*' } | ForEach-Object { $_.network })
  foreach ($e in $eps) {
    $a = & $att $e
    $kind = if ($a -like 'ngrok*') { 'back end (relay)' }
      elseif ($a -like 'regional-plproxy*') { 'regional (not for the browser)' }
      elseif ($a -like 'plproxy*' -and $relayNets -contains $e.network) { 'back end (REST API)' }
      elseif ($a -like 'plproxy*') { 'inbound' }
      else { 'other' }
    [pscustomobject]@{
      Project = $InProject; Name = $e.name; Region = ($e.region -replace '^.*/', ''); IP = $e.IPAddress
      Network = ($e.network -replace '^.*/', ''); Status = (Get-Prop $e 'pscConnectionStatus'); Kind = $kind
    }
  }
}
$epLabel = { param($e) '{0}  {1}  {2}  {3}  {4}' -f $e.Project, $e.Name, $e.Region, $e.IP, $e.Status }

$picked = $null
if (-not $NetworkProject) {
  Write-Step 'Searching your projects for inbound PSC endpoints to Databricks'
  $projects = @(Get-Gcloud projects list '--format=value(projectId)' '--sort-by=projectId' | Where-Object { $_ })
  if (-not $projects) { Write-Bad "$account can't list any projects. Run again with the project's ID: .\windows\0-Find-Settings.ps1 <project>"; Stop-Search }
  if ($projects.Count -gt 40) {
    if (-not $interactive) { Write-Bad "$($projects.Count) projects; run again with the project's ID"; Stop-Search }
    $f = Read-Host "You can see $($projects.Count) projects. Type the network project's ID, or part of it to search"
    $exact = @($projects | Where-Object { $_ -eq $f.Trim() })
    $projects = if ($exact) { $exact } else { @($projects | Where-Object { $_ -like "*$($f.Trim())*" }) }
    if (-not $projects) { Write-Bad "No project matches '$f'"; Stop-Search }
  }
  Write-Host "  $($projects.Count) project(s), up to 8 at a time" -ForegroundColor DarkGray
  $env:CLOUDSDK_CORE_DISABLE_PROMPTS = '1'   # don't offer to enable the Compute API where it's off
  $found = @()
  for ($i = 0; $i -lt $projects.Count; $i += 8) {
    $batch = @($projects[$i..([Math]::Min($i + 8, $projects.Count) - 1)])
    Write-Progress -Activity 'Searching projects for inbound PSC endpoints' -Status ($batch -join ', ') -PercentComplete (100 * $i / $projects.Count)
    $reads = @(foreach ($p in $batch) { Start-GcloudRead compute forwarding-rules list --project $p '--filter=target~serviceAttachments' --quiet --format=json })
    for ($j = 0; $j -lt $batch.Count; $j++) { $found += @(Get-Endpoints $batch[$j] $reads[$j] | Where-Object { $_.Kind -eq 'inbound' }) }
  }
  Write-Progress -Activity 'Searching projects for inbound PSC endpoints' -Completed
  Remove-Item Env:CLOUDSDK_CORE_DISABLE_PROMPTS
  if (-not $found) {
    Write-Bad "None of these projects has an inbound PSC endpoint that $account can see. If it's in a project you can't list, run again with its ID."
    Stop-Search
  }
  $found = @($found | Sort-Object @{ e = { $_.Status -ne 'ACCEPTED' } }, Project, Name)
  $picked = Read-Choice 'Endpoint to use' $found $epLabel
  $NetworkProject = $picked.Project
}

Write-Step "PSC endpoints to Databricks in $NetworkProject"
$script:GcloudError = ''
$rows = @(Get-Endpoints $NetworkProject)
if (-not $rows) {
  if ($script:GcloudError) { Write-Bad "Listing the PSC endpoints in $NetworkProject failed: $(Get-GcloudErrorHint)"; Stop-Search }
  Write-Bad "No PSC endpoints to service attachments in $NetworkProject"; Stop-Search
}
$rows | Format-Table Name, Region, IP, Network, Status, Kind -AutoSize | Out-String -Width 200 | ForEach-Object { $_.TrimEnd() }
$front = @($rows | Where-Object { $_.Kind -eq 'inbound' } | Sort-Object @{ e = { $_.Status -ne 'ACCEPTED' } }, Name)
if (-not $front) {
  Write-Bad 'None of them is an inbound (front-end) endpoint; the browser tunnel needs one. An endpoint to plproxy on a network that also has a relay (ngrok) endpoint counts as back end; if yours is really inbound, fill in the settings by hand; setup then uses them.'
  Stop-Search
}
$fe = if ($picked) { $front | Where-Object { $_.Name -eq $picked.Name } | Select-Object -First 1 } else { Read-Choice 'Inbound endpoint to use' $front $epLabel }
if ($fe.Status -ne 'ACCEPTED') { Write-Caution "$($fe.Name) is $($fe.Status), not ACCEPTED; register it in the Databricks account" }
Write-Ok "Endpoint $($fe.Name), $($fe.IP), network $($fe.Network), $($fe.Region)"

# --- Subnet ------------------------------------------------------------------------------
Write-Step "Subnet for the VM ($($fe.Network) in $($fe.Region))"
function Test-InCidr([string]$Ip, [string]$Cidr) {
  $p = $Cidr -split '/'; $len = [int]$p[1]
  $a = ([Net.IPAddress]::Parse($Ip)).GetAddressBytes(); $b = ([Net.IPAddress]::Parse($p[0])).GetAddressBytes()
  [int64]$x = 0; [int64]$y = 0
  for ($i = 0; $i -lt 4; $i++) { $x = $x * 256 + $a[$i]; $y = $y * 256 + $b[$i] }
  [int64]$size = [math]::Pow(2, 32 - $len)
  return ([math]::Floor($x / $size) -eq [math]::Floor($y / $size))
}
$subnets = @(Get-GcloudJson compute networks subnets list --project $NetworkProject "--network=$($fe.Network)" "--regions=$($fe.Region)") | Where-Object { $_ }
# Any subnet in the region works; one other than the endpoint's own is tidier.
$candidates = @($subnets | Where-Object { -not (Test-InCidr $fe.IP $_.ipCidrRange) })
if (-not $candidates) { $candidates = $subnets }
$subnet = Read-Choice 'Subnet to use' $candidates { param($s) '{0}  {1}' -f $s.name, $s.ipCidrRange }
if ($subnet) { Write-Ok "$($subnet.name) ($($subnet.ipCidrRange))" }
else { Write-Caution "No subnet in $($fe.Region) on $($fe.Network); create one for the VM, then set SUBNET" }

# --- Workspace ---------------------------------------------------------------------------
Write-Step "Workspaces in the gcp.databricks.com private zone ($NetworkProject)"
$wsHosts = @(); $wsRegion = $null; $seen = @{}
$zones = @(Get-GcloudJson dns managed-zones list --project $NetworkProject '--filter=dnsName=gcp.databricks.com. AND visibility=private') | Where-Object { $_ }
if (-not $zones) { Write-Caution "No zone found in $NetworkProject. It may live in another project (bound across projects or through DNS peering)." }
# The VM resolves names through the zones attached to its network; read those when there are any.
$attached = @($zones | Where-Object {
  @(Get-Prop (Get-Prop $_ 'privateVisibilityConfig') 'networks' | Where-Object { $_ } | ForEach-Object { $_.networkUrl -replace '^.*/', '' }) -contains $fe.Network })
if ($zones -and -not $attached) { Write-Caution "No gcp.databricks.com zone in $NetworkProject is attached to $($fe.Network), so the VM won't resolve the workspace through the endpoint" }
else { $zones = $attached }
foreach ($z in $zones) {
  foreach ($r in @(Get-GcloudJson dns record-sets list --zone $z.name --project $NetworkProject '--filter=type=A') | Where-Object { $_ }) {
    $name = $r.name.TrimEnd('.'); $ips = @($r.rrdatas); $seen[$name] = $ips
    if ($ips -contains $fe.IP -and $name -match '^\d+\.\d+\.gcp\.databricks\.com$') { $wsHosts += $name }
    if ($ips -contains $fe.IP -and $name -match '^([a-z0-9-]+)\.psc-auth\.gcp\.databricks\.com$') { $wsRegion = $Matches[1] }
  }
}
$ws = Read-Choice 'Workspace to use' $wsHosts { param($h) "https://$h" }
if ($ws) {
  Write-Ok "https://$ws"
  if (-not $seen.ContainsKey("dp-$ws")) { Write-Caution "No A record for dp-$ws; add one pointing to $($fe.IP)" }
} else {
  $typed = Read-Value 'Workspace URL (from the Databricks account console)' ''
  if ($typed) { $ws = ($typed -replace '^https?://', '').TrimEnd('/') }
  else { Write-Caution 'No workspace URL; set WORKSPACE_URL in the file' }
}
if ($zones -and -not $wsRegion) { Write-Caution "No <region>.psc-auth.gcp.databricks.com record pointing to $($fe.IP); browser sign-in needs it" }

# --- VM project --------------------------------------------------------------------------
if (-not $Project) {
  Write-Step 'Project for the jump VM'
  $Project = Read-Value 'Project ID' $NetworkProject
}
if ($Project -ne $NetworkProject -and -not (Get-Gcloud projects describe $Project '--format=value(projectId)')) {
  Write-Caution "Can't read project $Project; check the ID"
}

# --- Settings file -----------------------------------------------------------------------
$fileValues = @{}
$target = $S['CONFIG_FILE']
$existing = if (Test-Path -LiteralPath $target) { @(Get-Content -LiteralPath $target) } else { @() }
foreach ($line in $existing) {
  if ($line -match '^\s*([A-Z_][A-Z0-9_]*)=(.*)$') { $fileValues[$Matches[1]] = (($Matches[2] -replace '\s+#.*$', '').Trim()).Trim('"', "'") }
}
# Keep a zone the file already has in this region.
$zone = if ($fileValues['ZONE'] -like "$($fe.Region)-*") { $fileValues['ZONE'] } else { "$($fe.Region)-b" }
$new = [ordered]@{
  PROJECT         = $Project
  NETWORK_PROJECT = $NetworkProject
  REGION          = $fe.Region
  ZONE            = $zone
  NETWORK         = $fe.Network
  SUBNET          = $(if ($subnet) { $subnet.name } else { 'CHANGE-ME' })
  WORKSPACE_URL   = $(if ($ws) { "https://$ws" } else { 'https://CHANGE-ME.gcp.databricks.com' })
}
if ($wsRegion -and $wsRegion -ne $fe.Region) { $new['WORKSPACE_REGION'] = $wsRegion }
if ($accounts.Count -gt 1 -or $fileValues['GCLOUD_ACCOUNT']) { $new['GCLOUD_ACCOUNT'] = $account }

Write-Step "Settings for $target"
$changes = 0
foreach ($k in $new.Keys) {
  $old = $fileValues[$k]
  if ($old -eq $new[$k]) { Write-Host ('  {0,-17}{1}' -f $k, $new[$k]) }
  elseif ($old) { Write-Host ('  {0,-17}{1}   (was {2})' -f $k, $new[$k], $old) -ForegroundColor Yellow; $changes++ }
  else { Write-Host ('  {0,-17}{1}   (new)' -f $k, $new[$k]) -ForegroundColor Green; $changes++ }
}

if (-not $changes) { Write-Ok 'The file already has these values'; Write-Next; Exit-FindSettings }
if (-not ($Save -or (Read-YesNo "Write them to $target?"))) {
  Write-Step 'Not written. Run again with -Save, or copy the values into the file.'
  Exit-FindSettings
}

Write-SettingsFile -Values $new -Header "# Written by windows\0-Find-Settings.ps1 on $(Get-Date -Format yyyy-MM-dd)."
Write-Next
Exit-FindSettings

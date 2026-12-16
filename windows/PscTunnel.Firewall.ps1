# Firewall evaluation for 2-Test-Firewall.ps1; dot-source it after PscTunnel.Common.ps1.
#
# Input: the JSON of `gcloud compute instances network-interfaces get-effective-firewalls`,
# which lists the VPC firewall rules (firewalls) and the hierarchical and network firewall
# policies (firewallPolicys) that apply to the VM's interface.
#
# Order, as Google Cloud applies it: hierarchical policies from the organization down; then
# regional system firewall policies (managed by Google); then VPC firewall rules and the
# network firewall policy, in the order the VPC's
# networkFirewallPolicyEnforcementOrder sets (AFTER_CLASSIC_FIREWALL by default); then the
# implied rules (deny ingress, allow egress). In each policy the highest-priority matching
# rule decides: allow and deny end the evaluation, goto_next passes to the next level. Among
# VPC rules, a deny wins over an allow of the same priority.

function ConvertTo-IpRange([string]$Cidr) {
  if (-not $Cidr -or $Cidr -match ':') { return $null }   # IPv6 isn't evaluated
  $parts = $Cidr -split '/'
  $len = 32
  if ($parts.Count -gt 1) { $len = [int]$parts[1] }
  $b = ([Net.IPAddress]::Parse($parts[0])).GetAddressBytes()
  [int64]$n = [int64]$b[0] * 16777216 + [int64]$b[1] * 65536 + [int64]$b[2] * 256 + [int64]$b[3]
  [int64]$size = [math]::Pow(2, 32 - $len)
  [int64]$start = $n - ($n % $size)
  return [pscustomobject]@{ Start = $start; End = $start + $size - 1 }
}

# 'full' when one of the ranges contains all of $Peer, 'partial' when one overlaps it, else 'none'.
function Get-Coverage($Ranges, [string]$Peer) {
  $p = ConvertTo-IpRange $Peer
  $result = 'none'
  foreach ($r in @($Ranges)) {
    $x = ConvertTo-IpRange $r
    if (-not $x) { continue }
    if ($x.Start -le $p.Start -and $x.End -ge $p.End) { return 'full' }
    if ($x.Start -le $p.End -and $x.End -ge $p.Start) { $result = 'partial' }
  }
  return $result
}

function Test-PortMatch($Protocol, $Ports, [int]$Port) {
  if ($Protocol -notin @('tcp', 'all', '6')) { return $false }
  if ($Protocol -eq 'all' -or -not $Ports) { return $true }
  foreach ($p in @($Ports)) {
    if ($p -match '^(\d+)-(\d+)$') { if ($Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { return $true } }
    elseif ([int]$p -eq $Port) { return $true }
  }
  return $false
}

# VPC firewall rules that match the traffic, as candidates for Resolve-Candidates.
function Get-VpcCandidates($Rules, $Traffic, [string[]]$VmTags) {
  foreach ($r in @($Rules)) {
    if (-not $r -or (Get-Prop $r 'disabled') -or $r.direction -ne $Traffic.Direction) { continue }
    $tt = @(Get-Prop $r 'targetTags')
    if ((Get-Prop $r 'targetServiceAccounts')) { continue }        # the jump VM has no service account
    if ($tt.Count -gt 0 -and $tt[0] -and -not ($tt | Where-Object { $VmTags -contains $_ })) { continue }
    if ($Traffic.Direction -eq 'INGRESS') { $ranges = Get-Prop $r 'sourceRanges' }
    else { $ranges = Get-Prop $r 'destinationRanges'; if (-not $ranges) { $ranges = @('0.0.0.0/0') } }
    $cov = Get-Coverage $ranges $Traffic.Peer
    if ($cov -eq 'none') { continue }
    foreach ($kind in 'allowed', 'denied') {
      foreach ($e in @(Get-Prop $r $kind)) {
        if ($e -and (Test-PortMatch $e.IPProtocol (Get-Prop $e 'ports') $Traffic.Port)) {
          [pscustomobject]@{
            Name = "VPC rule $($r.name)"; Priority = [int]$r.priority
            Action = $(if ($kind -eq 'allowed') { 'allow' } else { 'deny' })
            Coverage = $cov; Certain = $true; Note = ''
          }
        }
      }
    }
  }
}

function Get-PolicyLabel($Policy) {
  $n = @('displayName', 'shortName', 'name') | ForEach-Object { Get-Prop $Policy $_ } | Where-Object { $_ } | Select-Object -First 1
  $kind = $(if ($Policy.type -eq 'HIERARCHY') { 'hierarchical policy' } elseif ("$($Policy.type)" -like 'SYSTEM*') { 'system policy' } else { 'network policy' })
  return "$kind $n"
}

# Rules of one hierarchical or network firewall policy that match the traffic.
function Get-PolicyCandidates($Policy, $Traffic, [string]$NetworkUrl) {
  $label = Get-PolicyLabel $Policy
  foreach ($r in @(Get-Prop $Policy 'rules')) {
    if (-not $r -or (Get-Prop $r 'disabled') -or $r.direction -ne $Traffic.Direction) { continue }
    if ((Get-Prop $r 'targetServiceAccounts')) { continue }
    $targets = @(Get-Prop $r 'targetResources')
    if ($targets.Count -gt 0 -and $targets[0] -and -not ($targets | Where-Object { $NetworkUrl -like "*$($_ -replace '^.*/projects/', 'projects/')" })) { continue }
    $m = Get-Prop $r 'match'
    $side = $(if ($Traffic.Direction -eq 'INGRESS') { 'src' } else { 'dest' })
    $ranges = Get-Prop $m "$($side)IpRanges"
    $other = @('AddressGroups', 'Fqdns', 'RegionCodes', 'ThreatIntelligences', 'SecureTags', 'NetworkType', 'NetworkContext', 'Networks') |
      Where-Object { Get-Prop $m "$side$_" }
    $certain = $true; $note = ''
    if ($ranges -and $other) {
      $cov = Get-Coverage $ranges $Traffic.Peer
      $certain = ($cov -eq 'none'); $note = "also matches on $side $($other -join ', '), which this script can't evaluate"
    }
    elseif ($ranges) { $cov = Get-Coverage $ranges $Traffic.Peer }
    elseif ($other) { $cov = 'full'; $certain = $false; $note = "matches on $side $($other -join ', '), which this script can't evaluate" }
    else { $cov = $(if ($Traffic.Direction -eq 'EGRESS') { 'full' } else { 'none' }) }
    if ($cov -eq 'none') { continue }
    if ((Get-Prop $r 'targetSecureTags')) { $certain = $false; $note = 'targets secure tags, which this script can''t evaluate' }
    $l4 = @(Get-Prop $m 'layer4Configs')
    $portOk = $false
    foreach ($c in $l4) { if ($c -and (Test-PortMatch $c.ipProtocol (Get-Prop $c 'ports') $Traffic.Port)) { $portOk = $true } }
    if (-not $portOk) { continue }
    $action = "$($r.action)".ToLower()
    if ($action -eq 'apply_security_profile_group') { $action = 'allow'; $note = 'inspected by a security profile group' }
    [pscustomobject]@{
      Name = "$label, rule $($r.priority)$(if (Get-Prop $r 'ruleName') { ' (' + $r.ruleName + ')' })"
      Priority = [int]$r.priority; Action = $action; Coverage = $cov; Certain = $certain; Note = $note
    }
  }
}

# Walks candidates in priority order. Returns allow, deny, partly-denied, unknown or next.
function Resolve-Candidates($Candidates) {
  $sorted = @($Candidates | Where-Object { $_ } | Sort-Object Priority, @{ e = { if ($_.Action -eq 'deny') { 0 } else { 1 } } }, Name)
  $partialAllow = $null
  foreach ($c in $sorted) {
    if ($c.Coverage -eq 'partial') {
      if ($c.Action -eq 'deny') { return [pscustomobject]@{ Result = 'partly-denied'; Rule = $c.Name; Note = 'denies part of the range' } }
      if (-not $partialAllow) { $partialAllow = $c }
      continue
    }
    if (-not $c.Certain) { return [pscustomobject]@{ Result = 'unknown'; Rule = $c.Name; Note = $c.Note } }
    if ($c.Action -eq 'goto_next') { return [pscustomobject]@{ Result = 'next'; Rule = $c.Name; Note = '' } }
    return [pscustomobject]@{ Result = $c.Action; Rule = $c.Name; Note = $c.Note }
  }
  if ($partialAllow) { return [pscustomobject]@{ Result = 'partly-denied'; Rule = $partialAllow.Name; Note = 'allows only part of the range' } }
  return [pscustomobject]@{ Result = 'next'; Rule = ''; Note = '' }
}

# The final verdict for one kind of traffic, with the steps that led to it.
function Resolve-Traffic($Effective, $Traffic, [string[]]$VmTags, [string]$NetworkUrl, [string]$EnforcementOrder) {
  $trail = New-Object System.Collections.Generic.List[string]
  $policies = @(Get-Prop $Effective 'firewallPolicys') | Where-Object { $_ }
  $levels = New-Object System.Collections.Generic.List[object]
  foreach ($p in $policies | Where-Object { $_.type -eq 'HIERARCHY' }) { $levels.Add(@{ Label = (Get-PolicyLabel $p); Kind = 'policy'; Policy = $p }) }
  # Google evaluates regional system firewall policies right after hierarchical ones.
  foreach ($p in $policies | Where-Object { "$($_.type)" -like 'SYSTEM*' }) { $levels.Add(@{ Label = (Get-PolicyLabel $p); Kind = 'policy'; Policy = $p }) }
  $vpc = @{ Label = 'VPC firewall rules'; Kind = 'vpc' }
  $net = @($policies | Where-Object { $_.type -in @('NETWORK', 'NETWORK_REGIONAL') })
  if ($EnforcementOrder -eq 'BEFORE_CLASSIC_FIREWALL') {
    foreach ($p in $net) { $levels.Add(@{ Label = (Get-PolicyLabel $p); Kind = 'policy'; Policy = $p }) }
    $levels.Add($vpc)
  } else {
    $levels.Add($vpc)
    foreach ($p in $net) { $levels.Add(@{ Label = (Get-PolicyLabel $p); Kind = 'policy'; Policy = $p }) }
  }
  foreach ($lv in $levels) {
    if ($lv.Kind -eq 'vpc') { $cands = @(Get-VpcCandidates (Get-Prop $Effective 'firewalls') $Traffic $VmTags) }
    else { $cands = @(Get-PolicyCandidates $lv.Policy $Traffic $NetworkUrl) }
    $v = Resolve-Candidates $cands
    if ($v.Result -eq 'next') {
      $trail.Add("$($lv.Label): $(if ($v.Rule) { "$($v.Rule) passes it on" } else { 'no matching rule' })")
      continue
    }
    $trail.Add("$($lv.Label): $($v.Result) by $($v.Rule)$(if ($v.Note) { " ($($v.Note))" })")
    return [pscustomobject]@{ Result = $v.Result; Rule = $v.Rule; Trail = $trail }
  }
  $implied = $(if ($Traffic.Direction -eq 'INGRESS') { 'deny' } else { 'allow' })
  $trail.Add("implied rule: $implied")
  return [pscustomobject]@{ Result = $implied; Rule = "implied $($Traffic.Direction.ToLower()) $implied"; Trail = $trail }
}

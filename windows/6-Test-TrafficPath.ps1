# Step 6: while 5-Start-Tunnel.ps1 runs, check where the browser's workspace traffic goes:
# from this computer to IAP over the internet, then from the VM to the inbound endpoint.
# Worth running when this computer can also reach the endpoint another way, such as a VPN
# or Interconnect: then only the tunnel's Chrome window uses the tunnel, and other
# browsers reach the workspace the other way. Run it in a second PowerShell window.
#
#   .\windows\6-Test-TrafficPath.ps1
#
# Changes nothing, apart from adding your SSH key to OS Login as steps 4 and 5 do.

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
Assert-Settings PROJECT, ZONE, WORKSPACE_REGION
Show-Account | Out-Null
$h = Get-WorkspaceHost
$socks = [int]$S['SOCKS_PORT']
$failed = 0
if (-not (Test-LocalPort $socks)) { throw "Nothing listens on 127.0.0.1:$socks; start .\windows\5-Start-Tunnel.ps1 first" }

function Test-PrivateIp([string]$Ip) { $Ip -match '^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)' }

Write-Step 'This computer''s own DNS (what a browser without the tunnel uses)'
$privateIps = @()
foreach ($n in @($h, "dp-$h", "$($S['WORKSPACE_REGION']).psc-auth.gcp.databricks.com")) {
  $ip = @(Resolve-DnsName $n -Type A -ErrorAction SilentlyContinue | Where-Object { $_.IPAddress }) | Select-Object -First 1 -ExpandProperty IPAddress
  '  {0,-52} {1}' -f $n, $(if ($ip) { $ip } else { 'no answer' })
  if ($ip -and (Test-PrivateIp $ip)) { $privateIps += $ip }
}
$privateIps = @($privateIps | Select-Object -Unique)
foreach ($ip in $privateIps) {
  $c = New-Object Net.Sockets.TcpClient
  $reach = $false
  try { $ar = $c.BeginConnect($ip, 443, $null, $null); $reach = $ar.AsyncWaitHandle.WaitOne(3000) -and $c.Connected } catch {} finally { $c.Close() }
  if ($reach) { Write-Caution "This computer reaches $ip`:443 itself (VPN, Interconnect or similar). Browsers other than the tunnel's Chrome window use that path." }
  else { Write-Ok "$ip isn't reachable from this computer directly; only the tunnel reaches it" }
}
if (-not $privateIps) { Write-Ok 'The workspace names resolve to public addresses here, so this computer has no private path of its own' }

Write-Step "The tunnel's Chrome window"
$prof = $S['CHROME_PROFILE_DIR']
$chrome = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" | Where-Object { $_.CommandLine -and $_.CommandLine.Contains($prof) })
$chromePids = @($chrome | ForEach-Object { $_.ProcessId })
if (-not $chrome) {
  Write-Caution "No Chrome uses the profile in $prof (started with -NoBrowser, or closed)"
} else {
  $conns = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { $chromePids -contains $_.OwningProcess })
  $viaProxy = @($conns | Where-Object { $_.RemoteAddress -eq '127.0.0.1' -and $_.RemotePort -eq $socks }).Count
  $bypass = @($conns | Where-Object { Test-PrivateIp $_.RemoteAddress })
  $public = @($conns | Where-Object { $_.RemoteAddress -ne '127.0.0.1' -and -not (Test-PrivateIp $_.RemoteAddress) }).Count
  "  $viaProxy connection(s) through the proxy, $public direct to public addresses (sign-in pages, assets)"
  if ($bypass) { Write-Bad "Direct connections to $(($bypass | ForEach-Object { "$($_.RemoteAddress):$($_.RemotePort)" }) -join ', '): not through the tunnel"; $failed++ }
  else { Write-Ok 'No direct connections to private addresses' }
}

if ($privateIps) {
  Write-Step 'Other programs connected straight to the endpoint (not through the tunnel)'
  $others = @(foreach ($ip in $privateIps) {
    Get-NetTCPConnection -RemoteAddress $ip -State Established -ErrorAction SilentlyContinue | Where-Object { $chromePids -notcontains $_.OwningProcess }
  })
  if ($others) {
    foreach ($o in $others) {
      $p = Get-CimInstance Win32_Process -Filter "ProcessId=$($o.OwningProcess)"
      $what = $p.Name
      if ($p.Name -eq 'chrome.exe') { $what = 'chrome.exe, another Chrome window or profile' }
      Write-Caution "$what (pid $($o.OwningProcess)) -> $($o.RemoteAddress):$($o.RemotePort)"
    }
  } else { Write-Ok 'None' }
}

Write-Step 'The IAP connection from this computer'
$iap = @(Get-CimInstance Win32_Process | Where-Object { $_.Name -like 'python*' -and $_.CommandLine -like "*start-iap-tunnel $($S['VM_NAME']) 22 *" })
$iapConns = @(foreach ($p in $iap) { Get-NetTCPConnection -OwningProcess $p.ProcessId -State Established -ErrorAction SilentlyContinue | Where-Object { $_.RemoteAddress -ne '127.0.0.1' } })
if (-not $iapConns) { Write-Caution 'No IAP connection found (is 5-Start-Tunnel.ps1 running for this VM?)' }
foreach ($c in $iapConns) {
  $route = Find-NetRoute -RemoteIPAddress $c.RemoteAddress -ErrorAction SilentlyContinue | Select-Object -Last 1
  $via = if ($route) { "over $($route.InterfaceAlias), next hop $($route.NextHop)" } else { '' }
  if (Test-PrivateIp $c.RemoteAddress) { Write-Caution "To $($c.RemoteAddress):$($c.RemotePort), a private address $via" }
  else { Write-Ok "To Google at $($c.RemoteAddress):$($c.RemotePort), a public address, $via" }
}

Write-Step "On $($S['VM_NAME'])"
$remote = @'
ep=$(getent hosts __HOST__ | awk '{print $1}' | head -1)
echo "endpoint ${ep:-none}"
ss -tnH state established '( sport = :22 )' | awk '{print "ssh-from " $4}'
ss -tniH state established "( dport = :443 and dst ${ep:-0.0.0.0} )" | awk '
  /^[0-9]/ { n++ }
  { for (i = 1; i <= NF; i++) { split($i, a, ":"); if (a[1] == "bytes_sent") s += a[2]; if (a[1] == "bytes_received") r += a[2] } }
  END { printf "endpoint-conns %d %d %d\n", n, s, r }'
'@ -replace '__HOST__', $h
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($remote -replace "`r", '')))
# gcloud starts the IAP tunnel while the key and the host keys are read. finally, not
# catch: it also runs on Ctrl-C (at the key's passphrase prompt).
$tunnel = Start-IapTunnel -RemotePort 22 -NoWait
try {
  $user = Initialize-OsLoginKey
  $strict = Initialize-KnownHosts
  Wait-IapTunnel $tunnel
  $out = @(& ssh @(Get-SshArgs $user $strict $tunnel) "echo $b64 | base64 -d | bash")
  $rc = $LASTEXITCODE
} finally { Stop-IapTunnel $tunnel }
if ($rc -ne 0) { Write-Bad "ssh exited with $rc"; exit 1 }

$ep = (($out | Where-Object { $_ -like 'endpoint *' }) -split ' ')[1]
$peers = @($out | Where-Object { $_ -like 'ssh-from *' } | ForEach-Object { ($_ -split ' ')[1] -replace ':\d+$', '' -replace '^\[?::ffff:', '' -replace '\]$', '' })
$notIap = @($peers | Where-Object { $_ -notmatch '^35\.235\.(24\d|25[0-5])\.' })
if ($notIap) { Write-Bad "SSH sessions from outside IAP's range ($IapRange): $($notIap -join ', ')"; $failed++ }
else { Write-Ok "All $($peers.Count) SSH session(s) come from IAP's range ($IapRange), not from your network" }
$e = (($out | Where-Object { $_ -like 'endpoint-conns *' }) -split ' ')
if ([int]$e[1] -gt 0) {
  Write-Ok ("{0} open connection(s) from the VM to the endpoint {1}:443; {2:N0} bytes sent, {3:N0} received" -f $e[1], $ep, [int64]$e[2], [int64]$e[3])
} else {
  Write-Caution "No open connections from the VM to the endpoint $ep right now; load a workspace page in the tunnel's Chrome window and run this again"
}

Write-Host ''
if ($failed) { Write-Bad "$failed check(s) failed"; exit 1 }
Write-Step 'The workspace traffic from the tunnel''s Chrome window goes through IAP and the VM'

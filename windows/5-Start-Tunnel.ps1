# Step 5: open the SOCKS5 proxy on 127.0.0.1:SOCKS_PORT through the VM and start Chrome
# with a profile of its own that uses it. Ctrl-C closes the tunnel.
#
#   .\windows\5-Start-Tunnel.ps1               # MODE from the settings (split by default)
#   $env:MODE = 'all'; .\windows\5-Start-Tunnel.ps1
#   .\windows\5-Start-Tunnel.ps1 -NoBrowser    # proxy only; point another client at it
#
# split: only the workspace URL, the dp- URL and *.psc-auth.gcp.databricks.com go through
# the VM. all: everything from that Chrome window does. See "Browser modes and sign-in" in
# the README. Chrome takes the proxy settings when it starts the profile, so close any
# window that uses CHROME_PROFILE_DIR before you run this again or switch modes.

param([switch]$NoBrowser)

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
Assert-Settings PROJECT, ZONE
if ($S['MODE'] -notin @('split', 'all')) { throw 'MODE must be split or all' }
Show-Account | Out-Null
$h = Get-WorkspaceHost
$socks = [int]$S['SOCKS_PORT']
if (Test-LocalPort $socks) { throw "Port $socks is already in use; set SOCKS_PORT or close the other tunnel" }
$user = Initialize-OsLoginKey
Write-Ok "OS Login user $user"
$strict = Initialize-KnownHosts

function Start-TunnelChrome {
  New-Item -ItemType Directory -Force $S['CHROME_PROFILE_DIR'] | Out-Null
  if ($S['MODE'] -eq 'all') {
    # Chrome resolves nothing itself, so every name goes to the VM.
    $proxy = "--proxy-server=socks5://127.0.0.1:$socks `"--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1`""
  } else {
    $pac = @"
function FindProxyForURL(url, host) {
  if (host == "$h" || host == "dp-$h" || shExpMatch(host, "*.psc-auth.gcp.databricks.com"))
    return "SOCKS5 127.0.0.1:$socks";
  return "DIRECT";
}
"@
    $proxy = '--proxy-pac-url=data:application/x-ns-proxy-autoconfig;base64,' + [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($pac))
  }
  $argLine = "--user-data-dir=`"$($S['CHROME_PROFILE_DIR'])`" --no-first-run --no-default-browser-check $proxy https://$h/"
  try {
    # Start-Process finds Chrome through its App Paths entry, wherever it's installed.
    Start-Process chrome -ArgumentList $argLine
    Write-Ok "Chrome started with the profile in $($S['CHROME_PROFILE_DIR'])"
  } catch {
    Write-Caution "Couldn't start Chrome ($($_.Exception.Message)). Start it with:"
    "  chrome.exe $argLine"
  }
}

$tunnel = $null; $ssh = $null
try {
  $tunnel = Start-IapTunnel -RemotePort 22
  Write-Step "SOCKS5 proxy on 127.0.0.1:$socks through $($S['VM_NAME']) (IAP); browser mode: $($S['MODE'])"
  $sshArgs = Get-SshArgs $user $strict $tunnel @('-N', '-D', "127.0.0.1:$socks", '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=30')
  Write-Host ('+ ssh ' + (Format-Args $sshArgs)) -ForegroundColor DarkGray
  $ssh = Start-Process -FilePath (Get-Command ssh.exe -ErrorAction Stop).Source -ArgumentList (Format-Args $sshArgs) -NoNewWindow -PassThru
  for ($i = 0; $i -lt 60 -and -not (Test-LocalPort $socks); $i++) {
    if ($ssh.HasExited) { throw "ssh exited with $($ssh.ExitCode) before the proxy opened" }
    Start-Sleep -Seconds 1
  }
  if (-not (Test-LocalPort $socks)) { throw "The proxy on port $socks didn't open" }
  Write-Ok "Proxy open on 127.0.0.1:$socks"
  if (-not $NoBrowser) { Start-TunnelChrome }
  Write-Step 'Ctrl-C closes the tunnel. To check the traffic path, run .\windows\6-Test-TrafficPath.ps1 in another window'
  Wait-Process -Id $ssh.Id
  Write-Caution "ssh exited with $($ssh.ExitCode)"
} finally {
  Stop-ProcessTree $ssh
  Stop-IapTunnel $tunnel
  Write-Step 'Tunnel closed'
}

# Step 5: open the SOCKS5 proxy on 127.0.0.1:SOCKS_PORT through the VM and start Chrome
# with a profile of its own that uses it.
#
#   .\windows\5-Start-Tunnel.ps1               # MODE from the settings (split by default)
#   $env:MODE = 'all'; .\windows\5-Start-Tunnel.ps1
#   .\windows\5-Start-Tunnel.ps1 -NoBrowser    # proxy only; point another client at it
#
# - Starts the VM if it's stopped. With AUTO_STOP=1 in the settings, stops it again when the
#   tunnel closes (-KeepVm leaves it running this time).
# - Closing the tunnel's Chrome window closes the tunnel, as do Ctrl-C and .\psc.cmd stop.
# - Reconnects by itself when the connection drops, for example after sleep or a network change.
# - Run again while the tunnel is open, it opens the workspace in the tunnel's Chrome; a
#   Chrome with other proxy settings is closed and started again first.
#
# split: only the workspace URL, the dp- URL and *.psc-auth.gcp.databricks.com go through
# the VM. all: everything from that Chrome window does. See "Browser modes and sign-in" in
# the README. Chrome takes the proxy settings when it starts the profile, so the tunnel
# closes and restarts a Chrome that uses CHROME_PROFILE_DIR with other settings.

param([switch]$NoBrowser, [switch]$KeepVm, [switch]$PauseOnError)

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')

# True for 30 seconds after another run of this script closed the tunnel's Chrome to start it again.
function Test-ChromeRestarting {
  $at = Get-Content -LiteralPath "$stateFile.restart" -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($at -notmatch '^\d+$') { return $false }
  ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - [long]$at) -lt 30
}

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
  # Chrome reads its proxy flags only when it starts. If the tunnel's profile is already open, a
  # new start hands its URL to that Chrome, which keeps the proxy flags it started with, so in
  # split mode another workspace's URL would go direct instead of through the tunnel. A tunnel
  # Chrome started with other proxy flags is closed first. A flag matches only up to a space or
  # the end of the command line, so port 1080 doesn't match 10800.
  $want = if ($S['MODE'] -eq 'all') { "--proxy-server=socks5://127.0.0.1:$socks" } else { $proxy }
  if (@(Get-TunnelChrome | Where-Object { -not ($_.CommandLine -match ([regex]::Escape($want) + '(\s|"|$)')) }).Count) {
    Write-Caution "The tunnel's Chrome is open with other proxy settings (another workspace, mode, or port); closing it so the new ones apply"
    # The marker tells an open tunnel that its Chrome is restarting, so it stays open.
    if ($stateFile) { Set-Content -LiteralPath "$stateFile.restart" -Value ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds()) -Encoding ASCII }
    Close-TunnelChrome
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

# Starts ssh -D through the IAP tunnel and waits for the proxy. On a failure it fetches the
# host keys and adds the OS Login key again (in case either changed), then retries: a VM
# that has just started needs up to a minute before sshd answers.
function Open-Proxy([int]$Attempts) {
  for ($i = 1; $i -le $Attempts; $i++) {
    if (-not $script:tunnel -or $script:tunnel.Process.HasExited) { $script:tunnel = Start-IapTunnel -RemotePort 22 -NoWait }
    # gcloud tests the connection when it starts and quits if sshd doesn't answer yet (4003).
    $p = $null
    try { Wait-IapTunnel $script:tunnel } catch {
      $script:tunnel = $null
      if ($i -eq $Attempts) { throw }
      Write-Caution "IAP can't reach the VM's port 22 yet (attempt $i of $Attempts); the VM may still be starting. Retrying in 5 seconds"
      Start-Sleep 5
      continue
    }
    $sshArgs = Get-SshArgs $script:user $script:strict $script:tunnel @('-N', '-D', "127.0.0.1:$socks",
      '-o', 'ExitOnForwardFailure=yes', '-o', 'ServerAliveInterval=15', '-o', 'ServerAliveCountMax=3')
    $p = Start-Process -FilePath (Get-Command ssh.exe -ErrorAction Stop).Source -ArgumentList (Format-Args $sshArgs) -NoNewWindow -PassThru
    $null = $p.Handle   # keeps the handle, so ExitCode is there after ssh exits
    for ($w = 0; $w -lt 60 -and -not $p.HasExited; $w++) {
      if (Test-LocalPort $socks) { return $p }
      Start-Sleep -Milliseconds 500
    }
    Stop-ProcessTree $p
    if ($i -eq $Attempts) { break }
    if ($i -eq 1) {
      $script:strict = Initialize-KnownHosts
      $script:user = Initialize-OsLoginKey -Force
    }
    Write-Caution "The proxy didn't open (attempt $i of $Attempts); the VM may still be starting. Retrying in 10 seconds"
    Start-Sleep 10
  }
  throw "The proxy on port $socks didn't open"
}

$tunnel = $null; $ssh = $null; $opened = $false; $stopVm = $false
$stopFlag = $null; $stateFile = $null
try {
  Assert-Settings PROJECT, ZONE
  if ($S['MODE'] -notin @('split', 'all')) { throw 'MODE must be split or all' }
  $h = Get-WorkspaceHost
  $socks = [int]$S['SOCKS_PORT']
  $stateFile = Get-TunnelStateFile
  $stopFlag = "$stateFile.stop"

  $running = Get-TunnelState
  if ($running) {
    Write-Ok "The tunnel is already open on 127.0.0.1:$($running.Socks), since $($running.Started)"
    # Chrome must use the port the open tunnel listens on, even if SOCKS_PORT changed since.
    $socks = [int]$running.Socks
    if (-not $NoBrowser) { Start-TunnelChrome }
    return
  }
  if (Test-LocalPort $socks) { throw "Port $socks is in use by another program; set SOCKS_PORT to a free port" }
  Show-Account | Out-Null

  # gcloud takes a few seconds to load; let it do that while the checks below run.
  $tunnel = Start-IapTunnel -RemotePort 22 -NoWait
  $started = Start-JumpVm
  $stopVm = $S['AUTO_STOP'] -eq '1' -and -not $KeepVm
  $user = Initialize-OsLoginKey
  $strict = Initialize-KnownHosts -PreferCache
  $attempts = if ($started) { 20 } else { 3 }

  Write-Step "SOCKS5 proxy on 127.0.0.1:$socks through $($S['VM_NAME']) (IAP); browser mode: $($S['MODE'])"
  $ssh = Open-Proxy $attempts
  $opened = $true
  Write-Ok "Proxy open on 127.0.0.1:$socks"
  Remove-Item -LiteralPath $stopFlag, "$stateFile.restart" -Force -ErrorAction SilentlyContinue
  $me = Get-Process -Id $PID
  @{ Socks = $socks; HostPid = $PID; HostStarted = $me.StartTime.ToString('o'); Started = (Get-Date -Format 'yyyy-MM-dd HH:mm');
     Mode = $S['MODE']; VmName = $S['VM_NAME'] } | ConvertTo-Json | Set-Content -LiteralPath $stateFile -Encoding ASCII
  if (-not $NoBrowser) { Start-TunnelChrome }
  $how = if ($NoBrowser) { 'Ctrl-C closes the tunnel' } else { 'Closing the Chrome window closes the tunnel' }
  $also = if ($NoBrowser) { '.\psc.cmd stop does too' } else { 'so do Ctrl-C and .\psc.cmd stop' }
  $vmNote = if ($stopVm) { ', and stops the VM' } else { '' }
  Write-Step "$how$vmNote ($also). You can minimize this window."

  # Checked every second. Chrome's main process is watched through its handle, which costs
  # next to nothing; the process list (a WMI query, about 75 ms) is read only until Chrome is
  # found and after that process ends. Two misses in a row mean it was closed, so a Chrome
  # that restarts itself (after an update, for example) doesn't close the tunnel. Misses don't
  # count for 30 seconds after another run of this script restarts the tunnel's Chrome.
  $seen = $false; $missing = 0; $since = Get-Date; $chromeProc = $null
  while ($true) {
    Start-Sleep -Seconds 1
    if (Test-Path -LiteralPath $stopFlag) { Write-Step 'Stop requested'; break }
    if (-not $NoBrowser -and (-not $chromeProc -or $chromeProc.HasExited)) {
      $main = @(Get-TunnelChrome) | Select-Object -First 1
      $chromeProc = if ($main) { Get-Process -Id $main.ProcessId -ErrorAction SilentlyContinue }
      if ($chromeProc) { $null = $chromeProc.Handle; $seen = $true; $missing = 0; Remove-Item -LiteralPath "$stateFile.restart" -Force -ErrorAction SilentlyContinue }
      elseif ($seen -and (Test-ChromeRestarting)) { $missing = 0 }
      elseif ($seen) { $missing++; if ($missing -ge 2) { Write-Step 'The tunnel Chrome window was closed'; break } }
      elseif (((Get-Date) - $since).TotalSeconds -gt 60) {
        # Chrome never showed up with this profile; keep the tunnel until Ctrl-C.
        $NoBrowser = $true
        Write-Caution "Chrome with the tunnel's profile isn't running; Ctrl-C closes the tunnel"
      }
    }
    if ($ssh.HasExited) {
      Write-Caution "The connection dropped (ssh exited with $($ssh.ExitCode)); reconnecting"
      Stop-IapTunnel $tunnel; $tunnel = $null
      try { $ssh = Open-Proxy 20; Write-Ok 'Reconnected' }
      catch { Write-Bad "Couldn't reconnect: $($_.Exception.Message)"; break }
    }
  }
} catch {
  Write-Bad $_.Exception.Message
  if ($PauseOnError) { Read-Host 'Press Enter to close' | Out-Null }
  exit 1
} finally {
  Stop-ProcessTree $ssh
  Stop-IapTunnel $tunnel
  if ($stateFile -and $opened) { Remove-Item -LiteralPath $stateFile, $stopFlag -Force -ErrorAction SilentlyContinue }
  if ($opened) { Write-Step 'Tunnel closed'; Close-TunnelChrome }
  if ($stopVm) {
    # --async returns at once; the VM stops in the background and starts again next time.
    Write-Step "Stopping $($S['VM_NAME']) (AUTO_STOP=1); it starts again the next time you open the tunnel"
    & gcloud compute instances stop $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] --async --quiet 2>&1 | Out-Null
  }
}

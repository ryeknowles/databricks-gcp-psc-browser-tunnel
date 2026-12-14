# Shared by the numbered scripts in this folder; dot-source it, don't run it.
#
# Settings come from one file, psc-browser-tunnel.env in the repository root (the
# same file psc-browser-tunnel.sh reads), or the file named by $env:CONFIG.
# Environment variables win over the file.

$script:SettingNames = @(
  'PROJECT', 'NETWORK_PROJECT', 'REGION', 'WORKSPACE_REGION', 'ZONE', 'NETWORK', 'SUBNET', 'WORKSPACE_URL',
  'VM_NAME', 'MACHINE_TYPE', 'IMAGE_FAMILY', 'IMAGE_PROJECT', 'KMS_KEY', 'TAG', 'FW_RULE', 'LABELS',
  'SOCKS_PORT', 'RDP_PORT', 'MODE', 'CHROME_PROFILE_DIR', 'GCLOUD_ACCOUNT', 'DRY_RUN',
  'SSH_KEY', 'OS_LOGIN_KEY_TTL'
)
$script:IapRange = '35.235.240.0/20'

function Read-PscSettings {
  $file = $env:CONFIG
  if (-not $file) { $file = Join-Path (Split-Path $PSScriptRoot -Parent) 'psc-browser-tunnel.env' }
  $s = @{}
  if (Test-Path -LiteralPath $file) {
    foreach ($line in Get-Content -LiteralPath $file) {
      if ($line -match '^\s*([A-Z_][A-Z0-9_]*)=(.*)$') {
        $key = $Matches[1]
        $value = ($Matches[2] -replace '\s+#.*$', '').Trim()
        if ($value -match '^"(.*)"$' -or $value -match "^'(.*)'$") { $value = $Matches[1] }
        $s[$key] = $value
      }
    }
  }
  foreach ($name in $script:SettingNames) {
    $fromEnv = [Environment]::GetEnvironmentVariable($name)
    if ($null -ne $fromEnv) { $s[$name] = $fromEnv }
  }

  $defaults = [ordered]@{
    NETWORK_PROJECT  = $s['PROJECT']
    WORKSPACE_REGION = $s['REGION']
    ZONE             = $(if ($s['REGION']) { "$($s['REGION'])-b" } else { '' })
    VM_NAME          = 'psc-jump-vm'
    MACHINE_TYPE     = 'e2-small'
    IMAGE_FAMILY     = 'debian-12'
    IMAGE_PROJECT    = 'debian-cloud'
    TAG              = 'iap-jump'
    FW_RULE          = 'allow-iap-ingress-22-3389'
    LABELS           = 'purpose=psc-jump'
    SOCKS_PORT       = '1080'
    RDP_PORT         = '3389'
    MODE             = 'split'
    DRY_RUN          = '0'
    SSH_KEY          = (Join-Path $HOME '.ssh\psc_jump')
    OS_LOGIN_KEY_TTL = '1d'
  }
  foreach ($k in $defaults.Keys) { if (-not $s[$k]) { $s[$k] = $defaults[$k] } }
  if (-not $s['CHROME_PROFILE_DIR']) {
    $s['CHROME_PROFILE_DIR'] = Join-Path $HOME ".psc-browser-tunnel\chrome-$($s['VM_NAME'])"
  }
  $s['CONFIG_FILE'] = $file
  # Every gcloud call runs as this account; the active configuration stays as it is.
  if ($s['GCLOUD_ACCOUNT']) { $env:CLOUDSDK_CORE_ACCOUNT = $s['GCLOUD_ACCOUNT'] }
  return $s
}

function Assert-Settings {
  param([string[]]$Names)
  $bad = @($Names | Where-Object { -not $S[$_] -or $S[$_] -match 'CHANGE-ME' })
  if ($bad) {
    if (Test-Path -LiteralPath $S['CONFIG_FILE']) { Write-Bad "Missing from $($S['CONFIG_FILE']): $($bad -join ', ')" }
    else { Write-Bad "No settings file at $($S['CONFIG_FILE'])" }
    Write-Host '  .\windows\0-Find-Settings.ps1 finds the settings and writes the file.' -ForegroundColor DarkGray
    exit 1
  }
}

function Write-Step([string]$Text) { Write-Host "==> $Text" -ForegroundColor Cyan }
function Write-Ok([string]$Text) { Write-Host "  OK    $Text" -ForegroundColor Green }
function Write-Bad([string]$Text) { Write-Host "  FAIL  $Text" -ForegroundColor Red }
function Write-Caution([string]$Text) { Write-Host "  WARN  $Text" -ForegroundColor Yellow }

# A property of a JSON object, or $null when it has none.
function Get-Prop($Obj, [string]$Name) {
  if ($null -eq $Obj) { return $null }
  $p = $Obj.PSObject.Properties[$Name]
  if ($p) { return $p.Value }
  return $null
}

function Format-Args([string[]]$a) {
  ($a | ForEach-Object { if ($_ -match '[\s"]') { '"' + $_ + '"' } else { $_ } }) -join ' '
}

# gcloud for reads: returns stdout, or $null when gcloud fails.
function Get-Gcloud {
  $out = & gcloud @args 2>$null
  if ($LASTEXITCODE -ne 0) { return $null }
  return $out
}

# gcloud for reads that return JSON.
function Get-GcloudJson {
  $out = & gcloud @args --format=json 2>$null
  if ($LASTEXITCODE -ne 0) { return $null }
  $text = ($out | Out-String)
  if (-not $text.Trim()) { return $null }
  return ($text | ConvertFrom-Json)
}

# gcloud for changes: printed instead of run when DRY_RUN=1; stops the script on failure.
function Invoke-GcloudChange {
  Write-Host ('+ gcloud ' + (Format-Args $args)) -ForegroundColor DarkGray
  if ($S['DRY_RUN'] -eq '1') { return }
  & gcloud @args
  if ($LASTEXITCODE -ne 0) { throw "gcloud failed (exit $LASTEXITCODE)" }
}

function Show-Account {
  $acct = Get-Gcloud config get-value account
  if (-not $acct) { throw 'No active gcloud account; run: gcloud auth login' }
  Write-Step "gcloud account: $acct"
  return "$acct".Trim()
}

function Get-WorkspaceHost {
  Assert-Settings WORKSPACE_URL
  $h = ($S['WORKSPACE_URL'] -replace '^[a-z]+://', '') -replace '/.*$', ''
  if ($h -notlike '*.gcp.databricks.com') {
    throw "WORKSPACE_URL should look like https://<workspace-id>.<n>.gcp.databricks.com, got $($S['WORKSPACE_URL'])"
  }
  return $h
}

function Test-LocalPort([int]$Port) {
  $c = New-Object System.Net.Sockets.TcpClient
  try {
    $ar = $c.BeginConnect('127.0.0.1', $Port, $null, $null)
    if ($ar.AsyncWaitHandle.WaitOne(500) -and $c.Connected) { return $true }
    return $false
  } catch { return $false } finally { $c.Close() }
}

function Stop-ProcessTree($Process) {
  if ($Process -and -not $Process.HasExited) { & taskkill.exe /PID $Process.Id /T /F 2>$null | Out-Null }
}

# Forwards a free local port to the VM's <RemotePort> through IAP, in the background.
# Returns the gcloud process and the port; stop it with Stop-IapTunnel.
function Start-IapTunnel {
  param([int]$RemotePort)
  $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
  $l.Start(); $port = $l.LocalEndpoint.Port; $l.Stop()
  $gcloudCmd = (Get-Command gcloud.cmd -ErrorAction Stop).Source
  $logDir = Join-Path $env:TEMP 'psc-browser-tunnel'
  New-Item -ItemType Directory -Force $logDir | Out-Null
  $out = Join-Path $logDir "iap-$port.out.log"
  $err = Join-Path $logDir "iap-$port.err.log"
  $argLine = "compute start-iap-tunnel $($S['VM_NAME']) $RemotePort --local-host-port=127.0.0.1:$port --zone $($S['ZONE']) --project $($S['PROJECT'])"
  Write-Host "+ gcloud $argLine" -ForegroundColor DarkGray
  $p = Start-Process -FilePath $gcloudCmd -ArgumentList $argLine -NoNewWindow -PassThru `
    -RedirectStandardOutput $out -RedirectStandardError $err
  for ($i = 0; $i -lt 60; $i++) {
    if (Test-LocalPort $port) { return [pscustomobject]@{ Process = $p; Port = $port } }
    if ($p.HasExited) { break }
    Start-Sleep -Seconds 1
  }
  Stop-ProcessTree $p
  $msg = if (Test-Path $err) { (Get-Content $err -Raw) } else { '' }
  throw "The IAP tunnel to port $RemotePort didn't open. gcloud said:`n$msg"
}

function Stop-IapTunnel($Tunnel) { if ($Tunnel) { Stop-ProcessTree $Tunnel.Process } }

# Creates the SSH key if needed and adds it to your OS Login profile; returns your POSIX user name.
function Initialize-OsLoginKey {
  $key = $S['SSH_KEY']
  if (-not (Test-Path -LiteralPath $key)) {
    Write-Step "Creating SSH key $key"
    New-Item -ItemType Directory -Force (Split-Path $key -Parent) | Out-Null
    & ssh-keygen -t ed25519 -f $key -C "psc-browser-tunnel"
    if ($LASTEXITCODE -ne 0) { throw 'ssh-keygen failed' }
  }
  $ttlNote = if ($S['OS_LOGIN_KEY_TTL']) { ", expires in $($S['OS_LOGIN_KEY_TTL'])" } else { '' }
  Write-Step "Adding $key.pub to your OS Login profile$ttlNote"
  $addArgs = @('compute', 'os-login', 'ssh-keys', 'add', "--key-file=$key.pub", '--format=none')
  if ($S['OS_LOGIN_KEY_TTL']) { $addArgs += "--ttl=$($S['OS_LOGIN_KEY_TTL'])" }
  & gcloud @addArgs
  if ($LASTEXITCODE -ne 0) { throw 'Adding the key to OS Login failed' }
  $osl = Get-GcloudJson compute os-login describe-profile
  $user = @($osl.posixAccounts | Where-Object { $_.primary }) | Select-Object -First 1
  if (-not $user) { $user = @($osl.posixAccounts) | Select-Object -First 1 }
  if (-not $user) { throw 'Your OS Login profile has no POSIX account' }
  return $user.username
}

# Writes the VM's host keys, published as guest attributes, to a known_hosts file of
# its own. Returns the StrictHostKeyChecking value to use.
function Initialize-KnownHosts {
  $dir = Join-Path $HOME '.psc-browser-tunnel'
  New-Item -ItemType Directory -Force $dir | Out-Null
  $file = Join-Path $dir "known_hosts-$($S['VM_NAME'])"
  $keys = Get-Gcloud compute instances get-guest-attributes $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] `
    --query-path=hostkeys/ '--format=value(key,value)'
  if ($keys) {
    $lines = @($keys | ForEach-Object { $k, $v = $_ -split "`t", 2; "$($S['VM_NAME']) $k $v" })
    [IO.File]::WriteAllLines($file, [string[]]$lines)
    Write-Ok "Host keys from the VM's guest attributes ($($lines.Count)); ssh checks them strictly"
    return 'yes'
  }
  Write-Caution "The VM publishes no host keys (enable-guest-attributes isn't TRUE); ssh accepts the first key it sees"
  return 'accept-new'
}

# ssh options for the VM through a tunnel from Start-IapTunnel; $Extra goes before the destination.
function Get-SshArgs([string]$User, [string]$Strict, $Tunnel, [string[]]$Extra = @()) {
  # ~ keeps the known_hosts path free of spaces, which ssh would split on.
  return @('-i', $S['SSH_KEY'], '-p', "$($Tunnel.Port)",
    '-o', "HostKeyAlias=$($S['VM_NAME'])",
    '-o', "UserKnownHostsFile=~/.psc-browser-tunnel/known_hosts-$($S['VM_NAME'])",
    '-o', "StrictHostKeyChecking=$Strict",
    '-o', 'IdentitiesOnly=yes', '-o', 'ConnectTimeout=20') + $Extra + @("$User@127.0.0.1")
}

# Runs a bash script on the VM over IAP and ssh, retrying while a new VM starts sshd
# (IAP answers 4003 until then). Returns ssh's exit code.
function Invoke-VmScript {
  param([string]$Script, [string]$User, [string]$Strict, [int]$Attempts = 1)
  # Sent base64-encoded, so no quoting has to survive three shells; CRs from a Windows checkout are dropped.
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Script -replace "`r", '')))
  $rc = 255
  for ($i = 1; $i -le $Attempts; $i++) {
    $tunnel = $null
    try {
      $tunnel = Start-IapTunnel -RemotePort 22
      & ssh @(Get-SshArgs $User $Strict $tunnel) "echo $b64 | base64 -d | bash" | Out-Host
      $rc = $LASTEXITCODE
    } catch {
      Write-Caution $_.Exception.Message
      $rc = 255
    } finally {
      Stop-IapTunnel $tunnel
    }
    if ($rc -ne 255) { break }
    if ($i -lt $Attempts) { Write-Caution "Attempt $i of $Attempts failed; the VM may still be starting. Retrying in 15 seconds"; Start-Sleep 15 }
  }
  return $rc
}

$S = Read-PscSettings

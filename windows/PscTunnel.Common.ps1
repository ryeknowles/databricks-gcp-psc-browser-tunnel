# Shared by the numbered scripts in this folder; dot-source it, don't run it.
#
# Settings come from one file, psc-browser-tunnel.env in the repository root (the
# same file psc-browser-tunnel.sh reads), or the file named by $env:CONFIG.
# Environment variables win over the file.

$script:SettingNames = @(
  'PROJECT', 'NETWORK_PROJECT', 'REGION', 'WORKSPACE_REGION', 'ZONE', 'NETWORK', 'SUBNET', 'WORKSPACE_URL',
  'VM_NAME', 'MACHINE_TYPE', 'IMAGE_FAMILY', 'IMAGE_PROJECT', 'KMS_KEY', 'TAG', 'FW_RULE', 'LABELS',
  'SOCKS_PORT', 'RDP_PORT', 'MODE', 'CHROME_PROFILE_DIR', 'GCLOUD_ACCOUNT', 'DRY_RUN',
  'SSH_KEY', 'OS_LOGIN_KEY_TTL', 'AUTO_STOP'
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
    AUTO_STOP        = '0'
  }
  foreach ($k in $defaults.Keys) {
    # OS_LOGIN_KEY_TTL= (empty) in the file means no expiry, so its default applies only when
    # it isn't set at all.
    if ($k -eq 'OS_LOGIN_KEY_TTL') { if (-not $s.ContainsKey($k)) { $s[$k] = $defaults[$k] } }
    elseif (-not $s[$k]) { $s[$k] = $defaults[$k] }
  }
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

# gcloud for reads: returns stdout, or $null when gcloud fails; its error line is then in
# $script:GcloudError. List commands exit 0 with "Some requests did not succeed" when, for
# example, a VPC Service Controls perimeter refuses them; that counts as a failure here.
$script:GcloudError = ''
function Invoke-GcloudRead([string[]]$GcloudArgs) {
  $errFile = [IO.Path]::GetTempFileName()
  try {
    $out = & gcloud @GcloudArgs 2>$errFile
    $code = $LASTEXITCODE
    $err = "$(Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)"
  } finally {
    Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
  }
  return (Complete-GcloudRead $code $out $err)
}

# What a gcloud read returns: its output, or $null when it failed, with its error line in
# $script:GcloudError.
function Complete-GcloudRead([int]$Code, $Out, [string]$Err) {
  if ($Code -ne 0 -or $Err -match 'Some requests did not succeed') {
    # Keep gcloud's own lines, not PowerShell's record of them (gcloud.ps1 prefixes the
    # first one with "python.exe : " and adds "At ...", "+ ..." lines) or its warnings.
    $lines = @($Err -split "`r?`n" | ForEach-Object { ($_.Trim() -replace '^[\w.]+ : ', '') -replace '^- ', '' } | Where-Object {
      $_ -and $_ -notmatch '^(WARNING:|At \S.*char:\d+|\+|CategoryInfo|FullyQualifiedErrorId)' })
    $script:GcloudError = ($lines -join ' ')
    return $null
  }
  return $Out
}

# gcloud reads that run side by side, since each gcloud call spends about a second starting:
# Start-GcloudRead starts one in the background, Receive-GcloudRead (or Receive-GcloudJson)
# waits for it and returns what Get-Gcloud (Get-GcloudJson) would. Receive every read you
# start, which also removes its temporary files. gcloud.cmd is safe here: it passes %* to
# Python with delayed expansion off, outside any ( ) block; an argument with & | < > ^
# would still upset cmd, so such a read runs at once, the usual way.
function Start-GcloudRead {
  $a = [string[]]@($args | ForEach-Object { "$_" })
  if (@($a | Where-Object { $_ -match '[&|<>^]' }).Count) {
    $out = Invoke-GcloudRead $a
    return [pscustomobject]@{ Done = $true; Out = $out; Error = $script:GcloudError }
  }
  $dir = Join-Path $env:TEMP 'psc-browser-tunnel'
  New-Item -ItemType Directory -Force $dir | Out-Null
  $id = [guid]::NewGuid().ToString('N')
  $outFile = Join-Path $dir "gcloud-$id.out"; $errFile = Join-Path $dir "gcloud-$id.err"
  $p = Start-Process -FilePath (Get-Command gcloud.cmd -ErrorAction Stop).Source -ArgumentList (Format-Args $a) `
    -NoNewWindow -PassThru -RedirectStandardOutput $outFile -RedirectStandardError $errFile
  $null = $p.Handle   # keeps the handle, so ExitCode is there after gcloud exits
  return [pscustomobject]@{ Done = $false; Process = $p; OutFile = $outFile; ErrFile = $errFile }
}

function Receive-GcloudRead($Read) {
  if ($Read.Done) { $script:GcloudError = $Read.Error; return $Read.Out }
  $Read.Process.WaitForExit()
  try {
    $out = @(Get-Content -LiteralPath $Read.OutFile -Encoding UTF8 -ErrorAction SilentlyContinue)
    $err = "$(Get-Content -LiteralPath $Read.ErrFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue)"
  } finally {
    Remove-Item -LiteralPath $Read.OutFile, $Read.ErrFile -Force -ErrorAction SilentlyContinue
  }
  $script:GcloudError = ''
  $r = Complete-GcloudRead $Read.Process.ExitCode $out $err
  if ($null -eq $r -or -not $r.Count) { return $null }
  return $r
}

function Receive-GcloudJson($Read) {
  $out = Receive-GcloudRead $Read
  if ($null -eq $out) { return $null }
  $text = ($out | Out-String)
  if (-not $text.Trim()) { return $null }
  return ($text | ConvertFrom-Json)
}

function Get-Gcloud { return (Invoke-GcloudRead $args) }

# gcloud's error with a pointer to the README when a VPC Service Controls perimeter caused it.
function Get-GcloudErrorHint {
  $e = $script:GcloudError
  if ($e -match 'vpcServiceControlsUniqueIdentifier|prohibited by organization') {
    return "$e (a VPC Service Controls perimeter blocks this call from here; see Troubleshooting in the README)"
  }
  return $e
}

# gcloud for reads that return JSON.
function Get-GcloudJson {
  $out = Invoke-GcloudRead (@($args) + '--format=json')
  if ($null -eq $out) { return $null }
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

# The account gcloud will use, read from its configuration files; asking gcloud takes
# a couple of seconds, so it's the fallback.
function Get-ActiveAccount {
  if ($env:CLOUDSDK_CORE_ACCOUNT) { return $env:CLOUDSDK_CORE_ACCOUNT }
  $dir = if ($env:CLOUDSDK_CONFIG) { $env:CLOUDSDK_CONFIG } else { Join-Path $env:APPDATA 'gcloud' }
  $name = if ($env:CLOUDSDK_ACTIVE_CONFIG_NAME) { $env:CLOUDSDK_ACTIVE_CONFIG_NAME }
    elseif (Test-Path -LiteralPath (Join-Path $dir 'active_config')) { (Get-Content -LiteralPath (Join-Path $dir 'active_config') -Raw).Trim() }
    else { 'default' }
  $file = Join-Path $dir "configurations\config_$name"
  if (Test-Path -LiteralPath $file) {
    $section = ''
    foreach ($l in Get-Content -LiteralPath $file) {
      if ($l -match '^\s*\[(.+)\]') { $section = $Matches[1] }
      elseif ($section -eq 'core' -and $l -match '^\s*account\s*=\s*(\S+)') { return $Matches[1] }
    }
  }
  return "$(Get-Gcloud config get-value account)".Trim()
}

function Show-Account {
  $acct = Get-ActiveAccount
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

# Whether something listens on the local port. Reads the listening sockets instead of
# connecting: a test connection to gcloud's port makes it open an IAP connection to the
# VM, which sshd logs as one that closed before the key exchange.
function Test-LocalPort([int]$Port) {
  return [bool]@([Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners() |
    Where-Object { $_.Port -eq $Port }).Count
}

# A free local port for gcloud's end of an IAP tunnel, from 20000-39999. Not one Windows
# hands out (port 0): those come from the range it also uses for outgoing connections, and
# one taken in the moment before gcloud binds it fails with "Local port [n] is not available".
function Get-FreeLocalPort {
  for ($i = 0; $i -lt 50; $i++) {
    $port = Get-Random -Minimum 20000 -Maximum 40000
    if (Test-LocalPort $port) { continue }
    # Binding it also skips ports that Windows reserves (netsh int ipv4 show excludedportrange).
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $port)
    try { $l.Start(); return $port } catch { continue } finally { $l.Stop() }
  }
  throw 'No free local port found in 20000-39999'
}

function Stop-ProcessTree($Process) {
  if ($Process -and -not $Process.HasExited) { & taskkill.exe /PID $Process.Id /T /F 2>$null | Out-Null }
}

# Forwards a free local port to the VM's <RemotePort> through IAP, in the background.
# Returns the gcloud process and the port; stop it with Stop-IapTunnel. -NoWait returns
# while gcloud is still loading (a few seconds); Wait-IapTunnel waits for it.
function Start-IapTunnel {
  param([int]$RemotePort, [switch]$NoWait)
  $port = Get-FreeLocalPort
  $gcloudCmd = (Get-Command gcloud.cmd -ErrorAction Stop).Source
  $logDir = Join-Path $env:TEMP 'psc-browser-tunnel'
  New-Item -ItemType Directory -Force $logDir | Out-Null
  $out = Join-Path $logDir "iap-$port.out.log"
  $err = Join-Path $logDir "iap-$port.err.log"
  $argLine = "compute start-iap-tunnel $($S['VM_NAME']) $RemotePort --local-host-port=127.0.0.1:$port --zone $($S['ZONE']) --project $($S['PROJECT'])"
  Write-Host "+ gcloud $argLine" -ForegroundColor DarkGray
  $p = Start-Process -FilePath $gcloudCmd -ArgumentList $argLine -NoNewWindow -PassThru `
    -RedirectStandardOutput $out -RedirectStandardError $err
  $t = [pscustomobject]@{ Process = $p; Port = $port; ErrLog = $err; RemotePort = $RemotePort }
  if (-not $NoWait) { Wait-IapTunnel $t }
  return $t
}

function Wait-IapTunnel($Tunnel) {
  for ($i = 0; $i -lt 120; $i++) {
    if (Test-LocalPort $Tunnel.Port) { return }
    if ($Tunnel.Process.HasExited) { break }
    Start-Sleep -Milliseconds 500
  }
  Stop-ProcessTree $Tunnel.Process
  $lines = if (Test-Path $Tunnel.ErrLog) { @(Get-Content $Tunnel.ErrLog | Where-Object { $_.Trim() }) } else { @() }
  # gcloud's own error line is enough; 4003 means the VM's port 22 doesn't answer (yet).
  $errLines = @($lines | Where-Object { $_ -match '^ERROR' })
  $msg = if ($errLines) { $errLines -join "`n" } else { $lines -join "`n" }
  throw "The IAP tunnel to port $($Tunnel.RemotePort) didn't open: $msg"
}

function Stop-IapTunnel($Tunnel) { if ($Tunnel) { Stop-ProcessTree $Tunnel.Process } }

function Get-StateDir {
  $dir = Join-Path $HOME '.psc-browser-tunnel'
  New-Item -ItemType Directory -Force $dir | Out-Null
  return $dir
}

function ConvertFrom-Ttl([string]$Ttl) {
  # gcloud durations such as 1d, 12h, 1h30m; $null when it can't tell.
  if (-not $Ttl) { return $null }
  $total = [TimeSpan]::Zero; $rest = $Ttl.ToLower()
  foreach ($m in [regex]::Matches($rest, '(\d+)([dhms])')) {
    $n = [int]$m.Groups[1].Value
    $total += switch ($m.Groups[2].Value) { 'd' { [TimeSpan]::FromDays($n) } 'h' { [TimeSpan]::FromHours($n) } 'm' { [TimeSpan]::FromMinutes($n) } 's' { [TimeSpan]::FromSeconds($n) } }
    $rest = $rest.Replace($m.Value, '')
  }
  if ($rest.Trim() -or $total -eq [TimeSpan]::Zero) { return $null }
  return $total
}

# Creates the SSH key if needed and adds it to your OS Login profile, or renews it there;
# returns your POSIX user name. That happens only when the key has less than an hour left (or
# with -Force), which saves two gcloud calls, about five seconds, on most runs.
function Initialize-OsLoginKey {
  param([switch]$Force)
  $key = $S['SSH_KEY']
  if (-not (Test-Path -LiteralPath $key)) {
    Write-Step "Creating SSH key $key"
    New-Item -ItemType Directory -Force (Split-Path $key -Parent) | Out-Null
    # Not `& ssh-keygen`: its output would join this function's return value, so the user
    # name became the key art plus the name. Start-Process keeps the console for the prompt.
    $kg = Start-Process ssh-keygen -ArgumentList "-t ed25519 -f `"$key`" -C psc-browser-tunnel" -NoNewWindow -Wait -PassThru
    if ($kg.ExitCode -ne 0) { throw 'ssh-keygen failed' }
  }
  $pub = (Get-Content -LiteralPath "$key.pub" -Raw).Trim()
  $account = Get-ActiveAccount
  $cacheFile = Join-Path (Get-StateDir) 'oslogin.json'
  if (-not $Force -and (Test-Path -LiteralPath $cacheFile)) {
    try {
      $c = Get-Content -LiteralPath $cacheFile -Raw | ConvertFrom-Json
      $left = if ($c.Expires) { [datetime]::Parse($c.Expires).ToUniversalTime() - [datetime]::UtcNow } else { [TimeSpan]::MaxValue }
      if ($c.Account -eq $account -and $c.Key -eq $pub -and $c.User -and $left -gt [TimeSpan]::FromHours(1)) {
        Write-Ok "OS Login key already in your profile (user $($c.User))"
        return $c.User
      }
    } catch { }
  }
  $ttlNote = if ($S['OS_LOGIN_KEY_TTL']) { ", expires in $($S['OS_LOGIN_KEY_TTL'])" } else { '' }
  # Adding a key that's already in the profile leaves its expiry as it was (tested on macOS
  # and Windows, 2026-12-14); `ssh-keys update --ttl` renews it. So read the profile first.
  # --project: OS Login checks the call against a project, and gcloud's default one may be in
  # another organization.
  $osl = Get-GcloudJson compute os-login describe-profile --project $S['PROJECT']
  $keyBody = @($pub -split '\s+')[1]
  $present = $false
  $profileKeys = Get-Prop $osl 'sshPublicKeys'
  if ($profileKeys -and $keyBody) {
    foreach ($p in $profileKeys.PSObject.Properties) { if ("$(Get-Prop $p.Value 'key')".Contains($keyBody)) { $present = $true } }
  }
  if ($present) {
    if ($S['OS_LOGIN_KEY_TTL']) {
      Write-Step "Renewing $key.pub in your OS Login profile$ttlNote"
      & gcloud compute os-login ssh-keys update "--key-file=$key.pub" --project $S['PROJECT'] "--ttl=$($S['OS_LOGIN_KEY_TTL'])" --format=none
      if ($LASTEXITCODE -ne 0) { throw 'Renewing the key in OS Login failed' }
    }
  } else {
    Write-Step "Adding $key.pub to your OS Login profile$ttlNote"
    $addArgs = @('compute', 'os-login', 'ssh-keys', 'add', "--key-file=$key.pub", '--project', $S['PROJECT'], '--format=none')
    if ($S['OS_LOGIN_KEY_TTL']) { $addArgs += "--ttl=$($S['OS_LOGIN_KEY_TTL'])" }
    & gcloud @addArgs
    if ($LASTEXITCODE -ne 0) { throw 'Adding the key to OS Login failed' }
    if (-not (Get-Prop $osl 'posixAccounts')) { $osl = Get-GcloudJson compute os-login describe-profile --project $S['PROJECT'] }
  }
  $user = @($osl.posixAccounts | Where-Object { $_.primary }) | Select-Object -First 1
  if (-not $user) { $user = @($osl.posixAccounts) | Select-Object -First 1 }
  if (-not $user) { throw 'Your OS Login profile has no POSIX account' }
  $ttl = ConvertFrom-Ttl $S['OS_LOGIN_KEY_TTL']
  $expires = if ($ttl) { ([datetime]::UtcNow + $ttl).ToString('o') } elseif ($S['OS_LOGIN_KEY_TTL']) { [datetime]::UtcNow.ToString('o') } else { $null }
  @{ Account = $account; Key = $pub; User = $user.username; Expires = $expires } | ConvertTo-Json | Set-Content -LiteralPath $cacheFile -Encoding ASCII
  return $user.username
}

# Writes the VM's host keys, published as guest attributes, to a known_hosts file of
# its own. Returns the StrictHostKeyChecking value to use. -PreferCache uses the file
# from an earlier run when there is one.
function Initialize-KnownHosts {
  param([switch]$PreferCache)
  $file = Join-Path (Get-StateDir) "known_hosts-$($S['VM_NAME'])"
  # The keys only change when the VM is created again; a failed connection fetches them again.
  if ($PreferCache -and (Test-Path -LiteralPath $file) -and (Get-Item -LiteralPath $file).Length) {
    Write-Ok 'Host keys from an earlier run; ssh checks them strictly'
    return 'yes'
  }
  $keys = Get-Gcloud compute instances get-guest-attributes $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] `
    --query-path=hostkeys/ '--format=value(key,value)'
  if (-not $keys) {
    # A VM that has just been created publishes its keys once the guest agent is up.
    $vm = Get-GcloudJson compute instances describe $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT']
    $ga = @(Get-Prop (Get-Prop $vm 'metadata') 'items' | Where-Object { $_.key -eq 'enable-guest-attributes' }) | Select-Object -First 1
    if ($ga -and "$($ga.value)" -match '^(?i)true$') {
      Write-Host '  (waiting for the VM to publish its host keys; it is still starting)' -ForegroundColor DarkGray
      for ($i = 0; $i -lt 24 -and -not $keys; $i++) {
        Start-Sleep 5
        $keys = Get-Gcloud compute instances get-guest-attributes $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] `
          --query-path=hostkeys/ '--format=value(key,value)'
      }
    }
  }
  if ($keys) {
    $lines = @($keys | ForEach-Object { $k, $v = $_ -split "`t", 2; "$($S['VM_NAME']) $k $v" })
    [IO.File]::WriteAllLines($file, [string[]]$lines)
    Write-Ok "Host keys from the VM's guest attributes ($($lines.Count)); ssh checks them strictly"
    return 'yes'
  }
  Write-Caution "The VM publishes no host keys (enable-guest-attributes isn't TRUE, or the guest agent isn't running); ssh accepts the first key it sees"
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
# (IAP answers 4003 until then). Returns ssh's exit code. -Tunnel: one started earlier
# with Start-IapTunnel -NoWait, used for the first attempt while it's still running.
function Invoke-VmScript {
  param([string]$Script, [string]$User, [string]$Strict, [int]$Attempts = 1, $Tunnel)
  # Sent base64-encoded, so no quoting has to survive three shells; CRs from a Windows checkout are dropped.
  $b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Script -replace "`r", '')))
  $rc = 255
  $portTaken = $false
  for ($i = 1; $i -le $Attempts; $i++) {
    $open = $null   # not $tunnel: names ignore case, so that would clear -Tunnel
    try {
      if ($i -eq 1 -and $Tunnel -and -not $Tunnel.Process.HasExited) { $open = $Tunnel; Wait-IapTunnel $open }
      else { Stop-IapTunnel $Tunnel; $open = Start-IapTunnel -RemotePort 22 }
      & ssh @(Get-SshArgs $User $Strict $open) "echo $b64 | base64 -d | bash" | Out-Host
      $rc = $LASTEXITCODE
    } catch {
      Write-Caution $_.Exception.Message
      $portTaken = $_.Exception.Message -match 'Local port \[\d+\] is not available'
      $rc = 255
    } finally {
      Stop-IapTunnel $open
    }
    if ($rc -ne 255) { break }
    if ($i -lt $Attempts) {
      if ($portTaken) { Write-Caution "Attempt $i of $Attempts failed: the local port was taken. Retrying with another"; continue }
      Write-Caution "Attempt $i of $Attempts failed; the VM may still be starting. Retrying in 15 seconds"; Start-Sleep 15
    }
  }
  return $rc
}

# The VM's status (RUNNING, TERMINATED, ...), or $null when it doesn't exist.
function Get-VmStatus {
  $st = Get-Gcloud compute instances describe $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] '--format=value(status)'
  if ($st) { return "$st".Trim() } else { return $null }
}

# Starts the VM if it's stopped or suspended, and waits until it runs. Returns $true if it
# had to start it.
function Start-JumpVm {
  $st = Get-VmStatus
  if (-not $st) { throw "VM $($S['VM_NAME']) doesn't exist in $($S['PROJECT']), $($S['ZONE']). Create it with .\psc.cmd setup or .\windows\1-New-JumpVm.ps1" }
  if ($st -eq 'RUNNING') { return $false }
  # A VM that's still stopping (right after an AUTO_STOP close, for example) or suspending
  # never turns RUNNING by itself: wait for it to settle, then start or resume it.
  $deadline = (Get-Date).AddMinutes(3); $said = ''
  while ($st -notin 'RUNNING', 'TERMINATED', 'STOPPED', 'SUSPENDED' -and (Get-Date) -lt $deadline) {
    if ($said -ne $st) { Write-Step "$($S['VM_NAME']) is $st; waiting"; $said = $st }
    Start-Sleep 3
    $st = Get-VmStatus
  }
  if ($st -in 'TERMINATED', 'STOPPED') {
    Write-Step "Starting $($S['VM_NAME']) (it was stopped)"
    Invoke-GcloudChange compute instances start $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] --quiet
  } elseif ($st -eq 'SUSPENDED') {
    Write-Step "Resuming $($S['VM_NAME'])"
    Invoke-GcloudChange compute instances resume $S['VM_NAME'] --zone $S['ZONE'] --project $S['PROJECT'] --quiet
  } elseif ($st -ne 'RUNNING') {
    throw "VM $($S['VM_NAME']) is still $st after 3 minutes"
  }
  return $true
}

# The tunnel that 5-Start-Tunnel.ps1 keeps open, from its state file; $null when there's
# none (a file left by a tunnel that's gone is removed).
function Get-TunnelStateFile { Join-Path (Get-StateDir) "tunnel-$($S['VM_NAME']).json" }
function Get-TunnelState {
  $f = Get-TunnelStateFile
  if (-not (Test-Path -LiteralPath $f)) { return $null }
  try { $st = Get-Content -LiteralPath $f -Raw | ConvertFrom-Json } catch { $st = $null }
  $host_ = if ($st) { Get-Process -Id $st.HostPid -ErrorAction SilentlyContinue }
  if (-not $host_ -or $host_.StartTime.ToString('o') -ne $st.HostStarted) {
    Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue
    return $null
  }
  return $st
}

# The main process of the Chrome that uses the tunnel's profile, if it's running.
function Get-TunnelChrome {
  $dir = $S['CHROME_PROFILE_DIR']
  @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains($dir) -and $_.CommandLine -notmatch '--type=' })
}

# Closes the tunnel's Chrome, whose proxy is gone once the tunnel closes. Its windows are
# closed one at a time, as their close buttons do (taskkill without /F reported success and
# left Chrome running); whatever is left after 10 seconds is ended.
function Close-TunnelChrome {
  if (-not @(Get-TunnelChrome).Count) { return }
  $deadline = (Get-Date).AddSeconds(10)
  while ((Get-Date) -lt $deadline) {
    $main = @(Get-TunnelChrome)
    if (-not $main.Count) { break }
    foreach ($m in $main) {
      $p = Get-Process -Id $m.ProcessId -ErrorAction SilentlyContinue
      if ($p -and $p.MainWindowHandle -ne 0) { [void]$p.CloseMainWindow() }
    }
    Start-Sleep -Milliseconds 500
  }
  foreach ($m in @(Get-TunnelChrome)) { & taskkill.exe /PID $m.ProcessId /T /F 2>$null | Out-Null }
  Write-Step "Closed the tunnel's Chrome"
}

# Sets KEY=value lines in the settings file. Other lines, comments and line endings stay;
# a commented-out "# KEY=" line is used for a key that isn't set; the old file is kept as
# .bak. A new file gets the template's optional settings, commented out.
function Write-SettingsFile {
  param([System.Collections.IDictionary]$Values, [string]$Header)
  $target = $S['CONFIG_FILE']
  if (Test-Path -LiteralPath $target) {
    $raw = [IO.File]::ReadAllText($target)
    $nl = if ($raw -match "`r`n") { "`r`n" } else { "`n" }
    Copy-Item -LiteralPath $target "$target.bak" -Force
    $lines = New-Object System.Collections.Generic.List[string]
    @(Get-Content -LiteralPath $target) | ForEach-Object { $lines.Add($_) }
    foreach ($k in $Values.Keys) {
      $at = -1
      for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match "^\s*$k=") { $at = $i; break } }
      if ($at -lt 0) { for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match "^\s*#\s*$k=") { $at = $i; break } } }
      $comment = if ($at -ge 0 -and $lines[$at] -match '\S(\s+#.*)$') { $Matches[1] } else { '' }
      if ($at -ge 0) { $lines[$at] = "$k=$($Values[$k])$comment" } else { $lines.Add("$k=$($Values[$k])") }
    }
    [IO.File]::WriteAllText($target, (($lines -join $nl) + $nl))
    Write-Ok "Updated $target (the old file is $target.bak)"
  } else {
    $lines = @()
    if ($Header) { $lines += $Header }
    $lines += @($Values.Keys | ForEach-Object { "$_=$($Values[$_])" })
    $example = Join-Path (Split-Path $PSScriptRoot -Parent) 'psc-browser-tunnel.env.example'
    if (Test-Path -LiteralPath $example) {
      $tmpl = @(Get-Content -LiteralPath $example)
      $from = [array]::IndexOf($tmpl, '# Optional')
      if ($from -ge 0) { $lines += @('') + @($tmpl[$from..($tmpl.Count - 1)] | Where-Object { $_ -notmatch "^#\s*($(@($Values.Keys) -join '|'))=" }) }
    }
    [IO.File]::WriteAllLines($target, [string[]]$lines)
    Write-Ok "Wrote $target"
  }
}

$S = Read-PscSettings

# One command for the Windows scripts; run it through psc.cmd in the repository root, which
# needs no execution policy change. Double-clicking psc.cmd runs setup the first time and
# opens the tunnel after that.
#
#   .\psc.cmd setup       first run: settings (a complete file is used as it is), roles, VM, checks;
#                         then offers a shortcut and opens the tunnel
#   .\psc.cmd             open the tunnel (setup when there are no settings yet)
#   .\psc.cmd stop        close the tunnel open in another window
#   .\psc.cmd status      settings file, VM, tunnel and Chrome
#   .\psc.cmd check       the firewall, roles and workspace checks (2, 3 and 4)
#   .\psc.cmd path        where the traffic goes, while the tunnel is open (6)
#   .\psc.cmd shortcut    a Desktop and Start menu shortcut that opens the tunnel
#   .\psc.cmd remove      delete the VM and the firewall rule (7)
#   .\psc.cmd settings    find the settings again (0)
#
# Arguments after the command go to the script, for example .\psc.cmd start -NoBrowser.

param(
  [Parameter(Position = 0)][string]$Command = '',
  [Parameter(Position = 1, ValueFromRemainingArguments = $true)][string[]]$Rest = @()
)

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
$root = Split-Path $PSScriptRoot -Parent
$interactive = [Environment]::UserInteractive -and -not (@([Environment]::GetCommandLineArgs()) -match '^-NonI')
# The scripts someone who uses an existing VM runs: 3-Test-Iam.ps1 checks these for setup and check.
$useScripts = '2,4,5,6'

# Each step runs in a PowerShell of its own, so it reads the settings afresh and its exit
# code is its own.
function Invoke-Step([string]$Script, [string[]]$Arguments = @()) {
  $path = Join-Path $PSScriptRoot $Script
  # Start-Process -Wait keeps the console for the step, so its prompts and colors work, and
  # nothing it prints ends up in this function's return value.
  $all = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $path) + @($Arguments | Where-Object { $_ })
  $p = Start-Process -FilePath (Join-Path $PSHOME 'powershell.exe') -ArgumentList (Format-Args $all) -NoNewWindow -Wait -PassThru
  return [int]$p.ExitCode
}

function Read-YesNo([string]$Prompt, [bool]$Default = $true) {
  if (-not $interactive) { return $Default }
  $hint = if ($Default) { '[Y/n]' } else { '[y/N]' }
  $a = Read-Host "$Prompt $hint"
  if (-not $a) { return $Default }
  return ($a -match '^\s*y')
}

function New-TunnelShortcut {
  $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
  $script = Join-Path $PSScriptRoot '5-Start-Tunnel.ps1'
  $argLine = "-NoProfile -ExecutionPolicy Bypass -File `"$script`" -PauseOnError"
  if ($env:CONFIG) {
    $argLine = "-NoProfile -ExecutionPolicy Bypass -Command `"`$env:CONFIG='$($env:CONFIG)'; & '$script' -PauseOnError`""
  }
  $chrome = @('HKCU:', 'HKLM:') | ForEach-Object { "$_\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe" } |
    Where-Object { Test-Path $_ } | ForEach-Object { (Get-ItemProperty $_).'(default)' } | Select-Object -First 1
  $name = "Databricks via $($S['VM_NAME']).lnk"
  $shell = New-Object -ComObject WScript.Shell
  foreach ($dir in [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('Programs')) {
    $lnk = $shell.CreateShortcut((Join-Path $dir $name))
    $lnk.TargetPath = $ps
    $lnk.Arguments = $argLine
    $lnk.WorkingDirectory = $root
    $lnk.Description = "Opens $($S['WORKSPACE_URL']) through the PSC browser tunnel"
    if ($chrome) { $lnk.IconLocation = "$chrome,0" }
    $lnk.Save()
    Write-Ok "Shortcut: $(Join-Path $dir $name)"
  }
}

function Show-Status {
  Write-Step 'Settings'
  if (Test-Path -LiteralPath $S['CONFIG_FILE']) { Write-Ok $S['CONFIG_FILE'] } else { Write-Bad "No settings file at $($S['CONFIG_FILE']); run .\psc.cmd setup"; return }
  "  Workspace  $($S['WORKSPACE_URL'])"
  "  VM         $($S['VM_NAME']) in $($S['PROJECT']), $($S['ZONE'])"
  "  Mode       $($S['MODE']), SOCKS port $($S['SOCKS_PORT']), AUTO_STOP=$($S['AUTO_STOP'])"
  Show-Account | Out-Null
  Write-Step 'VM'
  $st = Get-VmStatus
  if (-not $st) { Write-Caution "Doesn't exist (or you can't see it); .\psc.cmd setup creates it" }
  elseif ($st -eq 'RUNNING') { Write-Ok 'RUNNING' }
  else { Write-Ok "$st; opening the tunnel starts it" }
  Write-Step 'Tunnel'
  $t = Get-TunnelState
  if ($t) { Write-Ok "Open on 127.0.0.1:$($t.Socks) since $($t.Started), mode $($t.Mode) (PowerShell process $($t.HostPid))" }
  else { '  Not open' }
  $c = Get-TunnelChrome
  if ($c) { Write-Ok "The tunnel's Chrome is running (process $($c[0].ProcessId))" } else { "  The tunnel's Chrome isn't running" }
}

function Stop-Tunnel {
  $t = Get-TunnelState
  if (-not $t) { Write-Ok 'No tunnel is open'; return }
  $file = Get-TunnelStateFile
  Set-Content -LiteralPath "$file.stop" -Value (Get-Date -Format o)
  Write-Step "Asking the tunnel (PowerShell process $($t.HostPid)) to close"
  for ($i = 0; $i -lt 20 -and (Test-Path -LiteralPath $file); $i++) { Start-Sleep -Milliseconds 500 }
  if (Test-Path -LiteralPath $file) {
    Write-Caution "It didn't answer; ending process $($t.HostPid) and what it started"
    & taskkill.exe /PID $t.HostPid /T /F 2>$null | Out-Null
    Remove-Item -LiteralPath $file, "$file.stop" -Force -ErrorAction SilentlyContinue
    Close-TunnelChrome
  }
  Write-Ok 'Tunnel closed'
}

function Invoke-Setup {
  Write-Step 'Setup 1 of 5: settings'
  # -UseFile: a settings file that already has every required setting, typed by hand or found
  # before, is offered as it is, and in place of a search that fails.
  if ((Invoke-Step '0-Find-Settings.ps1' (@($Rest) + '-UseFile')) -ne 0) { return 1 }
  # 0-Find-Settings may have written the file; read it again.
  $script:S = Read-PscSettings
  if (-not (Test-Path -LiteralPath $S['CONFIG_FILE'])) { Write-Bad 'No settings file was written; setup stops here'; return 1 }

  Write-Step 'Setup 2 of 5: your roles'
  # Once the VM exists, setup doesn't create it, so it checks only what using it needs.
  $st = Get-VmStatus
  $iamArgs = @()
  if ($st) {
    Write-Host "  $($S['VM_NAME']) already exists, so this checks the roles for using it, not for creating it" -ForegroundColor DarkGray
    $iamArgs = @('-Scripts', $useScripts)
  }
  if ((Invoke-Step '3-Test-Iam.ps1' $iamArgs) -ne 0) {
    Write-Bad 'Grant the roles above (or ask someone who can), then run .\psc.cmd setup again'
    return 1
  }

  Write-Step 'Setup 3 of 5: the jump VM'
  if ($st) { Write-Ok "$($S['VM_NAME']) already exists ($st)" }
  else {
    if (-not (Read-YesNo "Create $($S['VM_NAME']) in $($S['PROJECT']) and its firewall rule? It costs about `$13 a month while it runs")) { return 1 }
    if ((Invoke-Step '1-New-JumpVm.ps1') -ne 0) { return 1 }
  }

  Write-Step 'Setup 4 of 5: checks'
  if ((Invoke-Step '2-Test-Firewall.ps1') -ne 0) { Write-Bad 'Fix the firewall findings above, then run .\psc.cmd setup again'; return 1 }
  if ((Invoke-Step '4-Test-Workspace.ps1') -ne 0) { Write-Bad 'The VM cannot reach the workspace through the endpoint; see Troubleshooting in the README'; return 1 }

  Write-Step 'Setup 5 of 5: convenience'
  $file = @(Get-Content -LiteralPath $S['CONFIG_FILE'])
  if (-not ($file -match '^\s*AUTO_STOP=')) {
    $auto = Read-YesNo 'Stop the VM whenever you close the tunnel? It then costs under $1 a month instead of about $13, and opening the tunnel takes about 40 seconds longer' $false
    Write-SettingsFile -Values ([ordered]@{ AUTO_STOP = $(if ($auto) { '1' } else { '0' }) })
    $script:S = Read-PscSettings
  }
  if (Read-YesNo 'Add a Desktop and Start menu shortcut that opens the workspace through the tunnel?') { New-TunnelShortcut }
  Write-Ok 'Setup done. Next time, use the shortcut or .\psc.cmd'
  if (Read-YesNo 'Open the tunnel now?') { return (Invoke-Step '5-Start-Tunnel.ps1') }
  return 0
}

if (-not $Command) {
  $Command = if (Test-Path -LiteralPath $S['CONFIG_FILE']) { 'start' } else { 'setup' }
}
$rc = 0
switch ($Command.ToLower()) {
  'setup'    { $rc = Invoke-Setup }
  'start'    { $rc = Invoke-Step '5-Start-Tunnel.ps1' $Rest }
  'open'     { $rc = Invoke-Step '5-Start-Tunnel.ps1' $Rest }
  'stop'     { Stop-Tunnel }
  'close'    { Stop-Tunnel }
  'status'   { Show-Status }
  'check'    {
    if ((Invoke-Step '2-Test-Firewall.ps1') -ne 0) { $rc = 1 }
    # The roles for using the VM; 3-Test-Iam.ps1 on its own also checks creating and deleting it.
    if ((Invoke-Step '3-Test-Iam.ps1' @('-Scripts', $useScripts)) -ne 0) { $rc = 1 }
    if ((Invoke-Step '4-Test-Workspace.ps1') -ne 0) { $rc = 1 }
    if ($rc) { Write-Bad 'Some checks failed; see above' } else { Write-Ok 'All checks passed' }
  }
  'path'     { $rc = Invoke-Step '6-Test-TrafficPath.ps1' $Rest }
  'shortcut' { New-TunnelShortcut }
  'remove'   { $rc = Invoke-Step '7-Remove-JumpVm.ps1' $Rest }
  'settings' { $rc = Invoke-Step '0-Find-Settings.ps1' $Rest }
  default    {
    Get-Content -LiteralPath $MyInvocation.MyCommand.Path | Select-Object -Skip 4 -First 12 | ForEach-Object { $_ -replace '^# ?', '' }
    if ($Command -notin 'help', '-h', '/?', '--help') { $rc = 1 }
  }
}
exit $rc

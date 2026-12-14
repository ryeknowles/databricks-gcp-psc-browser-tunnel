# Step 4: from the VM, resolve the workspace names and call the workspace over HTTPS.
# The workspace URL, the dp- URL and the psc-auth name should return the inbound
# endpoint's IP. Adds your SSH key to your OS Login profile (OS_LOGIN_KEY_TTL).
#
#   .\windows\4-Test-Workspace.ps1

. (Join-Path $PSScriptRoot 'PscTunnel.Common.ps1')
Assert-Settings PROJECT, ZONE, WORKSPACE_REGION
Show-Account | Out-Null
$h = Get-WorkspaceHost
$user = Initialize-OsLoginKey
Write-Ok "OS Login user $user"
$strict = Initialize-KnownHosts

$r = $S['WORKSPACE_REGION']
$remote = @"
for n in $h dp-$h $r.psc-auth.gcp.databricks.com $r.psc.gcp.databricks.com accounts.gcp.databricks.com; do
  ip=`$(getent hosts "`$n" | awk '{print `$1}' | head -1)
  printf '  %-58s %s\n' "`$n" "`${ip:-does not resolve}"
done
echo
curl -sS -o /dev/null --max-time 20 -w '  HTTPS https://$h/ -> %{http_code} from %{remote_ip}\n' https://$h/ || echo '  HTTPS call failed (check egress firewall rules and the endpoint status)'
"@
# Sent base64-encoded, so no quoting survives three shells; CRs from a Windows checkout are dropped.
$b64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($remote -replace "`r", '')))

Write-Step "Resolving from $($S['VM_NAME']) (the workspace names should return the inbound endpoint IP)"
# A new VM takes about a minute to start sshd; until then IAP answers 4003.
$rc = 255
for ($i = 1; $i -le 6; $i++) {
  $tunnel = $null
  try {
    $tunnel = Start-IapTunnel -RemotePort 22 -LocalPort ([int]$S['IAP_SSH_PORT'])
    & ssh @(Get-SshArgs $user $strict) "echo $b64 | base64 -d | bash"
    $rc = $LASTEXITCODE
  } catch {
    Write-Caution $_.Exception.Message
    $rc = 255
  } finally {
    Stop-ProcessTree $tunnel
  }
  if ($rc -ne 255) { break }
  if ($i -lt 6) { Write-Caution "Attempt $i of 6 failed; the VM may still be starting. Retrying in 15 seconds"; Start-Sleep 15 }
}
if ($rc -ne 0) { Write-Bad "ssh exited with $rc"; exit $rc }
Write-Step 'Next: .\windows\5-Start-Tunnel.ps1'

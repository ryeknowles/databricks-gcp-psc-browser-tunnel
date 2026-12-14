#!/usr/bin/env bash
# psc-browser-tunnel.sh
#
# A Linux jump VM in the transit VPC, reached through IAP, so a local browser can
# open a Databricks on Google Cloud workspace over its inbound (front-end) Private
# Service Connect endpoint.
#
# How it works: `gcloud compute ssh --tunnel-through-iap` reaches the VM over IAP
# TCP forwarding (no external IP), and SSH dynamic forwarding (-D) gives a local
# SOCKS5 proxy. Chrome hands hostnames to a SOCKS5 proxy unresolved, so the VM
# resolves the workspace names through the transit VPC's Cloud DNS private zone
# and connects to the inbound endpoint. The VM needs no service account and no
# extra packages for this.
#
# Commands:
#   up      Enable the APIs, create the IAP firewall rule (tcp:22 and tcp:3389) and the VM
#   check   From the VM: resolve the workspace names and call the workspace over HTTPS
#   tunnel  Open the SOCKS tunnel and start a separate Chrome profile that uses it (Ctrl-C closes it)
#   rdp     Forward localhost:3389 to the VM's port 3389 through IAP
#   down    Delete the VM and the firewall rule (gcloud asks before each delete)
#
# Settings come from the file named by CONFIG (default: psc-browser-tunnel.env next
# to this script; see the .env.example) and from environment variables, which win
# over the file. DRY_RUN=1 prints the gcloud commands instead of running them.
#
# Browser modes (MODE, for `tunnel`):
#   split (default)  Only the workspace URL, the dp- URL and <region>.psc-auth.gcp.databricks.com
#                    go through the VM; everything else, including accounts.gcp.databricks.com
#                    and the identity provider, goes direct from the laptop. This matches a
#                    corporate network whose DNS sends only the workspace names to the endpoint.
#   all              Everything from that Chrome window goes through the VM, as for a browser
#                    inside the transit VPC. Unless the gcp.databricks.com private zone has an
#                    accounts.gcp.databricks.com record (private access to account-level
#                    resources, Beta), unified login stops at that redirect. Identity provider
#                    pages need outbound access from the VM, for example Cloud NAT. In testing,
#                    accounts.google.com answered through Private Google Access without NAT and
#                    login.microsoftonline.com didn't.
#
# Roles:
#   up, down
#           roles/compute.instanceAdmin.v1 and roles/serviceusage.serviceUsageAdmin on PROJECT;
#           roles/compute.securityAdmin on NETWORK_PROJECT for the firewall rule;
#           roles/compute.networkUser on the subnet when it's in a Shared VPC host project.
#   check, tunnel, rdp
#           roles/iap.tunnelResourceAccessor and roles/compute.osAdminLogin (or osLogin) on PROJECT.
#           Users from outside the project's organization also need
#           roles/compute.osLoginExternalUser on that organization.
#
# Org policies this script already meets: no external IP (compute.vmExternalIpAccess),
# Shielded VM (compute.requireShieldedVm), OS Login (compute.requireOsLogin). For
# others: KMS_KEY for CMEK (gcp.restrictNonCmekServices), IMAGE_PROJECT and
# IMAGE_FAMILY for compute.trustedImageProjects, and a REGION allowed by
# gcp.resourceLocations.
#
# RDP: the firewall rule opens 3389 from IAP, but a Linux VM has no RDP server by
# default. xrdp and a desktop need package access from the VM (Cloud NAT or a
# mirror). For a Windows Server VM instead, set IMAGE_PROJECT=windows-cloud,
# IMAGE_FAMILY=windows-2022 and a larger MACHINE_TYPE, create a login with
# `gcloud compute reset-windows-password`, then use `rdp` and a browser on the VM.
# That browser is inside the transit VPC, so sign-in behaves as in `all` mode.
# Windows VMs don't use OS Login, and `check` and `tunnel` use SSH, so they won't
# work there.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CONFIG=${CONFIG:-$SCRIPT_DIR/psc-browser-tunnel.env}
SETTINGS="PROJECT NETWORK_PROJECT REGION WORKSPACE_REGION ZONE NETWORK SUBNET WORKSPACE_URL
  VM_NAME MACHINE_TYPE IMAGE_FAMILY IMAGE_PROJECT KMS_KEY TAG FW_RULE SOCKS_PORT RDP_PORT
  MODE CHROME_PROFILE_DIR LABELS GCLOUD_ACCOUNT DRY_RUN"
# Environment values win over the settings file: save them, read the file, restore them.
env_set=""
for v in $SETTINGS; do
  if eval "[ -n \"\${$v+x}\" ]"; then env_set="$env_set $v"; eval "_env_$v=\${$v}"; fi
done
# shellcheck disable=SC1090
if [ -f "$CONFIG" ]; then . "$CONFIG"; fi
for v in $env_set; do eval "$v=\${_env_$v}"; done

PROJECT=${PROJECT:-}
NETWORK_PROJECT=${NETWORK_PROJECT:-$PROJECT}
REGION=${REGION:-}
WORKSPACE_REGION=${WORKSPACE_REGION:-$REGION}
ZONE=${ZONE:-${REGION:+$REGION-b}}
NETWORK=${NETWORK:-}
SUBNET=${SUBNET:-}
WORKSPACE_URL=${WORKSPACE_URL:-}
VM_NAME=${VM_NAME:-psc-jump-vm}
MACHINE_TYPE=${MACHINE_TYPE:-e2-small}
IMAGE_FAMILY=${IMAGE_FAMILY:-debian-12}
IMAGE_PROJECT=${IMAGE_PROJECT:-debian-cloud}
KMS_KEY=${KMS_KEY:-}
TAG=${TAG:-iap-jump}
FW_RULE=${FW_RULE:-allow-iap-ingress-22-3389}
IAP_RANGE=35.235.240.0/20
SOCKS_PORT=${SOCKS_PORT:-1080}
RDP_PORT=${RDP_PORT:-3389}
MODE=${MODE:-split}
CHROME_PROFILE_DIR=${CHROME_PROFILE_DIR:-$HOME/.psc-browser-tunnel/chrome-$VM_NAME}
LABELS=${LABELS:-purpose=psc-jump}
GCLOUD_ACCOUNT=${GCLOUD_ACCOUNT:-}
DRY_RUN=${DRY_RUN:-0}

# Run every gcloud call as this account without changing the active configuration.
[ -n "$GCLOUD_ACCOUNT" ] && export CLOUDSDK_CORE_ACCOUNT="$GCLOUD_ACCOUNT"

die() { echo "error: $*" >&2; exit 1; }
say() { echo "==> $*"; }

run() {
  if [ "$DRY_RUN" = 1 ]; then
    printf '+'; printf ' %q' "$@"; echo
  else
    "$@"
  fi
}

need() {
  local v
  for v in "$@"; do
    [ -n "${!v:-}" ] || die "$v is not set (environment or $CONFIG)"
  done
}

ws_host() {
  need WORKSPACE_URL
  local h=${WORKSPACE_URL#*://}
  h=${h%%/*}
  case "$h" in
    *.gcp.databricks.com) echo "$h" ;;
    *) die "WORKSPACE_URL should look like https://<workspace-id>.<n>.gcp.databricks.com, got $WORKSPACE_URL" ;;
  esac
}

show_account() {
  [ "$DRY_RUN" = 1 ] && return 0
  local acct
  acct=$(gcloud config get-value account 2>/dev/null || true)
  [ -n "$acct" ] || die "no active gcloud account; run: gcloud auth login"
  say "gcloud account: $acct"
}

ssh_vm() {
  run gcloud compute ssh "$VM_NAME" --project "$PROJECT" --zone "$ZONE" --tunnel-through-iap "$@"
}

cmd_up() {
  need PROJECT NETWORK_PROJECT REGION ZONE NETWORK SUBNET
  show_account
  local subnet_uri="projects/$NETWORK_PROJECT/regions/$REGION/subnetworks/$SUBNET"

  say "Enabling the Compute Engine, IAP, and OS Login APIs in $PROJECT"
  run gcloud services enable compute.googleapis.com iap.googleapis.com oslogin.googleapis.com --project "$PROJECT"

  say "Firewall rule $FW_RULE on $NETWORK_PROJECT/$NETWORK: tcp:22,tcp:3389 from $IAP_RANGE to tag $TAG"
  if [ "$DRY_RUN" != 1 ] && gcloud compute firewall-rules describe "$FW_RULE" --project "$NETWORK_PROJECT" >/dev/null 2>&1; then
    say "  already exists, leaving it as is"
  else
    run gcloud compute firewall-rules create "$FW_RULE" --project "$NETWORK_PROJECT" \
      --network "$NETWORK" --direction INGRESS --action ALLOW \
      --rules tcp:22,tcp:3389 --source-ranges "$IAP_RANGE" --target-tags "$TAG" \
      --description "IAP TCP forwarding to the PSC jump VM"
  fi

  say "VM $VM_NAME in $ZONE on $subnet_uri (no external IP, no service account)"
  if [ "$DRY_RUN" != 1 ] && gcloud compute instances describe "$VM_NAME" --project "$PROJECT" --zone "$ZONE" >/dev/null 2>&1; then
    say "  already exists, leaving it as is"
  else
    local create=(gcloud compute instances create "$VM_NAME" --project "$PROJECT" --zone "$ZONE"
      --machine-type "$MACHINE_TYPE" --subnet "$subnet_uri" --no-address
      --image-family "$IMAGE_FAMILY" --image-project "$IMAGE_PROJECT"
      --no-service-account --no-scopes
      --shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring
      --metadata enable-oslogin=TRUE --tags "$TAG" --labels "$LABELS")
    [ -n "$KMS_KEY" ] && create+=(--boot-disk-kms-key "$KMS_KEY")
    run "${create[@]}"
  fi

  say "PSC endpoints to Databricks service attachments in $NETWORK_PROJECT, $REGION (compare the IPs with \`check\`):"
  run gcloud compute forwarding-rules list --project "$NETWORK_PROJECT" --regions "$REGION" \
    --filter="target~serviceAttachments" \
    --format="table(name,IPAddress,network.basename(),pscConnectionStatus,target.basename())" \
    || say "  couldn't list endpoints in $NETWORK_PROJECT (needs compute.forwardingRules.list); continuing"
  say "Done. Next: $0 check, then $0 tunnel"
}

cmd_check() {
  need PROJECT ZONE WORKSPACE_REGION
  show_account
  local h; h=$(ws_host)
  # Runs on the VM. The names are expanded locally before the command is sent.
  local remote="
for n in $h dp-$h $WORKSPACE_REGION.psc-auth.gcp.databricks.com $WORKSPACE_REGION.psc.gcp.databricks.com accounts.gcp.databricks.com; do
  ip=\$(getent hosts \"\$n\" | awk '{print \$1}' | head -1)
  printf '%-58s %s\n' \"\$n\" \"\${ip:-does not resolve}\"
done
echo
curl -sS -o /dev/null --max-time 20 -w 'HTTPS https://$h/ -> %{http_code} from %{remote_ip}\n' https://$h/ || echo 'HTTPS call failed (check egress firewall rules and the endpoint status)'
"
  say "Resolving from $VM_NAME (the workspace names should return the inbound endpoint IP):"
  # A new VM takes about a minute to start sshd; IAP returns 4003 until then.
  local i rc=0
  for i in 1 2 3 4 5 6; do
    rc=0
    ssh_vm --command "$remote" || rc=$?
    [ "$rc" -ne 255 ] && return "$rc"
    [ "$DRY_RUN" = 1 ] && return 0
    say "SSH failed (attempt $i of 6); the VM may still be booting. Retrying in 15 seconds"
    sleep 15
  done
  return "$rc"
}

pac_data_url() {
  local h=$1 pac
  pac="function FindProxyForURL(url, host) {
  if (host == \"$h\" || host == \"dp-$h\" || shExpMatch(host, \"*.psc-auth.gcp.databricks.com\"))
    return \"SOCKS5 127.0.0.1:$SOCKS_PORT\";
  return \"DIRECT\";
}"
  printf 'data:application/x-ns-proxy-autoconfig;base64,%s' "$(printf '%s' "$pac" | base64 | tr -d '\n')"
}

launch_chrome() {
  local h=$1 proxy_args
  mkdir -p "$CHROME_PROFILE_DIR"
  if [ "$MODE" = all ]; then
    proxy_args=(--proxy-server="socks5://127.0.0.1:$SOCKS_PORT"
      --host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1")
  else
    proxy_args=(--proxy-pac-url="$(pac_data_url "$h")")
  fi
  local args=(--user-data-dir="$CHROME_PROFILE_DIR" --no-first-run --no-default-browser-check
    "${proxy_args[@]}" "https://$h/")
  if [ "$DRY_RUN" = 1 ]; then
    printf '+ chrome'; printf ' %q' "${args[@]}"; echo
  elif [ "$(uname)" = Darwin ]; then
    open -na "Google Chrome" --args "${args[@]}"
  elif command -v google-chrome >/dev/null 2>&1; then
    nohup google-chrome "${args[@]}" >/dev/null 2>&1 &
  elif command -v chromium >/dev/null 2>&1; then
    nohup chromium "${args[@]}" >/dev/null 2>&1 &
  else
    echo "Chrome not found. Start it with:"; printf ' %q' "${args[@]}"; echo
  fi
}

cmd_tunnel() {
  need PROJECT ZONE
  case "$MODE" in split|all) ;; *) die "MODE must be split or all" ;; esac
  show_account
  local h; h=$(ws_host)
  if [ "$DRY_RUN" != 1 ] && nc -z 127.0.0.1 "$SOCKS_PORT" 2>/dev/null; then
    die "port $SOCKS_PORT is already in use; set SOCKS_PORT or close the other tunnel"
  fi
  say "SOCKS5 proxy on 127.0.0.1:$SOCKS_PORT through $VM_NAME (IAP); browser mode: $MODE"
  say "Chrome uses its own profile in $CHROME_PROFILE_DIR; close that window before the next run"
  say "Ctrl-C closes the tunnel"
  if [ "$DRY_RUN" = 1 ]; then
    launch_chrome "$h"
  else
    (
      i=0
      until nc -z 127.0.0.1 "$SOCKS_PORT" 2>/dev/null; do
        i=$((i + 1)); [ "$i" -ge 120 ] && { echo "Tunnel didn't open; Chrome not started" >&2; exit 1; }
        sleep 1
      done
      launch_chrome "$h"
    ) &
  fi
  ssh_vm -- -N -D "127.0.0.1:$SOCKS_PORT" -o ExitOnForwardFailure=yes -o ServerAliveInterval=30
}

cmd_rdp() {
  need PROJECT ZONE
  show_account
  say "Forwarding localhost:$RDP_PORT to $VM_NAME:3389 through IAP; point the RDP client at localhost:$RDP_PORT"
  run gcloud compute start-iap-tunnel "$VM_NAME" 3389 --local-host-port="localhost:$RDP_PORT" \
    --project "$PROJECT" --zone "$ZONE"
}

cmd_down() {
  need PROJECT NETWORK_PROJECT ZONE
  show_account
  run gcloud compute instances delete "$VM_NAME" --project "$PROJECT" --zone "$ZONE" \
    || say "VM $VM_NAME not deleted"
  run gcloud compute firewall-rules delete "$FW_RULE" --project "$NETWORK_PROJECT" \
    || say "Firewall rule $FW_RULE not deleted"
}

case "${1:-}" in
  up) cmd_up ;;
  check) cmd_check ;;
  tunnel) cmd_tunnel ;;
  rdp) cmd_rdp ;;
  down) cmd_down ;;
  *) sed -n '2,38p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac

#!/usr/bin/env bash
# psc-browser-tunnel.sh (macOS and Linux)
#
# A Linux jump VM in the transit VPC, reached through IAP, so a local browser can
# open a Databricks on Google Cloud workspace over its inbound (front-end) Private
# Service Connect endpoint. The Windows scripts in windows/ do the same steps; the
# number before each command is the matching script.
#
# How it works: `gcloud compute start-iap-tunnel` forwards a free local port to the VM's
# port 22 over IAP TCP forwarding (no external IP), and SSH dynamic forwarding (ssh -D)
# over that port gives a local SOCKS5 proxy. Chrome hands hostnames to a SOCKS5 proxy
# unresolved, so the VM resolves the workspace names through the transit VPC's Cloud DNS
# private zone and connects to the inbound endpoint.
#
# Commands:
#   0 find-settings [NETWORK_PROJECT] [--project VM_PROJECT] [--save] [--auto]
#                     Check this computer, find the inbound endpoint (searching your projects
#                     when none is named), the subnet and the workspace, and write the settings
#   1 up              Enable the APIs, create the IAP firewall rule (tcp:22 and tcp:3389) and the VM
#   2 test-firewall   Can IAP reach the VM, and the VM the endpoint? Reads the rules and policies
#   3 test-iam [--commands up,check,...] [--member group:...] [--terraform]
#                     Which permissions each command needs, and the grants that fix gaps
#   4 check           From the VM: resolve the workspace names and call the workspace over HTTPS
#   5 tunnel [--no-browser]
#                     Open the SOCKS proxy and a Chrome profile that uses it (Ctrl-C closes it)
#   6 test-path       While the tunnel is open: where the browser's workspace traffic goes
#   7 down [--yes] [--remove-key]
#                     Delete the VM, then the firewall rule unless another VM carries its tag
#     rdp             Forward localhost:RDP_PORT to the VM's port 3389 through IAP
#
# Settings come from the file named by CONFIG (default: psc-browser-tunnel.env next to
# this script, the same file the Windows scripts read) and from environment variables,
# which win over the file. DRY_RUN=1 makes `up` and `down` print their changes instead.
#
# Browser modes (MODE, for `tunnel`):
#   split (default)  Only the workspace URL, the dp- URL and *.psc-auth.gcp.databricks.com
#                    go through the VM; everything else, including accounts.gcp.databricks.com
#                    and the identity provider, goes direct from this computer.
#   all              Everything from that Chrome window goes through the VM, as for a browser
#                    inside the transit VPC. Unless the gcp.databricks.com private zone has an
#                    accounts.gcp.databricks.com record (private access to account-level
#                    resources, Beta), unified login stops at that redirect.
#
# The checks (find-settings, test-firewall, test-iam, test-path) run psc_tunnel_checks.py,
# next to this script, with the Python that gcloud uses. Roles: `test-iam` names the
# ones you're missing; the README lists them per command.

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
CHECKS="$SCRIPT_DIR/psc_tunnel_checks.py"
CONFIG=${CONFIG:-$SCRIPT_DIR/psc-browser-tunnel.env}
STATE_DIR="$HOME/.psc-browser-tunnel"
LOG_DIR="${TMPDIR:-/tmp}/psc-browser-tunnel"
IAP_RANGE=35.235.240.0/20

SETTINGS="PROJECT NETWORK_PROJECT REGION WORKSPACE_REGION ZONE NETWORK SUBNET WORKSPACE_URL
  VM_NAME MACHINE_TYPE IMAGE_FAMILY IMAGE_PROJECT KMS_KEY TAG FW_RULE LABELS SOCKS_PORT RDP_PORT
  MODE CHROME_PROFILE_DIR GCLOUD_ACCOUNT DRY_RUN SSH_KEY OS_LOGIN_KEY_TTL"

is_setting() { case " $(echo $SETTINGS) " in *" $1 "*) return 0 ;; esac; return 1; }

# The settings file is read, not sourced: KEY=VALUE lines, an inline " # comment" is
# dropped, and one pair of surrounding quotes is removed. Values may contain spaces.
read_settings_file() {
  local f=$1 line key val
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    case "$line" in [A-Z_]*=*) ;; *) continue ;; esac
    key=${line%%=*}
    case "$key" in *[!A-Z0-9_]*) continue ;; esac
    val=$(printf '%s' "${line#*=}" | sed -E 's/[[:space:]]+#.*$//; s/^[[:space:]]+//; s/[[:space:]]+$//')
    case "$val" in
      \"*\") val=${val#\"}; val=${val%\"} ;;
      \'*\') val=${val#\'}; val=${val%\'} ;;
    esac
    is_setting "$key" && eval "_file_$key=\$val"
  done < "$f"
}
read_settings_file "$CONFIG"
for v in $SETTINGS; do
  # Environment values win over the file.
  if eval "[ -z \"\${$v+x}\" ]" && eval "[ -n \"\${_file_$v+x}\" ]"; then eval "$v=\${_file_$v}"; fi
done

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
LABELS=${LABELS:-purpose=psc-jump}
SOCKS_PORT=${SOCKS_PORT:-1080}
RDP_PORT=${RDP_PORT:-3389}
MODE=${MODE:-split}
CHROME_PROFILE_DIR=${CHROME_PROFILE_DIR:-$STATE_DIR/chrome-$VM_NAME}
GCLOUD_ACCOUNT=${GCLOUD_ACCOUNT:-}
DRY_RUN=${DRY_RUN:-0}
SSH_KEY=${SSH_KEY:-$HOME/.ssh/psc_jump}
OS_LOGIN_KEY_TTL=${OS_LOGIN_KEY_TTL-1d}
case "$SSH_KEY" in "~/"*) SSH_KEY="$HOME/${SSH_KEY#\~/}" ;; esac
case "$CHROME_PROFILE_DIR" in "~/"*) CHROME_PROFILE_DIR="$HOME/${CHROME_PROFILE_DIR#\~/}" ;; esac

# Every gcloud call runs as this account; the active configuration stays as it is.
[ -n "$GCLOUD_ACCOUNT" ] && export CLOUDSDK_CORE_ACCOUNT="$GCLOUD_ACCOUNT"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  c_step=$'\033[36m'; c_ok=$'\033[32m'; c_bad=$'\033[31m'; c_warn=$'\033[33m'; c_gray=$'\033[90m'; c_off=$'\033[0m'
else
  c_step=; c_ok=; c_bad=; c_warn=; c_gray=; c_off=
fi
step() { echo "${c_step}==> $*${c_off}"; }
ok()   { echo "${c_ok}  OK    $*${c_off}"; }
bad()  { echo "${c_bad}  FAIL  $*${c_off}"; }
warn() { echo "${c_warn}  WARN  $*${c_off}"; }
gray() { echo "${c_gray}$*${c_off}"; }
die()  { echo "error: $*" >&2; exit 1; }

# gcloud for changes: printed instead of run when DRY_RUN=1.
change() {
  gray "+$(printf ' %q' "$@")"
  [ "$DRY_RUN" = 1 ] && return 0
  "$@"
}

need() {
  local v missing=""
  for v in "$@"; do
    case "${!v:-}" in ""|*CHANGE-ME*) missing="$missing, $v" ;; esac
  done
  [ -z "$missing" ] && return 0
  if [ -f "$CONFIG" ]; then bad "Missing from $CONFIG: ${missing#, }"; else bad "No settings file at $CONFIG"; fi
  gray "  $0 find-settings finds the settings and writes the file."
  exit 1
}

show_account() {
  local acct
  acct=$(gcloud config get-value account 2>/dev/null || true)
  [ -n "$acct" ] || die "no active gcloud account; run: gcloud auth login"
  step "gcloud account: $acct"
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

# The Python that gcloud runs on, for psc_tunnel_checks.py.
# Resolve it in the main shell (resolve_py) before any $(py ...), so the lookup runs once.
PY=
resolve_py() {
  [ -n "$PY" ] && return 0
  PY=$(gcloud info --format='value(basic.python_location)' 2>/dev/null || true)
  [ -x "$PY" ] || PY=$(command -v python3 || true)
  [ -n "$PY" ] || die "no Python found (gcloud's or python3)"
}
py() { resolve_py; "$PY" "$@"; }

checks() {
  SELF=$0
  export CONFIG SELF PROJECT NETWORK_PROJECT REGION WORKSPACE_REGION ZONE NETWORK SUBNET WORKSPACE_URL \
    VM_NAME TAG SOCKS_PORT CHROME_PROFILE_DIR GCLOUD_ACCOUNT
  py "$CHECKS" "$@"
}

# nc where it exists; bash's /dev/tcp otherwise.
port_open() {
  if command -v nc >/dev/null 2>&1; then nc -z 127.0.0.1 "$1" >/dev/null 2>&1
  else (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; fi
}

# --------------------------------------------------------------------------- IAP and ssh

IAP_PID=; IAP_PORT=; SSH_PID=
stop_iap() {
  if [ -n "$IAP_PID" ]; then
    pkill -P "$IAP_PID" 2>/dev/null || true
    kill "$IAP_PID" 2>/dev/null || true
    wait "$IAP_PID" 2>/dev/null || true
    IAP_PID=
  fi
}
cleanup() {
  if [ -n "$SSH_PID" ]; then kill "$SSH_PID" 2>/dev/null || true; wait "$SSH_PID" 2>/dev/null || true; SSH_PID=; fi
  stop_iap
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Forwards a free local port to the VM's port $1 through IAP, in the background. Sets IAP_PORT.
start_iap() {
  local rport=$1 i log
  resolve_py
  IAP_PORT=$(py "$CHECKS" free-port)
  mkdir -p "$LOG_DIR"
  log="$LOG_DIR/iap-$IAP_PORT.log"
  gray "+ gcloud compute start-iap-tunnel $VM_NAME $rport --local-host-port=127.0.0.1:$IAP_PORT --zone $ZONE --project $PROJECT"
  gcloud compute start-iap-tunnel "$VM_NAME" "$rport" --local-host-port="127.0.0.1:$IAP_PORT" \
    --zone "$ZONE" --project "$PROJECT" > "$log" 2>&1 &
  IAP_PID=$!
  for i in $(seq 1 60); do
    port_open "$IAP_PORT" && return 0
    kill -0 "$IAP_PID" 2>/dev/null || break
    sleep 1
  done
  stop_iap
  warn "The IAP tunnel to port $rport didn't open. gcloud said:"
  grep -v -E 'NumPy|increasing_the_tcp|please see|^WARNING: *$|^ *$' "$log" | sed 's/^/        /' || true
  return 1
}

# Creates the SSH key if needed and adds it to your OS Login profile. Sets OSL_USER. The OS
# Login calls name PROJECT: with another organization's project as gcloud's default, adding
# the key failed with "does not have permission to access users instance".
OSL_USER=
init_oslogin_key() {
  if [ ! -f "$SSH_KEY" ]; then
    step "Creating SSH key $SSH_KEY"
    mkdir -p "$(dirname "$SSH_KEY")"
    ssh-keygen -t ed25519 -f "$SSH_KEY" -C psc-browser-tunnel || die "ssh-keygen failed"
  fi
  local note=""; [ -n "$OS_LOGIN_KEY_TTL" ] && note=", expires in $OS_LOGIN_KEY_TTL"
  step "Adding $SSH_KEY.pub to your OS Login profile$note"
  if [ -n "$OS_LOGIN_KEY_TTL" ]; then
    gcloud compute os-login ssh-keys add --key-file="$SSH_KEY.pub" --ttl="$OS_LOGIN_KEY_TTL" --project "$PROJECT" --format=none \
      || die "adding the key to OS Login failed"
  else
    gcloud compute os-login ssh-keys add --key-file="$SSH_KEY.pub" --project "$PROJECT" --format=none || die "adding the key to OS Login failed"
  fi
  resolve_py
  OSL_USER=$(gcloud compute os-login describe-profile --project "$PROJECT" --format=json | py "$CHECKS" oslogin-user) \
    || die "couldn't read your OS Login profile"
  [ -n "$OSL_USER" ] || die "your OS Login profile has no POSIX account"
  ok "OS Login user $OSL_USER"
}

# Writes the VM's host keys, published as guest attributes, to a known_hosts file of its own.
STRICT=accept-new
init_known_hosts() {
  local kh="$STATE_DIR/known_hosts-$VM_NAME" keys n
  mkdir -p "$STATE_DIR"
  keys=$(gcloud compute instances get-guest-attributes "$VM_NAME" --zone "$ZONE" --project "$PROJECT" \
    --query-path=hostkeys/ --format='value(key,value)' 2>/dev/null || true)
  if [ -n "$keys" ]; then
    printf '%s\n' "$keys" | awk -F'\t' -v h="$VM_NAME" 'NF >= 2 { print h, $1, $2 }' > "$kh"
    n=$(wc -l < "$kh" | tr -d ' ')
    ok "Host keys from the VM's guest attributes ($n); ssh checks them strictly"
    STRICT=yes
  else
    warn "The VM publishes no host keys (enable-guest-attributes isn't TRUE); ssh accepts the first key it sees"
    STRICT=accept-new
  fi
}

# ssh options for the VM through the tunnel from start_iap. ~ keeps the known_hosts path
# free of spaces, which ssh would split on.
SSH_OPTS=()
set_ssh_opts() {
  SSH_OPTS=(-i "$SSH_KEY" -p "$IAP_PORT" -o "HostKeyAlias=$VM_NAME"
    -o "UserKnownHostsFile=~/.psc-browser-tunnel/known_hosts-$VM_NAME"
    -o "StrictHostKeyChecking=$STRICT" -o IdentitiesOnly=yes -o ConnectTimeout=20)
}

# Runs a bash script on the VM, retrying while a new VM starts sshd (IAP answers 4003 until
# then). Prints the output; returns ssh's exit code.
vm_script() {
  local script=$1 attempts=${2:-1} i rc=255
  for i in $(seq 1 "$attempts"); do
    rc=255
    if start_iap 22; then
      set_ssh_opts
      rc=0
      printf '%s\n' "$script" | ssh "${SSH_OPTS[@]}" "$OSL_USER@127.0.0.1" 'bash -s' || rc=$?
      stop_iap
    fi
    [ "$rc" -ne 255 ] && return "$rc"
    if [ "$i" -lt "$attempts" ]; then
      warn "Attempt $i of $attempts failed; the VM may still be starting. Retrying in 15 seconds"
      sleep 15
    fi
  done
  return "$rc"
}

# --------------------------------------------------------------------------- commands

cmd_find_settings() { checks find-settings "$@"; }

cmd_up() {
  need PROJECT NETWORK_PROJECT REGION ZONE NETWORK SUBNET
  show_account
  [ "$DRY_RUN" = 1 ] && step "DRY_RUN=1: changes are printed, not made"

  step "APIs in $PROJECT"
  local enabled missing="" a
  enabled=$(gcloud services list --enabled --project "$PROJECT" --format='value(config.name)' 2>/dev/null || true)
  for a in compute.googleapis.com iap.googleapis.com oslogin.googleapis.com; do
    case $'\n'"$enabled"$'\n' in *$'\n'"$a"$'\n'*) ;; *) missing="$missing $a" ;; esac
  done
  if [ -z "$enabled" ]; then
    warn "Couldn't list the enabled APIs (needs serviceusage.services.list); enabling all three"
    missing=" compute.googleapis.com iap.googleapis.com oslogin.googleapis.com"
  fi
  if [ -z "$missing" ]; then
    ok "Compute Engine, IAP, and OS Login are enabled"
  else
    # shellcheck disable=SC2086
    change gcloud services enable $missing --project "$PROJECT"
  fi

  step "Firewall rule $NETWORK_PROJECT/$FW_RULE on $NETWORK: tcp:22,tcp:3389 from $IAP_RANGE to tag $TAG"
  if gcloud compute firewall-rules describe "$FW_RULE" --project "$NETWORK_PROJECT" --format='value(name)' >/dev/null 2>&1; then
    ok "Already exists; left as it is"
  else
    change gcloud compute firewall-rules create "$FW_RULE" --project "$NETWORK_PROJECT" \
      --network "$NETWORK" --direction INGRESS --action ALLOW --rules tcp:22,tcp:3389 \
      --source-ranges "$IAP_RANGE" --target-tags "$TAG" --description "IAP TCP forwarding to the PSC jump VM"
  fi

  local subnet_uri="projects/$NETWORK_PROJECT/regions/$REGION/subnetworks/$SUBNET"
  step "VM $VM_NAME in $ZONE on $subnet_uri (no external IP, no service account)"
  if gcloud compute instances describe "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --format='value(name)' >/dev/null 2>&1; then
    ok "Already exists; left as it is"
  else
    # enable-guest-attributes publishes the VM's SSH host keys, so the other commands can check them.
    local create=(gcloud compute instances create "$VM_NAME" --project "$PROJECT" --zone "$ZONE"
      --machine-type "$MACHINE_TYPE" --subnet "$subnet_uri" --no-address
      --image-family "$IMAGE_FAMILY" --image-project "$IMAGE_PROJECT"
      --no-service-account --no-scopes
      --shielded-secure-boot --shielded-vtpm --shielded-integrity-monitoring
      --metadata enable-oslogin=TRUE,enable-guest-attributes=TRUE
      --tags "$TAG" --labels "$LABELS")
    [ -n "$KMS_KEY" ] && create+=(--boot-disk-kms-key "$KMS_KEY")
    change "${create[@]}"
  fi

  step "PSC endpoints to Databricks service attachments in $NETWORK_PROJECT, $REGION"
  local eps
  eps=$(gcloud compute forwarding-rules list --project "$NETWORK_PROJECT" --regions "$REGION" \
    --filter="target~serviceAttachments" --format="table(name,IPAddress,network.basename(),pscConnectionStatus)" 2>/dev/null || true)
  if [ -n "$eps" ]; then printf '%s\n' "$eps" | sed 's/^/  /'
  else warn "None listed, or no permission to list them (compute.forwardingRules.list)"; fi
  step "Done. Next: $0 test-firewall (a new VM takes about a minute to start sshd)"
}

cmd_test_firewall() { checks test-firewall "$@"; }

cmd_test_iam() { checks test-iam "$@"; }

cmd_check() {
  need PROJECT ZONE WORKSPACE_REGION
  show_account
  local h r remote rc=0
  h=$(ws_host)
  r=$WORKSPACE_REGION
  init_oslogin_key
  init_known_hosts
  remote="
for n in $h dp-$h $r.psc-auth.gcp.databricks.com $r.psc.gcp.databricks.com accounts.gcp.databricks.com; do
  ip=\$(getent hosts \"\$n\" | awk '{print \$1}' | head -1)
  printf '  %-58s %s\n' \"\$n\" \"\${ip:-does not resolve}\"
done
echo
curl -sS -o /dev/null --max-time 20 -w '  HTTPS https://$h/ -> %{http_code} from %{remote_ip}\n' https://$h/ || echo '  HTTPS call failed (check egress firewall rules and the endpoint status)'
"
  step "Resolving from $VM_NAME (the workspace names should return the inbound endpoint IP)"
  vm_script "$remote" 6 || rc=$?
  [ "$rc" -eq 0 ] || { bad "ssh exited with $rc"; exit "$rc"; }
  step "Next: $0 tunnel"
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
    # Chrome resolves nothing itself, so every name goes to the VM.
    proxy_args=(--proxy-server="socks5://127.0.0.1:$SOCKS_PORT" --host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1")
  else
    proxy_args=(--proxy-pac-url="$(pac_data_url "$h")")
  fi
  local args=(--user-data-dir="$CHROME_PROFILE_DIR" --no-first-run --no-default-browser-check "${proxy_args[@]}" "https://$h/")
  if [ "$(uname)" = Darwin ] && open -Ra "Google Chrome" 2>/dev/null; then
    open -na "Google Chrome" --args "${args[@]}"
  elif command -v google-chrome >/dev/null 2>&1; then
    nohup google-chrome "${args[@]}" >/dev/null 2>&1 &
  elif command -v chromium >/dev/null 2>&1; then
    nohup chromium "${args[@]}" >/dev/null 2>&1 &
  else
    warn "Chrome not found. Start it with:"
    printf ' %q' "${args[@]}"; echo
    return 0
  fi
  ok "Chrome started with the profile in $CHROME_PROFILE_DIR"
}

cmd_tunnel() {
  local browser=1 a i h
  for a in "$@"; do
    case "$a" in --no-browser) browser=0 ;; *) die "unknown option $a" ;; esac
  done
  need PROJECT ZONE
  case "$MODE" in split|all) ;; *) die "MODE must be split or all" ;; esac
  show_account
  h=$(ws_host)
  port_open "$SOCKS_PORT" && die "port $SOCKS_PORT is already in use; set SOCKS_PORT or close the other tunnel"
  init_oslogin_key
  init_known_hosts
  start_iap 22 || die "the IAP tunnel didn't open"
  set_ssh_opts
  step "SOCKS5 proxy on 127.0.0.1:$SOCKS_PORT through $VM_NAME (IAP); browser mode: $MODE"
  gray "+ ssh$(printf ' %q' "${SSH_OPTS[@]}") -N -D 127.0.0.1:$SOCKS_PORT -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 $OSL_USER@127.0.0.1"
  ssh "${SSH_OPTS[@]}" -N -D "127.0.0.1:$SOCKS_PORT" -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 \
    "$OSL_USER@127.0.0.1" &
  SSH_PID=$!
  for i in $(seq 1 60); do
    port_open "$SOCKS_PORT" && break
    kill -0 "$SSH_PID" 2>/dev/null || { wait "$SSH_PID" || true; SSH_PID=; die "ssh exited before the proxy opened"; }
    sleep 1
  done
  port_open "$SOCKS_PORT" || die "the proxy on port $SOCKS_PORT didn't open"
  ok "Proxy open on 127.0.0.1:$SOCKS_PORT"
  [ "$browser" = 1 ] && launch_chrome "$h"
  step "Ctrl-C closes the tunnel. To check the traffic path, run $0 test-path in another terminal"
  local rc=0
  wait "$SSH_PID" || rc=$?
  SSH_PID=
  warn "ssh exited with $rc"
}

cmd_test_path() {
  need PROJECT ZONE WORKSPACE_REGION
  show_account
  local h failed=0 out ep peers not_iap n s r rc=0
  h=$(ws_host)
  port_open "$SOCKS_PORT" || die "nothing listens on 127.0.0.1:$SOCKS_PORT; start $0 tunnel first"
  checks test-path-local || failed=$((failed + 1))

  step "On $VM_NAME"
  init_oslogin_key
  init_known_hosts
  local remote
  remote=$(cat <<'EOF'
ep=$(getent hosts __HOST__ | awk '{print $1}' | head -1)
echo "endpoint ${ep:-none}"
ss -tnH state established '( sport = :22 )' | awk '{print "ssh-from " $4}'
ss -tniH state established "( dport = :443 and dst ${ep:-0.0.0.0} )" | awk '
  /^[0-9]/ { n++ }
  { for (i = 1; i <= NF; i++) { split($i, a, ":"); if (a[1] == "bytes_sent") s += a[2]; if (a[1] == "bytes_received") r += a[2] } }
  END { printf "endpoint-conns %d %d %d\n", n, s, r }'
EOF
)
  remote=${remote//__HOST__/$h}
  out=$(vm_script "$remote" 1) || rc=$?
  [ "$rc" -eq 0 ] || { printf '%s\n' "$out"; bad "ssh exited with $rc"; exit 1; }
  ep=$(printf '%s\n' "$out" | awk '$1 == "endpoint" { print $2 }')
  peers=$(printf '%s\n' "$out" | awk '$1 == "ssh-from" { print $2 }' | sed -E 's/:[0-9]+$//; s/^\[?(::ffff:)?//; s/\]$//')
  not_iap=$(printf '%s\n' "$peers" | grep -v -E '^35\.235\.(24[0-9]|25[0-5])\.' | grep -v '^$' || true)
  n=$(printf '%s\n' "$peers" | grep -c . || true)
  if [ -n "$not_iap" ]; then
    bad "SSH sessions from outside IAP's range ($IAP_RANGE): $(echo $not_iap)"; failed=$((failed + 1))
  else
    ok "All $n SSH session(s) come from IAP's range ($IAP_RANGE), not from your network"
  fi
  read -r _ n s r <<EOF
$(printf '%s\n' "$out" | awk '$1 == "endpoint-conns"')
EOF
  if [ "${n:-0}" -gt 0 ]; then
    ok "$n open connection(s) from the VM to the endpoint $ep:443; $s bytes sent, $r received"
  else
    warn "No open connections from the VM to the endpoint $ep right now; load a workspace page in the tunnel's Chrome window and run this again"
  fi
  echo
  [ "$failed" -eq 0 ] || { bad "$failed check(s) failed"; exit 1; }
  step "The workspace traffic from the tunnel's Chrome window goes through IAP and the VM"
}

cmd_down() {
  local yes=0 remove_key=0 a quiet="" others="" p
  for a in "$@"; do
    case "$a" in --yes) yes=1 ;; --remove-key) remove_key=1 ;; *) die "unknown option $a" ;; esac
  done
  [ "$yes" = 1 ] && quiet=--quiet
  need PROJECT NETWORK_PROJECT ZONE
  show_account
  [ "$DRY_RUN" = 1 ] && step "DRY_RUN=1: changes are printed, not made"

  step "VM $VM_NAME in $PROJECT, $ZONE"
  if gcloud compute instances describe "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --format='value(name)' >/dev/null 2>&1; then
    change gcloud compute instances delete "$VM_NAME" --zone "$ZONE" --project "$PROJECT" ${quiet:+"$quiet"} \
      || warn "VM $VM_NAME not deleted"
  else
    ok "Not found; nothing to delete"
  fi

  step "Firewall rule $FW_RULE in $NETWORK_PROJECT"
  local list list_failed=""
  for p in $(printf '%s\n%s\n' "$PROJECT" "$NETWORK_PROJECT" | sort -u); do
    if list=$(gcloud compute instances list --project "$p" --filter="tags.items=$TAG AND name!=$VM_NAME" \
      --format='value(name)' 2>/dev/null); then
      others="$others $(printf '%s' "$list" | tr '\n' ' ')"
    else
      list_failed="$list_failed $p"
    fi
  done
  others=$(echo $others)
  if ! gcloud compute firewall-rules describe "$FW_RULE" --project "$NETWORK_PROJECT" --format='value(name)' >/dev/null 2>&1; then
    ok "Not found; nothing to delete"
  elif [ -n "$list_failed" ]; then
    warn "Kept: couldn't list the VMs in$list_failed (needs compute.instances.list) to check that none still carries the tag $TAG"
  elif [ -n "$others" ]; then
    warn "Kept: these VMs also carry the tag $TAG: $others"
  else
    change gcloud compute firewall-rules delete "$FW_RULE" --project "$NETWORK_PROJECT" ${quiet:+"$quiet"} \
      || warn "Firewall rule $FW_RULE not deleted"
  fi

  local kh="$STATE_DIR/known_hosts-$VM_NAME"
  if [ -f "$kh" ]; then
    if [ "$DRY_RUN" = 1 ]; then gray "+ rm $kh"; else rm -f "$kh"; ok "Removed the VM's host keys ($kh)"; fi
  fi
  if [ "$remove_key" = 1 ] && [ -f "$SSH_KEY.pub" ]; then
    change gcloud compute os-login ssh-keys remove --key-file="$SSH_KEY.pub" --project "$PROJECT"
  elif [ -n "$OS_LOGIN_KEY_TTL" ]; then
    ok "The OS Login key expires on its own (OS_LOGIN_KEY_TTL=$OS_LOGIN_KEY_TTL); --remove-key takes it off now"
  fi
  step "Done. The Chrome profile in $CHROME_PROFILE_DIR is kept; delete the folder if you don't need it"
}

cmd_rdp() {
  need PROJECT ZONE
  show_account
  step "Forwarding localhost:$RDP_PORT to $VM_NAME:3389 through IAP; point the RDP client at localhost:$RDP_PORT"
  gcloud compute start-iap-tunnel "$VM_NAME" 3389 --local-host-port="localhost:$RDP_PORT" \
    --project "$PROJECT" --zone "$ZONE"
}

usage() { awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 2; }

cmd=${1:-}
[ $# -gt 0 ] && shift
case "$cmd" in
  find-settings) cmd_find_settings "$@" ;;
  up) cmd_up ;;
  test-firewall) cmd_test_firewall "$@" ;;
  test-iam) cmd_test_iam "$@" ;;
  check) cmd_check ;;
  tunnel) cmd_tunnel "$@" ;;
  test-path) cmd_test_path ;;
  down) cmd_down "$@" ;;
  rdp) cmd_rdp ;;
  *) usage ;;
esac

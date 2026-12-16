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
# Day to day, use ./psc.sh (the same commands as psc.cmd on Windows): ./psc.sh setup once,
# then ./psc.sh or the shortcut it makes. The commands below are the steps it runs.
#
# Commands:
#     setup [find-settings options]
#                     First run: settings (a complete file is used as it is), roles, VM,
#                     checks; then a shortcut and the tunnel
#   0 find-settings [NETWORK_PROJECT] [--project VM_PROJECT] [--save] [--auto] [--use-file]
#                     Check this computer, find the inbound endpoint (searching your projects
#                     when none is named), the subnet and the workspace, and write the settings
#   1 up              Enable the APIs, create the IAP firewall rule (tcp:22 and tcp:3389) and the VM
#   2 test-firewall   Can IAP reach the VM, and the VM the endpoint? Reads the rules and policies
#   3 test-iam [--commands up,check,...] [--member group:...] [--terraform]
#                     Which permissions each command needs, and the grants that fix gaps
#   4 check           From the VM: resolve the workspace names and call the workspace over HTTPS
#   5 tunnel [--no-browser] [--keep-vm]
#                     Open the SOCKS proxy and a Chrome profile that uses it. Starts the VM if
#                     it's stopped (AUTO_STOP=1 stops it again on close), reconnects when the
#                     connection drops, and closes when the tunnel's Chrome quits, on Ctrl-C,
#                     or on `stop`. Run again while open, it opens the workspace in the tunnel's
#                     Chrome, and restarts that Chrome first if its proxy settings differ.
#   6 test-path       While the tunnel is open: where the browser's workspace traffic goes
#   7 down [--yes] [--remove-key]
#                     Delete the VM, then the firewall rule unless another VM carries its tag
#     stop            Close the tunnel open in another terminal
#     status          Settings file, VM, tunnel and the tunnel's Chrome
#     check-all       test-firewall, test-iam (for using the VM, not creating it) and check
#     shortcut        A Desktop shortcut (and, on macOS, an app in ~/Applications) for the tunnel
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
CONFIG_FROM_ENV=${CONFIG:+1}
CONFIG=${CONFIG:-$SCRIPT_DIR/psc-browser-tunnel.env}
STATE_DIR="$HOME/.psc-browser-tunnel"
# The steps someone who uses an existing VM runs: test-iam checks these for setup and check-all.
USE_COMMANDS=test-firewall,check,tunnel,test-path
LOG_DIR="${TMPDIR:-/tmp}/psc-browser-tunnel"
IAP_RANGE=35.235.240.0/20

SETTINGS="PROJECT NETWORK_PROJECT REGION WORKSPACE_REGION ZONE NETWORK SUBNET WORKSPACE_URL
  VM_NAME MACHINE_TYPE IMAGE_FAMILY IMAGE_PROJECT KMS_KEY TAG FW_RULE LABELS SOCKS_PORT RDP_PORT
  MODE CHROME_PROFILE_DIR GCLOUD_ACCOUNT DRY_RUN SSH_KEY OS_LOGIN_KEY_TTL AUTO_STOP"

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
    # Keys this script doesn't use (another tool's, or a typo) are skipped.
    if is_setting "$key"; then eval "_file_$key=\$val"; fi
  done < "$f"
  return 0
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
AUTO_STOP=${AUTO_STOP:-0}
TUNNEL_STATE="$STATE_DIR/tunnel-$VM_NAME.state"
SELF_PATH="$SCRIPT_DIR/psc-browser-tunnel.sh"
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

# The account gcloud will use, read from its configuration files; asking gcloud takes a
# couple of seconds, so it's the fallback.
active_account() {
  local dir=${CLOUDSDK_CONFIG:-$HOME/.config/gcloud} name file acct=""
  if [ -n "${CLOUDSDK_CORE_ACCOUNT:-}" ]; then echo "$CLOUDSDK_CORE_ACCOUNT"; return 0; fi
  name=${CLOUDSDK_ACTIVE_CONFIG_NAME:-}
  [ -n "$name" ] || name=$(cat "$dir/active_config" 2>/dev/null || echo default)
  file="$dir/configurations/config_$name"
  if [ -f "$file" ]; then
    acct=$(awk '/^[ \t]*\[/ { s = $0; gsub(/[][ \t]/, "", s); next }
      s == "core" && /^[ \t]*account[ \t]*=/ { sub(/^[^=]*=[ \t]*/, ""); sub(/[ \t\r]+$/, ""); print; exit }' "$file")
  fi
  [ -n "$acct" ] || acct=$(gcloud config get-value account 2>/dev/null || true)
  echo "$acct"
}

show_account() {
  local acct
  acct=$(active_account)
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
  local cache="$STATE_DIR/python-path"
  if [ -f "$cache" ]; then PY=$(cat "$cache"); [ -x "$PY" ] && return 0; fi
  PY=$(gcloud info --format='value(basic.python_location)' 2>/dev/null || true)
  [ -x "$PY" ] || PY=$(command -v python3 || true)
  [ -n "$PY" ] || die "no Python found (gcloud's or python3)"
  mkdir -p "$STATE_DIR" && printf '%s\n' "$PY" > "$cache"
}
py() { resolve_py; "$PY" "$@"; }

checks() {
  SELF=$0
  export CONFIG SELF PROJECT NETWORK_PROJECT REGION WORKSPACE_REGION ZONE NETWORK SUBNET WORKSPACE_URL \
    VM_NAME TAG FW_RULE SOCKS_PORT CHROME_PROFILE_DIR GCLOUD_ACCOUNT AUTO_STOP
  py "$CHECKS" "$@"
}

# nc where it exists; bash's /dev/tcp otherwise.
port_open() {
  if command -v nc >/dev/null 2>&1; then nc -z 127.0.0.1 "$1" >/dev/null 2>&1
  else (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; fi
}

# Whether something listens on the local port, without connecting to it where lsof (macOS)
# or ss (Linux) can tell: a test connection to gcloud's port makes it open an IAP connection
# to the VM, which sshd logs as one that closed before the key exchange.
port_listening() {
  if command -v lsof >/dev/null 2>&1; then lsof -nP -iTCP:"$1" -sTCP:LISTEN -t >/dev/null 2>&1
  elif command -v ss >/dev/null 2>&1; then [ -n "$(ss -ltnH "sport = :$1" 2>/dev/null)" ]
  else port_open "$1"; fi
}

# gcloud reads side by side, since each gcloud call spends about a second starting:
# bg_read NAME ARGS... starts one, bg_join waits for all of them, and bg_out NAME prints a
# read's output and returns gcloud's exit status.
BG_DIR=; BG_PIDS=()
bg_read() {
  local n=$1; shift
  [ -n "$BG_DIR" ] || BG_DIR=$(mktemp -d "${TMPDIR:-/tmp}/psc-reads.XXXXXX")
  { if gcloud "$@" > "$BG_DIR/$n.out" 2>/dev/null; then echo 0; else echo $?; fi > "$BG_DIR/$n.rc"; } &
  BG_PIDS+=($!)
}
bg_join() {
  local p
  for p in ${BG_PIDS[@]+"${BG_PIDS[@]}"}; do wait "$p" 2>/dev/null || true; done
  BG_PIDS=()
}
bg_out() { cat "$BG_DIR/$1.out" 2>/dev/null; return "$(cat "$BG_DIR/$1.rc" 2>/dev/null || echo 1)"; }

# --------------------------------------------------------------------------- IAP and ssh

IAP_PID=; IAP_PORT=; IAP_LOG=; IAP_RPORT=; IAP_ERR=; SSH_PID=
TUNNEL_OPENED=0; STOP_VM=0; PAUSE_ON_ERROR=0
stop_iap() {
  if [ -n "$IAP_PID" ]; then
    pkill -P "$IAP_PID" 2>/dev/null || true
    kill "$IAP_PID" 2>/dev/null || true
    wait "$IAP_PID" 2>/dev/null || true
    IAP_PID=
  fi
}
stop_ssh() {
  if [ -n "$SSH_PID" ]; then kill "$SSH_PID" 2>/dev/null || true; wait "$SSH_PID" 2>/dev/null || true; SSH_PID=; fi
}
# Runs on every exit. set -e is off here, and the VM stop comes before any output: when the
# terminal window is closed, writing to it fails.
cleanup() {
  local rc=$?
  set +e
  stop_ssh
  stop_iap
  [ -n "$BG_DIR" ] && rm -rf "$BG_DIR"
  [ "$TUNNEL_OPENED" = 1 ] && rm -f "$TUNNEL_STATE" "$TUNNEL_STATE.stop"
  [ "$TUNNEL_OPENED" = 1 ] && close_tunnel_chrome
  if [ "$STOP_VM" = 1 ]; then
    # --async returns at once; the VM stops in the background and starts again next time.
    gcloud compute instances stop "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --async --quiet >/dev/null 2>&1
  fi
  [ "$TUNNEL_OPENED" = 1 ] && step "Tunnel closed"
  [ "$STOP_VM" = 1 ] && step "Stopping $VM_NAME (AUTO_STOP=1); it starts again the next time you open the tunnel"
  if [ "$rc" -ne 0 ] && [ "$rc" -ne 130 ] && [ "$rc" -ne 129 ] && [ "$PAUSE_ON_ERROR" = 1 ] && [ -t 0 ]; then
    read -r -p "Press Enter to close " _
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM
trap 'exit 129' HUP

# Forwards a free local port to the VM's port $1 through IAP, in the background, and returns
# while gcloud is still loading (a few seconds); wait_iap waits for it.
start_iap_nowait() {
  IAP_RPORT=$1
  resolve_py
  IAP_PORT=$(py "$CHECKS" free-port)
  mkdir -p "$LOG_DIR"
  IAP_LOG="$LOG_DIR/iap-$IAP_PORT.log"
  # Emptied here, not only by gcloud's redirect: a log left from an earlier tunnel on the same
  # port holds a "Listening on port" line that wait_iap could read before gcloud starts.
  : > "$IAP_LOG"
  gray "+ gcloud compute start-iap-tunnel $VM_NAME $IAP_RPORT --local-host-port=127.0.0.1:$IAP_PORT --zone $ZONE --project $PROJECT"
  # PYTHONUNBUFFERED: gcloud's "Listening on port" line reaches the log when it's printed.
  PYTHONUNBUFFERED=1 gcloud compute start-iap-tunnel "$VM_NAME" "$IAP_RPORT" --local-host-port="127.0.0.1:$IAP_PORT" \
    --zone "$ZONE" --project "$PROJECT" > "$IAP_LOG" 2>&1 &
  IAP_PID=$!
}

# Waits for the tunnel from start_iap_nowait. On failure sets IAP_ERR to gcloud's error line
# (4003: IAP can't reach the VM's port 22, because the VM is still starting or no firewall
# rule lets IAP's range in) and returns 1.
wait_iap() {
  local i
  # gcloud prints "Listening on port [n]." once its port is open; the socket check, every
  # 2 seconds, is in case a gcloud version words it otherwise.
  for i in $(seq 1 240); do
    grep -q '^Listening on port' "$IAP_LOG" 2>/dev/null && return 0
    [ $((i % 8)) = 0 ] && port_listening "$IAP_PORT" && return 0
    kill -0 "$IAP_PID" 2>/dev/null || break
    sleep 0.25
  done
  stop_iap
  IAP_ERR=$(grep '^ERROR' "$IAP_LOG" 2>/dev/null | tr '\n' ' ' || true)
  [ -n "$IAP_ERR" ] || IAP_ERR=$(grep -v -E 'NumPy|increasing_the_tcp|please see|^WARNING: *$|^ *$' "$IAP_LOG" 2>/dev/null | tr '\n' ' ' || true)
  return 1
}

start_iap() {
  start_iap_nowait "$1"
  wait_iap || { warn "The IAP tunnel to port $1 didn't open: $IAP_ERR"; return 1; }
}

# Creates the SSH key if needed and adds it to your OS Login profile, or renews it there; sets
# OSL_USER. That happens only when the key has less than an hour left (or with --force), which
# saves two gcloud calls on most runs. The OS Login calls name PROJECT: with another organization's
# project as gcloud's default, adding the key failed with "does not have permission to
# access users instance".
OSL_USER=
init_oslogin_key() {
  local force=0 pub acct cache="$STATE_DIR/oslogin.cache" now c_acct c_key c_user c_exp secs exp=0 note="" info
  [ "${1:-}" = --force ] && force=1
  if [ ! -f "$SSH_KEY" ]; then
    step "Creating SSH key $SSH_KEY"
    mkdir -p "$(dirname "$SSH_KEY")"
    ssh-keygen -t ed25519 -f "$SSH_KEY" -C psc-browser-tunnel || die "ssh-keygen failed"
  fi
  pub=$(tr -d '\r\n' < "$SSH_KEY.pub")
  acct=$(active_account)
  now=$(date +%s)
  if [ "$force" = 0 ] && [ -f "$cache" ]; then
    c_acct=$(sed -n 's/^account=//p' "$cache"); c_key=$(sed -n 's/^key=//p' "$cache")
    c_user=$(sed -n 's/^user=//p' "$cache"); c_exp=$(sed -n 's/^expires=//p' "$cache")
    if [ "$c_acct" = "$acct" ] && [ "$c_key" = "$pub" ] && [ -n "$c_user" ] &&
      { [ "$c_exp" = 0 ] || [ "${c_exp:-0}" -gt $((now + 3600)) ]; }; then
      OSL_USER=$c_user
      ok "OS Login key already in your profile (user $OSL_USER)"
      return 0
    fi
  fi
  [ -n "$OS_LOGIN_KEY_TTL" ] && note=", expires in $OS_LOGIN_KEY_TTL"
  # Adding a key that's already in the profile leaves its expiry as it was (tested
  # 2026-12-14); `ssh-keys update --ttl` renews it. So read the profile first.
  resolve_py
  info=$(gcloud compute os-login describe-profile --project "$PROJECT" --format=json | py "$CHECKS" oslogin-user "$SSH_KEY.pub") \
    || info=""
  OSL_USER=${info%%$'\t'*}
  if [ "${info#*$'\t'}" = present ]; then
    if [ -n "$OS_LOGIN_KEY_TTL" ]; then
      step "Renewing $SSH_KEY.pub in your OS Login profile$note"
      gcloud compute os-login ssh-keys update --key-file="$SSH_KEY.pub" --ttl="$OS_LOGIN_KEY_TTL" --project "$PROJECT" --format=none \
        || die "renewing the key in OS Login failed"
    fi
  else
    step "Adding $SSH_KEY.pub to your OS Login profile$note"
    if [ -n "$OS_LOGIN_KEY_TTL" ]; then
      gcloud compute os-login ssh-keys add --key-file="$SSH_KEY.pub" --ttl="$OS_LOGIN_KEY_TTL" --project "$PROJECT" --format=none \
        || die "adding the key to OS Login failed"
    else
      gcloud compute os-login ssh-keys add --key-file="$SSH_KEY.pub" --project "$PROJECT" --format=none || die "adding the key to OS Login failed"
    fi
    if [ -z "$OSL_USER" ]; then
      OSL_USER=$(gcloud compute os-login describe-profile --project "$PROJECT" --format=json | py "$CHECKS" oslogin-user) \
        || die "couldn't read your OS Login profile"
    fi
  fi
  [ -n "$OSL_USER" ] || die "your OS Login profile has no POSIX account"
  if [ -n "$OS_LOGIN_KEY_TTL" ]; then
    secs=$(py "$CHECKS" ttl-seconds "$OS_LOGIN_KEY_TTL")
    if [ -n "$secs" ]; then exp=$((now + secs)); else exp=$now; fi
  fi
  mkdir -p "$STATE_DIR"
  printf 'account=%s\nkey=%s\nuser=%s\nexpires=%s\n' "$acct" "$pub" "$OSL_USER" "$exp" > "$cache"
  ok "OS Login user $OSL_USER"
}

guest_host_keys() {
  gcloud compute instances get-guest-attributes "$VM_NAME" --zone "$ZONE" --project "$PROJECT" \
    --query-path=hostkeys/ --format='value(key,value)' 2>/dev/null || true
}

# Writes the VM's host keys, published as guest attributes, to a known_hosts file of its own.
# --prefer-cache uses the file from an earlier run: the keys only change when the VM is
# created again, and a failed connection fetches them again.
STRICT=accept-new
init_known_hosts() {
  local kh="$STATE_DIR/known_hosts-$VM_NAME" keys n ga i
  mkdir -p "$STATE_DIR"
  if [ "${1:-}" = --prefer-cache ] && [ -s "$kh" ]; then
    ok "Host keys from an earlier run; ssh checks them strictly"
    STRICT=yes
    return 0
  fi
  keys=$(guest_host_keys)
  if [ -z "$keys" ]; then
    # A VM that has just been created publishes its keys once the guest agent is up.
    resolve_py
    ga=$(gcloud compute instances describe "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --format=json 2>/dev/null |
      py -c 'import json,sys
try: d = json.load(sys.stdin)
except ValueError: d = {}
print(next((i.get("value", "") for i in (d.get("metadata") or {}).get("items") or [] if i.get("key") == "enable-guest-attributes"), ""))' || true)
    case "$ga" in
      [Tt][Rr][Uu][Ee])
        gray "  (waiting for the VM to publish its host keys; it is still starting)"
        for i in $(seq 1 24); do
          sleep 5
          keys=$(guest_host_keys)
          [ -n "$keys" ] && break
        done ;;
    esac
  fi
  if [ -n "$keys" ]; then
    printf '%s\n' "$keys" | awk -F'\t' -v h="$VM_NAME" 'NF >= 2 { print h, $1, $2 }' > "$kh"
    n=$(wc -l < "$kh" | tr -d ' ')
    ok "Host keys from the VM's guest attributes ($n); ssh checks them strictly"
    STRICT=yes
  else
    warn "The VM publishes no host keys (enable-guest-attributes isn't TRUE, or the guest agent isn't running); ssh accepts the first key it sees"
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
# then). Prints the output; returns ssh's exit code. The first attempt uses a tunnel started
# earlier with start_iap_nowait, if it's still running.
vm_script() {
  local script=$1 attempts=${2:-1} i rc=255 opened
  for i in $(seq 1 "$attempts"); do
    rc=255; IAP_ERR=; opened=0
    if [ "$i" = 1 ] && [ -n "$IAP_PID" ] && kill -0 "$IAP_PID" 2>/dev/null; then
      if wait_iap; then opened=1; else warn "The IAP tunnel to port 22 didn't open: $IAP_ERR"; fi
    else
      stop_iap
      start_iap 22 && opened=1
    fi
    if [ "$opened" = 1 ]; then
      set_ssh_opts
      rc=0
      printf '%s\n' "$script" | ssh "${SSH_OPTS[@]}" "$OSL_USER@127.0.0.1" 'bash -s' || rc=$?
      stop_iap
    fi
    [ "$rc" -ne 255 ] && return "$rc"
    if [ "$i" -lt "$attempts" ]; then
      case "$IAP_ERR" in
        *"Local port ["*"] is not available"*)
          warn "Attempt $i of $attempts failed: the local port was taken. Retrying with another"; continue ;;
      esac
      warn "Attempt $i of $attempts failed; the VM may still be starting. Retrying in 15 seconds"
      sleep 15
    fi
  done
  return "$rc"
}

# The VM's status (RUNNING, TERMINATED, ...), empty when it doesn't exist.
vm_status() {
  gcloud compute instances describe "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --format='value(status)' 2>/dev/null || true
}

# Starts the VM if it's stopped or suspended, and waits until it runs. Sets STARTED_VM=1 if it
# had to start it.
STARTED_VM=0
start_jump_vm() {
  local st i
  st=$(vm_status)
  [ -n "$st" ] || die "VM $VM_NAME doesn't exist in $PROJECT, $ZONE. Create it with ./psc.sh setup or $SELF_PATH up"
  STARTED_VM=0
  [ "$st" = RUNNING ] && return 0
  STARTED_VM=1
  # A VM that's still stopping (for example right after an AUTO_STOP close) or starting is
  # waited for, then started or resumed.
  for i in $(seq 1 60); do
    case "$st" in
      RUNNING) return 0 ;;
      TERMINATED|STOPPED)
        step "Starting $VM_NAME (it was stopped)"
        gray "+ gcloud compute instances start $VM_NAME --zone $ZONE --project $PROJECT --quiet"
        gcloud compute instances start "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --quiet || die "starting $VM_NAME failed"
        return 0 ;;
      SUSPENDED)
        step "Resuming $VM_NAME"
        gray "+ gcloud compute instances resume $VM_NAME --zone $ZONE --project $PROJECT --quiet"
        gcloud compute instances resume "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --quiet || die "resuming $VM_NAME failed"
        return 0 ;;
      *)
        [ "$i" = 1 ] && step "$VM_NAME is $st; waiting"
        sleep 3
        st=$(vm_status) ;;
    esac
  done
  warn "$VM_NAME is still $st"
}

# The tunnel that `tunnel` keeps open, from its state file. A file left by a tunnel that's
# gone is removed. The process start time guards against a reused process ID.
proc_start() { ps -o lstart= -p "$1" 2>/dev/null | sed 's/^ *//; s/ *$//'; }
state_value() { sed -n "s/^$1=//p" "$TUNNEL_STATE" 2>/dev/null; }
tunnel_open() {
  [ -f "$TUNNEL_STATE" ] || return 1
  local pid start
  pid=$(state_value pid); start=$(state_value pid_start)
  if [ -n "$pid" ] && [ -n "$start" ] && [ "$(proc_start "$pid")" = "$start" ]; then return 0; fi
  rm -f "$TUNNEL_STATE" "$TUNNEL_STATE.stop"
  return 1
}

# The main process of the Chrome that uses the tunnel's profile, if it's running.
# The profile path goes in through the environment, not awk's arguments, so that awk's own
# command line doesn't match.
tunnel_chrome_pid() {
  ps -A -ww -o pid= -o args= 2>/dev/null | PSC_D="--user-data-dir=$CHROME_PROFILE_DIR" awk '
    BEGIN { d = ENVIRON["PSC_D"] }
    $0 ~ /--type=/ { next }
    found { next }
    { i = index($0, d); if (!i) next; c = substr($0, i + length(d), 1); if (c == "" || c == " ") { print $1; found = 1 } }'
}

# The command line of the tunnel's running Chrome, if it's running.
tunnel_chrome_args() {
  local pid
  pid=$(tunnel_chrome_pid)
  if [ -n "$pid" ]; then ps -ww -o args= -p "$pid" 2>/dev/null || true; fi
}

# True for 30 seconds after another run of this script closed the tunnel's Chrome to start it again.
chrome_restarting() {
  local at
  at=$(cat "$TUNNEL_STATE.restart" 2>/dev/null || true)
  case "$at" in ""|*[!0-9]*) return 1 ;; esac
  [ $(( $(date +%s) - at )) -lt 30 ]
}

# Closes the tunnel's Chrome, whose proxy is gone once the tunnel closes: SIGTERM, which
# Chrome takes as a normal quit, then SIGKILL if it's still running after 5 seconds.
close_tunnel_chrome() {
  local pid i
  pid=$(tunnel_chrome_pid)
  [ -n "$pid" ] || return 0
  kill "$pid" 2>/dev/null || return 0
  for i in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$pid" 2>/dev/null || return 0; sleep 0.5; done
  kill -9 "$pid" 2>/dev/null || true
}

# Asks a question with a default answer; the default when there's no terminal.
ask_yes() {
  local prompt=$1 def=${2:-Y} a hint="[Y/n]"
  [ "$def" = N ] && hint="[y/N]"
  if [ ! -t 0 ]; then [ "$def" = Y ]; return; fi
  read -r -p "$prompt $hint " a || a=""
  [ -z "$a" ] && { [ "$def" = Y ]; return; }
  case "$a" in [Yy]*) return 0 ;; *) return 1 ;; esac
}

# --------------------------------------------------------------------------- commands

cmd_find_settings() { checks find-settings "$@"; }

cmd_up() {
  need PROJECT NETWORK_PROJECT REGION ZONE NETWORK SUBNET
  show_account
  [ "$DRY_RUN" = 1 ] && step "DRY_RUN=1: changes are printed, not made"

  # What already exists, read side by side.
  bg_read apis services list --enabled --project "$PROJECT" --format='value(config.name)'
  bg_read rule compute firewall-rules describe "$FW_RULE" --project "$NETWORK_PROJECT" --format='value(name)'
  # Rules and policies already on the network, in case one lets IAP in without this tool's rule.
  bg_read eff compute networks get-effective-firewalls "$NETWORK" --project "$NETWORK_PROJECT" --format=json
  bg_read order compute networks describe "$NETWORK" --project "$NETWORK_PROJECT" \
    --format='value(networkFirewallPolicyEnforcementOrder)'
  bg_read vm compute instances describe "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --format='value(name)'
  bg_read eps compute forwarding-rules list --project "$NETWORK_PROJECT" --regions "$REGION" \
    --filter="target~serviceAttachments" --format=json
  bg_join

  step "APIs in $PROJECT"
  local enabled missing="" a
  enabled=$(bg_out apis) || true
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
  local make_rule=1
  if [ -n "$(bg_out rule)" ]; then
    ok "Already exists; left as it is"; make_rule=0
  elif [ ! -s "$BG_DIR/eff.out" ] || ! bg_out eff >/dev/null; then
    warn "Couldn't read the rules already on $NETWORK (needs compute.networks.getEffectiveFirewalls); creating this one"
  elif checks iap-allowed "$BG_DIR/eff.out" "$(bg_out order | tr -d '\r' || true)"; then
    make_rule=0
  fi
  if [ "$make_rule" = 1 ]; then
    change gcloud compute firewall-rules create "$FW_RULE" --project "$NETWORK_PROJECT" \
      --network "$NETWORK" --direction INGRESS --action ALLOW --rules tcp:22,tcp:3389 \
      --source-ranges "$IAP_RANGE" --target-tags "$TAG" --description "IAP TCP forwarding to the PSC jump VM"
  fi

  local subnet_uri="projects/$NETWORK_PROJECT/regions/$REGION/subnetworks/$SUBNET"
  step "VM $VM_NAME in $ZONE on $subnet_uri (no external IP, no service account)"
  if [ -n "$(bg_out vm)" ]; then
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
  # Also says whether the firewalls let the VM send tcp:443 to them.
  checks up-endpoints "$BG_DIR/eps.out" "$BG_DIR/eff.out" "$(bg_out order | tr -d '\r' || true)" || true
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
  # gcloud takes a second or two to start the IAP tunnel; it does that while the key and the
  # host keys are read. cleanup stops it if anything fails before vm_script.
  start_iap_nowait 22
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
  # Chrome reads its proxy flags only when it starts. If the tunnel's profile is already open, a
  # new start hands its URL to that Chrome, which keeps the proxy flags it started with, so in
  # split mode another workspace's URL would go direct instead of through the tunnel. A tunnel
  # Chrome started with other proxy flags is closed first. ps joins the arguments with spaces, so
  # a flag matches only up to a space or the end of the line (port 1080 doesn't match 10800).
  local running a
  running=$(tunnel_chrome_args)
  if [ -n "$running" ]; then
    for a in "${proxy_args[@]}"; do
      case "$running" in
        *"$a "*|*"$a") ;;
        *) warn "The tunnel's Chrome is open with other proxy settings (another workspace, mode, or port); closing it so the new ones apply"
           # The marker tells an open tunnel that its Chrome is restarting, so it stays open.
           mkdir -p "$STATE_DIR"; date +%s > "$TUNNEL_STATE.restart"
           close_tunnel_chrome; break ;;
      esac
    done
  fi
  local args=(--user-data-dir="$CHROME_PROFILE_DIR" --no-first-run --no-default-browser-check "${proxy_args[@]}" "https://$h/")
  if [ "$(uname)" = Darwin ]; then
    if ! open -na "Google Chrome" --args "${args[@]}" 2>/dev/null; then
      warn "Couldn't start Google Chrome. Install it from https://www.google.com/chrome/, or start it with:"
      printf ' %q' "${args[@]}"; echo
      return 0
    fi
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

# Starts ssh -D through the IAP tunnel and waits for the proxy. On a failure it fetches the host
# keys and adds the OS Login key again (in case either changed), then retries: a VM that has
# just started needs up to a minute before sshd answers.
open_proxy() {
  local attempts=$1 i w
  for i in $(seq 1 "$attempts"); do
    if [ -z "$IAP_PID" ] || ! kill -0 "$IAP_PID" 2>/dev/null; then start_iap_nowait 22; fi
    # gcloud tests the connection when it starts and quits if port 22 doesn't answer (4003),
    # which is what a starting VM does for up to a minute.
    if ! wait_iap; then
      if [ "$i" -eq "$attempts" ]; then warn "The IAP tunnel to port 22 didn't open: $IAP_ERR"; return 1; fi
      warn "IAP can't reach the VM's port 22 yet (attempt $i of $attempts); the VM may still be starting. Retrying in 5 seconds"
      sleep 5
      continue
    fi
    set_ssh_opts
    ssh "${SSH_OPTS[@]}" -N -D "127.0.0.1:$SOCKS_PORT" -o ExitOnForwardFailure=yes \
      -o ServerAliveInterval=15 -o ServerAliveCountMax=3 "$OSL_USER@127.0.0.1" &
    SSH_PID=$!
    for w in $(seq 1 60); do
      kill -0 "$SSH_PID" 2>/dev/null || break
      port_open "$SOCKS_PORT" && return 0
      sleep 0.5
    done
    stop_ssh
    [ "$i" -eq "$attempts" ] && break
    if [ "$i" -eq 1 ]; then init_known_hosts; init_oslogin_key --force; fi
    warn "The proxy didn't open (attempt $i of $attempts); the VM may still be starting. Retrying in 10 seconds"
    sleep 10
  done
  return 1
}

cmd_tunnel() {
  local browser=1 keep_vm=0 a h attempts=3 how vm_note="" seen=0 missing=0 since rc chrome_pid="" pass=0
  for a in "$@"; do
    case "$a" in
      --no-browser) browser=0 ;;
      --keep-vm) keep_vm=1 ;;
      --pause-on-error) PAUSE_ON_ERROR=1 ;;
      *) die "unknown option $a" ;;
    esac
  done
  need PROJECT ZONE
  case "$MODE" in split|all) ;; *) die "MODE must be split or all" ;; esac
  h=$(ws_host)

  if tunnel_open; then
    ok "The tunnel is already open on 127.0.0.1:$(state_value socks), since $(state_value started)"
    # Chrome must use the port the open tunnel listens on, even if SOCKS_PORT changed since.
    SOCKS_PORT=$(state_value socks)
    [ "$browser" = 1 ] && launch_chrome "$h"
    return 0
  fi
  port_open "$SOCKS_PORT" && die "Port $SOCKS_PORT is in use by another program; set SOCKS_PORT to a free port"
  show_account

  # gcloud takes a few seconds to load; let it do that while the checks below run.
  start_iap_nowait 22
  start_jump_vm
  [ "$AUTO_STOP" = 1 ] && [ "$keep_vm" = 0 ] && STOP_VM=1
  init_oslogin_key
  init_known_hosts --prefer-cache
  [ "$STARTED_VM" = 1 ] && attempts=20

  step "SOCKS5 proxy on 127.0.0.1:$SOCKS_PORT through $VM_NAME (IAP); browser mode: $MODE"
  open_proxy "$attempts" || die "the proxy on port $SOCKS_PORT didn't open"
  TUNNEL_OPENED=1
  ok "Proxy open on 127.0.0.1:$SOCKS_PORT"
  mkdir -p "$STATE_DIR"
  rm -f "$TUNNEL_STATE.stop" "$TUNNEL_STATE.restart"
  printf 'socks=%s\npid=%s\npid_start=%s\nstarted=%s\nmode=%s\n' \
    "$SOCKS_PORT" "$$" "$(proc_start $$)" "$(date '+%Y-%m-%d %H:%M')" "$MODE" > "$TUNNEL_STATE"
  [ "$browser" = 1 ] && launch_chrome "$h"
  [ "$STOP_VM" = 1 ] && vm_note=", and stops the VM"
  if [ "$browser" = 0 ]; then
    step "Ctrl-C or ./psc.sh stop closes the tunnel$vm_note."
  else
    if [ "$(uname)" = Darwin ]; then how="Quitting the tunnel's Chrome (Cmd-Q; closing its window leaves Chrome running)"
    else how="Closing the tunnel's Chrome window"; fi
    step "$how closes the tunnel$vm_note. So do Ctrl-C and ./psc.sh stop."
  fi

  # Checked every second. Chrome's main process is watched by its process ID, which costs next
  # to nothing; the process list is read until Chrome is found, after that process ends, and
  # every 30 seconds in case the ID was reused. Two misses in a row mean it was closed, so a
  # Chrome that restarts itself (after an update, for example) doesn't close the tunnel. Misses
  # don't count for 30 seconds after another run of this script restarts the tunnel's Chrome.
  since=$(date +%s)
  while true; do
    sleep 1
    pass=$((pass + 1))
    if [ -f "$TUNNEL_STATE.stop" ]; then step "Stop requested"; break; fi
    if [ "$browser" = 1 ] && { [ -z "$chrome_pid" ] || ! kill -0 "$chrome_pid" 2>/dev/null || [ $((pass % 30)) = 0 ]; }; then
      chrome_pid=$(tunnel_chrome_pid)
      if [ -n "$chrome_pid" ]; then seen=1; missing=0; rm -f "$TUNNEL_STATE.restart"
      elif [ "$seen" = 1 ] && chrome_restarting; then missing=0
      elif [ "$seen" = 1 ]; then
        missing=$((missing + 1))
        if [ "$missing" -ge 2 ]; then step "The tunnel's Chrome was closed"; break; fi
      elif [ $(( $(date +%s) - since )) -gt 60 ]; then
        # Chrome never showed up with this profile; keep the tunnel until Ctrl-C.
        browser=0
        warn "Chrome with the tunnel's profile isn't running; Ctrl-C closes the tunnel"
      fi
    fi
    if ! kill -0 "$SSH_PID" 2>/dev/null; then
      rc=0; wait "$SSH_PID" 2>/dev/null || rc=$?
      SSH_PID=
      warn "The connection dropped (ssh exited with $rc); reconnecting"
      stop_iap
      if open_proxy 20; then ok "Reconnected"; else bad "Couldn't reconnect"; break; fi
    fi
  done
}

cmd_test_path() {
  need PROJECT ZONE WORKSPACE_REGION
  show_account
  local h failed=0 out ep peers not_iap n s r rc=0
  h=$(ws_host)
  port_open "$SOCKS_PORT" || die "nothing listens on 127.0.0.1:$SOCKS_PORT; start $0 tunnel first"
  checks test-path-local || failed=$((failed + 1))

  step "On $VM_NAME"
  # gcloud starts the IAP tunnel while the key and the host keys are read.
  start_iap_nowait 22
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

  # The reads, side by side: the VM, the rule, and other VMs that carry the rule's tag.
  local projects i=0 vm_exists rule_exists
  projects=$(printf '%s\n%s\n' "$PROJECT" "$NETWORK_PROJECT" | sort -u)
  bg_read vm compute instances describe "$VM_NAME" --zone "$ZONE" --project "$PROJECT" --format='value(name)'
  bg_read rule compute firewall-rules describe "$FW_RULE" --project "$NETWORK_PROJECT" --format='value(name)'
  for p in $projects; do
    bg_read "others$i" compute instances list --project "$p" --filter="tags.items=$TAG AND name!=$VM_NAME" --format='value(name)'
    i=$((i + 1))
  done
  bg_join
  vm_exists=$(bg_out vm) || true
  rule_exists=$(bg_out rule) || true

  step "VM $VM_NAME in $PROJECT, $ZONE"
  if [ -n "$vm_exists" ]; then
    change gcloud compute instances delete "$VM_NAME" --zone "$ZONE" --project "$PROJECT" ${quiet:+"$quiet"} \
      || warn "VM $VM_NAME not deleted"
  else
    ok "Not found; nothing to delete"
  fi

  step "Firewall rule $FW_RULE in $NETWORK_PROJECT"
  local list list_failed=""
  i=0
  for p in $projects; do
    if list=$(bg_out "others$i"); then
      others="$others $(printf '%s' "$list" | tr '\n' ' ')"
    else
      list_failed="$list_failed $p"
    fi
    i=$((i + 1))
  done
  others=$(echo $others)
  if [ -z "$rule_exists" ]; then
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
    # The next run adds the key again instead of trusting the record of an earlier add.
    [ "$DRY_RUN" = 1 ] || rm -f "$STATE_DIR/oslogin.cache"
  elif [ -n "$OS_LOGIN_KEY_TTL" ]; then
    ok "The OS Login key expires on its own (OS_LOGIN_KEY_TTL=$OS_LOGIN_KEY_TTL); --remove-key takes it off now"
  fi
  step "Done. The Chrome profile in $CHROME_PROFILE_DIR is kept; delete the folder if you don't need it"
}

cmd_setup() {
  step "Setup 1 of 5: settings"
  # --use-file: a settings file that already has every required setting, typed by hand or
  # found before, is offered as it is, and in place of a search that fails.
  "$SELF_PATH" find-settings "$@" --use-file || return 1
  # find-settings may have written the file; a fresh run reads it.
  exec "$SELF_PATH" _setup2
}

cmd_setup2() {
  local st v
  [ -f "$CONFIG" ] || { bad "No settings file was written; setup stops here"; return 1; }
  step "Setup 2 of 5: your roles"
  # Once the VM exists, setup doesn't create it, so it checks only what using it needs.
  st=$(vm_status)
  if [ -n "$st" ]; then
    gray "  $VM_NAME already exists, so this checks the roles for using it, not for creating it"
    "$SELF_PATH" test-iam --commands "$USE_COMMANDS" || { bad "Grant the roles above (or ask someone who can), then run ./psc.sh setup again"; return 1; }
  else
    "$SELF_PATH" test-iam || { bad "Grant the roles above (or ask someone who can), then run ./psc.sh setup again"; return 1; }
  fi

  step "Setup 3 of 5: the jump VM"
  if [ -n "$st" ]; then
    ok "$VM_NAME already exists ($st)"
  else
    ask_yes "Create $VM_NAME in $PROJECT and its firewall rule? It costs about \$13 a month while it runs (an e2-small in us-central1, at list prices)" Y || return 1
    "$SELF_PATH" up || return 1
  fi

  step "Setup 4 of 5: checks"
  "$SELF_PATH" test-firewall || { bad "Fix the firewall findings above, then run ./psc.sh setup again"; return 1; }
  "$SELF_PATH" check || { bad "The VM cannot reach the workspace through the endpoint; see Troubleshooting in the README"; return 1; }

  step "Setup 5 of 5: convenience"
  if ! grep -q '^[[:space:]]*AUTO_STOP=' "$CONFIG"; then
    v=0
    ask_yes "Stop the VM whenever you close the tunnel? It then costs under \$1 a month instead of about \$13, and opening the tunnel takes about 40 seconds longer" N && v=1
    checks write-settings "AUTO_STOP=$v"
  fi
  ask_yes "Add a Desktop shortcut that opens the workspace through the tunnel?" Y && cmd_shortcut
  ok "Setup done. Next time, use the shortcut or ./psc.sh"
  ask_yes "Open the tunnel now?" Y && exec "$SELF_PATH" tunnel
  return 0
}

cmd_stop() {
  local pid i
  tunnel_open || { ok "No tunnel is open"; return 0; }
  pid=$(state_value pid)
  date > "$TUNNEL_STATE.stop"
  step "Asking the tunnel (process $pid) to close"
  for i in $(seq 1 20); do [ -f "$TUNNEL_STATE" ] || break; sleep 0.5; done
  if [ -f "$TUNNEL_STATE" ]; then
    warn "It didn't answer; ending process $pid and what it started"
    pkill -P "$pid" 2>/dev/null || true
    kill "$pid" 2>/dev/null || true
    rm -f "$TUNNEL_STATE" "$TUNNEL_STATE.stop"
    close_tunnel_chrome
  fi
  ok "Tunnel closed"
}

cmd_status() {
  local st pid
  step "Settings"
  if [ -f "$CONFIG" ]; then ok "$CONFIG"; else bad "No settings file at $CONFIG; run ./psc.sh setup"; return 0; fi
  echo "  Workspace  $WORKSPACE_URL"
  echo "  VM         $VM_NAME in $PROJECT, $ZONE"
  echo "  Mode       $MODE, SOCKS port $SOCKS_PORT, AUTO_STOP=$AUTO_STOP"
  show_account
  step "VM"
  st=$(vm_status)
  if [ -z "$st" ]; then warn "Doesn't exist (or you can't see it); ./psc.sh setup creates it"
  elif [ "$st" = RUNNING ]; then ok RUNNING
  else ok "$st; opening the tunnel starts it"; fi
  step "Tunnel"
  if tunnel_open; then ok "Open on 127.0.0.1:$(state_value socks) since $(state_value started), mode $(state_value mode) (process $(state_value pid))"
  else echo "  Not open"; fi
  pid=$(tunnel_chrome_pid)
  if [ -n "$pid" ]; then ok "The tunnel's Chrome is running (process $pid)"; else echo "  The tunnel's Chrome isn't running"; fi
}

cmd_check_all() {
  local rc=0 c
  "$SELF_PATH" test-firewall || rc=1
  # The roles for using the VM; test-iam on its own also checks creating and deleting it.
  "$SELF_PATH" test-iam --commands "$USE_COMMANDS" || rc=1
  "$SELF_PATH" check || rc=1
  if [ "$rc" = 0 ]; then ok "All checks passed"; else bad "Some checks failed; see above"; fi
  return "$rc"
}

# A Desktop shortcut that opens the tunnel: a .command file on macOS (it opens Terminal),
# plus an app in ~/Applications that runs it; a .desktop entry on Linux.
cmd_shortcut() {
  local name="Databricks via $VM_NAME" env_part="" cmdfile app desk entry
  [ -n "${CONFIG_FROM_ENV:-}" ] && env_part="export CONFIG=$(printf '%q' "$CONFIG"); "
  mkdir -p "$STATE_DIR"
  if [ "$(uname)" = Darwin ]; then
    cmdfile="$STATE_DIR/$name.command"
    printf '#!/bin/bash\n# Opens %s through the PSC browser tunnel.\n%scd %q && exec ./psc-browser-tunnel.sh tunnel --pause-on-error\n' \
      "$WORKSPACE_URL" "$env_part" "$SCRIPT_DIR" > "$cmdfile"
    chmod +x "$cmdfile"
    if cp "$cmdfile" "$HOME/Desktop/$name.command" 2>/dev/null; then ok "Shortcut: $HOME/Desktop/$name.command"
    else warn "Couldn't write to ~/Desktop; open $cmdfile instead"; fi
    app="$HOME/Applications/$name.app"
    mkdir -p "$HOME/Applications"
    if osacompile -o "$app" -e "do shell script \"open \" & quoted form of \"$cmdfile\"" 2>/dev/null; then
      ok "App: $app (Spotlight can find it)"
    else
      warn "Couldn't create the app in ~/Applications; the Desktop shortcut works without it"
    fi
  else
    entry="[Desktop Entry]
Type=Application
Name=$name
Comment=Opens $WORKSPACE_URL through the PSC browser tunnel
Path=$SCRIPT_DIR
Exec=${env_part:+env \"CONFIG=$(desktop_quote "$CONFIG")\" }\"$(desktop_quote "$SCRIPT_DIR/psc-browser-tunnel.sh")\" tunnel --pause-on-error
Terminal=true
Icon=google-chrome
Categories=Network;"
    desk="$HOME/.local/share/applications/databricks-via-$VM_NAME.desktop"
    mkdir -p "$(dirname "$desk")"
    if printf '%s\n' "$entry" > "$desk" && chmod +x "$desk"; then ok "Menu entry: $desk"; else warn "Couldn't write $desk"; fi
    if [ -d "$HOME/Desktop" ]; then
      if cp "$desk" "$HOME/Desktop/" 2>/dev/null && chmod +x "$HOME/Desktop/databricks-via-$VM_NAME.desktop"; then
        ok "Shortcut: $HOME/Desktop/databricks-via-$VM_NAME.desktop (your desktop may ask you to allow launching it)"
      else
        warn "Couldn't write the Desktop shortcut; the menu entry works without it"
      fi
    fi
  fi
  return 0
}

# A value for a quoted argument in a .desktop Exec line: \, " , ` and $ are escaped with a
# backslash, and % is doubled (Desktop Entry Specification, "The Exec key").
desktop_quote() { printf '%s' "$1" | sed -e 's/[\\"`$]/\\&/g' -e 's/%/%%/g'; }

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
  setup) cmd_setup "$@" ;;
  _setup2) cmd_setup2 ;;
  stop) cmd_stop ;;
  status) cmd_status ;;
  check-all) cmd_check_all ;;
  shortcut) cmd_shortcut ;;
  test-path) cmd_test_path ;;
  down) cmd_down "$@" ;;
  rdp) cmd_rdp ;;
  *) usage ;;
esac

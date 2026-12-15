#!/usr/bin/env bash
# macOS and Linux: one command for psc-browser-tunnel.sh, with the same commands as psc.cmd
# on Windows.
#
#   ./psc.sh setup       first run: settings (a complete file is used as it is), roles, VM, checks;
#                        then offers a shortcut and opens the tunnel
#   ./psc.sh             open the tunnel (setup when there are no settings yet)
#   ./psc.sh stop        close the tunnel open in another terminal
#   ./psc.sh status      settings file, VM, tunnel and Chrome
#   ./psc.sh check       the firewall, roles and workspace checks
#   ./psc.sh path        where the traffic goes, while the tunnel is open
#   ./psc.sh shortcut    a Desktop shortcut (on macOS, also an app in ~/Applications) that opens the tunnel
#   ./psc.sh remove      delete the VM and the firewall rule
#   ./psc.sh settings    find the settings again
#
# Arguments after the command go to the step, for example ./psc.sh start --no-browser --keep-vm.

set -euo pipefail
dir=$(cd "$(dirname "$0")" && pwd)
tool="$dir/psc-browser-tunnel.sh"
cfg=${CONFIG:-$dir/psc-browser-tunnel.env}

cmd=${1:-}
[ $# -gt 0 ] && shift
if [ -z "$cmd" ]; then
  if [ -f "$cfg" ]; then cmd=start; else cmd=setup; fi
fi
case "$cmd" in
  setup) exec "$tool" setup "$@" ;;
  start|open) exec "$tool" tunnel "$@" ;;
  stop|close) exec "$tool" stop ;;
  status) exec "$tool" status ;;
  check) exec "$tool" check-all ;;
  path) exec "$tool" test-path "$@" ;;
  shortcut) exec "$tool" shortcut ;;
  remove) exec "$tool" down "$@" ;;
  settings) exec "$tool" find-settings "$@" ;;
  help|-h|--help) sed -n '5,16p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) sed -n '5,16p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac

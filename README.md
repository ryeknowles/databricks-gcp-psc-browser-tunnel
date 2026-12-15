# Browser access to a private Databricks workspace on Google Cloud through IAP

This tool lets you open a Databricks on Google Cloud workspace in the browser on your own computer when the workspace only accepts traffic over inbound (front-end) Private Service Connect (PSC). It creates a small Linux jump VM in the transit VPC that holds your inbound PSC endpoint. It reaches that VM through Identity-Aware Proxy (IAP) TCP forwarding and starts a separate Chrome window that sends the workspace traffic through the VM.

- macOS and Linux: `psc.sh`, which runs `psc-browser-tunnel.sh` (one script with a command per step, with the checks in `psc_tunnel_checks.py` next to it): `./psc.sh setup` once, then a shortcut or `./psc.sh` to open the workspace. See [Quick start](#quick-start-macos-and-linux).
- Windows: `psc.cmd`, which runs the PowerShell scripts in `windows` (one per step, with the same checks): `psc setup` once, then a shortcut or `psc` to open the workspace. See [Windows computers](#windows-computers).

Both connect the same way, read the same settings file, and use their own SSH key and per-VM known hosts file (see [SSH keys and host keys](#ssh-keys-and-host-keys)).

The VM needs no external IP address, no service account, and no extra packages. It costs about $13 a month while it exists (an `e2-small` and its 10 GB disk in `us-central1`, at list prices), so remove it when you no longer need it.

## Contents

- [How it works](#how-it-works)
- [Before you start](#before-you-start)
- [Quick start (macOS and Linux)](#quick-start-macos-and-linux)
  - [Every day on macOS and Linux](#every-day-on-macos-and-linux)
- [Commands](#commands)
- [Settings](#settings)
  - [Finding the values](#finding-the-values)
- [Browser modes and sign-in](#browser-modes-and-sign-in)
- [Checking that traffic goes through the endpoint](#checking-that-traffic-goes-through-the-endpoint)
- [SSH keys and host keys](#ssh-keys-and-host-keys)
- [Organization policies and Assured Workloads](#organization-policies-and-assured-workloads)
- [Windows computers](#windows-computers)
  - [First run](#first-run)
  - [Every day on Windows](#every-day-on-windows)
  - [What each script does](#what-each-script-does)
- [Remote desktop](#remote-desktop)
- [Troubleshooting](#troubleshooting)
- [References](#references)
- [License](#license)

## How it works

```
Chrome on your computer
  │  SOCKS5 proxy on 127.0.0.1:1080 (the hostname is sent unresolved)
  ▼
ssh -D (SSH dynamic forwarding) over an IAP TCP tunnel to the VM's port 22
  │  IAP TCP forwarding from 35.235.240.0/20 to port 22
  ▼
Jump VM in the transit VPC (no external IP)
  │  resolves the workspace names through the VPC's Cloud DNS private zone
  ▼
Inbound PSC endpoint  ──▶  Databricks workspace
```

Chrome hands the hostname to the SOCKS5 proxy without resolving it locally (tested with Chrome 158; see [TESTING.md](TESTING.md)), so the names are resolved on the VM. The VM gets the inbound endpoint's IP from the transit VPC's private zone and connects there.

## Before you start

**Databricks and the transit VPC**
- A workspace with inbound PSC, and an inbound endpoint in the transit VPC that's registered in your Databricks account. Both the workspace's private access settings and context-based ingress must allow that endpoint. Context-based ingress allows all private endpoints by default, which leaves the decision to the private access settings. See [Configure inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/front-end/front-end-private-connect).
- A Cloud DNS private zone for `gcp.databricks.com` attached to the transit VPC, with A records that point to the inbound endpoint's IP. The records are for the workspace URL, the `dp-` workspace URL, and `<workspace-region>.psc-auth.gcp.databricks.com`. See [Configure DNS for Google Cloud inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/classic/psc-dns). That page also lists an `accounts.gcp.databricks.com` record, which belongs to private access to account-level resources (Beta); see [Browser modes and sign-in](#browser-modes-and-sign-in).
- A subnet for the VM in the transit VPC, in the endpoint's region.

**Your computer**
- macOS or Linux with bash, `ssh`, `ssh-keygen`, and Google Chrome (`test-path` also uses `lsof`, or `ss` on Linux); or Windows 10 or 11 with Google Chrome and the OpenSSH client (see [Windows computers](#windows-computers)). The bash script's checks run on the Python that gcloud uses.
- The Google Cloud CLI, logged in: `gcloud auth login`.

**Your computer's network**
- Outbound HTTPS (port 443) to Google. gcloud calls `*.googleapis.com`, and the IAP tunnel runs over a WebSocket to `tunnel.cloudproxy.app`. A proxy or firewall that blocks WebSockets, or inspects TLS to that host, stops the tunnel even when browsing and other gcloud commands work.
- Outbound HTTPS to the public sign-in and asset hosts that `split` mode leaves off the tunnel: `accounts.gcp.databricks.com`, your identity provider, and the Databricks UI's content hosts.
- No route to the VPC or the endpoint. That's what the tunnel is for. If your computer already has one, such as a VPN or Interconnect, only the Chrome window that `tunnel` starts uses the tunnel; see [Checking that traffic goes through the endpoint](#checking-that-traffic-goes-through-the-endpoint).
- A free local port for the SOCKS proxy: `1080` unless you set `SOCKS_PORT`. The proxy listens only on `127.0.0.1`, and nothing needs to reach your computer from outside.
- No admin rights, except to add the OpenSSH client on Windows when it's missing.

**Roles**

| Command (Windows script) | Roles |
|---|---|
| `up`, `down` (1, 7) | `roles/compute.instanceAdmin.v1` and `roles/serviceusage.serviceUsageAdmin` on the VM project. `roles/compute.securityAdmin` on the project that owns the VPC, for the firewall rule. `roles/compute.networkUser` on the subnet when the VPC is a Shared VPC in a host project. |
| `check`, `tunnel`, `test-path` (4, 5, 6) | `roles/iap.tunnelResourceAccessor`, and `roles/compute.osAdminLogin` or `roles/compute.osLogin`, on the VM project. Users from outside the project's organization also need `roles/compute.osLoginExternalUser` on that organization. Reading the VM's host keys needs `compute.instances.getGuestAttributes` (in `roles/compute.viewer`); without it, `ssh` trusts the first key it sees. |
| `find-settings`, `test-firewall` (0, 2) | Read access to the network project's forwarding rules, subnets and DNS (`roles/compute.networkViewer` and `roles/dns.reader`), and `compute.instances.get` and `compute.instances.getEffectiveFirewalls` on the VM (both in `roles/compute.viewer`) |
| `rdp` | `roles/iap.tunnelResourceAccessor` on the VM project, plus a login on the VM's RDP server |

You don't need to work these out: `test-iam` (or `3-Test-Iam.ps1`) names the ones you're missing, and prints the grants that fix them (see [What each script does](#what-each-script-does)). The VM has no service account, so OS Login users don't need `roles/iam.serviceAccountUser`. Role details: [IAP TCP forwarding](https://cloud.google.com/iap/docs/using-tcp-forwarding) and [Set up OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin).

## Quick start (macOS and Linux)

```bash
git clone https://github.com/ryeknowles/databricks-gcp-psc-browser-tunnel.git
cd databricks-gcp-psc-browser-tunnel
./psc.sh setup
```

`setup` runs the steps in order, with the same commands and questions as `psc.cmd setup` on Windows, and stops at the first problem, saying what to fix:

1. **Settings** (`find-settings`). It checks that gcloud, the OpenSSH client and Chrome are installed, offers `gcloud auth login` if no account is logged in, and searches the projects you can see for inbound PSC endpoints to Databricks. It then picks the subnet for the VM and the workspace URL from the `gcp.databricks.com` private zone. Where there's more than one endpoint, account, subnet or workspace, it shows a numbered list; press Enter for the first. It asks which project the VM goes in (Enter for the endpoint's project; give the service project with Shared VPC), shows the values, and writes `psc-browser-tunnel.env` when you say yes. To skip the search, name the project: `./psc.sh setup <project>`.
2. **Roles** (`test-iam`). If a role is missing, it prints the commands that grant just what's needed, and setup stops until someone grants them.
3. **The VM** (`up`), after asking. If it already exists, setup leaves it as it is.
4. **Checks** (`test-firewall`, then `check`, which waits for a new VM to start SSH and publish its host keys).
5. **Convenience**. It asks whether to stop the VM whenever you close the tunnel (`AUTO_STOP`; see below) and whether to add a shortcut, then opens the tunnel.

Sign in to the workspace in the Chrome window that opens.

### Every day on macOS and Linux

Double-click the shortcut, or run `./psc.sh`. On macOS, the shortcut is `Databricks via <VM_NAME>.command` on the Desktop, which opens Terminal, plus an app of the same name in `~/Applications` that Spotlight can find. On Linux, it's a `.desktop` entry in the applications menu and on the Desktop. The proxy opens in about 2 to 3 seconds when the VM is running, or about 40 to 50 seconds when it has to start the VM first (macOS test), and Chrome then opens on the workspace. Then:

- On macOS, closing the window leaves Chrome running, so quit the tunnel's Chrome (Cmd-Q) to close the tunnel. On Linux, Chrome normally exits when its last window closes, and that closes the tunnel (not tested on Linux). Ctrl-C in the terminal and `./psc.sh stop` from another one also close the tunnel, and then quit the tunnel's Chrome, whose proxy is gone (not tested on macOS or Linux).
- If the connection drops, the tunnel reconnects by itself (tested by ending its `ssh`; a real sleep or network change wasn't tested on macOS).
- Running it again while the tunnel is open just opens another Chrome window.

With `AUTO_STOP=1`, the tunnel stops the VM when it closes and starts it again the next time (costs as on Windows, below); `./psc.sh start --keep-vm` leaves it running this once.

| Command | What it does |
|---|---|
| `./psc.sh setup` | The first run, above. Safe to run again: it keeps what's already there. |
| `./psc.sh` or `./psc.sh start` | Opens the tunnel and Chrome (setup, when there are no settings yet). `--no-browser` opens only the proxy; `--keep-vm` leaves the VM running when `AUTO_STOP=1`. |
| `./psc.sh stop` | Closes the tunnel that's open in another terminal, and the tunnel's Chrome. |
| `./psc.sh status` | The settings file, the workspace, whether the VM is running, and whether the tunnel and its Chrome are open. |
| `./psc.sh check` | The firewall, roles and workspace checks. |
| `./psc.sh path` | While the tunnel is open: where the traffic goes (`test-path`). |
| `./psc.sh shortcut` | Adds the shortcut. |
| `./psc.sh settings` | Finds the settings again, for example after the endpoint moves. It changes only the values it finds and keeps the old file as `psc-browser-tunnel.env.bak`. |
| `./psc.sh remove` | Deletes the VM and the firewall rule (`down`). `--yes` skips the prompts; `--remove-key` also takes your key off OS Login. |

The steps also run one at a time as `./psc-browser-tunnel.sh <command>` (see [Commands](#commands)). `DRY_RUN=1` makes `up` and `down` print their changes instead of making them. On Windows, see [Windows computers](#windows-computers).

## Commands

Each command matches a Windows script; [What each script does](#what-each-script-does) has the detail, which applies to both except where noted.

| Command | Windows script | What it does | Changes |
|---|---|---|---|
| `find-settings [NETWORK_PROJECT] [--project VM_PROJECT] [--save] [--auto]` | `0-Find-Settings.ps1` | Checks this computer and the gcloud login, finds the inbound endpoint (in the project you name, or in every project you can see), the subnet for the VM, and the workspace URL and region from the `gcp.databricks.com` private zone, asks when there's a choice, and writes or updates the settings file. Endpoints to the regional `regional-plproxy` attachment don't count as inbound. | Nothing (writes only the local settings file) |
| `up` | `1-New-JumpVm.ps1` | Enables whichever of the Compute Engine, IAP, and OS Login APIs are off. Creates the firewall rule `allow-iap-ingress-22-3389` (tcp:22 and tcp:3389 from IAP's range, `35.235.240.0/20`, to VMs tagged `iap-jump`) and the VM, with `enable-guest-attributes=TRUE` so it publishes its SSH host keys. Lists the region's PSC endpoints to Databricks service attachments. Skips anything that already exists. | Google Cloud |
| `test-firewall` | `2-Test-Firewall.ps1` | Says whether tcp:22 from IAP's range, and tcp:443 to each PSC endpoint to Databricks on the VPC, is allowed, and by which rule or policy. It also evaluates regional system firewall policies, which Google applies right after hierarchical ones, and shows rules that match on network context as `unknown`. | Nothing |
| `test-iam [--commands up,check,...] [--member group:...] [--terraform]` | `3-Test-Iam.ps1` | Which permissions each command needs that your account lacks, and the grants that fix them | Nothing |
| `check` | `4-Test-Workspace.ps1` | Runs on the VM: resolves the workspace URL, the `dp-` URL, `<workspace-region>.psc-auth.gcp.databricks.com`, `<workspace-region>.psc.gcp.databricks.com`, and `accounts.gcp.databricks.com`, then calls the workspace over HTTPS. Retries while a new VM is still starting. | Your OS Login profile |
| `tunnel [--no-browser] [--keep-vm]` | `5-Start-Tunnel.ps1` | Opens the SOCKS5 proxy on `127.0.0.1:1080` through IAP and starts Chrome with its own profile, so your usual Chrome profile and its proxy settings stay as they are. Starts the VM if it's stopped (with `AUTO_STOP=1`, stops it again on close), reconnects when the connection drops, and closes when the tunnel's Chrome quits. Started while a tunnel is open, it opens another Chrome window. `--no-browser` opens only the proxy. | Your OS Login profile; starts and stops the VM |
| `test-path` | `6-Test-TrafficPath.ps1` | While the tunnel is open: where the browser's workspace traffic goes, on this computer and on the VM | Your OS Login profile |
| `down [--yes] [--remove-key]` | `7-Remove-JumpVm.ps1` | Deletes the VM, then the firewall rule unless another VM in the project carries its tag, and the VM's known hosts file. `--yes` skips gcloud's prompts; `--remove-key` takes your key off OS Login. | Google Cloud |
| `setup [project]`, `stop`, `status`, `check-all`, `shortcut` | `psc.cmd` | What `./psc.sh setup`, `stop`, `status`, `check` and `shortcut` run | As described in [Every day on macOS and Linux](#every-day-on-macos-and-linux) |
| `rdp` | | Forwards `localhost:3389` to the VM's port 3389 through IAP | Nothing |

## Settings

Set these in `psc-browser-tunnel.env` (next to the script) or as environment variables. The bash script and the Windows scripts read the same file. Environment variables win over the file, so `MODE=all ./psc-browser-tunnel.sh tunnel` works with `MODE=split` in the file. `CONFIG=<file>` points to another settings file.

| Setting | Required | Default | Meaning |
|---|---|---|---|
| `PROJECT` | Yes | | Project for the VM |
| `NETWORK_PROJECT` | | `PROJECT` | Project that owns the transit VPC (the Shared VPC host project, if any); the firewall rule goes here |
| `REGION` | Yes | | The inbound endpoint's region, for the VM |
| `WORKSPACE_REGION` | | `REGION` | The workspace's region, for the `psc-auth` and `psc` names in `check`. It differs from `REGION` only when context-based ingress lets an endpoint in another region serve the workspace. |
| `ZONE` | | `<REGION>-b` | Zone for the VM |
| `NETWORK` | Yes | | Transit VPC name |
| `SUBNET` | Yes | | Subnet in `REGION` for the VM |
| `WORKSPACE_URL` | Yes | | `https://<workspace-id>.<n>.gcp.databricks.com` |
| `GCLOUD_ACCOUNT` | | active account | gcloud account to use, without changing the active configuration |
| `VM_NAME` | | `psc-jump-vm` | VM name |
| `MACHINE_TYPE` | | `e2-small` | Machine type |
| `IMAGE_FAMILY`, `IMAGE_PROJECT` | | `debian-12`, `debian-cloud` | Boot image |
| `KMS_KEY` | | | Cloud KMS key for the boot disk, when CMEK is required |
| `LABELS` | | `purpose=psc-jump` | VM labels, for example an owner or a delete-after date |
| `TAG`, `FW_RULE` | | `iap-jump`, `allow-iap-ingress-22-3389` | Network tag and firewall rule name |
| `MODE` | | `split` | Browser mode for `tunnel`: `split` or `all` |
| `SOCKS_PORT`, `RDP_PORT` | | `1080`, `3389` | Local ports |
| `CHROME_PROFILE_DIR` | | `~/.psc-browser-tunnel/chrome-<VM_NAME>` | Chrome profile that `tunnel` uses |
| `SSH_KEY` | | `~/.ssh/psc_jump` (`~\.ssh\psc_jump` on Windows) | SSH key for OS Login, created if it's missing |
| `OS_LOGIN_KEY_TTL` | | `1d` | How long the key stays in your OS Login profile. Empty (`OS_LOGIN_KEY_TTL=`) means no expiry. |
| `DRY_RUN` | | `0` | `1` makes `up` and `down` (and `1-New-JumpVm.ps1` and `7-Remove-JumpVm.ps1`) print their changes instead of making them |
| `AUTO_STOP` | | `0` | `1` stops the VM when the tunnel closes and starts it again the next time |

### Finding the values

`./psc-browser-tunnel.sh find-settings`, or on Windows `.\windows\0-Find-Settings.ps1`, finds them, asking when there's a choice, and writes the file. By hand, these commands give them, run against the project that holds the inbound endpoint:

```bash
# NETWORK_PROJECT is this project. The inbound endpoint's target ends in plproxy-... (an endpoint
# to plproxy on a network that also has one to ngrok-... is a back-end pair, not inbound);
# its region is REGION and its network is NETWORK.
gcloud compute forwarding-rules list --project <project> --filter="target~serviceAttachments" \
  --format="table(name,region.basename(),IPAddress,network.basename(),pscConnectionStatus,target.basename())"

# SUBNET: any subnet of that network in that region
gcloud compute networks subnets list --project <project> --network <network> --regions <region>

# WORKSPACE_URL: the <workspace-id>.<n>.gcp.databricks.com record that points to the endpoint IP
gcloud dns managed-zones list --project <project> --filter="dnsName=gcp.databricks.com."
gcloud dns record-sets list --zone <zone> --project <project> --filter="type=A"
```

The workspace URL is also the address of the workspace in the Databricks account console.

## Browser modes and sign-in

When unified login is on, Databricks redirects workspace sign-in to `accounts.gcp.databricks.com` ([Configure inbound Private Service Connect with unified login](https://docs.databricks.com/gcp/en/security/network/front-end/front-end-private-connect#configure-inbound-private-service-connect-with-unified-login)). The two modes handle that redirect differently.

| Mode | What goes through the VM | Sign-in |
|---|---|---|
| `split` (default) | Only the workspace URL, the `dp-` URL, and `*.psc-auth.gcp.databricks.com`. Everything else, including `accounts.gcp.databricks.com` and your identity provider, goes directly from your computer. | Works while your computer can reach `accounts.gcp.databricks.com` and your identity provider. This is how a corporate network behaves when its DNS sends only the workspace names to the inbound endpoint. |
| `all` | Everything from that Chrome window, as for a browser inside the transit VPC. | Stops at `accounts.gcp.databricks.com` unless the private zone has a record for it. That record, and reaching unified login through an endpoint, are part of private access to account-level resources, which is in Beta and needs the account-level context-based ingress policy to allow the endpoint. Identity provider pages also need outbound internet access from the VM, for example Cloud NAT. In testing, `accounts.google.com` answered through Private Google Access without NAT, and `login.microsoftonline.com` didn't. |

Use `split` for day-to-day access. Use `MODE=all ./psc-browser-tunnel.sh tunnel` to see what a browser inside the transit VPC sees.

Chrome takes the proxy settings when it starts the profile in `CHROME_PROFILE_DIR`. Close any window that uses that profile before you run `tunnel` again or switch modes.

## Checking that traffic goes through the endpoint

If your computer can already reach the endpoint another way, such as a VPN or Interconnect, only the Chrome window that `tunnel` starts uses the tunnel. Your other browsers keep reaching the workspace the other way. `./psc-browser-tunnel.sh test-path` (on Windows, `.\windows\6-Test-TrafficPath.ps1`), run while the tunnel is open, checks all of this and reports which programs bypass the tunnel. By hand:

- `check` should show the inbound endpoint's IP for the workspace URL, the `dp-` URL, and the `psc-auth` name, and an HTTPS response (for example 303) from that IP. `<workspace-region>.psc.gcp.databricks.com` and `accounts.gcp.databricks.com` show `does not resolve` unless you added those records; `split` mode doesn't need them.
- While you're signed in, list the VM's HTTPS connections. With `roles/compute.osAdminLogin`, which gives sudo, you can see which process holds each one. The connections that `sshd` holds carry the browser traffic, and they should go to the endpoint's IP:

  ```bash
  gcloud compute ssh psc-jump-vm --zone <ZONE> --project <PROJECT> --tunnel-through-iap \
    --command 'sudo ss -tnp state established "( dport = :443 )"'
  ```

  `gcloud compute ssh` uses its own key and known hosts file, not the tunnel's.

  With `roles/compute.osLogin` (no sudo), run `ss -tn state established "( dport = :443 )"` instead. It lists the destinations without the process names. Connections from the Google guest agents (`google_guest_agent`, `google_osconfig`, and others) go to Google APIs and aren't browser traffic.
- On the VM, `ss -tn state established "( sport = :22 )"` lists the SSH sessions. Each should come from IAP's range, `35.235.240.0/20`, not from your own network.
- On your computer, the Chrome window that `tunnel` started should connect only to `127.0.0.1:<SOCKS_PORT>` and to public addresses (the sign-in pages and the Databricks UI assets). A connection from it to the endpoint's private IP would mean the workspace traffic bypasses the tunnel.

## SSH keys and host keys

The bash script and the Windows scripts use an SSH key of their own (`SSH_KEY`, created if it's missing) and add it to your OS Login profile for `OS_LOGIN_KEY_TTL` (one day by default). Both renew it only when it has less than an hour left, and the tunnel also when a connection fails. Adding a key that's already in the profile leaves its expiry as it was (tested), so both renew it with `gcloud compute os-login ssh-keys update --ttl`. Their OS Login calls name `PROJECT`, so they work when gcloud's default project is in another organization. `ssh` checks the VM's host key against the keys the VM publishes as guest attributes; both wait for a VM that has just been created to publish them. A VM created without `enable-guest-attributes` publishes none, and `ssh` then trusts the first key it sees. Each VM gets its own known hosts file in `~/.psc-browser-tunnel`, so a VM that's deleted and created again doesn't trip a host-key warning; `down` and `7-Remove-JumpVm.ps1` delete it. The tunnel reuses that file and fetches the keys again when a connection fails.

Each command opens its own IAP tunnel on a free local port, so the checks can run while the tunnel is open. In the Windows test, a check's SSH session sometimes stayed open on the VM for about ten minutes after the check ended, until IAP closed it; that's harmless.

## Organization policies and Assured Workloads

| Policy | How the script handles it |
|---|---|
| `compute.vmExternalIpAccess` | The VM has no external IP |
| `compute.requireShieldedVm` | The VM uses Shielded VM (secure boot, vTPM, integrity monitoring) |
| `compute.requireOsLogin` | The VM sets `enable-oslogin=TRUE` |
| `gcp.restrictNonCmekServices` | Set `KMS_KEY` to a key in an allowed location that the Compute Engine service agent can use |
| `compute.trustedImageProjects` | Set `IMAGE_PROJECT` and `IMAGE_FAMILY` to an allowed image, for example `rhel-cloud` and `rhel-9` |
| `gcp.resourceLocations` | Use an allowed `REGION` and `ZONE` |
| `gcp.restrictServiceUsage` | IAP (`iap.googleapis.com`) and OS Login (`oslogin.googleapis.com`) must be allowed |

Your organization may set the newer managed versions of some of these constraints (`compute.managed.*`); the script handles them the same way.

A hierarchical firewall policy, or a network firewall policy that's evaluated before VPC firewall rules, can block IAP traffic that this script's rule allows. If IAP can't reach port 22, check those policies for the `35.235.240.0/20` range.

## Windows computers

The `windows` folder has the same steps as PowerShell scripts, one per step, for Windows PowerShell 5.1 (built into Windows 10 and 11) and later. You need:

- The Google Cloud CLI, logged in: `gcloud auth login`.
- Google Chrome.
- The OpenSSH client, an optional feature of Windows 10 (version 1809 and later) and Windows 11. If `ssh` isn't found, add it ([Get started with OpenSSH for Windows](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse)). Adding it needs an administrator PowerShell: `Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0`.
- The network access in [Before you start](#before-you-start). The scripts' own IAP connections to the VM each take a free local port, so only `SOCKS_PORT` needs to be free.

To check the tools: `Get-Command gcloud, ssh, ssh-keygen` and `gcloud auth list`.

### First run

```powershell
git clone https://github.com/ryeknowles/databricks-gcp-psc-browser-tunnel.git
cd databricks-gcp-psc-browser-tunnel
.\psc.cmd setup
```

Or download the ZIP from GitHub, extract it, and double-click `psc.cmd`. `psc.cmd` runs the scripts without any change to PowerShell's execution policy.

`setup` walks through the numbered scripts in order and stops at the first problem, saying what to fix:

1. **Settings** (`0-Find-Settings.ps1`). It checks that gcloud, the OpenSSH client and Chrome are installed, offers `gcloud auth login` if no account is logged in, and searches the projects you can see for inbound PSC endpoints to Databricks. It then picks the subnet for the VM and the workspace URL from the `gcp.databricks.com` private zone. Where there's more than one endpoint, account, subnet or workspace, it shows a numbered list; press Enter for the first. It asks which project the VM goes in (Enter for the endpoint's project; give the service project with Shared VPC), shows the values, and writes `psc-browser-tunnel.env` when you say yes. To skip the search, name the project: `.\psc.cmd setup <project>`.
2. **Roles** (`3-Test-Iam.ps1`). If a role is missing, it prints the commands that grant just what's needed, and setup stops until someone grants them.
3. **The VM** (`1-New-JumpVm.ps1`), after asking. If it already exists, setup leaves it as it is.
4. **Checks** (`2-Test-Firewall.ps1`, then `4-Test-Workspace.ps1`, which waits for a new VM to start SSH).
5. **Convenience**. It asks whether to stop the VM whenever you close the tunnel (`AUTO_STOP`; see below) and whether to add a Desktop and Start menu shortcut, then opens the tunnel.

Sign in to the workspace in the Chrome window that opens.

### Every day on Windows

Double-click the shortcut, or run `.\psc.cmd`. The shortcut is `Databricks via <VM_NAME>` on the Desktop and in the Start menu, which opens PowerShell. The proxy opens in about 3 to 4 seconds when the VM is running, or about 45 seconds when it has to start the VM first, and about 2 minutes right after an `AUTO_STOP` close, while the VM is still stopping (Windows test). Chrome then opens on the workspace. Then:

- Closing that Chrome window closes the tunnel. So do Ctrl-C in the PowerShell window and `.\psc.cmd stop` from another one, and they close the tunnel's Chrome windows too, since their proxy is gone. You can minimize the PowerShell window.
- If the connection drops, the tunnel reconnects by itself (tested by ending its `ssh`; a real sleep or network change wasn't tested on Windows).
- Running it again while the tunnel is open just opens another Chrome window.

The VM costs about $13 a month while it runs (an `e2-small` in `us-central1`, at list prices). With `AUTO_STOP=1` in the settings, the tunnel stops the VM when it closes and starts it again the next time, so you pay mostly for its 10 GB disk, about $1 a month. `.\psc.cmd start -KeepVm` leaves it running this once.

| Command | What it does |
|---|---|
| `.\psc.cmd setup` | The first run, above. Safe to run again: it keeps what's already there. |
| `.\psc.cmd` or `.\psc.cmd start` | Opens the tunnel and Chrome (setup, when there are no settings yet). `-NoBrowser` opens only the proxy; `-KeepVm` leaves the VM running when `AUTO_STOP=1`. |
| `.\psc.cmd stop` | Closes the tunnel that's open in another window, and the tunnel's Chrome. |
| `.\psc.cmd status` | The settings file, the workspace, whether the VM is running, and whether the tunnel and its Chrome are open. |
| `.\psc.cmd check` | The firewall, roles and workspace checks. |
| `.\psc.cmd path` | While the tunnel is open: where the traffic goes (`6-Test-TrafficPath.ps1`). |
| `.\psc.cmd shortcut` | Adds the Desktop and Start menu shortcut. |
| `.\psc.cmd settings` | Finds the settings again, for example after the endpoint moves. It changes only the values it finds and keeps the old file as `psc-browser-tunnel.env.bak`. |
| `.\psc.cmd remove` | Deletes the VM and the firewall rule (`7-Remove-JumpVm.ps1`). `-Yes` skips the prompts; `-RemoveKey` also takes your key off OS Login. |

The numbered scripts in `windows` still work one at a time, as described below. To run one directly, either allow scripts once with `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`, or start it with `powershell -ExecutionPolicy Bypass -File`. Scripts from a ZIP download are marked as coming from the internet; `Get-ChildItem .\windows | Unblock-File` clears that. `$env:DRY_RUN = '1'` makes `1-New-JumpVm.ps1` and `7-Remove-JumpVm.ps1` print their changes instead of making them; `Remove-Item Env:DRY_RUN` turns that off.

### What each script does

| Script | What it does | Changes |
|---|---|---|
| `0-Find-Settings.ps1` | Checks for gcloud, OpenSSH and Chrome, and a logged-in account. Finds the inbound PSC endpoints to Databricks, in the project you name or in every project you can see. An endpoint to the `plproxy` attachment counts as inbound unless its network also has an endpoint to the relay (`ngrok`), which marks a back-end pair. Then finds the subnets in its region and the workspace URL and region from the `gcp.databricks.com` zone attached to that network, and warns about a missing `dp-` or `psc-auth` record. Asks when there's a choice, then writes or updates the settings file. `-Project` sets the VM project, `-Save` writes without asking, `-Auto` asks nothing. | Nothing (writes only the local settings file) |
| `1-New-JumpVm.ps1` | As `up`. Enables whichever of the Compute Engine, IAP, and OS Login APIs are off, creates the firewall rule and the VM, and lists the PSC endpoints. The VM also gets `enable-guest-attributes=TRUE`, so it publishes its SSH host keys. | Google Cloud |
| `2-Test-Firewall.ps1` | Reads the rules and policies that apply to the VM's network interface: hierarchical firewall policies, then regional system firewall policies, then VPC firewall rules and network firewall policies in the VPC's enforcement order. Says whether tcp:22 from IAP's range, and tcp:443 to each inbound PSC endpoint, is allowed, and by which rule. Rules that match on FQDNs, address groups, regions, threat intelligence, secure tags, or network context show as `unknown`. | Nothing |
| `3-Test-Iam.ps1` | Asks Google Cloud (`testIamPermissions`) which of the permissions each script needs your account has, on the VM project, the network project, and the subnet. When some are missing, it prints the grants that fix them: the fewest, smallest predefined roles that cover only what's missing, each on the narrowest resource. `-Scripts 4,5,6` checks only what using the tunnel needs; `-Member group:...` writes the fix for a group; `-Terraform` writes it as Terraform. A role granted on a single VM doesn't show up. | Nothing |
| `4-Test-Workspace.ps1` | As `check`, over an IAP tunnel to port 22 and `ssh` | Your OS Login profile |
| `5-Start-Tunnel.ps1` | As `tunnel`: an IAP tunnel to port 22, `ssh -D`, and Chrome with its own profile. Starts the VM if it's stopped (after waiting for one that's still stopping), closes when its Chrome window closes, reconnects when the connection drops, and with `AUTO_STOP=1` stops the VM when it closes. Started while a tunnel is open, it opens another Chrome window. `$env:MODE = 'all'` switches the browser mode; `-NoBrowser` opens only the proxy; `-KeepVm` leaves the VM running. | Your OS Login profile; starts and stops the VM |
| `6-Test-TrafficPath.ps1` | While the tunnel is open: whether this computer has its own path to the endpoint (a VPN, for example) and which programs use it; that the tunnel's Chrome window connects only to the proxy and to public addresses; where the IAP connection goes; and, on the VM, that every SSH session comes from IAP's range and how many connections go on to the endpoint. See [Checking that traffic goes through the endpoint](#checking-that-traffic-goes-through-the-endpoint). | Your OS Login profile |
| `7-Remove-JumpVm.ps1` | As `down`. Keeps the firewall rule while another VM in the project carries its tag. `-Yes` skips gcloud's prompts; `-RemoveKey` takes your key off OS Login. | Google Cloud |

Roles are the same as for the bash commands (see [Roles](#before-you-start)), but you don't need to work them out: `3-Test-Iam.ps1` names the ones you're missing. For example, someone who only uses a VM that someone else created, with no roles yet, gets:

```
==> Fix: grant user:you@example.com these 2 roles, and no others
  # roles/compute.osLogin: compute.instances.osLogin, compute.instances.get
  gcloud projects add-iam-policy-binding <vm-project> --member=user:you@example.com --role=roles/compute.osLogin --condition=None
  # roles/iap.tunnelResourceAccessor: iap.tunnelInstances.accessViaIAP
  gcloud projects add-iam-policy-binding <vm-project> --member=user:you@example.com --role=roles/iap.tunnelResourceAccessor --condition=None
```

Run it with `-Scripts 4,5,6` for that case. Someone who can change IAM on those projects runs the commands, or applies the `-Terraform` version. To create the VM as well, the fix uses `roles/compute.instanceAdmin` rather than `roles/compute.instanceAdmin.v1`: it has everything the scripts need, with about half the permissions.

## Remote desktop

The firewall rule also opens port 3389 from IAP, and `rdp` forwards `localhost:3389` to the VM. The default Debian VM has no RDP server, and installing one with a desktop needs package downloads, so outbound access such as Cloud NAT or a package mirror.

For a Windows Server jump VM instead, set `IMAGE_PROJECT=windows-cloud`, `IMAGE_FAMILY=windows-2022`, and a larger `MACHINE_TYPE` (for example `e2-standard-2`), then run `up`. Windows VMs don't use OS Login. Create a Windows login with `gcloud compute reset-windows-password`, which needs `roles/compute.instanceAdmin.v1` ([Manage accounts and credentials on Windows VMs](https://cloud.google.com/compute/docs/instances/windows/generating-credentials)). Then run `rdp`, connect your RDP client to `localhost:3389`, and use a browser on the VM. That browser is inside the transit VPC, so sign-in behaves as in `all` mode. `check` and `tunnel` use SSH, so they don't work on a Windows VM.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `4003: failed to connect to backend` | The VM is still starting (allow about a minute after `up`), nothing is listening on port 22, or no firewall rule allows `35.235.240.0/20` to port 22 on the VM |
| `4033: not authorized` | Missing `roles/iap.tunnelResourceAccessor` on the VM project, or the VM name, zone, or project is wrong, or the VM isn't running |
| `Permission denied (publickey)` | Missing an OS Login role, or `roles/compute.osLoginExternalUser` for a user from another organization |
| `check` shows `does not resolve` for the workspace URL | The A record is missing from the `gcp.databricks.com` private zone |
| `check` shows a public IP for the workspace URL | The private zone isn't attached to this VPC |
| `check` resolves the names but HTTPS times out | An egress deny rule or firewall policy blocks the VM from the endpoint on tcp:443, or the endpoint isn't `ACCEPTED` |
| The workspace rejects the request | The endpoint isn't registered in the Databricks account, or the private access settings or context-based ingress don't allow it |
| The IAP tunnel never opens, but other `gcloud` commands work | A proxy or firewall blocks the WebSocket to `tunnel.cloudproxy.app`, or inspects its TLS; allow that host on port 443 |
| Chrome opens without the proxy | A Chrome window with the same profile was already open; close it and run `tunnel` again |
| `Host key verification failed` | The VM publishes no host keys and was created again; `down` or `7-Remove-JumpVm.ps1` deletes its known hosts file, or delete `~/.psc-browser-tunnel/known_hosts-<VM_NAME>` |
| `does not have permission to access users instance` when adding the key to OS Login | gcloud sent another project with the call. The scripts name `PROJECT`; by hand, add `--project <PROJECT>` to `gcloud compute os-login` commands |
| `Request is prohibited by organization's policy`, with a `vpcServiceControlsUniqueIdentifier` | The project is inside a VPC Service Controls perimeter that doesn't allow this request from your computer. An ingress rule that allows your identity to call the APIs these commands use, such as `compute.googleapis.com` and `iaptunnel.googleapis.com` (IAP for TCP), lets it through |
| `... cannot be loaded because running scripts is disabled on this system` | PowerShell's execution policy; see [Windows computers](#windows-computers) |
| `Nothing listens on 127.0.0.1:1080` (`test-path`, `6-Test-TrafficPath.ps1`) | Start `tunnel` or `5-Start-Tunnel.ps1` first, in another terminal or window |
| `find-settings` or `0-Find-Settings.ps1` finds no endpoint or no zone | The endpoint is in a project your account can't list, or the `gcp.databricks.com` zone is in another project; name the project (`find-settings <project>`, `0-Find-Settings.ps1 <project>`), or fill in the settings by hand |
| `Missing from ...` or `No settings file at ...` | Run `./psc-browser-tunnel.sh find-settings` or `.\windows\0-Find-Settings.ps1` |
| `find-settings` or `0-Find-Settings.ps1` calls your inbound endpoint a back end | Its network also has an endpoint to the relay (`ngrok`) attachment; fill in the settings by hand |
| `Port 1080 is in use by another program` | Set `SOCKS_PORT` to a free port in the settings file |
| Closing the tunnel's Chrome window doesn't close the tunnel (macOS) | macOS keeps Chrome running without windows; quit it with Cmd-Q, or run `./psc.sh stop` |
| The Linux desktop shortcut doesn't start | Some desktops ask you to allow launching a `.desktop` file first (right-click it, then Allow Launching) |
| The PowerShell window closes at once when you double-click `psc.cmd` or the shortcut | It stays open when something fails, so this means it succeeded; if Chrome didn't open, run `.\psc.cmd status` |
| `gcloud compute ssh --troubleshoot` | gcloud's checks for IAP, permissions, and the VM. It can create a Connectivity Test in the project. |

## References

- Databricks: [Configure inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/front-end/front-end-private-connect), [Configure DNS for Google Cloud inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/classic/psc-dns), [Enable Private Service Connect for your workspace](https://docs.databricks.com/gcp/en/security/network/classic/private-service-connect)
- Google Cloud: [Using IAP for TCP forwarding](https://cloud.google.com/iap/docs/using-tcp-forwarding), [Set up OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin), [Private Google Access](https://cloud.google.com/vpc/docs/private-google-access)
- Chromium: [Configuring a SOCKS proxy server in Chrome](https://www.chromium.org/developers/design-documents/network-stack/socks-proxy/)

Test results: [TESTING.md](TESTING.md).

## License

MIT; see [LICENSE](LICENSE).

# Browser access to a private Databricks workspace on Google Cloud through IAP

This tool lets you open a Databricks on Google Cloud workspace in the browser on your own computer when the workspace only accepts traffic over inbound (front-end) Private Service Connect (PSC). It creates a small Linux jump VM in the transit VPC that holds your inbound PSC endpoint, reaches the VM through Identity-Aware Proxy (IAP) TCP forwarding, and starts a separate Chrome window that sends the workspace traffic through it.

| | macOS and Linux | Windows 10 and 11 |
|---|---|---|
| First run | `./psc.sh setup` | `.\psc.cmd setup` |
| Every day | The shortcut, or `./psc.sh` | The shortcut, or `.\psc.cmd` |
| What it runs | `psc-browser-tunnel.sh`, with its checks in `psc_tunnel_checks.py` | The PowerShell scripts in `windows` |

Both connect the same way and read the same settings file. The VM needs no external IP address, no service account, and no extra packages. It costs about $13 a month while it runs (an `e2-small` and its 10 GB standard persistent disk in `us-central1`, at list prices), and about $0.40 a month for the disk while it's stopped. Remove it when you no longer need it.

## Contents

- [How it works](#how-it-works)
- [Before you start](#before-you-start)
- [Setup](#setup)
- [Every day](#every-day)
- [Teammates who use the same VM](#teammates-who-use-the-same-vm)
- [Settings](#settings)
- [Browser modes and sign-in](#browser-modes-and-sign-in)
- [Checking that traffic goes through the endpoint](#checking-that-traffic-goes-through-the-endpoint)
- [Steps](#steps)
- [SSH keys and host keys](#ssh-keys-and-host-keys)
- [Organization policies and Assured Workloads](#organization-policies-and-assured-workloads)
- [Remote desktop](#remote-desktop)
- [Updating and removing](#updating-and-removing)
- [Troubleshooting](#troubleshooting)
- [References](#references)

## How it works

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/how-it-works-dark.svg">
  <img src="docs/how-it-works.svg" width="960" alt="Chrome sends the workspace names to ssh -D on 127.0.0.1:1080; ssh goes through a gcloud IAP tunnel over HTTPS to Identity-Aware Proxy, which forwards TCP 22 from 35.235.240.0/20 to the jump VM in the transit VPC. The VM looks the names up in the Cloud DNS private zone and connects over HTTPS to the inbound PSC endpoint, which Private Service Connect carries to the Databricks workspace.">
</picture>

Chrome hands the hostname to the SOCKS5 proxy without resolving it locally (tested with Chrome 158; see [TESTING.md](TESTING.md)), so the names are resolved on the VM. The VM gets the inbound endpoint's IP from the transit VPC's private zone and connects there.

## Before you start

**Databricks and the transit VPC**
- A workspace with inbound PSC, and an inbound endpoint in the transit VPC that's registered in your Databricks account. Both the workspace's private access settings and context-based ingress must allow that endpoint. Context-based ingress allows all private endpoints by default, which leaves the decision to the private access settings. See [Configure inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/front-end/front-end-private-connect).
- A Cloud DNS private zone for `gcp.databricks.com` attached to the transit VPC, with A records that point to the inbound endpoint's IP. The records are for the workspace URL, the `dp-` workspace URL, and `<workspace-region>.psc-auth.gcp.databricks.com`. See [Configure DNS for Google Cloud inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/classic/psc-dns). That page also lists an `accounts.gcp.databricks.com` record, which belongs to private access to account-level resources (Beta); see [Browser modes and sign-in](#browser-modes-and-sign-in).
- A subnet for the VM in the transit VPC, in the endpoint's region.

**Your computer**
- macOS or Linux: bash, `ssh`, `ssh-keygen`, Google Chrome, and `lsof` (or `ss` on Linux) for `test-path`. The checks run on the Python that gcloud uses.
- Windows 10 or 11: Windows PowerShell 5.1 or later (built in), Google Chrome, and the OpenSSH client, an optional feature of Windows 10 (version 1809 and later) and Windows 11. If `ssh` isn't found, add it from an administrator PowerShell: `Add-WindowsCapability -Online -Name OpenSSH.Client~~~~0.0.1.0` ([Get started with OpenSSH for Windows](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse)).
- The Google Cloud CLI, logged in: `gcloud auth login`. `setup` checks for gcloud, the OpenSSH client, and Chrome, and offers the login.

**Your computer's network**
- Outbound HTTPS (port 443) to Google. gcloud calls `*.googleapis.com`, and the IAP tunnel runs over a WebSocket to `tunnel.cloudproxy.app`. A proxy or firewall that blocks WebSockets, or inspects TLS to that host, stops the tunnel even when browsing and other gcloud commands work.
- Outbound HTTPS to the public sign-in and asset hosts that `split` mode leaves off the tunnel: `accounts.gcp.databricks.com`, your identity provider, and the Databricks UI's content hosts.
- A free local port for the SOCKS proxy: `1080` unless you set `SOCKS_PORT`. The proxy listens only on `127.0.0.1`, and nothing needs to reach your computer from outside.
- No route to the VPC or the endpoint; that's what the tunnel is for. If your computer already has one, such as a VPN or Interconnect, only the tunnel's Chrome window uses the tunnel; see [Checking that traffic goes through the endpoint](#checking-that-traffic-goes-through-the-endpoint).
- No admin rights, except to add the OpenSSH client on Windows when it's missing.

**Roles**

| Step (Windows script) | Roles |
|---|---|
| `up`, `down` (1, 7) | `roles/compute.instanceAdmin.v1` and `roles/serviceusage.serviceUsageAdmin` on the VM project. `roles/compute.securityAdmin` on the project that owns the VPC, for the firewall rule and to read the rules already there; when the network already lets IAP reach VMs with the tag, `up` creates no rule and `roles/compute.networkViewer` there is enough (`test-iam` says which). `roles/compute.networkUser` on the subnet when the VPC is a Shared VPC in a host project. |
| `check`, `tunnel`, `test-path` (4, 5, 6) | `roles/iap.tunnelResourceAccessor`, and `roles/compute.osAdminLogin` or `roles/compute.osLogin`, on the VM project. Users from outside the project's organization also need `roles/compute.osLoginExternalUser` on that organization. Reading the VM's host keys needs `compute.instances.getGuestAttributes` (in `roles/compute.viewer`); without it, `ssh` trusts the first key it sees. `tunnel` starts the VM when it's stopped, which needs `compute.instances.start` (`compute.instances.resume` for a suspended VM), and with `AUTO_STOP=1` stops it, which needs `compute.instances.stop`. All three are in `roles/compute.instanceAdmin.v1` and `roles/compute.instanceAdmin`. `test-iam` checks start, as a warning unless `AUTO_STOP=1`, and stop when `AUTO_STOP=1`. |
| `find-settings`, `test-firewall` (0, 2) | Read access to the network project's forwarding rules, subnets, and DNS (`roles/compute.networkViewer` and `roles/dns.reader`), and `compute.instances.get` and `compute.instances.getEffectiveFirewalls` on the VM (both in `roles/compute.viewer`) |
| `rdp` | `roles/iap.tunnelResourceAccessor` on the VM project, plus a login on the VM's RDP server |

You don't need to work these out: `test-iam` (`3-Test-Iam.ps1`) names the ones you're missing and prints the grants that fix them (see [Steps](#steps)). The VM has no service account, so OS Login users don't need `roles/iam.serviceAccountUser`. Role details: [IAP TCP forwarding](https://cloud.google.com/iap/docs/using-tcp-forwarding) and [Set up OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin).

## Setup

On macOS or Linux:

```bash
git clone https://github.com/ryeknowles/databricks-gcp-psc-browser-tunnel.git
cd databricks-gcp-psc-browser-tunnel
./psc.sh setup
```

On Windows, in PowerShell:

```powershell
git clone https://github.com/ryeknowles/databricks-gcp-psc-browser-tunnel.git
cd databricks-gcp-psc-browser-tunnel
.\psc.cmd setup
```

Or download the ZIP from GitHub, extract it, and double-click `psc.cmd`. `psc.cmd` runs the scripts without any change to PowerShell's execution policy, unless Group Policy sets that policy, which overrides it ([about_Execution_Policies](https://learn.microsoft.com/en-us/powershell/module/microsoft.powershell.core/about/about_execution_policies)).

`setup` runs these steps in order, with the same questions on both platforms, and stops when a step fails, saying what to fix:

1. **Settings** (`find-settings`, `0-Find-Settings.ps1`). It checks that gcloud, the OpenSSH client, and Chrome are installed, offers `gcloud auth login` if no account is logged in, and searches the projects you can see for inbound PSC endpoints to Databricks, then for the VM's subnet and the workspace URL in the `gcp.databricks.com` private zone. Where there's a choice, it shows a numbered list; Enter takes the first (for the account, the active one). It asks which project the VM goes in (Enter for the endpoint's project; with Shared VPC, give the service project), shows the values, and writes `psc-browser-tunnel.env` when you say yes. To skip the search, name the project: `./psc.sh setup <project>`. If the OpenSSH client or Chrome is missing, it still finds the settings and offers to write them, then setup stops there until you install it.

   When `psc-browser-tunnel.env` already has every required setting (`PROJECT`, `REGION`, `NETWORK`, `SUBNET`, and `WORKSPACE_URL`), typed by hand or found by an earlier run, setup checks the tools, shows the values, and asks `Use these settings?`. Enter uses them as they are, with the account in `GCLOUD_ACCOUNT` or gcloud's active one; `n` searches again. Naming a project searches without asking. If a search fails and the file has every required setting, setup offers to go on with the file instead. So when the search can't find your settings, [type them into the file](#entering-the-settings-yourself) and run `setup` again.
2. **Roles** (`test-iam`, `3-Test-Iam.ps1`). If the VM already exists and your account can see it, it checks only the roles for using it. If a role is missing, it prints the commands that grant just what's needed, and setup stops until someone grants them.
3. **The VM** (`up`, `1-New-JumpVm.ps1`), after asking. If it already exists, setup leaves it as it is.
4. **Checks** (`test-firewall` and `check`, `2-Test-Firewall.ps1` and `4-Test-Workspace.ps1`). `check` waits for a new VM to start SSH and publish its host keys.
5. **Convenience**. It asks whether to stop the VM whenever you close the tunnel (`AUTO_STOP`, unless the file already sets it; see [Every day](#every-day)) and whether to add a shortcut, then offers to open the tunnel. With `AUTO_STOP` on, `check` also checks that you can stop the VM.

Sign in to the workspace in the Chrome window that opens. `setup` is safe to run again: it keeps what's already there.

## Every day

Double-click the shortcut, or run `./psc.sh` (`.\psc.cmd` on Windows). The shortcut is `Databricks via <VM_NAME>`:

- macOS: a `.command` file on the Desktop, which opens Terminal, and an app of the same name in `~/Applications`.
- Linux: an entry in the applications menu and on the Desktop.
- Windows: a shortcut on the Desktop and in the Start menu, which opens PowerShell.

The proxy opens in about 2 to 4 seconds when the VM is running, about 40 to 55 seconds when the tunnel has to start the VM, and about 75 seconds to 2 minutes right after an `AUTO_STOP` close, while the VM is still stopping. Chrome then opens on the workspace. The times and behavior in this section come from the macOS and Windows tests; Linux hasn't been tested yet, and [TESTING.md](TESTING.md) lists what else hasn't.

- **Closing.** On Windows, closing the tunnel's Chrome windows closes the tunnel. On Linux, Chrome normally exits when its last window closes, and that closes the tunnel. On macOS, Chrome keeps running without windows, so quit it with Cmd-Q. Ctrl-C in the tunnel's terminal or PowerShell window, or `stop` from another one, also closes the tunnel, and then quits the tunnel's Chrome, whose proxy is gone (tested with `stop` on macOS and Windows, and Ctrl-C on macOS). You can minimize the tunnel's window.
- **Dropped connections.** The tunnel reconnects by itself (tested by ending its `ssh`, not yet with a real sleep or network change).
- **More windows.** Running it again while the tunnel is open opens the workspace in the tunnel's Chrome. If that Chrome has other proxy settings (another workspace, mode, or port), the script closes it and starts it again with the new ones, and the open tunnel stays up.
- **`AUTO_STOP=1`** in the settings stops the VM when the tunnel closes and starts it again the next time, so you pay mostly for the disk. `./psc.sh start --keep-vm` leaves it running this once. Leave `AUTO_STOP` off on a VM that several people use: closing any one tunnel stops the VM for everyone. Stopping deletes nothing; see [Updating and removing](#updating-and-removing) to remove the VM and the rest.

| `./psc.sh` command | What it does |
|---|---|
| `setup [project]` | The first run, above. Uses a settings file that already has every required setting, after asking. |
| `start`, or no command | Opens the tunnel and Chrome. With no command and no settings file yet, it runs `setup` instead. `--no-browser` opens only the proxy; `--keep-vm` leaves the VM running when `AUTO_STOP=1`. |
| `stop` | Closes the tunnel that's open in another window, and the tunnel's Chrome |
| `status` | The settings file, the workspace, whether the VM is running, and whether the tunnel and its Chrome are open |
| `check` | The firewall, roles, and workspace checks |
| `path` | While the tunnel is open: where the traffic goes (`test-path`) |
| `shortcut` | Adds the shortcut |
| `settings` | Finds the settings again, for example after the endpoint moves. It changes only the values it finds and keeps the old file as `psc-browser-tunnel.env.bak`. |
| `remove` | Deletes the VM and the firewall rule (`down`). `--yes` skips the prompts; `--remove-key` also takes your key off OS Login. |

On Windows, run the same commands as `.\psc.cmd <command>`, with the options written `-NoBrowser`, `-KeepVm`, `-Yes`, and `-RemoveKey`.

## Teammates who use the same VM

Someone who uses a VM that already exists needs fewer roles: `check` checks only those, and so does `setup` once it can see the VM. This path hasn't been tested with a second account yet.

1. Grant them `roles/iap.tunnelResourceAccessor`, `roles/compute.osLogin`, and `roles/compute.viewer` on the VM project, plus `roles/compute.networkViewer` on the network project if it's a separate one, and `roles/compute.osLoginExternalUser` on the organization if they're from outside it. These don't include starting the VM, so the VM has to be running when they open the tunnel, or they also need `compute.instances.start`. `test-iam` suggests `roles/compute.instanceAdmin` on the project for that, which can also create and delete VMs there; granted on the VM itself, a role covers only that VM, though `test-iam` doesn't see grants on a single VM.
2. Give them a copy of your `psc-browser-tunnel.env` without the `GCLOUD_ACCOUNT`, `SSH_KEY`, `CHROME_PROFILE_DIR`, and `AUTO_STOP` lines, which hold your account, your paths, and your stop setting. The rest is project, network, and workspace names, with no secrets.
3. They put the file in the top folder of their own copy of this repository. `./psc.sh check` (`.\psc.cmd check`) then checks their roles, the firewall, and the workspace.
4. They run `./psc.sh` (`.\psc.cmd`). With a settings file, that opens the tunnel; the first time, it creates their SSH key and adds it to their OS Login profile. `./psc.sh shortcut` adds the shortcut.

## Settings

`setup` and `./psc.sh settings` write `psc-browser-tunnel.env` in the repository's top folder, and both platforms read the same file. Environment variables win over the file, so `MODE=all ./psc.sh` works with `MODE=split` in the file. `CONFIG=<file>` points to another settings file.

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
| `DRY_RUN` | | `0` | `1` makes `up` and `down` print their changes instead of making them |
| `AUTO_STOP` | | `0` | `1` stops the VM when the tunnel closes and starts it again the next time |

### Entering the settings yourself

The search covers the usual layouts. Type the settings into `psc-browser-tunnel.env` yourself when it can't find them, for example:

- an inbound endpoint on a network that also has a relay (`ngrok`) endpoint, which the search takes for a back-end pair;
- the `gcp.databricks.com` private zone in another project (bound across projects or through DNS peering);
- a project you can't list;
- a value the search never sets: the zone (it takes `<REGION>-b`), the VM's name, machine type, labels, network tag, firewall rule name, or a `KMS_KEY`.

Copy `psc-browser-tunnel.env.example` to `psc-browser-tunnel.env`, fill in at least `PROJECT`, `REGION`, `NETWORK`, `SUBNET`, and `WORKSPACE_URL` (and `NETWORK_PROJECT` with Shared VPC), and run `setup`. It shows the values and uses them when you press Enter, then checks your roles, creates the VM, and runs the checks as usual. Running `settings` (`find-settings`) later replaces only the values it finds, after showing them with their old values and asking; the rest of the file stays as you typed it.

### Finding the values by hand

These commands give the values, run against the project that holds the inbound endpoint:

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

Use `split` for day-to-day access. `MODE=all ./psc.sh` (on Windows, `$env:MODE = 'all'` before `.\psc.cmd`; it stays set in that window until `Remove-Item Env:MODE`) shows what a browser inside the transit VPC sees.

Chrome takes the proxy settings when it starts the profile in `CHROME_PROFILE_DIR`, so when the mode changes, the tunnel closes the Chrome that uses that profile and starts it again with the new settings.

## Checking that traffic goes through the endpoint

`./psc.sh path` (`.\psc.cmd path`), run while the tunnel is open, checks the following and reports any program that reaches the endpoint without the tunnel, such as another browser over a VPN. By hand:

- `check` should show the inbound endpoint's IP for the workspace URL, the `dp-` URL, and the `psc-auth` name, and an HTTPS response (for example 303) from that IP. `<workspace-region>.psc.gcp.databricks.com` and `accounts.gcp.databricks.com` show `does not resolve` unless you added those records; `split` mode doesn't need them.
- While you're signed in, list the VM's HTTPS connections. With `roles/compute.osAdminLogin`, which gives sudo, you can see which process holds each one. The connections that `sshd` holds carry the browser traffic, and they should go to the endpoint's IP:

  ```bash
  gcloud compute ssh psc-jump-vm --zone <ZONE> --project <PROJECT> --tunnel-through-iap \
    --command 'sudo ss -tnp state established "( dport = :443 )"'
  ```

  `gcloud compute ssh` uses its own key and known hosts file, not the tunnel's.

  With `roles/compute.osLogin` (no sudo), run `ss -tn state established "( dport = :443 )"` instead. It lists the destinations without the process names. Connections from the Google guest agents (`google_guest_agent`, `google_osconfig`, and others) go to Google APIs and aren't browser traffic.
- On the VM, `ss -tn state established "( sport = :22 )"` lists the SSH sessions. Each should come from IAP's range, `35.235.240.0/20`, not from your own network.
- On your computer, the tunnel's Chrome window should connect only to `127.0.0.1:<SOCKS_PORT>` and to public addresses (the sign-in pages and the Databricks UI assets). A connection from it to the endpoint's private IP would mean the workspace traffic bypasses the tunnel.

## Steps

`setup` and the daily commands run these steps. To run one on its own, use `./psc-browser-tunnel.sh <command>` on macOS and Linux, or the numbered script in `windows`.

| Command | Windows script | What it does | Changes |
|---|---|---|---|
| `find-settings [NETWORK_PROJECT] [--project VM_PROJECT] [--save] [--auto] [--use-file]` | `0-Find-Settings.ps1` | Checks this computer and the gcloud login. Finds the inbound endpoint, in the project you name or in every project you can see; the subnets in its region; and the workspace URL and region from the `gcp.databricks.com` zone attached to that network, warning about a missing `dp-` or `psc-auth` record. An endpoint to `plproxy` counts as inbound unless its network also has one to `ngrok`, which marks a back-end pair. Asks when there's a choice, then writes or updates the settings file. `--project` sets the VM project, `--save` writes without asking, `--auto` asks nothing, and `--use-file` (which `setup` passes) offers a settings file that already has every required setting, before the search and in place of a failed one. | Writes only the local settings file |
| `up` | `1-New-JumpVm.ps1` | Enables whichever of the Compute Engine, IAP, and OS Login APIs are off. Creates the firewall rule `allow-iap-ingress-22-3389` (tcp:22 and tcp:3389 from IAP's range, `35.235.240.0/20`, to VMs tagged `iap-jump`), unless the network already lets IAP reach tcp:22 on VMs with that tag: then it names the rule or policy that does, warns if tcp:3389 isn't allowed, and creates nothing. Creates the VM, with `enable-guest-attributes=TRUE` so it publishes its SSH host keys. Lists the region's PSC endpoints to Databricks service attachments, and warns when the firewalls block tcp:443 from the VM to one on its network. Skips anything that already exists. | Google Cloud |
| `test-firewall` | `2-Test-Firewall.ps1` | Reads the rules and policies that apply to the VM's network interface: hierarchical firewall policies, then regional system firewall policies, then VPC firewall rules and network firewall policies in the VPC's enforcement order. Says whether tcp:22 from IAP's range, and tcp:443 to the PSC endpoints, is allowed, and by which rule. Rules that match on FQDNs, address groups, regions, threat intelligence, secure tags, or network context show as `unknown`. | Nothing |
| `test-iam [--commands up,check,...] [--member group:...] [--terraform]` | `3-Test-Iam.ps1` | Asks Google Cloud (`testIamPermissions`) which of the permissions each step needs your account has, on the VM project, the network project, and the subnet. When some are missing, it prints the grants that fix them: the fewest, smallest predefined roles that cover only what's missing, each on the narrowest resource. When `up` won't create its firewall rule, because the rule exists or the network already lets IAP in, it leaves out the permissions for creating it, and for deleting it in `down` if the rule doesn't exist. `--commands` (`-Scripts 4,5,6`) checks only some steps, `--member` writes the fix for a group, and `--terraform` writes it as Terraform. `check` uses it for the steps of using the VM, and so does `setup` once the VM exists. A role granted on a single VM doesn't show up. | Nothing |
| `check` | `4-Test-Workspace.ps1` | Runs on the VM, over an IAP tunnel and `ssh`: resolves the workspace URL, the `dp-` URL, `<workspace-region>.psc-auth.gcp.databricks.com`, `<workspace-region>.psc.gcp.databricks.com`, and `accounts.gcp.databricks.com`, then calls the workspace over HTTPS. Retries while a new VM is still starting. | Your OS Login profile |
| `tunnel [--no-browser] [--keep-vm]` | `5-Start-Tunnel.ps1` | Opens the SOCKS5 proxy on `127.0.0.1:<SOCKS_PORT>` through IAP and `ssh -D`, and starts Chrome with its own profile, so your usual Chrome profile and its proxy settings stay as they are. Starts the VM if it's stopped, after waiting for one that's still stopping, and reconnects when the connection drops. Closes when the tunnel's Chrome quits; closed another way, it quits that Chrome. Either way, with `AUTO_STOP=1` it stops the VM. | Your OS Login profile; starts and stops the VM |
| `test-path` | `6-Test-TrafficPath.ps1` | While the tunnel is open: whether this computer has its own path to the endpoint (a VPN, for example) and which programs use it; that the tunnel's Chrome window connects only to the proxy and to public addresses; where the IAP connection goes; and, on the VM, that every SSH session comes from IAP's range and how many connections go on to the endpoint. | Your OS Login profile |
| `down [--yes] [--remove-key]` | `7-Remove-JumpVm.ps1` | Deletes the VM, then the firewall rule unless another VM in the project carries its tag, and the VM's known hosts file. `--yes` skips gcloud's prompts; `--remove-key` takes your key off OS Login. | Google Cloud |
| `rdp` | | Forwards `localhost:3389` to the VM's port 3389 through IAP | Nothing |

`psc-browser-tunnel.sh` also takes `setup`, `stop`, `status`, `shortcut`, and `check-all`, which `./psc.sh check` runs. `DRY_RUN=1` makes `up` and `down` print their changes instead of making them. The Windows scripts take the same options in PowerShell form (`-Project`, `-Save`, `-Auto`, `-Member`, `-Terraform`, `-NoBrowser`, `-KeepVm`, `-Yes`, `-RemoveKey`).

To run a Windows script directly, either allow scripts once with `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned`, or start it with `powershell -ExecutionPolicy Bypass -File`. Scripts from a ZIP download are marked as coming from the internet; `Get-ChildItem .\windows | Unblock-File` clears that. In PowerShell, `$env:DRY_RUN = '1'` turns on dry runs and `Remove-Item Env:DRY_RUN` turns them off.

For someone who only uses a VM that someone else created, with no roles yet, `test-iam --commands check,tunnel,test-path` (`3-Test-Iam.ps1 -Scripts 4,5,6`) prints this fix, after its WARN lines and before optional grants of `roles/compute.viewer`, for the host keys, and `roles/compute.instanceAdmin`, to start a stopped VM. The output is from the bash version with simulated answers; `3-Test-Iam.ps1` gives the same fix:

```
==> Fix: grant user:you@example.com these 2 roles, and no others
  # roles/compute.osLogin: compute.instances.osLogin, compute.instances.get
  gcloud projects add-iam-policy-binding <vm-project> --member=user:you@example.com --role=roles/compute.osLogin --condition=None
  # roles/iap.tunnelResourceAccessor: iap.tunnelInstances.accessViaIAP
  gcloud projects add-iam-policy-binding <vm-project> --member=user:you@example.com --role=roles/iap.tunnelResourceAccessor --condition=None
```

`setup` and `check` also check the firewall step, so for them `roles/compute.viewer` is required, not optional. Someone who can change IAM on those projects runs the commands, or applies the `--terraform` version. To create the VM as well, the fix uses `roles/compute.instanceAdmin` rather than `roles/compute.instanceAdmin.v1`: it has every VM permission the steps need, with about half the permissions.

## SSH keys and host keys

Both platforms use an SSH key of their own (`SSH_KEY`, created if it's missing) and add it to your OS Login profile for `OS_LOGIN_KEY_TTL`, one day by default. They renew it with `gcloud compute os-login ssh-keys update --ttl` when it has less than an hour left, and the tunnel also when a connection fails. Their OS Login calls name `PROJECT`, so they work when gcloud's default project is in another organization.

`ssh` checks the VM's host key against the keys the VM publishes as guest attributes; both platforms wait for a VM that has just been created to publish them. A VM created without `enable-guest-attributes` publishes none, and `ssh` then trusts the first key it sees. Each VM gets its own known hosts file in `~/.psc-browser-tunnel`, which `check` and `test-path` rewrite from the guest attributes each time; the tunnel reuses it and fetches the keys again when a connection fails, so a VM that's created again under the same name doesn't trip a host-key warning. `down` deletes the file.

Each step opens its own IAP tunnel on a free local port, so the checks can run while the tunnel is open.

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

Before creating its rule, `up` reads the network's effective firewalls (`gcloud compute networks get-effective-firewalls`): the VPC firewall rules and the hierarchical and network firewall policies. If they already allow tcp:22 from IAP's range to VMs tagged `TAG`, for example a rule of your own for IAP SSH that targets all instances, `up` uses that and doesn't add a second rule; `down` deletes only a rule named `FW_RULE`, so it never touches yours. If it can't read them, it creates the rule anyway.

A hierarchical firewall policy, or a network firewall policy that's evaluated before VPC firewall rules, can block IAP traffic that this script's rule allows. `up` warns when one already does, and `test-firewall` shows which rule decides; if IAP can't reach port 22, check those policies for the `35.235.240.0/20` range.

## Remote desktop

The firewall rule `up` creates also opens port 3389 from IAP, and `./psc-browser-tunnel.sh rdp` forwards `localhost:3389` to the VM. The default Debian VM has no RDP server, and installing one with a desktop needs package downloads, so outbound access such as Cloud NAT or a package mirror.

For a Windows Server jump VM instead, set `IMAGE_PROJECT=windows-cloud`, `IMAGE_FAMILY=windows-2022`, and a larger `MACHINE_TYPE` (for example `e2-standard-2`), then run `up`. Windows VMs don't use OS Login. Create a Windows login with `gcloud compute reset-windows-password`, which needs `roles/compute.instanceAdmin.v1` ([Manage accounts and credentials on Windows VMs](https://cloud.google.com/compute/docs/instances/windows/generating-credentials)). Then run `rdp`, connect your RDP client to `localhost:3389`, and use a browser on the VM. That browser is inside the transit VPC, so sign-in behaves as in `all` mode. `check` and `tunnel` use SSH, so they don't work on a Windows VM.

## Updating and removing

**Updating.** Run `git pull` in your copy. Your settings file and shortcut stay as they are. With a new ZIP download instead, copy `psc-browser-tunnel.env` into the new folder and run `shortcut` there, since the shortcut opens the folder it was made from.

**Closing isn't removing.** Closing the tunnel (quitting its Chrome, Ctrl-C, or `stop`) deletes nothing. With `AUTO_STOP=1` it stops the VM, which took about 45 seconds in the tests; the stopped VM's disk still costs about $0.40 a month, and the firewall rule and your OS Login key stay.

**Removing.** Close the tunnel first, then:

1. **The Google Cloud resources.** `./psc.sh remove --yes --remove-key` (Windows: `.\psc.cmd remove -Yes -RemoveKey`) deletes the VM and its boot disk, the firewall rule unless another VM carries its tag, and the VM's known hosts file, and takes your key off OS Login. Without `--remove-key` (`-RemoveKey`) the key stays in your OS Login profile until `OS_LOGIN_KEY_TTL` runs out, one day by default.
2. **The files on your computer**, which `remove` keeps:

   | What | macOS and Linux | Windows |
   |---|---|---|
   | Settings, and the copy `setup` keeps when it changes them | `psc-browser-tunnel.env` and `psc-browser-tunnel.env.bak` in your copy | the same |
   | The SSH key (`SSH_KEY`) | `~/.ssh/psc_jump` and `psc_jump.pub` | `~\.ssh\psc_jump` and `psc_jump.pub` |
   | The Chrome profile (`CHROME_PROFILE_DIR`) and saved state: the OS Login user and the VM's host keys | `~/.psc-browser-tunnel` | `~\.psc-browser-tunnel` |
   | Shortcuts | macOS: `~/Desktop/Databricks via <VM_NAME>.command` and `~/Applications/Databricks via <VM_NAME>.app`. Linux: `~/.local/share/applications/databricks-via-<VM_NAME>.desktop` and its copy on the Desktop | `Databricks via <VM_NAME>.lnk` on the Desktop and in the Start menu |
   | The IAP tunnel's logs | `$TMPDIR/psc-browser-tunnel` (`/tmp` on Linux) | `$env:TEMP\psc-browser-tunnel` |

   With the default names, on Windows, from your copy:

   ```powershell
   Remove-Item psc-browser-tunnel.env, psc-browser-tunnel.env.bak, ~\.ssh\psc_jump, ~\.ssh\psc_jump.pub -ErrorAction SilentlyContinue
   Remove-Item -Recurse ~\.psc-browser-tunnel, "$env:TEMP\psc-browser-tunnel" -ErrorAction SilentlyContinue
   Remove-Item "$([Environment]::GetFolderPath('Desktop'))\Databricks via psc-jump-vm.lnk", "$([Environment]::GetFolderPath('Programs'))\Databricks via psc-jump-vm.lnk" -ErrorAction SilentlyContinue
   ```

   On macOS:

   ```bash
   rm -f psc-browser-tunnel.env psc-browser-tunnel.env.bak ~/.ssh/psc_jump ~/.ssh/psc_jump.pub
   rm -rf ~/.psc-browser-tunnel "${TMPDIR:-/tmp}/psc-browser-tunnel" ~/Desktop/"Databricks via psc-jump-vm.command" ~/Applications/"Databricks via psc-jump-vm.app"
   ```

   `~/.psc-browser-tunnel` holds the Chrome profiles of every `VM_NAME` you've used; to remove one, delete only its `chrome-<VM_NAME>` folder and `known_hosts-<VM_NAME>`. Keep the key file if another settings file uses the same `SSH_KEY`.
3. **The APIs** that `up` turned on (`compute`, `iap`, and `oslogin`) stay on. Other resources in the project usually need them; turn them off only in a project made for the tunnel.

To check that nothing is left, with your settings' names. None of these should print a name or a key; with no VMs left in the project, the first prints only a warning about its filter:

```
gcloud compute instances list --project PROJECT --filter="name=psc-jump-vm" --format="value(name)"
gcloud compute firewall-rules list --project NETWORK_PROJECT --filter="name=allow-iap-ingress-22-3389" --format="value(name)"
gcloud compute os-login describe-profile --project PROJECT --format=json | grep psc-browser-tunnel
```

On Windows, use `Select-String psc-browser-tunnel` in place of `grep psc-browser-tunnel`.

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
| Chrome opens without the proxy | A Chrome window with the same profile was already open; quit it (Cmd-Q on macOS) and open the tunnel again |
| Closing the tunnel's Chrome window doesn't close the tunnel (macOS) | macOS keeps Chrome running without windows; quit it with Cmd-Q, or run `./psc.sh stop` |
| `Host key verification failed` | The VM publishes no host keys and was created again; `down` deletes its known hosts file, or delete `~/.psc-browser-tunnel/known_hosts-<VM_NAME>` |
| `does not have permission to access users instance` when adding the key to OS Login | gcloud sent another project with the call. The scripts name `PROJECT`; by hand, add `--project <PROJECT>` to `gcloud compute os-login` commands |
| `Request is prohibited by organization's policy`, with a `vpcServiceControlsUniqueIdentifier` | The project is inside a VPC Service Controls perimeter that doesn't allow this request from your computer. An ingress rule that allows your identity to call the APIs these commands use, such as `compute.googleapis.com` and `iaptunnel.googleapis.com` (IAP for TCP), lets it through |
| `... cannot be loaded because running scripts is disabled on this system` | PowerShell's execution policy; use `psc.cmd`, or see [Steps](#steps). If Group Policy sets the policy, ask its administrator. |
| `path` says nothing listens on `127.0.0.1:1080` | Open the tunnel first, in another window |
| Setup finds no endpoint or no zone | The endpoint is in a project your account can't list, or the `gcp.databricks.com` zone is in another project; name the project (`./psc.sh setup <project>`), or [enter the settings yourself](#entering-the-settings-yourself) and run `setup` again; it uses them |
| Setup calls your inbound endpoint a back end | Its network also has an endpoint to the relay (`ngrok`) attachment; [enter the settings yourself](#entering-the-settings-yourself) and run `setup` again; it uses them |
| `Missing from ...` or `No settings file at ...` | Run `./psc.sh settings` (`.\psc.cmd settings`) |
| `Port 1080 is in use by another program` | Set `SOCKS_PORT` to a free port in the settings file |
| The Linux desktop shortcut doesn't start | Some desktops ask you to allow launching a `.desktop` file first (right-click it, then Allow Launching) |
| The PowerShell window closes at once when you double-click `psc.cmd` or the shortcut | It stays open when something fails, so this means it succeeded; if Chrome didn't open, run `.\psc.cmd status` |
| `gcloud compute ssh --troubleshoot` | gcloud's checks for IAP, permissions, and the VM. It can create a Connectivity Test in the project. |

## References

- Databricks: [Configure inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/front-end/front-end-private-connect), [Configure DNS for Google Cloud inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/classic/psc-dns), [Enable Private Service Connect for your workspace](https://docs.databricks.com/gcp/en/security/network/classic/private-service-connect)
- Google Cloud: [Using IAP for TCP forwarding](https://cloud.google.com/iap/docs/using-tcp-forwarding), [Set up OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin), [Private Google Access](https://cloud.google.com/vpc/docs/private-google-access)
- Chromium: [Configuring a SOCKS proxy server in Chrome](https://www.chromium.org/developers/design-documents/network-stack/socks-proxy/)

Test results: [TESTING.md](TESTING.md). License: MIT; see [LICENSE](LICENSE).

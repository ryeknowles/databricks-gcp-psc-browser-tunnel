# Browser access to a private Databricks workspace on Google Cloud through IAP

This tool lets you open a Databricks on Google Cloud workspace in the browser on your own computer when the workspace only accepts traffic over inbound (front-end) Private Service Connect (PSC). It creates a small Linux jump VM in the transit VPC that holds your inbound PSC endpoint. It reaches that VM through Identity-Aware Proxy (IAP) TCP forwarding and starts a separate Chrome window that sends the workspace traffic through the VM.

- macOS and Linux: `psc-browser-tunnel.sh`, one script with a command per step. See [Quick start](#quick-start-macos-and-linux).
- Windows: the PowerShell scripts in `windows`, one per step, plus a script that finds your settings and one that checks where the traffic goes. See [Windows computers](#windows-computers).

The VM needs no external IP address, no service account, and no extra packages. It costs about $13 a month while it exists (an `e2-small` and its 10 GB disk in `us-central1`, at list prices), so remove it when you no longer need it.

## Contents

- [How it works](#how-it-works)
- [Before you start](#before-you-start)
- [Quick start (macOS and Linux)](#quick-start-macos-and-linux)
- [Commands](#commands)
- [Settings](#settings)
  - [Finding the values](#finding-the-values)
- [Browser modes and sign-in](#browser-modes-and-sign-in)
- [Checking that traffic goes through the endpoint](#checking-that-traffic-goes-through-the-endpoint)
- [Organization policies and Assured Workloads](#organization-policies-and-assured-workloads)
- [Windows computers](#windows-computers)
  - [First run](#first-run)
  - [What each script does](#what-each-script-does)
  - [SSH keys and host keys](#ssh-keys-and-host-keys)
- [Remote desktop](#remote-desktop)
- [Troubleshooting](#troubleshooting)
- [References](#references)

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
- macOS or Linux with bash, `nc`, and Google Chrome; or Windows 10 or 11 with Google Chrome and the OpenSSH client (see [Windows computers](#windows-computers)).
- The Google Cloud CLI, logged in: `gcloud auth login`.

**Your computer's network**
- Outbound HTTPS (port 443) to Google. gcloud calls `*.googleapis.com`, and the IAP tunnel runs over a WebSocket to `tunnel.cloudproxy.app`. A proxy or firewall that blocks WebSockets, or inspects TLS to that host, stops the tunnel even when browsing and other gcloud commands work.
- Outbound HTTPS to the public sign-in and asset hosts that `split` mode leaves off the tunnel: `accounts.gcp.databricks.com`, your identity provider, and the Databricks UI's content hosts.
- No route to the VPC or the endpoint. That's what the tunnel is for. If your computer already has one, such as a VPN or Interconnect, only the Chrome window that `tunnel` starts uses the tunnel; see [Checking that traffic goes through the endpoint](#checking-that-traffic-goes-through-the-endpoint).
- A free local port for the SOCKS proxy: `1080` unless you set `SOCKS_PORT`. The proxy listens only on `127.0.0.1`, and nothing needs to reach your computer from outside.
- No admin rights, except to add the OpenSSH client on Windows when it's missing.

**Roles**

| Command | Roles |
|---|---|
| `up`, `down` | `roles/compute.instanceAdmin.v1` and `roles/serviceusage.serviceUsageAdmin` on the VM project. `roles/compute.securityAdmin` on the project that owns the VPC, for the firewall rule. `roles/compute.networkUser` on the subnet when the VPC is a Shared VPC in a host project. |
| `check`, `tunnel` | `roles/iap.tunnelResourceAccessor`, and `roles/compute.osAdminLogin` or `roles/compute.osLogin`, on the VM project. Users from outside the project's organization also need `roles/compute.osLoginExternalUser` on that organization. |
| `rdp` | `roles/iap.tunnelResourceAccessor` on the VM project, plus a login on the VM's RDP server |

The VM has no service account, so OS Login users don't need `roles/iam.serviceAccountUser`. Role details: [IAP TCP forwarding](https://cloud.google.com/iap/docs/using-tcp-forwarding) and [Set up OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin).

## Quick start (macOS and Linux)

```bash
git clone https://github.com/ryeknowles/databricks-gcp-psc-browser-tunnel.git
cd databricks-gcp-psc-browser-tunnel
cp psc-browser-tunnel.env.example psc-browser-tunnel.env   # fill in your values

./psc-browser-tunnel.sh up       # firewall rule and VM
./psc-browser-tunnel.sh check    # DNS and HTTPS checks from the VM
./psc-browser-tunnel.sh tunnel   # opens Chrome through the VM; Ctrl-C closes the tunnel
./psc-browser-tunnel.sh down     # deletes the VM and the firewall rule
```

`DRY_RUN=1 ./psc-browser-tunnel.sh up` prints the gcloud commands without running them. On Windows, see [Windows computers](#windows-computers).

## Commands

| Command | What it does |
|---|---|
| `up` | Enables the Compute Engine, IAP, and OS Login APIs. Creates the firewall rule `allow-iap-ingress-22-3389` (tcp:22 and tcp:3389 from IAP's range, `35.235.240.0/20`, to VMs tagged `iap-jump`) and the VM. Lists the region's PSC endpoints to Databricks service attachments, so you can compare their IPs with `check`. Skips anything that already exists. |
| `check` | Runs on the VM: resolves the workspace URL, the `dp-` URL, `<workspace-region>.psc-auth.gcp.databricks.com`, `<workspace-region>.psc.gcp.databricks.com`, and `accounts.gcp.databricks.com`, then calls the workspace over HTTPS. Retries while a new VM is still starting. |
| `tunnel` | Opens the SOCKS5 proxy on `127.0.0.1:1080` through IAP and starts Chrome with its own profile, so your usual Chrome profile and its proxy settings stay as they are. |
| `rdp` | Forwards `localhost:3389` to the VM's port 3389 through IAP. |
| `down` | Deletes the VM and the firewall rule. gcloud asks before each delete. |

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
| `SSH_KEY` | | `~\.ssh\psc_jump` | Windows scripts only: SSH key for OS Login, created if it's missing |
| `OS_LOGIN_KEY_TTL` | | `1d` | Windows scripts only: how long the key stays in your OS Login profile; empty for no expiry |

### Finding the values

On Windows, `.\windows\0-Find-Settings.ps1` finds them, asking when there's a choice, and writes the file. Elsewhere, these commands give them, run against the project that holds the inbound endpoint:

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

If your computer can already reach the endpoint another way, such as a VPN or Interconnect, only the Chrome window that `tunnel` starts uses the tunnel. Your other browsers keep reaching the workspace the other way. On Windows, `.\windows\6-Test-TrafficPath.ps1`, run while the tunnel is open, checks all of this and reports which programs bypass the tunnel. By hand:

- `check` should show the inbound endpoint's IP for the workspace URL, the `dp-` URL, and the `psc-auth` name, and an HTTPS response (for example 303) from that IP. `<workspace-region>.psc.gcp.databricks.com` and `accounts.gcp.databricks.com` show `does not resolve` unless you added those records; `split` mode doesn't need them.
- While you're signed in, list the VM's HTTPS connections. With `roles/compute.osAdminLogin`, which gives sudo, you can see which process holds each one. The connections that `sshd` holds carry the browser traffic, and they should go to the endpoint's IP:

  ```bash
  gcloud compute ssh psc-jump-vm --zone <ZONE> --project <PROJECT> --tunnel-through-iap \
    --command 'sudo ss -tnp state established "( dport = :443 )"'
  ```

  With `roles/compute.osLogin` (no sudo), run `ss -tn state established "( dport = :443 )"` instead. It lists the destinations without the process names. Connections from the Google guest agents (`google_guest_agent`, `google_osconfig`, and others) go to Google APIs and aren't browser traffic.
- On the VM, `ss -tn state established "( sport = :22 )"` lists the SSH sessions. Each should come from IAP's range, `35.235.240.0/20`, not from your own network.
- On your computer, the Chrome window that `tunnel` started should connect only to `127.0.0.1:<SOCKS_PORT>` and to public addresses (the sign-in pages and the Databricks UI assets). A connection from it to the endpoint's private IP would mean the workspace traffic bypasses the tunnel.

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

.\windows\0-Find-Settings.ps1     # checks this computer, finds your settings, writes the file
.\windows\3-Test-Iam.ps1         # do you have the roles? prints the grants if not
.\windows\1-New-JumpVm.ps1       # APIs, firewall rule and VM
.\windows\2-Test-Firewall.ps1    # can IAP reach the VM, and the VM the endpoint?
.\windows\4-Test-Workspace.ps1   # DNS and HTTPS from the VM
.\windows\5-Start-Tunnel.ps1     # opens Chrome through the VM; leave it running
```

1. `0-Find-Settings.ps1` needs nothing from you up front. It checks that gcloud, the OpenSSH client and Chrome are installed, offers `gcloud auth login` if no account is logged in, and searches the projects you can see for inbound PSC endpoints to Databricks. It then picks the subnet for the VM and the workspace URL from the `gcp.databricks.com` private zone. Where there's more than one endpoint, account, subnet or workspace, it shows a numbered list; press Enter for the first. It asks which project the VM goes in (Enter for the endpoint's project; give the service project with Shared VPC), shows the values, and writes `psc-browser-tunnel.env` when you say yes.
   - If you know the project that holds the endpoint, name it to skip the search: `.\windows\0-Find-Settings.ps1 <project>`. With more than 40 projects, it asks for the ID or part of it.
   - Run it again whenever something changes. It updates only the values it finds, keeps the rest of the file and its comments, and saves the old file as `psc-browser-tunnel.env.bak`.
   - Other settings, such as `VM_NAME` or `MODE`, are listed commented out in the file; see [Settings](#settings).
2. `3-Test-Iam.ps1` doesn't need the VM. If a role is missing, it prints the commands that grant just what's needed.
3. A new VM takes about a minute to start SSH. `4-Test-Workspace.ps1` retries until it answers.
4. Sign in to the workspace in the Chrome window that `5-Start-Tunnel.ps1` opens. Ctrl-C in its PowerShell window closes the tunnel.
5. To confirm where the traffic goes, run `.\windows\6-Test-TrafficPath.ps1` in a second PowerShell window while the tunnel is open.

Next time, run only `5-Start-Tunnel.ps1`. The VM costs about $13 a month while it exists (an `e2-small` and its 10 GB disk in `us-central1`, at list prices). When you no longer need it, run `.\windows\7-Remove-JumpVm.ps1`.

If PowerShell says that running scripts is disabled, run `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` once, or start each script with `powershell -ExecutionPolicy Bypass -File`. Scripts from a ZIP download are marked as coming from the internet; `Get-ChildItem .\windows | Unblock-File` clears that. `$env:DRY_RUN = '1'` makes `1-New-JumpVm.ps1` and `7-Remove-JumpVm.ps1` print their changes instead of making them; `Remove-Item Env:DRY_RUN` turns that off.

### What each script does

| Script | What it does | Changes |
|---|---|---|
| `0-Find-Settings.ps1` | Checks for gcloud, OpenSSH and Chrome, and a logged-in account. Finds the inbound PSC endpoints to Databricks, in the project you name or in every project you can see. An endpoint to the `plproxy` attachment counts as inbound unless its network also has an endpoint to the relay (`ngrok`), which marks a back-end pair. Then finds the subnets in its region and the workspace URL and region from the `gcp.databricks.com` zone attached to that network, and warns about a missing `dp-` or `psc-auth` record. Asks when there's a choice, then writes or updates the settings file. `-Project` sets the VM project, `-Save` writes without asking, `-Auto` asks nothing. | Nothing (writes only the local settings file) |
| `1-New-JumpVm.ps1` | As `up`. Enables whichever of the Compute Engine, IAP, and OS Login APIs are off, creates the firewall rule and the VM, and lists the PSC endpoints. The VM also gets `enable-guest-attributes=TRUE`, so it publishes its SSH host keys. | Google Cloud |
| `2-Test-Firewall.ps1` | Reads the rules and policies that apply to the VM's network interface: hierarchical firewall policies, then VPC firewall rules and network firewall policies in the VPC's enforcement order. Says whether tcp:22 from IAP's range, and tcp:443 to each inbound PSC endpoint, is allowed, and by which rule. Rules that match on FQDNs, address groups, regions, threat intelligence, or secure tags show as `unknown`. | Nothing |
| `3-Test-Iam.ps1` | Asks Google Cloud (`testIamPermissions`) which of the permissions each script needs your account has, on the VM project, the network project, and the subnet. When some are missing, it prints the grants that fix them: the fewest, smallest predefined roles that cover only what's missing, each on the narrowest resource. `-Scripts 4,5,6` checks only what using the tunnel needs; `-Member group:...` writes the fix for a group; `-Terraform` writes it as Terraform. A role granted on a single VM doesn't show up. | Nothing |
| `4-Test-Workspace.ps1` | As `check`, over an IAP tunnel to port 22 and `ssh` | Your OS Login profile |
| `5-Start-Tunnel.ps1` | As `tunnel`: an IAP tunnel to port 22, `ssh -D`, and Chrome with its own profile. `$env:MODE = 'all'` switches the browser mode; `-NoBrowser` opens only the proxy. | Your OS Login profile |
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

### SSH keys and host keys

The scripts use an SSH key of their own (`SSH_KEY`, `~\.ssh\psc_jump` by default, created if it's missing) and add it to your OS Login profile on each run, for `OS_LOGIN_KEY_TTL` (one day by default). `ssh` checks the VM's host key against the keys the VM publishes as guest attributes. A VM created without `enable-guest-attributes`, for example by `psc-browser-tunnel.sh up`, publishes none, and `ssh` then trusts the first key it sees. Each VM gets its own known hosts file in `~\.psc-browser-tunnel`, so a VM that's deleted and created again doesn't trip a host-key warning.

Each script opens its own IAP tunnel on a free local port, so the checks can run while `5-Start-Tunnel.ps1` is open. When a check ends, the VM can keep its SSH session open for about ten minutes before IAP closes it; that's harmless.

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
| `port 1080 is already in use` | Another tunnel is open; close it or set `SOCKS_PORT` |
| `Host key verification failed` (Windows scripts) | The VM publishes no host keys and was created again; `7-Remove-JumpVm.ps1` deletes its known hosts file, or delete `~\.psc-browser-tunnel\known_hosts-<VM_NAME>` |
| `... cannot be loaded because running scripts is disabled on this system` | PowerShell's execution policy; see [Windows computers](#windows-computers) |
| `Nothing listens on 127.0.0.1:1080` (`6-Test-TrafficPath.ps1`) | Start `5-Start-Tunnel.ps1` first, in another window |
| `0-Find-Settings.ps1` finds no endpoint or no zone | The endpoint is in a project your account can't list, or the `gcp.databricks.com` zone is in another project; name the project (`0-Find-Settings.ps1 <project>`), or fill in the settings by hand |
| `Missing from ...` or `No settings file at ...` | Run `.\windows\0-Find-Settings.ps1` |
| `0-Find-Settings.ps1` calls your inbound endpoint a back end | Its network also has an endpoint to the relay (`ngrok`) attachment; fill in the settings by hand |
| `gcloud compute ssh --troubleshoot` | gcloud's checks for IAP, permissions, and the VM. It can create a Connectivity Test in the project. |

## References

- Databricks: [Configure inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/front-end/front-end-private-connect), [Configure DNS for Google Cloud inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/classic/psc-dns), [Enable Private Service Connect for your workspace](https://docs.databricks.com/gcp/en/security/network/classic/private-service-connect)
- Google Cloud: [Using IAP for TCP forwarding](https://cloud.google.com/iap/docs/using-tcp-forwarding), [Set up OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin), [Private Google Access](https://cloud.google.com/vpc/docs/private-google-access)
- Chromium: [Configuring a SOCKS proxy server in Chrome](https://www.chromium.org/developers/design-documents/network-stack/socks-proxy/)

Test results: [TESTING.md](TESTING.md).

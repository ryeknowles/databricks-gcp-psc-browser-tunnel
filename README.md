# Browser access to a private Databricks workspace on Google Cloud through IAP

`psc-browser-tunnel.sh` lets you open a Databricks on Google Cloud workspace in the browser on your own computer when the workspace only accepts traffic over inbound (front-end) Private Service Connect (PSC). It creates a small Linux jump VM in the transit VPC that holds your inbound PSC endpoint. It reaches that VM through Identity-Aware Proxy (IAP) TCP forwarding and starts a separate Chrome window that sends the workspace traffic through the VM.

The VM needs no external IP address, no service account, and no extra packages.

## How it works

```
Chrome on your computer
  │  SOCKS5 proxy on 127.0.0.1:1080 (the hostname is sent unresolved)
  ▼
gcloud compute ssh --tunnel-through-iap  (SSH dynamic forwarding, ssh -D)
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
- macOS or Linux with bash, `nc`, and Google Chrome. For Windows, use the PowerShell scripts in [Windows computers](#windows-computers).
- The Google Cloud CLI, logged in: `gcloud auth login`.

**Roles**

| Command | Roles |
|---|---|
| `up`, `down` | `roles/compute.instanceAdmin.v1` and `roles/serviceusage.serviceUsageAdmin` on the VM project. `roles/compute.securityAdmin` on the project that owns the VPC, for the firewall rule. `roles/compute.networkUser` on the subnet when the VPC is a Shared VPC in a host project. |
| `check`, `tunnel` | `roles/iap.tunnelResourceAccessor`, and `roles/compute.osAdminLogin` or `roles/compute.osLogin`, on the VM project. Users from outside the project's organization also need `roles/compute.osLoginExternalUser` on that organization. |
| `rdp` | `roles/iap.tunnelResourceAccessor` on the VM project, plus a login on the VM's RDP server |

The VM has no service account, so OS Login users don't need `roles/iam.serviceAccountUser`. Role details: [IAP TCP forwarding](https://cloud.google.com/iap/docs/using-tcp-forwarding) and [Set up OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin).

## Quick start

```bash
git clone https://github.com/ryeknowles/databricks-gcp-psc-browser-tunnel.git
cd databricks-gcp-psc-browser-tunnel
cp psc-browser-tunnel.env.example psc-browser-tunnel.env   # fill in your values

./psc-browser-tunnel.sh up       # firewall rule and VM
./psc-browser-tunnel.sh check    # DNS and HTTPS checks from the VM
./psc-browser-tunnel.sh tunnel   # opens Chrome through the VM; Ctrl-C closes the tunnel
./psc-browser-tunnel.sh down     # deletes the VM and the firewall rule
```

`DRY_RUN=1 ./psc-browser-tunnel.sh up` prints the gcloud commands without running them.

## Commands

| Command | What it does |
|---|---|
| `up` | Enables the Compute Engine, IAP, and OS Login APIs. Creates the firewall rule `allow-iap-ingress-22-3389` (tcp:22 and tcp:3389 from IAP's range, `35.235.240.0/20`, to VMs tagged `iap-jump`) and the VM. Lists the region's PSC endpoints to Databricks service attachments, so you can compare their IPs with `check`. Skips anything that already exists. |
| `check` | Runs on the VM: resolves the workspace URL, the `dp-` URL, `<workspace-region>.psc-auth.gcp.databricks.com`, `<workspace-region>.psc.gcp.databricks.com`, and `accounts.gcp.databricks.com`, then calls the workspace over HTTPS. Retries while a new VM is still starting. |
| `tunnel` | Opens the SOCKS5 proxy on `127.0.0.1:1080` through IAP and starts Chrome with its own profile, so your usual Chrome profile and its proxy settings stay as they are. |
| `rdp` | Forwards `localhost:3389` to the VM's port 3389 through IAP. |
| `down` | Deletes the VM and the firewall rule. gcloud asks before each delete. |

## Settings

Set these in `psc-browser-tunnel.env` (next to the script) or as environment variables. Environment variables win over the file, so `MODE=all ./psc-browser-tunnel.sh tunnel` works with `MODE=split` in the file. `CONFIG=<file>` points to another settings file.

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
| `IAP_SSH_PORT` | | `2222` | Windows scripts only: local port for the IAP tunnel to the VM's port 22 |

## Browser modes and sign-in

When unified login is on, Databricks redirects workspace sign-in to `accounts.gcp.databricks.com` ([Configure inbound Private Service Connect with unified login](https://docs.databricks.com/gcp/en/security/network/front-end/front-end-private-connect#configure-inbound-private-service-connect-with-unified-login)). The two modes handle that redirect differently.

| Mode | What goes through the VM | Sign-in |
|---|---|---|
| `split` (default) | Only the workspace URL, the `dp-` URL, and `*.psc-auth.gcp.databricks.com`. Everything else, including `accounts.gcp.databricks.com` and your identity provider, goes directly from your computer. | Works while your computer can reach `accounts.gcp.databricks.com` and your identity provider. This is how a corporate network behaves when its DNS sends only the workspace names to the inbound endpoint. |
| `all` | Everything from that Chrome window, as for a browser inside the transit VPC. | Stops at `accounts.gcp.databricks.com` unless the private zone has a record for it. That record, and reaching unified login through an endpoint, are part of private access to account-level resources, which is in Beta and needs the account-level context-based ingress policy to allow the endpoint. Identity provider pages also need outbound internet access from the VM, for example Cloud NAT. In testing, `accounts.google.com` answered through Private Google Access without NAT, and `login.microsoftonline.com` didn't. |

Use `split` for day-to-day access. Use `MODE=all ./psc-browser-tunnel.sh tunnel` to see what a browser inside the transit VPC sees.

Chrome takes the proxy settings when it starts the profile in `CHROME_PROFILE_DIR`. Close any window that uses that profile before you run `tunnel` again or switch modes.

## Checking that traffic goes through the endpoint

- `check` should show the inbound endpoint's IP for the workspace URL, the `dp-` URL, and the `psc-auth` name, and an HTTPS response (for example 303) from that IP. `<workspace-region>.psc.gcp.databricks.com` and `accounts.gcp.databricks.com` show `does not resolve` unless you added those records; `split` mode doesn't need them.
- While you're signed in, list the VM's HTTPS connections. With `roles/compute.osAdminLogin`, which gives sudo, you can see which process holds each one. The connections that `sshd` holds carry the browser traffic, and they should go to the endpoint's IP:

  ```bash
  gcloud compute ssh psc-jump-vm --zone <ZONE> --project <PROJECT> --tunnel-through-iap \
    --command 'sudo ss -tnp state established "( dport = :443 )"'
  ```

  With `roles/compute.osLogin` (no sudo), run `ss -tn state established "( dport = :443 )"` instead. It lists the destinations without the process names. Connections from the Google guest agents (`google_guest_agent`, `google_osconfig`, and others) go to Google APIs and aren't browser traffic.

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

The `windows` folder has the same steps as separate PowerShell scripts, for Windows PowerShell 5.1 and later. They read the same settings file as the bash script, `psc-browser-tunnel.env` in the repository root (or the file in `$env:CONFIG`), and environment variables win over it. They need the Google Cloud CLI, Google Chrome, and the OpenSSH client, which is an optional feature of Windows 10 (version 1809 and later) and Windows 11; if `ssh` isn't found, add it ([Get started with OpenSSH for Windows](https://learn.microsoft.com/en-us/windows-server/administration/openssh/openssh_install_firstuse)).

```powershell
git clone https://github.com/ryeknowles/databricks-gcp-psc-browser-tunnel.git
cd databricks-gcp-psc-browser-tunnel
Copy-Item psc-browser-tunnel.env.example psc-browser-tunnel.env   # fill in your values

.\windows\1-New-JumpVm.ps1       # APIs, firewall rule and VM
.\windows\2-Test-Firewall.ps1    # firewall rules and policies that apply to the VM
.\windows\3-Test-Iam.ps1         # your permissions for each script
.\windows\4-Test-Workspace.ps1   # DNS and HTTPS checks from the VM
.\windows\5-Start-Tunnel.ps1     # opens Chrome through the VM; Ctrl-C closes the tunnel
.\windows\6-Remove-JumpVm.ps1    # deletes the VM and the firewall rule
```

`$env:DRY_RUN = '1'` makes `1-New-JumpVm.ps1` and `6-Remove-JumpVm.ps1` print their changes instead of making them. If PowerShell says that running scripts is disabled, run `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` once, or start each script with `powershell -ExecutionPolicy Bypass -File`. Scripts from a ZIP download are marked as coming from the internet; `Get-ChildItem .\windows | Unblock-File` clears that.

| Script | What it does | Changes |
|---|---|---|
| `1-New-JumpVm.ps1` | As `up`. Enables whichever of the Compute Engine, IAP, and OS Login APIs are off, creates the firewall rule and the VM, and lists the PSC endpoints. The VM also gets `enable-guest-attributes=TRUE`, so it publishes its SSH host keys. | Google Cloud |
| `2-Test-Firewall.ps1` | Reads the rules and policies that apply to the VM's network interface: hierarchical firewall policies, then VPC firewall rules and network firewall policies in the VPC's enforcement order. Says whether tcp:22 from IAP's range, and tcp:443 to each inbound PSC endpoint, is allowed, and by which rule. Rules that match on FQDNs, address groups, regions, threat intelligence, or secure tags show as `unknown`. | Nothing |
| `3-Test-Iam.ps1` | Asks Google Cloud (`testIamPermissions`) which permissions each script needs your account has, on the VM project, the network project, and the subnet, and names the role for any that's missing. It works before the VM exists. A role granted on a single VM doesn't show up. | Nothing |
| `4-Test-Workspace.ps1` | As `check`, over an IAP tunnel to port 22 and `ssh` | Your OS Login profile |
| `5-Start-Tunnel.ps1` | As `tunnel`: an IAP tunnel to port 22, `ssh -D`, and Chrome with its own profile. `-NoBrowser` opens only the proxy. | Your OS Login profile |
| `6-Remove-JumpVm.ps1` | As `down`. Keeps the firewall rule while another VM in the project carries its tag. `-Yes` skips gcloud's prompts; `-RemoveKey` takes your key off OS Login. | Google Cloud |

Roles are the same as for the bash commands; `3-Test-Iam.ps1` checks them. `2-Test-Firewall.ps1` also needs `compute.instances.getEffectiveFirewalls`, which `roles/compute.instanceAdmin.v1` has.

The scripts use an SSH key of their own (`SSH_KEY`, created if it's missing) and add it to your OS Login profile on each run, for `OS_LOGIN_KEY_TTL` (one day by default). `ssh` checks the VM's host key against the keys the VM publishes as guest attributes. A VM created without `enable-guest-attributes`, for example by `psc-browser-tunnel.sh up`, publishes none, and `ssh` then trusts the first key it sees. Each VM gets its own known hosts file in `~\.psc-browser-tunnel`, so a VM that's deleted and created again doesn't trip a host-key warning.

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
| Chrome opens without the proxy | A Chrome window with the same profile was already open; close it and run `tunnel` again |
| `port 1080 is already in use` | Another tunnel is open; close it or set `SOCKS_PORT` |
| `Host key verification failed` (Windows scripts) | The VM publishes no host keys and was created again; `6-Remove-JumpVm.ps1` deletes its known hosts file, or delete `~\.psc-browser-tunnel\known_hosts-<VM_NAME>` |
| `... cannot be loaded because running scripts is disabled on this system` | PowerShell's execution policy; see [Windows computers](#windows-computers) |
| `gcloud compute ssh --troubleshoot` | gcloud's checks for IAP, permissions, and the VM. It can create a Connectivity Test in the project. |

## References

- Databricks: [Configure inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/front-end/front-end-private-connect), [Configure DNS for Google Cloud inbound Private Service Connect](https://docs.databricks.com/gcp/en/security/network/classic/psc-dns), [Enable Private Service Connect for your workspace](https://docs.databricks.com/gcp/en/security/network/classic/private-service-connect)
- Google Cloud: [Using IAP for TCP forwarding](https://cloud.google.com/iap/docs/using-tcp-forwarding), [Set up OS Login](https://cloud.google.com/compute/docs/oslogin/set-up-oslogin), [Private Google Access](https://cloud.google.com/vpc/docs/private-google-access)
- Chromium: [Configuring a SOCKS proxy server in Chrome](https://www.chromium.org/developers/design-documents/network-stack/socks-proxy/)

Test results: [TESTING.md](TESTING.md).

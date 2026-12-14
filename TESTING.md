# Test record

Tested on 2026-12-14 from macOS (bash 3.2, Google Cloud SDK 595.0.0, Chrome 158).

## Test environment

- **Workspace:** Databricks on Google Cloud, us-central1, Enterprise. Its private access settings block public access, with private access level Account.
- **Transit VPC:**
  - The inbound PSC endpoint, status `ACCEPTED` and registered in the Databricks account.
  - A `gcp.databricks.com` Cloud DNS private zone with A records for the workspace URL, the `dp-` URL, and `us-central1.psc-auth.gcp.databricks.com`, and no `accounts.gcp.databricks.com` record.
  - Private Google Access on the VM subnet, and no Cloud NAT.
- **Organization policies in force:** no external IPs, Shielded VM required, and domain restricted sharing.

## Results

| Step | Result |
|---|---|
| `up` | Enabled the IAP API (Compute Engine and OS Login were already on), and created the firewall rule and the VM with no external IP |
| `check` right after `up` | IAP returned 4003 while the VM was starting. A run a few seconds after boot finished passed, and `check` now retries. |
| `check` | The workspace URL, the `dp-` URL, and `us-central1.psc-auth.gcp.databricks.com` resolved to the endpoint IP. `us-central1.psc.gcp.databricks.com` and `accounts.gcp.databricks.com` didn't resolve. HTTPS to the workspace returned 303 from the endpoint IP. |
| curl through the tunnel (`--socks5-hostname`) | The workspace returned 303 to `https://accounts.gcp.databricks.com/oidc/auth?...` (unified login). `dp-` returned 302 and `psc-auth` 303. `accounts.gcp.databricks.com` failed through the tunnel because the VM can't resolve it, and returned 303 directly from the computer. |
| `tunnel`, split mode | Observed interactively in Chrome: workspace URL, then unified login on `accounts.gcp.databricks.com` (direct), then signed in and back in the workspace. Right after, the VM's HTTPS connections held by `sshd` all went to the endpoint IP. |
| `all` mode (headless Chrome) | The redirect to `accounts.gcp.databricks.com` failed with `ERR_SOCKS_CONNECTION_FAILED` |
| Internet from the VM, through the tunnel | `accounts.google.com` returned 302 and `www.googleapis.com` 404, through Private Google Access. `example.com` and `login.microsoftonline.com` didn't respond within 12 seconds. |
| Manual path (`gcloud compute start-iap-tunnel` to port 22, then `ssh -D` as the OS Login user) | The workspace returned 303 to `accounts.gcp.databricks.com`, the same as `tunnel` |
| PAC routing (headless Chrome, against a closed proxy port before the VM existed) | The workspace URL, the `dp-` URL, and a `psc-auth` name failed at the proxy (`ERR_PROXY_CONNECTION_FAILED`), and `accounts.gcp.databricks.com` loaded directly. A made-up host sent to SOCKS5 also failed at the proxy instead of at DNS, so Chrome didn't resolve it locally. |

## Windows scripts

Tested on 2026-12-14 from Windows 11 (Windows PowerShell 5.1, OpenSSH for Windows 9.5p2, Google Cloud SDK 593.0.0, Chrome 158), against the same workspace and transit VPC as above. The scripts created their own VM and firewall rule, with a different name and network tag from the macOS test's, so that test's VM and rule weren't touched. The settings file had a value with an inline comment, and an SSH key and Chrome profile in folders whose names have spaces. Each script opens its IAP tunnel on a free local port; `2-Test-Firewall.ps1`, `4-Test-Workspace.ps1` and `6-Test-TrafficPath.ps1` were run again after that change, the last two while `5-Start-Tunnel.ps1` held its own tunnel.

| Step | Result |
|---|---|
| `0-Find-Settings.ps1` with no project named, answering at the prompts | Checked gcloud, OpenSSH and Chrome, then searched the account's 7 projects (about 20 seconds) and listed the inbound endpoints in two of them. A project with both a back-end pair and an inbound endpoint showed the back-end `plproxy` endpoint as back end; before that check, it was offered as inbound, because both go to the same `plproxy` attachment. Chose the transit project's endpoint, took the defaults, and wrote the same values as were set by hand, followed by the template's optional settings, commented out. |
| `0-Find-Settings.ps1 <project>` on an existing file | Changed only the values it found, kept the other settings and an inline comment, kept LF line endings, and saved the old file as `.bak`. A VM project ID that couldn't be read gave a warning. Run again with nothing changed, it wrote nothing. `-Auto`, and `-NonInteractive` with two endpoints to choose from, took the first choice, asked nothing, and wrote nothing without `-Save`. |
| A numbered script with no settings file | Stopped with `No settings file at ...` and pointed to `0-Find-Settings.ps1` |
| `0-Find-Settings.ps1 -Save` | From the transit project alone: found the inbound endpoint (`ACCEPTED`), both subnets, and the zone's three A records. It chose the VM subnet over the endpoint's /28 and wrote the same values that had been set by hand. |
| `1-New-JumpVm.ps1` with `DRY_RUN=1` | Printed the firewall rule and VM commands, created nothing, and listed the endpoint (`ACCEPTED`) |
| `3-Test-Iam.ps1` | Every permission present (the test account has broad roles, so a missing permission wasn't seen). The subnet check and the same-domain check for `roles/compute.osLoginExternalUser` worked. After many calls in a row, Google answered `429 Too Many Requests` for up to about half a minute; the script now waits and retries, and a run that hit it passed after 35 seconds. |
| `3-Test-Iam.ps1` fix, with missing permissions simulated | Nine cases, with Google's answers replaced locally: nothing missing; no roles, all scripts or only 4 to 6; no firewall rights; only the subnet; only IAP, as Terraform for a group; only the optional permissions; and the VM in a project of its own, with gcloud and Terraform output. Each fix named only roles that cover what was missing, on the right project or subnet, and the roles' permission lists were checked against `gcloud iam roles describe`. This found that an account with none of the permissions got neither FAIL lines nor a fix, because Google then leaves out the permission list (also true before this change); fixed. |
| `1-New-JumpVm.ps1` | APIs already on, so none were enabled. Created the firewall rule and the VM with no external IP, with `enable-oslogin` and `enable-guest-attributes`. |
| `2-Test-Firewall.ps1` | VM running, tag present, no firewall policies on the VPC. tcp:22 and tcp:3389 from IAP allowed by the new rule; tcp:443 to the endpoint allowed by the implied egress rule. Hierarchical and network firewall policies, deny rules, partial ranges, tags, ports, and the enforcement order were checked separately against 16 made-up rule sets, all with the expected result. |
| `4-Test-Workspace.ps1` | Right after `1-New-JumpVm.ps1` finished, with no retry needed. Three host keys from guest attributes, checked strictly. The workspace URL, the `dp-` URL, and `us-central1.psc-auth.gcp.databricks.com` resolved to the endpoint IP; `us-central1.psc` and `accounts` didn't resolve. HTTPS returned 303 from the endpoint IP. |
| `5-Start-Tunnel.ps1`, split mode | Proxy open and Chrome started with the PAC file and its own profile. Through the proxy (`curl --socks5-hostname`): the workspace returned 303 to unified login on `accounts.gcp.databricks.com`, `dp-` 302, `psc-auth` 303, and `accounts.gcp.databricks.com` failed because the VM can't resolve it. A headless Chrome with the same PAC file ended on the identity provider's sign-in page; while it loaded, the VM's HTTPS connections held by `sshd` all went to the endpoint IP. |
| Signing in through `5-Start-Tunnel.ps1`'s Chrome window | Signed in interactively (Entra ID, then unified login, then the workspace). The profile's history shows `login.microsoftonline.com`, `accounts.gcp.databricks.com`, and the workspace, in that order. |
| `6-Test-TrafficPath.ps1`, signed in, from a computer whose network also has a site-to-site VPN to the transit VPC | This computer's DNS returned the endpoint IP for the workspace names and could reach it over the VPN. The tunnel's Chrome window had connections only to the proxy and to public addresses. It flagged another Chrome profile connected straight to the endpoint over the VPN. The IAP connection went to a Google public address through the internet router. On the VM, every SSH session came from IAP's range, and two connections were open from the VM to the endpoint. A trace confirmed the paths split at the router: IAP's address goes to the ISP, and the endpoint's goes into the VPN. |
| `all` mode Chrome arguments | Headless Chrome with the arguments `5-Start-Tunnel.ps1` builds for `MODE=all`: the redirect to `accounts.gcp.databricks.com` failed with `ERR_SOCKS_CONNECTION_FAILED`, as on macOS |
| PAC routing, without a VM | A local SOCKS5 listener that logs each request: the workspace URL, the `dp-` URL, and the `psc-auth` name arrived as domain names (address type 3), so Chrome on Windows doesn't resolve them locally. `accounts.gcp.databricks.com` and `www.google.com` loaded directly. |
| Leftover SSH sessions | Killing the IAP tunnel right after `ssh` exits sometimes left the session open on the VM; a pause before the kill didn't change that. IAP closed each leftover after about ten minutes. Using gcloud as an ssh `ProxyCommand` with `--listen-on-stdin` closed every session, but gcloud on Windows prints a traceback each time `ssh` exits, so the scripts keep the local port. |
| `7-Remove-JumpVm.ps1` with `DRY_RUN=1` | Printed the deletes. The first run deleted the VM's known hosts file anyway; fixed, and the fix checked. |
| `7-Remove-JumpVm.ps1 -Yes -RemoveKey` | Deleted the VM and the firewall rule (no other VM carried its tag), removed the VM's known hosts file, and took the key off OS Login. Afterwards the project listed neither, the OS Login profile no longer had the key, and the macOS test's VM and rule were still there. |

## Not tested

- The Windows scripts with an account that really lacks some permissions; the IAM check's fix was tested with simulated answers only, and its grant commands weren't run
- RDP, and Windows Server or RHEL jump VMs
- A Shared VPC host project, CMEK boot disks, and an Assured Workloads folder
- Context-based ingress private access policies, and an endpoint in a different region from the workspace
- `MODE=all` with Cloud NAT, and sign-in with an identity provider other than the test account's

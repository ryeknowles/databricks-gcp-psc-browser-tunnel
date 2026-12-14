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

## Windows steps

Tested on 2026-12-14 on Windows 11 (Windows PowerShell 5.1, OpenSSH for Windows 9.5p2, Google Cloud SDK 593.0.0, Chrome 158), without a jump VM. Each code block was taken from the README as GitHub's copy button gives it.

| Step | Result |
|---|---|
| 2, without a `.ssh` folder | The original `ssh-keygen -f "$HOME\.ssh\psc_jump"` failed with `No such file or directory`. With `New-Item -ItemType Directory -Force` first, it created the key pair. |
| 4, user name | `posixAccounts[0].username` and the `primary` lookup through `ConvertFrom-Json` both returned the OS Login user name. `describe-profile` doesn't accept `--filter`. `ssh -G` with step 4's arguments showed the user, port 2222, and `dynamicforward [127.0.0.1]:1080`. |
| 5, PAC routing | Chrome (headless, otherwise the same arguments, a profile path with spaces), with a local SOCKS5 listener on port 1080 that logs each request. The workspace URL, the `dp-` URL, and `us-central1.psc-auth.gcp.databricks.com` arrived as domain names (address type 3), so Chrome didn't resolve them locally. `accounts.gcp.databricks.com` and `www.google.com` loaded directly and never reached the listener. |
| 5, `Start-Process chrome` | Found Chrome through its App Paths registration and passed the quoted `--user-data-dir` intact |
| `gcloud` in PowerShell | Runs `gcloud.ps1`, which works only when the execution policy allows scripts; `gcloud.cmd` doesn't need that |

## Not tested

- Windows steps 3 and 4 (`gcloud compute start-iap-tunnel` and `ssh -D`) against a VM; on macOS they worked, see *Manual path* above
- RDP, and Windows Server or RHEL jump VMs
- A Shared VPC host project, CMEK boot disks, and an Assured Workloads folder
- Context-based ingress private access policies, and an endpoint in a different region from the workspace
- `MODE=all` with Cloud NAT, and sign-in with an identity provider other than the test account's

# Test record

Tested on 2026-12-14 from macOS (bash 3.2, Google Cloud SDK 595.0.0, Chrome 158) and Windows 11, against one workspace and transit VPC. The first macOS run used an earlier `psc-browser-tunnel.sh` that connected with `gcloud compute ssh`; the second used the current version, which connects the way the Windows scripts do.

## Test environment

- **Workspace:** Databricks on Google Cloud, us-central1, Enterprise. Its private access settings block public access, with private access level Account.
- **Transit VPC:**
  - The inbound PSC endpoint, status `ACCEPTED` and registered in the Databricks account.
  - A `gcp.databricks.com` Cloud DNS private zone with A records for the workspace URL, the `dp-` URL, and `us-central1.psc-auth.gcp.databricks.com`, and no `accounts.gcp.databricks.com` record.
  - Private Google Access on the VM subnet, and no Cloud NAT.
- **Organization policies in force:** no external IPs, Shielded VM required, and domain restricted sharing.

## macOS, first run (earlier version)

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

## macOS, second run (version of commit 3002a40)

Same workspace and transit VPC, Python 3.14 as gcloud's Python. A new VM and firewall rule; the earlier ones had been deleted. This computer's local network has a site-to-site VPN to the transit VPC, its other traffic went through a VPN client, and its gcloud default project belongs to another organization.

| Step | Result |
|---|---|
| Settings file | Read without sourcing it: inline comments, single and double quotes, a path with spaces, a CRLF line ending, and an indented line. Environment variables won over the file; an empty `OS_LOGIN_KEY_TTL` meant no expiry. |
| `find-settings`, searching, with `--auto --save` | Checked gcloud, OpenSSH and Chrome, searched the account's 7 projects, and found the transit project's inbound endpoint (`ACCEPTED`). A project inside a VPC Service Controls perimeter was skipped. It chose the VM subnet over the endpoint's /28 and wrote the same values that had been set by hand, followed by the template's optional settings, commented out. |
| `find-settings <transit project>` on existing files | With the hand-set file: nothing to change, nothing written. With a CRLF file holding an old `SUBNET` with an inline comment and a `ZONE` in the region: changed `SUBNET` and kept its comment, kept the `ZONE`, added the missing values, kept CRLF line endings, and saved the old file as `.bak`. |
| `find-settings` answering at the prompts (pseudo-terminal) | Listed the three gcloud accounts with the active one marked, took the second, offered the endpoint's project for the VM, and wrote nothing when told no. |
| `find-settings <project inside a perimeter>` | gcloud exits 0 when the perimeter refuses the list. The first version reported no endpoints; it now stops with gcloud's `prohibited by organization's policy` error. |
| A command with no settings file, or with `CHANGE-ME` in a setting | Stopped with `No settings file at ...` or `Missing from ...: SUBNET`, and pointed to `find-settings` |
| `up` with `DRY_RUN=1`, then `up` | The dry run printed the firewall rule and VM commands and created nothing. Then: APIs already on, so none were enabled; created the firewall rule and the VM with no external IP, with `enable-oslogin` and `enable-guest-attributes`. |
| `test-firewall` | VM running, tag present, no firewall policies on the VPC. tcp:22 from IAP allowed by an existing rule, tcp:3389 by the new one, tcp:443 to the endpoint by the implied egress rule. The evaluation also gave the expected result for 20 made-up rule sets: tags, disabled rules, a deny tying an allow, partial ranges, port ranges, hierarchical and network policies in both enforcement orders, regional system policies after hierarchical ones, FQDN and network-context matches, and egress rules. |
| `test-iam` | With simulated answers only, in nine cases: nothing missing; no roles, for all commands or only `check`, `tunnel` and `test-path`; no firewall rights; only the subnet; only the optional permissions; only IAP; an account from another organization; and a `429` that was retried. The fix code is ported line for line from the Windows script, and each case gave the roles that algorithm picks. Not run against Google; see [Not tested](#not-tested). |
| `check` | The first run failed to add the key to OS Login (`does not have permission to access users instance`), because gcloud's default project was in another organization. The OS Login calls now name `PROJECT`, and the next run passed: key added with a one-day expiry, three host keys from guest attributes checked strictly, the three workspace names resolved to the endpoint IP, `psc` and `accounts` didn't resolve, and HTTPS returned 303 from the endpoint IP. |
| `tunnel`, split mode | Proxy open. A Chrome window from the first run was still open on the tunnel's profile, with the same proxy settings, so Chrome reused it instead of starting. Through the proxy (`curl --socks5-hostname`): the workspace returned 303 to unified login on `accounts.gcp.databricks.com`, `dp-` 302, `psc-auth` 303, and `accounts.gcp.databricks.com` failed. Headless Chrome with the script's PAC file ended on the identity provider's sign-in page; with its `MODE=all` arguments, the redirect failed with `ERR_SOCKS_CONNECTION_FAILED`. |
| `test-path` | This computer's DNS returned the endpoint IP for the workspace URL and the `dp-` URL (the `psc-auth` name got no answer), and it could reach the endpoint over the site-to-site VPN, which it reported. The tunnel's Chrome window had connections only to the proxy and to public addresses. The IAP connection went to a Google public address through the VPN client's interface. On the VM, both SSH sessions came from IAP's range, and two connections were open to the endpoint. |
| `tunnel` again, and Ctrl-C | A second `tunnel` stopped with `port 1080 is already in use`. Ctrl-C, sent through a pseudo-terminal as a terminal sends it, closed the tunnel: the script exited with 130, and no `ssh` or IAP process was left. |
| `down` with `DRY_RUN=1`, then `down --yes --remove-key` | The dry run printed the deletes and kept the known hosts file. Then it deleted the VM and the firewall rule (no other VM carried its tag), removed the known hosts file, and took the key off OS Login. Afterwards the project listed neither, and the profile no longer had the key. With a stand-in for gcloud: when listing the VMs failed, `down` kept the firewall rule with a warning and carried on; when another VM carried the tag, it kept the rule. |

## Windows: `psc.cmd` and the daily-use changes

Tested on 2026-12-14 with a fresh test VM and firewall rule of their own, removed afterwards.

| Step | Result |
|---|---|
| `psc.cmd help`, `status`, `stop`, an unknown command | Help printed; `status` showed the settings, that the VM didn't exist, and no tunnel, in 2 seconds; `stop` said no tunnel was open. Exit codes 0, 0, 0 and 1. |
| `psc.cmd start` with no VM | Stopped with `VM psc-jump-win doesn't exist ... Create it with .\psc.cmd setup`, exit 1. The first version returned the step's output as its exit code and printed nothing; fixed by running each step with `Start-Process -Wait`. |
| `psc.cmd setup <project> -Project <project>`, every prompt at its default | Found the settings (nothing to change), passed the roles check, created the firewall rule and the VM, passed the firewall check, and the workspace check after one retry while sshd started. Created the Desktop and Start menu shortcuts (powershell.exe running `5-Start-Tunnel.ps1 -PauseOnError`, with Chrome's icon), then opened the tunnel and Chrome. The workspace check ran before the new VM had published its host keys, so ssh fell back to trusting the first key; the scripts now wait for the keys (below). |
| Host keys of a brand-new VM | VM deleted and created again, then `4-Test-Workspace.ps1` at once: it waited for the guest attributes, then checked the key strictly. 115 seconds from create to a passing check. |
| Starting again while the tunnel is open | Said the tunnel was already open, in 1.3 seconds, and opened nothing else (`-NoBrowser`). |
| A dropped connection | Killed the tunnel's `ssh`. Within 3 seconds the script said the connection dropped, opened a new IAP tunnel and ssh, and said `Reconnected`; the workspace answered 303 through the proxy again. The exit code in the message was empty (a PowerShell process-object quirk); fixed. |
| `psc.cmd stop`, with `AUTO_STOP=1` | The tunnel closed through its stop file, with no `ssh` or IAP process left and port 1080 free. The VM reached `TERMINATED` about 40 seconds later. |
| Opening from a stopped VM | The first version failed: gcloud's IAP tunnel tests port 22 when it starts and quits while sshd is still starting (4003), and that error skipped the retries. Fixed. Then 47 seconds from launch to an open proxy, of which about 25 were the VM starting; the retry wait is now 5 seconds instead of 10. |
| Opening with the VM running | From launch to an open proxy, three rounds each: 8.4 to 8.7 seconds with the scripts before these changes, 3.5 seconds after. The difference: the OS Login key isn't added again while it has more than an hour left, the host keys come from the earlier run, the account is read from gcloud's configuration file, and gcloud's IAP tunnel loads while the VM's status is read. |
| Closing the tunnel's Chrome window | The tunnel closed 9 seconds later, then the VM stopped (`AUTO_STOP=1`). The other Chrome windows on the computer were left alone. |
| Matching the bash script's later fixes | The OS Login calls now name `PROJECT`: adding a temporary key with `-Force`, reading the POSIX user, and removing the key all passed. `0-Find-Settings.ps1` on the dev project still listed the back-end pair as back end and the front-end endpoint as inbound, now going by the attachment's name, so `regional-plproxy-...` endpoints are kept out. |
| `7-Remove-JumpVm.ps1 -Yes -RemoveKey` through `psc.cmd remove` | Deleted the VM and the rule and took the key off OS Login. It left the record that the key had been added, so the next run would have skipped adding it and needed a retry; it now deletes that record too. |

## macOS: `psc.sh` and the daily-use changes

Tested on 2026-12-14 against the same workspace and transit VPC, with a new VM, firewall rule and settings file, all removed afterwards with `./psc.sh remove --yes --remove-key`.

| Step | Result |
|---|---|
| `psc.sh help`, an unknown command, `status`, `stop`, `start` with no VM | Help printed; the unknown command exited 1. `status` showed the settings, that the VM didn't exist, and no tunnel. `stop` said no tunnel was open. `start` stopped with `VM psc-jump-vm doesn't exist ... Create it with ./psc.sh setup` and left no IAP process. The first `status` stopped early with exit 141: `awk` quit at its first match and `ps` got SIGPIPE under `pipefail`; fixed. |
| `psc.sh setup <project>` in a pseudo-terminal, answering every prompt | 70 seconds end to end, by the test harness's timestamps. Found the settings and wrote them, created the firewall rule and the VM, passed the firewall check, and `check` waited about 24 seconds for the new VM's host keys, then checked them strictly. Wrote `AUTO_STOP=1`, and created the Desktop `.command` and the app in `~/Applications`. `test-iam` was a stand-in in this run (it prints a line and passes); see [Not tested](#not-tested). |
| Opening with the VM running | From launch to an open proxy, three rounds each: 5.0 to 5.5 seconds with the previous `psc-browser-tunnel.sh`, 2.1 to 2.6 seconds after. The workspace answered 303 through the proxy each time. Timing the previous version showed that a settings file whose last line is a key the script doesn't know made it exit with no message; fixed. |
| Starting again while the tunnel is open | Said the tunnel was already open, in 0.4 seconds, and opened nothing else (`--no-browser`). |
| A dropped connection | Killed the tunnel's `ssh`. The script said the connection dropped and `Reconnected` 4.8 seconds later; the workspace answered 303 again. |
| `psc.sh stop`, with `AUTO_STOP=1` | The tunnel closed through its stop file 3.8 seconds later, with no `ssh` or IAP process left and port 1080 free. The VM reached `TERMINATED` about 50 seconds after the stop. |
| Opening from a stopped VM | 45.5 seconds, and 39 seconds in a second run, from launch to an open proxy. Twice, IAP couldn't reach port 22 while the VM started (two retry warnings), and the next attempt went through. With `--keep-vm`, the VM kept running after `stop`. |
| Quitting the tunnel's Chrome (SIGTERM to its main process) | The first run didn't notice: the check that looks for the tunnel's Chrome matched its own `awk` process, whose arguments held the profile path; fixed. Then the tunnel closed 5.1 seconds after Chrome quit, and the VM stopped (`AUTO_STOP=1`). Closing the window alone leaves Chrome running on macOS (expected, not tested), so it doesn't close the tunnel there. |
| The shortcut | `psc.sh shortcut` wrote the Desktop `.command` and the app. Opening the app started Terminal on the `.command`, which started the stopped VM and opened the proxy in 48 seconds; Chrome opened, and the workspace answered 303 through the proxy. `status` showed the tunnel and its Chrome; `stop` closed it. |
| `psc.sh remove --yes --remove-key` | Deleted the VM and the rule, removed the known hosts file, took the key off OS Login, and deleted the record of the key. |
| Renewing the OS Login key | With a throwaway key: added with `--ttl=10m`, then added again with `--ttl=1d`, its expiry stayed 10 minutes out; `ssh-keys update --ttl=2d` moved it. The script now renews a key that's already in the profile with `update`. Through `check`: added the key with no record of it, skipped the calls while the record was valid, and renewed the key once the record was deleted; the expiry moved forward. |
| After the claim review, with stand-ins for gcloud and `uname` | A VM reported as `STOPPING` (as right after an `AUTO_STOP` close) was waited for, then started once `TERMINATED`; before the fix, the tunnel waited for `RUNNING`, which never comes. The Linux `.desktop` entry, written from a folder whose name has a space, quotes both paths in `Exec`. |

## Windows: the fixes ported from the bash script

Tested on 2026-12-14 from Windows 11 against the same workspace and transit VPC, with a new test VM and firewall rule, removed afterwards with `psc.cmd remove -Yes -RemoveKey`.

| Step | Result |
|---|---|
| Renewing the OS Login key | With a throwaway key: added with a 10-minute TTL, then `-Force` with `1d` said `Renewing` and moved the expiry a day out; the next call used the record and made no gcloud call. Removed afterwards. |
| `OS_LOGIN_KEY_TTL` | `OS_LOGIN_KEY_TTL=` in the file stayed empty (no expiry); with the line left out, it was `1d`. |
| gcloud's error | `0-Find-Settings.ps1 <project that doesn't exist>` stopped with `Listing the PSC endpoints ... failed: The resource 'projects/...' was not found`. The first version also showed PowerShell's record of the error (`python.exe : ...`, `At ...gcloud.ps1:120 char:3`) and gcloud's warnings; fixed. The search through all 7 projects still found the endpoints as before. |
| `2-Test-Firewall.ps1` | Same verdicts as before: tcp:22 and tcp:3389 from IAP allowed by the test rule, tcp:443 to the endpoint by the implied egress rule. The VPC has no firewall policies, so the system-policy and network-context changes weren't exercised (see [Not tested](#not-tested)). |
| `6-Test-TrafficPath.ps1` | With three connections held open through the proxy to the workspace, the VM side counted 3 connections to the endpoint. |
| Reopening right after an `AUTO_STOP` close | The first close stopped the VM; reopening at once found it `STOPPING`, waited, started it once it was `TERMINATED`, and opened the proxy 117 seconds after launch, after two retries while sshd started. The workspace answered 303. Before this, `5-Start-Tunnel.ps1` waited for `RUNNING`, which a stopping VM never reaches (the bash fix, ported). |
| Closing the tunnel's Chrome when the tunnel closes | With a three-window Chrome on a fresh profile, `Close-TunnelChrome` closed every window in about 2 seconds and Chrome recorded a normal exit, so it won't offer to restore pages. The first version sent `taskkill` without `/F`, which reported success and left Chrome running, so the forced end after 10 seconds did the work; it now closes the windows one at a time. Then a tunnel with two Chrome windows (the second from running `psc.cmd start` again): `psc.cmd stop` closed the tunnel and both windows in 2.3 seconds, with no tunnel process left and the other Chrome windows on the computer left alone. Closing the tunnel's Chrome window still closed the tunnel, 6.9 seconds later. |
| New key | With no SSH key yet, `ssh-keygen` asks for a passphrase, as in the bash script. An automated run with no console waits there; the test created the key beforehand. |

## macOS: closing the tunnel's Chrome

Tested on 2026-12-14 on macOS, on its own: no VM, and a throwaway Chrome profile in place of the tunnel's.

| Step | Result |
|---|---|
| `close_tunnel_chrome`, as `psc-browser-tunnel.sh` defines it | Chrome was started with the profile the way `tunnel` starts it, then started again; one main process remained, so the second start handed over to the first. The function found its main process and sent SIGTERM; Chrome exited 0.7 seconds later with no process left on the profile, and recorded its exit as `SessionEnded`, not `Crashed`. The other Chrome instances on the computer kept running. |

## Roles for an existing VM, start and stop, and missing tools

Tested on 2026-12-15 on macOS, offline: simulated Google answers and stand-ins for gcloud and the checks, no cloud calls. The Windows scripts got the same changes but weren't run (see [Not tested](#not-tested)).

| Step | Result |
|---|---|
| `test-iam`, simulated answers | 14 cases, the 9 earlier ones and 5 new, all with the expected exit code and roles. With the README's teammate roles, the use steps passed with `AUTO_STOP` off, with `compute.instances.start` as a warning and `roles/compute.instanceAdmin` as the optional grant. With `AUTO_STOP=1`, start and stop failed, and the fix was `roles/compute.instanceAdmin` alone. With every permission, `AUTO_STOP=1` passed, and `--commands up` didn't ask for start or stop. The first run found that with no roles, the optional `roles/compute.instanceAdmin` for start also stood in for `roles/compute.viewer` for the host keys; the optional start permission is now fixed last, so the read-only role is chosen for the host keys. |
| `find-settings` with a missing tool | Without `ssh`, `ssh-keygen`, Chrome, or both `ssh` and Chrome, it wrote the settings, named what was missing, and exited 1; with every tool, it exited 0. |
| `setup` and `check-all`, with stand-ins | With the VM reported as running, setup's roles step and `check-all` ran `test-iam --commands test-firewall,check,tunnel,test-path`; with no VM, setup ran the full `test-iam`. `AUTO_STOP` from the settings file now reaches `test-iam`; before, the checks didn't receive it. |

## Live test of the 2026-12-15 fixes, macOS

Tested on 2026-12-15 from macOS against the same workspace and transit VPC, with a new VM (`AUTO_STOP=1`), network tag and firewall rule of their own, all removed afterwards with `./psc.sh remove --yes --remove-key`. The account has every permission the steps need, so missing permissions were seen only in the simulated cases above.

| Step | Result |
|---|---|
| `find-settings` and `./psc.sh setup` without `ssh` on the PATH | Both reported the OpenSSH client missing and exited 1; setup stopped after step 1. With a file that lacked the values, `find-settings --save` wrote them before exiting 1. |
| `test-iam` in `psc-browser-tunnel.sh`, against Google for the first time | With `AUTO_STOP=1`, all 27 checks passed, including `compute.instances.start` and `compute.instances.stop` for the tunnel. With `--commands test-firewall,check,tunnel,test-path`, only the permissions for those steps were checked; with `AUTO_STOP=0`, start was checked and stop wasn't. One run met Google's rate limit three times (`429`) and passed after waiting 5, 10, and 20 seconds. |
| `./psc.sh setup` with the VM already there | Said the VM exists and checked only the roles for using it, passed the firewall and workspace checks, and finished in about 19 seconds. |
| `./psc.sh check` | The firewall check, the roles for using the VM, and the workspace check all passed. |
| `./psc.sh stop` with the tunnel's Chrome open | The proxy opened 2.8 seconds after launch, and the workspace answered 303. `stop` closed the tunnel, and the tunnel's Chrome quit 1.9 seconds after `stop` started, recording its exit as `SessionEnded`. No IAP tunnel process was left, and the VM was `STOPPING`. |
| Reopening right after that close, then Ctrl-C | The tunnel waited while the VM was `STOPPING`, started it, and opened the proxy 91.5 seconds after launch, after three retries while the VM was still starting; the workspace answered 303. Ctrl-C, sent through a pseudo-terminal, closed the tunnel with exit 130 in 2.0 seconds; the tunnel's Chrome quit, and the VM was `STOPPING` again. |

## Windows: the README's Windows steps, 2026-12-15

The README rewritten as one guide for both platforms (commit c09e6e6) and the Windows changes of commit 8d05c66, which had been written on macOS, run on Windows 11 against the same workspace and transit VPC. A new test VM and firewall rule, removed afterwards; the shortcuts deleted.

| Step | Result |
|---|---|
| Static checks | Every script in `windows` parses, ASCII only |
| `3-Test-Iam.ps1` against Google, `AUTO_STOP=1` | 27 permissions, all OK, including `compute.instances.start` and `compute.instances.stop`, marked `(AUTO_STOP=1)`. `-Scripts 4,5,6` as one string, as `psc.cmd` passes it through `powershell.exe -File`, checked only those scripts. `-Scripts 9` first stopped with PowerShell's error record; it now prints one `FAIL` line and exits 1. |
| `3-Test-Iam.ps1` with simulated answers, five cases | No roles, `-Scripts 4,5,6`, `AUTO_STOP=0`: the fix is `roles/compute.osLogin` and `roles/iap.tunnelResourceAccessor`, then optional `roles/compute.viewer` and `roles/compute.instanceAdmin`, as in the README. The same with `AUTO_STOP=1`: start and stop fail, and the fix is `roles/compute.instanceAdmin` and the IAP role. `-Scripts 2,4,5,6` (what `setup` and `check` use): `roles/compute.viewer` moves into the required fix. Only start missing with `AUTO_STOP=0`: a warning and exit 0. Only stop missing with `AUTO_STOP=1`: exit 1. |
| A missing OpenSSH client | With `ssh` taken off `PATH`, `0-Find-Settings.ps1` still found the settings, then exited 1 with `Missing: the OpenSSH client`; `psc.cmd setup` stopped after step 1. It also printed `Next: .\windows\3-Test-Iam.ps1` just before saying what was missing; that line now shows only when nothing is. |
| `psc.cmd setup <project> -Project <project>`, every prompt at its default, no VM, no `AUTO_STOP` line | Found the settings, checked every role (no VM yet), created the rule and the VM, passed the firewall check, waited for the new VM's host keys and passed the workspace check, wrote `AUTO_STOP=0`, created both shortcuts and opened the tunnel: 84 seconds from launch to an open proxy. The workspace answered 303 through it. |
| `psc.cmd setup` again, VM running, tunnel open | Said the VM already exists and checked only the roles for using it; skipped the `AUTO_STOP` question, since the file had the line; opened another Chrome window on the open tunnel. 33 seconds, exit 0. |
| `psc.cmd check`, then with `AUTO_STOP=1` | Firewall, roles (`-Scripts 2,4,5,6`) and workspace passed; with `AUTO_STOP=1` the roles check also covered `compute.instances.stop`. |
| `psc.cmd status`, `path` | `status` showed the VM, the tunnel and its Chrome. `path` counted 3 connections from the VM to the endpoint while the tunnel's Chrome had the workspace open, and both SSH sessions from IAP's range. |
| `psc.cmd stop` | Closed the tunnel and its Chrome (11 processes); port 1080 free. |
| The Desktop shortcut, opened through the Windows shell | The proxy opened 4.0 seconds later, from the settings file the shortcut names; the workspace answered 303. `stop` closed it and its Chrome. |
| `psc.cmd` with no command, opened through the Windows shell from another folder | Opened the tunnel in 4.0 seconds; no `cmd` window was left after `stop`. |
| `psc.cmd remove -Yes -RemoveKey` | Deleted the VM, the rule and the known hosts file, and took the key off OS Login. The project's own two firewall rules remained. |

## Windows: creating the SSH key on the first run

The earlier Windows runs made the SSH key beforehand. A user's first run of `4-Test-Workspace.ps1` with no key typed the passphrase, then failed six times with `remote username contains invalid characters`. `ssh-keygen`'s output had joined the user name that `Initialize-OsLoginKey` returns, so `ssh` was given the key art and the name as its user. The key and the cached name were right, so a second run worked.

| Step | Result |
|---|---|
| The key step, old and new code, gcloud stood in for, no passphrase | Old: 18 lines came back and the `ssh` target began with `Generating public/private ed25519 key pair.` New: one string, `<user>@127.0.0.1`. The key path had a space. |
| The new code in a real console | `ssh-keygen` asked for the passphrase as before (stopped there). |
| The user's own run after the fix, from no key | Passed. Closing the tunnel's Chrome closed the tunnel (normal exit, port free) and, with `AUTO_STOP=1`, stopped the VM: the stop took 47 seconds. The firewall rule and the OS Login key stayed, as documented. |
| `psc.cmd remove -Yes`, then the README's removal steps | Deleted the VM and the rule; the key stayed in OS Login until `remove -Yes -RemoveKey`. The README's Windows commands then removed the settings and `.bak`, the key files, `~\.psc-browser-tunnel` and the logs in `$env:TEMP`; stand-in shortcuts were removed too, and a second run on nothing printed nothing. The macOS commands, run in a stand-in home folder, removed the same and kept another key. The README's checks printed no names or keys. |

## Setup with settings entered by hand

`setup` now passes `-UseFile` (`--use-file`) to the settings step: a file with every required setting is shown and used after one question, and offered again when a search fails. Windows ran on Windows 11; the bash version's Python ran on Windows 11 through Git Bash, with a stand-in that let it start `gcloud.cmd` and treated stdin as a terminal for the answers.

| Case | Windows | bash (`psc_tunnel_checks.py`) |
|---|---|---|
| Complete file, Enter | Used the file; no search; exit 0 | The same |
| Complete file, `n` | Searched all 7 projects and offered the values found, marking what changed | The same |
| Complete file, a project that doesn't exist | The search failed, then offered the file; Enter went on (exit 0), `n` stopped (exit 1) | The same |
| File with `SUBNET=CHANGE-ME`, or no `-UseFile` (`settings`) | The failed search stopped setup, as before (exit 1) | The same |
| Complete file, OpenSSH client missing | Used the file, then `Missing: the OpenSSH client`, exit 1, no `Next:` line | The same; `Next:` used to print here too, and now doesn't |
| `psc.cmd setup` from a file typed by hand: the five required settings and test names, no `NETWORK_PROJECT`, `ZONE` or `AUTO_STOP` | Used the file, checked every role, created the rule and VM, passed the firewall and workspace checks, wrote `AUTO_STOP=0`, made both shortcuts and opened the tunnel: 77 seconds from launch to an open proxy; the workspace answered 303 through it. `stop` closed it and its Chrome; `remove -Yes -RemoveKey` deleted the VM, rule and key | Not run live |

## Windows: speed

Each gcloud call spends about a second starting, and most steps made several in a row. Reads that don't depend on each other now run side by side (`Start-GcloudRead`, `Receive-GcloudRead`), and the settings search lists up to 8 projects at a time. Eight reads took 5.8 seconds one by one and 1.4 seconds side by side. Times are from Windows 11 against a running test VM, old and new scripts taking turns.

| Step | Before | After |
|---|---|---|
| `1-New-JumpVm.ps1` with the VM and rule already there | 5.1 seconds | 1.8 |
| `2-Test-Firewall.ps1` | 5.5 to 5.6 | 2.1 to 2.2 |
| `3-Test-Iam.ps1` (all scripts) | 4.9 | 3.5 |
| `4-Test-Workspace.ps1`, which now starts the IAP tunnel while it reads the key and host keys | 3.9 to 5.2 | 2.9 to 3.1 |
| `psc.cmd check` | 15.4 to 16.5 | 10.4 to 11.4 |
| `0-Find-Settings.ps1`, searching all 7 projects | 16.1 to 16.8 | 9.5 to 10.3 |
| `0-Find-Settings.ps1 <project>` (its reads depend on each other) | 6.6 | 6.4 |

The tunnel:

| Check | Before | After |
|---|---|---|
| Launch to an open proxy, VM running | 3.4 to 5.0 seconds | 2.4 to 2.6 |
| Closing the tunnel's Chrome to the tunnel closing | 3.8 to 4.3 seconds (up to about 9) | 1.9 to 2.0 |
| The tunnel script's CPU time over 30 idle seconds | 78 to 109 ms, with a process-list (WMI) query every 3 seconds | 47 to 63 ms; Chrome's main process is watched through its handle every second, and the process list is read again only when that process ends |
| sshd's log, per IAP tunnel | Two connections closed before the key exchange: gcloud's own check, and the script's test connection to gcloud's port | One, gcloud's own. The script now reads the listening sockets instead of connecting |
| `Local port [n] is not available` | Once in three baseline `check` runs (a port Windows handed out was taken before gcloud bound it) | Ports come from 20000-39999, outside the range Windows uses for outgoing connections; a taken port is retried at once |

What the tests found and what was fixed before the commit:

- The first version left an early IAP tunnel running after each `4-Test-Workspace.ps1` run. PowerShell variable names ignore case, so the loop's `$tunnel = $null` in `Invoke-VmScript` cleared its `-Tunnel` parameter. Two `gcloud` processes from those runs were stopped by hand. Since the fix, the step uses its one tunnel, and a copy made to fail while reading the host keys left no `gcloud` process. That cleanup now sits in `finally`, so Ctrl-C at the key's passphrase prompt stops the tunnel too.
- `2-Test-Firewall.ps1` named either of two rules that allow port 22 at the same priority, depending on the order gcloud returned them. Ties now go by rule name, on Windows and in `psc_tunnel_checks.py`. The verdict was the same either way.

With a VM that had just been created, the early tunnel failed while sshd started, and the step retried every 15 seconds as before (49 seconds, three tunnels). The output of every step matched the old scripts' output, apart from those two fixes and the search's progress line. `psc.cmd setup` from nothing passed every step and opened the tunnel; `check`, `status` and `stop` passed with it open; `remove -Yes -RemoveKey` deleted the VM, rule and key, leaving no tunnel process.

## macOS and Linux scripts: speed

The same changes as on Windows, in `psc-browser-tunnel.sh` and `psc_tunnel_checks.py`:
- Reads that don't depend on each other run side by side in `up`, `down`, `test-firewall`, `test-iam` and the settings search (8 projects at a time).
- The Python checks read the gcloud account from its configuration files, as the bash script already did.
- `check` and `test-path` start the IAP tunnel while they read the key and host keys.
- Tunnel ports come from 20000-39999, and a taken port is retried at once.
- `wait_iap` waits for gcloud's `Listening on port` line instead of connecting. gcloud runs with `PYTHONUNBUFFERED=1`, without which the line stays in its buffer. A listening-socket check (`lsof`, or `ss`) runs every 2 seconds in case the wording changes.
- The tunnel checks Chrome's main process by its ID every second.

No Mac was available, so the scripts ran in Git Bash on Windows 11. A stand-in let Python start `gcloud.cmd` and report Chrome as installed. Process start makes everything slower there than on a Mac, so the times compare the two versions, not what a Mac takes. Old and new took turns, two rounds each, against a test VM:

| Command | Before | After |
|---|---|---|
| `up` with the VM and rule already there | 12.0 to 12.5 seconds | 8.8 to 8.9 |
| `test-firewall` | 7.5 | 3.7 to 3.9 |
| `test-iam` | 6.3 to 6.4 | 4.7 to 4.8 |
| `check` | 7.5 to 7.9 | 6.2 to 6.4 |
| `check-all` | 21.6 | 14.8 to 14.9 |
| `find-settings`, searching all 7 projects | 18.4 to 18.5 | 11.0 to 11.2 |
| Ending the tunnel's Chrome to the tunnel closing (a stand-in Chrome; a `ps` stand-in read `/proc`) | 4.1 to 4.2 | 1.9 |
| sshd's log for three `check` runs and one reader: connections closed before the key exchange | 7 (two per tunnel) | 4 (gcloud's own check only) |

Notes:
- **`up` in Git Bash:** both versions enabled the three APIs again on every run. gcloud's output in Git Bash ends its lines in `\r`, so the names never matched; macOS and Linux output has no `\r`.
- **Opening the tunnel:** 8.1 seconds in Git Bash with both versions, most of it in starting processes. `wait_iap` saw gcloud's line on its first look.
- **Output:** each command printed the same as before, apart from the search's progress line and the IAP tunnel's line in `check`, which now comes before the key.
- **`test-path`:** the VM half passed. The local half needs `lsof` and stopped the same way in both versions.
- **Forced failure:** a copy of the script made to fail after the early tunnel started left no `gcloud` process; the exit trap stops it.
- **Creating and removing:** `down --yes`, `up` (creating the rule and VM), `check` on the new VM (one 4003 retry, then 303), `test-firewall` and `down --yes --remove-key` passed. They left no VM, rule, OS Login key or temporary files.
- **`down` with a stand-in gcloud and `DRY_RUN=1`:** two projects, where the tag list in one fails, another VM carries the tag, or neither. It kept the rule, named the other VMs, and deleted the rule, respectively. The background-read helpers also passed a unit test under `set -euo pipefail`.

## macOS: the speed changes and the settings file, live

Tested on 2026-12-16 from macOS (bash 3.2) at commit 03e1937, with the `wait_iap` fix below, against the same workspace and transit VPC, with a new VM (`AUTO_STOP=1`), network tag and firewall rule, all removed afterwards with `./psc.sh remove --yes --remove-key`. For the timings, the version before the speed changes (bbefa11) and the current one took turns against the same VM.

| Step | Result |
|---|---|
| `./psc.sh setup`, from a file holding only the gcloud account and the VM's name, tag, rule name and labels | Searched all 7 projects, found the one inbound endpoint, and read its subnet and the workspace in about 5 seconds. Enter took the file's account (also gcloud's active one) and the endpoint's project. It wrote the settings and checked every role in about 3 seconds, created the rule and the VM in about 23, and ran the checks in about 32, most of it waiting for the new VM's host keys. Then it wrote `AUTO_STOP=1` and created the Desktop `.command` and the app: 67.5 seconds end to end. The API step found all three APIs on and enabled none, so the `\r` problem seen in Git Bash doesn't occur on macOS. |
| `./psc.sh setup` again, the file now complete | Showed the settings, used them at Enter (`Use these settings?`), checked only the roles for using the VM, and passed the checks: 9.1 seconds. |
| `./psc.sh check`, three rounds each | 10.8 to 12.4 seconds before, 6.2 to 7.1 after; every run passed. |
| Opening the tunnel with the VM running, three rounds each (`--keep-vm`) | 2.4 to 2.8 seconds to an open proxy with both versions; the workspace answered 303. |
| Quitting the tunnel's Chrome (SIGTERM to its main process) to the tunnel closing | 4.9 to 5.3 seconds before, 2.2 to 2.3 after. |
| `status`, `path`, a dropped connection, and `stop` | `status` showed the VM running, and the tunnel and its Chrome open. `path` passed: no private path of this computer's own, the tunnel's Chrome connected only to the proxy and public addresses, both SSH sessions from IAP's range, and one connection from the VM to the endpoint. After its `ssh` was ended, the tunnel said `Reconnected` 2.9 seconds later, and the workspace answered 303. `stop` closed it: the tunnel's Chrome quit 1.4 seconds later (`SessionEnded`), no IAP tunnel, `ssh` or tunnel process was left, and the VM was `STOPPING`. |
| Reopening at once, then Ctrl-C | The tunnel waited while the VM was `STOPPING`, started it, and opened the proxy 77 seconds after launch, after one retry. Ctrl-C through a pseudo-terminal closed it with exit 130 in 2.2 seconds; the tunnel's Chrome quit, and the VM was `STOPPING`. |
| Opening from a stopped VM (`TERMINATED`) | 52.1 seconds to an open proxy, after two retries while IAP couldn't reach the VM's port 22 yet (4003); the workspace answered 303. |
| `remove --yes --remove-key`, then the README's checks | Deleted the VM, the rule, the host keys and the OS Login key. The README's three check commands, with this run's names, printed nothing but the filter warning it describes, so the OS Login profile no longer had the key. |
| The README's macOS cleanup commands | Copied from the README and run with `HOME` and `TMPDIR` set to a stand-in folder that held every file they should delete and some they shouldn't. They deleted the settings and the `.bak`, the key, `~/.psc-browser-tunnel`, the logs, and both shortcuts, and left the other files. |
| `wait_iap` | With the current version, gcloud wrote `Listening on port [n].` to the log of each tunnel that opened; bbefa11 doesn't set `PYTHONUNBUFFERED`, and its logs don't have the line. A log left from an earlier tunnel on the same port can hold that line, and the shell's redirect empties the file only inside the background job that starts gcloud, so `wait_iap` could read the old line first. `start_iap_nowait` now empties the log before it starts gcloud. This was found by reading the code; it wasn't seen to fail. The log folder held about 50 logs from earlier runs. |
| Offline | The 14 simulated `test-iam` cases and the 5 missing-tool cases passed once the test scripts replaced `_gcloud_read` and set the account, which is now read from gcloud's files. |

## `up` and IAP rules already on the network

Tested on 2026-12-16 from Windows 11 against the same workspace and transit VPC. `up` now reads the network's effective firewalls before it creates its rule, and creates none when tcp:22 from IAP's range already reaches VMs with its tag. The transit VPC has a rule of its own that allows tcp:22 from IAP's range to all instances. The test used its own VM name, network tag and rule name, so nothing of the lab's was touched; the VM was removed afterwards.

| Step | Result |
|---|---|
| `1-New-JumpVm.ps1`, then `up` in Git Bash, both with `DRY_RUN=1` | Both: "Not needed: IAP can already reach tcp:22 on VMs tagged psc-test-tag (VPC rule ...)", a warning that tcp:3389 isn't allowed, and no firewall rule command |
| `1-New-JumpVm.ps1` | Created the VM and no firewall rule. `2-Test-Firewall.ps1` passed, with tcp:22 allowed by the VPC's own rule, and `4-Test-Workspace.ps1` resolved the workspace names to the endpoint and got HTTPS 303 through it |
| Both versions with a stand-in for the effective-firewalls read | When the read failed: a warning, then the rule created as before. When the only IAP rule targeted another tag: the rule created. When a hierarchical policy denied tcp:22 from IAP: the rule created, with a warning naming the policy |
| The same verdicts from the PowerShell and Python code on nine made-up rule sets | Skip for a rule to all instances, one from `0.0.0.0/0` on all TCP ports, and one for the tag; create for a rule to another tag, a disabled rule, a rule covering only part of IAP's range, a hierarchical deny, a higher-priority VPC deny, and no data |
| `3-Test-Iam.ps1` and `test-iam --commands up` | Both checked `compute.networks.getEffectiveFirewalls` on the network project for `up` (optional; in `roles/compute.securityAdmin`, which `up` already needs) and passed |
| `7-Remove-JumpVm.ps1 -Yes -RemoveKey` | Deleted the VM; found no rule of its own to delete, and left the VPC's rules as they were |

## `test-iam` when the rule isn't needed, and the egress check in `up`

Tested on 2026-12-16 from Windows 11 against the same workspace and transit VPC, with the test VM name, tag and rule name of the section above. Nothing was created: `up` ran with `DRY_RUN=1`.

| Step | Result |
|---|---|
| `3-Test-Iam.ps1 -Scripts 1,7` and `test-iam --commands up,down`, no rule of the tool's, the VPC's own rule letting IAP in | Both: "Not needed for up, down: compute.firewalls.create, compute.firewalls.delete, compute.networks.updatePolicy", naming the VPC's rule, and those three not checked |
| The same with `FW_RULE` set to a rule that exists | Both: create and `updatePolicy` not needed for `up`; `down` still checked for delete and `updatePolicy` |
| Only the commands for using the VM, and every script on Windows | No "Not needed" line for `check`; every script passed |
| The Python `test-iam` with a stand-in answer leaving out the three rule permissions | With the VPC's rule in place: passed, no grant. With the IAP verdict forced to deny: three FAILs and the fix `roles/compute.securityAdmin` on the network project, as before |
| `up` with `DRY_RUN=1` on both platforms | The endpoint table as before, then "tcp:443 from the VM to (endpoint IP): allowed by implied egress allow" |
| The same with a stand-in effective-firewalls read | With an egress deny-all rule: a warning naming it. When the read failed: the table only. An endpoint on another network got no verdict; no endpoints gave the old warning |

## macOS: `up` and `test-iam` with an IAP rule already on the network

Tested on 2026-12-16 from macOS (bash 3.2) at commit 1304ee6 (a7f1eab with the `wait_iap` fix of the section above), against the same workspace and transit VPC, with a new VM name, network tag, and rule name. Afterwards the project had no VM and the VPC had the same two rules as before.

| Step | Result |
|---|---|
| `up` with `DRY_RUN=1`, then `up` | Both: "Not needed: IAP can already reach tcp:22 on VMs tagged psc-test-up-1216 (VPC rule transit-allow-iap-ssh)", the tcp:3389 warning, the endpoint table, and "tcp:443 from the VM to (endpoint IP): allowed by implied egress allow". `up` created the VM and no firewall rule. |
| `test-firewall`, `check`, and `tunnel --no-browser --keep-vm` on the new VM | `test-firewall` passed, with tcp:22 allowed by the VPC's rule. `check` resolved the workspace, `dp-`, and `psc-auth` names to the endpoint and got HTTPS 303. Through the tunnel's proxy the workspace answered 303, and `stop` closed the tunnel. |
| `down --yes --remove-key` | Deleted the VM, found no rule named `FW_RULE` to delete, and removed the host keys and the OS Login key. |
| `test-iam --commands up,down`, then with `FW_RULE` set to the VPC's rule | The first: "Not needed for up, down" with the three permissions, naming the VPC's rule. The second: create and `updatePolicy` not needed for `up`; `down` was still checked for delete and `updatePolicy`. Both passed. |
| `test-iam` for the commands for using the VM, then for every command | No "Not needed" line for the first; the second had it for `up` and `down`. Both passed. |
| `up` with `DRY_RUN=1` and a stand-in gcloud for three reads, 11 cases | When the effective-firewalls read failed or printed nothing: the warning "Couldn't read the rules already on transit-vpc", the create command printed, and the endpoint table without a tcp:443 verdict. When the only IAP rule targeted another tag: the create command printed. When a hierarchical policy, or a network policy evaluated before the VPC rules, denied tcp:22 from IAP: a warning naming it, then the create command; evaluated after them, the same network policy left the rule not needed. An egress deny-all rule: the tcp:443 warning naming it. An endpoint on another network: listed, with no verdict. No endpoints, or a failed list: the old warning. With real reads and `FW_RULE` set to the VPC's rule: "Already exists; left as it is". |
| `iap-allowed` and `up-endpoints` on 27 made-up cases | No rule needed for a rule to all instances, one from `0.0.0.0/0` on all TCP ports, one for the tag, one for all protocols, a port range, a hierarchical allow, a hierarchical `goto_next` before a VPC allow, and a network policy deny evaluated after a VPC allow. A rule needed for a rule to another tag, a disabled rule, part of IAP's range, only tcp:3389, a rule for service accounts (the jump VM has none), a hierarchical or higher-priority VPC deny, a network policy deny evaluated first, a hierarchical rule on FQDNs (`unknown`), no rules, and no data; the partial range, the denies, and the FQDN rule each with a warning. All 8 endpoint cases passed: 5 tcp:443 verdicts, the table alone when the firewalls weren't read, and the old warning for no endpoints or a failed list. |
| Simulated `test-iam`, 10 cases | The three permissions were left out only for the commands that don't need them. They were still checked when a policy denied IAP, when the effective firewalls couldn't be read, and when `NETWORK` wasn't set, and for `down` when the rule exists. The commands for using the VM made none of the three extra reads. The 14 earlier simulated cases and the 5 missing-tool cases still passed. |

## Opening another workspace while the tunnel's Chrome is open

Tested on 2026-12-16 from macOS (bash 3.2) at commit 756a686 with this change (the first row ran before it), through a new VM in us-east4 and an inbound endpoint in us-east4, against two serverless workspaces in us-east4: one with private access settings that turn public access off, and one with a context-based ingress policy that denies public access and allows the endpoint. The VM was created by hand, without guest attributes for its host keys.

| Step | Result |
|---|---|
| Before the change: `tunnel` with the second workspace's settings while the first workspace's tunnel Chrome was open | Chrome reused the open window, whose proxy settings send only the first workspace's names and `*.psc-auth.gcp.databricks.com` through the tunnel, so requests to the second workspace's URL went straight to the internet and the ingress policy refused the sign-in with 403 "Request does not meet the requirements of the workspace's ingress network policy". |
| `tunnel` with the first workspace's settings while the second workspace's Chrome was open | "The tunnel's Chrome is open with other proxy settings (another workspace, mode, or port); closing it so the new ones apply". The new Chrome's proxy settings named the first workspace. |
| `tunnel` again with the same settings | No warning; the open Chrome was kept. |
| `tunnel` with the second workspace's settings | The same warning; the new Chrome's proxy settings named the second workspace. |
| `tunnel` with no tunnel Chrome open (the tunnel itself open) | No warning; Chrome started with the second workspace's proxy settings. An earlier version of this change exited here under `set -e`, before starting Chrome. |
| A tunnel opened by `tunnel` in another terminal, then `tunnel` with the first workspace's settings | The warning, a new Chrome for the first workspace, and the other terminal's tunnel stayed open. |
| The same tunnel, with the restart marker written by hand and the tunnel's Chrome closed for 8 seconds | The tunnel stayed open; the next `tunnel` started Chrome with no warning, and the open tunnel removed the marker once it saw Chrome again. |
| Quitting the tunnel's Chrome with no marker | "The tunnel's Chrome was closed" and "Tunnel closed" after about 2 seconds, as before this change. |
| The flag match on three made-up `ps` lines in `MODE=all` | `--proxy-server=socks5://127.0.0.1:1080` didn't match a Chrome started on port 10800, and matched one on port 1080, both mid-line and at the end of the line. |
| Sign-in through the tunnel to each workspace | Both workspaces loaded. The same sign-in from the internet was refused with 403 on both. |
| The VM without host keys in its guest attributes | The first run warned "The VM publishes no host keys" and kept the key ssh saw; later runs used it ("Host keys from an earlier run"). |

## Not tested

- `psc-browser-tunnel.sh` on Linux. Its Linux-only parts are the `ss` fallback when `lsof` is missing and `ip route` in `test-path`; Chrome starts as `google-chrome` or `chromium`
- `test-iam` with an account that lacks permissions (simulated answers only; the live run's account had them all), and `down` keeping the firewall rule while another VM carries its tag (a stand-in for gcloud only)
- `find-settings` in a project with both a back-end pair and an inbound endpoint, and with more than 40 projects
- `rdp`
- Hierarchical, network, and system firewall policies in a real VPC (made-up rule sets only)
- `up` creating its rule on a real network since it reads the network's firewalls (the transit VPC's own rule lets IAP in, so that path ran only with `DRY_RUN=1` and a stand-in: the create command was printed, not run)
- Ctrl-C in the Windows tunnel's window, and a real mouse double-click of `psc.cmd` and the shortcut (they were opened through the Windows shell, as a double-click opens them, from a script)
- A real sleep or network change (a dropped connection was simulated by ending `ssh`)
- `./psc.sh setup` with a hand-typed file that holds only the five required settings, and offering the file after a search fails, on macOS or Linux (a complete file written by an earlier `setup` was used at `Use these settings?` on macOS)
- Double-clicking the Desktop `.command` itself (the app opened it), `--pause-on-error`, and the Linux `.desktop` shortcut
- On macOS: Cmd-Q and closing the window (the tests sent SIGTERM), and closing the Terminal window during a tunnel
- On Linux: everything, including Chrome exiting with its last window, the `ps` output, and launching the `.desktop` entry
- A second account that uses the VM with only the roles in the README's [Teammates who use the same VM](README.md#teammates-who-use-the-same-vm), and two people sharing a VM with `AUTO_STOP=1`
- Windows 10 (the Windows tests ran on Windows 11)
- The Windows scripts with an account that really lacks some permissions; the IAM check's fix was tested with simulated answers only, and its grant commands weren't run
- RDP, and Windows Server or RHEL jump VMs
- A Shared VPC host project, CMEK boot disks, and an Assured Workloads folder
- An endpoint in a different region from the workspace
- The Windows check for a tunnel Chrome that's open with other proxy settings, and its restart marker (tested on macOS only)
- Switching `MODE` or `SOCKS_PORT` while the tunnel's Chrome is open (only a change of workspace, in split mode, was tested), and the open tunnel's port taking the place of a changed `SOCKS_PORT`
- On Windows: a VM without host keys in its guest attributes, and a workspace with a context-based ingress policy that denies public access and allows the endpoint (both ran on macOS only)
- `MODE=all` with Cloud NAT, and sign-in with an identity provider other than the test account's

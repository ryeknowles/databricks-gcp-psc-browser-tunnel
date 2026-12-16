#!/usr/bin/env python3
"""Checks for psc-browser-tunnel.sh: settings discovery, the firewall evaluation, the IAM
permission check, and the local half of the traffic-path check.

psc-browser-tunnel.sh runs this with the Python that gcloud uses, after reading the
settings; they arrive as environment variables. Standard library only. The logic follows
the Windows scripts (windows/0-Find-Settings.ps1, 2-Test-Firewall.ps1 with
PscTunnel.Firewall.ps1, 3-Test-Iam.ps1, and the local part of 6-Test-TrafficPath.ps1), with
these additions: regional system firewall policies, rules that match on network context,
regional-plproxy endpoints kept out of the inbound ones, and gcloud's own error when a
list fails (for example inside a VPC Service Controls perimeter).

  psc_tunnel_checks.py find-settings [NETWORK_PROJECT] [--project VM_PROJECT] [--save] [--auto] [--use-file]
  psc_tunnel_checks.py test-firewall
  psc_tunnel_checks.py iap-allowed EFFECTIVE_JSON_FILE [ENFORCEMENT_ORDER]
  psc_tunnel_checks.py up-endpoints ENDPOINTS_JSON_FILE [EFFECTIVE_JSON_FILE [ENFORCEMENT_ORDER]]
  psc_tunnel_checks.py test-iam [--commands up,check,...] [--member user:...] [--terraform]
  psc_tunnel_checks.py test-path-local
  psc_tunnel_checks.py free-port
  psc_tunnel_checks.py oslogin-user          (reads describe-profile JSON on stdin)
  psc_tunnel_checks.py write-settings KEY=value ...
  psc_tunnel_checks.py ttl-seconds 1d
"""

import concurrent.futures
import datetime
import ipaddress
import json
import os
import random
import re
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request

IAP_RANGE = '35.235.240.0/20'
S = os.environ
COLOR = sys.stdout.isatty() and not S.get('NO_COLOR')


def _c(code, text):
    return f'\033[{code}m{text}\033[0m' if COLOR else text


def step(t): print(_c('36', f'==> {t}'), flush=True)
def ok(t): print(_c('32', f'  OK    {t}'), flush=True)
def bad(t): print(_c('31', f'  FAIL  {t}'), flush=True)
def warn(t): print(_c('33', f'  WARN  {t}'), flush=True)
def gray(t): print(_c('90', t), flush=True)


def die(msg):
    print(f'error: {msg}', file=sys.stderr)
    sys.exit(1)


LAST_ERROR = ['']


def _gcloud_read(args):
    """(stdout, '') or (None, gcloud's error)."""
    r = subprocess.run(['gcloud', *args], capture_output=True, text=True)
    # List commands exit 0 with "Some requests did not succeed" when, for example, a VPC
    # Service Controls perimeter refuses them; that counts as a failure here.
    if r.returncode == 0 and 'Some requests did not succeed' not in r.stderr:
        return r.stdout, ''
    lines = [l.strip() for l in r.stderr.splitlines() if l.strip() and not l.startswith('WARNING: Some requests')]
    return None, ' '.join(lines)[:400]


def gcloud(*args):
    """gcloud for reads: stdout, or None when gcloud fails (its error is in LAST_ERROR[0])."""
    out, err = _gcloud_read(args)
    if out is None:
        LAST_ERROR[0] = err
    return out


def gcloud_parallel(*calls):
    """gcloud reads that don't depend on each other, side by side: each gcloud call spends
    about a second starting. One argument tuple per read; returns [(stdout or None, error)]
    in the same order."""
    with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
        return list(pool.map(_gcloud_read, calls))


def as_json(out):
    return json.loads(out) if out and out.strip() else None


def gcloud_error_hint():
    e = LAST_ERROR[0]
    if 'vpcServiceControlsUniqueIdentifier' in e or 'prohibited by organization' in e:
        return (f'{e} (a VPC Service Controls perimeter blocks this call from here; see Troubleshooting in the README)')
    return e


def gcloud_json(*args):
    out = gcloud(*args, '--format=json')
    if out is None or not out.strip():
        return None
    return json.loads(out)


def base(url):
    return (url or '').rsplit('/', 1)[-1]


def need(*names):
    missing = [n for n in names if not S.get(n) or 'CHANGE-ME' in S.get(n, '')]
    if missing:
        cfg = S.get('CONFIG', 'psc-browser-tunnel.env')
        bad(f"Missing from {cfg}: {', '.join(missing)}" if os.path.exists(cfg) else f'No settings file at {cfg}')
        gray(f"  {S.get('SELF', './psc-browser-tunnel.sh')} find-settings finds the settings and writes the file.")
        sys.exit(1)


def active_account():
    """The account gcloud will use, read from its configuration files as
    psc-browser-tunnel.sh does; asking gcloud takes about a second, so it's the fallback."""
    if S.get('CLOUDSDK_CORE_ACCOUNT'):
        return S['CLOUDSDK_CORE_ACCOUNT']
    d = S.get('CLOUDSDK_CONFIG') or os.path.join(os.path.expanduser('~'), '.config', 'gcloud')
    name = S.get('CLOUDSDK_ACTIVE_CONFIG_NAME')
    if not name:
        try:
            with open(os.path.join(d, 'active_config')) as f:
                name = f.read().strip()
        except OSError:
            name = ''
    section = ''
    try:
        with open(os.path.join(d, 'configurations', f'config_{name or "default"}')) as f:
            for line in f:
                line = line.strip()
                if line.startswith('['):
                    section = line.strip('[] ')
                elif section == 'core' and re.match(r'account\s*=', line):
                    acct = line.split('=', 1)[1].strip()
                    if acct:
                        return acct
    except OSError:
        pass
    return (gcloud('config', 'get-value', 'account') or '').strip()


def show_account():
    acct = active_account()
    if not acct:
        die('no active gcloud account; run: gcloud auth login')
    step(f'gcloud account: {acct}')
    return acct


# --------------------------------------------------------------------------- step 0

def in_cidr(ip, cidr):
    try:
        return ipaddress.ip_address(ip) in ipaddress.ip_network(cidr, strict=False)
    except ValueError:
        return False


def write_settings(values, header=''):
    """Sets KEY=value lines in the settings file. Other lines, comments and line endings stay;
    a commented-out "# KEY=" line is used for a key that isn't set; the old file is kept as .bak.
    A new file gets the template's optional settings, commented out (as Write-SettingsFile)."""
    import shutil
    target = S.get('CONFIG') or 'psc-browser-tunnel.env'
    if os.path.exists(target):
        raw = open(target, newline='').read()
        nl = '\r\n' if '\r\n' in raw else '\n'
        shutil.copyfile(target, f'{target}.bak')
        lines = raw.splitlines()
        for k, v in values.items():
            at = next((i for i, l in enumerate(lines) if re.match(rf'^\s*{k}=', l)), -1)
            if at < 0:
                at = next((i for i, l in enumerate(lines) if re.match(rf'^\s*#\s*{k}=', l)), -1)
            m = re.search(r'\S(\s+#.*)$', lines[at]) if at >= 0 else None
            comment = m.group(1) if m else ''
            if at >= 0:
                lines[at] = f'{k}={v}{comment}'
            else:
                lines.append(f'{k}={v}')
        with open(target, 'w', newline='') as f:
            f.write(nl.join(lines) + nl)
        ok(f'Updated {target} (the old file is {target}.bak)')
    else:
        lines = ([header] if header else []) + [f'{k}={v}' for k, v in values.items()]
        example = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'psc-browser-tunnel.env.example')
        if os.path.exists(example):
            tmpl = open(example).read().splitlines()
            if '# Optional' in tmpl:
                keys = '|'.join(values)
                lines += [''] + [l for l in tmpl[tmpl.index('# Optional'):] if not re.match(rf'^#\s*({keys})=', l)]
        with open(target, 'w') as f:
            f.write('\n'.join(lines) + '\n')
        ok(f'Wrote {target}')


def write_settings_cmd(argv):
    values = {}
    for a in argv:
        k, _, v = a.partition('=')
        if not re.match(r'^[A-Z_][A-Z0-9_]*$', k):
            die(f'not KEY=value: {a}')
        values[k] = v
    write_settings(values)


def ttl_seconds(argv):
    """gcloud durations such as 1d, 12h, 1h30m, in seconds; empty when it can't tell."""
    t = (argv[0] if argv else '').lower()
    parts = re.findall(r'(\d+)([dhms])', t)
    if not parts or re.sub(r'(\d+)([dhms])', '', t).strip():
        print('')
        return
    print(sum(int(n) * {'d': 86400, 'h': 3600, 'm': 60, 's': 1}[u] for n, u in parts))


MISSING_TOOLS = []


def find_settings(argv):
    """Step 0: see _find_settings. A missing OpenSSH client or Chrome doesn't stop the search,
    so the settings still get written, but the run then fails, and setup stops there."""
    try:
        _find_settings(argv)
    except SystemExit as e:
        if e.code not in (0, None):
            raise
    if MISSING_TOOLS:
        them = 'them' if len(MISSING_TOOLS) > 1 else 'it'
        bad(f"Missing: {' and '.join(MISSING_TOOLS)}. The tunnel needs {them}; install {them} as described above, then run this again.")
        sys.exit(1)


def _find_settings(argv):
    """Step 0, as windows/0-Find-Settings.ps1: check this computer, pick the gcloud account,
    find the inbound endpoint (searching your projects when none is named), the subnet and
    the workspace, ask when there's a choice, and write or update the settings file."""
    save = auto = use_file = False
    net_project = project = None
    it = iter(argv)
    for a in it:
        if a == '--save':
            save = True
        elif a == '--auto':
            auto = True
        elif a == '--use-file':
            use_file = True
        elif a == '--project':
            project = next(it, None)
        elif a.startswith('--project='):
            project = a.split('=', 1)[1]
        elif a.startswith('-'):
            die(f'unknown option {a}; usage: find-settings [NETWORK_PROJECT] [--project VM_PROJECT] [--save] [--auto] [--use-file]')
        elif not net_project:
            net_project = a
        else:
            die('usage: find-settings [NETWORK_PROJECT] [--project VM_PROJECT] [--save] [--auto]')
    interactive = not auto and sys.stdin.isatty()

    def choose(prompt, items, label, default=0):
        items = [i for i in items if i is not None]
        if not items:
            return None
        if len(items) == 1 or not interactive:
            return items[default]
        for n, item in enumerate(items, 1):
            print(f'  [{n}] {label(item)}')
        while True:
            a = input(f'{prompt} (Enter for {default + 1}): ').strip()
            if not a:
                return items[default]
            if a.isdigit() and 1 <= int(a) <= len(items):
                return items[int(a) - 1]
            warn(f'Type a number from 1 to {len(items)}')

    def ask(prompt, default):
        if not interactive:
            return default
        a = input(f'{prompt} (Enter for {default}): ').strip()
        return a or default

    def yes(prompt):
        if not interactive:
            return False
        a = input(f'{prompt} [Y/n] ').strip()
        return not a or a.lower().startswith('y')

    # --- This computer
    step('This computer')
    from shutil import which
    if not which('gcloud'):
        bad('gcloud not found. Install the Google Cloud CLI (https://cloud.google.com/sdk/docs/install), then open a new terminal.')
        sys.exit(1)
    ok('Google Cloud CLI')
    if which('ssh') and which('ssh-keygen'):
        ok('OpenSSH client')
    else:
        bad('OpenSSH client (ssh, ssh-keygen) not found; install it with your package manager')
        MISSING_TOOLS.append('the OpenSSH client')
    if sys.platform == 'darwin':
        has_chrome = any(os.path.isdir(os.path.join(d, 'Google Chrome.app'))
                         for d in ('/Applications', os.path.expanduser('~/Applications'))) or bool(
            subprocess.run(['mdfind', "kMDItemCFBundleIdentifier == 'com.google.Chrome'"],
                           capture_output=True, text=True).stdout.strip())
    else:
        has_chrome = bool(which('google-chrome') or which('chromium'))
    if has_chrome:
        ok('Google Chrome')
    else:
        bad('Google Chrome not found. Install it from https://www.google.com/chrome/')
        MISSING_TOOLS.append('Google Chrome')

    # --- A settings file that's already complete
    # Settings typed by hand, or found before, are used as they are when setup offers them
    # (--use-file), so a search that can't find them (an endpoint that looks like a back-end
    # one, a DNS zone in another project) doesn't stop setup.
    target = S.get('CONFIG') or 'psc-browser-tunnel.env'
    nxt = f"Next: {S.get('SELF', './psc-browser-tunnel.sh')} test-iam to check your roles, then {S.get('SELF', './psc-browser-tunnel.sh')} up"
    required = ('PROJECT', 'REGION', 'NETWORK', 'SUBNET', 'WORKSPACE_URL')
    file_complete = os.path.exists(target) and not [n for n in required if not S.get(n) or 'CHANGE-ME' in S.get(n, '')]
    offer_file = use_file and file_complete
    # Offered before the search only when no project was named; naming one asks for a search.
    offer_first = offer_file and not net_project and not project

    def next_step():
        """The next step, unless a missing tool comes first."""
        if not MISSING_TOOLS:
            step(nxt)

    def show_file():
        for k in ('PROJECT', 'NETWORK_PROJECT', 'REGION', 'ZONE', 'NETWORK', 'SUBNET', 'WORKSPACE_URL'):
            print(f"  {k:<17}{S.get(k, '')}")

    def use_the_file():
        ok('Using the settings in the file')
        next_step()
        sys.exit(0)

    def stop_search():
        """A search that fails ends here; with --use-file and a complete file, the file can be used instead."""
        if not offer_file:
            sys.exit(1)
        step(f'{target} already has every required setting')
        show_file()
        if interactive and not yes('Go on with these settings?'):
            sys.exit(1)
        use_the_file()

    # --- gcloud account
    step('gcloud account')
    accounts = [a for a in (gcloud('auth', 'list', '--format=value(account)') or '').split() if a]
    if not accounts and yes('No account is logged in to gcloud. Log in now (opens a browser)?'):
        subprocess.run(['gcloud', 'auth', 'login'])
        accounts = [a for a in (gcloud('auth', 'list', '--format=value(account)') or '').split() if a]
    if not accounts:
        bad('Log in first: gcloud auth login')
        sys.exit(1)
    active = S.get('GCLOUD_ACCOUNT') or active_account()
    active_at = accounts.index(active) if active in accounts else 0
    # With the file as it is, the account is the one the other steps use: GCLOUD_ACCOUNT, or gcloud's active one.
    account = accounts[active_at] if offer_first else \
        choose('Account to use', accounts, lambda a: f'{a} (active)' if a == active else a, active_at)
    os.environ['CLOUDSDK_CORE_ACCOUNT'] = account
    ok(account)

    if offer_first:
        step(f'Settings in {target}')
        show_file()
        if not interactive or yes('Use these settings? Answer n to search your projects again'):
            use_the_file()

    # --- Endpoints
    def endpoints(in_project, read=None):
        """Rows for the PSC endpoints to Databricks in a project, or None when the list failed.
        Databricks has two service attachments per region for a workspace: plproxy-... (the
        web app and REST API) and ngrok-... (the secure cluster connectivity relay). An inbound
        endpoint goes to plproxy alone. A back-end setup has an endpoint to each, in the
        workspace's VPC, so a plproxy endpoint on a network that also has an ngrok one is taken
        for the back-end REST API endpoint. regional-plproxy-... endpoints aren't for the browser.
        read: the (stdout, error) of that list, run earlier with gcloud_parallel."""
        out, err = read or _gcloud_read(('compute', 'forwarding-rules', 'list', '--project', in_project,
                                         '--filter=target~serviceAttachments', '--quiet', '--format=json'))
        if out is None:
            LAST_ERROR[0] = err
            return None
        eps = as_json(out) or []
        relay_nets = {e.get('network') for e in eps if base(e.get('target')).startswith('ngrok')}
        rows = []
        for e in eps:
            att = base(e.get('target'))
            if att.startswith('ngrok'):
                kind = 'back end (relay)'
            elif att.startswith('regional-plproxy'):
                kind = 'regional (not for the browser)'
            elif att.startswith('plproxy') and e.get('network') in relay_nets:
                kind = 'back end (REST API)'
            elif att.startswith('plproxy'):
                kind = 'inbound'
            else:
                kind = 'other'
            rows.append({'project': in_project, 'name': e['name'], 'region': base(e.get('region')),
                         'ip': e.get('IPAddress', ''), 'network': base(e.get('network')),
                         'status': e.get('pscConnectionStatus', ''), 'kind': kind})
        return rows

    def ep_label(e):
        return f"{e['project']}  {e['name']}  {e['region']}  {e['ip']}  {e['status']}"

    def accepted_first(rows):
        return sorted(rows, key=lambda r: (r['status'] != 'ACCEPTED', r['project'], r['name']))

    picked = None
    if not net_project:
        step('Searching your projects for inbound PSC endpoints to Databricks')
        projects = sorted(p for p in (gcloud('projects', 'list', '--format=value(projectId)') or '').split() if p)
        if not projects:
            bad(f"{account} can't list any projects. Run again with the project's ID: {S.get('SELF', 'psc-browser-tunnel.sh')} find-settings <project>")
            stop_search()
        if len(projects) > 40:
            if not interactive:
                bad(f"{len(projects)} projects; run again with the project's ID"); stop_search()
            f = input(f"You can see {len(projects)} projects. Type the network project's ID, or part of it to search: ").strip()
            exact = [p for p in projects if p == f]
            projects = exact or [p for p in projects if f in p]
            if not projects:
                bad(f"No project matches '{f}'"); stop_search()
        gray(f'  {len(projects)} project(s), up to 8 at a time')
        os.environ['CLOUDSDK_CORE_DISABLE_PROMPTS'] = '1'  # don't offer to enable the Compute API where it's off
        found = []
        for n in range(0, len(projects), 8):
            batch = projects[n:n + 8]
            if sys.stdout.isatty():
                print(f'\r  [{n + len(batch)}/{len(projects)}] {", ".join(batch)[:60]:<60}', end='', flush=True)
            reads = gcloud_parallel(*[('compute', 'forwarding-rules', 'list', '--project', p,
                                       '--filter=target~serviceAttachments', '--quiet', '--format=json') for p in batch])
            for p, read in zip(batch, reads):
                found += [r for r in endpoints(p, read) or [] if r['kind'] == 'inbound']
        if sys.stdout.isatty():
            print('\r' + ' ' * 70 + '\r', end='')
        os.environ.pop('CLOUDSDK_CORE_DISABLE_PROMPTS', None)
        if not found:
            bad(f"None of these projects has an inbound PSC endpoint that {account} can see. "
                "If it's in a project you can't list, run again with its ID.")
            stop_search()
        picked = choose('Endpoint to use', accepted_first(found), ep_label)
        net_project = picked['project']

    step(f'PSC endpoints to Databricks in {net_project}')
    rows = endpoints(net_project)
    if rows is None:
        bad(f'Listing the PSC endpoints in {net_project} failed: {gcloud_error_hint()}'); stop_search()
    if not rows:
        bad(f'No PSC endpoints to service attachments in {net_project}'); stop_search()
    print(f"  {'NAME':<34} {'REGION':<16} {'IP':<15} {'NETWORK':<24} {'STATUS':<10} KIND")
    for r in rows:
        print(f"  {r['name']:<34} {r['region']:<16} {r['ip']:<15} {r['network']:<24} {r['status']:<10} {r['kind']}")
    front = accepted_first([r for r in rows if r['kind'] == 'inbound'])
    if not front:
        bad('None of them is an inbound (front-end) endpoint; the browser tunnel needs one. An endpoint to plproxy '
            'on a network that also has a relay (ngrok) endpoint counts as back end; if yours is really inbound, '
            'fill in the settings by hand; setup then uses them.')
        stop_search()
    fe = next((r for r in front if picked and r['name'] == picked['name']), None) or \
        choose('Inbound endpoint to use', front, ep_label)
    if fe['status'] != 'ACCEPTED':
        warn(f"{fe['name']} is {fe['status']}, not ACCEPTED; register it in the Databricks account")
    ok(f"Endpoint {fe['name']}, {fe['ip']}, network {fe['network']}, {fe['region']}")

    # --- Subnet
    step(f"Subnet for the VM ({fe['network']} in {fe['region']})")
    subnets = gcloud_json('compute', 'networks', 'subnets', 'list', '--project', net_project,
                          f"--network={fe['network']}", f"--regions={fe['region']}") or []
    # Any subnet in the region works; one other than the endpoint's own is tidier.
    cands = [sn for sn in subnets if not in_cidr(fe['ip'], sn.get('ipCidrRange', ''))] or subnets
    subnet = choose('Subnet to use', cands, lambda sn: f"{sn['name']}  {sn.get('ipCidrRange', '')}")
    if subnet:
        ok(f"{subnet['name']} ({subnet.get('ipCidrRange', '')})")
    else:
        warn(f"No subnet in {fe['region']} on {fe['network']}; create one for the VM, then set SUBNET")

    # --- Workspace
    step(f'Workspaces in the gcp.databricks.com private zone ({net_project})')
    ws_hosts, ws_region, seen = [], None, {}
    zones = gcloud_json('dns', 'managed-zones', 'list', '--project', net_project,
                        '--filter=dnsName=gcp.databricks.com. AND visibility=private') or []
    if not zones:
        warn(f'No zone found in {net_project}. It may live in another project (bound across projects or through DNS peering).')
    # The VM resolves names through the zones attached to its network; read those when there are any.
    attached = [z for z in zones if fe['network'] in
                [base(n.get('networkUrl')) for n in (z.get('privateVisibilityConfig') or {}).get('networks') or []]]
    if zones and not attached:
        warn(f"No gcp.databricks.com zone in {net_project} is attached to {fe['network']}, "
             "so the VM won't resolve the workspace through the endpoint")
    else:
        zones = attached
    for z in zones:
        for r in gcloud_json('dns', 'record-sets', 'list', '--zone', z['name'], '--project', net_project,
                             '--filter=type=A') or []:
            name = r['name'].rstrip('.')
            ips = r.get('rrdatas') or []
            seen[name] = ips
            if fe['ip'] in ips and re.match(r'^\d+\.\d+\.gcp\.databricks\.com$', name):
                ws_hosts.append(name)
            m = re.match(r'^([a-z0-9-]+)\.psc-auth\.gcp\.databricks\.com$', name)
            if fe['ip'] in ips and m:
                ws_region = m.group(1)
    ws = choose('Workspace to use', ws_hosts, lambda h: f'https://{h}')
    if ws:
        ok(f'https://{ws}')
        if f'dp-{ws}' not in seen:
            warn(f"No A record for dp-{ws}; add one pointing to {fe['ip']}")
    else:
        typed = ask('Workspace URL (from the Databricks account console)', '')
        if typed:
            ws = re.sub(r'^https?://', '', typed).rstrip('/')
        else:
            warn('No workspace URL; set WORKSPACE_URL in the file')
    if zones and not ws_region:
        warn(f"No <region>.psc-auth.gcp.databricks.com record pointing to {fe['ip']}; browser sign-in needs it")

    # --- VM project
    if not project:
        step('Project for the jump VM')
        project = ask('Project ID', net_project)
    if project != net_project and not gcloud('projects', 'describe', project, '--format=value(projectId)'):
        warn(f"Can't read project {project}; check the ID")

    # --- Settings file
    existing = open(target).read().splitlines() if os.path.exists(target) else []
    file_values = {}
    for line in existing:
        m = re.match(r'^\s*([A-Z_][A-Z0-9_]*)=(.*)$', line)
        if m:
            file_values[m.group(1)] = re.sub(r'\s+#.*$', '', m.group(2)).strip().strip('"\'')
    # Keep a zone the file already has in this region.
    zone = file_values.get('ZONE') if (file_values.get('ZONE') or '').startswith(f"{fe['region']}-") else f"{fe['region']}-b"
    new = {
        'PROJECT': project, 'NETWORK_PROJECT': net_project, 'REGION': fe['region'], 'ZONE': zone,
        'NETWORK': fe['network'], 'SUBNET': subnet['name'] if subnet else 'CHANGE-ME',
        'WORKSPACE_URL': f'https://{ws}' if ws else 'https://CHANGE-ME.gcp.databricks.com',
    }
    if ws_region and ws_region != fe['region']:
        new['WORKSPACE_REGION'] = ws_region
    if len(accounts) > 1 or file_values.get('GCLOUD_ACCOUNT'):
        new['GCLOUD_ACCOUNT'] = account

    step(f'Settings for {target}')
    changes = 0
    for k, v in new.items():
        old = file_values.get(k)
        if old == v:
            print(f'  {k:<17}{v}')
        elif old:
            print(_c('33', f'  {k:<17}{v}   (was {old})')); changes += 1
        else:
            print(_c('32', f'  {k:<17}{v}   (new)')); changes += 1

    if not changes:
        ok('The file already has these values'); next_step(); return
    if not (save or yes(f'Write them to {target}?')):
        step('Not written. Run again with --save, or copy the values into the file.'); return

    write_settings(new, f'# Written by psc-browser-tunnel.sh find-settings on {datetime.date.today().isoformat()}.')
    next_step()


# --------------------------------------------------------------------------- step 2
# Order, as Google Cloud applies it: hierarchical policies from the organization down; then
# regional system firewall policies (managed by Google); then
# VPC firewall rules and the network firewall policy, in the order the VPC's
# networkFirewallPolicyEnforcementOrder sets (AFTER_CLASSIC_FIREWALL by default); then the
# implied rules (deny ingress, allow egress). In each policy the highest-priority matching
# rule decides: allow and deny end the evaluation, goto_next passes to the next level. Among
# VPC rules, a deny wins over an allow of the same priority.

def ip_range(cidr):
    if not cidr or ':' in cidr:
        return None  # IPv6 isn't evaluated
    n = ipaddress.ip_network(cidr, strict=False)
    return int(n.network_address), int(n.broadcast_address)


def coverage(ranges, peer):
    """'full' when one range contains all of peer, 'partial' when one overlaps it, else 'none'."""
    p = ip_range(peer)
    result = 'none'
    for r in ranges or []:
        x = ip_range(r)
        if not x:
            continue
        if x[0] <= p[0] and x[1] >= p[1]:
            return 'full'
        if x[0] <= p[1] and x[1] >= p[0]:
            result = 'partial'
    return result


def port_match(protocol, ports, port):
    if protocol not in ('tcp', 'all', '6'):
        return False
    if protocol == 'all' or not ports:
        return True
    for p in ports:
        m = re.match(r'^(\d+)-(\d+)$', str(p))
        if m and int(m.group(1)) <= port <= int(m.group(2)):
            return True
        if not m and int(p) == port:
            return True
    return False


def vpc_candidates(rules, traffic, vm_tags):
    out = []
    for r in rules or []:
        if not r or r.get('disabled') or r.get('direction') != traffic['dir']:
            continue
        if r.get('targetServiceAccounts'):
            continue  # the jump VM has no service account
        tt = r.get('targetTags') or []
        if tt and not set(tt) & set(vm_tags):
            continue
        if traffic['dir'] == 'INGRESS':
            ranges = r.get('sourceRanges')
        else:
            ranges = r.get('destinationRanges') or ['0.0.0.0/0']
        cov = coverage(ranges, traffic['peer'])
        if cov == 'none':
            continue
        for kind, action in (('allowed', 'allow'), ('denied', 'deny')):
            for e in r.get(kind) or []:
                if e and port_match(e.get('IPProtocol'), e.get('ports'), traffic['port']):
                    out.append({'name': f"VPC rule {r['name']}", 'priority': int(r.get('priority', 1000)),
                                'action': action, 'coverage': cov, 'certain': True, 'note': ''})
    return out


def policy_label(p):
    n = next((p.get(k) for k in ('displayName', 'shortName', 'name') if p.get(k)), '')
    t = p.get('type', '')
    kind = 'hierarchical policy' if t == 'HIERARCHY' else 'system policy' if t.startswith('SYSTEM') else 'network policy'
    return f'{kind} {n}'


def policy_candidates(policy, traffic, network_url):
    label = policy_label(policy)
    out = []
    for r in policy.get('rules') or []:
        if not r or r.get('disabled') or r.get('direction') != traffic['dir']:
            continue
        if r.get('targetServiceAccounts'):
            continue
        targets = r.get('targetResources') or []
        if targets and not any(network_url.endswith(re.sub(r'^.*/projects/', 'projects/', t)) for t in targets):
            continue
        m = r.get('match') or {}
        side = 'src' if traffic['dir'] == 'INGRESS' else 'dest'
        ranges = m.get(f'{side}IpRanges')
        other = [k for k in ('AddressGroups', 'Fqdns', 'RegionCodes', 'ThreatIntelligences', 'SecureTags',
                             'NetworkType', 'NetworkContext', 'Networks')
                 if m.get(f'{side}{k}')]
        certain, note = True, ''
        if ranges and other:
            cov = coverage(ranges, traffic['peer'])
            certain = cov == 'none'
            note = f"also matches on {side} {', '.join(other)}, which this script can't evaluate"
        elif ranges:
            cov = coverage(ranges, traffic['peer'])
        elif other:
            cov, certain = 'full', False
            note = f"matches on {side} {', '.join(other)}, which this script can't evaluate"
        else:
            cov = 'full' if traffic['dir'] == 'EGRESS' else 'none'
        if cov == 'none':
            continue
        if r.get('targetSecureTags'):
            certain, note = False, "targets secure tags, which this script can't evaluate"
        if not any(c and port_match(c.get('ipProtocol'), c.get('ports'), traffic['port'])
                   for c in m.get('layer4Configs') or []):
            continue
        action = str(r.get('action', '')).lower()
        if action == 'apply_security_profile_group':
            action, note = 'allow', 'inspected by a security profile group'
        name = f"{label}, rule {r.get('priority')}" + (f" ({r['ruleName']})" if r.get('ruleName') else '')
        out.append({'name': name, 'priority': int(r.get('priority', 0)), 'action': action,
                    'coverage': cov, 'certain': certain, 'note': note})
    return out


def resolve_candidates(cands):
    """Walks candidates in priority order: allow, deny, partly-denied, unknown or next."""
    srt = sorted(cands, key=lambda c: (c['priority'], 0 if c['action'] == 'deny' else 1, c['name']))
    partial_allow = None
    for c in srt:
        if c['coverage'] == 'partial':
            if c['action'] == 'deny':
                return {'result': 'partly-denied', 'rule': c['name'], 'note': 'denies part of the range'}
            partial_allow = partial_allow or c
            continue
        if not c['certain']:
            return {'result': 'unknown', 'rule': c['name'], 'note': c['note']}
        if c['action'] == 'goto_next':
            return {'result': 'next', 'rule': c['name'], 'note': ''}
        return {'result': c['action'], 'rule': c['name'], 'note': c['note']}
    if partial_allow:
        return {'result': 'partly-denied', 'rule': partial_allow['name'], 'note': 'allows only part of the range'}
    return {'result': 'next', 'rule': '', 'note': ''}


def resolve_traffic(eff, traffic, vm_tags, network_url, order):
    trail = []
    policies = [p for p in eff.get('firewallPolicys') or [] if p]
    levels = [('policy', policy_label(p), p) for p in policies if p.get('type') == 'HIERARCHY']
    levels += [('policy', policy_label(p), p) for p in policies if str(p.get('type', '')).startswith('SYSTEM')]
    vpc = ('vpc', 'VPC firewall rules', None)
    net = [('policy', policy_label(p), p) for p in policies if p.get('type') in ('NETWORK', 'NETWORK_REGIONAL')]
    levels += (net + [vpc]) if order == 'BEFORE_CLASSIC_FIREWALL' else ([vpc] + net)
    for kind, label, pol in levels:
        if kind == 'vpc':
            cands = vpc_candidates(eff.get('firewalls'), traffic, vm_tags)
        else:
            cands = policy_candidates(pol, traffic, network_url)
        v = resolve_candidates(cands)
        if v['result'] == 'next':
            trail.append(f"{label}: {v['rule'] + ' passes it on' if v['rule'] else 'no matching rule'}")
            continue
        trail.append(f"{label}: {v['result']} by {v['rule']}" + (f" ({v['note']})" if v['note'] else ''))
        return {'result': v['result'], 'rule': v['rule'], 'trail': trail}
    implied = 'deny' if traffic['dir'] == 'INGRESS' else 'allow'
    trail.append(f'implied rule: {implied}')
    return {'result': implied, 'rule': f"implied {traffic['dir'].lower()} {implied}", 'trail': trail}


def test_firewall(argv):
    need('PROJECT', 'NETWORK_PROJECT', 'REGION', 'ZONE', 'NETWORK')
    show_account()
    failed = 0
    vm_name, zone, project = S.get('VM_NAME', 'psc-jump-vm'), S['ZONE'], S['PROJECT']
    tag = S.get('TAG', 'iap-jump')

    # The four reads don't depend on each other, so they run side by side.
    (vm_out, vm_err), (order_out, _), (eff_out, eff_err), (eps_out, _) = gcloud_parallel(
        ('compute', 'instances', 'describe', vm_name, '--zone', zone, '--project', project, '--format=json'),
        ('compute', 'networks', 'describe', S['NETWORK'], '--project', S['NETWORK_PROJECT'],
         '--format=value(networkFirewallPolicyEnforcementOrder)'),
        ('compute', 'instances', 'network-interfaces', 'get-effective-firewalls', vm_name,
         '--zone', zone, '--project', project, '--format=json'),
        ('compute', 'forwarding-rules', 'list', '--project', S['NETWORK_PROJECT'],
         '--regions', S['REGION'], '--filter=target~serviceAttachments', '--format=json'))

    step(f'VM {vm_name} in {project}, {zone}')
    vm = as_json(vm_out)
    if not vm:
        LAST_ERROR[0] = vm_err
        die(f'VM {vm_name} not found; run ./psc-browser-tunnel.sh up first ({gcloud_error_hint()})')
    nic = (vm.get('networkInterfaces') or [{}])[0]
    tags = (vm.get('tags') or {}).get('items') or []
    if vm.get('status') == 'RUNNING':
        ok('Running')
    else:
        bad(f"Status is {vm.get('status')}, not RUNNING"); failed += 1
    if not nic.get('accessConfigs'):
        ok('No external IP')
    else:
        warn('The VM has an external IP')
    if tag in tags:
        ok(f'Network tag {tag}')
    else:
        bad(f'The VM lacks the network tag {tag} that the IAP rule targets'); failed += 1
    meta = {i['key']: i.get('value') for i in (vm.get('metadata') or {}).get('items') or [] if i}
    if meta.get('enable-oslogin') == 'TRUE':
        ok('OS Login on')
    else:
        warn("enable-oslogin isn't TRUE in the VM metadata (it may be set on the project)")
    network_url = nic.get('network', '')
    order = (order_out or '').strip() or 'AFTER_CLASSIC_FIREWALL'

    step("Rules and policies that apply to the VM's network interface")
    eff = as_json(eff_out)
    if not eff:
        die(f"couldn't read the effective firewalls (needs compute.instances.getEffectiveFirewalls): {eff_err}")
    policies = [p for p in eff.get('firewallPolicys') or [] if p]
    print(f"  VPC firewall rules: {len([r for r in eff.get('firewalls') or [] if r])}")
    print(f"  Firewall policies: {'; '.join(policy_label(p) for p in policies) if policies else 'none'}")
    print(f'  Network policy enforcement order: {order}')

    def verdict(what, traffic, required):
        nonlocal failed
        v = resolve_traffic(eff, traffic, tags, network_url, order)
        if v['result'] == 'allow':
            ok(f"{what}: allowed by {v['rule']}")
        elif not required:
            warn(f"{what}: {v['result']} ({v['rule']})")
        else:
            bad(f"{what}: {v['result']} ({v['rule']})"); failed += 1
        for t in v['trail']:
            print(f'          {t}')

    step(f'Ingress from IAP ({IAP_RANGE})')
    verdict('tcp:22 (SSH, for the tunnel)', {'dir': 'INGRESS', 'peer': IAP_RANGE, 'port': 22}, True)
    verdict('tcp:3389 (RDP, optional)', {'dir': 'INGRESS', 'peer': IAP_RANGE, 'port': 3389}, False)

    step(f"Egress to the PSC endpoints to Databricks on {S['NETWORK']}")
    eps = [e for e in as_json(eps_out) or [] if e and base(e.get('network')) == S['NETWORK']]
    if not eps:
        warn(f"No PSC endpoints to service attachments found on {S['NETWORK']} in {S['REGION']} (or no permission to list them)")
    for ep in eps:
        status = ep.get('pscConnectionStatus')
        if status == 'ACCEPTED':
            ok(f"{ep['name']} {ep['IPAddress']} is ACCEPTED")
        else:
            warn(f"{ep['name']} {ep['IPAddress']} is {status}, not ACCEPTED")
        verdict(f"tcp:443 to {ep['IPAddress']}", {'dir': 'EGRESS', 'peer': f"{ep['IPAddress']}/32", 'port': 443}, True)

    print()
    if failed:
        bad(f'{failed} check(s) failed'); sys.exit(1)
    step('Firewalls allow the tunnel. Next: ./psc-browser-tunnel.sh test-iam')


def read_json_file(path):
    try:
        return as_json(open(path).read()) if path else None
    except OSError:
        return None


def network_url():
    return f"projects/{S['NETWORK_PROJECT']}/global/networks/{S['NETWORK']}"


def vm_traffic(eff, order, traffic):
    """The verdict for traffic to or from a VM with the tag, from a network's effective firewalls."""
    return resolve_traffic(eff, traffic, [S.get('TAG', 'iap-jump')], network_url(),
                           (order or '').strip() or 'AFTER_CLASSIC_FIREWALL')


def iap_ssh(eff, order):
    return vm_traffic(eff, order, {'dir': 'INGRESS', 'peer': IAP_RANGE, 'port': 22})


def iap_allowed(argv):
    """For up, before it creates its rule: exit 0 when the network's firewalls already let IAP
    reach tcp:22 on VMs with the tag, so the rule isn't needed; 1 when up should create it.
    Reads the JSON of `gcloud compute networks get-effective-firewalls` from a file."""
    eff = read_json_file(argv[0] if argv else None)
    if not eff:
        sys.exit(1)
    order = argv[1] if len(argv) > 1 else ''
    tag = S.get('TAG', 'iap-jump')
    ssh = iap_ssh(eff, order)
    if ssh['result'] == 'allow':
        ok(f"Not needed: IAP can already reach tcp:22 on VMs tagged {tag} ({ssh['rule']})")
        rdp = vm_traffic(eff, order, {'dir': 'INGRESS', 'peer': IAP_RANGE, 'port': 3389})
        if rdp['result'] != 'allow':
            warn(f"tcp:3389 (RDP, optional) isn't allowed: {rdp['result']} ({rdp['rule']})")
        sys.exit(0)
    if not ssh['rule'].startswith('implied'):
        warn(f"Without this rule, tcp:22 from IAP is {ssh['result']} ({ssh['rule']}); "
             f"test-firewall shows whether the new rule is enough")
    sys.exit(1)


def up_endpoints(argv):
    """For up: list the region's PSC endpoints to service attachments and, when the network's
    effective firewalls could be read, whether the VM may send tcp:443 to those on its network."""
    eps = read_json_file(argv[0] if argv else None)
    eff = read_json_file(argv[1] if len(argv) > 1 else None)
    order = argv[2] if len(argv) > 2 else ''
    if not eps:
        warn('None listed, or no permission to list them (compute.forwardingRules.list)')
        return
    rows = [('NAME', 'IP_ADDRESS', 'NETWORK', 'PSC_CONNECTION_STATUS')]
    rows += [(e.get('name', ''), e.get('IPAddress', ''), base(e.get('network')), e.get('pscConnectionStatus', ''))
             for e in eps if e]
    widths = [max(len(r[i]) for r in rows) for i in range(3)]
    for r in rows:
        print('  ' + '  '.join(c.ljust(w) for c, w in zip(r, widths)) + '  ' + r[3])
    if not eff:
        return
    for e in eps:
        if not e or base(e.get('network')) != S['NETWORK'] or not e.get('IPAddress'):
            continue
        v = vm_traffic(eff, order, {'dir': 'EGRESS', 'peer': f"{e['IPAddress']}/32", 'port': 443})
        what = f"tcp:443 from the VM to {e['IPAddress']}"
        if v['result'] == 'allow':
            ok(f"{what}: allowed by {v['rule']}")
        else:
            warn(f"{what}: {v['result']} ({v['rule']}); the VM can't reach the workspace through this endpoint")


# --------------------------------------------------------------------------- step 3

COMMANDS = {0: 'find-settings', 1: 'up', 2: 'test-firewall', 4: 'check', 5: 'tunnel', 6: 'test-path', 7: 'down'}

# What each command needs. p: the permission (a|b means either). on: where it's checked.
# optional: the command works without it, with less. auto_stop: 'required' drops the
# optional mark when AUTO_STOP=1; 'only' checks the permission only when AUTO_STOP=1.
NEEDS = [
    {'p': 'compute.instances.create', 'on': 'vm', 's': [1]},
    {'p': 'compute.disks.create', 'on': 'vm', 's': [1]},
    {'p': 'compute.instances.setMetadata', 'on': 'vm', 's': [1]},
    {'p': 'compute.instances.setTags', 'on': 'vm', 's': [1]},
    {'p': 'compute.instances.setLabels', 'on': 'vm', 's': [1]},
    {'p': 'serviceusage.services.list', 'on': 'vm', 's': [1]},
    {'p': 'serviceusage.services.enable', 'on': 'vm', 's': [1], 'optional': 'only while an API is off'},
    {'p': 'compute.instances.delete', 'on': 'vm', 's': [7]},
    {'p': 'compute.instances.list', 'on': 'vm', 's': [7]},
    {'p': 'compute.instances.list', 'on': 'net', 's': [7]},
    {'p': 'compute.instances.get', 'on': 'vm', 's': [2, 4, 5, 6, 7]},
    {'p': 'compute.instances.getEffectiveFirewalls', 'on': 'vm', 's': [2]},
    {'p': 'compute.instances.getGuestAttributes', 'on': 'vm', 's': [4, 5, 6], 'optional': 'for the strict host key check'},
    {'p': 'iap.tunnelInstances.accessViaIAP', 'on': 'vm', 's': [4, 5, 6]},
    {'p': 'compute.instances.osLogin|compute.instances.osAdminLogin', 'on': 'vm', 's': [4, 5, 6]},
    {'p': 'compute.instances.start', 'on': 'vm', 's': [5], 'optional': 'to open the tunnel while the VM is stopped',
     'auto_stop': 'required'},
    {'p': 'compute.instances.stop', 'on': 'vm', 's': [5], 'auto_stop': 'only'},
    {'p': 'compute.firewalls.get', 'on': 'net', 's': [1, 7]},
    {'p': 'compute.firewalls.create', 'on': 'net', 's': [1]},
    {'p': 'compute.networks.getEffectiveFirewalls', 'on': 'net', 's': [1], 'optional': 'to look for a rule that already lets IAP in'},
    {'p': 'compute.firewalls.delete', 'on': 'net', 's': [7]},
    {'p': 'compute.networks.updatePolicy', 'on': 'net', 's': [1, 7]},
    {'p': 'compute.networks.get', 'on': 'net', 's': [2]},
    {'p': 'compute.forwardingRules.list', 'on': 'net', 's': [0, 1, 2]},
    {'p': 'compute.subnetworks.list', 'on': 'net', 's': [0], 'optional': 'or fill in the settings by hand'},
    {'p': 'dns.managedZones.list', 'on': 'net', 's': [0], 'optional': 'or fill in the settings by hand'},
    {'p': 'dns.resourceRecordSets.list', 'on': 'net', 's': [0], 'optional': 'or fill in the settings by hand'},
    {'p': 'compute.subnetworks.use', 'on': 'subnet', 's': [1]},
]

# The predefined roles the fix chooses from, with the permissions above that each has (from
# `gcloud iam roles describe`). Roles that change things come first: when one is needed
# anyway, it often covers the read permissions too.
ROLES = {
    'roles/compute.instanceAdmin': 'compute.instances.create compute.disks.create compute.instances.setMetadata compute.instances.setTags compute.instances.setLabels compute.instances.delete compute.instances.start compute.instances.stop compute.instances.list compute.instances.get serviceusage.services.list compute.instances.getEffectiveFirewalls compute.instances.getGuestAttributes compute.instances.osLogin compute.instances.osAdminLogin compute.networks.get compute.subnetworks.list compute.subnetworks.use',
    'roles/compute.networkUser': 'compute.subnetworks.use compute.subnetworks.list compute.networks.get compute.firewalls.get serviceusage.services.list compute.networks.getEffectiveFirewalls',
    'roles/compute.securityAdmin': 'compute.firewalls.get compute.firewalls.create compute.firewalls.delete compute.networks.updatePolicy compute.networks.get compute.subnetworks.list compute.instances.list compute.instances.getEffectiveFirewalls serviceusage.services.list compute.networks.getEffectiveFirewalls',
    'roles/compute.osLogin': 'compute.instances.osLogin compute.instances.get compute.instances.list serviceusage.services.list',
    'roles/serviceusage.serviceUsageAdmin': 'serviceusage.services.enable serviceusage.services.list',
    'roles/iap.tunnelResourceAccessor': 'iap.tunnelInstances.accessViaIAP',
    'roles/compute.osLoginExternalUser': 'compute.oslogin.updateExternalUser',
    'roles/compute.viewer': 'compute.instances.get compute.instances.list compute.instances.getEffectiveFirewalls compute.instances.getGuestAttributes compute.firewalls.get compute.networks.get compute.forwardingRules.list compute.subnetworks.list serviceusage.services.list compute.networks.getEffectiveFirewalls',
    'roles/compute.networkViewer': 'compute.instances.get compute.instances.list compute.instances.getGuestAttributes compute.firewalls.get compute.networks.get compute.forwardingRules.list compute.subnetworks.list serviceusage.services.list compute.networks.getEffectiveFirewalls',
    'roles/dns.reader': 'dns.managedZones.list dns.resourceRecordSets.list compute.networks.get',
    'roles/serviceusage.serviceUsageViewer': 'serviceusage.services.list',
}
# The one role the fix grants for each permission: a read-only role where one exists, else
# the smallest role that has it.
ROLE_FOR = {
    'compute.instances.create': 'roles/compute.instanceAdmin', 'compute.disks.create': 'roles/compute.instanceAdmin',
    'compute.instances.setMetadata': 'roles/compute.instanceAdmin', 'compute.instances.setTags': 'roles/compute.instanceAdmin',
    'compute.instances.setLabels': 'roles/compute.instanceAdmin', 'compute.instances.delete': 'roles/compute.instanceAdmin',
    'compute.instances.start': 'roles/compute.instanceAdmin', 'compute.instances.stop': 'roles/compute.instanceAdmin',
    'compute.subnetworks.use': 'roles/compute.networkUser',
    'compute.firewalls.create': 'roles/compute.securityAdmin', 'compute.firewalls.delete': 'roles/compute.securityAdmin',
    'compute.networks.updatePolicy': 'roles/compute.securityAdmin',
    'compute.instances.osLogin|compute.instances.osAdminLogin': 'roles/compute.osLogin',
    'serviceusage.services.enable': 'roles/serviceusage.serviceUsageAdmin',
    'iap.tunnelInstances.accessViaIAP': 'roles/iap.tunnelResourceAccessor',
    'compute.oslogin.updateExternalUser': 'roles/compute.osLoginExternalUser',
    'compute.instances.get': 'roles/compute.viewer', 'compute.instances.list': 'roles/compute.viewer',
    'compute.instances.getEffectiveFirewalls': 'roles/compute.viewer', 'compute.instances.getGuestAttributes': 'roles/compute.viewer',
    'compute.networks.getEffectiveFirewalls': 'roles/compute.networkViewer',
    'compute.firewalls.get': 'roles/compute.networkViewer', 'compute.networks.get': 'roles/compute.networkViewer',
    'compute.forwardingRules.list': 'roles/compute.networkViewer', 'compute.subnetworks.list': 'roles/compute.networkViewer',
    'dns.managedZones.list': 'roles/dns.reader', 'dns.resourceRecordSets.list': 'roles/dns.reader',
    'serviceusage.services.list': 'roles/serviceusage.serviceUsageViewer',
}


def parse_commands(text):
    names = {v: k for k, v in COMMANDS.items()}
    out = []
    for part in [p.strip() for p in text.split(',') if p.strip()]:
        if part.isdigit() and int(part) in COMMANDS:
            out.append(int(part))
        elif part in names:
            out.append(names[part])
        else:
            die(f"unknown command {part!r} for --commands; use {', '.join(COMMANDS.values())}")
    return out


def test_iam(argv):
    need('PROJECT', 'NETWORK_PROJECT', 'REGION', 'SUBNET')
    scripts = list(COMMANDS)
    member, terraform = None, False
    it = iter(argv)
    for a in it:
        if a == '--commands':
            scripts = parse_commands(next(it, ''))
        elif a.startswith('--commands='):
            scripts = parse_commands(a.split('=', 1)[1])
        elif a == '--member':
            member = next(it, None)
        elif a.startswith('--member='):
            member = a.split('=', 1)[1]
        elif a == '--terraform':
            terraform = True
        else:
            die(f'unknown option {a}')
    account = show_account()
    # These reads don't depend on each other, so they run side by side; the organization above
    # the VM project matters only for the commands that log in to the VM.
    calls = [('config', 'get-value', 'auth/impersonate_service_account'), ('auth', 'print-access-token')]
    if set(scripts) & {4, 5, 6}:
        calls.append(('projects', 'get-ancestors', S['PROJECT'], '--format=value(id,type)'))
    # Whether up would create its firewall rule: see rule_waiver below.
    fw_rule = S.get('FW_RULE') or 'allow-iap-ingress-22-3389'
    check_rule = bool(set(scripts) & {1, 7} and S.get('NETWORK'))
    if check_rule:
        net_project = S['NETWORK_PROJECT']
        calls += [('compute', 'firewall-rules', 'describe', fw_rule, '--project', net_project, '--format=value(name)'),
                  ('compute', 'networks', 'get-effective-firewalls', S['NETWORK'], '--project', net_project, '--format=json'),
                  ('compute', 'networks', 'describe', S['NETWORK'], '--project', net_project,
                   '--format=value(networkFirewallPolicyEnforcementOrder)')]
    reads = gcloud_parallel(*calls)
    imp = (reads[0][0] or '').strip()
    if imp:
        account = imp
        step(f'Impersonating {account}')
    if not member:
        member = f'serviceAccount:{account}' if account.endswith('.gserviceaccount.com') else f'user:{account}'
    token = (reads[1][0] or '').strip()
    if not token:
        die('gcloud auth print-access-token failed; run: gcloud auth login')

    def test_permissions(url, permissions):
        body = json.dumps({'permissions': permissions}).encode()
        waits = [5, 10, 20, 30]  # Google rate-limits these calls now and then (429)
        for attempt in range(len(waits) + 1):
            req = urllib.request.Request(url, data=body, method='POST',
                                         headers={'Authorization': f'Bearer {token}', 'Content-Type': 'application/json'})
            try:
                with urllib.request.urlopen(req, timeout=60) as r:
                    # With none granted, the answer has no permissions field.
                    return [p for p in json.load(r).get('permissions') or [] if p]
            except urllib.error.HTTPError as e:
                if e.code == 429 and attempt < len(waits):
                    gray(f'  (rate-limited by Google; retrying in {waits[attempt]} seconds)')
                    time.sleep(waits[attempt])
                    continue
                warn(f'testIamPermissions on {url} failed: {e.code} {e.read().decode(errors="replace")[:300]}')
                return None
            except urllib.error.URLError as e:
                warn(f'testIamPermissions on {url} failed: {e.reason}')
                return None

    crm = 'https://cloudresourcemanager.googleapis.com/v1'
    P, NP, R, SN = S['PROJECT'], S['NETWORK_PROJECT'], S['REGION'], S['SUBNET']
    scopes = {
        'vm': {'title': f'VM project {P}', 'url': f'{crm}/projects/{P}:testIamPermissions', 'key': f'project:{P}'},
        'net': {'title': f'Network project {NP}', 'url': f'{crm}/projects/{NP}:testIamPermissions', 'key': f'project:{NP}'},
        'subnet': {'title': f'Subnet {SN}',
                   'url': f'https://compute.googleapis.com/compute/v1/projects/{NP}/regions/{R}/subnetworks/{SN}/testIamPermissions',
                   'key': f'subnet:{NP}/{R}/{SN}'},
    }
    # up creates its firewall rule only when the rule doesn't exist and nothing else lets IAP
    # reach tcp:22 on the tag. When it won't, it doesn't need the permissions for creating the
    # rule, and when the rule doesn't exist either, down won't need the ones for deleting it.
    # On a Shared VPC, the network team often owns these and has made such a rule already.
    waive, waive_note = {}, ''
    if check_rule:
        rule_out, eff_out, order_out = (r[0] for r in reads[-3:])
        if (rule_out or '').strip():
            waive = {'compute.firewalls.create': {1}, 'compute.networks.updatePolicy': {1}}
            waive_note = f'{fw_rule} already exists'
        elif as_json(eff_out):
            v = iap_ssh(as_json(eff_out), order_out)
            if v['result'] == 'allow':
                waive = {'compute.firewalls.create': {1}, 'compute.firewalls.delete': {7},
                         'compute.networks.updatePolicy': {1, 7}}
                waive_note = f"{v['rule']} already lets IAP reach tcp:22 on tag {S.get('TAG', 'iap-jump')}, so up creates no rule"
    waived = {}  # permission: the commands it was dropped for
    # With AUTO_STOP=1 the tunnel stops the VM on every close and starts it on the next open.
    auto_stop = S.get('AUTO_STOP', '0') == '1'
    needs = []
    for n in NEEDS:
        if n['p'] in waive:
            dropped = [x for x in n['s'] if x in waive[n['p']] and x in scripts]
            if dropped:
                waived[n['p']] = dropped
            n = dict(n, s=[x for x in n['s'] if x not in waive[n['p']]])
            if not n['s']:
                continue
        if n.get('auto_stop') == 'only' and not auto_stop:
            continue
        if n.get('auto_stop') and auto_stop:
            n = {k: v for k, v in n.items() if k != 'optional'}
            n['when'] = 'AUTO_STOP=1'
        needs.append(n)

    # Users from outside the VM project's organization need roles/compute.osLoginExternalUser there.
    org_note = None
    if set(scripts) & {4, 5, 6}:
        anc = reads[2][0] or ''
        org = next((l.split('\t')[0] for l in anc.splitlines() if l.endswith('\torganization')), None)
        domain = (gcloud('organizations', 'describe', org, '--format=value(displayName)') or '').strip() if org else ''
        is_sa = account.endswith('.gserviceaccount.com')
        if not org:
            org_note = 'No organization above the VM project; OS Login from another organization not checked'
        elif not domain:
            org_note = f"Couldn't read organization {org}; if your account isn't in it, you need roles/compute.osLoginExternalUser there"
        if org and domain and not is_sa and account.split('@')[-1] != domain:
            scopes['org'] = {'title': f'Organization {org} ({domain}), for OS Login from another organization',
                             'url': f'{crm}/organizations/{org}:testIamPermissions', 'key': f'organization:{org}'}
            # An account in one of the organization's secondary domains isn't external, so this stays optional.
            needs.append({'p': 'compute.oslogin.updateExternalUser', 'on': 'org', 's': [4, 5, 6],
                          'optional': 'unless your domain belongs to this organization'})
    if org_note:
        warn(org_note)

    selected = [n for n in needs if set(n['s']) & set(scripts)]
    missing, failed = [], 0
    for scope, sc in scopes.items():
        rows = [n for n in selected if n['on'] == scope]
        if not rows:
            continue
        step(sc['title'])
        if scope == 'net' and waived:
            cmds = ', '.join(COMMANDS[x] for x in sorted({x for v in waived.values() for x in v}))
            gray(f"  Not needed for {cmds}: {', '.join(waived)} ({waive_note})")
        perms = [p for n in rows for p in n['p'].split('|')]
        granted = test_permissions(sc['url'], list(dict.fromkeys(perms)))
        if granted is None:
            failed += 1
            continue
        for n in rows:
            alts = n['p'].split('|')
            used_by = ', '.join(COMMANDS[s] for s in n['s'] if s in scripts) + (f" ({n['when']})" if n.get('when') else '')
            line = f"{' or '.join(alts):<58} {used_by}"
            if any(a in granted for a in alts):
                ok(line)
                continue
            # late: an optional start permission is fixed after the others, so its broad role
            # doesn't stand in for a read-only one.
            missing.append({'p': n['p'], 'scope': scope, 'optional': n.get('optional'),
                            'late': bool(n.get('optional') and n.get('auto_stop'))})
            if n.get('optional'):
                warn(f"{line} ({n['optional']})")
            else:
                bad(line); failed += 1

    # The fix: walk the missing permissions in the order of ROLES and grant each one's role,
    # unless a role already chosen for the same resource covers it. A grant on the network
    # project also covers its subnets.
    rank = {r: i for i, r in enumerate(ROLES)}

    def get_fix(miss, chosen=()):
        picked = [dict(c, fixes=[], new=False) for c in chosen]
        for m in sorted(miss, key=lambda x: (x['late'], rank[ROLE_FOR[x['p']]])):
            keys = [scopes[m['scope']]['key']] + ([f'project:{NP}'] if m['scope'] == 'subnet' else [])
            alts = m['p'].split('|')
            hit = next((g for g in picked if g['key'] in keys and any(a in ROLES[g['role']].split() for a in alts)), None)
            if hit:
                hit['fixes'].append(alts[0])
                continue
            picked.append({'key': scopes[m['scope']]['key'], 'scope': m['scope'], 'role': ROLE_FOR[m['p']],
                           'fixes': [alts[0]], 'new': True})
        return [g for g in picked if g['new']]

    def write_fix(fix, title):
        if not fix:
            return
        step(title)
        for f in fix:
            gray(f"  # {f['role']}: {', '.join(dict.fromkeys(f['fixes']))}")
            parts = re.split(r'[:/]', f['key'])
            if terraform:
                name = re.sub(r'[^a-zA-Z0-9]', '_', f['role'].replace('roles/', ''))
                if f['scope'] == 'subnet':
                    print(f'  resource "google_compute_subnetwork_iam_member" "psc_tunnel_{name}" {{\n'
                          f'    project    = "{parts[1]}"\n    region     = "{parts[2]}"\n'
                          f'    subnetwork = "{parts[3]}"\n    role       = "{f["role"]}"\n    member     = "{member}"\n  }}')
                elif f['scope'] == 'org':
                    print(f'  resource "google_organization_iam_member" "psc_tunnel_{name}" {{\n'
                          f'    org_id = "{parts[1]}"\n    role   = "{f["role"]}"\n    member = "{member}"\n  }}')
                else:
                    print(f'  resource "google_project_iam_member" "psc_tunnel_{name}_{f["scope"]}" {{\n'
                          f'    project = "{parts[1]}"\n    role    = "{f["role"]}"\n    member  = "{member}"\n  }}')
            else:
                if f['scope'] == 'subnet':
                    print(f"  gcloud compute networks subnets add-iam-policy-binding {parts[3]} --project {parts[1]} "
                          f"--region {parts[2]} --member={member} --role={f['role']}")
                elif f['scope'] == 'org':
                    print(f"  gcloud organizations add-iam-policy-binding {parts[1]} --member={member} --role={f['role']} --condition=None")
                else:
                    print(f"  gcloud projects add-iam-policy-binding {parts[1]} --member={member} --role={f['role']} --condition=None")

    print()
    required = [m for m in missing if not m['optional']]
    fix = get_fix(required)
    opt_fix = get_fix([m for m in missing if m['optional']], fix)
    how = ' (Terraform)' if terraform else ''

    def count(n):
        return 'this role' if n == 1 else f'these {n} roles'

    write_fix(fix, f'Fix: grant {member} {count(len(fix))}, and no others{how}')
    write_fix(opt_fix, f'Optional: for the WARN lines above, also grant {count(len(opt_fix))}{how}')
    if fix or opt_fix:
        gray('  Someone who can change IAM on those resources runs this; grants take a minute or two to apply.')
    if failed:
        bad(f"{failed} check(s) failed{'; the grants above fix them' if fix else ''}")
        sys.exit(1)
    step('Permissions are in place. Next: ./psc-browser-tunnel.sh check')


# --------------------------------------------------------------------------- step 6, local half

PRIVATE = [ipaddress.ip_network(n) for n in ('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16')]


def is_private(ip):
    try:
        a = ipaddress.ip_address(ip)
    except ValueError:
        return False
    if a.version == 6 and a.ipv4_mapped:
        a = a.ipv4_mapped
    return a.version == 4 and any(a in n for n in PRIVATE)


def is_loopback(ip):
    try:
        return ipaddress.ip_address(ip).is_loopback
    except ValueError:
        return False


def processes():
    """pid -> command line, for every process this user can see (ps on macOS and Linux)."""
    out = subprocess.run(['ps', '-A', '-ww', '-o', 'pid=', '-o', 'args='], capture_output=True, text=True).stdout
    procs = {}
    for line in out.splitlines():
        line = line.strip()
        if line:
            pid, _, args = line.partition(' ')
            procs[int(pid)] = args
    return procs


def split_hostport(s):
    s = s.strip()
    if s.startswith('['):
        host, _, port = s[1:].partition(']:')
    else:
        host, _, port = s.rpartition(':')
    return host, port


def tcp_connections():
    """Established TCP connections: (pid, command, remote ip, remote port). lsof, else ss (Linux)."""
    conns = []
    try:
        r = subprocess.run(['lsof', '-nP', '-iTCP', '-sTCP:ESTABLISHED', '-F', 'pcn'], capture_output=True, text=True)
        pid, cmd = None, ''
        for line in r.stdout.splitlines():
            if line.startswith('p'):
                pid = int(line[1:])
            elif line.startswith('c'):
                cmd = line[1:]
            elif line.startswith('n') and '->' in line:
                host, port = split_hostport(line[1:].split('->', 1)[1])
                conns.append((pid, cmd, host, port))
        return conns
    except FileNotFoundError:
        pass
    r = subprocess.run(['ss', '-tnpH', 'state', 'established'], capture_output=True, text=True)
    for line in r.stdout.splitlines():
        cols = line.split()
        if len(cols) < 4:
            continue
        host, port = split_hostport(cols[3])
        for name, pid in re.findall(r'\("([^"]+)",pid=(\d+)', line):
            conns.append((int(pid), name, host, port))
    return conns


def route_to(ip):
    """How this computer reaches ip: 'over <interface>, next hop <gateway>'."""
    if sys.platform == 'darwin':
        out = subprocess.run(['route', '-n', 'get', ip], capture_output=True, text=True).stdout
        dev = re.search(r'interface:\s*(\S+)', out)
        gw = re.search(r'gateway:\s*(\S+)', out)
    else:
        out = subprocess.run(['ip', 'route', 'get', ip], capture_output=True, text=True).stdout
        dev = re.search(r'\bdev\s+(\S+)', out)
        gw = re.search(r'\bvia\s+(\S+)', out)
    if not dev:
        return ''
    return f'over {dev.group(1)}' + (f', next hop {gw.group(1)}' if gw else '')


def test_path_local(argv):
    need('PROJECT', 'ZONE', 'WORKSPACE_REGION', 'WORKSPACE_URL')
    host = re.sub(r'/.*$', '', re.sub(r'^[a-z]+://', '', S['WORKSPACE_URL']))
    socks = int(S.get('SOCKS_PORT', '1080'))
    vm_name = S.get('VM_NAME', 'psc-jump-vm')
    prof = S.get('CHROME_PROFILE_DIR', '')
    failed = 0

    step("This computer's own DNS (what a browser without the tunnel uses)")
    private_ips = []
    for n in (host, f'dp-{host}', f"{S['WORKSPACE_REGION']}.psc-auth.gcp.databricks.com"):
        try:
            ip = socket.getaddrinfo(n, 443, socket.AF_INET, socket.SOCK_STREAM)[0][4][0]
        except OSError:
            ip = None
        print(f"  {n:<52} {ip or 'no answer'}")
        if ip and is_private(ip) and ip not in private_ips:
            private_ips.append(ip)
    for ip in private_ips:
        try:
            socket.create_connection((ip, 443), timeout=3).close()
            warn(f"This computer reaches {ip}:443 itself (VPN, Interconnect or similar). "
                 "Browsers other than the tunnel's Chrome window use that path.")
        except OSError:
            ok(f"{ip} isn't reachable from this computer directly; only the tunnel reaches it")
    if not private_ips:
        ok('The workspace names resolve to public addresses here, so this computer has no private path of its own')

    procs = processes()
    conns = tcp_connections()

    step("The tunnel's Chrome window")
    chrome_pids = {pid for pid, args in procs.items() if prof and f'--user-data-dir={prof}' in args}
    if not chrome_pids:
        warn(f'No Chrome uses the profile in {prof} (started with --no-browser, or closed)')
    else:
        mine = [c for c in conns if c[0] in chrome_pids]
        via_proxy = len([c for c in mine if is_loopback(c[2]) and c[3] == str(socks)])
        bypass = [c for c in mine if is_private(c[2])]
        public = len([c for c in mine if not is_loopback(c[2]) and not is_private(c[2])])
        print(f'  {via_proxy} connection(s) through the proxy, {public} direct to public addresses (sign-in pages, assets)')
        if bypass:
            bad(f"Direct connections to {', '.join(f'{c[2]}:{c[3]}' for c in bypass)}: not through the tunnel"); failed += 1
        else:
            ok('No direct connections to private addresses')

    if private_ips:
        step('Other programs connected straight to the endpoint (not through the tunnel)')
        others = [c for c in conns if c[2] in private_ips and c[0] not in chrome_pids]
        for pid, cmd, ip, port in others:
            what = cmd
            if 'chrome' in cmd.lower():
                what = f'{cmd}, another Chrome window or profile'
            warn(f'{what} (pid {pid}) -> {ip}:{port}')
        if not others:
            ok('None')

    step('The IAP connection from this computer')
    marker = f'start-iap-tunnel {vm_name} 22 '
    iap_pids = {pid for pid, args in procs.items() if marker in args and 'python' in args.lower()}
    iap_conns = [c for c in conns if c[0] in iap_pids and not is_loopback(c[2])]
    if not iap_conns:
        warn("No IAP connection found (is ./psc-browser-tunnel.sh tunnel running for this VM?)")
    for pid, cmd, ip, port in iap_conns:
        via = route_to(ip)
        if is_private(ip):
            warn(f'To {ip}:{port}, a private address {via}')
        else:
            ok(f'To Google at {ip}:{port}, a public address, {via}')
    sys.exit(1 if failed else 0)


# --------------------------------------------------------------------------- small helpers

def free_port(argv):
    """A free local port for gcloud's end of an IAP tunnel, from 20000-39999. Not one the system
    hands out (port 0): those come from the range it also uses for outgoing connections, and one
    taken in the moment before gcloud binds it fails with "Local port [n] is not available"."""
    for _ in range(50):
        port = random.randint(20000, 39999)
        s = socket.socket()
        try:
            s.bind(('127.0.0.1', port))
        except OSError:
            continue
        finally:
            s.close()
        print(port)
        return
    die('no free local port found in 20000-39999')


def oslogin_user(argv):
    """From describe-profile JSON on stdin: the POSIX user name, and with a public key file
    as the argument, a tab and 'present' or 'absent' for that key."""
    d = json.load(sys.stdin)
    accts = d.get('posixAccounts') or []
    primary = [a for a in accts if a.get('primary')] or accts
    user = primary[0]['username'] if primary else ''
    if not argv:
        print(user)
        return
    parts = open(argv[0]).read().split()
    key = parts[1] if len(parts) > 1 else ''
    present = any(key and key in (v.get('key') or '') for v in (d.get('sshPublicKeys') or {}).values())
    print(f"{user}\t{'present' if present else 'absent'}")


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        sys.exit(2)
    cmd, argv = sys.argv[1], sys.argv[2:]
    handlers = {'find-settings': find_settings, 'test-firewall': test_firewall, 'iap-allowed': iap_allowed,
                'up-endpoints': up_endpoints, 'test-iam': test_iam, 'test-path-local': test_path_local, 'free-port': free_port,
                'oslogin-user': oslogin_user, 'write-settings': write_settings_cmd, 'ttl-seconds': ttl_seconds}
    if cmd not in handlers:
        print(__doc__)
        sys.exit(2)
    handlers[cmd](argv)


if __name__ == '__main__':
    main()

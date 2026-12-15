"""Draws the README's diagram: docs/how-it-works.svg and docs/how-it-works-dark.svg, for GitHub's
light and dark themes. Standard library only. From the repository root:

    python docs/how-it-works.py docs
"""
import sys
from xml.sax.saxutils import escape

OUT = sys.argv[1]
W, H = 960, 990
FONT = "-apple-system, BlinkMacSystemFont, 'Segoe UI', 'Noto Sans', Helvetica, Arial, sans-serif"
MONO = "ui-monospace, SFMono-Regular, 'SF Mono', Menlo, Consolas, 'Liberation Mono', monospace"
DOT = '\u00b7'

THEMES = {
    'light': dict(zone='#f6f8fa', zone_edge='#d0d7de', node='#ffffff', node_edge='#d0d7de', title='#1f2328',
                  text='#59636e', path='#0969da', lookup='#8250df', computer='#59636e', google='#0969da',
                  vpc='#1a7f37', dbx='#bc4c00', shadow='#1f2328', shadow_op='0.08'),
    'dark': dict(zone='#151b23', zone_edge='#3d444d', node='#0d1117', node_edge='#3d444d', title='#f0f6fc',
                 text='#9198a1', path='#4493f8', lookup='#ab7df8', computer='#9198a1', google='#4493f8',
                 vpc='#3fb950', dbx='#db6d28', shadow='#000000', shadow_op='0.35'),
}

NODE_W, NODE_H = 250, 96
C1, C2, C3 = 40, 355, 670              # node columns
R1, R2, R3, R4 = 66, 288, 510, 846     # node rows: computer, Google, VPC, Databricks
DNS_Y = 650                            # the DNS zone, under the VM
ZTOP, ZBOT = 46, 20                    # zone padding above (for its label) and below a node


def draw(t):
    o = []
    a = o.append
    a(f'<svg xmlns="http://www.w3.org/2000/svg" width="{W}" height="{H}" viewBox="0 0 {W} {H}" '
      f'role="img" aria-labelledby="title desc">')
    a('<title id="title">How the tunnel reaches the workspace</title>')
    a('<desc id="desc">Chrome on your computer sends the workspace names, unresolved, to a SOCKS5 proxy on '
      '127.0.0.1:1080 run by ssh -D. ssh connects through a gcloud IAP TCP tunnel over HTTPS to Identity-Aware '
      'Proxy, which forwards TCP port 22 from 35.235.240.0/20 to a jump VM with no external IP in the transit VPC. '
      'The VM looks the names up in the Cloud DNS private zone for gcp.databricks.com, which points them to the '
      'inbound PSC endpoint, and connects to it over HTTPS; Private Service Connect carries the traffic to the '
      'Databricks workspace.</desc>')
    a('<defs>')
    for name in ('path', 'lookup'):
        a(f'<marker id="arrow-{name}" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" '
          f'orient="auto-start-reverse"><path d="M0,0 L10,5 L0,10 z" fill="{t[name]}"/></marker>')
    a(f'<filter id="shadow" x="-10%" y="-10%" width="120%" height="140%"><feDropShadow dx="0" dy="1.5" '
      f'stdDeviation="2" flood-color="{t["shadow"]}" flood-opacity="{t["shadow_op"]}"/></filter>')
    a('</defs>')
    a(f'<g font-family="{FONT}">')

    def zone(x, y, w, h, label, color):
        a(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="14" fill="{t["zone"]}" stroke="{t["zone_edge"]}" '
          f'stroke-dasharray="6 5"/>')
        a(f'<text x="{x + 18}" y="{y + 26}" font-size="12" font-weight="700" letter-spacing="1.2" '
          f'fill="{color}">{escape(label)}</text>')

    def node(x, y, title, lines, color, mono_title=False):
        a(f'<g filter="url(#shadow)"><rect x="{x}" y="{y}" width="{NODE_W}" height="{NODE_H}" rx="10" '
          f'fill="{t["node"]}" stroke="{t["node_edge"]}"/></g>')
        a(f'<rect x="{x}" y="{y + 14}" width="4" height="{NODE_H - 28}" rx="2" fill="{color}"/>')
        fam = f' font-family="{MONO}"' if mono_title else ''
        a(f'<text x="{x + 20}" y="{y + 32}" font-size="15.5" font-weight="600" fill="{t["title"]}"{fam}>'
          f'{escape(title)}</text>')
        for i, line in enumerate(lines):
            a(f'<text x="{x + 20}" y="{y + 56 + i * 19}" font-size="13" fill="{t["text"]}">{escape(line)}</text>')

    def arrow(points, label=None, lx=None, ly=None, anchor='middle', kind='path', raw=False):
        d = 'M' + ' L'.join(f'{x},{y}' for x, y in points)
        dash = ' stroke-dasharray="5 4"' if kind == 'lookup' else ''
        a(f'<path d="{d}" fill="none" stroke="{t[kind]}" stroke-width="2"{dash} stroke-linejoin="round" '
          f'marker-end="url(#arrow-{kind})"/>')
        if label:
            body = label if raw else escape(label)
            a(f'<text x="{lx}" y="{ly}" font-size="12.5" fill="{t["text"]}" text-anchor="{anchor}">{body}</text>')

    # Zones
    zone(20, R1 - ZTOP, 920, NODE_H + ZTOP + ZBOT, 'YOUR COMPUTER', t['computer'])
    zone(C3 - 20, R2 - ZTOP, NODE_W + 40, NODE_H + ZTOP + ZBOT, 'GOOGLE CLOUD', t['google'])
    zone(C2 - 20, R3 - ZTOP, 2 * NODE_W + 105, DNS_Y + NODE_H + ZBOT - (R3 - ZTOP),
         f'TRANSIT VPC  {DOT}  YOUR PROJECT', t['vpc'])
    zone(C2 - 20, R4 - ZTOP, NODE_W + 40, NODE_H + ZTOP + ZBOT, 'DATABRICKS', t['dbx'])

    # Nodes
    node(C1, R1, 'Chrome', ['Its own profile; sends the', 'workspace names unresolved'], t['computer'])
    node(C2, R1, 'ssh -D', ['SOCKS5 proxy on', '127.0.0.1:1080'], t['computer'], mono_title=True)
    node(C3, R1, 'gcloud IAP tunnel', ['start-iap-tunnel to the', "VM's port 22"], t['computer'])
    node(C3, R2, 'Identity-Aware Proxy', ['TCP forwarding; checks your', 'IAM roles'], t['google'])
    node(C3, R3, 'Jump VM', ['No external IP; OS Login', 'and a key of its own'], t['vpc'])
    node(C3, DNS_Y, 'Cloud DNS private zone', ['gcp.databricks.com names', "point to the endpoint's IP"], t['vpc'])
    node(C2, R3, 'Inbound PSC endpoint', ['A private IP in the', 'transit VPC'], t['vpc'])
    node(C2, R4, 'Databricks workspace', ['Web app and REST API, through', 'the front-end attachment'], t['dbx'])

    mid = NODE_H // 2
    cx = C3 + NODE_W / 2
    ex = C2 + NODE_W / 2
    gap1 = (R1 + NODE_H + ZBOT + R2 - ZTOP) / 2
    gap2 = (R2 + NODE_H + ZBOT + R3 - ZTOP) / 2
    arrow([(C1 + NODE_W, R1 + mid), (C2 - 4, R1 + mid)], 'SOCKS5', (C1 + NODE_W + C2) / 2, R1 + mid - 9)
    arrow([(C2 + NODE_W, R1 + mid), (C3 - 4, R1 + mid)], 'SSH', (C2 + NODE_W + C3) / 2, R1 + mid - 9)
    arrow([(cx, R1 + NODE_H), (cx, R2 - 4)], 'HTTPS over the internet', cx - 14, gap1 + 4.5, 'end')
    arrow([(cx, R2 + NODE_H), (cx, R3 - 4)],
          f'TCP 22 from <tspan font-family="{MONO}" font-size="12">35.235.240.0/20</tspan>',
          cx - 14, gap2 + 4.5, 'end', raw=True)
    arrow([(cx, R3 + NODE_H), (cx, DNS_Y - 4)], 'looks up the names', cx + 14, (R3 + NODE_H + DNS_Y) / 2 + 4.5,
          'start', kind='lookup')
    arrow([(C3, R3 + mid), (C2 + NODE_W + 4, R3 + mid)], 'HTTPS', (C2 + NODE_W + C3) / 2, R3 + mid - 9)
    gap3 = (DNS_Y + NODE_H + ZBOT + R4 - ZTOP) / 2
    arrow([(ex, R3 + NODE_H), (ex, R4 - 4)], 'Private Service Connect', ex + 14, gap3 + 4.5, 'start')

    # Notes and legend, in the left column
    nx, ny = C1, R2 - 20
    a(f'<text x="{nx}" y="{ny + 14}" font-size="13" font-weight="600" fill="{t["title"]}">Good to know</text>')
    notes = [
        ["Chrome's HTTPS runs end to end", 'to the workspace, inside SSH,', "inside IAP's TLS."],
        ['Nothing waits on the internet: the', 'VM has no external IP, and port 22', "is open only to IAP's range."],
        ['In split mode, only the workspace', 'names use the tunnel; sign-in', 'goes directly.'],
    ]
    y = ny + 44
    for block in notes:
        a(f'<circle cx="{nx + 4}" cy="{y - 4}" r="3" fill="{t["text"]}"/>')
        for i, line in enumerate(block):
            a(f'<text x="{nx + 16}" y="{y + i * 18}" font-size="13" fill="{t["text"]}">{escape(line)}</text>')
        y += len(block) * 18 + 18
    y += 6
    a(f'<line x1="{nx}" y1="{y}" x2="{nx + 34}" y2="{y}" stroke="{t["path"]}" stroke-width="2" '
      f'marker-end="url(#arrow-path)"/>')
    a(f'<text x="{nx + 46}" y="{y + 4.5}" font-size="12.5" fill="{t["text"]}">Traffic</text>')
    y += 26
    a(f'<line x1="{nx}" y1="{y}" x2="{nx + 34}" y2="{y}" stroke="{t["lookup"]}" stroke-width="2" '
      f'stroke-dasharray="5 4" marker-end="url(#arrow-lookup)"/>')
    a(f'<text x="{nx + 46}" y="{y + 4.5}" font-size="12.5" fill="{t["text"]}">Name lookup</text>')

    a('</g></svg>')
    return '\n'.join(o) + '\n'


for name, suffix in (('light', ''), ('dark', '-dark')):
    with open(f'{OUT}/how-it-works{suffix}.svg', 'w', encoding='ascii', errors='xmlcharrefreplace',
              newline='\n') as f:
        f.write(draw(THEMES[name]))
print('written')

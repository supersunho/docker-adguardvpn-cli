#!/usr/bin/env python3
"""Hand-positioned SVG diagrams for README.md. Python 3 standard library only.

Maintaining README diagrams
---------------------------
render.py is the single design source; docs/images/*.svg are generated outputs.
Do not switch to Mermaid, Graphviz, or an automatic layout system without
maintainer approval.

Design rules:
- One concept per diagram; explain detailed branches, exceptions, and procedures
  in README prose. Keep the 760-unit viewBox width and identical heights for both
  themes.
- PALETTES defines light/dark colors: green for normal/allowed, red for
  blocks/failures, amber for waiting/recovery, neutral for ordinary components.
  Convey meaning through labels or icons as well as color.
- Reuse card() (11-unit corners, 19-unit titles, 15-unit subtitles), panel()
  (15-unit corners and group labels), the system sans-serif stack, and short
  straight or orthogonal path() connectors. Use arrowheads for direction and
  dashed lines only for paths that need to be distinguished.
- Update README prose alongside diagrams whenever behavior, env defaults, or
  platform scope changes.

Diagram functions (registered in DIAGRAMS):
- architecture(): Architecture
- modes(): TUN and SOCKS5
- startup(): Startup and authentication
- oauth(): OAuth retry
- firewall(): Preventive firewall
- lifecycle(): Workload lifecycle
- dns(): DNS protection
- leak(): Leak protection
- reconnect(): Smart Reconnect
- identity(): Persistent identity

Steps to update or add a diagram:
1. Edit the matching function above, or add a function returning an SVG with a
   title and description and register a unique slug in DIAGRAMS.
2. Run `python3 docs/diagrams/render.py` and commit both render.py and all
   regenerated docs/images/*.svg together.
3. Embed new diagrams in README.md using a center-aligned <p> wrapping a
   <picture> element: dark source ending in `-dark.svg` first, light source
   ending in `.svg` second, then a fallback <img> with relative path, descriptive
   alt text, and width="760" (copy an existing README diagram block).
4. Run `python3 docs/diagrams/validate.py` (also enforced by visual-docs.yml)
   and check the rendered images on GitHub in light and dark modes.
"""
from pathlib import Path
from html import escape
from math import atan2, sin, cos
OUT=Path(__file__).resolve().parents[1]/'images'
OUT.mkdir(exist_ok=True)
PALETTES={
'light':dict(bg='#ffffff',panel='#f6f8fa',card='#ffffff',line='#d0d7de',text='#1f2328',muted='#57606a',wire='#768390',green='#176f40',greenbg='#e9f6ee',greenline='#9bc9ab',red='#b42335',redbg='#fff0f0',redline='#edb0b7',amber='#875a0b',amberbg='#fff6e1',amberline='#e1c27d'),
'dark':dict(bg='#0d1117',panel='#161b22',card='#0d1117',line='#30363d',text='#e6edf3',muted='#a4afbd',wire='#8492a3',green='#6bda91',greenbg='#142b21',greenline='#326c48',red='#ff939f',redbg='#321e25',redline='#79414c',amber='#efc66f',amberbg='#30291b',amberline='#725b2f')}
ICONS={
'box':'M12 3 3 8v8l9 5 9-5V8l-9-5ZM3 8l9 5 9-5M12 13v8M7.5 5.5l9 5',
'shield':'M12 3 21 7v5c0 5-4 8-9 10-5-2-9-5-9-10V7l9-4ZM8 12l3 3 5-6',
'globe':'M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0ZM2 12h20M12 2c-6 6-6 14 0 20M12 2c6 6 6 14 0 20',
'network':'M12 3v7M5 14v-4h14v4M9 3h6v6H9zM2 14h6v6H2zM16 14h6v6h-6z',
'proxy':'M3 7h17m-4-4 4 4-4 4M21 17H4m4-4-4 4 4 4',
'lock':'M6 10V7a6 6 0 0 1 12 0v3M4 10h16v11H4zM12 14v3',
'key':'M14 9a5 5 0 1 1-5-5 5 5 0 0 1 5 5Zm-1 4 8 8m-4-4 3-3',
'check':'M4 12l5 5L20 6','stop':'M7 7h10v10H7zM22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0',
'refresh':'M20 9a8 8 0 0 0-14-3L3 9m0-6v6h6M4 15a8 8 0 0 0 14 3l3-3m0 6v-6h-6',
'db':'M21 5c0 2-4 4-9 4S3 7 3 5s4-4 9-4 9 2 9 4ZM3 5v14c0 2 4 4 9 4s9-2 9-4V5M3 12c0 2 4 4 9 4s9-2 9-4',
'clock':'M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0ZM12 6v6l4 3',
'eye':'M2 12s4-7 10-7 10 7 10 7-4 7-10 7-10-7-10-7ZM15 12a3 3 0 1 1-6 0 3 3 0 0 1 6 0',
'dns':'M4 4h16v6H4zM4 14h16v6H4zM7 7h1M7 17h1M11 7h5M11 17h5',
'route':'M4 4h5v5H4zM15 15h5v5h-5zM9 6h6a4 4 0 0 1 0 8h-6a4 4 0 0 0 0 8h3',
'user':'M16 7a4 4 0 1 1-8 0 4 4 0 0 1 8 0ZM4 21v-2a8 8 0 0 1 16 0v2',
'alert':'M12 3 2 21h20L12 3ZM12 9v5M12 17v1',
'power':'M12 2v10M6 5a9 9 0 1 0 12 0',
'file':'M5 3h10l4 4v14H5zM15 3v5h4M8 12h8M8 16h8',
'play':'M7 4v16l13-8L7 4Z',
'link':'M10 8l3-3a5 5 0 0 1 7 7l-3 3M14 16l-3 3a5 5 0 0 1-7-7l3-3M8 16l8-8',
}
class SVG:
 def __init__(self,h,theme,title,desc):
  self.h=h; self.p=PALETTES[theme]; self.title=title; self.desc=desc; self.a=[]
 def c(self,k): return self.p.get(k,k)
 def rect(self,x,y,w,h,fill='card',stroke='line',r=12,dash=None):
  self.a.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{self.c(fill)}" stroke="{self.c(stroke)}" stroke-width="1.4"'+(f' stroke-dasharray="{dash}"' if dash else '')+'/>')
 def text(self,x,y,s,size=18,weight=400,color='text',anchor='start',mono=False):
  self.a.append(f'<text x="{x}" y="{y}" font-size="{size}" font-weight="{weight}" text-anchor="{anchor}" fill="{self.c(color)}"'+(' font-family="ui-monospace, Menlo, Consolas, monospace"' if mono else '')+f'>{escape(s)}</text>')
 def path(self,points,color='wire',arrow=True,dash=False):
  d='M'+' L'.join(f'{x} {y}' for x,y in points)
  col=self.c(color); self.a.append(f'<path d="{d}" stroke="{col}" stroke-width="1.9" fill="none" stroke-linecap="round" stroke-linejoin="round"'+(' stroke-dasharray="5 5"' if dash else '')+'/>')
  if arrow:
   x,y=points[-1]; xx,yy=points[-2]; a=atan2(y-yy,x-xx); b=8
   self.a.append(f'<path d="M{x-b*cos(a)+4.5*sin(a):.2f} {y-b*sin(a)-4.5*cos(a):.2f} L{x} {y} L{x-b*cos(a)-4.5*sin(a):.2f} {y-b*sin(a)+4.5*cos(a):.2f}" stroke="{col}" stroke-width="1.9" fill="none" stroke-linecap="round" stroke-linejoin="round"/>')
 def icon(self,x,y,name,color='muted',size=24):
  self.a.append(f'<g transform="translate({x} {y}) scale({size/24})" fill="none" stroke="{self.c(color)}" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"><path d="{ICONS[name]}"/></g>')
 def panel(self,x,y,w,h,label):
  self.rect(x,y,w,h,'panel','line',15)
  self.text(x+18,y+26,label,15,600,'muted')
 def card(self,x,y,w,h,title,sub='',icon=None,tone='neutral',center=False):
  fill,stroke,fg=('card','line','text') if tone=='neutral' else (tone+'bg',tone+'line',tone)
  self.rect(x,y,w,h,fill,stroke,11)
  if center:
   if icon:self.icon(x+w/2-12,y+11,icon,fg)
   self.text(x+w/2,y+(49 if icon else (h/2+6 if not sub else h/2-3)),title,19,600,fg,'middle')
   if sub:self.text(x+w/2,y+(70 if icon else h/2+19),sub,15,400,'muted','middle')
  else:
   tx=x+16
   if icon:
    self.icon(x+16,y+(h-26)/2,icon,fg,26);tx=x+54
   self.text(tx,y+(h/2+6 if not sub else h/2-3),title,19,600,fg)
   if sub:self.text(tx,y+h/2+19,sub,15,400,'muted')
 def note(self,y,s,color='muted'): self.text(380,y,s,15,400,color,'middle')
 def header(self,title,sub):
  self.text(20,30,title,23,650); self.text(20,52,sub,16,400,'muted')
 def save(self,path):
  root=f'<svg xmlns="http://www.w3.org/2000/svg" width="760" height="{self.h}" viewBox="0 0 760 {self.h}" role="img" aria-labelledby="title desc"><title id="title">{escape(self.title)}</title><desc id="desc">{escape(self.desc)}</desc><g font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif">'
  path.write_text(root+'\n'+'\n'.join(self.a)+'\n</g></svg>\n')

def architecture(t):
 s=SVG(470,t,'Docker VPN architecture','Separate workloads share a network namespace with the trusted VPN gateway. The selected connection mode reaches the VPN server and internet. Optional protections and recovery are gateway features.')
 s.panel(12,12,736,335,'DOCKER  /  SHARED NETWORK NAMESPACE')
 for x,tx in [(30,'qBittorrent'),(268,'Application'),(506,'Service')]:
  s.card(x,54,224,56,tx,icon='box')
  s.path([(x+112,110),(x+112,124),(380,124)],arrow=False)
 s.path([(380,124),(380,142)])
 s.rect(30,142,700,190,'greenbg','greenline',14)
 s.icon(48,154,'shield','green',28);s.text(86,176,'AdGuard VPN Gateway',24,650)
 s.text(710,173,'ONE MODE AT A TIME',13,600,'green','end')
 s.card(48,192,321,48,'TUN',icon='network');s.card(391,192,321,48,'SOCKS5',icon='proxy')
 for x,y,tx,sub in [(48,250,'Reactive kill switch','Default on'),(391,250,'Preventive firewall','Optional'),(48,290,'DNS protection','With firewall'),(391,290,'Smart Reconnect','Optional')]:
  s.icon(x+3,y+2,'check','green',20);s.text(x+30,y+17,tx,17,600);s.text(x+30,y+34,sub,14,400,'muted')
 s.path([(380,332),(380,363),(205,363),(205,380)],'green');s.text(396,363,'Encrypted tunnel',15,500,'green')
 s.card(30,380,350,66,'AdGuard VPN server',icon='lock',tone='green')
 s.path([(380,413),(441,413)],'green');s.card(445,380,285,66,'Internet',icon='globe')
 return s

def modes(t):
 s=SVG(458,t,'TUN versus SOCKS5','TUN AUTO routes applications transparently. SOCKS requires an explicit proxy in the shared namespace.')
 for x,title,subtitle,steps,foot in [(12,'TUN','Transparent routing',[('Application','No proxy settings','box'),('Shared namespace','AUTO routing','network'),('tun0','VPN tunnel interface','shield'),('VPN egress','Through AdGuard VPN','globe')],'No application proxy setup'),(390,'SOCKS5','Application-level proxy',[('Application','Proxy-aware client','box'),('Proxy settings','socks5h://127.0.0.1:1080','proxy'),('SOCKS5 listener','Inside shared namespace','shield'),('VPN egress','Through AdGuard VPN','globe')],'Explicit proxy setup required')]:
  s.panel(x,12,358,432,'CONNECTION MODE')
  s.text(x+18,67,title,28,650);s.text(x+18,89,subtitle,17,400,'muted')
  for i,(a,b,c) in enumerate(steps):
   y=107+i*74;s.card(x+16,y,326,58,a,b,c,'green' if i==2 else 'neutral')
   if i<3:s.path([(x+179,y+58),(x+179,y+74)],'green' if i>=1 else 'wire')
  s.icon(x+20,414,'check' if x==12 else 'proxy','green' if x==12 else 'muted',20);s.text(x+48,430,foot,16,600)
 return s

def startup(t):
 s=SVG(394,t,'Startup and authorization','Start gateway, install bootstrap if enabled, approve newest link if requested, connect VPN, then establish firewall readiness and admit workloads.')
 s.header('From startup to readiness','Device approval is conditional; firewall setup is optional.')
 for x,tx,sub,ico in [(20,'Start gateway','Docker Compose','play'),(270,'Device approval','If requested','key'),(520,'VPN connected','Selected mode','shield')]:s.card(x,83,220,84,tx,sub,ico,center=True,tone='green' if x==520 else 'neutral')
 s.path([(240,125),(270,125)]);s.path([(490,125),(520,125)])
 s.text(20,190,'If enabled: install bootstrap before authentication.',16,500,'muted')
 s.rect(12,215,736,163,'panel','line',15)
 s.text(30,243,'PREVENTIVE FIREWALL  /  OPTIONAL',15,600,'muted')
 s.card(30,260,328,70,'Policy + DNS','Refresh verified endpoints','shield','green')
 s.path([(358,295),(402,295)],'green');s.card(402,260,328,70,'Host admission','Start eligible workload','check','green')
 s.note(357,'Verify actual workload VPN egress and DNS separately.')
 return s

def oauth(t):
 s=SVG(388,t,'OAuth retries','Within the total budget, approve the displayed device link. After an early CLI exit, a valid code is kept and the same link is shown again; otherwise a new link is requested. Exhausted retries fail startup. Only explicit denials count toward the authentication reset.')
 s.header('Bounded OAuth retries','900 s startup budget by default • same link while its code is valid')
 s.card(20,80,330,66,'Device authorization','Open the link shown in the logs','key')
 s.path([(350,113),(410,113)],'green');s.card(410,80,330,66,'Login succeeds','Reapply managed CLI settings','check','green')
 s.path([(185,146),(185,172)],'amber')
 s.card(20,172,330,65,'Attempt fails','Check whether the code is still valid','alert','amber')
 s.path([(350,204),(410,204)],'amber');s.card(410,172,330,65,'Retry within budget','Keep a valid link or get a new one','refresh','amber')
 s.path([(185,237),(185,291)],'red');s.text(198,269,'If retries are exhausted',15,500,'red')
 s.text(575,264,'Return to device authorization',15,500,'amber','middle')
 s.card(20,291,720,66,'Startup fails','Only explicit denials count toward the authentication reset','stop','red')
 return s

def firewall(t):
 s=SVG(398,t,'Preventive firewall policy','Separate cgroups share a network namespace. Policy permits verified gateway endpoint traffic and authorized mode-specific paths and drops unauthorized egress, subject to documented exceptions.')
 s.panel(12,12,736,248,'SHARED NETWORK NAMESPACE  /  SEPARATE CGROUPS')
 s.card(30,55,335,76,'VPN gateway','Trusted gateway cgroup','shield','green')
 s.card(395,55,335,76,'Application workload','Separate, unprivileged cgroup','box')
 s.path([(197,131),(197,146),(380,146)],arrow=False);s.path([(562,131),(562,146),(380,146)],arrow=False);s.path([(380,146),(380,164)])
 s.rect(94,164,572,77,'card','line',11);s.icon(114,185,'lock','green',28);s.text(155,193,'nftables outbound policy',23,650);s.text(155,219,'Gateway cgroup + endpoint tuple  /  mode-specific paths',16,400,'muted')
 s.path([(380,241),(380,280),(197,280),(197,302)],'green');s.path([(380,280),(562,280),(562,302)],'red')
 s.card(30,302,335,68,'Allowed paths','VPN and approved exceptions','check','green')
 s.card(395,302,335,68,'Default DROP','Unauthorized direct egress','stop','red')
 s.note(390,'Conceptual policy • host and Docker daemon must be trusted.')
 return s

def lifecycle(t):
 s=SVG(410,t,'Workload admission and lifecycle','Start gateway, wait for local readiness and explicitly admit stopped workloads. Before restart stop workloads, after recreate recreate namespace reference and re-admit.')
 s.header('Start only after readiness','Host admission is an explicit operation, not an automatic workload scheduler.')
 for x,tx,sub,ico,tone in [(20,'Gateway starts','Admission closed','lock','amber'),(270,'Policy ready','VPN + local DNS','shield','green'),(520,'Admit workload','Host command','play','green')]:s.card(x,81,220,84,tx,sub,ico,tone,True)
 s.path([(240,123),(270,123)]);s.path([(490,123),(520,123)],'green')
 s.rect(12,190,736,182,'panel','line',15);s.text(30,218,'BEFORE RESTART OR RECREATE',15,600,'muted')
 for x,tx,sub,ico in [(30,'Stop workload','Before gateway','stop'),(272,'Restart / recreate','Refresh namespace*','refresh'),(514,'Re-admit','After readiness','check')]:s.card(x,234,216,84,tx,sub,ico,'green' if x==514 else 'neutral',True)
 s.path([(246,276),(272,276)]);s.path([(488,276),(514,276)],'green')
 s.text(30,345,'* Recreate the workload with the new gateway namespace after gateway recreate.',15,400,'muted')
 s.note(394,'Keep independent workload auto-start disabled.')
 return s

def dns(t):
 s=SVG(396,t,'DNS protection','With preventive firewall, workload TCP and UDP port 53 is redirected to local DNS service. DNS upstream uses selected VPN path and optional DoH.')
 s.card(20,14,720,60,'Workload DNS query','TCP / UDP port 53','box')
 s.path([(380,74),(380,94)]);s.card(20,94,720,60,'nftables redirect','Local DNS listeners','route')
 s.path([(380,154),(380,174)])
 s.card(20,174,720,60,'Local DNS proxy','Configured upstream path','dns')
 s.path([(380,234),(380,250),(197,250),(197,266)],'green');s.path([(380,250),(562,250),(562,266)],'green')
 s.card(30,266,335,60,'TUN path','Bind to VPN tunnel','network','green');s.card(395,266,335,60,'SOCKS path','Via local proxy','proxy','green')
 s.path([(197,326),(197,340),(380,340)],'green',False);s.path([(562,326),(562,340),(380,340)],'green',False);s.path([(380,340),(380,351)],'green')
 s.rect(128,351,504,36,'greenbg','greenline',9);s.text(380,375,'VPN-reachable DNS upstream • optional DoH',17,600,'green','middle')
 return s

def leak(t):
 s=SVG(322,t,'Reactive versus preventive protection','Conceptual timing. Reactive monitoring responds after detection; intact preventive rules deny unauthorized direct egress before detection. No timing guarantee.')
 for y,title,sub,col,label in [(12,'Reactive kill switch','Monitor and respond after detection','red','Potential exposure window'),(170,'Preventive firewall','Enforce outbound policy before detection','green','Unauthorized direct egress denied')]:
  s.rect(12,y,736,140,'panel','line',15);s.icon(30,y+13,'eye' if col=='red' else 'shield', 'muted',24);s.text(64,y+32,title,21,650);s.text(30,y+55,sub,16,400,'muted')
  s.rect(250,y+72,246,24,col+'bg','none',4)
  s.path([(48,y+84),(712,y+84)],'wire',False)
  for x,lab,cc in [(48,'Connected','green'),(250,'VPN failure','red'),(496,'Detected','amber'),(712,'Response','wire')]:
   s.a.append(f'<circle cx="{x}" cy="{y+84}" r="5" fill="{s.c(cc)}"/>');s.text(x,y+111,lab,15,600,'muted','start' if x==48 else 'end' if x==712 else 'middle')
  s.text(373,y+133,label,16,600,col,'middle')
 return s

def reconnect(t):
 s=SVG(484,t,'Smart Reconnect and Failover','On transient service disconnect, exit if disabled; otherwise quarantine if firewall enabled, retry configured location, optionally fastest fallback, and restore readiness if successful. Budget exhaustion or recovery failure exits.')
 s.card(20,12,720,60,'VPN connected','Runtime monitoring','shield','green');s.path([(380,72),(380,92)])
 s.card(20,92,720,60,'Transient service disconnect','Not a leak or integrity failure','alert','amber')
 s.path([(380,152),(380,168),(172,168),(172,191)]);s.path([(380,168),(555,168),(555,191)])
 s.panel(12,191,320,244,'AUTO RECONNECT OFF');s.card(30,235,284,64,'Exit gateway','Docker restart policy','power','red')
 s.text(30,326,'Default behavior',16,600);s.text(30,350,'No in-container recovery.',15,400,'muted')
 s.panel(350,191,398,244,'AUTO RECONNECT ON')
 s.text(366,242,'Quarantine if firewall is enabled',15,500,'muted')
 s.card(366,255,366,67,'Retry connection','Configured location; fastest if needed','refresh','amber')
 s.path([(549,322),(549,352)],'green');s.text(560,342,'On success',14,500,'green')
 s.card(366,352,366,67,'VPN restored','Restore policy + DNS if enabled','check','green')
 s.note(463,'Retry budget exhausted or recovery fails → exit gateway.','red')
 return s

def identity(t):
 s=SVG(300,t,'Persistent container identity','The saved effective MAC in persistent data is reapplied across gateway recreation. OAuth reuse is not guaranteed.')
 s.panel(12,12,358,146,'BEFORE RECREATE');s.panel(390,12,358,146,'AFTER RECREATE')
 s.card(30,54,322,84,'Gateway A','Effective MAC: 02:…:01','box','neutral',True);s.card(408,54,322,84,'Gateway B','Effective MAC: 02:…:01','box','green',True)
 s.path([(191,158),(191,188)],'wire');s.path([(569,188),(569,158)],'green');s.text(207,180,'Save',15,500,'muted');s.text(585,180,'Restore',15,500,'green')
 s.card(30,188,700,72,'Persistent data volume','identity/mac  •  saved effective MAC address','db','green')
 s.note(287,'Preserves effective MAC, not guaranteed OAuth session reuse.')
 return s

DIAGRAMS={'architecture':architecture,'connection-modes':modes,'startup-authentication':startup,'oauth-retry':oauth,'firewall-policy':firewall,'workload-lifecycle':lifecycle,'dns-protection':dns,'leak-protection':leak,'smart-reconnect':reconnect,'persistent-identity':identity}
if __name__=='__main__':
 for name,fn in DIAGRAMS.items():
  for theme in PALETTES:
   fn(theme).save(OUT/(name+('-dark' if theme=='dark' else '')+'.svg'))
 print(f'Generated {len(DIAGRAMS)*2} SVGs in {OUT}')

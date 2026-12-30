#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Ejecutar como root.'; exit 1; }
[[ "$(hostname)" == stream.lexxradio.com || "$(hostname -s)" == stream ]] || { echo 'Este no parece ser el servidor de LEX RADIO.'; exit 1; }
ip -4 addr show | grep -q '46\.183\.118\.115/' || { echo 'IP inesperada; instalación detenida.'; exit 1; }
command -v python3 >/dev/null
command -v nginx >/dev/null
nginx -t
if [[ -e /etc/nginx/sites-enabled/lexradio-metadata && ! -L /etc/nginx/sites-enabled/lexradio-metadata ]]; then echo 'Sitio existente inesperado; no se modifica.'; exit 1; fi
if ! getent passwd lexmetadata >/dev/null; then useradd --system --home-dir /var/lib/lexradio --shell /usr/sbin/nologin lexmetadata; fi
install -d -m 755 /opt/lexradio
install -d -o lexmetadata -g lexmetadata -m 750 /var/lib/lexradio
install -d -m 700 /etc/lexradio
if [[ ! -s /etc/lexradio/metadata.env ]]; then
  umask 077
  printf 'LEX_TOKEN=%s\n' "$(python3 -c 'import secrets; print(secrets.token_urlsafe(32))')" >/etc/lexradio/metadata.env
  umask 022
fi
cat >/opt/lexradio/metadata.py <<'PY'
import hmac, json, os, re, sqlite3, time, unicodedata
from datetime import datetime, timezone, timedelta
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit, parse_qs
from zoneinfo import ZoneInfo
DB=os.environ.get('LEX_DB','/var/lib/lexradio/plays.sqlite3')
TOKEN=os.environ['LEX_TOKEN']
ORIGINS={'https://www.lexradio.com','https://lexradio.com','https://www.lexxradio.com','https://lexxradio.com'}
CR=ZoneInfo('America/Costa_Rica')
def connect():
    con=sqlite3.connect(DB, timeout=10)
    con.row_factory=sqlite3.Row
    return con
def init():
    with connect() as c:
        c.execute('PRAGMA journal_mode=WAL')
        c.execute('CREATE TABLE IF NOT EXISTS plays (id INTEGER PRIMARY KEY, ts INTEGER NOT NULL, artist TEXT NOT NULL, title TEXT NOT NULL, fulltitle TEXT NOT NULL, songkey TEXT NOT NULL, eligible INTEGER NOT NULL)')
        c.execute('CREATE INDEX IF NOT EXISTS plays_ts ON plays(ts)')
def clean(v): return ' '.join(unicodedata.normalize('NFC', str(v)).split())[:300]
def key(a,t): return (a.casefold()+'\x1f'+t.casefold())
def record(p, now=None):
    now=int(time.time()) if now is None else now
    a,t=clean(p.get('artist','')),clean(p.get('title',''))
    f=clean(p.get('casttitle','')) or (a+' - '+t if a and t else t or a)
    if not f: raise ValueError('empty track')
    if not a and ' - ' in f: a,t=map(clean,f.split(' - ',1))
    if not t: t=f
    typ=clean(p.get('filetype','')).casefold()
    try: dur=int(float(p.get('duration',0)))
    except (TypeError,ValueError): dur=0
    excluded=bool(re.search(r'jingle|sweeper|liner|promo|advert|publicidad|cuña|spot|station.?id|identifica|comercial|voice.?track|noticia|news',typ))
    eligible=bool(a and t and dur>=60 and not excluded)
    k=key(a,t)
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        last=c.execute('SELECT ts,songkey FROM plays ORDER BY id DESC LIMIT 1').fetchone()
        if last and last['songkey']==k and now-last['ts']<45: return False
        c.execute('INSERT INTO plays(ts,artist,title,fulltitle,songkey,eligible) VALUES(?,?,?,?,?,?)',(now,a,t,f,k,int(eligible)))
        c.execute('DELETE FROM plays WHERE ts<?',(now-45*86400,))
    return True
def latest():
    with connect() as c:
        row=c.execute('SELECT * FROM plays ORDER BY id DESC LIMIT 1').fetchone()
    if not row: return {'artist':'','title':'','fullTitle':'','updatedAt':None}
    return {'artist':row['artist'],'title':row['title'],'fullTitle':row['fulltitle'],'updatedAt':datetime.fromtimestamp(row['ts'],timezone.utc).isoformat()}
def ranked(c,start,end):
    return c.execute('SELECT songkey,artist,title,COUNT(*) AS n FROM plays WHERE eligible=1 AND ts>=? AND ts<? GROUP BY songkey ORDER BY n DESC,songkey ASC LIMIT 10',(start,end)).fetchall()
def top10(now=None):
    now=int(time.time()) if now is None else now
    # Use rolling seven-day periods. Current values computed from real events.
    cut=now-7*86400
    with connect() as c:
        current=ranked(c,cut,now+1)
        previous={r['songkey']:i for i,r in enumerate(ranked(c,cut-7*86400,cut),1)}
        earliest=c.execute('SELECT MIN(ts) FROM plays WHERE eligible=1').fetchone()[0]
    songs=[]
    for i,r in enumerate(current,1):
        old=previous.get(r['songkey'])
        trend='new' if old is None else 'up' if old>i else 'down' if old<i else 'same'
        songs.append({'posicion':i,'artista':r['artist'],'cancion':r['title'],'tendencia':trend,'reproducciones':r['n']})
    fmt=lambda x:datetime.fromtimestamp(x,CR).strftime('%d/%m/%Y')
    return {'semanaDel':fmt(cut)+' al '+fmt(now),'updatedAt':datetime.fromtimestamp(now,timezone.utc).isoformat(),'recopilando':earliest is None or earliest>cut,'canciones':songs}
class Handler(BaseHTTPRequestHandler):
    def log_message(self,*args): pass
    def output(self,status,obj):
        body=json.dumps(obj,ensure_ascii=False).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type','application/json; charset=utf-8')
        self.send_header('Content-Length',str(len(body)))
        self.send_header('Cache-Control','no-store')
        origin=self.headers.get('Origin')
        if origin in ORIGINS:
            self.send_header('Access-Control-Allow-Origin',origin)
            self.send_header('Vary','Origin')
        self.end_headers()
        self.wfile.write(body)
    def handle_request(self,post=False):
        try:
            u=urlsplit(self.path)
            if u.path=='/health' and not post: return self.output(200,{'status':'ok'})
            if u.path=='/nowplaying' and not post: return self.output(200,latest())
            if u.path=='/top10' and not post: return self.output(200,top10())
            if u.path!='/update': return self.output(404,{'error':'not found'})
            p={k:v[-1] for k,v in parse_qs(u.query,keep_blank_values=True,max_num_fields=30).items()}
            if post:
                n=int(self.headers.get('Content-Length','0'))
                if n<0 or n>16384: return self.output(413,{'error':'request too large'})
                payload=self.rfile.read(n).decode('utf-8')
                if self.headers.get('Content-Type','').startswith('application/json'): p.update(json.loads(payload))
                else: p.update({k:v[-1] for k,v in parse_qs(payload,keep_blank_values=True,max_num_fields=30).items()})
            auth=self.headers.get('Authorization','')
            candidate=auth[7:] if auth.startswith('Bearer ') else str(p.get('token',''))
            if not hmac.compare_digest(candidate.encode(),TOKEN.encode()): return self.output(401,{'error':'unauthorized'})
            new=record(p)
            return self.output(200,{'ok':True,'recorded':new})
        except (ValueError,TypeError,UnicodeError): return self.output(400,{'error':'invalid request'})
        except Exception: return self.output(500,{'error':'server error'})
    def do_GET(self): self.handle_request()
    def do_POST(self): self.handle_request(True)
if __name__=='__main__':
    init()
    ThreadingHTTPServer(('127.0.0.1',8787),Handler).serve_forever()
PY
chmod 644 /opt/lexradio/metadata.py
cat >/etc/systemd/system/lexradio-metadata.service <<'UNIT'
[Unit]
Description=LEX Radio metadata and play history
After=network.target
[Service]
User=lexmetadata
Group=lexmetadata
EnvironmentFile=/etc/lexradio/metadata.env
ExecStart=/usr/bin/python3 /opt/lexradio/metadata.py
Restart=on-failure
RestartSec=3
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ReadWritePaths=/var/lib/lexradio
UMask=0027
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable --now lexradio-metadata.service
systemctl restart lexradio-metadata.service
for i in {1..15}; do curl -fsS http://127.0.0.1:8787/health && break; sleep 1; done
curl -fsS http://127.0.0.1:8787/health >/dev/null
if [[ -e /etc/nginx/sites-available/lexradio-metadata ]]; then
  echo 'Configuración de Nginx ya existe; se conserva.'
else
  cat >/etc/nginx/sites-available/lexradio-metadata <<'NGINX'
server {
    listen 80;
    listen [::]:80;
    server_name stream.lexxradio.com stream.lexradio.com;
    location = /health { proxy_pass http://127.0.0.1:8787; }
    location = /nowplaying { proxy_pass http://127.0.0.1:8787; }
    location = /top10 { proxy_pass http://127.0.0.1:8787; }
    location = /update {
        access_log off;
        error_log /dev/null crit;
        if ($scheme != https) { return 426; }
        client_max_body_size 16k;
        proxy_pass http://127.0.0.1:8787;
    }
    location = /live {
        proxy_pass http://127.0.0.1:8000/live;
        proxy_buffering off;
        proxy_read_timeout 3600s;
    }
    location / { return 404; }
}
NGINX
fi
ln -sfn /etc/nginx/sites-available/lexradio-metadata /etc/nginx/sites-enabled/lexradio-metadata
if ! nginx -t; then
    rm -f /etc/nginx/sites-enabled/lexradio-metadata
    echo 'Nginx no se recargó. Se conservó la configuración activa.'
    exit 1
fi
systemctl reload nginx
curl -fsS -H 'Host: stream.lexxradio.com' http://127.0.0.1/health
echo
echo 'LEX Radio: receptor instalado y activo. Falta DNS, HTTPS y conexión RadioBOSS.'
echo 'No se modificó Icecast ni Zeno. Todavía no compartir el token.'

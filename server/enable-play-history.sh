#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -eq 0 ]] || exit 1
[[ -f /opt/lexradio/metadata.py && -s /etc/lexradio/metadata.env ]] || { echo 'Falta el receptor de metadatos.'; exit 1; }
cat >/opt/lexradio/history_monitor.py <<'PY'
"""Record observed Icecast track transitions, without touching the audio."""
import json, os, re, time
from pathlib import Path
from metadata import icecast_nowplaying, key, record, connect, init
STATE=Path(os.environ.get('LEX_MONITOR_STATE','/var/lib/lexradio/monitor.json'))
EXCLUDE=re.compile(r'\b(jingle|sweeper|liner|promo|promoción|publicidad|comercial|cuña|spot|station id|identificación|voice track|noticias|news|especial|programa|podcast|interlude|radio ident)\b',re.I)
def read_state():
    try: return json.loads(STATE.read_text())
    except (OSError,ValueError): return {}
def save_state(s):
    tmp=STATE.with_suffix('.tmp')
    tmp.write_text(json.dumps(s,ensure_ascii=False))
    os.replace(tmp,STATE)
def step(track, now, s):
    if not track or not track.get('artist') or not track.get('title'):
        if s and now-s.get('seen',now)>35:
            save_state({})
            return {}
        return s
    artist,title=track['artist'],track['title']
    k=key(artist,title)
    if s.get('key')!=k or now-s.get('seen',now)>35:
        s={'key':k,'first':now,'seen':now,'counted':False}
        save_state(s)
        return s
    s['seen']=now
    if not s.get('counted') and now-s['first']>=60:
        if not EXCLUDE.search(artist+' '+title):
            # A RadioBOSS notification for this play may already exist.
            with connect() as c:
                found=c.execute('SELECT 1 FROM plays WHERE songkey=? AND ts>=? AND ts<=? AND eligible=1 LIMIT 1',(k,s['first']-15,now)).fetchone()
            if not found:
                record({'artist':artist,'title':title,'casttitle':track.get('fullTitle',''),'duration':now-s['first'],'filetype':'Music'},now)
        s['counted']=True
        save_state(s)
    else:
        save_state(s)
    return s
def main():
    init()
    s=read_state()
    while True:
        try:
            s=step(icecast_nowplaying(),int(time.time()),s)
        except Exception as exc:
            print('Monitor:',type(exc).__name__,flush=True)
        time.sleep(10)
if __name__=='__main__':
    main()
PY
chmod 644 /opt/lexradio/history_monitor.py
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
LEX_TOKEN=local-test-only LEX_DB="$T/test.sqlite" LEX_MONITOR_STATE="$T/test.json" PYTHONPATH=/opt/lexradio python3 - <<'PY'
import history_monitor as m
from metadata import init, top10, record
init()
s={}
a={'artist':'Example Artist A','title':'Example Track A'}
b={'artist':'Example Artist B','title':'Example Track B'}
p={'artist':'Example Station','title':'Promo'}
t=100000
s=m.step(a,t,s)
for i in range(10,80,10): s=m.step(a,t+i,s)
assert top10(t+80)['canciones'][0]['reproducciones']==1
s=m.step(b,t+90,s)
record({'artist':b['artist'],'title':b['title'],'duration':180,'filetype':'Music'},t+91)
for i in range(100,170,10): s=m.step(b,t+i,s)
assert len(top10(t+170)['canciones'])==2
assert all(x['reproducciones']==1 for x in top10(t+170)['canciones'])
s=m.step(p,t+180,s)
for i in range(190,260,10): s=m.step(p,t+i,s)
assert len(top10(t+260)['canciones'])==2
print('Pruebas correctas: cambios reales, duplicados y exclusión de promociones.')
PY
cat >/etc/systemd/system/lexradio-history.service <<'UNIT'
[Unit]
Description=LEX Radio automatic Icecast play history
After=network.target icecast2.service lexradio-metadata.service
[Service]
User=lexmetadata
Group=lexmetadata
EnvironmentFile=/etc/lexradio/metadata.env
ExecStart=/usr/bin/python3 /opt/lexradio/history_monitor.py
Restart=on-failure
RestartSec=5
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
systemctl enable --now lexradio-history
systemctl restart lexradio-history
sleep 2
systemctl is-active lexradio-history
echo 'Historial automático iniciado. Cada canción identificada se registra después de 60 segundos estables.'
curl -fsS https://stream.lexradio.com/top10
echo
echo 'Audio, encoder y Icecast no modificados.'

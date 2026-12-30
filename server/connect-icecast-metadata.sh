#!/usr/bin/env bash
set -euo pipefail
[[ $EUID -eq 0 ]] || exit 1
F=/opt/lexradio/metadata.py
[[ -f "$F" ]] || { echo 'Receptor de metadatos no encontrado.'; exit 1; }
BACKUP="$F.before-icecast-$(date +%s)"
cp -a "$F" "$BACKUP"
python3 - <<'PY'
from pathlib import Path
p=Path('/opt/lexradio/metadata.py')
s=p.read_text()
if 'def icecast_nowplaying():' in s:
    print('Integración Icecast ya instalada.')
else:
    start=s.index('def latest():')
    end=s.index('def ranked(',start)
    s=s[:start]+'''def icecast_nowplaying():
    try:
        from urllib.request import urlopen
        with urlopen('http://127.0.0.1:8000/status-json.xsl',timeout=2) as response:
            stats=json.load(response).get('icestats',{})
        sources=stats.get('source',[])
        if isinstance(sources,dict): sources=[sources]
        for source in sources:
            if not isinstance(source,dict): continue
            if urlsplit(str(source.get('listenurl',''))).path.rstrip('/')!='/live': continue
            artist=clean(source.get('artist','') or '')
            title=clean(source.get('title','') or '')
            if not title: continue
            if not artist and ' - ' in title:
                artist,title=map(clean,title.split(' - ',1))
            elif artist and title.casefold().startswith((artist+' - ').casefold()):
                title=title[len(artist)+3:]
            full=(artist+' - '+title) if artist else title
            return {'artist':artist,'title':title,'fullTitle':full,'updatedAt':datetime.now(timezone.utc).isoformat(),'source':'icecast'}
    except Exception:
        pass
    return None
def latest():
    live=icecast_nowplaying()
    if live: return live
    with connect() as c:
        row=c.execute('SELECT * FROM plays ORDER BY id DESC LIMIT 1').fetchone()
    if not row or int(time.time())-row['ts']>900:
        return {'artist':'','title':'','fullTitle':'','updatedAt':None}
    return {'artist':row['artist'],'title':row['title'],'fullTitle':row['fulltitle'],'updatedAt':datetime.fromtimestamp(row['ts'],timezone.utc).isoformat(),'source':'radioboss'}
'''+s[end:]
    compile(s,str(p),'exec')
    p.write_text(s)
    print('Receptor conectado a metadatos de Icecast.')
PY
systemctl restart lexradio-metadata
for i in {1..10}; do if curl -fsS http://127.0.0.1:8787/health >/dev/null 2>&1; then break; fi; sleep 1; done
if ! curl -fsS http://127.0.0.1:8787/health >/dev/null; then
    cp -a "$BACKUP" "$F"
    systemctl restart lexradio-metadata
    echo 'Se restauró la versión anterior.'
    exit 1
fi
echo 'Metadatos en HTTPS:'
curl -fsS https://stream.lexradio.com/nowplaying
echo
echo 'Audio de Zeno e Icecast no modificados.'

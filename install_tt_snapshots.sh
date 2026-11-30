#!/usr/bin/env bash
# ============================================================================
#  TaruTek camera snapshots - one-step installer for the site Pi (proxy + nginx)
#
#  What it does
#   1. Installs the snapshot service (tt_snapd) that copies, for each camera,
#      the newest <camera>.<datetime>.png and <camera>.prev.png from
#      /var/lib/zabbix/camsnaps into <web root>/camsnaps (two pictures per camera,
#      old copies overwritten). /var/lib/zabbix is only read, never changed.
#   2. Adds /camsnaps/ to nginx: site network only, pictures only for users
#      signed in to the TaruTek Observability View.
#   3. Tests everything and prints a summary.
#  It does not touch the Observability View page (index.html) or any other web file.
#
#  Usage:   sudo bash install_tt_snapshots.sh              install / update
#           sudo bash install_tt_snapshots.sh --uninstall  remove
#  Options by environment: WEBROOT=/var/www/tarutek SRC=/var/lib/zabbix/camsnaps PORT=8091
# ============================================================================
set -uo pipefail

WEBROOT="${WEBROOT:-/var/www/tarutek}"
SRC="${SRC:-/var/lib/zabbix/camsnaps}"
PORT="${PORT:-8091}"
DST="$WEBROOT/camsnaps"
BIN=/usr/local/bin/tt_snapd.py
UNIT=/etc/systemd/system/tt-snapd.service
SNIP=/etc/nginx/snippets/tarutek-camsnaps.conf
STAMP=$(date +%Y%m%d-%H%M%S)
MODE=install
case "${1:-}" in
  --uninstall) MODE=uninstall ;; "" ) ;;
  *) echo "Unknown option: $1"; exit 2 ;;
esac

G='\033[1;32m'; Y='\033[1;33m'; R='\033[1;31m'; N='\033[0m'
ok(){ echo -e "${G}  ✔${N} $*"; }
warn(){ echo -e "${Y}  !${N} $*"; }
die(){ echo -e "${R}  ✖ $*${N}"; exit 1; }
step(){ echo -e "\n${G}== $* ==${N}"; }

[ "$(id -u)" -eq 0 ] || die "Please run with sudo:  sudo bash $0"

# ---------------------------------------------------------------- uninstall
if [ "$MODE" = uninstall ]; then
  step "Removing TaruTek camera snapshots"
  systemctl disable --now tt-snapd 2>/dev/null; rm -f "$UNIT" "$BIN"; systemctl daemon-reload
  for f in $(grep -rl "tarutek-camsnaps.conf" /etc/nginx/ 2>/dev/null); do cp -a "$f" "$f.bak-$STAMP"; sed -i '/tarutek-camsnaps.conf/d' "$f"; done
  rm -f "$SNIP"; nginx -t >/dev/null 2>&1 && systemctl reload nginx
  rm -rf "$DST"
  ok "Removed service, nginx rule and $DST"; exit 0
fi

# ---------------------------------------------------------------- checks
step "Checking this device"
command -v python3 >/dev/null || die "python3 is not installed (sudo apt install python3)"
command -v nginx   >/dev/null || die "nginx is not installed"
command -v systemctl >/dev/null || die "systemd is required"
id zabbix >/dev/null 2>&1 || die "user 'zabbix' not found - is the TaruTek proxy installed here?"
[ -d "$SRC" ] && ok "Snapshot folder found: $SRC ($(ls "$SRC" 2>/dev/null | wc -l) files)" || warn "$SRC does not exist yet - the service will pick it up once the camera check creates it"
if ss -ltn 2>/dev/null | grep -q ":$PORT " && ! systemctl is-active --quiet tt-snapd; then die "port $PORT is already used by another program - run again with PORT=<free port>"; fi
ok "python3, nginx, systemd and user zabbix present"

# find the nginx file that serves the web root
CONF=""
for f in $(grep -RlE "^[[:space:]]*root[[:space:]]+${WEBROOT}/?;" /etc/nginx/sites-enabled /etc/nginx/conf.d /etc/nginx/nginx.conf 2>/dev/null | grep -v "\.bak-"); do CONF=$(readlink -f "$f"); break; done
if [ -z "$CONF" ]; then
  if [ -f /etc/nginx/sites-enabled/default ]; then
    CONF=$(readlink -f /etc/nginx/sites-enabled/default)
    WR=$(grep -m1 -E "^[[:space:]]*root[[:space:]]" "$CONF" | awk '{print $2}' | tr -d ';')
    warn "No nginx site with 'root $WEBROOT' - using $CONF (root ${WR:-unknown})"
    [ -n "$WR" ] && [ "$WR" != "$WEBROOT" ] && { WEBROOT="$WR"; DST="$WEBROOT/camsnaps"; warn "Using web root $WEBROOT"; }
  else die "Could not find the nginx site that serves $WEBROOT. Run again with WEBROOT=<your web root>"; fi
fi
ok "nginx site file: $CONF"
mkdir -p "$WEBROOT"

# ---------------------------------------------------------------- service
step "Installing the snapshot service"
cat > "$BIN" <<'EOF_TT_PY'
#!/usr/bin/env python3
"""
tt_snapd.py - TaruTek camera snapshot service for the site proxy (Raspberry Pi).

1. Sync (every 30 s): for each camera in SRC (/var/lib/zabbix/camsnaps) it copies
     the newest <camera>.<datetime>.png  ->  DST/<camera>.cur.png
     <camera>.prev.png                   ->  DST/<camera>.prev.png
   overwriting the old copies, so DST (/var/www/tarutek/camsnaps) only ever holds two
   pictures per camera. The source folder is only read, never changed.

2. Serve (127.0.0.1:8091, behind nginx/Apache at /camsnaps/): a picture is given out only
   with a valid TaruTek sign-in (the token the Observability View already holds), and only
   for cameras that user is allowed to see in TaruTek. Nobody can open the files directly:
   DST is readable by the zabbix user only.

   GET /camsnaps/ping                     -> {"ok": true}   (no sign-in; used to detect the site network)
   GET /camsnaps/list                     -> {"cams": {"<camera>": {"cur": <unix>, "prev": <unix>}}}
   GET /camsnaps/img?cam=<camera>&w=cur   -> PNG   (w=prev for the previous picture)
   Header: Authorization: Bearer <TaruTek session or API token>
   CORS is open (token-protected), so the Observability View also works when opened from a
   computer on the site network with "Site TaruTek device" set to this Pi's address.

Runs as the zabbix user (it already owns SRC). Python 3 standard library only.
"""
import hashlib, json, os, re, shutil, ssl, threading, time, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

SRC = os.environ.get("TT_SNAP_SRC", "/var/lib/zabbix/camsnaps")
DST = os.environ.get("TT_SNAP_DST", "/var/www/tarutek/camsnaps")
API = os.environ.get("TT_API_URL", "https://ciq.tarutek.com/api_jsonrpc.php")
BIND = os.environ.get("TT_SNAP_BIND", "127.0.0.1")
PORT = int(os.environ.get("TT_SNAP_PORT", "8091"))
SYNC_SEC = int(os.environ.get("TT_SNAP_SYNC", "30"))
AUTH_TTL, DENY_TTL = 120, 30

PREV_RE = re.compile(r"^(?P<cam>.+)\.prev\.(?P<ext>png|jpe?g)$", re.I)
SHOT_RE = re.compile(r"^(?P<cam>.+)\.(?P<dt>\d[\d_\-T:]{7,})\.(?P<ext>png|jpe?g)$", re.I)
SAFE = re.compile(r"[^A-Za-z0-9._-]")

state = {"cams": {}}          # cam -> {"cur": t, "prev": t, "cur_src": name, "prev_mt": mtime}
lock = threading.Lock()
auth_cache = {}               # sha256(token) -> (expires, set of visible camera keys or None)


def norm(s):
    return re.sub(r"\s+", "_", str(s or "")).lower()


def dt_time(dt, mtime):
    d = re.sub(r"\D", "", dt)
    if len(d) >= 12:
        try:
            return int(time.mktime((int(d[0:4]), int(d[4:6]), int(d[6:8]), int(d[8:10]), int(d[10:12]),
                                    int(d[12:14]) if len(d) >= 14 else 0, 0, 0, -1)))
        except (ValueError, OverflowError):
            pass
    return int(mtime)


def copy_atomic(src, dst):
    tmp = dst + ".tmp"
    shutil.copyfile(src, tmp)
    os.chmod(tmp, 0o600)
    os.replace(tmp, dst)


def sync_once():
    try:
        names = os.listdir(SRC)
    except OSError:
        return
    newest, prevs = {}, {}
    for n in names:
        p = os.path.join(SRC, n)
        m = PREV_RE.match(n)
        if m:
            try:
                prevs[m["cam"]] = (n, os.path.getmtime(p))
            except OSError:
                pass
            continue
        m = SHOT_RE.match(n)
        if m:
            try:
                t = dt_time(m["dt"], os.path.getmtime(p))
            except OSError:
                continue
            if m["cam"] not in newest or (t, n) > newest[m["cam"]][:2]:
                newest[m["cam"]] = (t, n)
    os.makedirs(DST, mode=0o700, exist_ok=True)
    with lock:
        cams = state["cams"]
        for cam in set(newest) | set(prevs):
            safe = SAFE.sub("_", cam)
            c = cams.setdefault(cam, {"file": safe})
            try:
                if cam in newest and newest[cam][1] != c.get("cur_src"):
                    copy_atomic(os.path.join(SRC, newest[cam][1]), os.path.join(DST, safe + ".cur.png"))
                    c["cur"], c["cur_src"] = newest[cam][0], newest[cam][1]
                if cam in prevs and prevs[cam][1] != c.get("prev_mt"):
                    copy_atomic(os.path.join(SRC, prevs[cam][0]), os.path.join(DST, safe + ".prev.png"))
                    c["prev"], c["prev_mt"] = int(prevs[cam][1]), prevs[cam][1]
            except OSError:
                pass
        for cam in [k for k in cams if k not in newest and k not in prevs]:   # camera removed at source
            for suf in (".cur.png", ".prev.png"):
                try:
                    os.remove(os.path.join(DST, cams[cam]["file"] + suf))
                except OSError:
                    pass
            del cams[cam]
        # anything else left in DST (old names, temp files) is removed: two pictures per camera only
        keep = {c["file"] + s for c in cams.values() for s in (".cur.png", ".prev.png")}
        for n in os.listdir(DST):
            if n not in keep:
                try:
                    os.remove(os.path.join(DST, n))
                except OSError:
                    pass


def sync_loop():
    while True:
        sync_once()
        time.sleep(SYNC_SEC)


def visible_cams(token):
    """Set of normalized host names/visible names this TaruTek sign-in can see, or None if invalid."""
    key = hashlib.sha256(token.encode()).hexdigest()
    hit = auth_cache.get(key)
    if hit and hit[0] > time.time():
        return hit[1]
    body = json.dumps({"jsonrpc": "2.0", "method": "host.get", "params": {"output": ["host", "name"]}, "id": 1}).encode()
    req = urllib.request.Request(API, data=body, headers={"Content-Type": "application/json-rpc", "Authorization": "Bearer " + token})
    vis = None
    try:
        with urllib.request.urlopen(req, timeout=15, context=ssl.create_default_context()) as r:
            j = json.load(r)
        if "result" in j:
            vis = set()
            for h in j["result"]:
                vis.add(norm(h.get("host")))
                vis.add(norm(h.get("name")))
    except Exception:
        vis = None
    if len(auth_cache) > 500:
        auth_cache.clear()
    auth_cache[key] = (time.time() + (AUTH_TTL if vis is not None else DENY_TTL), vis)
    return vis


class H(BaseHTTPRequestHandler):
    server_version = "TaruTekSnap"
    sys_version = ""

    def log_message(self, *a):
        pass

    def send(self, code, body=b"", ctype="application/json"):
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store, private")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.cors()
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def cors(self):
        # the page may also be opened from a computer (file) or another server; pictures still need the sign-in token
        self.send_header("Access-Control-Allow-Origin", "*")
        self.send_header("Access-Control-Allow-Methods", "GET, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Authorization")
        self.send_header("Access-Control-Allow-Private-Network", "true")
        self.send_header("Access-Control-Max-Age", "600")

    def do_OPTIONS(self):
        self.send_response(204)
        self.cors()
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        u = urlparse(self.path)
        path = re.sub(r"^/camsnaps", "", u.path) or "/"
        if path == "/ping":                      # lets the page tell "inside the site network" without a sign-in
            return self.send(200, b'{"ok":true}')
        auth = self.headers.get("Authorization", "")
        token = auth[7:].strip() if auth.lower().startswith("bearer ") else ""
        if not token:
            return self.send(401, b'{"error":"sign in to the TaruTek Observability View"}')
        vis = visible_cams(token)
        if vis is None:
            return self.send(401, b'{"error":"TaruTek sign-in not valid"}')
        with lock:
            cams = {k: dict(v) for k, v in state["cams"].items() if norm(k) in vis}
        if path in ("/", "/list"):
            out = {k: {"cur": v.get("cur"), "prev": v.get("prev")} for k, v in cams.items()}
            return self.send(200, json.dumps({"cams": out}).encode())
        if path == "/img":
            q = parse_qs(u.query)
            cam, w = (q.get("cam") or [""])[0], (q.get("w") or ["cur"])[0]
            c = cams.get(cam)
            if not c or w not in ("cur", "prev"):
                return self.send(404, b'{"error":"no such snapshot"}')
            try:
                with open(os.path.join(DST, c["file"] + "." + w + ".png"), "rb") as f:
                    data = f.read()
            except OSError:
                return self.send(404, b'{"error":"no such snapshot"}')
            ctype = "image/jpeg" if data[:2] == b"\xff\xd8" else "image/png"
            return self.send(200, data, ctype)
        return self.send(404, b'{"error":"not found"}')

    do_HEAD = do_GET


if __name__ == "__main__":
    os.umask(0o077)
    sync_once()
    threading.Thread(target=sync_loop, daemon=True).start()
    ThreadingHTTPServer((BIND, PORT), H).serve_forever()
EOF_TT_PY
chmod 0755 "$BIN"; ok "Service program: $BIN"

install -d -o zabbix -g zabbix -m 0700 "$DST"; chown zabbix:zabbix "$DST"; chmod 0700 "$DST"
ok "Picture folder: $DST (readable by zabbix only)"

RO=""; [ -d "$SRC" ] && RO="ReadOnlyPaths=$SRC"
cat > "$UNIT" <<EOF
[Unit]
Description=TaruTek camera snapshots for the Observability View
After=network-online.target
Wants=network-online.target

[Service]
User=zabbix
Group=zabbix
ExecStart=/usr/bin/python3 $BIN
Environment=TT_SNAP_SRC=$SRC
Environment=TT_SNAP_DST=$DST
Environment=TT_SNAP_PORT=$PORT
Restart=always
RestartSec=5
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
$RO
ReadWritePaths=$DST

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable tt-snapd >/dev/null 2>&1
systemctl restart tt-snapd
sleep 2
systemctl is-active --quiet tt-snapd && ok "Service tt-snapd is running (starts automatically at boot)" || { journalctl -u tt-snapd -n 20 --no-pager; die "tt-snapd did not start"; }

# ---------------------------------------------------------------- name on the network
step "Making this device findable on the site network"
HN=$(hostname)
if ! systemctl is-active --quiet avahi-daemon 2>/dev/null; then
  if ! dpkg -s avahi-daemon >/dev/null 2>&1; then
    (apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq avahi-daemon) >/dev/null 2>&1 && ok "Installed avahi-daemon" || warn "Could not install avahi-daemon - set the device address in the page's Connection window instead"
  fi
  systemctl enable --now avahi-daemon >/dev/null 2>&1
fi
systemctl is-active --quiet avahi-daemon 2>/dev/null && ok "This device is announced on the site network as http://$HN.local" || warn "avahi-daemon is not running - the page cannot find this device by name"
if ! printf '%s' "$HN" | grep -qE '^[A-Za-z0-9][A-Za-z0-9-]*$'; then warn "Host name '$HN' has characters a .local name cannot use"; fi

# ---------------------------------------------------------------- nginx
step "Adding /camsnaps/ to nginx"
mkdir -p /etc/nginx/snippets
cat > "$SNIP" <<EOF
# TaruTek camera snapshots - site network only, signed-in Observability View users only
location /camsnaps/ {
    allow 10.0.0.0/8;
    allow 172.16.0.0/12;
    allow 192.168.0.0/16;
    allow fd00::/8;
    allow fe80::/10;
    deny  all;
    proxy_pass http://127.0.0.1:$PORT;
    proxy_set_header Authorization \$http_authorization;
    proxy_set_header Host \$host;
    proxy_hide_header Access-Control-Allow-Origin;
    add_header Access-Control-Allow-Origin "*" always;      # lets the page read the 403 and show "outside the network"
    add_header Cache-Control "no-store, private" always;
}
EOF
if grep -q "tarutek-camsnaps.conf" "$CONF"; then ok "nginx rule already included"
else
  cp -a "$CONF" "$CONF.bak-$STAMP"
  if grep -qE "^[[:space:]]*root[[:space:]]+${WEBROOT}/?;" "$CONF"; then
    sed -i -E "0,/^([[:space:]]*)root[[:space:]]+${WEBROOT//\//\\/}\/?;/s//&\n\1include snippets\/tarutek-camsnaps.conf;/" "$CONF"
  else
    sed -i -E "0,/^([[:space:]]*)root[[:space:]]+[^;]+;/s//&\n\1include snippets\/tarutek-camsnaps.conf;/" "$CONF"
  fi
  grep -q "tarutek-camsnaps.conf" "$CONF" || { cp -a "$CONF.bak-$STAMP" "$CONF"; die "Could not add the rule to $CONF"; }
  ok "Rule added to $CONF (backup: $CONF.bak-$STAMP)"
fi
if nginx -t >/dev/null 2>&1; then systemctl reload nginx; sleep 2; ok "nginx configuration OK and reloaded"
else
  nginx -t; [ -f "$CONF.bak-$STAMP" ] && cp -a "$CONF.bak-$STAMP" "$CONF"; nginx -t >/dev/null 2>&1 && systemctl reload nginx
  die "nginx rejected the change - your old configuration was restored"
fi

# ---------------------------------------------------------------- tests
step "Testing"
code(){ curl -s -o /dev/null -w '%{http_code}' --max-time 10 "$@"; }
if command -v curl >/dev/null; then
  c=$(code "http://127.0.0.1:$PORT/camsnaps/list");  [ "$c" = 401 ] && ok "Service refuses pictures without sign-in (401)" || warn "Service answered $c (expected 401)"
  c=$(code "http://127.0.0.1/camsnaps/list");        [ "$c" = 403 ] && ok "Outside-network visitors are refused (403)" || warn "nginx answered $c for a non-LAN visitor (expected 403) - check the server block in $CONF"
  c=$(code "http://127.0.0.1:$PORT/camsnaps/ping");  [ "$c" = 200 ] && ok "Page can check whether it is inside the site network" || warn "ping answered $c (expected 200)"
  curl -s -D - -o /dev/null --max-time 10 "http://127.0.0.1/camsnaps/ping" | grep -qi "^access-control-allow-origin" && ok "Outside-network answer is readable by the page (greyed-out button works)" || warn "nginx 403 has no Access-Control-Allow-Origin header"
  LAN=$(hostname -I 2>/dev/null | tr ' ' '\n' | grep -E '^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)' | head -1)
  if [ -n "$LAN" ]; then c=$(code "http://$LAN/camsnaps/list"); [ "$c" = 401 ] && ok "Site network reaches the service and needs sign-in (401) at http://$LAN/" || warn "http://$LAN/camsnaps/list answered $c (expected 401)"; fi
  c=$(code -X OPTIONS -H "Origin: null" -H "Access-Control-Request-Method: GET" "http://127.0.0.1:$PORT/camsnaps/list"); [ "$c" = 204 ] && ok "Page opened from a computer can reach the service (CORS OK)" || warn "CORS check answered $c (expected 204)"
else warn "curl not installed - tests skipped"; fi
sleep 1; n=$(ls "$DST" 2>/dev/null | wc -l); ok "Pictures copied so far: $n file(s) in $DST (2 per camera)"

IPS=$(hostname -I 2>/dev/null | awk '{print $1}')
echo -e "\n${G}All done.${N} Camera snapshots are enabled on this device."
echo "  TaruTek Observability View v14.9.0 now shows 📷 Snapshot next to ▶ Live for this site's cameras,"
echo "  whether it is opened from this device (http://${LAN:-$HN.local}/) or from a computer on the site network."
echo "  Only if a computer cannot find http://$HN.local: Connection → Site TaruTek device = ${LAN:-${IPS:-the IP address of this device}}"
echo "  Service log:   journalctl -u tt-snapd -f"
echo "  Remove later:  sudo bash $0 --uninstall"

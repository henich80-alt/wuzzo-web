#!/bin/bash
# Wuzzo Freistell-Server – richtet sich beim ersten Start selbst ein (Ubuntu ARM, Oracle Always Free)
exec > /var/log/wuzzo-setup.log 2>&1
set -x
ANON='sb_publishable_ZUZ5BuGvwXJWtzaN9OrASQ_mzcCslb1'
export DEBIAN_FRONTEND=noninteractive
apt-get update -y
apt-get install -y python3-venv python3-pip curl gnupg debian-keyring debian-archive-keyring apt-transport-https iptables-persistent
mkdir -p /opt/wuzzo/models
curl -fsSL https://wuzzo.de/ki/server/server.py -o /opt/wuzzo/server.py
python3 -m venv /opt/wuzzo/venv
/opt/wuzzo/venv/bin/pip install --no-cache-dir "rembg[cpu]" fastapi uvicorn python-multipart httpx pillow numpy
U2NET_HOME=/opt/wuzzo/models /opt/wuzzo/venv/bin/python -c "from rembg import new_session; new_session('birefnet-general')"
cat > /etc/systemd/system/wuzzo-freistellen.service <<UNIT
[Unit]
Description=Wuzzo Freistellen
After=network-online.target
[Service]
WorkingDirectory=/opt/wuzzo
Environment=SUPABASE_ANON_KEY=$ANON
Environment=U2NET_HOME=/opt/wuzzo/models
Environment=OMP_NUM_THREADS=2
ExecStart=/opt/wuzzo/venv/bin/uvicorn server:app --host 127.0.0.1 --port 8000
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload && systemctl enable --now wuzzo-freistellen
# 🔄 holt sich Verbesserungen selbst von wuzzo.de (alle 15 Minuten)
cat > /opt/wuzzo/update.sh <<'UPD'
#!/bin/bash
curl -fsSL https://wuzzo.de/ki/server/server.py -o /opt/wuzzo/server.new || exit 0
python3 -c "import ast,sys; ast.parse(open('/opt/wuzzo/server.new').read())" || exit 0
if ! cmp -s /opt/wuzzo/server.new /opt/wuzzo/server.py; then mv /opt/wuzzo/server.new /opt/wuzzo/server.py; systemctl restart wuzzo-freistellen; fi
UPD
chmod +x /opt/wuzzo/update.sh
echo "*/15 * * * * root /opt/wuzzo/update.sh" > /etc/cron.d/wuzzo-update
# 🔒 HTTPS automatisch über Caddy (Zertifikat für <ip>.sslip.io)
IP=$(curl -fsS https://api.ipify.org)
HOST="$(echo "$IP" | tr . -).sslip.io"
echo "$HOST" > /opt/wuzzo/host.txt
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/gpg.key' | gpg --dearmor -o /usr/share/keyrings/caddy-stable-archive-keyring.gpg
curl -1sLf 'https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt' > /etc/apt/sources.list.d/caddy-stable.list
apt-get update -y && apt-get install -y caddy
cat > /etc/caddy/Caddyfile <<CADDY
$HOST {
  reverse_proxy 127.0.0.1:8000
  request_body { max_size 13MB }
}
CADDY
iptables -I INPUT 5 -p tcp --dport 80 -j ACCEPT
iptables -I INPUT 5 -p tcp --dport 443 -j ACCEPT
netfilter-persistent save || true
systemctl restart caddy
# 📣 ab 09.12.2026: bei Wuzzo melden, sobald /status antwortet (alle 5 Min. bis es klappt)
cat > /opt/wuzzo/melden.sh <<MELD
#!/bin/bash
[ -f /opt/wuzzo/gemeldet ] && exit 0
curl -fsS -m 20 "https://$HOST/status" >/dev/null || exit 0
R=\$(curl -fsS -m 20 -X POST "https://hbusxiioorpsskzvjxza.supabase.co/rest/v1/rpc/cut_server_report" -H "apikey: $ANON" -H "Authorization: Bearer $ANON" -H "Content-Type: application/json" -d '{"p_host":"$HOST"}')
echo "\$R" | grep -q ok && touch /opt/wuzzo/gemeldet
MELD
chmod +x /opt/wuzzo/melden.sh
echo "*/5 * * * * root /opt/wuzzo/melden.sh" > /etc/cron.d/wuzzo-melden
echo "WUZZO_FERTIG https://$HOST/status"

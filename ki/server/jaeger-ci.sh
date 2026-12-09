#!/bin/bash
# Wuzzo Platz-Jäger + Aufpasser (läuft auf dem kostenlosen Mini-Server, Oracle Always Free)
# - legt den großen Ausschneide-Server an, sobald in Frankfurt Platz frei ist
# - passt danach auf: ist er weg (z. B. von Oracle abgeschaltet), wird er neu angelegt
# - startet ihn neu, wenn er gestoppt ist; prüft alle 5 Minuten
# Anmeldung bei Oracle über „Instance Principal“ – es gibt KEINEN Schlüssel.
exec > /var/log/wuzzo-jaeger-setup.log 2>&1
set -x
export DEBIAN_FRONTEND=noninteractive
fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile && echo '/swapfile none swap sw 0 0' >> /etc/fstab
apt-get update -y && apt-get install -y python3-venv curl jq
python3 -m venv /opt/oci && /opt/oci/bin/pip install --no-cache-dir oci-cli
cat > /opt/jaeger.sh <<'J'
#!/bin/bash
export OCI_CLI_AUTH=instance_principal
O=/opt/oci/bin/oci
T=$(curl -fsS -H 'Authorization: Bearer Oracle' http://169.254.169.254/opc/v2/instance/ | jq -r .compartmentId)
ID=$($O compute instance list -c "$T" --display-name wuzzo-ki --query 'data[?"lifecycle-state"!=`TERMINATED`] | [0].id' --raw-output 2>/dev/null)
if [ -n "$ID" ] && [ "$ID" != "None" ] && [ "$ID" != "null" ]; then
  ST=$($O compute instance get --instance-id "$ID" --query 'data."lifecycle-state"' --raw-output 2>/dev/null)
  [ "$ST" = "STOPPED" ] && $O compute instance action --instance-id "$ID" --action START >/dev/null 2>&1
  IP=$($O compute instance list-vnics --instance-id "$ID" --query 'data[0]."public-ip"' --raw-output 2>/dev/null)
  echo "$(date -Is) OK $ST $IP" > /var/log/wuzzo-jaeger.status
  # 💓 „Bewegung“: Status-Seite abfragen, damit der Server als benutzt gilt
  [ -n "$IP" ] && curl -fsS -m 20 "https://$(echo "$IP" | tr . -).sslip.io/status" >/dev/null 2>&1
  exit 0
fi
SUB=$($O network subnet list -c "$T" --display-name wuzzo-sub --query 'data[0].id' --raw-output)
IMG=$($O compute image list -c "$T" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" --shape VM.Standard.A1.Flex --sort-by TIMECREATED --sort-order DESC --query 'data[0].id' --raw-output)
curl -fsSL https://wuzzo.de/ki/server/cloud-init.sh -o /tmp/ci.sh || exit 0
for AD in $($O iam availability-domain list -c "$T" --query 'data[].name' --raw-output | tr -d '[]",'); do
  R=$($O compute instance launch -c "$T" --availability-domain "$AD" --shape VM.Standard.A1.Flex \
      --shape-config '{"ocpus":2,"memoryInGBs":12}' --image-id "$IMG" --subnet-id "$SUB" --assign-public-ip true \
      --display-name wuzzo-ki --user-data-file /tmp/ci.sh --boot-volume-size-in-gbs 50 --query 'data.id' --raw-output 2>&1)
  if echo "$R" | grep -q '^ocid1.instance'; then echo "$(date -Is) ANGELEGT $AD $R" >> /var/log/wuzzo-jaeger.log; exit 0; fi
  echo "$(date -Is) $AD: $(echo "$R" | grep -o '"message": "[^"]*"' | head -1)" >> /var/log/wuzzo-jaeger.log
done
echo "$(date -Is) WARTET – kein Platz" > /var/log/wuzzo-jaeger.status
J
chmod +x /opt/jaeger.sh
echo "*/5 * * * * root /opt/jaeger.sh" > /etc/cron.d/wuzzo-jaeger
/opt/jaeger.sh

#!/bin/bash
# Wuzzo: kostenlosen Oracle-Server (Always Free, ARM 2 Kerne / 12 GB) anlegen – läuft in der Oracle Cloud Shell
set -u
T="${OCI_TENANCY:-$(oci iam compartment list --all --query 'data[0]."compartment-id"' --raw-output)}"
echo "Konto: $T"
q() { oci "$@" 2>/dev/null; }
VCN=$(q network vcn list -c "$T" --display-name wuzzo-vcn --query 'data[0].id' --raw-output)
if [ -z "$VCN" ] || [ "$VCN" = "None" ]; then
  VCN=$(oci network vcn create -c "$T" --cidr-blocks '["10.0.0.0/16"]' --display-name wuzzo-vcn --dns-label wuzzo --wait-for-state AVAILABLE --query 'data.id' --raw-output)
fi
echo "Netz: $VCN"
IGW=$(q network internet-gateway list -c "$T" --vcn-id "$VCN" --query 'data[0].id' --raw-output)
if [ -z "$IGW" ] || [ "$IGW" = "None" ]; then
  IGW=$(oci network internet-gateway create -c "$T" --vcn-id "$VCN" --is-enabled true --display-name wuzzo-igw --wait-for-state AVAILABLE --query 'data.id' --raw-output)
fi
RT=$(oci network vcn get --vcn-id "$VCN" --query 'data."default-route-table-id"' --raw-output)
oci network route-table update --rt-id "$RT" --force --route-rules "[{\"destination\":\"0.0.0.0/0\",\"destinationType\":\"CIDR_BLOCK\",\"networkEntityId\":\"$IGW\"}]" >/dev/null
SL=$(q network security-list list -c "$T" --vcn-id "$VCN" --display-name wuzzo-web --query 'data[0].id' --raw-output)
if [ -z "$SL" ] || [ "$SL" = "None" ]; then
  SL=$(oci network security-list create -c "$T" --vcn-id "$VCN" --display-name wuzzo-web \
    --egress-security-rules '[{"destination":"0.0.0.0/0","protocol":"all"}]' \
    --ingress-security-rules '[{"source":"0.0.0.0/0","protocol":"6","tcpOptions":{"destinationPortRange":{"min":80,"max":80}}},{"source":"0.0.0.0/0","protocol":"6","tcpOptions":{"destinationPortRange":{"min":443,"max":443}}},{"source":"0.0.0.0/0","protocol":"6","tcpOptions":{"destinationPortRange":{"min":22,"max":22}}},{"source":"0.0.0.0/0","protocol":"1","icmpOptions":{"type":3,"code":4}}]' \
    --wait-for-state AVAILABLE --query 'data.id' --raw-output)
fi
SUB=$(q network subnet list -c "$T" --vcn-id "$VCN" --display-name wuzzo-sub --query 'data[0].id' --raw-output)
if [ -z "$SUB" ] || [ "$SUB" = "None" ]; then
  SUB=$(oci network subnet create -c "$T" --vcn-id "$VCN" --cidr-block 10.0.0.0/24 --display-name wuzzo-sub --dns-label sub \
    --route-table-id "$RT" --security-list-ids "[\"$SL\"]" --wait-for-state AVAILABLE --query 'data.id' --raw-output)
fi
echo "Subnetz: $SUB"
IMG=$(oci compute image list -c "$T" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" --shape VM.Standard.A1.Flex --sort-by TIMECREATED --sort-order DESC --query 'data[0].id' --raw-output)
echo "Ubuntu: $IMG"
curl -fsSL https://wuzzo.de/ki/server/cloud-init.sh -o /tmp/wuzzo-ci.sh
OLD=$(q compute instance list -c "$T" --display-name wuzzo-ki --lifecycle-state RUNNING --query 'data[0].id' --raw-output)
if [ -n "$OLD" ] && [ "$OLD" != "None" ]; then ID="$OLD"; echo "Server gibt es schon"; else
  ID=""
  for runde in 1 2 3 4 5 6; do
    for AD in $(oci iam availability-domain list -c "$T" --query 'data[].name' --raw-output | tr -d '[]",'); do
      echo "Versuch $runde in $AD …"
      ID=$(oci compute instance launch -c "$T" --availability-domain "$AD" --shape VM.Standard.A1.Flex \
        --shape-config '{"ocpus":2,"memoryInGBs":12}' --image-id "$IMG" --subnet-id "$SUB" --assign-public-ip true \
        --display-name wuzzo-ki --user-data-file /tmp/wuzzo-ci.sh --boot-volume-size-in-gbs 50 \
        --wait-for-state RUNNING --query 'data.id' --raw-output 2>/tmp/wuzzo-err.txt)
      if [ -n "$ID" ]; then break 2; fi
      grep -o '"message": "[^"]*"' /tmp/wuzzo-err.txt | head -1
    done
    echo "Gerade kein freier Platz – warte 60 Sekunden …"; sleep 60
  done
fi
if [ -z "$ID" ]; then echo "WUZZO_KEIN_PLATZ"; exit 1; fi
IP=$(oci compute instance list-vnics --instance-id "$ID" --query 'data[0]."public-ip"' --raw-output)
echo "WUZZO_SERVER_IP $IP"
echo "WUZZO_ADRESSE https://$(echo "$IP" | tr . -).sslip.io/status  (bereit nach ca. 10–15 Minuten)"

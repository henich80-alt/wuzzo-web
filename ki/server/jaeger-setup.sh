#!/bin/bash
# Wuzzo: Platz-Jäger einrichten – in der Oracle Cloud Shell ausführen (einmalig)
set -u
T="$OCI_TENANCY"
DOM=$(oci iam domain list -c "$T" --query 'data[?"display-name"==`Default`] | [0].url' --raw-output)
echo "Domain: $DOM"
# 1) Erlaubnis für den Mini-Server (ohne Schlüssel): Dynamic Group + Richtlinie
oci identity-domains dynamic-resource-groups list --endpoint "$DOM" --filter 'displayName eq "wuzzo-jaeger"' --query 'data.resources[0].id' --raw-output 2>/dev/null | grep -q . || \
oci identity-domains dynamic-resource-group create --endpoint "$DOM" --display-name wuzzo-jaeger \
  --matching-rule "ALL {instance.compartment.id = '$T'}" \
  --schemas '["urn:ietf:params:scim:schemas:oracle:idcs:DynamicResourceGroup"]' >/dev/null && echo "Gruppe ok"
oci iam policy list -c "$T" --name wuzzo-jaeger --query 'data[0].id' --raw-output 2>/dev/null | grep -q ocid || \
oci iam policy create -c "$T" --name wuzzo-jaeger --description "Wuzzo Platz-Jaeger" --statements \
  "[\"Allow dynamic-group 'Default'/'wuzzo-jaeger' to manage instance-family in tenancy\",\"Allow dynamic-group 'Default'/'wuzzo-jaeger' to use virtual-network-family in tenancy\",\"Allow dynamic-group 'Default'/'wuzzo-jaeger' to read all-resources in tenancy\"]" >/dev/null && echo "Richtlinie ok"
# 2) Mini-Server (Always Free VM.Standard.E2.1.Micro) anlegen
SUB=$(oci network subnet list -c "$T" --display-name wuzzo-sub --query 'data[0].id' --raw-output)
IMG=$(oci compute image list -c "$T" --operating-system "Canonical Ubuntu" --operating-system-version "24.04" --shape VM.Standard.E2.1.Micro --sort-by TIMECREATED --sort-order DESC --query 'data[0].id' --raw-output)
curl -fsSL https://wuzzo.de/ki/server/jaeger-ci.sh -o /tmp/jaeger-ci.sh
OLD=$(oci compute instance list -c "$T" --display-name wuzzo-jaeger --query 'data[?"lifecycle-state"!=`TERMINATED`] | [0].id' --raw-output 2>/dev/null)
if [ -n "$OLD" ] && [ "$OLD" != "None" ]; then echo "WUZZO_JAEGER_DA"; exit 0; fi
for AD in $(oci iam availability-domain list -c "$T" --query 'data[].name' --raw-output | tr -d '[]",'); do
  ID=$(oci compute instance launch -c "$T" --availability-domain "$AD" --shape VM.Standard.E2.1.Micro \
    --image-id "$IMG" --subnet-id "$SUB" --assign-public-ip true --display-name wuzzo-jaeger \
    --user-data-file /tmp/jaeger-ci.sh --query 'data.id' --raw-output 2>/tmp/je.txt)
  if [ -n "$ID" ]; then echo "WUZZO_JAEGER_OK $AD"; exit 0; fi
  grep -o '"message": "[^"]*"' /tmp/je.txt | head -1
done
echo "WUZZO_JAEGER_KEIN_PLATZ"

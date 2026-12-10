#!/usr/bin/env bash
# Offline checks of playbooks/roles/generate_ignition for AWS. No AWS calls, no openshift-install.
# - install-config.yaml.j2 (then the role's awk step that indents certificates): amiID from rhcos_ami_id;
#   serviceEndpoints per ISO partition from aws_region (none for commercial and GovCloud; expected
#   hostnames are the AWS SDK partition data, where iam and route53 are global per partition; tagging
#   on by default, sts off, per aws_service_endpoints_tagging / aws_service_endpoints_sts);
#   additionalTrustBundle = region_ca + additional_cas (B5b).
# - cluster-ingress-default-ingresscontroller.yaml.j2: dnsManagementPolicy, Unmanaged in ISO-F (C8).
# - R1: which regions need the cloud CA workaround (ISO partitions IsSecretRegion() misses), then
#   tasks/aws_cloud_ca_manifest.yml and aws_cloud_ca_bootstrap.yml on fake files.
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
role=$(cd "$here/../../../playbooks/roles/generate_ignition" && pwd)
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
fails=0
b64=$(printf 'x' | base64)
cat > "$d/p.yml" <<EOF
- hosts: localhost
  gather_facts: false
  vars_files: [$role/defaults/main.yml]
  tasks:
    - ansible.builtin.template: {src: $role/templates/install-config.yaml.j2, dest: "$d/raw.yaml"}
    - ansible.builtin.template: {src: $role/templates/cluster-ingress-default-ingresscontroller.yaml.j2, dest: "$d/ingress.yaml"}
EOF
# -e outranks the role defaults loaded with vars_files
cat > "$d/vars.yml" <<EOF
platform: aws
slurped_pull_secret_b64: {content: '$b64'}
slurped_key_b64: {content: '$b64'}
private_registry: false
ocp_base_domain: example.com
ocp_cluster_name: c
ocp_cluster_publish: Internal
cluster_network_cidr: 10.128.0.0/14
cluster_network_prefix: 23
service_network_cidr: 172.30.0.0/16
ocp_sdn: OVNKubernetes
master_count: 3
worker_count: 0
fips_enabled: false
rhcos_ami_id: ami-0123456789abcdef0
ignition_configs: $d/ign
EOF
lint() { yamllint -d "{extends: default, rules: {line-length: disable, document-start: disable, indentation: {indent-sequences: whatever}}}" "$1" > "$d/lint" || echo "LINT-FAILED"; }
render() { # render <region> [extra -e json] -> endpoints as "name=url ..." (or "none")
  ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/p.yml" -e @"$d/vars.yml" \
    -e aws_region="$1" ${2:+-e "$2"} > "$d/log" 2>&1 || { echo "RENDER-FAILED"; return; }
  # the role's "Ensure proper spacing of additionalTrustBundle" step
  awk 'BEGIN{c=0}  /BEGIN CERTIFICATE/{c=1}  {if (c==1) print " ",$0}  {if (c==0) print $0}  /END CERTIFICATE/{c=0}' "$d/raw.yaml" > "$d/out.yaml"
  lint "$d/out.yaml"; lint "$d/ingress.yaml"
  yq -o json '.platform.aws.serviceEndpoints // []' "$d/out.yaml" | jq -r 'if length == 0 then "none" else map("\(.name)=\(.url)") | join(" ") end'
}
check() { # check <description> <expected> <actual>
  if [ "$2" = "$3" ]; then echo "PASS $1"; else echo "FAIL $1"; echo "  expected: $2"; echo "  got:      $3"; fails=$((fails + 1)); fi
}
iso() { # iso <region> <suffix> <iam host region> [notagging|sts ...] -> expected endpoints.
        # tagging is on by default (aws_service_endpoints_tagging), sts off (aws_service_endpoints_sts),
        # appended after route53 in that order, as the template builds them.
  local e="ec2=https://ec2.$1.$2 s3=https://s3.$1.$2 elasticloadbalancing=https://elasticloadbalancing.$1.$2 iam=https://iam.$3.$2 route53=https://route53.$2"
  case " ${4:-} " in *" notagging "*) ;; *) e="$e tagging=https://tagging.$1.$2" ;; esac
  case " ${4:-} " in *" sts "*) e="$e sts=https://sts.$1.$2" ;; esac
  echo "$e"
}
subjects() { # subjects <pem file> -> CNs of every certificate, space separated
  openssl crl2pkcs7 -nocrl -certfile "$1" | openssl pkcs7 -print_certs -noout | sed -n 's/^subject=.*CN *= *//p' | tr '\n' ' ' | sed 's/ $//'
}
dns() { yq '.spec.endpointPublishingStrategy.loadBalancer.dnsManagementPolicy' "$d/ingress.yaml"; }

echo "== serviceEndpoints and amiID (P10, P16)"
check "us-iso-east-1 (aws-iso)" "$(iso us-iso-east-1 c2s.ic.gov us-iso-east-1)" "$(render us-iso-east-1)"
check "amiID from rhcos_ami_id" ami-0123456789abcdef0 "$(yq '.platform.aws.amiID' "$d/out.yaml")"
check "us-iso-west-1: IAM stays in us-iso-east-1" "$(iso us-iso-west-1 c2s.ic.gov us-iso-east-1)" "$(render us-iso-west-1)"
check "us-isob-east-1 (aws-iso-b)" "$(iso us-isob-east-1 sc2s.sgov.gov us-isob-east-1)" "$(render us-isob-east-1)"
check "us-isob-west-1" "$(iso us-isob-west-1 sc2s.sgov.gov us-isob-east-1)" "$(render us-isob-west-1)"
check "us-isof-east-1 (aws-iso-f): IAM in us-isof-south-1" "$(iso us-isof-east-1 csp.hci.ic.gov us-isof-south-1)" "$(render us-isof-east-1)"
check "us-isof-south-1" "$(iso us-isof-south-1 csp.hci.ic.gov us-isof-south-1)" "$(render us-isof-south-1)"
check "us-east-1: no serviceEndpoints" none "$(render us-east-1)"
check "us-gov-west-1: no serviceEndpoints" none "$(render us-gov-west-1)"
check "aws_service_endpoints overrides" "ec2=https://ec2.custom" \
  "$(render us-iso-east-1 '{"aws_service_endpoints":[{"name":"ec2","url":"https://ec2.custom"}]}')"
check "us-iso-east-1 default: 6 endpoints (5 + tagging, no sts)" 6 \
  "$(render us-iso-east-1 | tr ' ' '\n' | grep -c '=')"
check "us-isof-south-1 + aws_service_endpoints_sts: 7 incl sts.us-isof-south-1.csp.hci.ic.gov" \
  "$(iso us-isof-south-1 csp.hci.ic.gov us-isof-south-1 sts)" \
  "$(render us-isof-south-1 '{"aws_service_endpoints_sts": true}')"
check "us-isob-east-1 + aws_service_endpoints_tagging=false: no tagging" \
  "$(iso us-isob-east-1 sc2s.sgov.gov us-isob-east-1 notagging)" \
  "$(render us-isob-east-1 '{"aws_service_endpoints_tagging": false}')"
check "us-east-2: no serviceEndpoints" none "$(render us-east-2)"

echo "== additionalTrustBundle (B5b)"
for n in Region Extra1 Extra2; do
  openssl req -x509 -newkey rsa:2048 -nodes -keyout "$d/$n.key" -out "$d/$n.pem" -days 1 -subj "/CN=Test $n CA" 2>/dev/null
done
cat "$d/Extra1.pem" "$d/Extra2.pem" > "$d/extras.pem"
cas=$(jq -n --rawfile r "$d/Region.pem" --rawfile a "$d/extras.pem" '{region_ca: $r, additional_cas: $a}')
render us-isob-east-1 "$cas" > /dev/null
yq '.additionalTrustBundle // ""' "$d/out.yaml" > "$d/bundle.pem"
check "region_ca + additional_cas, in that order" "Test Region CA Test Extra1 CA Test Extra2 CA" "$(subjects "$d/bundle.pem")"
check "install-config is valid YAML after the spacing step" "" "$(cat "$d/lint")"
check "additionalTrustBundlePolicy left at its default" null "$(yq '.additionalTrustBundlePolicy' "$d/out.yaml")"
render us-east-1 "$(jq -n --rawfile a "$d/extras.pem" '{additional_cas: $a}')" > /dev/null
yq '.additionalTrustBundle // ""' "$d/out.yaml" > "$d/bundle.pem"
check "additional_cas alone (commercial)" "Test Extra1 CA Test Extra2 CA" "$(subjects "$d/bundle.pem")"
render us-east-1 > /dev/null
check "no CAs: no additionalTrustBundle" null "$(yq '.additionalTrustBundle' "$d/out.yaml")"

echo "== IngressController dnsManagementPolicy (C8)"
render us-isof-south-1 > /dev/null; check "ISO-F: Unmanaged" Unmanaged "$(dns)"
render us-iso-east-1 > /dev/null; check "aws-iso: Managed" Managed "$(dns)"
render us-iso-east-1 '{"ingress_dns_management_policy":"Unmanaged"}' > /dev/null; check "override to Unmanaged" Unmanaged "$(dns)"
check "ingress manifest is valid YAML" "" "$(cat "$d/lint")"

echo "== cloud CA workaround for ISO partitions the installer misses (R1)"
cat > "$d/cond.yml" <<EOF2
- hosts: localhost
  gather_facts: false
  vars_files: [$role/defaults/main.yml]
  tasks:
    - ansible.builtin.debug: {msg: "R1={{ cloud_ca_workaround_needed | bool }}"}
EOF2
cond() { ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/cond.yml" -e aws_region="$1" ${2:+-e "$2"} 2>&1 | grep -o 'R1=[A-Za-z]*'; }
check "R1 not needed: us-iso-east-1 (installer covers aws-iso)" R1=False "$(cond us-iso-east-1)"
check "R1 not needed: us-iso-west-1 (any aws-iso region)" R1=False "$(cond us-iso-west-1)"
check "R1 not needed: us-isob-west-1 (any aws-iso-b region)" R1=False "$(cond us-isob-west-1)"
check "R1 needed: us-isof-east-1" R1=True "$(cond us-isof-east-1)"
check "R1 needed: us-isof-south-1" R1=True "$(cond us-isof-south-1)"
check "R1 not needed: us-east-1" R1=False "$(cond us-east-1)"
check "R1 off once the installer covers aws-iso-f" R1=False "$(cond us-isof-south-1 '{"installer_secret_region_partitions":["aws-iso","aws-iso-b","aws-iso-f"]}')"
mkdir -p "$d/ign/manifests"
cat > "$d/ign/manifests/cloud-provider-config.yaml" <<'EOF'
apiVersion: v1
data:
  config: |
    [Global]
kind: ConfigMap
metadata:
  creationTimestamp: null
  name: cloud-provider-config
  namespace: openshift-config
EOF
echo '{"ignition":{"version":"3.2.0"},"storage":{"files":[{"path":"/opt/openshift/tls/cloud-ca-cert.pem","contents":{"source":"data:,old"}},{"path":"/etc/other"}]}}' > "$d/ign/bootstrap.ign"
cat > "$d/r1.yml" <<EOF
- hosts: localhost
  gather_facts: false
  vars_files: [$role/defaults/main.yml]
  tasks:
    - ansible.builtin.include_tasks: $role/tasks/aws_cloud_ca_manifest.yml
    - ansible.builtin.include_tasks: $role/tasks/aws_cloud_ca_bootstrap.yml
EOF
ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/r1.yml" -e @"$d/vars.yml" \
  -e aws_region=us-isof-south-1 -e "$cas" > "$d/log" 2>&1 || { echo "R1 run failed"; tail -20 "$d/log"; fails=$((fails + 1)); }
yq '.data."ca-bundle.pem"' "$d/ign/manifests/cloud-provider-config.yaml" > "$d/cpc.pem"
check "cloud-provider-config ca-bundle.pem = the trust bundle" "Test Region CA Test Extra1 CA Test Extra2 CA" "$(subjects "$d/cpc.pem")"
check "cloud-provider-config keeps data.config" "[Global]" "$(yq '.data.config' "$d/ign/manifests/cloud-provider-config.yaml")"
check "bootstrap.ign: one cloud-ca-cert.pem entry, other files kept" "/etc/other /opt/openshift/tls/cloud-ca-cert.pem" \
  "$(jq -r '[.storage.files[].path] | join(" ")' "$d/ign/bootstrap.ign")"
jq -r '.storage.files[] | select(.path == "/opt/openshift/tls/cloud-ca-cert.pem") | .contents.source' "$d/ign/bootstrap.ign" \
  | sed 's/^data:text\/plain;charset=utf-8;base64,//' | base64 -d > "$d/boot.pem"
check "bootstrap cloud-ca-cert.pem = the trust bundle" "Test Region CA Test Extra1 CA Test Extra2 CA" "$(subjects "$d/boot.pem")"
check "bootstrap cloud-ca-cert.pem mode 0600" 384 "$(jq '.storage.files[] | select(.path == "/opt/openshift/tls/cloud-ca-cert.pem") | .mode' "$d/ign/bootstrap.ign")"

echo "== cluster-dns-02-config.yml hosted zone override"
# The role's tasks are extracted from main.yml by name, so the test follows edits to the role.
dns_tasks=$(yq -o json '[.[] | select(.name | test("^AWS DNS zone override"))]' "$role/tasks/main.yml" | jq -c .)
check "DNS override tasks extracted from main.yml" "$(grep -c 'name: AWS DNS zone override' "$role/tasks/main.yml")" \
  "$(echo "$dns_tasks" | jq 'length')"
cat > "$d/dns.yml" <<EOF
- hosts: localhost
  gather_facts: false
  vars_files: [$role/defaults/main.yml]
  tasks: $dns_tasks
EOF
# The installer's shape (config.openshift.io/v1 DNS, name cluster; publicZone as for publish
# External, privateZone by tags).
cat > "$d/dns-manifest.yml" <<'EOF'
apiVersion: config.openshift.io/v1
kind: DNS
metadata:
  creationTimestamp: null
  name: cluster
spec:
  baseDomain: c.example.com
  publicZone:
    id: Z111
  privateZone:
    tags:
      kubernetes.io/cluster/c-a1b2c: owned
      Name: c-a1b2c-int
status: {}
EOF
dnsrun() { # dnsrun [extra -e json] -> run the extracted tasks on a fresh copy of the fake manifest
  rm -rf "$d/dnsrun"; mkdir -p "$d/dnsrun/manifests"
  cp "$d/dns-manifest.yml" "$d/dnsrun/manifests/cluster-dns-02-config.yml"
  ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/dns.yml" \
    -e @"$d/vars.yml" -e ignition_configs="$d/dnsrun" ${1:+-e "$1"} > "$d/log" 2>&1
}
dnsfile="$d/dnsrun/manifests/cluster-dns-02-config.yml"

dnsrun; check "(a) both vars empty: playbook succeeds" 0 "$?"
cmp -s "$d/dns-manifest.yml" "$dnsfile" && r=identical || r=differ
check "(a) both vars empty: file byte-identical" identical "$r"

dnsrun '{"aws_private_zone_id": "/hostedzone/ZPRIV"}'; check "(b) private only: playbook succeeds" 0 "$?"
lint "$dnsfile"; check "(b) output is valid YAML" "" "$(cat "$d/lint")"
check "(b) privateZone.id from /hostedzone/ZPRIV" ZPRIV "$(yq '.spec.privateZone.id' "$dnsfile")"
check "(b) privateZone tags dropped" null "$(yq '.spec.privateZone.tags' "$dnsfile")"
check "(b) publicZone unchanged" Z111 "$(yq '.spec.publicZone.id' "$dnsfile")"
check "(b) baseDomain unchanged" c.example.com "$(yq '.spec.baseDomain' "$dnsfile")"

dnsrun '{"aws_private_zone_id": "ZPRIV2", "aws_public_zone_id": "/hostedzone/ZPUB"}'
check "(c) both set: playbook succeeds" 0 "$?"
lint "$dnsfile"; check "(c) output is valid YAML" "" "$(cat "$d/lint")"
check "(c) privateZone.id" ZPRIV2 "$(yq '.spec.privateZone.id' "$dnsfile")"
check "(c) publicZone.id from /hostedzone/ZPUB" ZPUB "$(yq '.spec.publicZone.id' "$dnsfile")"
check "(c) privateZone tags dropped" null "$(yq '.spec.privateZone.tags' "$dnsfile")"

rm -rf "$d/dnsrun"; mkdir -p "$d/dnsrun/manifests"
ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/dns.yml" \
  -e @"$d/vars.yml" -e ignition_configs="$d/dnsrun" -e '{"aws_private_zone_id": "/hostedzone/ZPRIV"}' \
  > "$d/log" 2>&1 && r=ok || r=fail
check "(d) DNS manifest missing: playbook fails" fail "$r"
check "(d) fail message names the missing file" yes \
  "$(grep -q 'cluster-dns-02-config.yml does not exist' "$d/log" && echo yes || echo no)"

echo "failures: $fails"
exit "$fails"

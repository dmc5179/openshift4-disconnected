#!/usr/bin/env bash
# Check that the install_aws.yaml path's security group rules
# (playbooks/roles/provision_aws/templates/security-group-rules.yml.j2) match the CloudFormation
# path's (03_cluster_security.yaml, and 04's bootstrap group) rule for rule, for Publish Internal and External. Local only.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
cf=$here/../03_cluster_security.yaml
tpl=$(cd "$here/../../../playbooks/roles/provision_aws/templates" && pwd)/security-group-rules.yml.j2
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
cat > "$d/p.yml" <<EOF
- hosts: localhost
  gather_facts: false
  tasks:
    - ansible.builtin.copy:
        content: "{{ lookup('ansible.builtin.template', '$tpl') | from_yaml | to_nice_json }}"
        dest: "$d/rules.json"
EOF
# CF standalone ingress resources: target group, proto, from, to, source (c-master, c-worker or cidr).
# Rules whose source is !Ref InternalLbSecurityGroupId / !Ref ExternalLbSecurityGroupId are skipped: they
# are 03's conditional NLB-security-group rules, which exist only on the CloudFormation path (02 with
# NlbSecurityGroups=yes). The Ansible elb_network_lb path has no security-group option (community.aws
# 4.2.0), so there is no NLB group for the template to reference and parity for these rules is undefined;
# they must not break the comparison.
awk '
function flush(){ if(ing && !skip){ if(f=="")f=-1; if(t=="")t=-1; print tgt, p, f, t, src } ing=0; skip=0; p=f=t=src=tgt="" }
/^  [A-Za-z0-9]+:$/ {flush()}
/Type: AWS::EC2::SecurityGroupIngress/ {ing=1}
/ GroupId: !GetAtt/ {split($3,a,"SecurityGroup"); tgt=tolower(a[1])}
/SourceSecurityGroupId: !GetAtt/ {split($3,a,"SecurityGroup"); src="c-" tolower(a[1])}
/SourceSecurityGroupId: !Ref (Internal|External)LbSecurityGroupId/ {skip=1}
/CidrIp:/ {src="cidr"}
/IpProtocol:/ {p=$2} /FromPort:/ {f=$2} /ToPort:/ {t=$2}
END{flush()}' "$cf" | tr -d "'\"" > "$d/cfing"
rc=0
for pub in Internal External; do
  ANSIBLE_STDOUT_CALLBACK=default ansible-playbook -i localhost, -c local "$d/p.yml" \
    -e ocp_cluster_name=c -e vpc_cidr=10.0.0.0/16 -e ocp_cluster_publish=$pub \
    -e external_api_allowed_cidr=192.0.2.1/32 > "$d/log" 2>&1 || { cat "$d/log"; exit 1; }
  for g in master worker; do
    jq -r ".${g}[]|[.proto,.from_port,.to_port,(.group_name//\"cidr\")]|map(tostring)|join(\" \")" "$d/rules.json" | sort > "$d/ans"
    { yq -o json ".Resources.${g^}SecurityGroup.Properties.SecurityGroupIngress" "$cf" \
        | jq -r '.[]|[.IpProtocol,(.FromPort//-1),(.ToPort//-1),"cidr"]|map(tostring)|join(" ")'
      # the CIDR-sourced 6443 standalone rule is 03's conditional External API rule
      awk -v g=$g -v pub=$pub '$1==g && (pub=="External" || !($2=="tcp" && $3==6443 && $5=="cidr")){print $2,$3,$4,$5}' "$d/cfing"
    } | sort > "$d/cf"
    if diff -q "$d/cf" "$d/ans" > /dev/null; then
      echo "PASS $pub $g: $(wc -l < "$d/ans") rules match 03"
    else
      echo "FAIL $pub $g (< 03, > template):"; diff "$d/cf" "$d/ans" || true; rc=1
    fi
  done
done
# Bootstrap group: 04's inline rules (SSH from AllowedBootstrapSshCidr and 19531 from VpcCidr; the
# preflight passes vpc_cidr for both) against the template's bootstrap list.
jq -r '.bootstrap[]|[.proto,.from_port,.to_port,(.group_name//"cidr")]|map(tostring)|join(" ")' "$d/rules.json" | sort > "$d/ans"
yq -o json '.Resources.BootstrapSecurityGroup.Properties.SecurityGroupIngress' "$here/../04_cluster_bootstrap.yaml" \
  | jq -r '.[]|[.IpProtocol,.FromPort,.ToPort,(if (.CidrIp|IN("VpcCidr","AllowedBootstrapSshCidr")) then "cidr" else .CidrIp end)]|map(tostring)|join(" ")' \
  | sort > "$d/cf"
if diff -q "$d/cf" "$d/ans" > /dev/null; then
  echo "PASS bootstrap: $(wc -l < "$d/ans") rules match 04 (all from the VPC CIDR)"
else
  echo "FAIL bootstrap (< 04, > template):"; diff "$d/cf" "$d/ans" || true; rc=1
fi
exit $rc

# Disconnected VPC simulator

`disconnected_vpc.yaml` creates a long-lived VPC for repeated disconnected OpenShift install tests
in commercial AWS or GovCloud. The cluster private subnets can reach only the AWS API endpoints in
the OpenShift 4.22 non-wildcard firewall list. They cannot reach Red Hat, Quay,
`mirror.openshift.com`, `developers.redhat.com`, CloudFront, or the general internet. TCP 80 and 443
are redirected to Squid, where host/SNI allow-lists are enforced without TLS interception; IP
forwarding remains disabled, so every other protocol and port sent to the default route is dropped.

Egress hardening, from an adversarial review of the Squid rules (2026-12-13):
- `ssl_bump terminate step3 all`: at step 3 Squid matches the server certificate's names. Without it,
  a client that sends an allowed SNI to an arbitrary IP falls through to Squid's default action
  (splice) and gets a TLS tunnel.
- `host_verify_strict on`: intercepted HTTP whose `Host` header does not match the destination IP
  gets a 409 instead of being forwarded to the original destination.
- The explicit-proxy port 3128 listens on localhost only, and `iptables -P FORWARD DROP` keeps the NAT
  host closed if someone turns on IP forwarding while debugging.
- Not closed: DNS. The VPC resolver answers for any public name, so DNS tunnelling is a low-bandwidth
  channel. Name lookups alone give no reachability. Close it with Route 53 Resolver DNS Firewall only if
  a test needs that.
- The VPC has no IPv6. If IPv6 is ever added, none of these controls apply to it.
- To spot spoofing attempts, compare the SNI and server-address columns in
  `/var/log/squid/access.log` on the NAT host. Each line has the URL (the original destination IP
  for TLS), the client SNI, the action (`splice` or `terminate`) and the server address.

By default the stack also creates a public helper/bastion and an OpenShift Mirror Registry (OMR)
host in a dedicated private mirror subnet. Only that subnet receives Squid access to RHEL RHUI and
the AWS CLI download host. The public helper downloads mirror-registry 2.0.13 from
`developers.redhat.com`, stages it in the stack bucket, and the registry reads it through the S3
gateway endpoint. Set `CreateMirrorHosts=false` for only the VPC and Squid NAT path.

This deliberately uses one NAT instance and one shared private route table for every availability
zone. That differs from the documented per-AZ NAT gateway topology and is suitable only for
testing, not production availability. OpenShift documents multiple clusters in one VPC under
"Isolation between clusters," so the stack is intended to remain while short-lived clusters are
installed and removed.

## Parameters and creation

The required `RhelAmiId` must be an RHUI-enabled RHEL 9 x86_64 AMI in the target region. The optional
`MirrorHostsAmiId` gives the helper and registry a different RHUI-enabled RHEL 9 AMI (for example one
already in FIPS mode; use `FipsMode=Enabled` with it and the hosts skip the enable step and reboot);
the NAT always uses `RhelAmiId`. `KeyName`,
`BastionSshCidr`, and `OpenShiftVersion` have no defaults. `PullSecretJson` defaults empty only so a
VPC-only stack can be requested; mirror-host configuration fails clearly when it is empty.
`AllowedDomains` is a comma-separated list appended to the built-in AWS minimum.
`ClusterBaseDomain` appends that DNS suffix for an External-publish cluster so its API's public NLB
name can pass through Squid. Both parameters widen what cluster nodes can reach and weaken the ISO
simulation; leave them empty unless the test requires them. The built-in list intentionally omits
the global `.s3.amazonaws.com` wildcard because it also reaches Quay's S3 blob bucket, and omits
`.cloudfront.net`. Add either suffix with `AllowedDomains` only when explicitly needed. CloudFront
should be added only for AWS STS mode with a private OIDC bucket.
Squid 5.5 will not start if a list holds both `x` and `.x`, so an `AllowedDomains` entry must not
repeat a name that a leading-dot entry already covers (for example `s3.<region>.amazonaws.com`,
covered by `.s3.<region>.amazonaws.com`). Check a changed template or list offline with
`cloudformation/c2s/tests/simulator-squid-container.sh` (podman; runs the Squid part of the NAT
user data in a UBI 9 container for both `CreateMirrorHosts` values).

RHUI uses certificates from Red Hat's private Entitlement CA. Squid peeks at each server
certificate before it splices, so the NAT copies that CA (`/etc/rhsm/ca/redhat-uep.pem`, or the RHUI
client chain) to `/etc/squid/redhat-entitlement-ca.pem` and sets `tls_outgoing_options cafile=` to it.
Without it, the registry's `dnf` gets Squid's error page and fails with "self-signed certificate in
chain" (first live test, 2026-12-13). The trust applies to Squid only, not to the NAT host.
`simulator-squid-container.sh` also runs an intercept test: iptables redirects the container's own
traffic to Squid, and it checks AWS endpoints, RHUI (mirror source only), quay.io, Google, an SNI
spoof and a Host-header spoof from a mirror-subnet source and a cluster-subnet source.

The VPC intentionally has no `Name`, `kubernetes.io/cluster/*`, or `openshift.io/cluster` tags, as
required for an OpenShift 4.22 custom VPC. Each subnet starts with at most the role and Name tags,
leaving free tag capacity for cluster ownership tags.

Keep the pull secret out of shell history by putting parameters in a mode-600 JSON file, then create
the stack with:

```console
aws cloudformation create-stack \
  --region <region> \
  --stack-name disconnected-simulator \
  --template-body file://cloudformation/disconnected_vpc/disconnected_vpc.yaml \
  --parameters file://simulator-parameters.json \
  --capabilities CAPABILITY_IAM
```

A minimal `simulator-parameters.json` has this shape (replace every placeholder locally):

```json
[
  {"ParameterKey":"RhelAmiId","ParameterValue":"<rhel-9-rhui-ami>"},
  {"ParameterKey":"KeyName","ParameterValue":"<ec2-key-pair>"},
  {"ParameterKey":"BastionSshCidr","ParameterValue":"<workstation-ip>/32"},
  {"ParameterKey":"OpenShiftVersion","ParameterValue":"<ocp-version>"},
  {"ParameterKey":"PullSecretJson","ParameterValue":"<compact-pull-secret-json>"},
  {"ParameterKey":"ClusterBaseDomain","ParameterValue":"example.com"}
]
```

## Reusing it for cluster installs

Read the exported `<stack>-VpcId`, `<stack>-PrivateSubnetIds`, and
`<stack>-PublicSubnetIds` values. `PrivateSubnetIds` deliberately excludes the separately exported
`MirrorSubnetId`: never install cluster nodes in the mirror subnet because its RHUI/AWS CLI access
is broader than the cluster allow-list. In the variables used by
`cloudformation/c2s/tests/install-test.sh`, set
`cf_existing_vpc: true`, `vpc_id` to the VPC export, and `private_subnet_ids` to the private subnet
export split into a YAML list. External publish also needs `public_subnet_ids`, and the simulator
stack's `ClusterBaseDomain` must match the install's base domain.

When mirror hosts are enabled, wait for stack creation to finish before using the registry. The
exports provide `RegistryUrl`, `RegistryCaS3Uri`, `RegistryPasswordSecretArn`, `BucketName`, and
`PullSecretArn`. Download `registry-ca.pem` from the CA URI and put the PEM in the install-config
`additionalTrustBundle`; use `RegistryUrl` as the registry prefix in the oc-mirror-generated
`imageDigestSources`. Retrieve the init password only when needed:

```console
aws secretsmanager get-secret-value \
  --secret-id <RegistryPasswordSecretArn> \
  --query SecretString --output text
```

The helper has the matching `oc`, `oc-mirror`, and `openshift-install-fips` binaries under
`/usr/local/bin`, plus the pull secret at `/home/ec2-user/pull-secret.json`.

Private-subnet S3 traffic bypasses Squid through a gateway endpoint. Its endpoint policy permits the
stack artifact bucket and other buckets owned by the same AWS account, which supports ignition and
the cluster image registry while rejecting buckets in other accounts such as Quay's blob bucket.

## SSH access

Only the helper (`HelperPublicIp`) takes SSH from outside, and only from `BastionSshCidr`. Reach the
registry and the NAT instance through it (their security groups allow SSH from inside the VPC). The
user is `ec2-user` on all three hosts.

Pass `-o IdentitiesOnly=yes`. Without it, an SSH agent offers its other keys first and the host
disconnects with "Too many authentication failures" before it tries the stack's key (live test
2026-12-14). A `~/.ssh/config` entry makes the jump host work too:

```sshconfig
Host sim-helper
  HostName <HelperPublicIp>
  User ec2-user
  IdentityFile ~/.ssh/<key>.pem
  IdentitiesOnly yes

Host sim-registry sim-nat
  User ec2-user
  IdentityFile ~/.ssh/<key>.pem
  IdentitiesOnly yes
  ProxyJump sim-helper

Host sim-registry
  HostName <registry private IP or RegistryPrivateDnsName>

Host sim-nat
  HostName <NAT private IP>
```

Then `ssh sim-helper`, `ssh sim-registry` and `ssh sim-nat`.

`BastionSshCidr` is a single address range fixed at stack creation, usually the workstation's
`<ip>/32`. When that address changes (another network, a new DHCP lease, a VPN), SSH to the helper
times out. Update only that parameter; it changes the helper security group in place and replaces
nothing:

```console
stack=disconnected-simulator region=<region>
ip=$(curl -s https://checkip.amazonaws.com)
aws cloudformation describe-stacks --stack-name "$stack" --region "$region" \
  --query 'Stacks[0].Parameters[].ParameterKey' --output json |
  jq --arg cidr "$ip/32" 'map(if . == "BastionSshCidr"
    then {ParameterKey: ., ParameterValue: $cidr}
    else {ParameterKey: ., UsePreviousValue: true} end)' > ssh-cidr-parameters.json
aws cloudformation update-stack --stack-name "$stack" --region "$region" \
  --use-previous-template --parameters file://ssh-cidr-parameters.json \
  --capabilities CAPABILITY_IAM
aws cloudformation wait stack-update-complete --stack-name "$stack" --region "$region"
```

`UsePreviousValue` keeps every other parameter, including the `NoEcho` pull secret, without
writing it to the file.

## FIPS

`FipsMode=Enabled` applies only to the helper and registry. Each host enables RHEL 9 FIPS mode,
reboots, verifies FIPS, and only then runs its configuration phase; OMR is therefore installed after
FIPS is active. `fips-mode-setup` is removed in RHEL 10, so this workflow is RHEL 9 only. Creating a
FIPS OpenShift cluster requires running `openshift-install-fips` on the RHEL 9 helper while that host
is in FIPS mode.

Use an RSA EC2 key pair (`KeyName`) with `FipsMode=Enabled`: OpenSSH on a RHEL 9 FIPS host rejects
ED25519 keys ("Ed25519 keys are not allowed in FIPS mode"), so an ED25519 key locks you out of the
helper and registry (live test 2026-12-14). The NAT instance is not in FIPS mode and accepts either.
CloudFormation cannot check the key type, so the template only says so in the parameter descriptions.

## Teardown

CloudFormation cannot delete a non-empty S3 bucket. Empty the exported bucket first, then delete the
stack:

```console
aws s3 rm s3://<BucketName> --recursive
aws cloudformation delete-stack --stack-name disconnected-simulator --region <region>
```

Secrets Manager schedules the two secrets for deletion with its normal recovery window; stack
deletion does not force immediate permanent deletion. One holds the pull secret, so delete both for
good, using the `PullSecretArn` and `RegistryPasswordSecretArn` outputs read before deleting the
stack:

```console
aws secretsmanager delete-secret --secret-id <PullSecretArn> --force-delete-without-recovery
aws secretsmanager delete-secret --secret-id <RegistryPasswordSecretArn> --force-delete-without-recovery
```

A VPC-only stack has no bucket or secrets.

# c2s CloudFormation templates (OpenShift UPI on AWS)

Templates for a user-provisioned OpenShift cluster in AWS secret and ISO regions (`us-iso-*`,
`us-isob-*`, `us-isof-*`). They are partition-neutral (`${AWS::Partition}`, `${AWS::URLSuffix}`,
`VpcEndpointServicePrefix`), so the same set also runs in commercial AWS and GovCloud for testing
(see `tests/TESTING.md`).

## Publish: Internal or External

`ocp_cluster_publish` (Ansible, `Internal`/`External`) and the stacks' `Publish` parameter
(`internal`/`external`) must agree. They are linked like this:

| Setting | Where | Internal | External |
|---|---|---|---|
| `publish` in install-config.yaml | Ansible `generate_ignition` (`install-config.yaml.j2`) | `Internal` | `External` |
| IngressController `scope` | Ansible `generate_ignition` (`cluster-ingress-default-ingresscontroller.yaml.j2`) | internal NLB in the private subnets (`kubernetes.io/role/internal-elb`) | internet-facing NLB in the public subnets (`kubernetes.io/role/elb`, 01) |
| Public subnets, internet gateway | 01 `Publish` | only with `EgressMode=nat` or `nat-shared` | always |
| External API NLB `<id>-ext`, target group `<id>-aext` | 02 `Publish`, `PublicSubnets` | none | created |
| 6443 open to clients outside the VPC | 03 `Publish`, `ExternalApiAllowedCidr` | VPC CIDR only | also `ExternalApiAllowedCidr` |
| Target registration | Ansible `cloudformation_targets.yaml` | internal API + machine config groups | also the external API group |

"External" is relative to the partition. In an ISO region, internet-facing load balancers and
internet gateways reach that partition's network, not the commercial internet. External gives the
cluster no access to commercial endpoints: the mirror registry, ISO endpoints and region CA are
needed either way.

By default no NLB here has security groups, in any partition. That is a design choice: NLBs in every
partition, ISO included, accept security groups (they can only be set when the NLB is created).
An NLB without security groups keeps the client's IP, so access is controlled by the node security groups in 03.

Optionally, 02's `NlbSecurityGroups` parameter (Ansible `aws_nlb_security_groups`) attaches security
groups to the API NLBs: the internal NLB's group allows 6443 and 22623 from `VpcCidr`, the external
NLB's group allows 6443 from `ExternalApiAllowedCidr`, and 03 — given 02's
`InternalLbSecurityGroupId`/`ExternalLbSecurityGroupId` outputs — adds matching rules to the master
security group. The switch is off by default and can only be set when the stacks are created: security
groups attach at NLB creation, so turning it on later replaces both NLBs and changes their DNS names
(the `api`/`api-int` records must follow).

## Internal publish: reaching the API

With Internal there is no public API record: no external NLB and no public zone record. The
`api.<cluster>.<domain>` name exists only in the private zone and points at the internal NLB, so
`oc` and `openshift-install` on a workstation outside the VPC need a path in. Four stages of
`install-test.sh` talk to the API from the workstation: `bootstrap`, `install` (the CSR loop and
`wait-for install-complete`), the `*.apps` lookup and `verify`.

The recommended path is a throwaway SSH bastion (`tests/bastion.sh create`); it reads the VPC ID and
the public subnets from the 01 stack:

```bash
bash tests/bastion.sh create --vpc-stack <01 stack name> --ssh-cidr <workstation-ip>/32 \
  --name <prefix> --ami <ami-id>
```

`--ami` is required (any image with sshd) and `--ssh-cidr` must be a single host `/32`: the
bastion's only ingress is tcp/22 from that one address, and it runs in the 01 stack's first public
subnet. `create` prints two ready-to-paste lines (also from `bastion.sh info`):

```bash
# one terminal, left running:
ssh -i <key-dir>/<prefix>-bastion -o StrictHostKeyChecking=accept-new -o ExitOnForwardFailure=yes \
  -N -D 127.0.0.1:1080 ec2-user@<public-ip>
# the shell that runs oc / openshift-install:
HTTPS_PROXY=socks5://127.0.0.1:1080 NO_PROXY=.amazonaws.com,169.254.169.254,localhost,127.0.0.1
```

Go tools send the host name through the SOCKS proxy unresolved, so `api.<cluster>.<domain>` is
resolved on the bastion, which sees the VPC resolver and the private zone. Python tools (the `aws`
CLI, Ansible's boto3) don't speak SOCKS, hence the `NO_PROXY`: AWS endpoints, instance metadata and
localhost stay direct. The alternative is sshuttle with `--dns`, routing the VPC CIDR through the
bastion so the private zone resolves locally; it needs root on the workstation.

Nothing secret goes on the bastion: no IAM instance profile, no AWS keys, no pull secret, no
kubeconfig. It forwards TCP and nothing else. Teardown: run `tests/bastion.sh teardown` before
deleting the 01 stack — the bastion's network interface blocks subnet deletion until it is gone. In
ISO regions the same applies, using the region's own network instead of the internet.

## Order

The infra ID is fixed (the same `InfrastructureName` in every stack and in Ansible
`infrastructure_id`), so 01–03 can be created days before the ignition configs.

Parameter files come from `playbooks/cloudformation_preflight.yaml`. It checks the region first
(read-only: AZ count, VPC endpoint services, instance type offerings in every AZ used, and that
`rhcos_ami_id` is an available image in the region), then writes
`<cf_params_dir>/<stack>.json` for every stack whose inputs exist. Run it again after each stage.
Create a stack with:

```bash
aws cloudformation create-stack --stack-name <stack> --template-body file://<template> \
  --parameters file://<cf_params_dir>/<stack>.json [--capabilities CAPABILITY_NAMED_IAM]
```

0. Build or copy the RHCOS AMI into the region and set `rhcos_ami_id`. [openshift4-aws-rhcos-ami-import](https://github.com/dmc5179/openshift4-aws-rhcos-ami-import) imports the RHCOS VMDK as an AMI in any partition and prints the ID. It is required, with no list
   or default: ISO regions have no Red Hat published AMI, and AMI IDs differ per region. In ISO
   regions also set `region_ca` to the PEM of the CA that signs the region's AWS endpoints (S3
   included): it becomes 04's `RegionCertificateAuthority`, the only CA in the bootstrap's Ignition
   pointer config, so the bootstrap can fetch `bootstrap.ign` from S3. It also goes into
   `additionalTrustBundle`, with any `additional_cas`. Pass the root certificate only: a CloudFormation
   parameter value is limited to 4,096 bytes.
1. `iam_roles.yaml` (once per account; roles are shared across clusters).
2. `ansible-playbook cloudformation_preflight.yaml` → `<id>-vpc.json`. Create `01_vpc.yaml`.
   With an existing VPC (`cf_existing_vpc: true`), skip 01: see "Existing VPC and subnets" below.
3. Run the preflight again → `<id>-infra.json`, `<id>-security.json`. Create `02_cluster_infra.yaml`
   and `03_cluster_security.yaml`. Request DNS now:
   - `api-int` → `InternalApiLoadBalancerDnsName` (private zone);
   - `api` → `InternalApiLoadBalancerDnsName` for Internal, `ExternalApiLoadBalancerDnsName` (the
     partition's public zone, or the DNS that serves that network) for External.
4. When DNS works: Ansible `generate_ignition.yaml` (manifests, machine manifest removal, infra ID
   rewrite, ignition configs; in ISO partitions the installer misses, also the cloud CA, see below). Upload `bootstrap.ign` to `cf_bootstrap_ignition_location`. Then,
   within 12 hours:
5. Run the preflight again → `<id>-bootstrap.json`, `<id>-masters.json`, `<id>-worker-0.json` …
   (one per `worker_count`, at least 2). Create `04_cluster_bootstrap.yaml` and
   `05_cluster_master_nodes.yaml`.
6. `ansible-playbook cloudformation_targets.yaml` (checks 02's `Publish` against
   `ocp_cluster_publish`, then registers the nodes). Without Ansible:
   `aws elbv2 register-targets --target-group-arn <arn> --targets Id=<instance>,Port=<6443|22623>`
   for each target group and node.
7. `06_cluster_worker_node.yaml` once per worker parameter file (the docs require at least two
   compute machines during installation).
8. After `openshift-install wait-for bootstrap-complete`: rerun step 6 with
   `-e cf_targets_bootstrap_state=absent`, then delete the 04 stack. Then approve the compute
   nodes' pending CSRs — run this in a loop every 30 s until both workers are `Ready`:

   ```bash
   oc get csr -o go-template='{{range .items}}{{if not .status}}{{.metadata.name}}{{"\n"}}{{end}}{{end}}' | xargs -r oc adm certificate approve
   ```
9. `*.apps` → the router's load balancer (`oc -n openshift-ingress get svc router-default`). In ISO-F
   the default IngressController is `dnsManagementPolicy: Unmanaged` (`ingress_dns_management_policy`),
   because the ingress operator's Route 53 calls fail there, so this record is always yours to make.
   With `aws_private_zone_id` (and `aws_public_zone_id` for External) set, the ingress operator
   manages `*.apps` in those zones itself; otherwise `*.apps` is yours to create, as now — the
   operator finds the private zone by the installer's tags, which can fail in the ISO partitions.
   Where tag lookup works (commercial, tested 2026-12-07), the installer's DNS config names the
   public zone by ID and the private zone by tags (`Name <infra_id>-int`,
   `kubernetes.io/cluster/<infra_id>: owned`): create the private zone with exactly those tags (and have the public zone exist, for External) and the ingress operator
   manages `*.apps` itself, with no record to create by hand.

The region CA and the installer's `IsSecretRegion()`: the installer copies `additionalTrustBundle`
into the cloud-provider-config `ca-bundle.pem` and the bootstrap's `/opt/openshift/tls/cloud-ca-cert.pem`
only for the partitions `IsSecretRegion()` matches: `aws-iso` and `aws-iso-b`, every region in them
(it resolves the partition from the region with the SDK's regex). For any other ISO partition
(`aws-iso-f` in 4.22; `installer_secret_region_partitions` lists the covered ones) `generate_ignition`
does both, after `create manifests` and after `create ignition-configs`, so upload `bootstrap.ign`
after the role has finished.
`additionalTrustBundlePolicy` stays at its default in every region: AWS API clients read the CA from
`ca-bundle.pem`, and nodes from `user-ca-bundle`, whatever the policy.

## Teardown

The order that works, leaving nothing behind:

1. `openshift-install destroy cluster --dir <ignition_configs>` first. It deletes what the cluster
   created itself and CloudFormation doesn't know about: the router's load balancer and its security
   groups, the image registry's S3 bucket, the Route 53 records it manages, the private hosted zone
   when it carries the `kubernetes.io/cluster/<infra_id>: owned` tag, and the EBS volumes of PVCs.
   It also deletes cluster-tagged resources the stacks created; that is fine.
2. Delete the stacks in reverse order — every 06 worker stack, then 05 masters, 03 security,
   02 infra, 01 vpc (04 bootstrap is already gone after step 8). Deleting a stack whose resources
   `destroy` already removed succeeded every time:

   ```bash
   aws cloudformation delete-stack --stack-name <stack>
   aws cloudformation wait stack-delete-complete --stack-name <stack>
   # repeat for every 06 worker stack, then the 05, 03, 02 and 01 stacks, in that order
   ```

3. Delete the `iam_roles.yaml` stack only if no other cluster in the account uses the shared
   `openshift4-*` roles.
4. Empty and delete the bootstrap ignition S3 bucket (`cf_bootstrap_ignition_location`):

   ```bash
   aws s3 rm s3://<bucket> --recursive
   aws s3api delete-bucket --bucket <bucket> --region <region>
   ```

5. Delete the DNS records you created by hand in zones you keep: the public zone's `api` and
   `*.apps` records, if `destroy` did not.
6. Delete the local `ignition_configs` directory: it contains the cluster's root AWS credentials
   (`openshift/99_cloud-creds-secret.yaml`, embedded in `bootstrap.ign`) and the pull secret.

`cloudformation/c2s/tests/install-test.sh` is an end-to-end test runner that walks the Order and
Teardown steps.

## Egress: nat, nat-shared or none

01's `EgressMode` (Ansible `cf_egress_mode`):

| Mode | NAT gateways | Private route tables | Use |
|---|---|---|---|
| `none` (Ansible default) | none | one per AZ, no default route | disconnected: AWS APIs only through the VPC endpoints, images from the mirror registry |
| `nat` | one per AZ, each with an EIP | one per AZ, default route to that AZ's NAT gateway | egress that survives the loss of an AZ |
| `nat-shared` | one, in the first public subnet | one (`<id>-private`) for every private subnet | about a third of the NAT cost; cross-AZ traffic, and egress stops if that AZ fails |

In an ISO region a NAT gateway reaches the partition's network, not the commercial internet.

## Existing VPC and subnets

When the VPC and subnets already exist (for example, provided by the account owner), set
`cf_existing_vpc: true` with `vpc_id`, `private_subnet_ids` (1–3, one per AZ) and, for External,
`public_subnet_ids`. Then:

- no 01 stack: the preflight writes no `<id>-vpc.json`, and 02–06 get the VPC and subnets from those
  variables;
- the preflight checks, read-only, that every subnet exists and is in `vpc_id`, that the private subnets
  are in different AZs, and that `vpc_cidr` is one of the VPC's CIDRs (03 and 04 allow cluster traffic
  from `vpc_cidr`). Instance types are checked in the subnets' AZs;
- it warns, without failing, when the VPC has no endpoint for `s3`, `ec2` or `elasticloadbalancing` (the
  owner may provide a NAT or proxy instead), and when private subnets lack the
  `kubernetes.io/role/internal-elb` tag that the router's load balancer uses to pick subnets. For External,
  the public subnets need `kubernetes.io/role/elb`.

01's endpoint, NAT and network ACL settings don't apply: egress and endpoints are the VPC owner's.

## Existing security groups and instance profiles

When another team owns the security groups (for example, a central network team), set
`cf_existing_security_groups: true` with `cf_master_security_group_id` and `cf_worker_security_group_id`.
Then:

- no 03 stack: the preflight writes no `<id>-security.json`, and 04–06 get the two group IDs from those
  variables. 04 still creates the bootstrap's own group;
- the preflight fails, read-only, when a group doesn't exist, or (with `cf_existing_vpc`) isn't in
  `vpc_id`;
- it warns, without failing, when the master group has no ingress rule covering TCP 6443 or 22623, or the
  worker group none covering TCP 10250. The owner may allow that traffic another way, and 03's full
  rule set (see `03_cluster_security.yaml`) is theirs to provide.

Instance profiles are parameters of 04–06 already (`aws_instance_profiles`, default the
`openshift4-*-profile` names `iam_roles.yaml` creates). To use profiles another team made, set
`aws_instance_profiles` and skip `iam_roles.yaml`. On every run the preflight looks the three names up
and warns about any that don't exist.

`tests/install-test.sh` supports the same switch: with `cf_existing_security_groups` in the vars
file it creates no 03 stack, requires the two group IDs, and teardown never deletes them.

## ISO region notes

For `us-iso-*`, `us-isob-*` and `us-isof-*` (and mostly true in GovCloud):

- **TLS to the AWS endpoints.** The region CA (`region_ca`) signs every AWS endpoint in the region,
  so export `AWS_CA_BUNDLE=<region CA PEM file>` before running the playbooks or `aws-check.sh`:
  boto3 (behind the `amazon.aws` modules) and the `aws` CLI both need it to trust the endpoints.
  Keep `aws_ssl_enabled: true`: it sets `validate_certs` on the AWS modules, and when it is false
  the preflight's `aws` CLI calls add `--no-verify-ssl` instead, which works but trusts any
  certificate.
- **An AWS SDK that knows the partition.** boto3/botocore and the `aws` CLI v2 (which bundles its
  own botocore) take the endpoints from the SDK's partition data. An SDK older than a partition
  doesn't reject its regions: `us-isof-south-1` still matches the commercial partition's pattern,
  so every call goes to `amazonaws.com` and fails with a connection or TLS error. The preflight
  checks that boto3 on the helper host puts `aws_region` in the right partition and stops if not;
  keep the `aws` CLI current too (aws-cli 2.40.0 is known to have `aws-iso-f`). With a current SDK
  nothing else is needed for the global services: Route 53 (`route53.<suffix>`) and IAM
  (`iam.<global region>.<suffix>`, in ISO-F `us-isof-south-1`) resolve from the same data.
- **Read-only check for someone with access.** We have no ISO region access, so anything that can
  only be learned inside one is answered by `tests/iso-readonly-check.sh`, run by someone who has
  access and with the output sent back (`--out <file>`; `--only c1,c3` runs a subset). It refuses
  non-ISO regions, runs ten read-only checks (C1–C10: caller identity and SDK partition, endpoint
  services, IAM trust-principal forms, private zones and NLB aliases, which Route 53 and IAM
  endpoint names answer, the tagging API, CloudFront, private DNS suffixes, NLB security groups),
  masks every account ID as `<acct>`, and never prints credentials or resource names.

# Testing the c2s templates and playbooks outside the ISO regions

Goal: verify everything that can be verified in commercial AWS or GovCloud, so that what's left
unverified is only what exists solely in the ISO regions (`us-iso-*`, `us-isob-*`, `us-isof-*`).

Status 2026-12-09, T46 (full run): `install-test.sh --yes --iam` into an existing VPC (`cf_existing_vpc`, a `01_vpc.yaml` VPC with `nat-shared`), External, NLB security groups on, 4.22.18, `us-east-2`: every stage passed (iam through verify: all cluster operators healthy, 3 masters and 2 workers Ready, all three API target groups healthy) in about 45 minutes, and the trap teardown left nothing (checked independently; the VPC was kept). The private zone created with the installer's tags was enough for the ingress operator to manage `*.apps` itself (install-complete passed before the script wrote any wildcard record), and `destroy cluster` deleted that zone and the matching public records. No key or pull-secret material in the output or logs. The run found three script bugs, fixed: the parallel 04/05 result check, `-bootstrap` missing from teardown, and the wildcard record name (`*.<cluster>` instead of `*.apps.<cluster>`).

Status 2026-12-09, existing VPC: `install-test.sh` honours `cf_existing_vpc` (no 01 stack; the private zone goes into `vpc_id`; teardown never deletes that VPC). Dry run against a VPC built from `01_vpc.yaml` (`nat-shared`, 3 AZs) passes every stage, and the real `cloudformation_preflight.yaml` (read-only) accepts it: no 01 file, 02 gets the existing VPC, subnets and CIDR. A full install into an existing VPC has not run yet (T34 covered only preflight, 02 and 03).

Status 2026-12-09 (I2), commercial `us-east-2`: `install-test.sh --yes --stop-after dns` (External, NLB security groups on) passes bucket, vpc, infra-security and dns in about 10 minutes: the private zone is attached to the VPC with the installer's tags (`Name=<infra>-int`, `kubernetes.io/cluster/<infra>=owned`), `api`/`api-int` alias the internal NLB and the public `api` the external NLB, each NLB has one security group, and no key or pull-secret material reached the output or stage logs. A separate `--teardown-only` run found the zones by name and comment and left nothing behind (checked independently). The first teardown exposed a bad record filter (fixed: records are matched in jq, including Route 53's `\052` wildcard form). T46's full `--yes` run (a cluster) is still to do.

Status 2026-12-09: `generate_ignition` run for real against `us-east-2` with 4.22.18 (no AWS resources created): the built-in output callback works, the infra ID is rewritten everywhere including `cluster-api/`, `aws-creds` is written as `stringData`, the DNS config carries the public zone ID and the installer's tag-based private zone, and `aws_private_zone_id` / `aws_public_zone_id` replace them with explicit IDs that `create ignition-configs` accepts.

Status 2026-12-07, commercial `us-east-2`: all eight `stack-test.sh` scenarios pass, including `nlb-sg` and `nlb-sg-external` (T40, T41; NLBs created with one security group each, master rules sourced from them) and the new negative Rule (T42); results in `results/20261207-203744-us-east-2/`. Every test resource was deleted.

Status 2026-12-03, commercial `us-east-2`: L0, L1r (`aws-check.sh`, 15 passed) and L1 pass: the six `stack-test.sh` scenarios, `iam` (T8, T9 commercial half) and `byo-check.sh` (T32, T34, T35, T39; 19 passed). Every test resource was deleted afterwards. GovCloud and L2 not run yet. Note: CloudFormation accepts `create-stack` and then rolls the stack back when a Rule fails ("Parameter validation failed: assertion error: …"), so `stack-test.sh negative` waits and reads the stack events. `aws-check.sh` runs L0, L1r and L1 from the CLI with credentials from a file (see "CLI runner"). The rule parity in T18 is also checked offline: the rendered `security-group-rules.yml.j2` matches 03 (and 04's bootstrap group, A29) rule for rule.

## Levels

| Level | What | Where | Tool |
|---|---|---|---|
| L0 | cfn-lint against commercial, GovCloud and ISO region specs; yamllint; Ansible syntax; no literal partitions or suffixes; no security groups on NLBs; preflight and parameter-file logic with fake AWS answers | Local, no AWS calls | `tests/static.sh` (runs the remaining `*-offline.sh` tests) |
| L1r | Read-only calls against a real region, no cost: credentials, preflight (AZs, endpoint services, instance types, RHCOS AMI) and its negative cases, `validate-template`, instance profiles, `run-instances --dry-run` with the node parameters the 04-06 templates use | Commercial, then GovCloud | `tests/aws-check.sh --level read` |
| L1 | Create 01–03 (and `iam_roles.yaml`) with no instances, check what AWS built, delete | Commercial, then GovCloud | `tests/stack-test.sh <scenario> --region <r> --yes` |
| L2 | Full UPI install with the templates and playbooks: internal and external | Commercial (GovCloud if possible) | Run book below |
| L3 | What only an ISO region can show | ISO regions | Not here; see "ISO only" |

`stack-test.sh` without `--yes` only prints the commands. With `--yes` it tags every stack
`Purpose=c2s-template-test`, uses a throwaway infra ID (`c2st<MMDDhhmm>`), and deletes the stacks
on exit (`--keep` to inspect). `iam` refuses to run if `openshift4-*` roles already exist in the
account, because the role names are fixed. Cost of an L1 run: a few interface endpoints and NLBs for
minutes; `internal-nat` adds two NAT gateways.

## Matrix

C = commercial, G = GovCloud. "Link" names the Ansible side that has to agree with the template.

| # | What is verified | Templates / playbooks | Level | C | G | ISO only? |
|---|---|---|---|---|---|---|
| T1 | Templates valid in every region spec, including ISO | all | L0 | — | — | no (done locally) |
| T2 | `EgressMode=none`: no IGW, NAT or EIP; private subnets reach EC2/ELB/STS only through endpoints | 01 | L1 `internal-isolated` | ✓ | ✓ | no |
| T3 | `Publish=external` + `EgressMode=none`: public subnets and IGW, no NAT (P2) | 01 | L1 `external-isolated` | ✓ | ✓ | no |
| T4 | Subnet role tags: `internal-elb` on private, `elb` on public (A15, P2) | 01 | L1 | ✓ | ✓ | no |
| T5 | Internal and external NLBs have **no security groups**, correct scheme (P1) | 02 | L1 | ✓ | ✓ | Design choice, not an ISO limit (ISO NLBs accept SGs); commercial shows the template creates them SG-less. With `NlbSecurityGroups=yes` they carry exactly one each: T40, T41 |
| T6 | 6443 from `ExternalApiAllowedCidr` only for external (P1) | 03 | L1 | ✓ | ✓ | no |
| T7 | Rules reject external without `PublicSubnets` / `ExternalApiAllowedCidr` | 02, 03 | L1 `negative` | ✓ | — | no |
| T8 | `${AWS::Partition}` in ARNs: bootstrap S3 resource is `arn:aws-us-gov:…` in GovCloud (A18, B3) | iam_roles | L1 `iam` | ✓ | ✓ (the real test) | ISO partition names only |
| T9 | `ec2.${AWS::URLSuffix}` trust principal works (B1) | iam_roles | L1 `iam`, L2 | ✓ | ✓ | **yes** for the ISO suffixes (`c2s.ic.gov`, `sc2s.sgov.gov`, `csp.hci.ic.gov`): commercial and GovCloud both use `amazonaws.com` |
| T10 | `VpcEndpointServicePrefix` plumbing (B2) | 01 | L1 | ✓ (`com.amazonaws`) | ✓ | **yes** for the ISO prefix values |
| T11 | Fixed infra ID: 01–03 created first, `generate_ignition` rewrites the random ID, no leftovers (C3, C6) | 01–06, `generate_ignition` | L2 | ✓ | | no |
| T12 | Bootstrap boots from `s3://`: with `RegionCertificateAuthority` empty in commercial, its pointer config has no CA list (B5) | 04 | L2 | ✓ | | Region CA trust: see T19 |
| T13 | Instance profiles from parameters, IMDSv2 `required`, gp3, `m5.xlarge` bootstrap (A5, A10, A16, A17) | 04–06, iam_roles | L2 | ✓ | | Instance type and gp3 availability per ISO region (B6) |
| T14 | `cloudformation_targets.yaml`: Publish check stops on a mismatch; registers bootstrap and masters in `aint`/`sint` (+`aext`); `cf_targets_bootstrap_state=absent` removes bootstrap (P3, P4). **Link:** 02 `Publish` output ↔ `ocp_cluster_publish` | 02, 04, 05, `provision_aws` | L2 | ✓ | | no |
| T15 | External API reachable through `<id>-ext` from `ExternalApiAllowedCidr`, refused from elsewhere; health checks pass with SG-less NLB (P1, P3) | 02, 03 | L2 | ✓ | | Only "which network is the partition's internet" |
| T16 | External ingress: router NLB is internet-facing in the `elb`-tagged public subnets. **Link:** IngressController `scope` from `ocp_cluster_publish` ↔ 01 tags | 01, `generate_ignition` | L2 | ✓ | | no |
| T17 | Internal ingress: router NLB internal, in `internal-elb` subnets | 01, `generate_ignition` | L2 | ✓ | | no |
| T18 | Retired 2026-12-09: tested the direct Ansible path (install_aws.yaml), which was removed; see git history. | — | — | — | — | — |
| T19 | Ignition trusts the region CA from `RegionCertificateAuthority`, the only CA in the bootstrap pointer config (B5). Commercial stand-in: serve `bootstrap.ign` over HTTPS from a host in the VPC with a private CA, set `region_ca` to that CA, use an `https://` `cf_bootstrap_ignition_location`; the bootstrap must boot | 04, preflight | L2 | ✓ (mechanism) | | **yes**: which CA ISO S3 presents (the region CA) |
| T20 | Disconnected behaviour: `EgressMode=none` + mirror registry + endpoints, nothing reaches the commercial internet | 01, `generate_ignition` (mirror, `additionalTrustBundle`) | L2 | ✓ | ✓ | ISO endpoint names in install-config (`serviceEndpoints`) |
| T21 | Preflight logic: AZ cap/lowering, endpoint and instance type failures, one parameter file per stack and per worker, the same `InfrastructureName` everywhere (B6, B7, B8, C1, A23) | `cloudformation_preflight.yaml` | L0 `preflight-offline.sh` | — | — | no (done locally, passes) |
| T22 | Preflight against a real region, read-only: a 3-AZ region gives 3; a region where the account sees 2 AZs (often `us-west-1`) gives 2 and 01 then creates 2 private subnets in the same AZs the preflight chose (checks the `Fn::GetAZs` name-order assumption) (B7) | `cloudformation_preflight.yaml`, 01 | L1 | ✓ | ✓ | AZ counts of ISO regions |
| T23 | Endpoint check against real `describe-vpc-endpoint-services`: passes with `com.amazonaws`; a wrong `cf_vpc_endpoint_service_prefix` fails before any stack exists and names the region's real S3 service (B8) | `cloudformation_preflight.yaml` | L1 | ✓ | ✓ | **yes** for the ISO prefix and service list |
| T24 | Instance type check against real offerings: default types pass; a type the region lacks (for example a new family in GovCloud) fails naming type@zone (B6) | `cloudformation_preflight.yaml` | L1 | ✓ | ✓ | ISO instance families |
| T25 | Stacks created from the generated parameter files (`--parameters file://…`) for 01–06, `worker_count` 06 stacks (C1, A23) | preflight, 01–06 | L2 | ✓ | | no |
| T26 | `CreateNetworkAcl=yes`: every subnet uses the stack's ACL; the cluster still installs (A22) | 01 | L1 `nacl`, L2 | ✓ | | no |
| T27 | Machine API manifests removed: after install, `oc get machines,machinesets,controlplanemachinesets -n openshift-machine-api` lists none (worker MachineSets only with `keep_worker_machinesets`) (C7) | `generate_ignition` | L2 | ✓ | | no |
| T28 | RHCOS AMI: missing or malformed `rhcos_ami_id` stops the preflight and `generate_ignition`; an ID the region doesn't have, or a pending image, fails the preflight before any stack exists. Real region: a commercial AMI ID from another region must fail (P10) | preflight, `generate_ignition`, `provision_aws` | L0 `preflight-offline.sh`, L1 | ✓ | ✓ | Which AMI the customer built |
| T29 | install-config `serviceEndpoints` per partition from `aws_region` (IAM and Route 53 global per partition, `elasticloadbalancing` name), none for commercial and GovCloud, override list wins (P16) | `generate_ignition` | L0 `generate-ignition-offline.sh` | — | — | **yes**: whether the ISO endpoints answer at those names (checked against the SDK partition data only) |
| T30 | Region CA and cloud CA workaround offline: `region_ca` required in ISO regions, PEM only, at most 4,096 bytes as a data URL, decodes back to the PEM in 04; `additionalTrustBundle` = `region_ca` + `additional_cas` and stays valid YAML; policy left default; IngressController `Unmanaged` in ISO-F; R1 runs only for ISO partitions `IsSecretRegion()` misses (`us-isof-*`, not `us-iso-west-1` or `us-isob-west-1`) and writes `ca-bundle.pem` and the bootstrap `cloud-ca-cert.pem` (B5, B5a, B5b, C8, R1) | preflight, `generate_ignition` | L0 `preflight-offline.sh`, `generate-ignition-offline.sh` | — | — | Whether ISO-F components then trust the endpoints |
| T31 | Retired 2026-12-09: tested the direct Ansible path (install_aws.yaml), which was removed; see git history. | — | — | — | — | — |
| T32 | EC2 accepts the node instance parameters the 04-06 templates use: `run-instances --dry-run` with the RHCOS AMI, gp3 root, IMDS hop limit 2 and the master instance profile in a given subnet | `provision_aws` | L1r `aws-check.sh --subnet` | ✓ | ✓ | gp3 and the instance types in each ISO region |
| T33 | `EgressMode=nat-shared`: one NAT gateway and EIP, one private route table (`<id>-private`) holding every private subnet with the default route to that NAT gateway; the S3 gateway endpoint on that table. Ansible accepts `nat-shared` and passes it to 01 (A31) | 01, preflight | L0 `preflight-offline.sh`, L1 `internal-nat-shared` | ✓ | ✓ | no |
| T34 | Existing VPC (`cf_existing_vpc`): no 01 file; 02–06 take `vpc_id` and the subnets from the variables; the preflight fails on a subnet that is missing, in another VPC, or sharing an AZ, on `vpc_cidr` not being a VPC CIDR, and on External without public subnets; it only warns about missing endpoints and `internal-elb` tags; instance types checked in the subnets' AZs. Real region: create 01 with `stack-test.sh internal-isolated --yes --keep` as the "existing" VPC, set `cf_existing_vpc` to its outputs, run the preflight, create 02 and 03 from the files (A32) | preflight, params, 02–06 | L0 `preflight-offline.sh`, L1 by hand | ✓ | ✓ | no |
| T35 | Existing security groups (`cf_existing_security_groups`): no 03 file; 04–06 take the two group IDs; the preflight fails on a missing group or one outside `vpc_id`, warns on master without 6443/22623 or worker without 10250 (an all-protocol rule counts); missing instance profiles are warned about, not failed. Real region: 03 from `stack-test.sh internal-isolated --yes --keep` as the "existing" groups (A30) | preflight, params, 04–06, install-test.sh | L0 `preflight-offline.sh`, L0 `dryrun-matrix-offline.sh` (install-test.sh: no 03 stack, teardown keeps the groups), L1 by hand | ✓ | ✓ | no |
| T36 | Retired 2026-12-09: tested the direct Ansible path (install_aws.yaml), which was removed; see git history. | — | — | — | — | — |
| T37 | Retired 2026-12-09: tested the direct Ansible path (install_aws.yaml), which was removed; see git history. | — | — | — | — | — |
| T38 | Pinned dependencies: `ansible-galaxy collection install -r playbooks/requirements.yml` and `pip install -r playbooks/requirements.txt` in a clean environment, then every AWS playbook passes `--syntax-check` (P9) | `playbooks/requirements.*` | L0 by hand | — | — | no |
| T39 | Retired 2026-12-09: tested the direct Ansible path (install_aws.yaml), which was removed; see git history. | — | — | — | — | — |
| T40 | `NlbSecurityGroups=yes`, internal: the internal NLB has exactly one security group and it is 02's `InternalLbSecurityGroupId` output; that group allows 6443 and 22623 from the VPC CIDR (02's `VpcCidr`, taken from 01's `VpcCidr` output); the master SG accepts 6443 sourced from the NLB group (03's conditional `SourceSecurityGroupId` rules). With `NlbSecurityGroups=no` (the default) the NLBs stay SG-less as in T5. **Link:** Ansible passes `NlbSecurityGroups`/`VpcCidr` to 02 and `InternalLbSecurityGroupId` to 03 | 01, 02, 03 | L1 `nlb-sg` | ✓ | ✓ | no |
| T41 | `NlbSecurityGroups=yes` + Publish external: the external NLB has exactly one security group and it is 02's `ExternalLbSecurityGroupId` output, allowing 6443 from `ExternalApiAllowedCidr`; the internal NLB carries its group too. **Link:** Ansible also passes `ExternalApiAllowedCidr` to 02 and `ExternalLbSecurityGroupId` to 03 | 02, 03 | L1 `nlb-sg-external` | ✓ | ✓ | no |
| T42 | Rules: 02 rejects `NlbSecurityGroups=yes` without `VpcCidr` (the yes+external `ExternalApiAllowedCidr` rule is the same mechanism, covered by `negative`'s existing shape) | 02 | L1 `negative` | ✓ | — | no |
| T43 | `generate_ignition` offline: `99_cloud-creds-secret.yaml.j2` renders `stringData` (not `data`) with the raw key values verbatim, `aws_session_token` omitted when empty and kept when set, valid YAML, nothing calls kubectl/oc; the infra-ID rewrite in `tasks/main.yml` covers manifests/*.yaml and .yml, openshift/, cluster-api/ and cluster-api/machines/ plus `.openshift*`, and fails when a file outside those globs (e.g. `auth/kubeconfig`) still carries the random ID | `generate_ignition` | L0 `ignition-fixes-offline.sh` | — | — | no |
| T44 | `aws_nlb_security_groups` Ansible side: 02's parameter file gets `NlbSecurityGroups=yes`, `VpcCidr` (+ `ExternalApiAllowedCidr` when external) and 03's file gets `InternalLbSecurityGroupId`/`ExternalLbSecurityGroupId` from 02's outputs; with `Publish=Internal` 02 has no `ExternalApiAllowedCidr` and 03's `ExternalLbSecurityGroupId` is written empty (an internal 02 has no such output); until 02 exists 03 is not written and the next steps say it is pending on `t1-infra` with `NlbSecurityGroups=yes`; flag off (default) writes 02 and 03 byte-identical to before, with no NLB keys. Template side and the 02-outputs link: T40, T41 | preflight, params | L0 `preflight-offline.sh` | — | — | no |
| T45 | Retired 2026-12-09: tested the direct Ansible path (install_aws.yaml), which was removed; see git history. | — | — | — | — | — |
| T46 | Full UPI install through the c2s CloudFormation path, driven by the playbooks (the L2 run book above, step 7, in script form): iam (with `--iam`), ignition bucket, 01–03 (preflight between 02 and 03), private zone + api/api-int (+ public `api` when External) alias records from 02's outputs, `generate_ignition` (metadata `infraID` checked), 04+05 in parallel + target registration + one 06 stack per worker parameter file, bootstrap-complete → bootstrap deregistered and its stack deleted, CSR auto-approval + install-complete, then clusteroperators/node counts/target-group health, and teardown (destroy cluster, stacks in reverse, bucket, DNS, local ignition dir, scoped leftover check). Stages selectable with `--from`/`--stop-after`; without `--yes` it prints every command with placeholders and calls nothing; stage logs are redacted (pullSecret/auths, AWS key shapes, `password` lines) and ansible runs without `-v` | 01–06, `iam_roles`, preflight/params, targets, `generate_ignition` | L2 `install-test.sh` | ✓ | — | ISO-F `*.apps` DNS and `region_ca` in the bootstrap pointer config (README "Order" 0, 9) |
| T47 | `install-test.sh` ISO region inputs (C5): the AWS partition is derived from the `aws_region` prefix (`us-iso-*`→`aws-iso`, `us-isob-*`→`aws-iso-b`, `us-isof-*`→`aws-iso-f`, `us-gov-*`→`aws-us-gov`, else `aws`) and printed in the header; in an ISO partition the run exits 2 before any stage when `region_ca` is empty (the playbooks and 04 need it; a dry run fails too) and, for a `--yes` run, when `AWS_CA_BUNDLE` is unset or not a readable file (the aws CLI, boto3 and `openshift-install` all need it to trust the endpoints) — a dry run only warns about the bundle and still exits 0; `region_ca` and the AWS_* values are never printed, the `AWS_CA_BUNDLE` path is. Verified with dry runs only (exit codes, messages, no AWS calls) | `install-test.sh` | L0 (dry runs) | — | — | **yes**: whether the real region CA and `AWS_CA_BUNDLE` make every endpoint in the region trusted |
| T48 | `install-test.sh` writes `*.apps` only when needed (C6): for each zone the script owns (the private zone without `aws_private_zone_id`, the public one for External without `aws_public_zone_id`) it lists the zone's records first and keeps out when a `*.apps.<cluster>.<base>.` record already exists — matched in jq in both Route 53 spellings (`\052.apps...` and `*.apps...`), not a JMESPath filter — and `ingress_dns_management_policy` is Managed ("kept: *.apps in zone … (managed by the ingress operator)"; the 2026-12-09 T46 run showed the operator writes it for a tag-carrying zone); a missing record or an Unmanaged policy (ISO-F default) writes the alias as before. Teardown unchanged (`purge_records` already matches both spellings). The jq filter is offline-tested in `apps-records-offline.sh` (extracts the programs from the script); dry runs print the lookup and the decision rule | `install-test.sh`, `apps-records-offline.sh` | L0 (filter offline, dry runs) | — | — | ISO-F: the operator never writes there, so the script's Unmanaged write is the only thing creating `*.apps` |
| T49 | install-config ISO `serviceEndpoints` extras (F1): the built list also carries `tagging` (`https://tagging.<region>.<suffix>`, on by default via `aws_service_endpoints_tagging`: tag-based zone lookup, `openshift-install destroy`) and `sts` (`https://sts.<region>.<suffix>`, off by default via `aws_service_endpoints_sts`: only with short-term credentials, set together with `cf_create_sts_endpoint`/01 `CreateStsEndpoint=yes` for ccoctl); `tagging=false` drops it; commercial/GovCloud still render no `serviceEndpoints`; an explicit `aws_service_endpoints` list still overrides everything | `generate_ignition` | L0 `generate-ignition-offline.sh` | — | — | Whether the ISO `tagging`/`sts` endpoints answer at those names (SDK partition data: both regional in aws-iso, aws-iso-b and aws-iso-f) |
| T50 | AWS SDK partition check (C7 F7): in `us-iso*` regions the preflight asks botocore on the helper host for `aws_region`'s partition and fails, before any AWS call, when it isn't the one the prefix names (an SDK older than ISO-F puts `us-isof-*` in the commercial partition); skipped outside the ISO partitions | `cloudformation_preflight` | L0 `preflight-offline.sh` (fake old SDK fails; host SDK passes; commercial skips) | — | — | The `aws` CLI's bundled botocore is not checked (README "ISO region notes") |
| T51 | SSH bastion for the Internal access path (I5): `bastion.sh create` reads VpcId/PublicSubnetIds from the 01 stack (one describe-stacks call) and fails clearly when there is no public subnet (Publish=Internal + EgressMode=none: 01's `DoPublic` condition creates no `PublicSubnetIds` output); `--ssh-cidr` must be a single host `/32`, refused (0.0.0.0/0 or wider) before any AWS call; AMI only from the required `--ami` (no Systems Manager lookup; a missing or non-`ami-` value is refused before any AWS call); generates an ed25519 key `<prefix>-bastion` (mode 600), imports it as key pair `<prefix>-bastion`, creates SG `<prefix>-bastion` in the VPC with exactly one ingress rule (tcp/22 from the /32), and runs the instance in the first public subnet with a public IP, IMDSv2 `HttpTokens=required`, **no IAM instance profile and no user data**, tags Name=<prefix>-bastion on instance and volume; prints the public IP and ready-to-paste `ssh -D 127.0.0.1:1080` and `HTTPS_PROXY=socks5://… NO_PROXY=…` lines (`info` prints the same from the tag). `teardown` is idempotent, in order: terminate instances + wait, delete SG (looked up by group name, retry for the ENI race), delete key pair, remove local keys, then a leftover check (instances, SG, key pair) with PASS/FAIL lines and exit 1 on any FAIL; `--dry-run` prints every AWS command and makes no AWS calls. All under `set -euo pipefail` with the stub-tested call shapes | `bastion.sh` | L0 `bastion-offline.sh` (stub `aws` with canned JSON and a state file so post-delete lookups answer gone: create call order, /32 refusal, `--ami` skips SSM, dry run zero calls, teardown order, empty teardown exits 0) | — | — | L1: a real create + info + teardown round trip against a real VPC |
| T52 | `install-test.sh` `--keep` and SIGINT (offline): on SIGINT to the process group during `install` (the terminal Ctrl-C shape; the run gets its own group via `set -m`) the script exits, the CSR loop and its `sleep 30` child are gone (the loop's TERM/INT handler kills the in-flight sleeper, so `kill_csr_loop` orphans nothing) and the trap runs teardown; with `--keep` a run through `verify` prints "teardown skipped (--keep)" and calls no delete, and SIGINT with `--keep` runs no teardown either. Stubs (aws/oc/openshift-install/ansible-playbook/sleep) return canned answers and log argv; the sleeper carries the run marker (`exec -a`) so pgrep can prove no orphan | `install-test.sh` | L0 `keep-interrupt-offline.sh` (stubbed, commercial us-east-2, `--from install`) | — | — | A pid-only SIGINT (not a terminal) defers the trap until the foreground `wait-for` returns; the real Ctrl-C path is the group signal the test sends |
| T53 | Read-only checks for an ISO partition, run by someone who has access and sends the output back: `iso-readonly-check.sh --region <us-iso*-...> [--out FILE] [--only id,...]` refuses non-`us-iso[bf]?-` regions, derives partition/suffix/global region from the prefix (us-iso-*→aws-iso/c2s.ic.gov/us-iso-east-1, us-isob-*→aws-iso-b/sc2s.sgov.gov/us-isob-east-1, us-isof-*→aws-iso-f/csp.hci.ic.gov/us-isof-south-1), INFOs when `AWS_CA_BUNDLE` is unset, then runs 10 read-only checks (C1 caller-identity ARN partition; C2 `aws --version` + botocore partition for the region, old-SDK `botocore.utils` fallback; C3 which `com.amazonaws.<region>.{s3,ec2,elasticloadbalancing,sts}` endpoint services exist plus the distinct name prefixes seen (F4); C4 IAM trust policies naming `ec2.<suffix>` vs `ec2.amazonaws.com`, counts only (F5); C5 private zone count + alias-to-NLB record count in up to 3 zones (F6); C6 which of `route53.<suffix>`, `route53.<region>.<suffix>`, `iam.<global-region>.<suffix>` answer via `--endpoint-url` (P17); C7 tagging API reachable (T49); C8 CloudFront present + botocore regions (Q8); C9 EC2 private DNS suffixes only — `.‹region›.compute.internal` vs `.ec2.internal` for no_proxy; C10 NLBs with/without SecurityGroups). Output is shareable: every call is describe-/list-/get- (or `--version`), any 12-digit number is masked `<acct>` (errors' first lines too), credentials and role/zone/instance names never print; a failing call is reported and never stops the rest | `iso-readonly-check.sh`, `iso-readonly-check-offline.sh` | L0 `iso-readonly-check-offline.sh` (stub aws logging argv + stub python; asserts read-only-only calls, masking, us-east-1 refusal, C1 mismatch FAIL, failing-call resilience, `--only`, `--out`) | — | — | L1r: the real run needs someone with ISO credentials; C2/C8 use `ISO_CHECK_PYTHON` to point at the host's python (botocore ≥ ruleset era uses `Session.get_partition_for_region`, older uses `botocore.utils`) |
| T54 | `install-test.sh` dry-run matrix (offline): without `--yes` every `aws`/`ansible-playbook`/`openshift-install`/`oc` command is printed and nothing is called (guard stubs on PATH fail the case if reached); External vs Internal (01 deploy, the `publish:` header, the public-zone lookup and the external NLB outputs only when external), `cf_existing_vpc` (no 01, the given `vpc_id` in the private zone's `VPCId`, teardown keeps it), `cf_existing_security_groups` (no 03, the two group IDs only in the teardown "kept" line, teardown deletes no 03 stack but still 02), `aws_nlb_security_groups` yes/no (both reach the 02 create), `cf_existing_security_groups` without the group IDs exits 2 naming them before any stage, and no fake vars-file secret (AWS example key, secret key, pull secret) reaches any output line | `install-test.sh` | L0 `dryrun-matrix-offline.sh` (commercial us-east-2, `--stop-after teardown`) | — | — | Dry-run limit: parameter values (Publish/NlbSecurityGroups/the group IDs into 04–06, `ExternalApiAllowedCidr` into 03) live in the preflight-written files and are never printed; the file contents are T35/T40's checks |
| T55 | playbooks never write `~/.kube`; every role defaults `kubeconfig` to `{{ ignition_configs }}/auth/kubeconfig` | `generate_ignition`, day-2 role defaults | L0 `static.sh` | — | — | no |
| T56 | `install-test.sh` resumed-run and secret cleanup regressions: `--from install` restores the script-owned private zone by exact name/private/comment and the External public zone by exact base-domain name (explicit `aws_private_zone_id`/`aws_public_zone_id` still win; Internal needs no public zone), fails clearly before a Route 53 write when a required zone is absent, and uses the restored IDs for `*.apps`; log redaction masks standalone 12-digit account IDs without changing AWS-key/password redaction or a longer digit run; teardown removes the saved `<cluster>-install-config.yaml` and a generated SSH key pair only when the configured key is under `mirror_base`, checks both are gone, and leaves an external key untouched | `install-test.sh` | L0 `resume-offline.sh` (stubbed `aws`/`oc`/installer; resumed External success/missing-zone failure, direct redactor input, real temp-file teardown plus dry-run output) | — | — | no |
| T57 | Disconnected simulator isolation: the consolidated template lints for commercial and GovCloud; the cluster Squid list contains only the explicit OCP 4.22 AWS endpoints (no Red Hat/Quay/OpenShift/CloudFront or broad AWS/S3 suffix); RHUI is mirror-subnet-only; the conditioned mirror subnet is excluded from cluster outputs and owns the registry; the account-scoped S3 gateway endpoint, untagged VPC and pinned mirror-registry 2.0.13 URL are present; prohibited legacy/SSM strings remain absent; and every UserData script passes `bash -n` after substitution ; egress hardening from an adversarial review: `ssl_bump terminate step3 all`, `host_verify_strict on`, 3128 on localhost, `iptables -P FORWARD DROP` | `disconnected_vpc.yaml` | L0 `simulator-offline.sh` | — | — | Live stack creation, FIPS reboot and OMR install remain L2 |
| T58 | Simulator Squid boots: `simulator-squid-container.sh` renders the NAT user data for us-east-1, us-east-2, us-gov-west-1, us-gov-east-1 with `CreateMirrorHosts` true and false, runs the Squid part in a UBI 9 container (squid 5.5, as RHEL 9), and checks Squid starts and denies quay.io; found the `s3.<region>` + `.s3.<region>` overlap that made Squid exit (FATAL) on every stack. intercept test (iptables REDIRECT in the container, mirror and cluster sources: AWS endpoints open, RHUI only for the mirror source, quay.io/Google/SNI spoof/Host spoof blocked) found that Squid must trust Red Hat's Entitlement CA for RHUI (first live S3 failure); `simulator-offline.sh` now also checks the rendered lists for overlaps, the Squid CA option, the registry installing the AWS CLI before dnf, and `bash -n` on the bastion/registry user data and their phase-2 scripts (previously skipped) | `disconnected_vpc.yaml` | L0 optional (podman, UBI repos) | — | — | no |

## CLI runner (`aws-check.sh`)

Credentials come from a file, by default `secrets/aws.env` relative to the current directory (`--env`
for another path). It is parsed, not sourced; only these keys are read:

```sh
AWS_ACCESS_KEY_ID=...
AWS_SECRET_ACCESS_KEY=...
AWS_SESSION_TOKEN=...      # temporary credentials only
AWS_REGION=us-east-1       # or pass --region
# AWS_PROFILE, AWS_DEFAULT_REGION and AWS_CA_BUNDLE are also accepted
```

Keep it mode 600 and out of git: the runner warns about group or world read access and refuses a file
inside a git work tree unless it is ignored (`secrets/` is in this repo's `.gitignore`). It never prints the
values. Results go to `tests/results/<time>-<region>/` (ignored by git): `summary.txt` plus one log per
step. At the end it scans that directory for the secret values and fails if it finds one.

| Command | Level | Rows | AWS cost | Run time |
|---|---|---|---|---|
| `aws-check.sh --level static` | L0 | T1, T21, T28–T30 | none (no AWS calls, no credentials) | 2 min |
| `aws-check.sh` (`--level read`) | L0 + L1r | T22–T24, T28 (real region), T32 with `--subnet`, plus `validate-template` for every template | none (read-only; `run-instances --dry-run` launches nothing) | 5 min |
| `aws-check.sh --level stacks` | L1 dry run | prints the `stack-test.sh` commands | none | 1 min |
| `aws-check.sh --level stacks --yes` | L1 | T2–T7, T10, T26, T33 (`--scenarios` to pick; `iam` isn't in the default list because it refuses if the fixed role names exist) | interface endpoints and NLBs for minutes per scenario; `internal-nat` adds two NAT gateways. Under US$2 for all six | 30–45 min |
| `aws-check.sh --level all --yes` | all of the above | | | 45 min |

Options: `--ami` (default: newest `rhcos-4*` x86_64 image from Red Hat's commercial owner account
531415883065; required in GovCloud and ISO), `--subnet` (enables T32), `--region-ca <pem>` (ISO: sets
`region_ca` for the preflight and `AWS_CA_BUNDLE` for the CLI).

Permissions L1r needs: `sts:GetCallerIdentity`, `ec2:Describe*`, `cloudformation:ValidateTemplate`,
`iam:GetInstanceProfile`, and for T32 `ec2:RunInstances` and `iam:PassRole` on the profile's role (the
dry run checks them without launching). L1 needs CloudFormation, VPC, ELB and (for `iam`) IAM create and
delete rights.

### Test plan: effort and delegation

The credentials stay with Claude's shell and Dan. Nothing that holds them, and no command that uses them,
goes to `maas-ask` or OpenCode. What can be delegated is work on the results after the leak scan has
passed, and offline test code.

| Step | What | Dan's effort | Claude effort | AWS cost | Can be delegated | Acceptance check |
|---|---|---|---|---|---|---|
| 1 | L0 (`--level static`) | none | 2 min (done on every change) | none | no (already automatic) | `static.sh` exits 0 |
| 2 | Write `secrets/aws.env` for a commercial account | 5 min | none | none | no (credentials) | runner prints "read N key(s)" |
| 3 | L1r commercial: `aws-check.sh` (+ `--subnet` for T32) | approve the run | 10 min run and read | none | `maas-ask` can triage failing logs from `results/` after the leak scan passes | `summary.txt` 0 failed |
| 4 | L1r GovCloud: same with a GovCloud `aws.env` and `--ami` | 10 min (account, AMI) | 10 min | none | same as 3 | same as 3 |
| 5 | L1 commercial: `--level stacks`, then `--yes` | approve the spend | 45 min run, 15 min review | under US$2 | `maas-ask`: draft `results/<date>-<region>.md` from the logs | every scenario PASS, no stacks tagged `Purpose=c2s-template-test` left |
| 6 | L1 GovCloud (T8 `iam` is the important one there) | approve; check no `openshift4-*` roles exist | 45 min | under US$2 | same as 5 | same as 5, T8 ARNs show `aws-us-gov` |
| 7 | L2 commercial, CloudFormation path, Internal then External (run book) | 1 day: mirror registry, approvals | 1 day of runs and checks | about US$10–30 per day of cluster time | OpenCode worker: turn the run notes into the results file and add any offline test a failure suggests (acceptance: `static.sh`); never the install itself | the T-rows marked L2 pass |
| 8 | Retired 2026-12-09: tested the direct Ansible path (install_aws.yaml), which was removed; see git history. | — | — | — | — | — |
| 9 | ISO read-only check (T53), run by someone with ISO access, output sent back | none (no ISO access; find someone who has) | read the returned output | none (read-only calls in the ISO account) | no (the run itself); `maas-ask` triage of the returned output | the C1–C10 output, account IDs masked |
| 10 | Optional, when there is time: full install creating its own VPC — External, NLB security groups on (the T46 shape without `cf_existing_vpc`) | approve the spend | 2 h run and teardown | cluster time, one NAT gateway, NLBs | never the install; results file from the logs after the leak scan passes (OpenCode worker) | results file; teardown leaves nothing |
| 11 | Optional: Internal install through `tests/bastion.sh` (T51), including `--keep` | approve the spend | 2–2.5 h | cluster time, NAT gateway, t3.micro bastion | same as 10 | the proxy proof lines pass; results file |
| 12 | Optional: full install inside the disconnected simulator VPC (`cloudformation/disconnected_vpc/disconnected_vpc.yaml`; needs one `RhelAmiId`, RHEL 9 with RHUI) | approve; RHUI-enabled RHEL 9 AMI | 3 h | cluster time; the VPC brings its own NAT, helper and registry | same as 10 | results file |
| 13 | Optional: `cf_existing_security_groups` in a full install | approve | +30 min on top of step 10 | as step 10 | same as 10 | teardown keeps the caller's groups |

Step 10 result, 2026-12-12, commercial `us-east-2`, OCP 4.22.18 (attempt 3; Codex ran it, Claude verified): `install-test.sh --yes --iam` in three groups (`--stop-after dns`, `--from ignition --stop-after bootstrap`, `--from install`), External, NLB security groups on, own VPC stack. Every stage passed (bootstrap 17m28s, install 14m12s); 34 cluster operators Available, none Degraded or Progressing; 3/3 control-plane and 2/2 worker nodes Ready; all three target groups healthy; C6 printed "kept: *.apps" in both zones (the ingress operator manages them). Teardown passed and an independent check found only the sandbox stack, no VPC, EIP, instance, load balancer, volume, zone, bucket or role, and an empty `mirror_base`. Attempt 1 found the `~/.kube` write (T55); attempt 2 found the lost zone IDs on `--from install` and the leftover install-config and SSH key (T56); attempt 3 found the verify stage calling AWS with the placeholder ARN in live runs (fixed: dry runs only).

Simulator live result (S3 + S2), 2026-12-13/14, commercial `us-east-2`, `CreateMirrorHosts=true`, `FipsMode=Disabled`,
three AZs, RHEL 9.9 hourly RHUI AMI, OCP 4.22.18 tools (Codex ran it, Claude verified cleanup): runs 1-3 failed and each
found a boot-script bug, fixed with an offline guard: Squid did not trust RHUI's Entitlement CA (`8e99c1e`); phase 2's
`dnf update` upgraded systemd and dropped a synchronous `systemctl start` (false FAILURE, `7a247aa`); `runuser` from a
root-only directory (`b28c80c`). Run 4 (`b28c80c`) passed: `CREATE_COMPLETE` in 17 min; bastion tools, registry
login, Quay containers, file modes and no password in boot logs all pass; from a cluster private subnet only the AWS
endpoints answer (quay.io, registry.redhat.io, mirror.openshift.com, cdn.redhat.com, RHUI, Google, developers.redhat.com,
global S3, CloudFront, other TCP ports, UDP DNS and ICMP all blocked; SNI and Host-header spoofs blocked); the registry
reaches RHUI, not quay.io; teardown left nothing. Skipped: foreign-bucket check (no public us-east-2 bucket found).
Follow-ups fixed after run 4 (offline-verified, not yet live): Squid logged no SNI because the template redefined the
built-in `squid` log format (now `simulator`, checked by T58); the registry's AWS CLI was runnable only by root. Both
verified live in S4.

Simulator S4 (`FipsMode=Enabled`), 2026-12-14, same account/AMI: run 1 (`145a6e4`) created the stack in FIPS mode but
SSH to the FIPS hosts failed: RHEL 9 FIPS rejects ED25519 keys (`44e9602` documents that an RSA `KeyName` is needed).
Run 2 (`44e9602`, RSA key) passed all 37 checks in 23 min: FIPS enabled on bastion and registry after the reboot (kernel
flag 1, policy FIPS), `openshift-install` -> `openshift-install-fips`, Quay mirror registry runs and accepts login on
the FIPS host, RHUI `dnf` works from the FIPS registry, `ec2-user` runs the AWS CLI, Squid logs SNI + action, reduced
S2 egress and spoof checks pass; deletion by exact recorded IDs only, the other cluster in the account untouched.

Simulator S4c (FIPS AMI via `MirrorHostsAmiId`), 2026-12-14, commit `7f54eaa`: NAT on the hourly RHUI AMI, bastion and
registry on a RHEL 9.9 FIPS pay-as-you-go AMI, `FipsMode=Enabled`, RSA key. Passed (40 checks) in 14.5 min: both hosts
launched from the FIPS AMI, no FIPS reboot (one boot, no `fips-mode-setup --enable`), kernel FIPS flag 1 and policy FIPS,
root disks grown to 149/899 GiB from the AMI's 10 GiB, RHUI `dnf` on both, Quay login, `ec2-user` AWS CLI, Squid SNI +
action logging, reduced S2 egress and spoof checks. CloudTrail confirmed the run deleted only its own probe, its SG and
(through CloudFormation) the stack's resources; three PVC volumes of the other cluster that disappeared meanwhile were
deleted by that cluster's EBS CSI driver.

## Live runs in a shared account

Test accounts are often shared: on 2026-12-14 the us-east-2 account also held another team's OpenShift cluster
(7 instances, its own VPC, CSI-managed volumes) and the account owner's AMI build instances. Every live run, by a
person or a delegated worker, follows these rules.

1. **Own credentials.** Run with the test IAM user's key in `secrets/aws.env` (see "Test IAM user" below), not the
   account owner's key, so CloudTrail shows which calls came from the test.
2. **Do-not-touch list.** Before starting, list what is not ours: other stacks, VPCs, instances, key pairs,
   AMIs and snapshots (by ID and by name prefix). Put the list in the run's notes and in any worker brief.
3. **Before-inventory.** Save stacks, VPCs, instance IDs, security groups, volumes, key pairs, secrets
   (`--include-planned-deletion`) and buckets to `before-*.json` in the run directory.
4. **Record what you create.** Append each resource's exact ID or name to `created.txt` as you create it: key
   pair, stack, extra instances (probes), their security groups, and the bucket and secret ARNs from the stack
   outputs.
5. **Delete by exact ID only.** `delete-stack --stack-name <ours>`, `terminate-instances --instance-ids <id from
   created.txt>`, `delete-security-group --group-id <id>`, `delete-key-pair --key-name <ours>`, `s3 rm
   s3://<exact bucket> --recursive`, `delete-secret --secret-id <exact ARN> --force-delete-without-recovery`.
   Never delete by filter, tag, wildcard, name prefix or a loop over `describe-*` output, and never pass an ID that
   is not in `created.txt` to a delete, terminate or modify call. If unsure, leave it and report it.
6. **After-inventory.** Compare with step 3: everything from before must still exist, and nothing of ours may
   remain. Other teams' resources can change during the run (CSI volumes come and go); check who did it before
   calling it a leftover or a loss.
7. **CloudTrail check.** Confirm the run's delete calls were only ours:

   ```console
   me=$(aws sts get-caller-identity --query Arn --output text)
   for ev in TerminateInstances DeleteSecurityGroup DeleteVolume DeleteVpc DeleteKeyPair; do
     aws cloudtrail lookup-events --lookup-attributes AttributeKey=EventName,AttributeValue=$ev \
       --start-time <run start, UTC> --query 'Events[].CloudTrailEvent' --output json |
       jq -r --arg me "$me" --arg ev "$ev" '.[] | fromjson | select(.userIdentity.arn == $me) |
         [$ev, .eventTime, .userAgent[0:30], (.requestParameters | tostring)[0:120]] | @tsv'
   done
   ```

   Calls with user agent `cloudformation.amazonaws.com` are the stack deleting its own resources. Every other ID
   must be in `created.txt`.
8. **Secrets.** Force-delete the stack's secrets (one holds the pull secret), shred local private keys and
   parameter files, and scan the run directory for keys, `"auths"` and unmasked account IDs before sharing it.

### Test IAM user

`c2s-tests` (tag `Purpose=c2s-template-tests`) has `AdministratorAccess`: the tests create IAM roles and
instance profiles (`--iam`), VPCs, load balancers, Route 53 zones, S3 buckets and Secrets Manager secrets, so a
narrower policy would have to be kept in step with every template. Its key is in `secrets/aws.env` (mode 600,
`declare -x` format). Delete the user, or rotate its key, when testing in that account ends; it is a separate
user so this can be done without touching the account owner's credentials.

## L2 run book (commercial)

1. L0 and the L1 scenarios pass in the target region.
2. Build a mirror registry reachable from the VPC (EgressMode none) and mirror the release.
3. Run "Order" from `../README.md` twice: once with `ocp_cluster_publish: Internal`, once with
   `External` (`ExternalApiAllowedCidr` = the tester's address). Use a commercial RHCOS AMI.
4. Record for each T-row: pass/fail, the command and its output, in `tests/results/<date>-<region>.md`.

## ISO only (answered by the read-only check or a customer install, not by us)

| Item | Why it can't be tested elsewhere | Answered by | Related |
|---|---|---|---|
| `ec2.<URLSuffix>` principal with ISO suffixes | Only ISO partitions have those suffixes | C4 (usage counts); whether the assume works: customer install | B1 |
| Endpoint service prefix and which endpoint services exist | Only listed in the ISO region; the preflight (T23) checks it before any stack is created | C3 | B2, B8 |
| Which CA the region's S3 and API endpoints present (assumed: the region CA) | ISO-only PKI | customer install | B5, B5a |
| Components trust the endpoints once R1 adds `ca-bundle.pem` and the bootstrap `cloud-ca-cert.pem` (ISO partitions the installer misses: `aws-iso-f` today) | ISO-F only today | customer install | R1 |
| Customer-built RHCOS AMI | Red Hat publishes none for ISO | customer install | A6 |
| Instance families, gp3, AZ count per region | Region-specific; the preflight (T22, T24) checks AZs and instance types, not gp3 | customer install | B6, B7 |
| NLBs accept security groups (optional in the templates: `NlbSecurityGroups` / `aws_nlb_security_groups`, off by default) | Every ISO region accepts them (Dan, 2026-12-07); earlier notes said the opposite | C10 | P1 |
| What "external" reaches (the partition's network) and its public DNS | Partition network | customer install | P5 |
| ISO-F: ingress operator must not manage DNS | ISO-F SDK gap | customer install (the SDK gap itself: C2) | B9, C8 |
| install-config `serviceEndpoints` hostnames answer (Route 53 and IAM global per partition) | Only ISO partitions have them; L0 checks them against the AWS SDK partition data only | C6 | P16 |

## Results that would change ISO-side work

- T5/T15: if the SG-less external NLB fails health checks or blocks clients in commercial, the same
  design fails in ISO; fix in 03 before any ISO run.
- T8/T9: a GovCloud failure means a partition string is still hard-coded somewhere; ISO would fail
  the same way.
- T16: if the router NLB doesn't pick the `elb`-tagged subnets, ISO external ingress breaks too
  (needs the `kubernetes.io/cluster/<id>` subnet tag, which conflicts with the fixed-ID VPC reuse).
- T19: if Ignition doesn't use the pointer config's CA for the HTTPS fetch, B5 fails in ISO too. (The AMI route is out: Ignition runs in the initramfs and doesn't see the root filesystem's trust store.)
- Upstream's UPI 03 also allows 6443 only from the VPC CIDR. If T15 shows upstream's external path
  depends on something else, revisit `ExternalApiAllowedCidr`.

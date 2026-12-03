# Testing the c2s templates and playbooks outside the ISO regions

Goal: verify everything that can be verified in commercial AWS or GovCloud, so that what's left
unverified is only what exists solely in the ISO regions (`us-iso-*`, `us-isob-*`, `us-isof-*`).

Nothing here has been deployed yet. Status 2026-12-02: L0 passes; L1 and L2 not run. The rule parity in T18 is also checked offline: the rendered `security-group-rules.yml.j2` matches 03 (and 04's bootstrap group, A29) rule for rule.

## Levels

| Level | What | Where | Tool |
|---|---|---|---|
| L0 | cfn-lint against commercial, GovCloud and ISO region specs; yamllint; Ansible syntax; no literal partitions or suffixes; no security groups on NLBs; preflight and parameter-file logic with fake AWS answers | Local, no AWS calls | `tests/static.sh` (runs `tests/preflight-offline.sh`) |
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
| T5 | Internal and external NLBs have **no security groups**, correct scheme (P1) | 02 | L1 | ✓ | ✓ | Behaviour already verified in `us-iso-east-1`; commercial shows the template creates them SG-less |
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
| T18 | `install_aws.yaml` path: node groups have the same rules as 03 (master 25, +1 External; worker 22; bootstrap 2), external API NLB internet-facing in `public_subnet_ids`, `worker_count` workers, bootstrap and masters registered in `aint`/`sint` (+`aext`), no Classic ELB (P4, P6, P7, P8) | `provision_aws` | L2 | ✓ | | no |
| T19 | Ignition trusts the region CA from `RegionCertificateAuthority`, the only CA in the bootstrap pointer config (B5). Commercial stand-in: serve `bootstrap.ign` over HTTPS from a host in the VPC with a private CA, set `region_ca` to that CA, use an `https://` `cf_bootstrap_ignition_location`; the bootstrap must boot | 04, preflight | L2 | ✓ (mechanism) | | **yes**: which CA ISO S3 presents (the region CA) |
| T20 | Disconnected behaviour: `EgressMode=none` + mirror registry + endpoints, nothing reaches the commercial internet | 01, `generate_ignition` (mirror, `additionalTrustBundle`) | L2 | ✓ | ✓ | ISO endpoint names in install-config (`serviceEndpoints`) |
| T21 | Preflight logic: AZ cap/lowering, endpoint and instance type failures, one parameter file per stack and per worker, the same `InfrastructureName` everywhere (B6, B7, B8, C1, A23) | `cloudformation_preflight.yaml` | L0 `preflight-offline.sh` | — | — | no (done locally, passes) |
| T22 | Preflight against a real region, read-only: a 3-AZ region gives 3; a region where the account sees 2 AZs (often `us-west-1`) gives 2 and 01 then creates 2 private subnets in the same AZs the preflight chose (checks the `Fn::GetAZs` name-order assumption) (B7) | `cloudformation_preflight.yaml`, 01 | L1 | ✓ | ✓ | AZ counts of ISO regions |
| T23 | Endpoint check against real `describe-vpc-endpoint-services`: passes with `com.amazonaws`; a wrong `cf_vpc_endpoint_service_prefix` fails before any stack exists and names the region's real S3 service (B8) | `cloudformation_preflight.yaml` | L1 | ✓ | ✓ | **yes** for the ISO prefix and service list |
| T24 | Instance type check against real offerings: default types pass; a type the region lacks (for example a new family in GovCloud) fails naming type@zone (B6) | `cloudformation_preflight.yaml` | L1 | ✓ | ✓ | ISO instance families |
| T25 | Stacks created from the generated parameter files (`--parameters file://…`) for 01–06, `worker_count` 06 stacks (C1, A23) | preflight, 01–06 | L2 | ✓ | | no |
| T26 | `CreateNetworkAcl=yes`: every subnet uses the stack's ACL; the cluster still installs (A22) | 01 | L1 `nacl`, L2 | ✓ | | no |
| T27 | Machine API manifests removed: after install, `oc get machines,machinesets,controlplanemachinesets -n openshift-machine-api` lists none (worker MachineSets only with `keep_worker_machinesets`) (C7) | `generate_ignition` | L2 | ✓ | | no |
| T28 | RHCOS AMI: missing or malformed `rhcos_ami_id` stops the preflight, `generate_ignition` and `create_nodes.yml`; an ID the region doesn't have, or a pending image, fails the preflight before any stack exists. Real region: a commercial AMI ID from another region must fail (P10) | preflight, `generate_ignition`, `provision_aws` | L0 `preflight-offline.sh`, L1 | ✓ | ✓ | Which AMI the customer built |
| T29 | install-config `serviceEndpoints` per partition from `aws_region` (IAM and Route 53 global per partition, `elasticloadbalancing` name), none for commercial and GovCloud, override list wins (P16) | `generate_ignition` | L0 `generate-ignition-offline.sh` | — | — | **yes**: whether the ISO endpoints answer at those names (checked against the SDK partition data only) |
| T30 | Region CA and cloud CA workaround offline: `region_ca` required in ISO regions, PEM only, at most 4,096 bytes as a data URL, decodes back to the PEM in 04; `additionalTrustBundle` = `region_ca` + `additional_cas` and stays valid YAML; policy left default; IngressController `Unmanaged` in ISO-F; R1 runs only for ISO partitions `IsSecretRegion()` misses (`us-isof-*`, not `us-iso-west-1` or `us-isob-west-1`) and writes `ca-bundle.pem` and the bootstrap `cloud-ca-cert.pem` (B5, B5a, B5b, C8, R1) | preflight, `generate_ignition` | L0 `preflight-offline.sh`, `generate-ignition-offline.sh` | — | — | Whether ISO-F components then trust the endpoints |

## L2 run book (commercial)

1. L0 and the L1 scenarios pass in the target region.
2. Build a mirror registry reachable from the VPC (EgressMode none) and mirror the release.
3. Run "Order" from `../README.md` twice: once with `ocp_cluster_publish: Internal`, once with
   `External` (`ExternalApiAllowedCidr` = the tester's address). Use a commercial RHCOS AMI.
4. Record for each T-row: pass/fail, the command and its output, in `tests/results/<date>-<region>.md`.
5. For T14, also run `cloudformation_targets.yaml` once with a deliberately wrong
   `ocp_cluster_publish` and check it stops before registering anything.

## ISO only (what stays unverified after L1 and L2)

| Item | Why it can't be tested elsewhere | Related |
|---|---|---|
| `ec2.<URLSuffix>` principal with ISO suffixes | Only ISO partitions have those suffixes | B1 |
| Endpoint service prefix and which endpoint services exist | Only listed in the ISO region; the preflight (T23) checks it before any stack is created | B2, B8 |
| Which CA the region's S3 and API endpoints present (assumed: the region CA) | ISO-only PKI | B5, B5a |
| Components trust the endpoints once R1 adds `ca-bundle.pem` and the bootstrap `cloud-ca-cert.pem` (ISO partitions the installer misses: `aws-iso-f` today) | ISO-F only today | R1 |
| Customer-built RHCOS AMI | Red Hat publishes none for ISO | A6 |
| Instance families, gp3, AZ count per region | Region-specific; the preflight (T22, T24) checks AZs and instance types, not gp3 | B6, B7 |
| NLBs reject security groups | Verified in `us-iso-east-1`; other ISO regions assumed | P1 |
| What "external" reaches (the partition's network) and its public DNS | Partition network | P5 |
| ISO-F: ingress operator must not manage DNS | ISO-F SDK gap | B9, C8 |
| install-config `serviceEndpoints` hostnames answer (Route 53 and IAM global per partition) | Only ISO partitions have them; L0 checks them against the AWS SDK partition data only. The 2026-12-04 `us-iso-east-1` run covers `aws-iso` | P16 |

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

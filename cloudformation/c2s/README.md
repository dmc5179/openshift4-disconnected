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
| Public subnets, internet gateway | 01 `Publish` | only with `EgressMode=nat` | always |
| External API NLB `<id>-ext`, target group `<id>-aext` | 02 `Publish`, `PublicSubnets` | none | created |
| 6443 open to clients outside the VPC | 03 `Publish`, `ExternalApiAllowedCidr` | VPC CIDR only | also `ExternalApiAllowedCidr` |
| Target registration | Ansible `cloudformation_targets.yaml` | internal API + machine config groups | also the external API group |

"External" is relative to the partition. In an ISO region, internet-facing load balancers and
internet gateways reach that partition's network, not the commercial internet. External gives the
cluster no access to commercial endpoints: the mirror registry, ISO endpoints and region CA are
needed either way.

No NLB here has security groups, in any partition. ISO-region NLBs can't take them (verified in
`us-iso-east-1`, assumed for every ISO region until proven otherwise). An NLB without security
groups keeps the client's IP, so access is controlled by the node security groups in 03.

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

0. Build or copy the RHCOS AMI into the region and set `rhcos_ami_id`. It is required, with no list
   or default: ISO regions have no Red Hat published AMI, and AMI IDs differ per region. In ISO
   regions also set `region_ca` to the PEM of the CA that signs the region's AWS endpoints (S3
   included): it becomes 04's `RegionCertificateAuthority`, the only CA in the bootstrap's Ignition
   pointer config, so the bootstrap can fetch `bootstrap.ign` from S3. It also goes into
   `additionalTrustBundle`, with any `additional_cas`. Pass the root certificate only: a CloudFormation
   parameter value is limited to 4,096 bytes.
1. `iam_roles.yaml` (once per account; roles are shared across clusters).
2. `ansible-playbook cloudformation_preflight.yaml` → `<id>-vpc.json`. Create `01_vpc.yaml`.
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
   `-e cf_targets_bootstrap_state=absent`, then delete the 04 stack.
9. `*.apps` → the router's load balancer (`oc -n openshift-ingress get svc router-default`). In ISO-F
   the default IngressController is `dnsManagementPolicy: Unmanaged` (`ingress_dns_management_policy`),
   because the ingress operator's Route 53 calls fail there, so this record is always yours to make.

The region CA and the installer's `IsSecretRegion()`: the installer copies `additionalTrustBundle`
into the cloud-provider-config `ca-bundle.pem` and the bootstrap's `/opt/openshift/tls/cloud-ca-cert.pem`
only for the partitions `IsSecretRegion()` matches: `aws-iso` and `aws-iso-b`, every region in them
(it resolves the partition from the region with the SDK's regex). For any other ISO partition
(`aws-iso-f` in 4.22; `installer_secret_region_partitions` lists the covered ones) `generate_ignition`
does both, after `create manifests` and after `create ignition-configs`, so upload `bootstrap.ign`
after the role has finished.
`additionalTrustBundlePolicy` stays at its default in every region: AWS API clients read the CA from
`ca-bundle.pem`, and nodes from `user-ca-bundle`, whatever the policy.

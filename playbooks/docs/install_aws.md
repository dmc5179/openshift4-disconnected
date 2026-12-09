# How to use the install_aws.yaml playbook

## 1. What it does and when to use it

`playbooks/install_aws.yaml` is the path where Ansible (not CloudFormation) creates the security
groups, network load balancers and EC2 nodes of an OpenShift 4 UPI cluster. The VPC, subnets and
instance profiles must already exist; Ansible builds the rest, in one idempotent playbook, in
commercial AWS, GovCloud and the secret/ISO regions (`us-iso-*`, `us-isob-*`, `us-isof-*`). Use it
instead of the CloudFormation path (`cloudformation/c2s/README.md`) when the network is owned by
another team, when CloudFormation is not wanted, or when you want node creation and target-group
registration in one run. The two paths build the same cluster: the security group rules match the
CloudFormation 03 stack rule for rule, and the nodes carry the same instance profiles, root volume
type, IMDS settings and cluster tags as the CloudFormation 04-06 stacks.

## 2. Prerequisites

On the control node (`helper_node` in the inventory), install the pinned collections and Python
packages (`playbooks/docs/requirements.md`):

```bash
ansible-galaxy collection install -r playbooks/requirements.yml
pip install -r playbooks/requirements.txt
```

`playbooks/requirements.yml` pins `amazon.aws` 11.x, `community.aws` 11.x and `community.crypto`
3.x; `playbooks/requirements.txt` pins `boto3`/`botocore` 1.35+. `install_aws.yaml` also installs
`pip_deps` (`boto`, `botocore`, `boto3`) on the helper at run time. The instance-type offerings
check shells out to the `aws` CLI (v2), so it must be installed. `community.crypto` is needed by
`generate_ignition`, so the collection install is required even when the ignition files are the
only thing you run.

In AWS: credentials with permission to create security groups, NLBs, target groups and EC2
instances in the target region, and:

| Item | Notes |
|---|---|
| VPC | Existing; nothing here creates one |
| Private subnets | 1-3, one per AZ: node `i` of each role goes to entry `i mod n`, so one subnet per AZ is what puts the control plane one node per AZ |
| Public subnets | Only when `ocp_cluster_publish` is `External`: subnets routed to an internet gateway, for the internet-facing API NLB |
| Instance profiles | `aws_instance_profiles`, default the `openshift4-{bootstrap,master,worker}-profile` names `cloudformation/c2s/iam_roles.yaml` creates; nothing on this path creates them |
| EC2 key pair | `ec2_key_name`, must exist in the region |
| RHCOS AMI | `rhcos_ami_id`, an AMI in the target region. ISO regions have no Red Hat published AMI: build or copy one in with [openshift4-aws-rhcos-ami-import](https://github.com/dmc5179/openshift4-aws-rhcos-ami-import) (see section 9) |
| Ignition files | `bootstrap.ign`, `master.ign`, `worker.ign` served over http(s) at `aws_ignition_url_base` (section 4, steps 2-3) |
| Region CA | `region_ca`, the PEM of the CA that signs the region's AWS endpoints, when the ignition URL is `https://` in an ISO region (section 9) |

## 3. Variables

Set in `group_vars/all/infra/aws.yml` (copy `aws.yml.example`). Only the ones this path reads are
listed here; the full set, including the CloudFormation `cf_*` variables, is in
`playbooks/docs/vars-aws.md`.

| Variable | Required? | Meaning |
|---|---|---|
| infrastructure_id | yes | The fixed infra ID: every node is tagged `kubernetes.io/cluster/<infrastructure_id>`: `owned`, which the AWS cloud provider needs to find the cluster and its instances. Lowercase letters, digits and dashes, up to 27 characters, starting with a letter |
| aws_region | yes | Target region: commercial, GovCloud or an ISO region |
| rhcos_ami_id | yes | The RHCOS AMI in `aws_region`; customer-built or copied in ISO regions |
| aws_ignition_url_base | yes | http(s) URL the nodes fetch `<role>.ign` from; `create_nodes` builds `<base>/bootstrap.ign`, `<base>/master.ign`, `<base>/worker.ign` |
| vpc_id | yes | The existing VPC |
| private_subnet_ids | yes | 1-3 private subnets, one per AZ; the internal API NLB also uses all of them. Falls back to the single `subnet_id` |
| ec2_key_name | yes | EC2 key pair name, must exist in the region |
| worker_count | yes, at least 2 | The install docs require two compute machines during installation; the `all.yml` default of 0 is for bare metal. `master_count` defaults to 3 |
| ocp_cluster_publish | yes (`Internal` or `External`) | Default `External` in `all.yml`. Drives the external API NLB and the master security group's external 6443 rule (section 4, step 7) |
| public_subnet_ids | when `External` | Subnets routed to an internet gateway, for the internet-facing API NLB |
| external_api_allowed_cidr | when `External` | Clients allowed to reach 6443 through the external NLB; a rule on the master security group |
| region_ca | ISO region with an `https://` ignition URL | PEM of the region CA; becomes the only CA in the bootstrap's Ignition pointer config (section 9) |
| aws_ssl_enabled | `true` recommended | TLS verification by the AWS modules and the preflight's `aws` CLI call (`--no-verify-ssl` when `false`). In ISO regions keep it `true` and point `AWS_CA_BUNDLE` at the region CA PEM (section 9) |
| ec2_instance_type | no | Defaults: bootstrap `m5.xlarge`, master `m5.xlarge`, worker `m5.2xlarge`; bootstrap needs 4 vCPU and 16 GB |
| ec2_volume_size_root | no | Root volume size in GB per role, default 50 |
| aws_instance_profiles | no | Instance profile per role (see prerequisites) |
| aws_root_volume_type | no | `gp3` (default) or `gp2` |
| aws_metadata_http_tokens | no | `optional` (default) or `required` for IMDSv2; hop limit 2 on every node |
| aws_terminate_bootstrap | no | Default `false`; `true` makes the `bootstrap_complete` tag also terminate the bootstrap node |
| cf_check_instance_types | no | Default `true`; set `false` to skip the instance-type offerings check (needs the `aws` CLI) |
| ocp_cluster_name, ocp_base_domain | yes | From `all.yml`: name every security group, load balancer, node and tag |

## 4. Steps

The infra ID is fixed (`infrastructure_id`), so the ignition configs and the AWS objects can be
built in either order; the nodes only need the ignition files and the load balancers to exist.

1. Set the variables (section 3) in `group_vars/all/infra/aws.yml`.
2. Generate the ignition files with the `generate_ignition` playbook, with the same fixed
   `infrastructure_id` that the nodes will be tagged with (the installer's random infra ID is
   rewritten to it, as on the CloudFormation path):

   ```bash
   ansible-playbook generate_ignition.yaml
   ```

3. Host the `.ign` files at `aws_ignition_url_base`: the URL must serve `bootstrap.ign`,
   `master.ign` and `worker.ign`. The `generate_ignition` role can stage them onto the helper's web
   server (its stage tasks run when the stage_ignition variable is true), or serve them any other
   way. Use the files within 12 hours, as the installer docs require.
4. Run the preflight alone, before anything is created:

   ```bash
   ansible-playbook install_aws.yaml --tags preflight
   ```

5. Run the full playbook (security groups, load balancers, nodes; the preflight runs first again):

   ```bash
   ansible-playbook install_aws.yaml
   ```

6. Create the DNS records against the load balancers this path created:
   `api-int` to the internal NLB (`<ocp_cluster_name>-int`), and `api` to the internal NLB when
   `ocp_cluster_publish` is `Internal`, or to the external NLB (`<ocp_cluster_name>-ext`) when it
   is `External`.
7. Wait for the bootstrap to finish:

   ```bash
   openshift-install wait-for bootstrap-complete
   ```

8. Remove the bootstrap node from the target groups, and optionally terminate it:

   ```bash
   ansible-playbook install_aws.yaml --tags bootstrap_complete
   # add -e aws_terminate_bootstrap=true to also terminate the instance
   ```

9. If nodes wait on pending CSRs, approve them (`oc get csr`, then `oc adm certificate approve`).
10. Wait for the install to finish (`openshift-install wait-for install-complete`). The router's
    IngressController creates its own NLB (internal, or internet-facing in the public subnets when
    `External`). If the ingress operator doesn't manage DNS (no Route 53 zone in install-config, or
    ISO-F, where it is set to `Unmanaged`), point `*.apps` at the load balancer of the
    `router-default` service in the `openshift-ingress` namespace.

Internal vs `External` (`ocp_cluster_publish`), on this path:

| | Internal | External |
|---|---|---|
| Public subnets | not needed | required (`public_subnet_ids`) |
| API NLB | internal `<name>-int` only (6443 and 22623) | also internet-facing `<name>-ext` (6443) and target group `<name>-aext` |
| 6443 reachable from | the VPC CIDR | also `external_api_allowed_cidr` (master security group rule) |
| IngressController | internal NLB in the private subnets | internet-facing NLB in the public subnets |

## 5. Re-running and partial runs

Tags in `install_aws.yaml`:

| Tag | Tasks file | What it does |
|---|---|---|
| preflight | install_aws_preflight.yml | Read-only checks: inputs, VPC and subnets (and their AZs), RHCOS AMI, instance type offerings, instance profiles, key pair. Makes no changes |
| security_groups | security_groups.yml | Creates the `<name>-master`, `<name>-worker` and `<name>-bootstrap` security groups and sets their rules (purging the previous rules) |
| load_balancers | load_balancer.yml | Target groups `<name>-aint` (6443) and `<name>-sint` (22623), plus `<name>-aext` when `External`; the internal NLB, plus the external NLB when `External` |
| ec2 | create_nodes.yml | Plans and creates the instances, then registers the bootstrap and control plane nodes with the API and machine config target groups |
| tag_legacy_nodes | tag_legacy_nodes.yml | Never-tagged; one-time fix-up, section 7 |
| bootstrap_complete | bootstrap_complete.yml | Never-tagged; after `bootstrap-complete`: deregisters the bootstrap node from the target groups, terminates it with `aws_terminate_bootstrap` |

The preflight task is tagged with `preflight`, `security_groups`, `load_balancers` and `ec2`, so it
runs with every create tag; you can skip it with `--skip-tags preflight` (each create tasks file
repeats the checks it depends on, so skipping only loses the early failures). Every AWS call is
also tagged `aws_api`, so `--skip-tags aws_api` runs the play offline with faked results (see
`cloudformation/c2s/tests/install-aws-preflight-offline.sh`).

Re-runs are idempotent: `create_nodes` matches each instance on its `OpenShiftClusterName`,
`OpenShiftRole` and `OpenShiftNodeIndex` tags with `exact_count: 1`, so a re-run creates only what
is missing. Lowering `worker_count` afterwards leaves the extra instances running; terminate them
by hand.

## 6. Teardown

The order that leaves nothing behind:

1. `openshift-install destroy cluster --dir <ignition_configs>` first. It deletes what the cluster
   created itself: the router's load balancer and its security groups, the image registry's S3
   bucket, the Route 53 records it manages, the private hosted zone when it carries the
   `kubernetes.io/cluster/<infrastructure_id>: owned` tag, and the EBS volumes of PVCs.
2. Of what this playbook created, only the instances carry the
   `kubernetes.io/cluster/<infrastructure_id>` tag, so `destroy` terminates them. The NLBs, target
   groups and security groups have no cluster tag (the groups have only `Name`), so `destroy` leaves
   them; delete them by hand, in this order, after the instances are gone:

   ```bash
   # NLBs: <ocp_cluster_name>-int, plus <ocp_cluster_name>-ext when External
   aws elbv2 delete-load-balancer --load-balancer-arn <arn>
   # target groups (after the NLBs are gone): <ocp_cluster_name>-aint, -sint, plus -aext when External
   aws elbv2 delete-target-group --target-group-arn <arn>
   # security groups <ocp_cluster_name>-master, -worker, -bootstrap: the master and worker rules
   # refer to each other, so revoke those rules first (or delete-security-group fails with DependencyViolation)
   aws ec2 delete-security-group --group-id <sg-id>
   ```

   Check that nothing is left:

   ```bash
   aws elbv2 describe-load-balancers --region <aws_region> \
     --query "LoadBalancers[?starts_with(LoadBalancerName, '<ocp_cluster_name>-')].LoadBalancerName"
   aws elbv2 describe-target-groups --region <aws_region> \
     --query "TargetGroups[?starts_with(TargetGroupName, '<ocp_cluster_name>-')].TargetGroupName"
   aws ec2 describe-security-groups --region <aws_region> \
     --filters Name=group-name,Values='<ocp_cluster_name>-*' --query 'SecurityGroups[].GroupName'
   aws ec2 describe-instances --region <aws_region> \
     --filters Name=tag-key,Values=kubernetes.io/cluster/<infrastructure_id> \
       Name=instance-state-name,Values=pending,running,stopping,stopped \
     --query 'Reservations[].Instances[].InstanceId'
   ```

3. Delete the local `ignition_configs` directory: it contains the cluster's root AWS credentials
   (`openshift/99_cloud-creds-secret.yaml`, embedded in `bootstrap.ign`) and the pull secret.

## 7. Clusters created before node index tags

Clusters whose nodes predate the `OpenShiftNodeIndex` tag get it in place with:

```bash
ansible-playbook install_aws.yaml --tags tag_legacy_nodes
```

For each role, instances missing the index tag get the next free index (after the highest one
already in use, so existing nodes keep theirs), plus the `Name` and the
`kubernetes.io/cluster/<infrastructure_id>`: `owned` cluster tag. Instances with no `OpenShiftRole`
tag are left alone. It is safe to run again; afterwards re-run the `ec2` tag to confirm the
instance counts.

## 8. Troubleshooting

The start of the message the play prints, the cause, and the fix:

| Message | Cause | Fix |
|---|---|---|
| `Needs: rhcos_ami_id (ami- followed by 8 or 17 hex digits` (preflight input check) | One of the required inputs is missing or malformed (AMI ID, `vpc_id`, `private_subnet_ids`, `public_subnet_ids` when `External`, `worker_count` under 2, empty `ec2_key_name`) | Set the variables listed in the rest of the message |
| `VPC <vpc_id> not found in <region>` (composite message) | Wrong region, wrong VPC ID, or credentials for another account | Check `aws_region`, `vpc_id` and the credentials |
| `Subnets not found in <region>` (composite message) | A subnet ID in `private_subnet_ids` or `public_subnet_ids` does not exist in the region | Correct the subnet IDs |
| `Subnets not in <vpc_id>` (composite message) | A subnet belongs to a different VPC | Use subnets of `vpc_id` |
| `Private subnets share an AZ (...)` (composite message) | Two private subnets are in the same AZ | Use one subnet per AZ (node placement walks the list) |
| `rhcos_ami_id <ami> is not an available image in <region>` | The AMI does not exist in this region, is private to another account, or is not in the `available` state | Build or copy the RHCOS AMI into the region and use that ID |
| `Not offered (type@zone): ...` | An instance type in `ec2_instance_type` is not offered in one of the private subnets' AZs | Change `ec2_instance_type`, or use private subnets in AZs that offer every type |
| `IAM instance profile not found: ...` | A name in `aws_instance_profiles` does not exist in the region; nothing on this path creates profiles | Create them (`aws iam create-instance-profile`), or point `aws_instance_profiles` at existing ones |
| `EC2 key pair <name> not found in <region>` | The key pair does not exist in the region | Create one (`aws ec2 create-key-pair`) or pass an existing name |
| `Set private_subnet_ids (or subnet_id)` (load balancer) | No private subnets for the internal NLB | Set `private_subnet_ids` |
| `ocp_cluster_publish is External, so set public_subnet_ids` (load balancer) | `External` without public subnets | Set `public_subnet_ids`, or use `Internal` |
| `Needs: infrastructure_id (lowercase letters, digits and dashes` (node input check) | A node input is missing or malformed; in an ISO region, also an `https://` ignition URL without `region_ca` | Fix the variables listed in the rest of the message; in ISO regions with an `https://` URL, set `region_ca` to the region CA PEM |
| `The bootstrap user data is <n> bytes; EC2 allows 16384` | The bootstrap pointer config with `region_ca` embedded exceeds EC2's user data limit | Shorten `region_ca` to the root certificate only, without comments or text outside the PEM block |
| `Found <n> bootstrap, <n> control plane and <n> worker instances tagged OpenShiftClusterName=...` | The instance counts do not match `master_count`/`worker_count`: usually nodes from before the `OpenShiftNodeIndex` tag, or leftovers after lowering a count | Run `--tags tag_legacy_nodes` for old nodes; terminate leftovers by hand |

## 9. ISO region notes

For `us-iso-*`, `us-isob-*` and `us-isof-*` (and mostly true in GovCloud):

- **The NLBs have no security groups.** None of the load balancers here has one (a design choice;
  ISO-region NLBs do accept them), so access to 6443 and 22623 is controlled on the node security groups. The NLB passes the
  client's IP through to instance targets, so the external 6443 rule on the master group can be
  scoped to `external_api_allowed_cidr`. The CloudFormation path can now attach them with
  `aws_nlb_security_groups` (02 `NlbSecurityGroups`), and 03 then lets the NLBs reach the control
  plane — but security groups can only be set when an NLB is created, so turning it on for an
  existing cluster (whose 02 was created without them) replaces the NLBs. This playbook cannot use
  the switch: `community.aws.elb_network_lb` has no security-group option, and the preflight fails
  when `aws_nlb_security_groups` is set here.
- **`region_ca` is the only CA the bootstrap gets.** When `aws_ignition_url_base` is `https://` in
  an ISO region, the bootstrap's pointer config carries `region_ca` as its single trusted CA: the
  bootstrap must fetch `bootstrap.ign` over TLS before it has any other trust source. Masters and
  workers never get it (they fetch from the machine config server). On both AWS paths `region_ca`
  also goes into install-config `additionalTrustBundle`. Keep it to the root certificate: it rides
  in the bootstrap user data, capped at 16,384 bytes.
- **"External" means the partition's own network.** An internet-facing NLB and public subnets reach
  the ISO partition's network, not the commercial internet. External still gives the cluster no
  commercial reach: the mirror registry, ISO service endpoints and the region CA are needed either
  way.
- **The RHCOS AMI is always customer-built.** ISO regions have no Red Hat published AMI and AMI
  IDs are per region: build or copy one into the region and set `rhcos_ami_id`. There is no list
  and no default. [openshift4-aws-rhcos-ami-import](https://github.com/dmc5179/openshift4-aws-rhcos-ami-import) imports the RHCOS VMDK in
  any partition: `rhcos_ami_id=$(./rhcos_ami.sh --version <rhcos> --bucket <bucket>)`.
- **TLS to the AWS endpoints.** The region CA signs every AWS endpoint in the region. Export
  `AWS_CA_BUNDLE=<region CA PEM file>` before running the playbook, so boto3 and the `aws` CLI trust
  it, and keep `aws_ssl_enabled: true`. `aws_ssl_enabled: false` turns
  verification off instead, which works but trusts any certificate.

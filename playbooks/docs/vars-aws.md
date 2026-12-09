# How to use aws.yaml

Variables for AWS, set in `group_vars/all/infra/aws.yml` (see `aws.yml.example`). Partial list: the
variables for publish Internal/External and the CloudFormation path. Defaults are in
`roles/provision_aws/defaults/main.yml`.

## Both paths

| Variable | Default | Description |
|---|---|---|
| rhcos_ami_id | none (required) | The RHCOS AMI in `aws_region`: install-config `amiID`, the `install_aws.yaml` nodes, and CloudFormation `RhcosAmi` (04-06). ISO regions have no Red Hat published AMI and AMI IDs differ per region, so there is no list or default: build or copy one into the region. `generate_ignition` and `create_nodes.yml` check the format; `cloudformation_preflight.yaml` also checks the region has it and it's available. To build one: [openshift4-aws-rhcos-ami-import](https://github.com/dmc5179/openshift4-aws-rhcos-ami-import) |
| aws_service_endpoints | `[]` | install-config `serviceEndpoints`. Empty builds them from `aws_region` for the ISO partitions (`us-iso-*`, `us-isob-*`, `us-isof-*`; `aws_iso_partitions` in `generate_ignition` defaults, from the AWS SDK partition data) and sets none for commercial and GovCloud. A list of `{name, url}` overrides. Names are the installer's: `elasticloadbalancing`, not `elb` |
| region_ca | `''` (required in ISO regions) | PEM of the region CA, which signs every AWS API endpoint in `aws_region`, S3 included. CloudFormation path: 04 `RegionCertificateAuthority`, the **only** CA in the bootstrap's Ignition pointer config, so the bootstrap can fetch `bootstrap.ign` from S3 (the preflight requires it in ISO regions and checks that the data URL fits the 4,096-byte parameter limit: root certificate only). `install_aws.yaml` path (P18): the only CA in the bootstrap node's Ignition pointer config as well; `create_nodes.yml` requires it in ISO regions when `aws_ignition_url_base` is `https://`, and fails when the bootstrap user data would exceed EC2's 16,384-byte limit. Both paths: added to install-config `additionalTrustBundle`. In ISO partitions the installer's `IsSecretRegion()` misses (`aws-iso-f` in 4.22; list in `installer_secret_region_partitions`), `generate_ignition` also writes the trust bundle to cloud-provider-config `ca-bundle.pem` and the bootstrap `cloud-ca-cert.pem`, which the installer does itself for every region in `aws-iso` and `aws-iso-b`. `additionalTrustBundlePolicy` stays at its default |
| ingress_dns_management_policy | `Unmanaged` in ISO-F, else `Managed` | Default IngressController `dnsManagementPolicy`. Unmanaged keeps the ingress operator from calling Route 53 for `*.apps` |
| aws_private_zone_id | `''` | Optional explicit hosted zone ID for the cluster's private DNS zone: `generate_ignition` writes it as manifests/cluster-dns-02-config.yml `spec.privateZone.id`. By default the installer writes the zone as tags (`kubernetes.io/cluster/<infrastructure_id>: owned`), which the ingress operator resolves with the AWS resource tagging API — a lookup that can fail in the ISO partitions. Set this to the private hosted zone that serves `<cluster>.<base_domain>` to pin it instead; a leading `/hostedzone/` is stripped. Also applied when `ingress_dns_management_policy` is `Unmanaged` (harmless: the operator does not call Route 53 then) |
| aws_public_zone_id | `''` | Optional explicit hosted zone ID for the public zone (`spec.publicZone.id`), same override as `aws_private_zone_id`. Only meaningful with `ocp_cluster_publish: External`, where the installer otherwise looks the public zone up from `baseDomain`. Leading `/hostedzone/` stripped |
| aws_ignition_url_base | none (required for `install_aws.yaml`) | http(s) URL the `install_aws.yaml` nodes fetch `<role>.ign` from |
| ec2_instance_type | bootstrap `m5.xlarge`, master `m5.xlarge`, worker `m5.2xlarge` | Instance types. `cloudformation_preflight.yaml` checks each is offered in every AZ used. Bootstrap needs 4 vCPU and 16 GB |
| public_subnet_ids | `[]` | `install_aws.yaml` path, or the CloudFormation path with `cf_existing_vpc`; `ocp_cluster_publish: External` only: subnets routed to an internet gateway, for the internet-facing API load balancer. In an ISO region, "internet" is that partition's network |
| aws_instance_profiles | `openshift4-{bootstrap,master,worker}-profile` | Instance profiles (from `cloudformation/c2s/iam_roles.yaml`) for both paths: `create_nodes.yml` sets them on the instances, and `cf_instance_profiles` defaults to this |
| aws_root_volume_type | `gp3` | Root volume type, both paths (`cf_root_volume_type` defaults to this) |
| aws_metadata_http_tokens | `optional` | IMDS token setting, both paths (`required` for IMDSv2; hop limit 2). `cf_metadata_http_tokens` defaults to this |
| private_subnet_ids | `[subnet_id]` | Private subnets, one per AZ. `install_aws.yaml` path: node `i` of each role goes to entry `i mod n`; the internal API load balancer uses all of them. CloudFormation path with `cf_existing_vpc`: the subnets for 02–06 |
| aws_terminate_bootstrap | `false` | `install_aws.yaml --tags bootstrap_complete` always removes the bootstrap node from the target groups; `true` also terminates it |
| vpc_cidr | `10.0.0.0/16` | VPC CIDR: 01's `VpcCidr`, and the source for in-VPC security group rules on both paths |
| external_api_allowed_cidr | `''` | Required for External: clients allowed to reach 6443 through the external NLB (03 `ExternalApiAllowedCidr`; master security group on the `install_aws.yaml` path) |

## CloudFormation path (`cloudformation/c2s/`)

`cloudformation_preflight.yaml` checks the region (read-only) and writes one parameter file per
stack into `cf_params_dir`. `cloudformation_targets.yaml` registers the nodes with the target
groups after 04 and 05.

| Variable | Default | Description |
|---|---|---|
| infrastructure_id | none (required) | The fixed infra ID. Every stack's `InfrastructureName`, the stack names, and the `generate_ignition` rewrite of the installer's random ID all use it. `install_aws.yaml` also needs it: every node gets the `kubernetes.io/cluster/<infrastructure_id>: owned` tag, which the AWS cloud provider uses to find the cluster ID and its instances (P22). Clusters built before that tag: `install_aws.yaml --tags tag_legacy_nodes` adds it, with `OpenShiftNodeIndex` and `Name` (P19) |
| cf_params_dir | `~/cf-params/<infrastructure_id>` | Where the parameter files go |
| cf_stack_vpc, cf_stack_infra, cf_stack_security, cf_stack_bootstrap, cf_stack_masters | `<infrastructure_id>-vpc`, `-infra`, `-security`, `-bootstrap`, `-masters` | Stack names (01, 02, 03, 04, 05) |
| cf_stack_worker_prefix | `<infrastructure_id>-worker` | 06 stacks are `<prefix>-0` … `<prefix>-<worker_count - 1>` |
| cf_az_count | `3` | Upper bound for `AvailabilityZoneCount`; the preflight lowers it to what the region offers |
| cf_egress_mode | `none` | 01 `EgressMode`: `nat` (one NAT gateway per AZ), `nat-shared` (one NAT gateway and one private route table for all AZs) or `none` |
| cf_existing_vpc | `false` | `true`: the VPC and subnets exist already. No 01 stack; 02–06 use `vpc_id`, `private_subnet_ids` and `public_subnet_ids`, which the preflight checks (see `cloudformation/c2s/README.md`, "Existing VPC and subnets") |
| cf_existing_security_groups | `false` | `true`: the security groups exist already. No 03 stack; 04–06 use `cf_master_security_group_id` and `cf_worker_security_group_id`, which the preflight checks exist (and are in `vpc_id` with `cf_existing_vpc`); missing ingress rules are only warned about (see `cloudformation/c2s/README.md`, "Existing security groups and instance profiles") |
| cf_master_security_group_id, cf_worker_security_group_id | `''` | Group IDs for `cf_existing_security_groups` |
| aws_nlb_security_groups | `false` | `true` creates security groups for the API NLBs (02 `NlbSecurityGroups`): ingress tcp 6443/22623 from `vpc_cidr` on the internal one and tcp 6443 from `external_api_allowed_cidr` on the external one (Publish `External`), and 03 then allows the NLBs to reach the control plane. The 03 parameter file takes the group IDs from the 02 stack outputs, so with this on, run the preflight again after 02 exists (03 stays pending until then). CloudFormation path only: `install_aws.yaml` creates its NLBs with `community.aws.elb_network_lb`, which has no security-group option, so its preflight fails when this is `true`. Security groups can only be attached when an NLB is created, so turning this on for an existing cluster (02 created without them) replaces the NLBs |
| cf_vpc_endpoint_service_prefix | `com.amazonaws` | 01 `VpcEndpointServicePrefix`; the preflight checks `<prefix>.<region>.<service>` exists |
| cf_create_ec2_endpoint, cf_create_elb_endpoint, cf_create_sts_endpoint | `true`, `true`, `false` | Which interface endpoints 01 creates (and the preflight checks) |
| cf_create_network_acl | `false` | 01 `CreateNetworkAcl` |
| cf_check_instance_types | `true` | Check instance type offerings; needs the `aws` CLI on the host |
| cf_bootstrap_ignition_location | `''` | `s3://<bucket>/bootstrap.ign` for 04 |
| cf_instance_profiles | `aws_instance_profiles` | 04-06 instance profile names |
| cf_root_volume_type | `aws_root_volume_type` | 05/06 `RootVolumeType` |
| cf_metadata_http_tokens | `aws_metadata_http_tokens` | 04-06 `MetadataHttpTokens` (`required` for IMDSv2) |
| cf_targets_bootstrap_state | `present` | `absent` removes the bootstrap node from the target groups after bootstrap completes |

`ocp_cluster_publish` (in `all.yml`) must match the stacks' `Publish`. The preflight writes it in
lower case into 01-03, and `cloudformation_targets.yaml` stops if 02 differs. `worker_count` must
be at least 2; the preflight writes one 06 parameter file per worker.

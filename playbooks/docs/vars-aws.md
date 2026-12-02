# How to use aws.yaml

Variables for AWS, set in `group_vars/all/infra/aws.yml` (see `aws.yml.example`). Partial list: the
variables added for publish Internal/External and the CloudFormation path.

| Variable | Default | Description |
|---|---|---|
| public_subnet_ids | `[]` | `install_aws.yaml` path, `ocp_cluster_publish: External` only: subnets routed to an internet gateway, for the internet-facing API load balancer. In an ISO region, "internet" is that partition's network |
| cf_stack_infra | none | `cloudformation_targets.yaml`: name of the stack made from `cloudformation/c2s/02_cluster_infra.yaml` |
| cf_stack_bootstrap | none | Name of the `04_cluster_bootstrap.yaml` stack |
| cf_stack_masters | none | Name of the `05_cluster_master_nodes.yaml` stack |
| cf_targets_bootstrap_state | `present` | `absent` removes the bootstrap node from the target groups after bootstrap completes |

`ocp_cluster_publish` (in `all.yml`) must match the `Publish` parameter of the 01, 02 and 03 stacks
(`Internal` → `internal`, `External` → `external`). `cloudformation_targets.yaml` stops if 02 differs.

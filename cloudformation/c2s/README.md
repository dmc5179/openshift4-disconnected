# Moved: UPI CloudFormation templates

The UPI CloudFormation templates, their tests, and the AWS playbooks
(`cloudformation_preflight.yaml`, `cloudformation_targets.yaml`, role `provision_aws`) moved, with their
git history, to <https://github.com/dmc5179/openshift-on-aws> in December 2026.

| Was here | Now in openshift-on-aws |
|---|---|
| `cloudformation/c2s/*.yaml`, `README.md` | `cloudformation/` |
| `cloudformation/c2s/tests/` | `tests/` |
| `cloudformation/disconnected_vpc/` | `disconnected_vpc/` |
| `playbooks/cloudformation_*.yaml`, `playbooks/roles/provision_aws/`, `playbooks/docs/vars-aws.md`, `playbooks/requirements*` | `playbooks/` (same names) |

The last commit with the content here is `4f21897` on branch `c2s-cf-updates`.

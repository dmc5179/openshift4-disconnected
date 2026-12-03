# Requirements for the AWS playbooks

The AWS playbooks (`install_aws.yaml`, `cloudformation_preflight.yaml`,
`cloudformation_targets.yaml`, `generate_ignition.yaml`), the roles they pull in
(`provision_aws`, `generate_ignition`) and the `cloudformation/c2s/tests/*.sh`
scripts depend on pinned Ansible collections, Python packages and CLI tools, so
a live run doesn't depend on whatever the host happens to have installed.
`playbooks/requirements-inventory.tsv` lists every module use and the collection
it resolves to.

## Requirements

Install the collections and Python packages before running anything:

```bash
# Ansible collections (ansible-core 2.20.x; amazon.aws 11.x, community.aws 11.x,
# community.crypto 3.x - community.aws and amazon.aws are released in lockstep)
ansible-galaxy collection install -r playbooks/requirements.yml

# Python packages on the control node (boto3/botocore minimums from amazon.aws 11.x)
pip install -r playbooks/requirements.txt
```

To keep the pinned set separate from the system collections
(`~/.ansible/collections`), install into a dedicated path and point
`ANSIBLE_COLLECTIONS_PATH` at it:

```bash
ansible-galaxy collection install -r playbooks/requirements.yml -p /tmp/p9-collections
export ANSIBLE_COLLECTIONS_PATH=/tmp/p9-collections
ansible-playbook -i localhost, --syntax-check playbooks/install_aws.yaml
cloudformation/c2s/tests/static.sh
```

Python packages (`boto3`, `botocore`; `install_aws.yaml` also installs them at
runtime via the `pip_deps` variable) can go in a venv or under `--user`.

## CLI tools

The roles and `cloudformation/c2s/tests/*.sh` call these; versions tested on
Fedora 44:

| Tool | Tested | Used by |
|---|---|---|
| ansible-playbook | ansible-core 2.20.7 | all playbooks and the offline tests |
| aws (CLI v2) | 2.40.0 | instance-type offerings check (`cloudformation_preflight`), `aws-check.sh`, stack tests |
| cfn-lint | 1.58.0 | `static.sh` (all five partition specs) |
| yamllint | 1.38.0 | `static.sh`, repo pre-commit |
| yq | mikefarah yq v4 4.53.3 (Go binary, not the Python `yq`) | offline tests, install-config checks |
| jq | 1.8.1 | offline tests, parameter-file checks |
| openssl | 3.5.9 | test CA generation, region CA checks |
| shellcheck | 0.11.0 | repo pre-commit/CI |

Python packages and CLI versions are also listed as a comment block in
`playbooks/requirements.txt`.

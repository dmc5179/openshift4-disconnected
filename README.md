# OpenShift 4 Disconnected

**Table of Contents**
  - [Purpose](#Purpose)
  - [Requirements](#Requirements)
  - [Dependencies](#Dependencies)
  - [Internet Connected Side](#Internet-Connected-Side)
  - [Air Gap Side](#Air-Gap-Side)
  - [Miscellaneous](#Miscellaneous)
  - [License](#License)
  - [Contributors](#Contributors)

## Purpose

This repository contains scripts, ansible roles, and other toosl for deploying an OpenShift 4 cluster in an air-gapped environment.

The repository has been tested to work for installs of OpenShift 4.3, 4.4, and 4.5.

The helper node in the internet connected environment, as well as the helper node in the air-gap environment have been tested on RHEL 8.
Most things will still work on RHEL 7 but not all.

These tools can also be used in semi-disconnected environments which can be reached through a proxy host from the public internet.

## Requirements

## Dependencies

## Internet Connected Side

  This section covers getting started on the internet connected helper node. This is where all tools and images will be downloaded to

- [Download Pull Secret from Red Hat](https://cloud.redhat.com/openshift/install)

- [Create main variable file](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/vars-all.md)

- [Create the Ansible Inventory file](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/inventory.md)

- [Create a docker registry for mirrored images](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/registry_server.md)(Optional)

- [Mirror OpenShift Cluster Images](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_ocp_images.md)

- [Mirror Red Hat CoreOS](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_rhcos.md)

- [Mirror Tools](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_tools.md)

- [Mirror OperatorHub Images](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_operatorhub.md)

- [Mirror RPM Repositories](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_rpms.md)(Optional)

- [Mirror Additional Container Images](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_additional_images.md)(Optional)

- [Mirror Helm and Helm Charts](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_helm.md)(Optional)

configure_repos.yaml
filetranspiler.yaml
govc.yaml
helm_server.yaml
icsp.yaml
install_ansible_roles.yaml


install_helm.yaml
install_openvswitch.yaml
install_operatorhub.yaml
install_pip.yaml
install_roles.yaml
install_tools.yaml
mirror_helm.yaml
mirror_ocp_images.yaml
mirror_operatorhub.yaml
mirror_rhcos.yaml
mirror_rpms.yaml
pull_additional_images.yaml
pull_ansible_roles.yaml
pull_pip.yaml
pull_roles.yaml
pull_tools.yaml
push_additional_images.yaml

## Air Gap Side Infrastructure Prep/Setup

  This section covers setting up the infrastructure in the air gap environment and install the OpenShift 4 cluster

  Note that not all of these roles may be required for your air-gapped environment.

 - [Create main variable file](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/vars-all.md)

    Note: If the "Internet Connected Host" is the same host as the "Air Gap Host", as in a jump host, you can reuse the main variable file.

 - [Create the Ansible Inventory file](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/inventory.md)

baremetal_provisioner.yaml

 - [Configure Hosts with yum mirror](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/) configure_repos.yaml
 - [Install and Configure DHCP Server ](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/dhcp_server.md) dhcp_server.yaml
 - [Install and Configure DNS Server](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/dns_server.md) dns_server.yaml
 - [Install and Configure Load Balancer](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/load_balancer.md) load_balancer.yaml
- httpd_server.yaml
- ntp_server.yaml
- pxe_server.yaml
- registry_server.yaml

- customize_iso.yaml
- generate_ignition.yaml
- govc.yaml
- helm_server.yaml

- icsp.yaml
- install_ansible_roles.yaml
- install_helm.yaml
- install_pip.yaml
- install_roles.yaml
- install_tools.yaml
- mirror_helm.yaml
- mirror_ocp_images.yaml
- mirror_operatorhub.yaml
- mirror_rhcos.yaml
- mirror_rpms.yaml
- pull_additional_images.yaml
- pull_ansible_roles.yaml
- pull_pip.yaml
- pull_roles.yaml
- pull_tools.yaml
- push_additional_images.yaml

 - [Provision RPM Repo Mirror](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_rpms.md)

 - [Install Tools](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/mirror_tools.md)

 - [Post Install](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/post-install.md)

## AWS Specific Instructions

 - [Configure AWS Infrastructure Variable File](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/vars-aws.md) (for AWS only)

 - [Configure AWS Infrastructure Variable File](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/vars-vmware.md) (for VMWare only)
 - aws_ebs_csi.yaml
 - [Provision the cluster on AWS with CloudFormation](https://github.com/dmc5179/openshift4-disconnected/blob/master/cloudformation/c2s/README.md)

## VMWare Specific Instructions

 - powerdown_esxi.yaml
 - poweron_esxi.yaml
 - install_esxi.yaml

## Bare Metal Specific Instructions

## Storage Documentation

 - [NFS and Local Storage](https://github.com/dmc5179/openshift4-disconnected/blob/master/playbooks/docs/storage.md)

## Check Playbooks

  - check_dns.yaml
  - check_loadbalancer.yaml

## Miscellaneous

When installing in an emulator you may require an SSH tunnel to reach the web console.
The DNS names need to be configured because the cluster's pages will redirect so using
IPs directly won't work.

```bash
ssh -L 127.0.0.2:8443:<IP Address of the https load balancer>:443 -L 127.0.0.2:8080:<IP Address of the https load balancer>:80 ec2-user@proxyhost
```

Inside your local /etc/hosts:

```bash
127.0.0.2 console-openshift-console.apps.<ocp_cluster_name>.<ocp_base_domain> oauth-openshift.apps.<ocp_cluster_name>.<ocp_base_domain>
```

Now browse to https://console-openshift-console.apps.<ocp_cluster_name>.<ocp_base_domain>

## License

Licensed under the [Apache License 2.0](LICENSE).

## Contributors

- [Dan Clark](https://github.com/dmc5179/) (maintainer)

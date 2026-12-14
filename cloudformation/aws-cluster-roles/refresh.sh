#!/bin/bash

# Release image, change for private registries
OPENSHIFT_RELEASE_IMAGE=$(openshift-install-fips-4.18.6 version | grep 'release image' | awk '{print $NF}')

# Maybe just read from shell or ~/.aws/credentials file???
AWS_ACCESS_KEY_ID="fakekey"
AWS_DEFAULT_REGION="us-east-2"
AWS_SECRET_ACCESS_KEY="fakesec"

S3_VPC_ENDPOINT=""

# Extract creds requests to get secrets
oc adm release extract ${OPENSHIFT_RELEASE_IMAGE} --credentials-requests --cloud=aws

SEC_NAMESPACE=yq '.spec.secretRef.namespace' 0000_50_cluster-ingress-operator_00-ingress-credentials-request.yaml
SEC_NAME=yq '.spec.secretRef.name' 0000_50_cluster-ingress-operator_00-ingress-credentials-request.yaml
#name: cloud-credentials
#namespace: openshift-ingress-operator

oc get -o yaml -n openshift-ingress-operator secret cloud-credentials

apiVersion: v1
data:
  aws_access_key_id: 
  aws_secret_access_key: 
  credentials: 
kind: Secret

credentials=$(echo <<EOF | base64 -w0
[default]
aws_access_key_id = ${AWS_ACCESS_KEY_ID}
aws_secret_access_key = ${AWS_SECRET_ACCESS_KEY}
EOF
)

# patch the secret....
oc patch -n ${SEC_NAMESPACE} secret ${SEC_NAME}  --type='merge' -p '{"data":{"aws_access_key_id":"'"$AWS_ACCESS_KEY_ID"'","aws_secret_access_key":"'"$AWS_SECRET_ACCESS_KEY"'","credentials":"'"$credentials"'"}}'


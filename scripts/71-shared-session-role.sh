#!/usr/bin/env bash
# Creates the role for the shared-session experiment (aws/shared-session-role.yaml,
# gateway walkthrough step 6). scripts/72-gateway-config.sh shared-session gives the egress
# gateway one hour of its credentials.
source "$(dirname "$0")/lib.sh"

data_bucket="$(stack_output "${FEDERATION_STACK}" DataBucketName)"
[[ -n "${data_bucket}" && "${data_bucket}" != None ]] || die "no data bucket; run 50-aws-federation.sh"

log "Deploying ${SHARED_SESSION_STACK}"
aws cloudformation deploy \
  --stack-name "${SHARED_SESSION_STACK}" \
  --template-file "${ROOT}/aws/shared-session-role.yaml" \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides "DataBucketName=${data_bucket}" \
  --no-fail-on-empty-changeset
stack_output "${SHARED_SESSION_STACK}" SharedSessionRoleArn

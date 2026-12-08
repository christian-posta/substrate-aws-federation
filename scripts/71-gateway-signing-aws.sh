#!/usr/bin/env bash
# Creates the phase 1 test role (aws/gateway-signing.yaml) that the egress
# gateway signs S3 requests with when scripts/72-gateway-config.sh static runs.
source "$(dirname "$0")/lib.sh"

data_bucket="$(stack_output "${FEDERATION_STACK}" DataBucketName)"
[[ -n "${data_bucket}" && "${data_bucket}" != None ]] || die "no data bucket; run 50-aws-federation.sh"

log "Deploying ${GATEWAY_SIGNING_STACK}"
aws cloudformation deploy \
  --stack-name "${GATEWAY_SIGNING_STACK}" \
  --template-file "${ROOT}/aws/gateway-signing.yaml" \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides "DataBucketName=${data_bucket}" \
  --no-fail-on-empty-changeset
stack_output "${GATEWAY_SIGNING_STACK}" TestSigningRoleArn

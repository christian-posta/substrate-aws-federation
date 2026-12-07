#!/usr/bin/env bash
# Creates the S3 + CloudFront stack that serves the actor JWT issuer publicly.
# Runs before the Substrate install, because the CloudFront domain is the issuer.
source "$(dirname "$0")/lib.sh"

log "Deploying CloudFormation stack ${ISSUER_STACK} (CloudFront takes several minutes)"
aws cloudformation deploy \
  --stack-name "${ISSUER_STACK}" \
  --template-file "${ROOT}/aws/issuer.yaml" \
  --no-fail-on-empty-changeset

echo "Issuer: $(issuer_url)"

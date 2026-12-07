#!/usr/bin/env bash
# Creates the IAM OIDC provider, actor role, data bucket, and credentials
# broker. Set ALLOWED_SOURCE_CIDR (for example 203.0.113.7/32) to limit where
# the role's credentials work; leaving it unset removes the limit.
source "$(dirname "$0")/lib.sh"

issuer_host="$(stack_output "${ISSUER_STACK}" DistributionDomain)"
[[ -n "${issuer_host}" && "${issuer_host}" != "None" ]] \
  || die "issuer stack ${ISSUER_STACK} has no domain; run 10-aws-issuer.sh"
curl -fsS -o /dev/null "https://${issuer_host}/openid/v1/jwks" \
  || die "https://${issuer_host}/openid/v1/jwks is not reachable; run 40-publish-issuer.sh"

allowed_cidr="${ALLOWED_SOURCE_CIDR:-}"
rendered="${STATE_DIR}/federation.yaml"

python3 - "${ROOT}/aws/federation.yaml.tmpl" "${ROOT}/broker/app.py" "${issuer_host}" "${rendered}" <<'EOF'
import sys
tmpl, code, host, out = sys.argv[1:]
broker = "".join("          " + line if line.strip() else line for line in open(code))
text = open(tmpl).read().replace("__ISSUER_HOST__", host).replace("__BROKER_CODE__\n", broker)
open(out, "w").write(text)
EOF

log "Deploying CloudFormation stack ${FEDERATION_STACK} (issuer ${issuer_host}, source ${allowed_cidr:-any})"
aws cloudformation deploy \
  --stack-name "${FEDERATION_STACK}" \
  --template-file "${rendered}" \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides "Atespace=${ATESPACE}" "AllowedSourceCidr=${allowed_cidr}" \
  --no-fail-on-empty-changeset

aws cloudformation describe-stacks --stack-name "${FEDERATION_STACK}" \
  --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output table

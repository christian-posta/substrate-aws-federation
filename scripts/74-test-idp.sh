#!/usr/bin/env bash
# A test OIDC identity provider for AgentGateway's webIdentity with token.request
# (docs/agentgateway-prs.md, PR 2). Makes a key pair (kept in .state/test-idp),
# publishes its discovery document and key set under /test-idp on the issuer's
# CloudFront host, and deploys aws/test-idp.yaml.tmpl: an IAM OIDC provider for
# it and a role its users assume. scripts/75-test-idp-token.sh mints its tokens.
source "$(dirname "$0")/lib.sh"

host="$(stack_output "${ISSUER_STACK}" DistributionDomain)"
bucket="$(stack_output "${ISSUER_STACK}" BucketName)"
data_bucket="$(stack_output "${FEDERATION_STACK}" DataBucketName)"
[[ -n "${host}" && "${host}" != "None" ]] || die "issuer stack ${ISSUER_STACK} has no domain; run 10-aws-issuer.sh"
[[ -n "${data_bucket}" && "${data_bucket}" != "None" ]] || die "federation stack ${FEDERATION_STACK} has no data bucket; run 50-aws-federation.sh"
issuer="${host}/test-idp"
out="${STATE_DIR}/test-idp"
mkdir -p "${out}"

if [[ ! -s "${out}/key.pem" ]]; then
  log "Generating the test IdP's signing key"
  openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "${out}/key.pem" 2>/dev/null
  chmod 600 "${out}/key.pem"
fi
modulus="$(openssl rsa -in "${out}/key.pem" -noout -modulus | cut -d= -f2)"
python3 - "${modulus}" "https://${issuer}" "${out}" <<'PY'
import base64, hashlib, json, sys
modulus, issuer, out = sys.argv[1:]
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
n = b64(bytes.fromhex(modulus))
kid = b64(hashlib.sha256(n.encode()).digest())[:16]
json.dump({"keys": [{"kty": "RSA", "alg": "RS256", "use": "sig", "kid": kid, "n": n, "e": "AQAB"}]}, open(f"{out}/jwks.json", "w"))
json.dump({"issuer": issuer, "jwks_uri": f"{issuer}/jwks.json", "id_token_signing_alg_values_supported": ["RS256"],
           "response_types_supported": ["id_token"], "subject_types_supported": ["public"]}, open(f"{out}/openid-configuration", "w"))
open(f"{out}/kid", "w").write(kid)
PY

log "Publishing https://${issuer}"
aws s3 cp "${out}/openid-configuration" "s3://${bucket}/test-idp/.well-known/openid-configuration" --content-type application/json
aws s3 cp "${out}/jwks.json" "s3://${bucket}/test-idp/jwks.json" --content-type application/json
curl -fsS "https://${issuer}/.well-known/openid-configuration" | jq -c .
curl -fsS "https://${issuer}/jwks.json" | jq -c '.keys[] | {kid, alg, kty}'

sed "s#__ISSUER__#${issuer}#g" "${ROOT}/aws/test-idp.yaml.tmpl" > "${STATE_DIR}/test-idp.yaml"
log "Deploying CloudFormation stack ${TEST_IDP_STACK} (issuer https://${issuer})"
aws cloudformation deploy \
  --stack-name "${TEST_IDP_STACK}" \
  --template-file "${STATE_DIR}/test-idp.yaml" \
  --capabilities CAPABILITY_IAM \
  --parameter-overrides "DataBucket=${data_bucket}" \
  --no-fail-on-empty-changeset
stack_output "${TEST_IDP_STACK}" RoleArn

#!/usr/bin/env bash
# Copies the discovery document and key set from ate-idp-server to the issuer
# bucket, then checks them through CloudFront. Rerun after any key rotation.
source "$(dirname "$0")/lib.sh"

issuer="$(issuer_url)"
bucket="$(stack_output "${ISSUER_STACK}" BucketName)"
out="${STATE_DIR}/issuer"
mkdir -p "${out}"

log "Fetching the discovery document and key set from ate-idp-server"
# Not the k function: $! must be kubectl itself so the trap can stop it.
kubectl --context "${KUBE_CONTEXT}" -n ate-system port-forward svc/idp 18443:443 >/dev/null 2>&1 &
pf=$!
trap 'kill ${pf} 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do
  curl -sk -o /dev/null https://localhost:18443/healthz && break
  sleep 1
done
# The idp certificate comes from the cluster's servicedns signer, not a public
# CA. This copy runs over the port-forward, so skip verification here; AWS only
# ever reads the CloudFront copy.
curl -fsk https://localhost:18443/.well-known/openid-configuration > "${out}/openid-configuration"
curl -fsk https://localhost:18443/openid/v1/jwks > "${out}/jwks"

doc_issuer="$(jq -r .issuer "${out}/openid-configuration")"
[[ "${doc_issuer}" == "${issuer}" ]] \
  || die "ate-idp-server names issuer ${doc_issuer}, expected ${issuer}"

log "Uploading to s3://${bucket}"
aws s3 cp "${out}/openid-configuration" "s3://${bucket}/.well-known/openid-configuration" \
  --content-type application/json
aws s3 cp "${out}/jwks" "s3://${bucket}/openid/v1/jwks" --content-type application/json

log "Checking ${issuer}"
curl -fsS "${issuer}/.well-known/openid-configuration" | jq .
curl -fsS "${issuer}/openid/v1/jwks" | jq '.keys[] | {kid, alg, kty}'

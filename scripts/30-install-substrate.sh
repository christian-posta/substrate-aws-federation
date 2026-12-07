#!/usr/bin/env bash
# Installs Substrate v1.0.1 with kubectl ate install, which installs the
# substrate-crds, substrate-podcert, substrate-atelet, and substrate Helm
# releases from the charts built into the binary.
source "$(dirname "$0")/lib.sh"

issuer="$(issuer_url)"
[[ "${issuer}" != "https://" && "${issuer}" != "https://None" ]] \
  || die "issuer stack ${ISSUER_STACK} has no domain; run 10-aws-issuer.sh"

# kubectl ate install creates an ES256 pool only when none exists. Create an
# RS256 pool first, so the POC doesn't depend on STS accepting ES256.
k create namespace ate-system --dry-run=client -o yaml | k apply -f -
if ! k -n ate-system get secret actor-id-jwt-pool >/dev/null 2>&1; then
  log "Creating RS256 actor JWT signing pool"
  ate admin make-jwt-pool --alg RS256 --name actor-id-jwt-pool --secret-namespace ate-system
fi

cat <<EOF > "${STATE_DIR}/install-config.yaml"
timeout: 15m
releases:
  atelet:
    values:
      atelet:
        extraArgs:
        # Actor images pushed to localhost:${REGISTRY_PORT} are pulled from the
        # registry container on the kind network.
        - --localhost-registry-replacement=${REGISTRY_NAME}:5000
  substrate:
    values:
      ateApi:
        actorJWTIssuer: ${issuer}
      atenetRouter:
        # Lets kubectl ate proxy reach actors. Empty denies all ingress.
        ingressAllowedSPIFFEIDs:
        - spiffe://cluster.local/ns/ate-system/sa/atenet-client
EOF

log "Installing Substrate ${SUBSTRATE_VERSION} (issuer ${issuer})"
ate install --no-tui -c "${STATE_DIR}/install-config.yaml"

helm --kube-context "${KUBE_CONTEXT}" list -A
ate status

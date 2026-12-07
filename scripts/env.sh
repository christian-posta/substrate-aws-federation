#!/usr/bin/env bash
# Prints shell settings for the walkthrough's commands, for bash or zsh:
#   eval "$(scripts/env.sh)"
# Values that don't exist yet (no stack, no cluster) come out empty.
source "$(dirname "$0")/lib.sh"
set +o errexit

out() { stack_output "$1" "$2" 2>/dev/null | grep -v '^None$'; }

# ate acts as the install's shared ate-client ServiceAccount, as kubectl ate
# does by default. Minting its token here, with the audience ate-api-server
# checks (the api Service), stops the CLI's shared-identity warning.
token="${ATE_TOKEN}"
if k -n ate-system create token ate-client --audience api.ate-system.svc --duration 12h \
  >"${token}.new" 2>/dev/null; then
  chmod 600 "${token}.new" && mv "${token}.new" "${token}"
  echo "ate() { '${KUBECTL_ATE}' --context ${KUBE_CONTEXT} --token-file '${token}' \"\$@\"; }"
else
  rm -f "${token}.new"
  echo "ate() { '${KUBECTL_ATE}' --context ${KUBE_CONTEXT} \"\$@\"; }"
fi

broker_url="$(out "${FEDERATION_STACK}" BrokerUrl)"
issuer_host="$(out "${ISSUER_STACK}" DistributionDomain)"
cat <<EOT
export AWS_REGION=${AWS_REGION}
export ISSUER=${issuer_host:+https://${issuer_host}}
export BROKER_URL=${broker_url}
export BROKER_HOST=$(echo "${broker_url}" | sed -e 's|^https://||' -e 's|/$||')
export BROKER_FN=$(out "${FEDERATION_STACK}" BrokerFunctionName)
export BUCKET=$(out "${FEDERATION_STACK}" DataBucketName)
export ROLE_NAME=$(out "${FEDERATION_STACK}" ActorRoleArn | sed 's|.*/||')
export OIDC_PROVIDER_ARN=$(out "${FEDERATION_STACK}" OIDCProviderArn)
EOT

#!/usr/bin/env bash
# Shared settings and helpers. Source this from the other scripts.

set -o errexit -o nounset -o pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
STATE_DIR="${ROOT}/.state"
mkdir -p "${STATE_DIR}"

# Kubernetes / Substrate
CLUSTER_NAME="${CLUSTER_NAME:-aws-fed}"
KUBE_CONTEXT="kind-${CLUSTER_NAME}"
SUBSTRATE_VERSION="${SUBSTRATE_VERSION:-v1.0.1}"
KUBECTL_ATE="${ROOT}/bin/kubectl-ate"
# kind version the v1.0.1 release is tested with (Kubernetes 1.37 nodes).
# Older nodes reject the PodCertificateRequest that kubectl ate proxy sends.
KIND_VERSION="${KIND_VERSION:-v0.33.0}"
KIND="${ROOT}/bin/kind"
REGISTRY_NAME="kind-registry"
REGISTRY_PORT="5001"

# Substrate resources for the demo
ATESPACE="${ATESPACE:-aws-fed}"

# AWS
AWS_REGION="${AWS_REGION:-us-west-2}"
export AWS_REGION
STACK_PREFIX="${STACK_PREFIX:-substrate-aws-fed}"
ISSUER_STACK="${STACK_PREFIX}-issuer"
FEDERATION_STACK="${STACK_PREFIX}-federation"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

kind() { "${KIND}" "$@"; }
k() { kubectl --context "${KUBE_CONTEXT}" "$@"; }
# scripts/env.sh mints ATE_TOKEN for the install's ate-client ServiceAccount, the
# identity kubectl ate falls back to anyway; passing it stops the CLI's warning.
# Creating or deleting the cluster removes it.
ATE_TOKEN="${STATE_DIR}/ate-client.token"
ate() {
  if [[ -n "$(find "${ATE_TOKEN}" -mmin -660 2>/dev/null)" ]]; then
    "${KUBECTL_ATE}" --context "${KUBE_CONTEXT}" --token-file "${ATE_TOKEN}" "$@"
  else
    "${KUBECTL_ATE}" --context "${KUBE_CONTEXT}" "$@"
  fi
}

# stack_output STACK KEY prints one CloudFormation output value.
stack_output() {
  aws cloudformation describe-stacks --stack-name "$1" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text
}

# actor_names ATESPACE prints the names of the actors in an atespace.
actor_names() {
  ate get actors -a "$1" -o json 2>/dev/null \
    | jq -r '.. | objects | select(has("metadata")) | .metadata.name' | sort -u
}

stack_exists() {
  aws cloudformation describe-stacks --stack-name "$1" >/dev/null 2>&1
}

# issuer_url prints the actor JWT issuer, from the issuer stack.
issuer_url() {
  echo "https://$(stack_output "${ISSUER_STACK}" DistributionDomain)"
}

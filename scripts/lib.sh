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

# Upstream commit the gateway federation patches (patches/*.patch) apply to.
AGW_BASE="${AGW_BASE:-a0979709c08b4ff96189133945c02fb0b03e8c35}"
# AgentGateway for the egress gateway and the router. Substrate v1.0.1 ships
# v1.7.0; scripts/70-agentgateway.sh sets this one instead.
AGW_IMAGE="${AGW_IMAGE:-cr.agentgateway.dev/agentgateway:v1.8.1@sha256:d6298255637ec9712b02287d7eb097dc419dd2093b0946567714b51838b9b695}"

# Substrate resources for the demo
ATESPACE="${ATESPACE:-aws-fed}"

# AWS
AWS_REGION="${AWS_REGION:-us-west-2}"
export AWS_REGION
STACK_PREFIX="${STACK_PREFIX:-substrate-aws-fed}"
ISSUER_STACK="${STACK_PREFIX}-issuer"
FEDERATION_STACK="${STACK_PREFIX}-federation"
SHARED_SESSION_STACK="${STACK_PREFIX}-shared-session"
TEST_IDP_STACK="${STACK_PREFIX}-test-idp"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

kind() { "${KIND}" "$@"; }
k() { kubectl --context "${KUBE_CONTEXT}" "$@"; }

# rollout DEPLOY: waits for an ate-system deployment's rollout, then for its old
# pods to finish terminating. An old atenet-egress pod can take minutes to go
# away on kind, and requests that reach it meanwhile fail with a closed
# connection.
rollout() {
  local deploy=$1 sel
  k -n ate-system rollout status "deploy/${deploy}" --timeout=360s
  sel="$(k -n ate-system get deploy "${deploy}" -o json | jq -r '.spec.selector.matchLabels | to_entries | map("\(.key)=\(.value)") | join(",")')"
  for _ in $(seq 1 72); do
    k -n ate-system get pods -l "${sel}" --no-headers 2>/dev/null | grep -q Terminating || return 0
    sleep 5
  done
  die "old ${deploy} pods are still terminating after 6 minutes"
}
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

# stack_output STACK KEY prints one CloudFormation output value. Each value read
# is cached in .state/outputs, and the cache answers when the AWS session has
# expired, so read-only lookups keep working through an SSO lapse.
stack_output() {
  local cache="${STATE_DIR}/outputs/$1/$2" value
  if value="$(aws cloudformation describe-stacks --stack-name "$1" \
      --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue" --output text 2>/dev/null)"; then
    if [[ -n "${value}" && "${value}" != None ]]; then
      mkdir -p "${cache%/*}" && printf '%s\n' "${value}" > "${cache}"
    fi
    echo "${value}"
  elif [[ -s "${cache}" ]]; then
    echo "note: AWS unavailable; using the cached $1 $2" >&2
    cat "${cache}"
  else
    return 1
  fi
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

#!/usr/bin/env bash
# Tears the POC down. With no arguments, deletes everything: the kind cluster
# and both CloudFormation stacks. Pass "kind" or "aws" to delete only one side.
source "$(dirname "$0")/lib.sh"

what="${1:-all}"

empty_bucket() {
  local bucket="$1"
  [[ -n "${bucket}" && "${bucket}" != "None" ]] || return 0
  aws s3 rm "s3://${bucket}" --recursive --quiet || true
}

delete_stack() {
  local stack="$1"
  stack_exists "${stack}" || return 0
  log "Deleting stack ${stack}"
  aws cloudformation delete-stack --stack-name "${stack}"
  aws cloudformation wait stack-delete-complete --stack-name "${stack}"
}

if [[ "${what}" == all || "${what}" == kind ]]; then
  if kind get clusters | grep -qx "${CLUSTER_NAME}"; then
    log "Deleting kind cluster ${CLUSTER_NAME}"
    kind delete cluster --name "${CLUSTER_NAME}"
    rm -f "${ATE_TOKEN}"
  fi
fi

if [[ "${what}" == all || "${what}" == aws ]]; then
  if stack_exists "${FEDERATION_STACK}"; then
    empty_bucket "$(stack_output "${FEDERATION_STACK}" DataBucketName)"
    delete_stack "${FEDERATION_STACK}"
  fi
  if stack_exists "${ISSUER_STACK}"; then
    empty_bucket "$(stack_output "${ISSUER_STACK}" BucketName)"
    delete_stack "${ISSUER_STACK}"
  fi
fi

if [[ "${what}" == all ]]; then
  rm -rf "${STATE_DIR}"
fi

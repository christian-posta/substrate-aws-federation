#!/usr/bin/env bash
# Sets the AgentGateway image of the egress gateway (atenet-egress) and the
# router (atenet-router) to AGW_IMAGE, and waits for the rollout. Substrate
# v1.0.1 ships v1.7.0; running kubectl ate install again puts that back.
source "$(dirname "$0")/lib.sh"

for deploy in atenet-egress atenet-router; do
  current="$(k -n ate-system get deploy "${deploy}" -o jsonpath='{.spec.template.spec.containers[?(@.name=="agentgateway")].image}')"
  if [[ "${current}" == "${AGW_IMAGE}" ]]; then
    log "${deploy} already runs ${AGW_IMAGE}"
    continue
  fi
  log "Setting ${deploy} to ${AGW_IMAGE}"
  k -n ate-system set image "deploy/${deploy}" "agentgateway=${AGW_IMAGE}"
  k -n ate-system rollout status "deploy/${deploy}" --timeout=180s
done

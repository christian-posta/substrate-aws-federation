#!/usr/bin/env bash
# Creates the kind cluster with the feature gates Substrate's pod certificates
# need, and wires it to the shared local registry. Based on
# hack/create-kind-cluster.sh in the Substrate repository.
source "$(dirname "$0")/lib.sh"

if kind get clusters | grep -qx "${CLUSTER_NAME}"; then
  log "kind cluster ${CLUSTER_NAME} already exists"
else
  log "Creating kind cluster ${CLUSTER_NAME}"
  cat <<EOF > "${STATE_DIR}/kind-config.yaml"
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
nodes:
- role: control-plane
# Substrate's pod certificate controller needs these; they are off by default.
featureGates:
  ClusterTrustBundle: true
  ClusterTrustBundleProjection: true
  PodCertificateRequest: true
runtimeConfig:
  "certificates.k8s.io/v1beta1": "true"
kubeadmConfigPatches:
- |
  kind: KubeletConfiguration
  serializeImagePulls: false
  maxParallelImagePulls: 4
EOF
  kind create cluster --name "${CLUSTER_NAME}" --config "${STATE_DIR}/kind-config.yaml"
  rm -f "${ATE_TOKEN}"
fi

log "Enabling proxy ARP for gVisor pod networking"
for node in $(kind get nodes --name "${CLUSTER_NAME}"); do
  docker exec "${node}" sysctl -q net.ipv4.conf.all.proxy_arp=1
done

log "Connecting the local registry (${REGISTRY_NAME}, localhost:${REGISTRY_PORT})"
if [[ "$(docker inspect -f '{{.State.Running}}' "${REGISTRY_NAME}" 2>/dev/null || true)" != "true" ]]; then
  docker run -d --restart=always -p "127.0.0.1:${REGISTRY_PORT}:5000" \
    --network bridge --name "${REGISTRY_NAME}" registry:3
fi
if ! docker network inspect kind -f '{{range .Containers}}{{.Name}} {{end}}' | grep -qw "${REGISTRY_NAME}"; then
  docker network connect kind "${REGISTRY_NAME}"
fi
for node in $(kind get nodes --name "${CLUSTER_NAME}"); do
  dir="/etc/containerd/certs.d/localhost:${REGISTRY_PORT}"
  docker exec "${node}" mkdir -p "${dir}"
  printf '[host."http://%s:5000"]\n' "${REGISTRY_NAME}" \
    | docker exec -i "${node}" cp /dev/stdin "${dir}/hosts.toml"
done

k get nodes -o wide

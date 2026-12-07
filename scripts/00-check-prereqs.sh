#!/usr/bin/env bash
# Checks local tools, Docker, AWS credentials, and the kubectl-ate binary.
source "$(dirname "$0")/lib.sh"

missing=0
for tool in docker go kubectl helm aws jq curl gh; do
  if ! command -v "${tool}" >/dev/null; then
    echo "missing: ${tool}"
    missing=1
  fi
done
[[ "${missing}" == 0 ]] || die "install the missing tools"

docker info >/dev/null 2>&1 || die "Docker is not running"
aws sts get-caller-identity --query Arn --output text >/dev/null \
  || die "AWS credentials are not valid; run: aws sso login"

if [[ ! -x "${KUBECTL_ATE}" ]]; then
  log "Downloading kubectl-ate ${SUBSTRATE_VERSION}"
  os="$(uname -s | tr '[:upper:]' '[:lower:]')"
  arch="$(uname -m)"
  case "${arch}" in
    x86_64) arch=amd64 ;;
    arm64|aarch64) arch=arm64 ;;
  esac
  asset="kubectl-ate-${os}-${arch}"
  mkdir -p "${ROOT}/bin"
  tmp="$(mktemp -d)"
  gh release download "${SUBSTRATE_VERSION}" -R kagent-dev/substrate \
    -p "${asset}" -p "${asset}.sha256" -D "${tmp}"
  (cd "${tmp}" && shasum -a 256 -c "${asset}.sha256")
  mv "${tmp}/${asset}" "${KUBECTL_ATE}"
  chmod +x "${KUBECTL_ATE}"
  rm -rf "${tmp}"
fi

if [[ "$("${KIND}" version 2>/dev/null | awk '{print $2}')" != "${KIND_VERSION}" ]]; then
  log "Installing kind ${KIND_VERSION} into bin/"
  GOBIN="${ROOT}/bin" go install "sigs.k8s.io/kind@${KIND_VERSION}"
fi

echo "AWS:      $(aws sts get-caller-identity --query Arn --output text) (${AWS_REGION})"
echo "Docker:   $(docker info --format '{{.ServerVersion}} {{.Architecture}}')"
echo "kind:     $(kind version)"
echo "kubectl-ate: ${KUBECTL_ATE}"

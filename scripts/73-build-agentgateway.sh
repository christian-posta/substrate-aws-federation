#!/usr/bin/env bash
# Builds AgentGateway with this POC's patches for gateway federation (patches/*.patch,
# docs/gateway-federation.md) and pushes it to the kind registry. Prints the image
# for scripts/70-agentgateway.sh:
#   AGW_IMAGE="$(scripts/73-build-agentgateway.sh | tail -1)" scripts/70-agentgateway.sh
# AGW_SRC is an AgentGateway checkout with the patches applied; to make one:
#   git -C <agentgateway clone> fetch https://github.com/agentgateway/agentgateway.git main
#   git -C <agentgateway clone> worktree add -b aws-web-identity "$AGW_SRC" "$AGW_BASE"
#   git -C "$AGW_SRC" am "$PWD"/patches/*.patch
source "$(dirname "$0")/lib.sh"

AGW_SRC="${AGW_SRC:-${HOME}/rust/agentgateway-awsfed}"
[[ -f "${AGW_SRC}/Dockerfile" ]] || die "no AgentGateway checkout at ${AGW_SRC}; see the comment at the top of $0"
base="$(git -C "${AGW_SRC}" merge-base HEAD "${AGW_BASE}" 2>/dev/null || true)"
[[ "${base}" == "${AGW_BASE}" ]] || die "${AGW_SRC} is not based on ${AGW_BASE}"
applied="$(git -C "${AGW_SRC}" log -p "${AGW_BASE}..HEAD" | git patch-id --stable | cut -d' ' -f1)"
for patch in "${ROOT}"/patches/*.patch; do
  id="$(git patch-id --stable < "${patch}" | cut -d' ' -f1)"
  grep -qxF "${id}" <<<"${applied}" || die "${AGW_SRC} is missing ${patch##*/}"
done

rev="$(git -C "${AGW_SRC}" rev-parse --short HEAD)"
image="localhost:${REGISTRY_PORT}/agentgateway:awsfed-${rev}"
log "Building ${image} from ${AGW_SRC} (quick-release profile; the first build takes a while)"
docker build --build-arg PROFILE=quick-release --build-arg "VERSION=awsfed-${rev}" \
  --build-arg "GIT_REVISION=$(git -C "${AGW_SRC}" rev-parse HEAD)" -t "${image}" "${AGW_SRC}" >&2
docker push -q "${image}" >&2
digest="$(docker inspect --format '{{index .RepoDigests 0}}' "${image}")"
echo "${image}@${digest##*@}"

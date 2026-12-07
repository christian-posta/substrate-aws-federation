#!/usr/bin/env bash
# Builds and pushes the actor image, creates the WorkerPool and atespace, and
# creates the s3-agent ActorTemplate. Creates no actors; the walkthrough does that.
source "$(dirname "$0")/lib.sh"

broker_url="$(stack_output "${FEDERATION_STACK}" BrokerUrl)"
data_bucket="$(stack_output "${FEDERATION_STACK}" DataBucketName)"
[[ "${broker_url}" == https://* ]] || die "no broker URL; run 50-aws-federation.sh"

tag="dev-$(cat "${ROOT}/actor/Dockerfile" "${ROOT}/actor/app.py" | shasum | cut -c1-12)"
repo="localhost:${REGISTRY_PORT}/substrate-aws-fed/s3-agent"
log "Building ${repo}:${tag}"
docker build -q -t "${repo}:${tag}" "${ROOT}/actor"
docker push -q "${repo}:${tag}"
digest="$(docker inspect --format '{{index .RepoDigests 0}}' "${repo}:${tag}")"
image="${repo}@${digest##*@}"

log "Creating WorkerPool s3-agent"
k apply -f "${ROOT}/manifests/workerpool.yaml"

log "Creating atespace ${ATESPACE}"
if ! ate get atespace "${ATESPACE}" >/dev/null 2>&1; then
  ate create atespace "${ATESPACE}"
fi

# ActorTemplates are immutable. REPLACE=1 deletes the template and every actor
# in the atespace, then creates the template again.
if [[ "${REPLACE:-0}" == 1 ]] && ate get actor-template s3-agent -a "${ATESPACE}" >/dev/null 2>&1; then
  for actor in $(actor_names "${ATESPACE}"); do
    log "Deleting actor ${actor}"
    ate delete actor "${actor}" -a "${ATESPACE}"
  done
  log "Deleting ActorTemplate s3-agent"
  ate delete actor-template s3-agent -a "${ATESPACE}"
fi

if ate get actor-template s3-agent -a "${ATESPACE}" >/dev/null 2>&1; then
  log "ActorTemplate s3-agent already exists; rerun with REPLACE=1 to recreate it"
else
  log "Creating ActorTemplate s3-agent (${image})"
  sed -e "s|__ATESPACE__|${ATESPACE}|" \
      -e "s|__IMAGE__|${image}|" \
      -e "s|__DATA_BUCKET__|${data_bucket}|" \
      -e "s|__AWS_REGION__|${AWS_REGION}|" \
      -e "s|__BROKER_URL__|${broker_url}|" \
      "${ROOT}/manifests/actor-template.yaml.tmpl" > "${STATE_DIR}/actor-template.yaml"
  ate create actor-template -f "${STATE_DIR}/actor-template.yaml"
fi

log "Waiting for the golden snapshot"
for _ in $(seq 1 60); do
  tag="$(ate get actor-template s3-agent -a "${ATESPACE}" -o json 2>/dev/null \
    | jq -r '.status.goldenSnapshotStatus.goldenTag.name // empty')"
  [[ -n "${tag}" ]] && break
  sleep 5
done
[[ -n "${tag}" ]] || die "the s3-agent golden snapshot did not finish; check: kubectl ate get actor-template s3-agent -a ${ATESPACE} -o yaml"
ate get actor-template s3-agent -a "${ATESPACE}"

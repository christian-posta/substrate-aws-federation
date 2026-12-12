#!/usr/bin/env bash
# Adds or removes the egress gateway's S3 signing route (docs/gateway-federation.md)
# in ConfigMap atenet-egress-agentgateway-config, then restarts atenet-egress.
#   off             the configuration Substrate shipped
#   shared-session  the experiment in gateway walkthrough step 6: stock AgentGateway signs every
#                   actor's requests with one hour of credentials for one test role
#                   (scripts/71-shared-session-role.sh)
#   web-identity    gateway federation, gateway walkthrough step 2: patched AgentGateway's
#                   webIdentity with token.substrate mints each actor's JWT and signs
#                   with that actor's credentials from AssumeRoleWithWebIdentity on
#                   the actor role. The session is named
#                   <atespace>.<name> unless SESSION_NAME (a fixed name) or
#                   SESSION_NAME_EXPR (CEL; jwt holds the actor JWT's claims) is set:
#                     SESSION_NAME_EXPR='jwt.sub.replace("actor/", "").replace("/", ".")'
#                   DURATION (a duration like 15m, at most the role's maximum) sets how
#                   long STS issues each actor's credentials for; one hour if unset.
# The route matches the S3 hosts, keeps substrateEgress (actor authorization and
# the egress policy still apply), removes the SDK's signature headers, and adds
# backendAuth. Running kubectl ate install again puts the shipped configuration back.
source "$(dirname "$0")/lib.sh"

mode="${1:-}"
cm=atenet-egress-agentgateway-config
orig="${STATE_DIR}/egress-config.orig.yaml"
out="${STATE_DIR}/egress-config.${mode}.yaml"

current() { k -n ate-system get configmap "${cm}" -o jsonpath='{.data.config\.yaml}'; }

# The shipped configuration, saved the first time this runs.
if [[ ! -s "${orig}" ]]; then
  current > "${orig}.new"
  if [[ "$(yq '[.binds[].listeners[].routes[]? | select(.name == "aws-s3-signing")] | length' "${orig}.new")" != 0 ]]; then
    rm -f "${orig}.new"
    die "${cm} already has the signing route and ${orig} is missing; reinstall Substrate or restore it by hand"
  fi
  mv "${orig}.new" "${orig}"
fi

case "${mode}" in
  off)
    cp "${orig}" "${out}"
    ;;
  shared-session)
    role_arn="$(stack_output "${SHARED_SESSION_STACK}" SharedSessionRoleArn)"
    [[ "${role_arn}" == arn:* ]] || die "no test role; run scripts/71-shared-session-role.sh"
    log "Assuming ${role_arn} for one hour"
    creds="$(aws sts assume-role --role-arn "${role_arn}" --role-session-name egress-gateway-shared \
      --duration-seconds 3600 --query Credentials --output json)"
    auth="$(jq -c --arg region "${AWS_REGION}" \
      '{aws: {accessKeyId: .AccessKeyId, secretAccessKey: .SecretAccessKey, sessionToken: .SessionToken, region: $region, serviceName: "s3"}}' \
      <<<"${creds}")"
    log "The gateway's credentials expire at $(jq -r .Expiration <<<"${creds}"); rerun this to renew"
    ;;
  web-identity)
    role_arn="$(stack_output "${FEDERATION_STACK}" ActorRoleArn)"
    [[ "${role_arn}" == arn:* ]] || die "no actor role; run scripts/50-aws-federation.sh"
    [[ -z "${SESSION_NAME:-}" || -z "${SESSION_NAME_EXPR:-}" ]] || die "set SESSION_NAME or SESSION_NAME_EXPR, not both"
    auth="$(jq -nc --arg region "${AWS_REGION}" --arg role "${role_arn}" \
      --arg name "${SESSION_NAME:-}" --arg expr "${SESSION_NAME_EXPR:-}" --arg duration "${DURATION:-}" '
      {aws: {region: $region, serviceName: "s3", webIdentity: (
        {roleArn: $role, token: {substrate: {audiences: ["sts.amazonaws.com"]}}}
        + (if $name != "" then {sessionName: $name} elif $expr != "" then {sessionName: {expression: $expr}} else {} end)
        + (if $duration != "" then {duration: $duration} else {} end)
      )}}')"
    ;;
  *)
    die "usage: $0 off|shared-session|web-identity"
    ;;
esac

if [[ "${mode}" != off ]]; then
  # A copy of the HTTPS listener's catch-all route, limited to the S3 hosts.
  AUTH="${auth}" REGION="${AWS_REGION}" yq '
    (.binds[].listeners[] | select(.protocol == "HTTPS") | .routes) |= (
      [ .[0] * {
          "name": "aws-s3-signing",
          "hostnames": ["*.s3." + strenv(REGION) + ".amazonaws.com", "s3." + strenv(REGION) + ".amazonaws.com"],
          "policies": {"requestHeaderModifier": {"remove": ["authorization", "x-amz-date", "x-amz-security-token"]}},
          "backends": [.[0].backends[0] * {"policies": {"backendAuth": (strenv(AUTH) | from_json)}}]
        }
      ] + .)
  ' "${orig}" > "${out}"
fi

# Validate with the image atenet-egress runs. The configuration names
# certificate files only the pod has, so throwaway ones stand in for them.
image="$(k -n ate-system get deploy atenet-egress -o jsonpath='{.spec.template.spec.containers[?(@.name=="agentgateway")].image}')"
certs="${STATE_DIR}/agw-validate"
if [[ ! -s "${certs}/pod/credential-bundle.pem" ]]; then
  mkdir -p "${certs}"/{pod,svc,actorca,mitm}
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 -subj /CN=validate \
    -keyout "${certs}/mitm/tls.key" -out "${certs}/mitm/tls.crt" 2>/dev/null
  cat "${certs}/mitm/tls.crt" "${certs}/mitm/tls.key" > "${certs}/pod/credential-bundle.pem"
  cp "${certs}/pod/credential-bundle.pem" "${certs}/svc/credential-bundle.pem"
  cp "${certs}/mitm/tls.crt" "${certs}/svc/trust-bundle.pem"
  cp "${certs}/mitm/tls.crt" "${certs}/actorca/ca.crt"
fi
log "Validating with ${image}"
docker run --rm -e POD_IP=127.0.0.1 \
  -v "${certs}/pod:/run/podidentity.podcert.ate.dev:ro" -v "${certs}/svc:/run/servicedns.podcert.ate.dev:ro" \
  -v "${certs}/actorca:/run/actor-id-ca-certs:ro" -v "${certs}/mitm:/run/egress-mitm:ro" \
  -v "${out}:/config.yaml:ro" "${image}" --validate-only -f /config.yaml

log "Applying ${cm} (${mode})"
k -n ate-system create configmap "${cm}" --from-file=config.yaml="${out}" --dry-run=client -o yaml | k replace -f -
k -n ate-system rollout restart deploy/atenet-egress
rollout atenet-egress
echo "rendered configuration: ${out}"

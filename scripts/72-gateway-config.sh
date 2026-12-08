#!/usr/bin/env bash
# Adds or removes the egress gateway's S3 signing route (docs/gateway-signing.md)
# in ConfigMap atenet-egress-agentgateway-config, then restarts atenet-egress.
#   off           the configuration Substrate shipped
#   static        phase 1: stock AgentGateway signs with one-hour credentials for
#                 the test role (scripts/71-gateway-signing-aws.sh), shared by every actor
#   web-identity  phase 2: patched AgentGateway mints each actor's JWT and signs with
#                 credentials from AssumeRoleWithWebIdentity on the actor role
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
  static)
    role_arn="$(stack_output "${GATEWAY_SIGNING_STACK}" TestSigningRoleArn)"
    [[ "${role_arn}" == arn:* ]] || die "no test role; run scripts/71-gateway-signing-aws.sh"
    log "Assuming ${role_arn} for one hour"
    creds="$(aws sts assume-role --role-arn "${role_arn}" --role-session-name egress-gateway-phase1 \
      --duration-seconds 3600 --query Credentials --output json)"
    auth="$(jq -c --arg region "${AWS_REGION}" \
      '{aws: {accessKeyId: .AccessKeyId, secretAccessKey: .SecretAccessKey, sessionToken: .SessionToken, region: $region, serviceName: "s3"}}' \
      <<<"${creds}")"
    log "The gateway's credentials expire at $(jq -r .Expiration <<<"${creds}"); rerun this to renew"
    ;;
  web-identity)
    role_arn="$(stack_output "${FEDERATION_STACK}" ActorRoleArn)"
    [[ "${role_arn}" == arn:* ]] || die "no actor role; run scripts/50-aws-federation.sh"
    auth="$(jq -nc --arg region "${AWS_REGION}" --arg role "${role_arn}" \
      '{aws: {region: $region, serviceName: "s3", substrateWebIdentity: {roleArn: $role, audiences: ["sts.amazonaws.com"]}}}')"
    ;;
  *)
    die "usage: $0 off|static|web-identity"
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
k -n ate-system rollout status deploy/atenet-egress --timeout=180s
echo "rendered configuration: ${out}"

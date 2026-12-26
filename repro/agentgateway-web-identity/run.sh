#!/usr/bin/env bash
# Exercises backendAuth.aws webIdentity with token.request against AWS, using the
# test IdP from scripts/74-test-idp.sh. Needs an AgentGateway build with
# webIdentity (AGW_BIN), curl, envsubst, and the POC's AWS stacks.
#
#   AGW_BIN=/path/to/agentgateway ./run.sh
set -uo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
source "${root}/scripts/lib.sh"

: "${AGW_BIN:?set AGW_BIN to an agentgateway binary with webIdentity}"
ROLE_ARN="$(stack_output "${TEST_IDP_STACK}" RoleArn)"
BUCKET="$(stack_output "${FEDERATION_STACK}" DataBucketName)"
export AWS_REGION ROLE_ARN
out="$(mktemp -d)"
trap '[ -n "${agw_pid:-}" ] && kill "$agw_pid" 2>/dev/null; rm -rf "$out"' EXIT

envsubst < config.yaml.tmpl > "${out}/config.yaml"
"${AGW_BIN}" -f "${out}/config.yaml" > "${out}/agw.log" 2>&1 &
agw_pid=$!
for _ in $(seq 1 30); do curl -s -o /dev/null localhost:8081/ && break; sleep 1; done

alice="$("${root}/scripts/75-test-idp-token.sh" alice)"
bob="$("${root}/scripts/75-test-idp-token.sh" bob)"
expired="$("${root}/scripts/75-test-idp-token.sh" alice -60)"
tampered="${alice%?????}AAAAA"

whoami() {
  curl -s localhost:8081/ -H "authorization: Bearer $1" \
    -d 'Action=GetCallerIdentity&Version=2011-06-15' -o "${out}/body" -w '%{http_code}'
  printf ' %s\n' "$(grep -o '<Arn>[^<]*</Arn>' "${out}/body" || head -c 120 "${out}/body")"
}
s3() { # METHOD KEY TOKEN [BODY]
  local hash
  hash="$(printf '%s' "${4:-}" | shasum -a 256 | cut -d' ' -f1)"
  curl -s -X "$1" "localhost:8082/${BUCKET}/$2" -H "authorization: Bearer $3" \
    -H "x-amz-content-sha256: ${hash}" ${4:+--data-binary "$4"} -o "${out}/body" -w '%{http_code}'
  printf ' %s\n' "$(grep -o '<Code>[^<]*</Code>' "${out}/body" || head -c 80 "${out}/body")"
}

echo "1. GetCallerIdentity as alice:          $(whoami "$alice")"
echo "2. GetCallerIdentity as bob:            $(whoami "$bob")"
echo "3. GetCallerIdentity, no token:         $(curl -s -o /dev/null -w '%{http_code}' localhost:8081/ -d 'Action=GetCallerIdentity&Version=2011-06-15')"
echo "4. GetCallerIdentity, expired token:    $(whoami "$expired")"
echo "5. GetCallerIdentity, bad signature:    $(whoami "$tampered")"
echo "6. alice puts web-identity/alice/:      $(s3 PUT web-identity/alice/hello.txt "$alice" 'hello from alice')"
echo "7. alice gets it back:                  $(s3 GET web-identity/alice/hello.txt "$alice")"
echo "8. bob reads alice's object:            $(s3 GET web-identity/alice/hello.txt "$bob")"
echo "9. bob puts web-identity/bob/:          $(s3 PUT web-identity/bob/hello.txt "$bob" 'hello from bob')"

echo; echo "gateway log:"
grep -E 'http.status' "${out}/agw.log" | sed -E 's/.*(bind="?[^ ]+).*(http.method=[A-Z]+).*(http.status=[0-9]+)( .*error="[^"]*")?.*/\1 \2 \3\4/'

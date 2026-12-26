#!/usr/bin/env bash
# Puts objects to S3 through AgentGateway's backendAuth.aws with the AWS CLI's
# default settings. Needs Docker, the AWS CLI v2, openssl, envsubst, and AWS
# credentials that can write to s3://$BUCKET/$PREFIX.
#
#   BUCKET=my-bucket ./run.sh                      stock AgentGateway (AGW_IMAGE)
#   BUCKET=my-bucket AGW_BIN=/path/to/agentgateway ./run.sh   a local build
set -uo pipefail
cd "$(dirname "$0")"

: "${BUCKET:?set BUCKET to a bucket you can write to}"
AWS_REGION="${AWS_REGION:-$(aws configure get region || echo us-west-2)}"
PREFIX="${PREFIX:-agentgateway-repro}"
AGW_IMAGE="${AGW_IMAGE:-cr.agentgateway.dev/agentgateway:v1.8.1}"
AGW_BIN="${AGW_BIN:-}"
out="$(mktemp -d)"
trap 'docker rm -f agw-s3-repro >/dev/null 2>&1; [ -n "${agw_pid:-}" ] && kill "$agw_pid" 2>/dev/null; rm -rf "$out"' EXIT

# The gateway's credentials, from the default chain.
creds="$(aws configure export-credentials --format env)" || { echo "no AWS credentials for the gateway" >&2; exit 1; }
eval "$creds"
export AWS_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN="${AWS_SESSION_TOKEN:-}"

openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=localhost \
  -addext subjectAltName=DNS:localhost -keyout "$out/tls.key" -out "$out/tls.crt" 2>/dev/null
chmod 644 "$out/tls.key"
envsubst < config.yaml.tmpl > "$out/config.yaml"

if [ -n "$AGW_BIN" ]; then
  sed "s#/repro/#$out/#" "$out/config.yaml" > "$out/config.local.yaml"
  "$AGW_BIN" -f "$out/config.local.yaml" > "$out/agw.log" 2>&1 &
  agw_pid=$!
  echo "gateway: $AGW_BIN ($("$AGW_BIN" --version 2>/dev/null | sed -n 's/.*"version": "\(.*\)",/\1/p'))"
else
  docker run -d --name agw-s3-repro -p 8443:8443 -v "$out:/repro:ro" "$AGW_IMAGE" -f /repro/config.yaml >/dev/null
  echo "gateway: $AGW_IMAGE"
fi
for _ in $(seq 1 30); do curl -sk -o /dev/null https://localhost:8443/ && break; sleep 1; done

# The client: placeholder keys, path-style addressing, the CLI's default checksum settings.
cat > "$out/client-config" <<CFG
[default]
region = $AWS_REGION
s3 =
  addressing_style = path
CFG
client() {
  env -u AWS_SESSION_TOKEN -u AWS_PROFILE AWS_CONFIG_FILE="$out/client-config" AWS_SHARED_CREDENTIALS_FILE=/dev/null \
    AWS_ACCESS_KEY_ID=AKIAPLACEHOLDER00000 AWS_SECRET_ACCESS_KEY=placeholder AWS_CA_BUNDLE="$out/tls.crt" \
    aws --endpoint-url https://localhost:8443 "$@"
}

printf 'hello' > "$out/small.txt"
head -c $((5 * 1024 * 1024)) /dev/zero > "$out/big.bin"

echo; echo "1. put-object, 5 bytes, default settings"
client s3api put-object --bucket "$BUCKET" --key "$PREFIX/small.txt" --body "$out/small.txt" --query ETag --output text 2>&1 | tail -2
echo; echo "2. list-objects-v2 (no body)"
client s3api list-objects-v2 --bucket "$BUCKET" --prefix "$PREFIX/" --query 'Contents[].Key' --output text 2>&1 | tail -2
echo; echo "3. put-object, 5 MiB, default settings"
client s3api put-object --bucket "$BUCKET" --key "$PREFIX/big.bin" --body "$out/big.bin" --query ETag --output text 2>&1 | tail -2

echo; echo "gateway log:"
if [ -n "$AGW_BIN" ]; then cat "$out/agw.log"; else docker logs agw-s3-repro 2>&1; fi | grep -E 'request (gateway|route)|error=|http.status' | sed -E 's/.*(http.method=[A-Z]+).*(http.path=[^ ]+).*(http.status=[0-9]+)(.*error="[^"]*")?.*/\1 \2 \3\4/' | tail -6

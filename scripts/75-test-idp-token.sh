#!/usr/bin/env bash
# Prints a JWT from the test IdP (scripts/74-test-idp.sh) for SUB.
#   scripts/75-test-idp-token.sh alice [TTL_SECONDS, default 900]
source "$(dirname "$0")/lib.sh"

sub="${1:?usage: $0 SUB [TTL_SECONDS]}"
ttl="${2:-900}"
out="${STATE_DIR}/test-idp"
[[ -s "${out}/key.pem" ]] || die "no test IdP key; run 74-test-idp.sh"
issuer="https://$(stack_output "${ISSUER_STACK}" DistributionDomain)/test-idp"

python3 - "${issuer}" "${sub}" "${ttl}" "$(cat "${out}/kid")" "${out}/key.pem" <<'PY'
import base64, json, subprocess, sys, time
issuer, sub, ttl, kid, key = sys.argv[1:]
b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
now = int(time.time())
header = b64(json.dumps({"alg": "RS256", "typ": "JWT", "kid": kid}).encode())
claims = b64(json.dumps({"iss": issuer, "sub": sub, "email": f"{sub}@example.com", "aud": "sts.amazonaws.com", "iat": now, "nbf": now, "exp": now + int(ttl)}).encode())
signing_input = f"{header}.{claims}".encode()
sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key, "-binary"], input=signing_input, capture_output=True, check=True).stdout
print(f"{header}.{claims}.{b64(sig)}")
PY

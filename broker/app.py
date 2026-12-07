"""AWS container-credentials broker for Substrate actors.

The AWS SDK's container credential provider calls this endpoint with the value
of AWS_CONTAINER_AUTHORIZATION_TOKEN in the Authorization header. The actor
sends a placeholder; Substrate's egress gateway replaces it with an actor JWT.
The broker trades that JWT at STS and returns the credentials in the format
the SDK expects.

The broker holds no AWS credentials of its own: AssumeRoleWithWebIdentity is
an unauthenticated call, and STS verifies the JWT against Substrate's issuer.
"""

import base64
import json
import os
import re

import boto3
from botocore.exceptions import ClientError

ROLE_ARN = os.environ["ROLE_ARN"]
DURATION_SECONDS = int(os.environ.get("DURATION_SECONDS", "900"))

sts = boto3.client("sts")


def handler(event, context):
    headers = {k.lower(): v for k, v in (event.get("headers") or {}).items()}
    token = headers.get("authorization", "").strip()
    if token.lower().startswith("bearer "):
        token = token[len("bearer "):]

    claims = _unverified_claims(token)
    if claims is None:
        return _response(401, {"message": "Authorization does not hold a JWT"})

    # STS verifies the token. The claims here only name the session, so
    # CloudTrail shows which actor each set of credentials belongs to.
    sub = claims.get("sub", "")
    session_name = re.sub(r"[^\w+=,.@-]", ".", sub.removeprefix("actor/"))[:64] or "unknown"

    try:
        result = sts.assume_role_with_web_identity(
            RoleArn=ROLE_ARN,
            RoleSessionName=session_name,
            WebIdentityToken=token,
            DurationSeconds=DURATION_SECONDS,
        )
    except ClientError as e:
        error = e.response["Error"]
        print(json.dumps({"event": "denied", "sub": sub, "code": error["Code"], "message": error["Message"]}))
        return _response(403, {"code": error["Code"], "message": error["Message"]})

    creds = result["Credentials"]
    print(json.dumps({
        "event": "issued",
        "sub": sub,
        "actorUID": (claims.get("actor.ate.dev") or {}).get("actorUID"),
        "assumedRole": result["AssumedRoleUser"]["Arn"],
        "expiration": creds["Expiration"].isoformat(),
    }))
    return _response(200, {
        "AccessKeyId": creds["AccessKeyId"],
        "SecretAccessKey": creds["SecretAccessKey"],
        "Token": creds["SessionToken"],
        "Expiration": creds["Expiration"].strftime("%Y-%m-%dT%H:%M:%SZ"),
    })


def _unverified_claims(token):
    parts = token.split(".")
    if len(parts) != 3:
        return None
    try:
        payload = parts[1] + "=" * (-len(parts[1]) % 4)
        return json.loads(base64.urlsafe_b64decode(payload))
    except ValueError:
        return None


def _response(status, body):
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json"},
        "body": json.dumps(body),
    }

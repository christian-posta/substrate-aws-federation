"""Demo actor: a small HTTP API over S3 that uses the default AWS SDK
credential chain. It has no credential logic of its own; the ActorTemplate
points AWS_CONTAINER_CREDENTIALS_FULL_URI at the credentials broker."""

import json
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import boto3
from botocore.exceptions import ClientError, CredentialRetrievalError

BUCKET = os.environ["DATA_BUCKET"]
PORT = int(os.environ.get("PORT", "8080"))

# Created on first use, not at startup: the golden snapshot is taken before the
# actor has an egress policy, and no credentials belong in it.
_session = None


def session():
    global _session
    if _session is None:
        _session = boto3.Session()
    return _session


def whoami(_):
    identity = session().client("sts").get_caller_identity()
    return {k: identity[k] for k in ("Arn", "UserId", "Account")}


def creds(query):
    c = session().get_credentials()
    out = {
        "method": c.method,
        "accessKeyId": c.access_key,
        "expiration": c._expiry_time.isoformat() if getattr(c, "_expiry_time", None) else None,
    }
    if query.get("reveal") == ["true"]:
        frozen = c.get_frozen_credentials()
        out.update(secretAccessKey=frozen.secret_key, sessionToken=frozen.token)
    return out


def put(body):
    session().client("s3").put_object(Bucket=BUCKET, Key=body["key"], Body=body.get("body", "").encode())
    return {"put": f"s3://{BUCKET}/{body['key']}"}


def get(body):
    obj = session().client("s3").get_object(Bucket=BUCKET, Key=body["key"])
    return {"key": body["key"], "body": obj["Body"].read().decode()}


def list_objects(body):
    resp = session().client("s3").list_objects_v2(Bucket=BUCKET, Prefix=body["prefix"])
    return {"keys": [o["Key"] for o in resp.get("Contents", [])]}


GET_ROUTES = {"/whoami": whoami, "/creds": creds}
POST_ROUTES = {"/put": put, "/get": get, "/list": list_objects}


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        url = urlparse(self.path)
        if url.path == "/readyz":
            return self._send(200, {"ok": True})
        self._dispatch(GET_ROUTES.get(url.path), parse_qs(url.query))

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        try:
            body = json.loads(self.rfile.read(length) or b"{}")
        except ValueError:
            return self._send(400, {"error": "body is not JSON"})
        self._dispatch(POST_ROUTES.get(urlparse(self.path).path), body)

    def _dispatch(self, fn, arg):
        if fn is None:
            return self._send(404, {"error": "not found"})
        try:
            self._send(200, fn(arg))
        except ClientError as e:
            status = e.response.get("ResponseMetadata", {}).get("HTTPStatusCode", 500)
            self._send(status, {"error": e.response["Error"]["Code"], "message": e.response["Error"].get("Message")})
        except CredentialRetrievalError as e:
            self._send(502, {"error": "CredentialRetrievalError", "message": str(e)})
        except KeyError as e:
            self._send(400, {"error": f"missing field {e}"})
        except Exception as e:
            self._send(502, {"error": type(e).__name__, "message": str(e)})

    def _send(self, status, payload):
        data = json.dumps(payload, default=str).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()

"""Demo actor: a small HTTP API over S3 that uses the default AWS SDK
credential chain. It has no credential logic of its own. The s3-agent template
points AWS_CONTAINER_CREDENTIALS_FULL_URI at the credentials broker; the
s3-agent-signed template gives it placeholder keys, and the egress gateway
signs its requests."""

import json
import os
import ssl
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

import boto3
from botocore.config import Config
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


def s3(body):
    """An S3 client. Two optional request fields change what the SDK declares
    in x-amz-content-sha256: payloadSigning (true: sign the body's SHA-256) and
    checksum (when_supported, the SDK's default, or when_required). With the
    default checksum, uploads stream with a trailer whatever payloadSigning says."""
    if "payloadSigning" not in body and "checksum" not in body:
        return session().client("s3")
    config = Config(
        s3={"payload_signing_enabled": bool(body.get("payloadSigning"))},
        request_checksum_calculation=body.get("checksum", "when_supported"),
    )
    return session().client("s3", config=config)


def put(body):
    data = b"x" * int(body["size"]) if "size" in body else body.get("body", "").encode()
    s3(body).put_object(Bucket=BUCKET, Key=body["key"], Body=data)
    return {"put": f"s3://{BUCKET}/{body['key']}", "bytes": len(data)}


def get(body):
    obj = s3(body).get_object(Bucket=BUCKET, Key=body["key"])
    return {"key": body["key"], "body": obj["Body"].read().decode()}


def list_objects(body):
    resp = s3(body).list_objects_v2(Bucket=BUCKET, Prefix=body["prefix"])
    return {"keys": [o["Key"] for o in resp.get("Contents", [])]}


def multipart(body):
    """Uploads parts of partSize bytes (default 5 MiB, S3's minimum) and
    completes the upload."""
    client = s3(body)
    part_size = int(body.get("partSize", 5 * 1024 * 1024))
    upload = client.create_multipart_upload(Bucket=BUCKET, Key=body["key"])
    try:
        parts = []
        for number in range(1, int(body.get("parts", 2)) + 1):
            resp = client.upload_part(Bucket=BUCKET, Key=body["key"], UploadId=upload["UploadId"],
                                      PartNumber=number, Body=b"x" * part_size)
            parts.append({"PartNumber": number, "ETag": resp["ETag"]})
        client.complete_multipart_upload(Bucket=BUCKET, Key=body["key"], UploadId=upload["UploadId"],
                                         MultipartUpload={"Parts": parts})
    except Exception:
        client.abort_multipart_upload(Bucket=BUCKET, Key=body["key"], UploadId=upload["UploadId"])
        raise
    return {"multipart": f"s3://{BUCKET}/{body['key']}", "parts": len(parts), "partSize": part_size}


def presign(body):
    """Presigns a GetObject URL with the SDK's credentials, then fetches it."""
    # The regional endpoint: boto3 otherwise presigns for the global host, which
    # the egress policy doesn't allow.
    region = session().region_name
    client = session().client("s3", endpoint_url=f"https://s3.{region}.amazonaws.com",
                              config=Config(s3={"addressing_style": "virtual"}))
    url = client.generate_presigned_url("get_object", Params={"Bucket": BUCKET, "Key": body["key"]}, ExpiresIn=300)
    try:
        # Trust Substrate's projected bundle, which includes the egress gateway's CA.
        context = ssl.create_default_context(cafile="/run/ate/egress-trust-bundle/trust-bundle.pem")
        with urllib.request.urlopen(url, timeout=10, context=context) as resp:
            return {"status": resp.status, "body": resp.read(200).decode(errors="replace")}
    except urllib.error.HTTPError as e:
        return {"status": e.code, "body": e.read(300).decode(errors="replace")}


GET_ROUTES = {"/whoami": whoami, "/creds": creds}
POST_ROUTES = {"/put": put, "/get": get, "/list": list_objects, "/multipart": multipart, "/presign": presign}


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

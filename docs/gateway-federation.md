# Gateway federation

In gateway federation, Substrate's egress gateway (AgentGateway, in `atenet-egress`) does the AWS federation for the actor. It exchanges the actor's JWT for AWS credentials and signs each S3 request with them. The actor holds only placeholder keys.

It works end to end on Substrate v1.0.1 with a patched AgentGateway (upstream `main` plus `patches/`). The [gateway walkthrough](walkthrough-gateway.md) runs it (`./walkthrough.sh gateway`). The [README](../README.md) compares it with [broker federation](broker-federation.md), the approach that works today with released versions. [aws-concepts.md](aws-concepts.md) defines the AWS pieces both use, and [gateway-federation-plan.md](gateway-federation-plan.md) has the status, the remaining phases, and the research behind them.

## Why

Broker federation works, but the actor ends up holding real AWS credentials:

- **They work wherever they're copied.** Broker walkthrough step 7 uses an actor's key, secret, and session token from CloudShell. An `aws:SourceIp` condition limits that to the cluster's egress address, but anything else behind that address can still use them.
- **They're in the actor's memory for up to an hour.** Snapshots capture them, so they survive suspend and resume (broker step 6).
- **The gateway can't see the S3 calls.** S3 is `tlsPassthrough` so the SDK's signature reaches AWS unchanged. The gateway logs connections, not requests.

Gateway federation keeps the AWS credentials, and the JWT, in the gateway. The actor never has anything worth copying, and the gateway sees and logs every S3 request with the actor that made it.

## How it works

![Gateway federation flow: the SDK signs with placeholder keys; the gateway removes that signature, mints the actor's JWT, exchanges it at STS for one-hour credentials it caches per actor, and signs the request with them](diagrams/gateway-federation-flow.svg)

The egress gateway does both the broker's job and the SDK's signing. Two parties take part: the actor (the same Python and boto3 image, with placeholder keys) and Substrate's egress gateway, running AgentGateway with this POC's patch. AWS-side, it uses the issuer, OIDC provider, actor role, and bucket from broker federation unchanged.

Two kinds of requests reach AWS now, and the actor sends only one of them:

| Request | Sent by | When | `Authorization` |
|---|---|---|---|
| S3 calls: `PutObject`, `GetObject`, `ListObjectsV2`, … | the actor's SDK, then the gateway | every call | the SDK's signature with the placeholder key, which the gateway replaces with its own |
| STS `AssumeRoleWithWebIdentity` | the egress gateway | the actor's first S3 call, then a request in the 5 minutes before the cached credentials expire (one hour, or `duration`) | none: the call is unsigned, and the actor's JWT goes in the request |

1. **The SDK signs with placeholder keys.** The ActorTemplate sets `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `AWS_SESSION_TOKEN` to placeholders. boto3 finds them first in its credential chain, so it never fetches credentials. It signs each S3 request as usual; the signature is worthless.
2. **The connection goes through `atunnel` to the egress gateway,** as in broker federation. The gateway knows which actor is calling from the `worker-for-actor` certificate `atunnel` presents.
3. **The actor's egress policy has an `https` rule for S3,** where broker federation has `tlsPassthrough`. So the gateway terminates TLS and can read and change the request. The request matches the gateway's signing route, `aws-s3-signing`.
4. **The route removes the SDK's signature:** `Authorization` (which carries the key ID, the signed headers, and the `Signature` itself), `X-Amz-Date`, and `X-Amz-Security-Token`. It keeps `X-Amz-Content-SHA256`, the SDK's declaration of how the body is sent, because the gateway signs over it (see [the request, before and after](#the-request-before-and-after-the-gateway)).
5. **The gateway gets the actor's credentials.** If it has none cached for this actor, or they're about to expire, it mints an actor JWT for it (`sub=actor/aws-fed/s3-signed-1`, `aud=sts.amazonaws.com`), the same kind of JWT it puts in the broker request in broker federation. It passes the JWT to STS `AssumeRoleWithWebIdentity` on the actor role, with session name `aws-fed.s3-signed-1`. STS checks it exactly as it does for the broker and returns credentials for one hour (or the route's `duration`), which the gateway caches for that actor.
6. **The gateway signs the request with them and sends it to S3.** S3 sees a request signed by the actor's own session, and the role's `${sub}` policy limits it to the actor's prefix.

## What the actor has

The `s3-agent-signed` ActorTemplate (gateway walkthrough 3.1) has the same image as `s3-agent`, with three placeholder variables and no container credential variables:

```yaml
env:
- name: AWS_ACCESS_KEY_ID
  value: AKIAPLACEHOLDER00000
- name: AWS_SECRET_ACCESS_KEY
  value: placeholder-secret-access-key
- name: AWS_SESSION_TOKEN
  value: placeholder-session-token
```

Asked what credentials it holds, the running actor shows only that (gateway walkthrough 3.3):

```
$ curl -s localhost:18085/creds | jq -c
{"method":"env","accessKeyId":"AKIAPLACEHOLDER00000","expiration":null}
```

`method: env` means boto3 took the keys from the environment, the first stop in its credential chain. There's no URL to fetch credentials from and no JWT anywhere in the actor. Its egress policy (`manifests/egress-policy-signed.yaml.tmpl`) has one rule, with no effects:

```yaml
rules:
- https:
    hostnames:
    - "*.s3.us-west-2.amazonaws.com"
    - "s3.us-west-2.amazonaws.com"
```

`https` makes the gateway terminate TLS for S3, which is what sends the requests to the signing route. There's no STS rule: if the actor could reach STS through a signing route, it could ask for credentials of its own.

## The request, before and after the gateway

![An S3 request before and after the gateway's signing route: the SDK's Authorization, X-Amz-Date, and X-Amz-Security-Token are removed; the gateway gets the actor's credentials and signs again over the declared X-Amz-Content-SHA256; the body passes through unchanged](diagrams/request-rewrite.png)

This is the `PutObject` boto3 1.44 sends with the `s3-agent-signed` environment. It was captured by running the actor image against a local HTTPS listener standing in for S3; the `amz-sdk-*` and `User-Agent` headers are cut:

```
PUT /actor/aws-fed/s3-signed-1/notes.txt HTTP/1.1
Host: substrate-aws-fed-federation-databucket-v6zeoyhjlv99.s3.us-west-2.amazonaws.com
Expect: 100-continue
Transfer-Encoding: chunked
Content-Encoding: aws-chunked
X-Amz-Trailer: x-amz-checksum-crc32
X-Amz-Decoded-Content-Length: 45
x-amz-sdk-checksum-algorithm: CRC32
X-Amz-Date: 20261209T205856Z
X-Amz-Security-Token: placeholder-session-token
X-Amz-Content-SHA256: STREAMING-UNSIGNED-PAYLOAD-TRAILER
Authorization: AWS4-HMAC-SHA256 Credential=AKIAPLACEHOLDER00000/20261209/us-west-2/s3/aws4_request, SignedHeaders=content-encoding;host;x-amz-content-sha256;x-amz-date;x-amz-decoded-content-length;x-amz-sdk-checksum-algorithm;x-amz-security-token;x-amz-trailer, Signature=510ebe0ebd6208524422b43fed7b3a0f9ad2d9aa14a5e0ecb4f3421f398bcdaf
```

And this is the same request as the patched gateway sends it on. It was captured with the patched AgentGateway image running locally between the actor image and the listener, with the same signing route but explicit example credentials (`ASIAEXAMPLEGATEWAY01`) in place of web identity, since that needs Substrate. In the cluster, the key is the actor's own session:

```
PUT /actor/aws-fed/s3-signed-1/notes.txt HTTP/1.1
host: substrate-aws-fed-federation-databucket-v6zeoyhjlv99.s3.us-west-2.amazonaws.com
expect: 100-continue
transfer-encoding: chunked
content-encoding: aws-chunked
x-amz-trailer: x-amz-checksum-crc32
x-amz-decoded-content-length: 45
x-amz-sdk-checksum-algorithm: CRC32
x-amz-content-sha256: STREAMING-UNSIGNED-PAYLOAD-TRAILER
x-amz-date: 20261209T210032Z
authorization: AWS4-HMAC-SHA256 Credential=ASIAEXAMPLEGATEWAY01/20261209/us-west-2/s3/aws4_request, SignedHeaders=host;x-amz-content-sha256;x-amz-date;x-amz-decoded-content-length;x-amz-sdk-checksum-algorithm;x-amz-security-token;x-amz-trailer, Signature=3d97223238bd85b057c4c227725ea2e59bf97060f73f98d7b11b7265936cf2e6
x-amz-security-token: example-session-token

57
2d
written by s3-signed-1, signed by the gateway
0
x-amz-checksum-crc32:xqPw/w==
```

What changed:

- **Replaced:** `authorization`, `x-amz-date`, and `x-amz-security-token`. The gateway's signature uses its own key, time, and session token.
- **Kept and signed as is:** `x-amz-content-sha256`. boto3 uploads over HTTPS as `aws-chunked` with a CRC32 checksum at the end, and declares `STREAMING-UNSIGNED-PAYLOAD-TRAILER`: the body isn't part of the signature, and S3 checks the trailer checksum instead. The gateway signs that declared value, so the body can stream through without being read.
- **Unchanged:** the body. `2d` is the 45-byte chunk, `0` ends the chunks, and the checksum follows. (`57` is the outer HTTP chunk the gateway wraps it in.) The gateway signs fewer headers than the SDK did (no `content-encoding`), and S3 accepts that (gateway walkthrough 3.4).

What the SDK declares in `x-amz-content-sha256` depends on the request and its settings. All four were captured from boto3 1.44, using the actor's `payloadSigning` and `checksum` options (walkthrough, "Running the commands yourself"):

| Request | `x-amz-content-sha256` |
|---|---|
| `PutObject`, defaults (also with `payloadSigning` alone) | `STREAMING-UNSIGNED-PAYLOAD-TRAILER` |
| `PutObject` with `checksum: when_required` | `UNSIGNED-PAYLOAD` |
| `PutObject` with `payloadSigning` and `checksum: when_required` | the body's hex SHA-256 |
| `GetObject`, `ListObjectsV2` | the empty body's hex SHA-256 (`e3b0c442…`) |

The patched gateway signs whichever of these the request carries. It refuses only chunk-signed uploads (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD` and similar), which chain a signature per chunk from the client's secret key. boto3 doesn't send those over HTTPS.

## The signing route

The egress gateway's configuration is a static AgentGateway file, `config.yaml` in ConfigMap `atenet-egress-agentgateway-config` in `ate-system`. Substrate's chart doesn't expose routes or backend auth, so `scripts/72-gateway-config.sh web-identity` adds the route (gateway walkthrough 2.3). It's a copy of the HTTPS listener's catch-all route, placed ahead of it and limited to the S3 hosts.

This is the HTTPS listener as the walkthrough deploys it, with the signing route. Everything else in the file is what Substrate shipped. The comments mark what the route copies from the catch-all route and what it adds:

```yaml
binds:
- mode: internal
  protocol: AUTO
  listeners:
  - protocol: HTTPS
    tls:                                 # the gateway terminates the actor's TLS with its own CA
      mode: dynamicCa
      cert: /run/egress-mitm/tls.crt
      key: /run/egress-mitm/tls.key
    routes:
    - name: aws-s3-signing               # added: matched before the catch-all
      hostnames:
      - '*.s3.us-west-2.amazonaws.com'
      - s3.us-west-2.amazonaws.com
      policies:
        substrateEgress:                 # copied: actor identity, egress policy, JWT minter
          host: api.ate-system.svc:443
          policies:
            backendTLS:
              cert: /run/podidentity.podcert.ate.dev/credential-bundle.pem
              key: /run/podidentity.podcert.ate.dev/credential-bundle.pem
              root: /run/servicedns.podcert.ate.dev/trust-bundle.pem
          credentialProviders:
          - uriAuthority: k8s.io
            target:
              host: k8s-credential-provider.ate-system.svc:50051
              policies:
                backendTLS:
                  cert: /run/podidentity.podcert.ate.dev/credential-bundle.pem
                  key: /run/podidentity.podcert.ate.dev/credential-bundle.pem
                  root: /run/servicedns.podcert.ate.dev/trust-bundle.pem
        requestHeaderModifier:           # added: drop the SDK's placeholder signature
          remove: [authorization, x-amz-date, x-amz-security-token]
      backends:
      - dynamic: {}                      # copied: connect to the host the actor dialed
        policies:
          backendTLS:                    # copied: verify S3's certificate
            root: /etc/ssl/certs/ca-certificates.crt
          backendAuth:                   # added: the patch's webIdentity
            aws:
              region: us-west-2
              serviceName: s3
              webIdentity:
                roleArn: arn:aws:iam::606469916935:role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev
                token:
                  substrate:
                    audiences: [sts.amazonaws.com]
    # - the catch-all route, as shipped: the same policies and backend, no hostnames, no backendAuth
  # - the HTTP and TLS listeners, as shipped
```

- **`substrateEgress`** is what the catch-all route already runs for every actor connection: it identifies the actor, checks its egress policy, and applies its effects. Keeping it means the signing route can't be used to reach S3 by an actor whose egress policy doesn't allow it.
- **`requestHeaderModifier`** removes the SDK's signature headers before the gateway signs.
- **`backendAuth.aws.webIdentity`** is new in the patch. It names the role and where the JWT comes from; there are no keys in the configuration. `token.substrate` mints the actor's JWT with audience `sts.amazonaws.com`. `webIdentity` itself isn't specific to Substrate: `token.request` exchanges the caller's own JWT instead ([Other token sources](#other-token-sources)). `roleArn` is the IAM role to assume, not the actor's identity. `AssumeRoleWithWebIdentity` requires the caller to name a role, and AWS's OIDC federation has no mapping from a JWT to a role: the role's trust policy only decides whether this JWT may assume it. The broker names the same role in its `ROLE_ARN` variable. One role serves every actor, because each session carries its actor's `sub`, and through `${sub}` the role's policy gives each session its own prefix. Without `sessionName`, the gateway names each session `<atespace>.<name>`. With it, a fixed name or a CEL expression over the actor JWT's claims names it (see [the next section](#how-the-gateway-names-each-actors-session)). A different role per actor would need a mapping on the Substrate side, which is the per-actor policy in phase 3 of [the plan](gateway-federation-plan.md).

### The `backendAuth.aws` fields for web identity

| Field | Required | What it does |
|---|---|---|
| `region` | yes, here | SigV4 signing region, and the region of the STS endpoint. Without it, AgentGateway looks for the gateway's own AWS configuration, which the egress gateway doesn't have. |
| `serviceName` | yes, here | SigV4 signing service. Without it, AgentGateway signs a `dynamic` backend's requests for `bedrock`. |
| `webIdentity.roleArn` | yes | The IAM role to assume. Its trust policy names the IAM OIDC provider for the token's issuer. |
| `webIdentity.token` | yes | Where the JWT comes from: `substrate: {audiences}`, minted for the actor, with `audiences` defaulting to `[sts.amazonaws.com]`, or `request: {source}`, a JWT the caller sent, read from the `Authorization` bearer header by default ([Other token sources](#other-token-sources)). |
| `webIdentity.sessionName` | no | `RoleSessionName`: a fixed string, or `{expression: ...}` in CEL, where `jwt` holds the exchanged token's claims. Defaults to `<atespace>.<name>` for `substrate` and the token's `sub` for `request` ([naming](#how-the-gateway-names-each-actors-session)). |
| `webIdentity.duration` | no | How long STS issues the credentials for, as a duration like other AgentGateway lifetimes: whole seconds from `15m` to `12h`, and at most the role's `MaxSessionDuration` (one hour for this POC's role). Defaults to one hour ([lifetimes](#how-the-gateway-holds-each-actors-credentials)). |

A route with every option set looks like this. `scripts/72-gateway-config.sh` writes it with `SESSION_NAME_EXPR` and `DURATION`:

```yaml
backendAuth:
  aws:
    region: us-west-2
    serviceName: s3
    webIdentity:
      roleArn: arn:aws:iam::606469916935:role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev
      token:
        substrate:
          audiences: [sts.amazonaws.com]
      sessionName:
        expression: 'jwt["actor.ate.dev"].actorName + "@" + jwt["actor.ate.dev"].actorUID'
      duration: 15m
```

```bash
SESSION_NAME_EXPR='jwt["actor.ate.dev"].actorName + "@" + jwt["actor.ate.dev"].actorUID' DURATION=15m \
  scripts/72-gateway-config.sh web-identity
```

### When the exchange fails

Each token source fails the way the closest existing AgentGateway feature does. `token.request` follows `oauthTokenExchange`: a problem with the caller's token is the caller's error. `token.substrate` follows Substrate's own token exchange in `substrateEgress`, and errors from minting the actor's JWT pass through unchanged.

| What happened | `token.request` | `token.substrate` |
|---|---|---|
| No token at `source`, or not a JWT, or no `sub` | 400 | n/a |
| The token's `exp` has passed (checked before calling STS) | 401 | n/a |
| STS rejects the token: `InvalidIdentityToken`, `IDPRejectedClaim`, `AccessDenied` | 400 | 403, `SubstrateEgressDenied` |
| STS says the token expired: `ExpiredTokenException` | 401 | 403, `SubstrateEgressDenied` |
| STS throttles, can't reach the IdP, or doesn't answer in 5 seconds | 502 | 503, `SubstrateEgressUnavailable` |
| Any other STS error, such as a disabled region | 500 | 500, `SubstrateEgressMisconfigured` |
| `token.substrate` on a route without `substrateEgress` | n/a | 500 |

The response body is AgentGateway's generic message for the error, not STS's. A 403 from `token.substrate` says `actor egress policy denied`, as Substrate's own token exchange does. The STS error code and message go to the gateway's request log, except for a `token.request` token STS rejects, which is logged at debug level like `oauthTokenExchange`'s rejections. Every row has a unit test. Live, the gateway walkthrough covers the success path, and the `token.substrate` 403 ran on the cluster ([What we proved](#what-we-proved)).

To read the route back from the cluster, see [gateway walkthrough 2.4](walkthrough-gateway.md#24-the-signing-route-a-role-no-keys). The script saves the whole file in `.state/egress-config.web-identity.yaml`.

The script validates the file with the image the gateway runs before applying it, and `kubectl ate install` would put the shipped configuration back. So would `scripts/72-gateway-config.sh off`. A supported way to configure this is phase 3 of [the plan](gateway-federation-plan.md).

## How the gateway names each actor's session

> [!IMPORTANT]
> AWS doesn't derive the session name. The patched gateway chooses it and passes it to STS as `RoleSessionName`. By default it's `<atespace>.<name>` of the actor on the connection. The route's `webIdentity.sessionName` can set it instead, as a fixed name or a CEL expression over the actor JWT's claims. AWS checks only its format. What AWS verifies is the JWT's `sub`, and that's what the POC's policies use.

![Where the two names of an actor's role session come from: the gateway's code chooses the session name, and AWS takes sub from the signed JWT](diagrams/session-name.png)

Every `AssumeRoleWithWebIdentity` call carries a `RoleSessionName`. It's a required parameter, so STS never makes one up. The name ends up in three places:

- **The session's ARN**, `arn:aws:sts::606469916935:assumed-role/<role>/<session name>`. Every error and every CloudTrail entry for a call made with the session shows it.
- **`aws:userid`**, which is `<role ID>:<session name>` for a role session.
- **Resource policies**, which can name an assumed-role ARN as the principal.

So in IAM, the session name is the usual way to tell apart the people or workloads that share a role. For that to be safe, the caller that names the session has to be trusted to name it honestly.

**What configures it.** The route's `webIdentity.sessionName`, which the patch's second commit adds. It works the same way as stock AgentGateway's `assumeRole.sessionName`, which names `AssumeRole` sessions made with the gateway's own credentials. The value is either a fixed string or `{expression: ...}`, a CEL expression evaluated for each request. In a `webIdentity` expression, `jwt` holds the claims of the token the gateway exchanges at STS, here the actor JWT:

```yaml
webIdentity:
  roleArn: arn:aws:iam::606469916935:role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev
  token:
    substrate:
      audiences: [sts.amazonaws.com]
  sessionName:
    expression: 'jwt["actor.ate.dev"].actorName + "@" + jwt["actor.ate.dev"].actorUID'
```

`scripts/72-gateway-config.sh web-identity` writes it from `SESSION_NAME` (a fixed name) or `SESSION_NAME_EXPR` (an expression):

```bash
SESSION_NAME_EXPR='jwt["actor.ate.dev"].actorName + "@" + jwt["actor.ate.dev"].actorUID' scripts/72-gateway-config.sh web-identity
```

The actor JWT carries `sub` and an `actor.ate.dev` claim with the fields `atespace`, `actorName`, `actorUID`, and `node`. So these all work for `s3-signed-1` (the unit test in the patch checks each one):

| `sessionName` | Session name | Notes |
|---|---|---|
| not set | `aws-fed.s3-signed-1` | the default, `<atespace>.<name>` |
| `gateway` | `gateway` | every actor's session gets the same name; `${sub}` still keeps them apart |
| `{expression: 'jwt.sub.replace("actor/", "").replace("/", ".")'}` | `aws-fed.s3-signed-1` | the default, built from `sub` |
| `{expression: 'jwt["actor.ate.dev"].actorName + "@" + jwt["actor.ate.dev"].actorUID'}` | `s3-signed-1@1234` | with the UID, so a recreated actor gets a different name |
| `{expression: 'jwt.sub.regexReplaceAll("[^\\w+=,.@-]", ".")'}` | `actor.aws-fed.s3-signed-1` | replaces every character AWS doesn't allow |
| `{expression: 'jwt.sub'}` | none: the request fails | `actor/aws-fed/s3-signed-1` contains `/` |

A name AWS wouldn't accept is an error, not something the gateway quietly changes: an expression that produces one fails the request with the reason, before any call to STS. This matches `assumeRole.sessionName`. An expression can make any name acceptable itself with `replace` or `regexReplaceAll`. A fixed name isn't checked until STS rejects it, as with `assumeRole`. Only the default is changed into an acceptable name automatically. The token source picks the default (`token.substrate` uses `<atespace>.<name>`, `token.request` uses the token's `sub`), and this function makes it acceptable:

```rust
/// `name` as AWS allows a session name: at most 64 characters from
/// `[\w+=,.@-]`, with any other character replaced by `.`.
fn session_name_from(name: &str) -> String {
	name
		.chars()
		.map(|c| if c.is_ascii_alphanumeric() || "_+=,.@-".contains(c) { c } else { '.' })
		.take(64)
		.collect()
}
```

The default's separator is `.` because a session name can't contain `/`, so it can't be the `sub` itself. The gateway reads the claims without verifying the JWT: it just got the JWT from ate-api-server, and STS verifies it. The gateway mints the JWT before naming the session. The minter caches it, so the STS call exchanges the same JWT.

**Run on the cluster** (2026-12-10, image `awsfed-74acc2a214`, `token.substrate`, after the gateway walkthrough's step 3). With the expression above, `s3-signed-2` wrote under its own prefix as before, and its read of `s3-signed-1`'s object was denied. The denial names the session the expression built from the JWT, with the actor's UID:

```
{"put":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-signed-2/named.txt","bytes":13}
User: arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/s3-signed-2@b1828930-2521-4a0c-860b-5e8de831e4b1 is not authorized to perform: s3:GetObject on resource: "arn:aws:s3:::substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-signed-1/notes.txt" because no identity-based policy allows the s3:GetObject action
```

Access didn't change with the name, because the policy reads `${sub}`. With `SESSION_NAME_EXPR='jwt.sub'`, the actor's put got a 500, and the gateway logged why, without calling STS:

```
error="backend authentication failed: session name (expression \"jwt.sub\"): session name \"actor/aws-fed/s3-signed-2\" contains characters STS does not accept"
```

Without `sessionName`, the same read was denied for session `aws-fed.s3-signed-2`, as in gateway walkthrough 3.5.

Configuring the name doesn't make AWS check it. Whatever the expression produces is still the gateway's word (see below).

Broker federation works the same way, in the broker's code (`broker/app.py`): it drops `actor/` from the JWT's `sub` and turns `/` into `.`, so both approaches produce the same names.

**What the gateway sends, and what AWS records.** This is the CloudTrail event for `s3-signed-1` from gateway walkthrough 5.2, without the credentials:

```json
"userIdentity": {
  "type": "WebIdentityUser",
  "userName": "actor/aws-fed/s3-signed-1",
  "identityProvider": "arn:aws:iam::606469916935:oidc-provider/d3l6degu2gkqs3.cloudfront.net"
},
"requestParameters": {
  "roleArn": "arn:aws:iam::606469916935:role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev",
  "roleSessionName": "aws-fed.s3-signed-1"
},
"responseElements": {
  "subjectFromWebIdentityToken": "actor/aws-fed/s3-signed-1",
  "assumedRoleUser": {
    "assumedRoleId": "AROAY2NDMRED6I3Z57I26:aws-fed.s3-signed-1",
    "arn": "arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-signed-1"
  },
  "provider": "arn:aws:iam::606469916935:oidc-provider/d3l6degu2gkqs3.cloudfront.net",
  "audience": "sts.amazonaws.com"
}
```

| Value | Example | Comes from | What AWS checks |
|---|---|---|---|
| `sub` (`userName`, `subjectFromWebIdentityToken`) | `actor/aws-fed/s3-signed-1` | the JWT, signed with Substrate's issuer key | the signature against the issuer's keys, and the trust policy's `actor/aws-fed/*` |
| `roleArn` | `…role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev` | the route's `webIdentity.roleArn` | the trust policy lets this JWT assume it |
| `roleSessionName` | `aws-fed.s3-signed-1` | the gateway's code | 2 to 64 characters from `[\w+=,.@-]` |
| `assumedRoleUser.arn`, `assumedRoleId` | `…/aws-fed.s3-signed-1`, `AROAY2NDMRED6I3Z57I26:aws-fed.s3-signed-1` | the role, plus the session name above | nothing more |

**Who vouches for the name.** The gateway does. According to AWS's documentation for [`sts:RoleSessionName`](https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_policies_iam-condition-keys.html#ck_rolesessionname), an identity provider can put the name in the JWT, in an `https://aws.amazon.com/role_session_name` claim. When the claim is there, it names the session, and a `RoleSessionName` in the request must match it exactly. Substrate's actor JWT has no such claim. Its claims are `iss`, `sub`, `aud`, `exp`, `nbf`, `iat`, `jti` and `actor.ate.dev` (`internal/actoridjwt`), and `MintActorJwt` takes only the actor and its audiences. So AWS records whatever name the gateway chose. If the gateway sent `RoleSessionName=banana` with `s3-signed-1`'s JWT, STS would still issue the session, with `sub=actor/aws-fed/s3-signed-1`. The POC's actor role would grant it the same access, because its policies read `${…:sub}` and never the name.

**What this means for policies.**

- **Key access on `sub`, as this POC does.** It comes from the JWT, so the issuer's signature vouches for it, and the caller can't change it. The role's policy uses `${d3l6degu2gkqs3.cloudfront.net:sub}` ([Per-actor isolation](aws-concepts.md#per-actor-isolation-with-sub)).
- **A policy keyed on the session name trusts the caller.** That would be a bucket policy that matches `aws:userid` against `AROAY2NDMRED6I3Z57I26:aws-fed.reporter-*`, or one that names `arn:aws:sts::…:assumed-role/…/aws-fed.s3-signed-1` as a principal. Either one trusts the egress gateway, or the broker in broker federation, to name sessions honestly. The gateway is already trusted to mint actor JWTs, so this adds no new party. But nothing on the AWS side checks the name against the JWT, and a bug in the naming code would grant one actor another actor's access.
- **To make AWS check the name**, Substrate's JWT would need the `https://aws.amazon.com/role_session_name` claim, set to `<atespace>.<name>` when the JWT is minted. Then the name would be as trustworthy as `sub`. A trust policy can also constrain `sts:RoleSessionName`, for example to `aws-fed.*`, but it can't require the name to equal `sub`, because `sub` contains `/`. Neither is tested here.

## How the gateway holds each actor's credentials

> [!IMPORTANT]
> The egress gateway keeps every active actor's AWS credentials in its own memory, and nowhere else. They're never written to disk or a Kubernetes Secret, and the actor never sees them. Anyone who can read the gateway's memory gets the credentials of every actor that recently called AWS, usable until they expire. The gateway can already mint any actor's JWT, so this doesn't add a party to trust, but `duration` limits how long a stolen copy works.

What STS returns are temporary credentials: an access key ID, a secret key, and a session token. On each S3 request, the gateway uses the secret to compute the SigV4 signature, sets `Authorization`, `X-Amz-Date`, and `X-Amz-Security-Token`, and forwards the request.

**Where they're kept.** In a bounded in-memory cache, one per route's `backendAuth` in each gateway replica. Replicas don't share entries, and a restart or configuration reload empties the cache. The AWS SDK's `Credentials` type keeps the secret and the session token in strings that are zeroed when freed, and leaves both out of its debug output. The signing library redacts `x-amz-security-token` in its trace logs. Each request signs with one `Credentials` value, so its key, secret, and token always come from the same set, even while a refresh replaces the cache entry.

**What an entry is keyed by.** The role, the STS region, the session name, and who the token identifies. For `token.substrate` that's `actor/<atespace>/<name>#<uid>`: Substrate mints the same claims for an actor every time, so one exchange covers every JWT minted for the actor while the credentials last, and a recreated actor with the same name gets its own entry. For `token.request` it's the token's SHA-256, because two tokens with the same `sub` can carry claims that change the session, such as session tags.

**How long they last.**

| What | Lifetime | Set by |
|---|---|---|
| Credentials from STS | one hour, or `webIdentity.duration` (`15m` to the role's maximum) | STS default; the route |
| Cache entry | until 60 seconds before the credentials expire | `ASSUMED_CREDENTIAL_REFRESH_BUFFER` |
| Refresh | the first request in the 5 minutes before the entry expires exchanges again; the other requests keep using the cached credentials | `WEB_IDENTITY_REFRESH_WINDOW` (the patch's fourth commit; `assumeRole` keeps 5 seconds) |
| Failed refresh | the cached credentials keep working until the entry expires; then the next request exchanges, and fails if STS still does | `ExpiringCache` |
| Actor JWT for the exchange | 15 minutes, cached for 10 | `WEB_IDENTITY_JWT_SECONDS`, the minter's cache |

So an active actor costs one `AssumeRoleWithWebIdentity` per credential lifetime per replica, and concurrent requests share it. An idle actor's entry expires and costs nothing. Gateway walkthrough 5.2 shows one exchange per actor for the whole step.

**At scale.** An entry is about 1 to 2 KB, mostly the session token, so memory isn't the limit. The cache holds 8,192 entries per route per replica (`ASSUME_ROLE_CACHE_CAPACITY`), and the actor JWT cache, shared with `replaceHeaders`, also holds 8,192. With more actors calling AWS within a credential lifetime through one replica, entries get evicted, and an evicted actor's next request waits for a mint and an exchange. STS throttles requests per account and region, so the steady load, active actors × replicas ÷ credential lifetime, and the burst after a restart, when every active actor exchanges again, are what to size for. The POC ran three actors; none of this has been measured.

**Compared with OpenShell.** OpenShell (v0.1.9, from its source, as traced in `~/dev/code/discobox/projects/openshell/architecture/OPENSHELL-AWS-FEDERATION.md`) has no per-sandbox federation. Its gateway calls `AssumeRole` with its own identity or stored keys, once per provider, so every sandbox attached to a provider shares one role session and one session name.

| | OpenShell | This POC's gateway |
|---|---|---|
| STS call | `AssumeRole`, the gateway's identity or stored keys | `AssumeRoleWithWebIdentity`, each actor's JWT |
| Credentials per | provider, shared by its sandboxes | actor |
| STS calls grow with | providers | active actors × replicas |
| Stored | encrypted in the gateway's credential store, and in each supervisor's memory | only in the egress gateway's memory |
| Who signs | the sandbox's supervisor; a shared pool member holds up to 256 sandboxes' keys | the egress gateway, for every active actor |
| Lifetime | the profile's `max_lifetime_seconds`, 3600 upstream | `duration`, one hour by default |
| Refresh | 5 minutes before expiry, ahead of use | by a request in the 5 minutes before the entry expires |

**Run on the cluster** (2026-12-10, image `awsfed-8e03973717`, after the gateway walkthrough's step 3). `DURATION_SECONDS=900 scripts/72-gateway-config.sh web-identity` set the lifetime (the field was `durationSeconds` then; it's now `duration: 15m`, set with `DURATION=15m`), and `s3-signed-1` listed its prefix every 30 seconds for 16 minutes. All 32 requests succeeded. CloudTrail:

```
2026-12-10T23:15:02Z  durationSeconds=unset  expires=2026-12-11T00:15:02Z   the walkthrough, the default
2026-12-10T23:16:46Z  durationSeconds=900    expires=2026-12-10T23:31:46Z
2026-12-10T23:29:32Z  durationSeconds=900    expires=2026-12-10T23:44:32Z   the refresh
```

The refresh came 766 seconds after the first exchange, 2 minutes 14 seconds before those credentials expired. With a 900-second lifetime the entry lives 840 seconds and the refresh window is a tenth of that, 84 seconds; with the default hour it's the full 5 minutes. `DURATION_SECONDS=899` was refused when the script validated the configuration, before anything changed, but the error doesn't say why: `data did not match any variant of untagged enum BackendAuthCompat`. Stock AgentGateway's `externalId` check fails the same way, because AWS backend auth is an untagged enum.

The patch's fourth commit took two things from OpenShell: a configurable lifetime, and refreshing minutes ahead instead of seconds. OpenShell also fails a request if the credentials change between the lookup and the write. That can't happen here, because each request signs with the one `Credentials` value it looked up.

## Other token sources

Only the JWT's source is specific to Substrate. Everything after that is the same for any JWT an IAM OIDC provider trusts: the `AssumeRoleWithWebIdentity` call, the session name, the credential cache, and SigV4 signing. So the patch's `webIdentity` takes the JWT from one of two sources:

| `token` | The JWT | Needs on the route | Default session name | Credentials cached per |
|---|---|---|---|---|
| `substrate: {audiences}` | minted for the actor on the connection | `substrateEgress` | `<atespace>.<name>` | actor (atespace, name, UID) |
| `request: {source}` | read from the request, at `source` | nothing; `jwtAuth` optional | the token's `sub` | token |

`source` is an `AuthorizationLocation`, the type AgentGateway already uses to say where a credential is: a `header` with an optional `prefix`, a `queryParameter`, a `cookie`, or a CEL `expression`. It defaults to the `Authorization` header with a `Bearer ` prefix. That's how `oauthTokenExchange` reads its `subjectToken`, and `webIdentity` behaves the same way: STS validates the token, so the gateway only decodes it to read `sub` and check `exp`.

With `token.request`, a gateway that isn't running Substrate can give each caller its own AWS session. A user's or an agent's token from an IdP becomes credentials for that subject, and nobody shares one set of keys:

```yaml
policies:
  jwtAuth:
    mode: strict
    issuer: https://idp.example.com
    audiences: [sts.amazonaws.com]
    jwks:
      url: https://idp.example.com/.well-known/jwks.json
    preserveToken: true           # keep the token in Authorization for webIdentity
backends:
- host: s3.us-west-2.amazonaws.com:443
  policies:
    backendAuth:
      aws:
        region: us-west-2
        serviceName: s3
        webIdentity:
          roleArn: arn:aws:iam::606469916935:role/user-role
          token:
            request: {}           # source defaults to the Authorization bearer header
          sessionName:
            expression: 'jwt.email'
```

A caller that sends its ID token somewhere else names that place instead, for example `request: {source: {header: {name: x-id-token}}}`.

- **`jwtAuth` is optional.** STS checks the token's signature, issuer, and audience against the IAM OIDC provider, so a forged token gets no credentials either way. `jwtAuth` in front rejects bad tokens before they cost an STS call, and limits the route to the issuers you expect. It removes the token from the request after validating it, so set `preserveToken: true`, or `webIdentity` finds no token and returns 400.
- **AWS must trust the IdP itself,** with an IAM OIDC provider for its issuer, and the role's trust policy must accept the token's `aud`.
- **A token can carry claims STS reads,** such as session tags, so the gateway exchanges each distinct token once and doesn't reuse credentials across tokens with the same `sub`. Actor JWTs from Substrate carry the same claims every time, so they're cached per actor instead.

`token.request` has unit tests in the patch but hasn't run against AWS. The gateway walkthrough runs `token.substrate`.

**Not supported: a token from another exchange.** An IdP token often has the application's audience, not one AWS trusts. A common fix is to exchange it first, with RFC 8693 at the IdP, for a token with the right audience. AgentGateway's `oauthTokenExchange` does that exchange, but a backend has one `backendAuth`, so it can't feed `webIdentity`. Two ways around it, before adding a third token source: add the application's audience to the IAM OIDC provider's client IDs, which needs no exchange, or put the exchange in front of the route.

## What AgentGateway needs: stock v1.8.1 and the patch

Gateway federation doesn't work on stock AgentGateway, v1.8.1 or `main`. It needs this POC's patch (`patches/`): five commits on their own branch, `aws-web-identity`, based on upstream `main` at `a0979709c0` (rebased on 2026-12-20 from `722c4f1bca`). The first (`0001-…`) makes changes 1 and 2 below. The second (`0002-…`) adds `sessionName` to change 1. The third (`0003-…`) renames change 1's `substrateWebIdentity` to `webIdentity` and adds the `token` source, so the same configuration works with a JWT that doesn't come from Substrate. The fourth (`0004-…`) adds the credential lifetime and refreshes credentials five minutes ahead ([How the gateway holds each actor's credentials](#how-the-gateway-holds-each-actors-credentials)). The fifth (`0005-…`) aligns `webIdentity` with the rest of AgentGateway: `token.request` reads the token from an `AuthorizationLocation` as `oauthTokenExchange` does, failed exchanges map to the statuses in [When the exchange fails](#when-the-exchange-fails), the lifetime becomes `duration: 15m` instead of `durationSeconds: 900`, and the config schema is regenerated. Nothing is committed to `main` or pushed. Substrate itself needs no code changes, only the gateway configuration that `scripts/72-gateway-config.sh` writes.

| What gateway federation needs | Stock v1.8.1 | With the patch |
|---|---|---|
| Remove the SDK's signature headers | yes: `requestHeaderModifier`, configuration only | the same |
| Sign S3 requests in the gateway | yes: `backendAuth: aws` | the same |
| Credentials for each actor, from its JWT | no: only the gateway's own credentials, shared by every actor (gateway step 6) | yes: change 1, `webIdentity` with `token.substrate` |
| Sign boto3's default uploads (`STREAMING-UNSIGNED-PAYLOAD-TRAILER`) | no: `SignatureDoesNotMatch` (6.5) | yes: change 2 |
| Bodies over 2 MiB, multipart uploads | no: refused by the 2 MiB buffer (6.7) | yes: streamed (3.6) |

The branch is checked out in a separate worktree, `~/rust/agentgateway-awsfed`, and `scripts/73-build-agentgateway.sh` builds it (gateway walkthrough 2.1). Upstream, change 1 would be a new feature and change 2 a fix to existing AWS signing; phase 4 of [the plan](gateway-federation-plan.md) proposes them, and [agentgateway-prs.md](agentgateway-prs.md) splits the patch into PRs.

**Change 1: `webIdentity`, per-actor credentials.** Stock `backendAuth: aws` signs with the gateway's own AWS credentials, from explicit keys or the default provider chain, optionally followed by `AssumeRole`. It has no `AssumeRoleWithWebIdentity`, and the signer can't tell which actor a request belongs to. The patch:

- has `substrateEgress` put a JWT minter for the request's actor on the request. It uses the same ate-api-server client and JWT cache `substrateEgress` already uses for `replaceHeaders` (only the egress gateway may mint actor JWTs).
- adds `webIdentity { roleArn, token, sessionName, duration }` to `backendAuth: aws`. With `token.substrate`, the signer mints the actor's JWT (15 minutes), calls `AssumeRoleWithWebIdentity`, and caches the credentials per actor and role, refreshing them in the 5 minutes before the cache entry expires. It names the session `<atespace>.<actor>`, as the broker does, unless `sessionName` sets a fixed name or a CEL expression over the JWT's claims ([how and why](#how-the-gateway-names-each-actors-session)). `token.request` exchanges a JWT from the request instead ([Other token sources](#other-token-sources)).

**Change 2: sign the payload hash the SDK declared.** Stock AgentGateway buffers the whole body, up to `maxBufferSize` (2 MiB by default), and signs its SHA-256. It leaves the client's `x-amz-content-sha256` header in place, though. boto3 1.44's default upload declares `STREAMING-UNSIGNED-PAYLOAD-TRAILER` there, which doesn't match a signature over the body's hash. Uploads over 2 MiB would be refused outright. ([The table above](#the-request-before-and-after-the-gateway) shows what boto3 declares for each kind of request.) The patch reads `x-amz-content-sha256` and signs that value as is: a SHA-256 digest, `UNSIGNED-PAYLOAD`, or `STREAMING-UNSIGNED-PAYLOAD-TRAILER`. The body then streams through without buffering. Chunk-signed uploads (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD` and similar) chain a signature per chunk from the client's key, so the gateway refuses them. OpenShell's supervisor handles the payload the same way.

Gateway walkthrough step 6 shows what stock AgentGateway does without change 2: boto3's default put fails with `SignatureDoesNotMatch`, and a 5 MiB put is refused by the buffer (see below).

The patch has unit tests for the session name, both token sources, the error mapping, the declared hash, and parsing the new configuration. AgentGateway's existing AWS, Substrate, and auth tests pass with it.

## What we proved

The gateway walkthrough (steps 2 to 5; step 9 of the single walkthrough before 2026-12-12), run on 2026-12-07 on kind with Substrate v1.0.1 and the patched AgentGateway in `atenet-egress` and `atenet-router`:

| Test | Result | Step |
|---|---|---|
| The actor has only the placeholder key | `{"method":"env","accessKeyId":"AKIAPLACEHOLDER00000"}` | 3.3 |
| Put, list, and get on its own prefix, default boto3 settings | all succeed | 3.4 |
| `s3-signed-2` reads `s3-signed-1`'s prefix | `AccessDenied`, naming session `aws-fed.s3-signed-2` | 3.5 |
| 5 MiB put, 2 × 5 MiB multipart upload | both succeed (over the stock 2 MiB buffer) | 3.6 |
| Payload signing on, `when_required` checksums | both succeed | 3.6 |
| Presigned URL | fails, `Only one auth mechanism allowed` | 4.1 |
| Actor without an egress policy | refused at DNS | 4.2 |
| Signed actor calls STS | can't connect: no STS rule | 4.2 |
| Suspend, then a request resumes the actor | works; nothing to carry over | 4.3 |
| Gateway log | every S3 request with its status and actor | 5.1 |
| A broker federation actor on the same gateway | keeps working (`/whoami` `aws-fed.s3-agent-1`) | |

CloudTrail (5.2, captured 2026-12-09 on a rerun) shows one `AssumeRoleWithWebIdentity` per signed actor, `user=actor/aws-fed/s3-signed-1` with `session=aws-fed.s3-signed-1` and the same for `s3-signed-2`, from the cluster's egress address instead of the Lambda's. One exchange covered all of each actor's requests in the step, because the gateway caches the credentials.

It passed again on 2026-12-10 with image `awsfed-74acc2a214`, which configures the route as `webIdentity` with `token.substrate`. CloudTrail again showed one exchange per actor, `session=aws-fed.s3-signed-1` at 22:20:57Z and `session=aws-fed.s3-signed-2` at 22:21:08Z. It passed once more with `awsfed-8e03973717`, which adds `durationSeconds` and the earlier refresh. On 2026-12-12 it passed with `awsfed-a7c059869f` (patch 0005), with only 2.1, the build, skipped. On the same image:

- `DURATION=15m` wrote `duration: 15m`, and requests succeeded. `DURATION=899s` was refused at validation, again with the generic `untagged enum BackendAuthCompat` error.
- With the route's `roleArn` changed to a role that doesn't exist, STS refused the exchange with `AccessDenied`. `s3-signed-1`'s list got a 403, and the gateway's request log showed `route=default/aws-s3-signing http.status=403 ate.actor.name=s3-signed-1 error="STS denied the actor: …"`.

On 2026-12-21 it passed on `awsfed-4f8a711afb`, the patch rebased onto upstream `main` at `a0979709c0`, with the same results in steps 2 to 6. CloudTrail showed one exchange per actor, `session=aws-fed.s3-signed-1` at 18:26:15Z and `session=aws-fed.s3-signed-2` at 18:26:26Z.

## What doesn't work, and what's untested

- **Presigned URLs.** A presigned URL is for handing to someone who has no credentials, so the secret has to be in the client. S3 browser POST policies have the same problem.
- **Chunk-signed uploads.** The gateway refuses them. boto3 doesn't use them over HTTPS by default.
- **The configuration is hand-edited.** A reinstall removes the route. Phase 3 of the plan is about a supported surface.
- **Untested: an actor outside the trust policy** (broker walkthrough 5.4). A role the actor can't assume, which STS refuses with the same `AccessDenied`, reached the actor as a 403 ([What we proved](#what-we-proved)), so an actor outside the trust policy should too.
- **Implementation notes for an upstream PR:** the AWS SDK in the gateway probes IMDS for a region the first time it loads its configuration (harmless, the region is set). `substrateEgress` clones its ate-api-server client into every request for the minter, which upstream would want lighter.
- **The gateway decides which actor's credentials sign each request.** That's the same trust Substrate already places in it to mint actor JWTs. In exchange, the actor holds nothing worth copying, its snapshots hold no AWS credentials, and the gateway logs every S3 request with the actor that made it (gateway walkthrough 5.1).

## Broker federation and gateway federation

| | Broker federation | Gateway federation |
|---|---|---|
| Who calls `AssumeRoleWithWebIdentity` | the broker (Lambda) | the egress gateway |
| Who signs S3 requests | the actor's SDK | the egress gateway |
| What the actor holds | AWS credentials, up to an hour | placeholder keys |
| A copied key works elsewhere | yes, unless locked to the egress address (broker step 7) | nothing to copy |
| Snapshots hold credentials | yes | no |
| Egress rule for S3 | `tlsPassthrough` | `https` (the gateway terminates TLS) |
| The gateway sees S3 requests | no | yes, with the actor |
| Presigned URLs | work | don't |
| AWS trust and per-actor prefixes | actor JWT, `sub`, `${sub}` | the same |
| STS sees exchanges from | the Lambda | the cluster's egress address |
| Extra components | the broker Lambda | none |
| Versions | Substrate v1.0.1, stock AgentGateway | Substrate v1.0.1, patched AgentGateway |

Both run side by side on the same gateway: each actor's egress policy picks one, through `tlsPassthrough` or `https` for S3.

## The shared-session experiment (gateway step 6)

Gateway walkthrough step 6 isn't a third approach. It's an optional experiment, run after steps 2 and 3, that answers one question: can released AgentGateway sign S3 requests from an actor that holds only placeholders? It gives stock AgentGateway v1.8.1 one hour of credentials for one test role (`scripts/71-shared-session-role.sh`, then `scripts/72-gateway-config.sh shared-session`). Every actor's requests are then signed with that one session, so AWS can't tell the actors apart. Its last command puts gateway federation back.

Results on stock v1.8.1 (2026-12-09):

| Request | Result |
|---|---|
| `PutObject`, SDK defaults (`STREAMING-UNSIGNED-PAYLOAD-TRAILER`) | `SignatureDoesNotMatch` |
| `ListObjectsV2` (empty body's hash) | works |
| `PutObject` declaring the body's hash (`payloadSigning` and `checksum: when_required`) | works |
| 5 MiB `PutObject` | 500 from the gateway: `request body exceeds buffer limit of 2097152 bytes` |

Stock AgentGateway signs only when the declared hash happens to be the body's hash and the body fits its buffer. That's the evidence for change 2.

## What's next

See [gateway-federation-plan.md](gateway-federation-plan.md):

- **Phase 3: a supported configuration surface.** It follows enterprise-kagent#974: a broad AWS signing policy over xDS for the S3 hosts, or a per-actor policy in the EgressPolicy.
- **Phase 4: hardening.** Deny STS calls in the role policy, map the trust-policy failure, and write the comparison up.
- **Upstream.** Propose the two AgentGateway changes as a PR on `main`.
- **Sizing for many actors.** Make the credential and JWT cache sizes configurable, add metrics for cache hits, evictions, and STS calls, and measure STS load with thousands of actors ([why](#how-the-gateway-holds-each-actors-credentials)).
- **A session name AWS checks.** Have Substrate put an `https://aws.amazon.com/role_session_name` claim in the actor JWT, so the name is vouched for like `sub` ([why](#how-the-gateway-names-each-actors-session)). It's a Substrate change, so it isn't in the plan yet.

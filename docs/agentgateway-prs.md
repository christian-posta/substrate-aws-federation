# Upstreaming the AgentGateway patch

These are working notes for splitting the patch (`patches/`, branch `aws-web-identity` in `~/rust/agentgateway-awsfed`) into upstream AgentGateway PRs. They record what each PR changes, why, what it depends on, and what evidence we have. They are not PR text. AgentGateway's [Code of Conduct](https://github.com/agentgateway/agentgateway/blob/main/CODE_OF_CONDUCT.md#generative-ai-policy) and PR template require the description, docs, and code comments to be written by a human, and AI assistance to be disclosed. The comments in the patch, and the schema descriptions generated from them, need rewriting before any PR.

The patch is five commits on upstream `main` at `a0979709c0` (rebased 2026-12-20). [Upstream status](#upstream-status) tracks what upstream has added since. Its history follows how the POC grew (Substrate first, generalized later), so the PRs cut the same code differently.

![The proposed AgentGateway PRs. PR 1, sign the declared payload hash, is a general fix and needs nothing. PR 2, webIdentity with token.request, is a general feature and needs nothing. PR 2b, xDS and the controller, requires PR 2. PR 3, token.substrate, is Substrate-specific and requires PR 2. PR 2 and PR 3 don't require PR 1, but S3 uploads fail without it.](diagrams/agentgateway-prs.png)

| PR | Kind | Requires | Helps |
|---|---|---|---|
| 1. Sign the client's declared payload hash | general fix to existing `backendAuth.aws` | nothing | every `backendAuth.aws` route in front of S3, including PR 2 and PR 3 |
| 2. `webIdentity` with `token.request` | general feature | nothing | anyone exchanging an OIDC JWT for AWS credentials at the gateway |
| 2b. `webIdentity` in xDS and the controller | general feature | PR 2 | Kubernetes users configuring AgentGateway through its CRDs |
| 3. `token.substrate` | Substrate-specific | PR 2 | Substrate actors, through the egress gateway |

Two pieces are general enhancements folded into PR 2 because it's their only user: the `ExpiringCache` refresh window, and `sign_request` returning `ProxyError`. Either could be a separate PR if reviewers prefer.

## PR 1: sign the client's declared payload hash

**Kind:** a fix to existing behavior. It doesn't add configuration, and it has nothing to do with Substrate or web identity.

**Status:** issue filed 2026-12-26, [agentgateway#5128](https://github.com/agentgateway/agentgateway/issues/5128). Branch pushed as [`christian-posta:aws-s3-declared-payload-hash`](https://github.com/christian-posta/agentgateway/tree/aws-s3-declared-payload-hash) (`b130bbaff6`, on upstream `main` at `86fef7a403`). PR opened 2026-12-26, [agentgateway#5129](https://github.com/agentgateway/agentgateway/pull/5129), awaiting review. Its `controller-conformance` check failed in CI setup (curl exit 22 while installing the Rust toolchain), before building anything. A maintainer can re-run it.

### The scenario it assumes

`backendAuth.aws` signs requests on a client's behalf. There are two kinds of client, and PR 1 is about the second:

- **The gateway builds the request itself,** as for Bedrock in the LLM section, where the client speaks an OpenAI-style API and AgentGateway translates it. Nothing in the request declares a payload hash, so PR 1 changes nothing here.
- **An AWS SDK sends the request, and the gateway re-signs it.** An SDK signs by default, and needs credentials to do it. So a client behind a re-signing gateway is given placeholder credentials, either explicitly or pointed at the gateway with `endpoint_url`. In Substrate's case, the actor has placeholder keys and the egress gateway intercepts its connection to the real S3 host. The route removes the client's signature (`Authorization`, `X-Amz-Date`, `X-Amz-Security-Token`) with a `requestHeaderModifier`, and the gateway signs again with real credentials.

In the second case, the client's signature is thrown away, but the headers that describe the body stay, and the gateway signs over them. For S3, the important one is `x-amz-content-sha256`, because S3 requires it on every SigV4 request and uses it to check the signature. Other services don't send it.

So the assumption is general, not specific to Substrate: any S3 client using an AWS SDK behind a re-signing `backendAuth.aws` route hits it. Substrate only changes how the request reaches the gateway, by interception instead of `endpoint_url`. The headers are the same. Our evidence is from Substrate tests and one local capture with explicit keys ([gateway-federation.md](gateway-federation.md#the-request-before-and-after-the-gateway)), which is why the PR needs a reproduction without Substrate.

Removing the client's signature headers is configuration today: the signer doesn't do it, so the POC's route has the `requestHeaderModifier`. We haven't tested what stock signing does when they're left in. PR 1 doesn't change this, but reviewers may ask whether the signer should remove them itself.

### SigV4 mechanics, and where S3 differs

The rule underneath is general SigV4. The signature is an HMAC over a canonical request: the method, path, query, signed headers, and on the last line a payload hash. The signer and the verifier must put the same value on that line, or the signatures differ. That holds for every AWS service.

What differs by service is who chooses that value:

| Service | Who sets the payload hash line | What a re-signing gateway must sign |
|---|---|---|
| Most services (Bedrock, Lambda, STS, DynamoDB, …) | the verifier hashes the body it received | the body's real hash, as stock AgentGateway does |
| S3 and its variants | the verifier takes the client's `x-amz-content-sha256`, which can be a hash, `UNSIGNED-PAYLOAD`, or a streaming value | the declared value |

The `aws-sigv4` crate says the same: its `PayloadChecksumKind::XAmzSha256` setting is "required for S3", and the default, which adds no header, "will work for services other than S3".

So stock AgentGateway mixes the two rules. It always hashes the body, the general rule, but it forwards and signs the client's S3-style declaration, and S3 follows the declaration. PR 1 has the gateway follow S3's rule when the client has already chosen it.

Two parts of the change are general mechanics, and one is S3's:

- **A correct declared hex hash is safe for any service.** Signing it gives the same canonical request as hashing the body, without buffering.
- **The buffer limit is a general consequence of signing a hash.** The signer needs the whole body before the request leaves. Only a service that lets the client opt out of hashing can have large bodies streamed through a re-signer, and that's S3. Other services stay buffered, or use their own streaming signatures, such as event streams, which PR 1 doesn't touch.
- **The literal values are S3's:** `UNSIGNED-PAYLOAD` and `STREAMING-UNSIGNED-PAYLOAD-TRAILER`. Another service hashes the body itself, so signing one of them breaks the request.

We're sure of S3. A few S3-style services, Glacier among them, are believed to read the header too, but we haven't confirmed the list.

### An example: an actor uploads `hello`

An actor calls `PutObject` with boto3 1.44's default settings and a 5-byte body, `hello`.

**What S3 reads.** The client says what the payload hash is in `x-amz-content-sha256`. When S3 checks the signature, it rebuilds the canonical request and puts the header's value on the last line. It doesn't hash the body for this. The header can be:

- the body's hex SHA-256, so the signature covers the body;
- `UNSIGNED-PAYLOAD`, so it doesn't, and TLS protects the body in transit;
- `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, for an `aws-chunked` body with a checksum in a trailer that S3 checks instead;
- `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` and its variants, where each chunk carries its own signature.

**What boto3 sends by default:**

```
PUT /actor/aws-fed/s3-signed-1/notes.txt
Host: <bucket>.s3.us-west-2.amazonaws.com
Content-Encoding: aws-chunked
X-Amz-Content-SHA256: STREAMING-UNSIGNED-PAYLOAD-TRAILER
X-Amz-Decoded-Content-Length: 5
X-Amz-Trailer: x-amz-checksum-crc32
Authorization: AWS4-HMAC-SHA256 Credential=AKIAPLACEHOLDER00000/...   (the route removes this)

5\r\nhello\r\n0\r\nx-amz-checksum-crc32:NhCmhg==\r\n\r\n
```

The client doesn't hash the body. It promises a CRC32 in the trailer, and S3 checks that.

**What stock AgentGateway does.** `sign_request` in `aws.rs`:

1. Buffers the whole body, up to the route's buffer limit (`maxBufferSize`, 2 MiB by default). Over that, it fails with `request body exceeds buffer limit of 2097152 bytes`.
2. Signs `SignableBody::Bytes(body)`, so the SigV4 library hashes the buffered bytes and puts that hash on the last line.
3. Signs every `x-amz-*` header as it is, including the client's `x-amz-content-sha256`.

So the two sides build different canonical requests:

| Line | The gateway signs | S3 rebuilds |
|---|---|---|
| `x-amz-content-sha256:` header line | `STREAMING-UNSIGNED-PAYLOAD-TRAILER` | `STREAMING-UNSIGNED-PAYLOAD-TRAILER` |
| last line, the payload hash | `7c85c14d…b2821d`, the SHA-256 of the framed body | `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, the header's value |

The signatures differ, and S3 returns `SignatureDoesNotMatch` (gateway walkthrough 6.5).

**The case that works (6.6).** With payload signing on and `checksum: when_required`, the client sends `X-Amz-Content-SHA256: 2cf24dba…938b9824`, the SHA-256 of `hello`. The gateway hashes the same bytes, gets the same value, and S3 accepts it. That takes non-default SDK settings, and the body must fit in the buffer.

**Large bodies (6.7).** A 5 MiB put fails with a 500 before signing, whatever the header says, because the body doesn't fit in the buffer. Every multipart part but the last is at least 5 MiB, so multipart uploads can't work either.

The AWS SDKs adopted these checksum defaults in 2025, so a current client hits the first failure unless it changes its settings. We captured only boto3.

### The change

Before signing, read `x-amz-content-sha256`:

| The client declared | The patched gateway |
|---|---|
| a hex SHA-256 | signs that hash |
| `UNSIGNED-PAYLOAD` or `STREAMING-UNSIGNED-PAYLOAD-TRAILER` | signs that value |
| `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` or another chunk-signed value | refuses the request |
| no header | buffers and hashes the body, as before |

It signs `SignableBody::Precomputed(declared)`, so the last line of its canonical request is the value S3 will use. It doesn't read the body, so the body streams through with no size limit. In the example, both sides now put `STREAMING-UNSIGNED-PAYLOAD-TRAILER` on the last line, and the signatures match. The 5 MiB put and the multipart upload in walkthrough 3.6 work the same way.

Chunk-signed uploads are refused because each chunk's signature chains from the seed signature, which the client made with its own key, here the placeholder. The gateway would have to re-sign every chunk as it streams. boto3 doesn't use this mode over HTTPS by default.

The change is `declared_payload_hash` and about 20 lines in `sign_request`, plus two unit tests. The POC patch applies it for every signing service. The PR branch (`aws-s3-declared-payload-hash` in `~/rust/agentgateway-prs`, off upstream `main` at `86fef7a403`) scopes it to `serviceName: s3`, so every other service signs exactly as before.

### Why it's safe

The gateway never vouched for the body's contents. Stock behavior hashes whatever bytes arrived, so it would sign a tampered body just as readily. With the change, the gateway signs the client's declaration, and S3 still checks the body against it:

- **A hex hash:** S3 hashes the body it receives and rejects a mismatch (`XAmzContentSHA256Mismatch`).
- **The trailer:** S3 checks the CRC32 in the trailer.
- **`UNSIGNED-PAYLOAD`:** the body's integrity relies on TLS, exactly as when the client signs this way itself.

A wrong value only breaks the client's own request. The client gains no authority it didn't have.

### Questions for review

- **How should it be scoped?** The PR branch honors the header only for `serviceName: s3`. Honoring a correct hex hash for every service would also be safe, since it's equivalent to hashing the body, but non-S3 SDKs don't send the header, so it gains nothing. Honoring the literal values for other services would break a client that sends one, because the service hashes the body itself. Scoping to S3 rules both out, and other services sign exactly as before. S3 variants (`s3-outposts`, `s3-object-lambda`) could be added if a reviewer wants them. When the gateway builds the request itself, as for Bedrock, or the client isn't an AWS SDK, there's no header, and the signer buffers and hashes as before.
- **Should it be opt-in?** It turns large uploads from a 500 into a working stream. That's arguably the expected behavior, and an option would mostly let users keep the broken mode.

### Evidence

- Unit tests: `declared_payload_hash_keeps_signable_values` and `declared_payload_hash_refuses_chunk_signed_uploads`.
- Live, patched (gateway walkthrough 3.6, last run 2026-12-21 on the rebased `awsfed-4f8a711afb`): a 5 MiB put, a multipart upload of two 5 MiB parts, and a put with payload signing on, all through the gateway. 3.4 lists every header the patched gateway sends.
- Live, stock v1.8.1 (gateway walkthrough step 6): the failures above.
- Unit tests on the PR branch: `declared_payload_hash_keeps_signable_values` (including other services ignoring the header), `declared_payload_hash_refuses_chunk_signed_uploads`, `sign_request_streams_s3_body_with_declared_hash`, and `sign_request_buffers_other_services`. The first three fail without the change. The lib tests (2902), clippy, and `make lint`'s fmt check pass.
- A reproduction without Substrate, run 2026-12-26 ([`repro/agentgateway-s3-payload-hash`](../repro/agentgateway-s3-payload-hash)): AgentGateway with explicit keys in front of S3, and the AWS CLI 2.42 with its defaults, which declares `STREAMING-UNSIGNED-PAYLOAD-TRAILER` with a CRC64NVME trailer. On stock v1.8.1, the 5-byte put got `SignatureDoesNotMatch`, the list worked, and the 5 MiB put got a 500 (`request body exceeds buffer limit of 2097152 bytes`). With the PR branch built locally, all three succeeded.

## PR 2: `webIdentity` with `token.request`

**Kind:** a general new feature. It has no Substrate code.

**Status:** issue filed 2026-12-26, [agentgateway#5130](https://github.com/agentgateway/agentgateway/issues/5130). Decided: keep the cache refresh window and `ProxyError` in this PR, test `token.request` live with a standalone test IdP, and add an `examples/` entry. Branch pushed as [`christian-posta:aws-backend-auth-web-identity`](https://github.com/christian-posta/agentgateway/tree/aws-backend-auth-web-identity) (`c85f556493`, on upstream `main` at `86fef7a403`, not stacked on PR 1). Checks and the live test pass. PR opened 2026-12-26, [agentgateway#5131](https://github.com/agentgateway/agentgateway/pull/5131), awaiting review. It and PR 1 both change `sign_request`, so whichever merges second needs a small rebase.

### Why

Today `backendAuth.aws` signs with the gateway's own AWS identity: explicit keys, the default provider chain, or either followed by `AssumeRole`. Every caller shares that identity. `AssumeRoleWithWebIdentity` lets AWS issue credentials for the caller instead, from a JWT that an IAM OIDC provider trusts:

- IAM policies can key on the token's claims (`${issuer:sub}` and others), so each caller reaches only its own resources.
- CloudTrail records each caller's session.
- The gateway needs no AWS credentials for this path, since the STS call is unsigned.

Any OIDC issuer AWS trusts works. That includes a Kubernetes service account issuer, an enterprise IdP's user tokens, or a workload identity system. It also matches how AgentGateway already treats tokens: `oauthTokenExchange` exchanges the caller's token at an authorization server, and this exchanges it at STS.

### An example: a chat user's token becomes their own Bedrock session

This example is illustrative. `token.request` has only unit tests, and we haven't run AgentGateway's Bedrock path with it.

Alice uses a chat app. Her IdP, `https://idp.example.com`, gives the app an ID token with these claims:

```json
{"iss": "https://idp.example.com", "sub": "user:alice@example.com", "aud": "sts.amazonaws.com", "exp": 1798300000}
```

AWS trusts that IdP: account `111122223333` has an IAM OIDC provider for `idp.example.com`, and role `chat-users` trusts it, with conditions on `aud` and `sub`.

The app calls AgentGateway's OpenAI-compatible endpoint with `Authorization: Bearer <alice's token>`. The route's backend is Bedrock, with:

```yaml
backendAuth:
  aws:
    webIdentity:
      roleArn: arn:aws:iam::111122223333:role/chat-users
      token:
        request: {}       # source defaults to the Authorization bearer header
      duration: 1h
```

What happens:

1. Optionally, `jwtAuth` validates the token first and keeps it in the request (`preserveToken: true`). That rejects bad tokens before they cost an STS call.
2. AgentGateway translates the request into a Bedrock call, as it does today.
3. `webIdentity` reads the token from `source`. It decodes the token without verifying it, because STS verifies it. It returns 401 if the token has expired and 400 if it has no `sub`, before calling STS.
4. It names the session after `sub`, adjusted to AWS's rules: `user:alice@example.com` becomes `user.alice@example.com`. `sessionName` can set a fixed name or a CEL expression over the claims instead, such as `jwt.email`.
5. It looks up credentials by role, region, session name, and the token's SHA-256. On a miss, it calls `AssumeRoleWithWebIdentity` with the role, the session name, the token, and `DurationSeconds=3600`. The call is unsigned, so the gateway needs no AWS credentials for it.
6. STS checks the token's signature, issuer, and audience against the OIDC provider, and the role's trust policy against its claims. It returns credentials for `arn:aws:sts::111122223333:assumed-role/chat-users/user.alice@example.com`.
7. The gateway signs the Bedrock request with Alice's credentials. CloudTrail records the call under her session, and the role's policies can use her token's claims, for example through session tags her IdP adds.
8. Her next request with the same token is a cache hit, until five minutes before the credentials expire. A refreshed token is a new cache entry and one more exchange. Bob's token gets his own session, so the two never share credentials.

Today, the same route can only sign every user's calls with the gateway's own identity, so AWS sees one principal for all of them.

**In front of S3,** the caller is usually an AWS SDK, which already uses `Authorization` for its own SigV4 signature. So the token goes in another header, `request: {source: {header: {name: x-id-token}}}`. The route removes the SDK's signature headers, as in the POC, and uploads need PR 1.

### What's in it

- `backendAuth.aws.webIdentity`: `roleArn`, `token.request.source`, `sessionName`, and `duration`.
- `token.request.source` is the `AuthorizationLocation` that `oauthTokenExchange.subjectToken.source` uses: a header with a prefix, a query parameter, a cookie, or a CEL expression. It defaults to `Authorization: Bearer`. A route's `jwtAuth` removes the token unless it sets `preserveToken`, as it does for `oauthTokenExchange`.
- The gateway decodes the token without verifying it, because STS verifies it. It does this only to refuse an expired token (401) or one without `sub` (400) before calling STS, and to name the session.
- `sessionName` is a fixed name or a CEL expression, as for `assumeRole`. By default, it's the token's `sub`, adjusted to AWS's session name rules.
- `duration` sets the credentials' lifetime, from 15m to 12h, as a duration string. By default, STS issues an hour.
- Credentials are cached per role, region, session name, and a SHA-256 of the token, and refreshed up to five minutes before they expire (at most a tenth of their lifetime).
- Exchange failures map to the statuses `oauthTokenExchange` returns. A token STS rejects is a 400, an expired one a 401, an unreachable or throttling STS a 502, and anything else a 500.
- `aws-sdk-sts` becomes a direct dependency. It was already in `Cargo.lock` through `aws-config`, and the lock gains 4 lines.

### General enhancements inside PR 2

- **`ExpiringCache::with_max_refresh_window`.** The cache refreshes an entry at most 5 seconds before it expires, or a tenth of its lifetime if that's shorter. That window suits short-lived values. For credentials that last an hour, with an STS call that can take up to the 5-second auth timeout, a failed or slow refresh leaves requests with expired credentials. The new constructor sets a longer window, and the web identity cache uses five minutes. `ExpiringCache::new` keeps 5 seconds, so its other users don't change. The existing `assumeRole` cache gets a similar margin a different way, by expiring entries 60 seconds early.
- **`sign_request` returns `ProxyError`.** Stock `apply_late_backend_auth` wraps every signing error as `BackendAuthenticationFailed`. Returning `ProxyError` lets a bad request token become a 400 or 401, as in `oauthTokenExchange`, rather than a gateway error. Existing failures keep their statuses through `BackendAuthError`.
- **`AwsSessionName::resolve_with`.** This evaluates the session name's CEL expression against a given executor, so `webIdentity` can evaluate it with the token's claims. `assumeRole` behaves as before.

### Questions for review

- **The STS client is built from the gateway's default AWS config** (`sdk_config`), the same one the region fallback uses. `AssumeRoleWithWebIdentity` is unsigned, so it shouldn't need credentials. But building that config can still probe the default provider chain, including IMDS. A client with no credentials provider would make this explicit (phase 4 of [the plan](gateway-federation-plan.md)).
- **The cache is keyed by a hash of the token,** so each new token from a caller costs an STS call. That's right for short-lived tokens, but a caller that sends a fresh token on every request gets no caching. Keying by `sub` would reuse credentials across a caller's tokens, but credentials from one token would then outlive it.

### What it leaves out

- **xDS and the controller (PR 2b).** Upstream's recent `workloadAuthorizationGrant` landed with local configuration only, so there's precedent for adding those later.
- **A token from another exchange,** for example `oauthTokenExchange` followed by `webIdentity` on the same route. Backend auth runs one method per backend. We documented alternatives in [gateway-federation.md](gateway-federation.md#other-token-sources).

### Evidence

- Unit tests: config parsing, `duration` bounds, each token location, the expired, malformed, and missing-`sub` cases, `jwtAuth` removing the token, a missing token refused before any STS call, session names from claims, and the error mapping. 9 tests, all new.
- `make lint`'s fmt check, clippy with `-D warnings` and the disallowed rules, lib tests (2908 passed), `validate_examples`, and the schema regenerated with `cargo xtask schema`.
- Live, 2026-12-26, against a standalone test IdP ([`scripts/74-test-idp.sh`](../scripts/74-test-idp.sh), tokens from [`scripts/75-test-idp-token.sh`](../scripts/75-test-idp-token.sh)): an RSA key whose discovery document and key set are published under `/test-idp` on the issuer's CloudFront host, an IAM OIDC provider for it, and a role whose policy gives each `sub` its own `web-identity/<sub>/` prefix in the data bucket. [`repro/agentgateway-web-identity/run.sh`](../repro/agentgateway-web-identity/run.sh) runs a local PR 2 build with `token.request`:

  | Request through the gateway | Result |
  |---|---|
  | `GetCallerIdentity` as alice | 200, `assumed-role/…-UserRole-…/alice` |
  | `GetCallerIdentity` as bob | 200, `assumed-role/…-UserRole-…/bob` |
  | No token | 400, before any STS call |
  | Expired token | 401 |
  | Token with a bad signature | 400 (STS `InvalidIdentityToken`) |
  | alice puts and gets `web-identity/alice/hello.txt` | 200, 200 |
  | bob gets alice's object | 403 `AccessDenied` from S3 |
  | bob puts `web-identity/bob/hello.txt` | 200 |

  One run's bob-reads-alice request got a 503 from a connection reset to S3. Four repeats and a full rerun gave the 403.
- `examples/traffic-aws-web-identity`: STS and S3 routes, with the README's commands run live against the test IdP (the STS route returned alice's session, the S3 PUT returned 200).
- Teardown when PR 2 is done: delete the `substrate-aws-fed-test-idp` stack, the issuer bucket's `test-idp/` objects, and the data bucket's `web-identity/` objects. The gateway federation stacks stay.

## PR 2b: `webIdentity` in xDS and the controller

**Kind:** a general feature. It requires PR 2.

`assumeRole` is in `resource.proto` (`AwsAssumeRole`), translated in `types/agent_xds.rs`, typed in the controller's `agentgateway_policy_types.go`, and translated in `plugins/backend_policies.go`, with regenerated CRDs. `webIdentity` needs the same for Kubernetes users. Substrate doesn't need it, because Substrate configures its gateways through a ConfigMap. Nothing for this exists yet.

## PR 3: `token.substrate`

**Kind:** Substrate-specific. It requires PR 2. PR 1 isn't required, but S3 uploads with SDK defaults fail without it.

**Status:** branch `aws-web-identity-substrate` in `~/rust/agentgateway-prs`, stacked on PR 2's branch (we assume PR 2 merges first). Checks and the live walkthrough pass. Committed as `4c79b5b63d` and pushed to `christian-posta:aws-web-identity-substrate`. No issue for this one; the PR description states the problem. Opened as [#5137](https://github.com/agentgateway/agentgateway/pull/5137) against main, mergeable, checks running. Against main the PR shows PR 2's commit too until #5131 merges, then it needs a rebase onto main. A merge with PR 1 conflicts in `sign_request` (PR 1's body handling against PR 2's `ProxyError` return), resolved by wrapping PR 1's buffer-limit error with `.into()`.

### Why it has to be in AgentGateway

A Substrate actor has no AWS credentials and never holds its JWT. Only the egress gateway can mint an actor's JWT, through ate-api-server, and only the gateway knows which actor a request came from: `atunnel`'s CONNECT is authenticated with a `worker-for-actor` certificate. `token.request` can't do this, because it reads a token the caller sent. `token.substrate` has the gateway mint the JWT for the request's actor and exchange it, so each actor gets AWS credentials for its own identity with no secret in the actor.

### An example: actor `s3-signed-1` writes to S3

This is gateway walkthrough step 3, with the values from the 2026-12-21 run.

1. **The actor makes an ordinary SDK call.** `s3-signed-1` in atespace `aws-fed` has placeholder keys (`AKIAPLACEHOLDER00000`) and no JWT. Its boto3 calls `PutObject` on `https://<bucket>.s3.us-west-2.amazonaws.com/actor/aws-fed/s3-signed-1/notes.txt`.
2. **The gateway learns who's calling.** The actor's TCP connection is redirected to `atunnel`, which opens an mTLS CONNECT through the egress gateway, presenting a `worker-for-actor` certificate for this actor.
3. **The gateway can read the request.** The actor's egress policy has an `https` rule for S3, so the gateway terminates TLS with its own CA, which the actor trusts. The request matches the `aws-s3-signing` route.
4. **`substrateEgress` runs, as on every actor connection.** It identifies the actor, checks the egress policy, and puts an `ActorJwtMinter` for this actor on the request. The minter carries the actor's identity, the ate-api-server client, and the actor JWT cache that `replaceHeaders` already uses.
5. **The route removes the SDK's signature** (`Authorization`, `X-Amz-Date`, `X-Amz-Security-Token`).
6. **`webIdentity` with `token.substrate` mints the actor's JWT.** The minter calls `MintActorJwt` on ate-api-server, with audience `sts.amazonaws.com` and a 15-minute lifetime:

   ```json
   {"iss": "https://d3l6degu2gkqs3.cloudfront.net", "sub": "actor/aws-fed/s3-signed-1", "aud": ["sts.amazonaws.com"],
    "actor.ate.dev": {"atespace": "aws-fed", "actorName": "s3-signed-1", "actorUID": "…", "node": "…"}}
   ```

7. **From here, it's PR 2's exchange.** The session is named `aws-fed.s3-signed-1`, and credentials are cached per actor: `actor/aws-fed/s3-signed-1#<uid>`. Substrate mints the same claims for an actor each time, so one exchange covers all of the actor's JWTs while the credentials last. A recreated actor with the same name gets a new UID, so it gets its own entry.
8. **STS checks the role's trust policy:** `aud` is `sts.amazonaws.com`, and `sub` matches `actor/aws-fed/*`. It returns credentials for `…:assumed-role/substrate-aws-fed-federation-ActorRole-…/aws-fed.s3-signed-1`.
9. **The gateway signs** with those credentials, over the declared payload hash (PR 1), and S3 accepts the put. The role's policy allows objects under `${issuer:sub}/*`, which for this session is `actor/aws-fed/s3-signed-1/*`.
10. **Another actor stays in its prefix.** `s3-signed-2` gets its own session, with `sub=actor/aws-fed/s3-signed-2`. Reading `s3-signed-1`'s object returns `AccessDenied` (walkthrough 3.5).

CloudTrail recorded one exchange per actor, `session=aws-fed.s3-signed-1` at 18:26:15Z and `session=aws-fed.s3-signed-2` at 18:26:26Z, from the cluster's address. If the role's trust policy refuses the actor, the actor gets a 403 (`SubstrateEgressDenied`), and the gateway's request log has STS's reason.

Only steps 2, 4, and 6 are specific to Substrate. That's the code in PR 3. The rest is PR 2's exchange and stock signing.

### What's in it

- `substrateEgress` puts an `ActorJwtMinter` for the request's actor on the request, and the signer uses it. It reuses the ate-api-server client and actor JWT cache `substrateEgress` already has for `replaceHeaders`. The minter is added before upstream's new branch for backends the gateway serves itself (LLM and MCP). As a result, `webIdentity` should also work behind those, for example Bedrock in the LLM section. We haven't tested that.
- `mint_actor_jwt` moves from a `SubstrateEgress` method to a function that the minter and `replaceHeaders` share. The minting itself doesn't change.
- `token.substrate.audiences` defaults to `sts.amazonaws.com`. The minted JWT lasts 15 minutes and is used only for the exchange.
- The session is named `<atespace>.<actor>` by default, so CloudTrail shows the actor. `sessionName` can override it.
- Failures map to the `substrateEgress` errors: STS rejecting the actor is `SubstrateEgressDenied` (403), an unreachable or throttling STS is `SubstrateEgressUnavailable` (503), and anything else is `SubstrateEgressMisconfigured` (500). Minting errors pass through as they already do for `replaceHeaders`.
- A section in `crates/agentgateway/src/http/substrate/README.md`, which upstream added recently.

### Questions for review

- **The minter is cloned onto every `substrateEgress` request,** whether or not its route signs. That's the target, the cache handle, the policy client, and the identity. A lighter handle, or signing as a `substrateEgress` effect, would avoid it (phases 3 and 4 of [the plan](gateway-federation-plan.md)).

### Evidence

- Unit tests: config parsing with `audiences`, the Substrate error mapping (403, 503, 500), signing without `substrateEgress` (500), actor session names, and a test against `ateapimock` that the minter asks `MintActorJwt` for its actor and audiences and shares the actor JWT cache with `replaceHeaders`. Clippy, fmt, lib tests (2911 passed), and the schema.
- Live, 2026-12-26: image `awsfed-pr3-c85f556493` (`sha256:e4cd1dd0…`), built from PR 3 plus PR 1 in a throwaway worktree, on `kind-aws-fed`. Gateway walkthrough steps 3 to 5 with `--no-setup`, after `./walkthrough.sh reset` and `scripts/72-gateway-config.sh web-identity`. Each actor wrote its own prefix, s3-signed-2 got 403 on s3-signed-1's, the 5 MiB and multipart uploads succeeded, the presigned URL got the expected 400, s3-signed-3 without a rule couldn't reach S3 or STS, suspend and resume worked, and CloudTrail showed `session=aws-fed.s3-signed-1` (22:30:09Z) and `aws-fed.s3-signed-2` (22:30:20Z), one each. The cluster went back to `awsfed-4f8a711afb` afterwards.
- A gotcha for reruns: the walkthrough's setup runs `reset`, which turns the signing route off, so a run of steps 3 to 5 alone signs nothing unless it uses `--no-setup` after enabling the route. Its readiness check also only accepts images tagged `awsfed-*`, and redeploys stock v1.8.1 otherwise.

## Upstream status

Checked 2026-12-26: upstream `main` is 4 commits past our base `a0979709c0`.

| Commit | Date | Change | Touches the patch? |
|---|---|---|---|
| `d9bd5decb9` | 2026-12-22 | llm: add Claude Opus 5.6 and handle schema enforcement failures (#5082) | no |
| `07bd4c6fcb` | 2026-12-23 | guardrails: add `bodyExpression` for custom rejection bodies (#5112) | generated `schema/config.json` and `schema/config.md` only, far from our hunks |
| `08237caafb` | 2026-12-24 | ui: bump es-toolkit to 1.54.0 (#5111) | no |
| `86fef7a403` | 2026-12-24 | test: retry on stats port collision in hbone metrics test (#5120) | no |

None of them changes `aws.rs`, `substrate/`, the cache, or `Cargo.lock`, so a rebase should apply cleanly. Regenerate the schema after it. We don't need to rebase for correctness, only when cutting each PR branch fresh off `main`.

## Before opening any of them

- **Open an issue first.** Done for PR 1 ([#5128](https://github.com/agentgateway/agentgateway/issues/5128)). We found no upstream issue or PR for web identity. The Code of Conduct asks that contributions come from a problem you're working on with the maintainers. One issue could cover web identity, and PR 1's bug could be its own.
- **Write the words yourself.** That includes the PR descriptions, docs, code comments, and the schema descriptions generated from them. Disclose the AI assistance.
- **Use Conventional Commits.** Recent upstream commits use `auth:` and `substrate:` prefixes, so `fix(auth): …` or `auth: …`.
- **Run `make lint` and `make test`.** So far we've run `cargo fmt`, clippy, and the agentgateway lib tests.
- **Order:** PR 1 and PR 2 can go up together, since neither needs the other. PR 3 follows PR 2, and so does PR 2b, whenever it's ready.

## Where the patch's pieces go

| Piece (in `aws-web-identity`) | PR |
|---|---|
| `declared_payload_hash` and `SignableBody::Precomputed` in `sign_request` | 1 |
| `AwsAuth::WebIdentity`, `AwsWebIdentity`, `AwsWebIdentityToken::Request`, `duration` | 2 |
| `load_web_identity_credentials`, `StsError`, the request arm of `web_identity_error` | 2 |
| `AssumeRoleCacheKey.web_identity_subject`, `AwsAssumeRoleCache::web_identity` | 2 |
| `ExpiringCache::with_max_refresh_window` | 2 (general) |
| `sign_request` returning `ProxyError`, the `auth/mod.rs` change | 2 (general) |
| `AwsSessionName::resolve_with`, `session_name_from` | 2 |
| `aws-sdk-sts` in `Cargo.toml` | 2 |
| `AwsWebIdentityToken::Substrate`, `audiences`, the Substrate arm of `web_identity_error` | 3 |
| `ActorJwtMinter`, `mint_actor_jwt`, the `egress.rs` and `substrate/mod.rs` changes | 3 |
| `schema/` | regenerated in each |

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

### Background: the payload hash in SigV4

A SigV4 signature covers a canonical form of the request, and the last line of that form is a hash of the body. S3 lets the client choose that line and send the same value in the `x-amz-content-sha256` header:

- the body's hex SHA-256, so the signature covers the body;
- `UNSIGNED-PAYLOAD`, so it doesn't, and TLS protects the body in transit;
- `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, for an `aws-chunked` body with a checksum in a trailer that S3 checks instead;
- `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` and its variants, where each chunk carries its own signature chained from the signer's secret key.

S3 builds its canonical request from that header, so the signature has to use the same value. Other AWS services hash the body they receive.

### What stock AgentGateway does

`sign_request` in `aws.rs` buffers the whole body, up to the route's buffer limit (`maxBufferSize`, 2 MiB by default), and signs its SHA-256 (`SignableBody::Bytes`). It leaves the client's `x-amz-content-sha256` header in place, and signs it as a header too, because it signs every `x-amz-*` header. That causes two failures in front of S3:

- **The SDK's default upload fails with `SignatureDoesNotMatch`.** boto3 1.44's default `PutObject` over HTTPS declares `STREAMING-UNSIGNED-PAYLOAD-TRAILER`. The gateway signs the body's hash, S3 uses the declared value, and the signatures differ. The AWS SDKs adopted these checksum defaults in 2025, so a current client hits this unless it turns payload signing on and checksums down. We only captured boto3.
- **Bodies over the buffer limit are refused** with a 500 before they reach S3: `request body exceeds buffer limit of 2097152 bytes`. Even a client that declares the body's hash can't upload more than 2 MiB, and every multipart part but the last is at least 5 MiB.

Gateway walkthrough step 6 reproduces both on stock v1.8.1 (6.5 and 6.7). 6.6 shows the narrow case that works: payload signing on and `checksum: when_required`, so the client declares the body's hash and the body fits.

### The change

When the request carries `x-amz-content-sha256` with a hex SHA-256, `UNSIGNED-PAYLOAD`, or `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, the gateway signs that value (`SignableBody::Precomputed`) and doesn't buffer the body, so it streams through. It refuses chunk-signed uploads (`STREAMING-` values other than the unsigned trailer), because only the client's secret key can sign their chunks. Without the header, it buffers and hashes the body as before. The change is `declared_payload_hash` and about 20 lines in `sign_request`, plus two unit tests.

### Why it's safe

The gateway signs with its own credentials, but it already lets the client choose the body. A signature over the body protects it between the signer and AWS, and that hop runs over TLS. S3 still checks a declared hash, or the trailer checksum, against the body it receives, so a wrong value only breaks the client's own request. The client gains no authority it didn't have.

### Questions for review

- **Should it apply only to S3?** A client calling another service through `backendAuth.aws` could send `UNSIGNED-PAYLOAD`. That service hashes the body itself, so the request would fail after this change, where today it works. Only S3 clients send these values in practice. Limiting the change to the `s3` signing service (and S3 Express) would rule the case out.
- **Should it be opt-in?** It turns large uploads from a 500 into a working stream. That's arguably the expected behavior, and an option would mostly let users keep the broken mode.

### Evidence

- Unit tests: `declared_payload_hash_keeps_signable_values` and `declared_payload_hash_refuses_chunk_signed_uploads`.
- Live, patched (gateway walkthrough 3.6, last run 2026-12-21 on the rebased `awsfed-4f8a711afb`): a 5 MiB put, a multipart upload of two 5 MiB parts, and a put with payload signing on, all through the gateway. 3.4 lists every header the patched gateway sends.
- Live, stock v1.8.1 (gateway walkthrough step 6): the failures above.
- Still needed for the PR: a reproduction without Substrate. AgentGateway with explicit keys in front of S3, and the AWS CLI uploading a 5 MiB file. We captured the patched request this way with example keys ([gateway-federation.md](gateway-federation.md#the-request-before-and-after-the-gateway)), but not the stock failure.

## PR 2: `webIdentity` with `token.request`

**Kind:** a general new feature. It has no Substrate code.

### Why

Today `backendAuth.aws` signs with the gateway's own AWS identity: explicit keys, the default provider chain, or either followed by `AssumeRole`. Every caller shares that identity. `AssumeRoleWithWebIdentity` lets AWS issue credentials for the caller instead, from a JWT that an IAM OIDC provider trusts:

- IAM policies can key on the token's claims (`${issuer:sub}` and others), so each caller reaches only its own resources.
- CloudTrail records each caller's session.
- The gateway needs no AWS credentials for this path, since the STS call is unsigned.

Any OIDC issuer AWS trusts works. That includes a Kubernetes service account issuer, an enterprise IdP's user tokens, or a workload identity system. It also matches how AgentGateway already treats tokens: `oauthTokenExchange` exchanges the caller's token at an authorization server, and this exchanges it at STS.

### What's in it

- `backendAuth.aws.webIdentity`: `roleArn`, `token.request.source`, `sessionName`, and `duration`.
- `token.request.source` is the `AuthorizationLocation` that `oauthTokenExchange.subjectToken.source` uses: a header with a prefix, a query parameter, a cookie, or a CEL expression. It defaults to `Authorization: Bearer`. A route's `jwtAuth` removes the token unless it sets `preserveToken`, as it does for `oauthTokenExchange`.
- The gateway decodes the token without verifying it, because STS verifies it. It does this only to refuse an expired token (401) or one without `sub` (400) before calling STS, and to name the session.
- `sessionName` is a fixed name or a CEL expression, as for `assumeRole`. By default, it's the token's `sub`, adjusted to AWS's session name rules.
- `duration` sets the credentials' lifetime, from 15m to 12h, as a duration string. By default, STS issues an hour.
- Credentials are cached per role, region, session name, and a SHA-256 of the token, and refreshed in the five minutes before they expire.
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

- Unit tests: config parsing, `duration` bounds, each token location, the expired, malformed, and missing-`sub` cases, `jwtAuth` removing the token, and the error mapping.
- Not yet live-tested against AWS. The only live run used `token.substrate`. A live test needs a JWT from an issuer AWS trusts. The cluster's Substrate issuer already is one: a `substrateEgress` rule with a `replaceHeaders` effect could put the actor's JWT in a header, and `token.request.source.header` could read it there. That would test `token.request` with no new identity provider.
- For the PR, an example under `examples/`, like `traffic-token-exchange`. Both recent `backendAuth` additions shipped with one.

## PR 2b: `webIdentity` in xDS and the controller

**Kind:** a general feature. It requires PR 2.

`assumeRole` is in `resource.proto` (`AwsAssumeRole`), translated in `types/agent_xds.rs`, typed in the controller's `agentgateway_policy_types.go`, and translated in `plugins/backend_policies.go`, with regenerated CRDs. `webIdentity` needs the same for Kubernetes users. Substrate doesn't need it, because Substrate configures its gateways through a ConfigMap. Nothing for this exists yet.

## PR 3: `token.substrate`

**Kind:** Substrate-specific. It requires PR 2. PR 1 isn't required, but S3 uploads with SDK defaults fail without it.

### Why it has to be in AgentGateway

A Substrate actor has no AWS credentials and never holds its JWT. Only the egress gateway can mint an actor's JWT, through ate-api-server, and only the gateway knows which actor a request came from: `atunnel`'s CONNECT is authenticated with a `worker-for-actor` certificate. `token.request` can't do this, because it reads a token the caller sent. `token.substrate` has the gateway mint the JWT for the request's actor and exchange it, so each actor gets AWS credentials for its own identity with no secret in the actor.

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

- Unit tests: the session name, minting requires `substrateEgress`, and the Substrate error mapping.
- Live: the gateway walkthrough, steps 2 to 5, last run 2026-12-21 on the rebased `awsfed-4f8a711afb`. That covers per-actor prefixes, refusals, suspend and resume, and the CloudTrail entries.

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

- **Open an issue first.** We found no upstream issue or PR for web identity. The Code of Conduct asks that contributions come from a problem you're working on with the maintainers. One issue could cover web identity, and PR 1's bug could be its own.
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

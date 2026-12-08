# Plan: AWS signing in the egress gateway

Today the actor's SDK gets AWS credentials from the broker and signs its own requests (see the README). That works, and it stays as the baseline: "how we can do this today". Its cost is that the actor holds AWS credentials for up to an hour, and they work wherever they are copied (walkthrough step 7).

This plan proves out the alternative. The egress gateway (AgentGateway, inside `atenet-egress`) signs each AWS request for the actor, so the actor holds only placeholders. Everything goes through the egress gateway; no separate proxy. Where that needs a change to Substrate or AgentGateway, the plan says so.

## Status

| Phase | State | Run it |
|---|---|---|
| 0: keep the broker as "today" | done | walkthrough steps 1 to 8 |
| 1: stock AgentGateway signs | built; the run is pending (it needs an AWS session for the test role) | walkthrough step 9 |
| 2: per-actor web identity in AgentGateway | done, verified 2026-12-07 | walkthrough step 10 |
| 3: the configuration surface | not started; follows enterprise-kagent#974 | |
| 4: hardening and write-up | not started | |

**Phase 2 results** (walkthrough step 10, AgentGateway `main` at `722c4f1bca` with `patches/`, on Substrate v1.0.1):

- An actor with only placeholder keys reads, writes, and lists its own prefix through the egress gateway. The gateway mints the actor's JWT, exchanges it at `AssumeRoleWithWebIdentity` on the step 1 actor role, and signs.
- Each actor gets its own session: the denial when `s3-signed-2` reaches for `s3-signed-1`'s prefix names `…/ActorRole…/aws-fed.s3-signed-2`. Same trust and `${sub}` prefixes as the broker.
- With the patch's payload handling, the SDK's defaults (`UNSIGNED-PAYLOAD` over HTTPS), payload signing, `when_required` checksums, a 5 MiB put, and a 2 × 5 MiB multipart upload all work.
- An actor with no egress rule for S3 is refused at DNS; no signed actor can reach STS.
- Suspend and resume need nothing: the snapshot holds no AWS credentials, and the gateway's cache has them per actor.
- A broker actor (S3 on `tlsPassthrough`) keeps working on the same gateway, so both approaches run side by side.
- Presigned URLs don't work (S3: `Only one auth mechanism allowed`). That's inherent to signing outside the client.

**Notes from phase 2:**

- STS sees the gateway's exchanges from the cluster's egress address (the laptop's public address on kind), where it saw the broker's from the Lambda.
- The AWS SDK in the gateway probes IMDS for a region the first time it loads its configuration (warnings in the gateway's log). The region is always set, so it's harmless; an upstream version should build the STS client without the default provider chain.
- `substrateEgress` clones its ate-api-server target and JWT cache handle into every request, so the signer can mint later. Fine for a POC; upstream would want something lighter, or the AWS signing as a `substrateEgress` effect (phase 3).
- Untested: an actor outside the trust policy (as in step 5.4). The patch returns a failed exchange as a backend auth error, so the actor probably sees a gateway error rather than STS's `AccessDenied`. Phase 4 should try it and map the error.

## Target design

1. The actor's environment holds placeholder `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, and `AWS_SESSION_TOKEN`. The SDK signs with them; the signature is worthless.
2. The actor's egress policy has an `https` rule for the S3 hosts, so the gateway terminates TLS, as it does for the broker today.
3. The gateway removes the SDK's signature headers.
4. The gateway mints the actor's JWT and calls `AssumeRoleWithWebIdentity` with it. It caches the credentials per actor until shortly before they expire.
5. The gateway signs the request with those credentials and sends it to S3. The actor never sees a usable AWS key.

The signing idea comes from OpenShell (its supervisor re-signs requests made with placeholder keys). OpenShell has no per-sandbox identity at AWS: every sandbox attached to a provider shares one role session. Step 4 is where Substrate does better. It keeps today's trust model: AWS verifies Substrate's actor JWT, the role's trust policy checks `sub`, and `${sub}` in the role's policy limits each actor to its own prefix.

Step 4 also means **one role can serve every actor**. Per-actor scoping comes from the JWT's `sub`, not from which role is used. So a single gateway setting for the S3 hosts is enough for the whole POC. Choosing a different role per actor is a later concern.

## What the source says (AgentGateway v1.7.0 deployed; v1.8.1 checked)

| Fact | Where |
|---|---|
| The egress gateway's configuration is a plain AgentGateway file in ConfigMap `atenet-egress-agentgateway-config`. Its HTTPS listener terminates TLS with a dynamic CA, and one catch-all route applies the `substrateEgress` policy. The chart exposes only `logLevel` and `resources` for it, and a reinstall overwrites edits. | the live cluster; `helm show values` for chart 1.0.1 |
| `substrateEgress` (AgentGateway code) authorizes the actor, puts its identity on the request, fetches its egress policy from ate-api-server, and applies `replaceHeaders`. It mints actor JWTs and caches them per actor. A header is replaced only when the actor's request carries it. | `http/substrate/egress.rs` |
| AgentGateway's `backendAuth: aws` signs requests with SigV4. It can first call `AssumeRole` with the gateway's own AWS identity, with a session name and session tags that can be CEL expressions, and caches per evaluated tag set. | `http/auth/aws.rs` |
| It buffers the whole request body (up to `maxBufferSize`, 2 MiB by default) and signs the body bytes. It has no `UNSIGNED-PAYLOAD` or streaming mode, and it signs any `x-amz-*` headers the client sent. | `sign_request` in `aws.rs` |
| It has no `AssumeRoleWithWebIdentity`. | grep of the source at both versions |
| CEL has no Substrate actor identity. | `cel/types.rs` |
| `https` egress rules accept `*.s3.us-west-2.amazonaws.com`: `*` as the whole leftmost label. | `ateapi.proto`, v1.0.1 |
| Only the egress gateway may mint actor JWTs (`can_mint_actor_jwt: egress_gateway`). | `model.fga` |

**1.7.0 vs 1.8.1.** `aws.rs` is unchanged apart from the AWS SDK behavior version. `substrateEgress` adds header injection scoped by path prefix and allows WebSocket upgrades. CEL adds `upstreamCalls` for access logs. Neither version adds web identity or the actor identity in CEL.

## Related work

**[enterprise-kagent#974](https://github.com/solo-io/enterprise-kagent/issues/974), "Agentgateway improvements"** (John Howard's rough notes, not yet agreed). It proposes two kinds of egress policy:

- **Policies for many actors as AgentGateway resources served over xDS.** The egress gateway would match traffic by hostname, like a waypoint, and apply normal routes and policies to it. That is the supported version of this plan's hand-edited ConfigMap route: a platform team attaches AWS signing to the S3 hostnames. A partial prototype adds AgentGateway's controller to the Substrate chart, but its listeners are still static configuration.
- **Policies per actor as a protobuf `Any` in the actor's EgressPolicy.** Substrate carries an AgentGateway policy without interpreting it. AWS signing could be one, instead of a new AWS field in Substrate's API. The trade-offs: Substrate can't validate the contents, and it works only on the AgentGateway dataplane.
- **"Consumers"** (in progress in AgentGateway) attaches policies to an identity and merges them with the general ones.

**[agentgateway#4390](https://github.com/agentgateway/agentgateway/pull/4390)** (open) lets `backendAuth.aws` take its credentials from CEL expressions, for example from an ext_authz response. With it, an external service could do the per-actor exchange and hand AgentGateway the credentials for each request. That needs a service in the path; phase 2 does the exchange in the gateway.

**RFC 8693 token exchange in Substrate.** Substrate main adds a `tokenExchange` source for `replaceHeaders` ([agent-substrate/substrate#3334](https://github.com/agent-substrate/substrate/pull/3334), merged 2026-12-02, after v1.0.1). The gateway mints an actor JWT for an external STS, exchanges it, caches the result per actor, and injects the access token. AgentGateway implemented it natively on 2026-12-07 ([agentgateway#4676](https://github.com/agentgateway/agentgateway/pull/4676)); a plugin (`credprovider-token-exchange`) also does it for GCP, verified on GKE. AWS STS isn't an RFC 8693 endpoint, and AWS needs signing, not a bearer token, so `tokenExchange` can't do AWS as it stands. It is the closest model for step 4: the same minting and per-actor caching, plus a signing step. It also shows the design maintainers accepted: the endpoint named in the policy, the exchange done in the gateway.

**What this changes.** The configuration surface should follow #974 rather than a new AWS-specific Substrate field, so this plan doesn't propose one up front. Two AgentGateway changes are needed whichever way the configuration arrives: web identity with the actor's JWT, and S3 body handling. Those are where the work starts.

## Phases

### Phase 0: keep the broker as "today" (done)

- The README describes the broker as the working approach and links here. The walkthrough is unchanged.
- **Exit:** the broker walkthrough still passes (`./walkthrough.sh --yes`).

### Phase 1: the gateway signs, stock AgentGateway, configuration only

Prove that the egress gateway can sign S3 requests from an actor that holds only placeholders, and find out whether AgentGateway's body handling works with S3. No code changes. One AWS session for every actor.

- **Credentials:** `backendAuth: aws` with explicit temporary credentials from `aws sts assume-role` on a test role, pasted into the configuration. They last up to an hour, which is enough for these tests, and no long-lived key is created. Phase 2 removes the need for any gateway credentials.
- **Egress gateway configuration** (hand-edited ConfigMap; a reinstall overwrites it). Add a route on the HTTPS listener for the S3 hosts that:
  - keeps `substrateEgress`, so actor authorization and the egress policy still apply;
  - removes `Authorization`, `X-Amz-Date`, `X-Amz-Security-Token`, and `X-Amz-Content-Sha256`, if a request header policy runs before backend auth (to verify);
  - adds `backendAuth: aws` with `region: us-west-2` and `serviceName: s3`.
- **Egress policy:** an `https` rule for `*.s3.us-west-2.amazonaws.com` and `s3.us-west-2.amazonaws.com` (no effects), instead of `tlsPassthrough`. No STS rule.
- **Actor:** a template `s3-agent-signed` with the three placeholder variables and no container credential variables. Same image.
- **Tests, each recorded:**
  1. `PutObject`, `GetObject`, and `ListObjectsV2`, small objects, default boto3 settings.
  2. The same with `AWS_REQUEST_CHECKSUM_CALCULATION=when_required`, and with payload signing turned on in the SDK's config. Expected: with defaults, the SDK sends `UNSIGNED-PAYLOAD` or a streaming trailer over HTTPS. AgentGateway signs the body bytes and leaves the client's `x-amz-content-sha256` in place, so S3 may answer `SignatureDoesNotMatch`.
  3. A 5 MiB put, over the 2 MiB buffer limit. Expected: refused.
  4. Multipart upload.
  5. A presigned URL generated in the actor. Expected: fails, because it's signed with the placeholder secret.
  6. The actor with no egress rule for S3. Expected: refused at DNS, as today.
  7. An actor whose S3 rule is `tlsPassthrough` (today's broker actor). Expected: not signed by the gateway; it keeps working with its own credentials. That shows the egress policy turns gateway signing on or off per actor.
- **Exit:** we know whether signing in the egress gateway works with boto3 and S3, and which SDK settings that needed. If it works only with special settings, that's AgentGateway change 1.

### Phase 2: per-actor web identity in AgentGateway (the core change, done)

Patch AgentGateway so the S3 route gets each actor's own credentials, with today's trust model. Configuration is still the phase 1 route, but it now holds no credentials, only the role ARN.

- **AgentGateway change 2 (web identity):** a credential source for `backendAuth: aws` that:
  - uses the actor identity `substrateEgress` already put on the request;
  - mints the actor's JWT for audience `sts.amazonaws.com` through the same ate-api-server client;
  - calls `AssumeRoleWithWebIdentity` with session name `<atespace>.<actor>`;
  - caches the credentials per actor UID and role, until a few minutes before expiry.

  Model it on Substrate's `tokenExchange` (mint, exchange, cache), so the two read the same. `AssumeRoleWithWebIdentity` is unsigned, so **the gateway needs no AWS identity at all**.
- **AgentGateway change 1 (S3 body handling),** if phase 1 shows it's needed. Honor the client's `x-amz-content-sha256` (hex hash, `UNSIGNED-PAYLOAD`, or streaming trailer) instead of buffering and signing the body, as OpenShell does, and remove the client's signature headers before signing.
- **Build:** `scripts/73-build-agentgateway.sh` builds from an AgentGateway checkout with `patches/` applied on `AGW_BASE` (upstream `main` at `722c4f1bca`, which includes Substrate's native token exchange, #4676), and `scripts/70-agentgateway.sh` runs it in the egress gateway and the router.
- **AWS:** today's OIDC provider and actor role, unchanged. The broker isn't used by these actors.
- **Tests:** walkthrough steps 3.1 to 3.3 (own prefix allowed, another actor's prefix denied); 5.4 (an actor in `aws-fed-other` is refused by the trust policy); 8.2 (CloudTrail shows each actor's `sub`). Also, no AWS credentials anywhere in the actor: its environment holds placeholders, and there's no endpoint to fetch credentials from.
- **Exit:** per-actor federation through the egress gateway, matching today's results, with no broker and no AWS key in the actor.

### Phase 3: the configuration surface

Replace the hand-edited route with something supported, following #974. This depends on work outside this POC, so the phase is a proposal plus whatever prototype the timing allows.

- **Broad policy over xDS:** an AgentGateway policy with AWS signing attached to the S3 hostnames, for every actor whose egress policy terminates TLS for them. It fits the POC as is, because one role serves every actor. It needs the egress gateway to take listeners and routes from xDS, which #974 proposes.
- **Per-actor policy as `Any` in EgressPolicy:** for choosing the role or turning signing on per actor. It needs the generic `Any` support from #974.
- **Fallback: a first-class effect** next to `tokenExchange` (for example `awsWebIdentity` on an `https` rule), if per-actor `Any` isn't accepted. Unlike `Any`, it could also be implemented on the Envoy dataplane. It means an API change, with an issue first and a version-skew review.
- **Deliverable:** a short write-up of AWS as a use case for #974: what phase 2 needed, and which configuration shape fits. Raise it with John and the #974 discussion.

### Phase 4: hardening and write-up

- Keep STS off signing rules. Otherwise the actor could call `AssumeRole` through the gateway and read real credentials in the response (an OpenShell caveat that applies here too).
- In the role policy, deny `sts:AssumeRole`, `sts:GetSessionToken`, and `sts:GetFederationToken`.
- Document what breaks: presigned URLs, S3 browser POST policies, uploads that sign each chunk.
- Write a comparison table: broker (today), gateway signing (phase 2), and OpenShell. Cover who holds AWS keys, what AWS trusts, per-actor attribution, exposure if a key leaks, and changes needed.
- Add the gateway-signing path to `walkthrough.sh` as its own steps, next to the broker.

### Dropped from the earlier plan

**One session per actor through AWS session tags** (the gateway's own identity calls `AssumeRole`, tagged with the actor). Phase 2 gives per-actor sessions with a stronger trust model and no gateway AWS identity. The tag approach also needed the actor identity in CEL. Keep it only as a fallback if phase 2's change isn't accepted upstream.

## Changes to Substrate or AgentGateway

| # | Change | Where | Kind | Needed by |
|---|---|---|---|---|
| A | S3 route with `backendAuth: aws` and header removal in `atenet-egress-agentgateway-config` | Substrate install | configuration; temporary, replaced by phase 3 | phases 1 and 2 |
| 1 | S3 body handling in AWS signing: sign the client's declared `x-amz-content-sha256` instead of buffering and signing the body; refuse chunk-signed uploads | AgentGateway | code: `patches/` (the route removes the client's signature headers with `requestHeaderModifier`) | phase 2, done |
| 2 | `AssumeRoleWithWebIdentity` with a Substrate-minted actor JWT, cached per actor | AgentGateway | code: `patches/` (`backendAuth.aws.substrateWebIdentity`) | phase 2, done |
| 3 | Egress gateway takes routes and policies from xDS, matched by hostname | AgentGateway and Substrate install | code and configuration, proposed in #974 | phase 3 |
| 4 | Per-actor AgentGateway policy as `Any` in EgressPolicy, or a first-class AWS effect | Substrate API | code and API, proposed in #974 | phase 3, only for per-actor roles |

## Open decisions

1. **AgentGateway version for the phase 2 patch.**
   - 1.8.1 (released, includes 1.8's Substrate changes) tested against our Substrate v1.0.1 install, then rebased on main for an upstream PR.
   - 1.7.0, as Substrate v1.0.1 ships.

   The local checkout doesn't have the v1.8.x tags; fetching them changes only its tags.
2. **Run phase 1 first, or start with phase 2.** Phase 1 costs little and tells us whether change 1 is needed before writing any code.
3. **When to raise AWS in #974:** after phase 2 works, or now, as an early use case.

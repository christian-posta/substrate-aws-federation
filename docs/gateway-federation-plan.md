# Plan: gateway federation

[gateway-federation.md](gateway-federation.md) explains gateway federation: what it is, why, how it works, what we built, and what we proved. This page tracks the work: the status, the remaining phases, the changes it needs in Substrate and AgentGateway, and the research behind them.

Broker federation (the README, walkthrough steps 1 to 8) stays as the baseline: what works today with released versions.

## Status

| Phase | State | Walkthrough |
|---|---|---|
| 0: keep broker federation as the baseline | done | the broker walkthrough |
| 1: the shared-session experiment, stock AgentGateway | done, run 2026-12-09: change 2 is needed | gateway step 6 |
| 2: gateway federation, patched AgentGateway | done, verified 2026-12-07 | gateway steps 2 to 5 |
| 3: a supported configuration surface | not started; follows enterprise-kagent#974 | |
| 4: hardening and write-up | not started | |

All walkthrough outputs are captured, including the gateway walkthrough's CloudTrail rows (5.2, 2026-12-09).

## Phases

### Phase 0: keep broker federation as the baseline (done)

The README presents broker federation as the working approach. Its walkthrough (steps 1 to 8) works on AgentGateway v1.7.0, v1.8.1, and the patched build.

### Phase 1: the shared-session experiment (done)

The question: can stock AgentGateway sign S3 requests from an actor that holds only placeholders? Stock `backendAuth: aws` gets one hour of explicit credentials for a test role (`scripts/71-shared-session-role.sh`, `scripts/72-gateway-config.sh shared-session`), shared by every actor. No code changes, and no per-actor identity at AWS.

Gateway walkthrough step 6 tests a put and list with the SDK's defaults (6.5), a put where the SDK declares the body's hash (6.6), and a 5 MiB put (6.7). Results on stock v1.8.1, 2026-12-09:

- The default put fails with `SignatureDoesNotMatch`: the SDK declares `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, and AgentGateway signs the body's hash. The list works, because it declares the empty body's hash.
- With `payloadSigning` and `checksum: when_required`, the SDK declares the body's hash, and the put works.
- The 5 MiB put gets a 500 from the gateway: `request body exceeds buffer limit of 2097152 bytes`.

So stock AgentGateway can sign only with non-default SDK settings and small bodies. Change 2 is needed.

**Exit (met):** gateway step 6's outputs recorded, and change 2 confirmed.

### Phase 2: gateway federation (done)

Patch AgentGateway so the S3 route signs with each actor's own credentials, from `AssumeRoleWithWebIdentity` with a Substrate-minted actor JWT. Also, sign the payload hash the SDK declared instead of buffering the body. The patch is in `patches/`: five commits on branch `aws-web-identity`, based on AgentGateway `main` at `722c4f1bca`. The second lets the route configure the session name, as `assumeRole.sessionName` does. The third makes the exchange generic: `webIdentity` takes its JWT from `token.substrate` or from a JWT in the request (`token.request`). The fourth adds the credential lifetime and refreshes credentials five minutes before they expire. The fifth reads `token.request` from an `AuthorizationLocation` as `oauthTokenExchange` does, maps failed exchanges to the statuses `oauthTokenExchange` and Substrate's token exchange use, and makes the lifetime a duration string, `duration: 15m`. [gateway-federation.md](gateway-federation.md) describes it and the results.

**Exit (met):** per-actor federation through the egress gateway with the same trust and prefixes as broker federation, no broker, and no AWS key in the actor.

### Phase 3: a supported configuration surface

Replace the hand-edited ConfigMap route with something supported, following #974. This depends on work outside this POC, so the phase is a proposal plus whatever prototype the timing allows.

- **Broad policy over xDS:** an AgentGateway policy with AWS signing attached to the S3 hostnames, for every actor whose egress policy terminates TLS for them. It fits the POC as is, because one role serves every actor. It needs the egress gateway to take listeners and routes from xDS, which #974 proposes.
- **Per-actor policy as `Any` in EgressPolicy:** for choosing the role or turning signing on per actor. It needs the generic `Any` support from #974.
- **Fallback: a first-class effect** next to `tokenExchange` (for example `awsWebIdentity` on an `https` rule), if per-actor `Any` isn't accepted. Unlike `Any`, it could also be implemented on the Envoy dataplane. It means an API change, with an issue first and a version-skew review.
- **Deliverable:** a short write-up of AWS as a use case for #974: what phase 2 needed, and which configuration shape fits. Raise it with John and the #974 discussion.

### Phase 4: hardening and write-up

- In the role policy, deny `sts:AssumeRole`, `sts:GetSessionToken`, and `sts:GetFederationToken`, in case STS ever lands on a signing route.
- Try an actor outside the trust policy (step 5.4) and map the failed exchange to an error the actor can understand.
- Build the gateway's STS client without the default provider chain, so it doesn't probe IMDS.
- Make the per-request minter lighter than a clone of `substrateEgress`'s client, or move AWS signing into `substrateEgress` as an effect (phase 3).
- Propose the AgentGateway changes upstream. [agentgateway-prs.md](agentgateway-prs.md) splits the patch into PRs.
- Write a comparison of broker federation, gateway federation, and OpenShell for an external audience.

### Dropped

**One session per actor through AWS session tags** (the gateway's own identity calls `AssumeRole`, tagged with the actor). Gateway federation gives per-actor sessions with a stronger trust model and no gateway AWS identity. The tag approach also needed the actor identity in CEL. Keep it only as a fallback if change 1 isn't accepted upstream.

## Changes to Substrate or AgentGateway

| # | Change | Where | Kind | State |
|---|---|---|---|---|
| A | S3 route with `backendAuth: aws` and header removal in `atenet-egress-agentgateway-config` | Substrate install | configuration, by `scripts/72-gateway-config.sh`; temporary, replaced by phase 3 | done |
| 1 | `backendAuth.aws.webIdentity`: `AssumeRoleWithWebIdentity` with a JWT from `token.substrate` (minted for the actor, cached per actor) or `token.request` (a JWT from the request, at an `AuthorizationLocation`) | AgentGateway | code, `patches/` | done |
| 2 | Sign the client's declared `x-amz-content-sha256` instead of buffering and signing the body; refuse chunk-signed uploads | AgentGateway | code, `patches/` | done; phase 1 confirms it's needed |
| 3 | Egress gateway takes routes and policies from xDS, matched by hostname | AgentGateway and Substrate install | code and configuration, proposed in #974 | phase 3 |
| 4 | Per-actor AgentGateway policy as `Any` in EgressPolicy, or a first-class AWS effect | Substrate API | code and API, proposed in #974 | phase 3, only for per-actor roles |

## Open questions

1. **When to raise AWS in #974:** now, as an early use case backed by phase 2, or after phase 3's prototype.
2. **Upstream shape for change 1:** a credential source on `backendAuth.aws`, as the patch does, or an effect in `substrateEgress` next to `tokenExchange`.

## Research

### What the source said before the patch (AgentGateway v1.7.0, v1.8.1, and `main` at `722c4f1bca`)

| Fact | Where |
|---|---|
| The egress gateway's configuration is a plain AgentGateway file in ConfigMap `atenet-egress-agentgateway-config`. Its HTTPS listener terminates TLS with a dynamic CA, and one catch-all route applies the `substrateEgress` policy. The chart exposes only `logLevel` and `resources` for it, and a reinstall overwrites edits. | the live cluster; `helm show values` for chart 1.0.1 |
| `substrateEgress` (AgentGateway code) authorizes the actor, puts its identity on the request, fetches its egress policy from ate-api-server, and applies `replaceHeaders`. It mints actor JWTs and caches them per actor. A header is replaced only when the actor's request carries it. | `http/substrate/egress.rs` |
| AgentGateway's `backendAuth: aws` signs requests with SigV4. It can first call `AssumeRole` with the gateway's own AWS identity, with a session name and session tags that can be CEL expressions, and caches per evaluated tag set. | `http/auth/aws.rs` |
| It buffers the whole request body (up to `maxBufferSize`, 2 MiB by default) and signs the body bytes. It has no `UNSIGNED-PAYLOAD` or streaming mode, and it signs any `x-amz-*` headers the client sent. | `sign_request` in `aws.rs` |
| It has no `AssumeRoleWithWebIdentity`. | grep of the source at all three |
| CEL has no Substrate actor identity. | `cel/types.rs` |
| `https` egress rules accept `*.s3.us-west-2.amazonaws.com`: `*` as the whole leftmost label. | `ateapi.proto`, v1.0.1 |
| Only the egress gateway may mint actor JWTs (`can_mint_actor_jwt: egress_gateway`). | `model.fga` |

**1.7.0 vs 1.8.1 vs `main`.** `aws.rs` is unchanged apart from the AWS SDK behavior version. `substrateEgress` adds header injection scoped by path prefix and allows WebSocket upgrades. CEL adds `upstreamCalls` for access logs. `main` at `722c4f1bca` adds native `tokenExchange` (#4676) and nothing else for AWS. None of them adds web identity or the actor identity in CEL.

### Related work

**[enterprise-kagent#974](https://github.com/solo-io/enterprise-kagent/issues/974), "Agentgateway improvements"** (John Howard's rough notes, not yet agreed). It proposes two kinds of egress policy:

- **Policies for many actors as AgentGateway resources served over xDS.** The egress gateway would match traffic by hostname, like a waypoint, and apply normal routes and policies to it. That is the supported version of this plan's hand-edited ConfigMap route: a platform team attaches AWS signing to the S3 hostnames. A partial prototype adds AgentGateway's controller to the Substrate chart, but its listeners are still static configuration.
- **Policies per actor as a protobuf `Any` in the actor's EgressPolicy.** Substrate carries an AgentGateway policy without interpreting it. AWS signing could be one, instead of a new AWS field in Substrate's API. The trade-offs: Substrate can't validate the contents, and it works only on the AgentGateway dataplane.
- **"Consumers"** (in progress in AgentGateway) attaches policies to an identity and merges them with the general ones.

**[agentgateway#4390](https://github.com/agentgateway/agentgateway/pull/4390)** (open) lets `backendAuth.aws` take its credentials from CEL expressions, for example from an ext_authz response. With it, an external service could do the per-actor exchange and hand AgentGateway the credentials for each request. That needs a service in the path; gateway federation does the exchange in the gateway.

**RFC 8693 token exchange in Substrate.** Substrate main adds a `tokenExchange` source for `replaceHeaders` ([agent-substrate/substrate#3334](https://github.com/agent-substrate/substrate/pull/3334), merged 2026-12-02, after v1.0.1). The gateway mints an actor JWT for an external STS, exchanges it, caches the result per actor, and injects the access token. AgentGateway implemented it natively on 2026-12-07 ([agentgateway#4676](https://github.com/agentgateway/agentgateway/pull/4676)); a plugin (`credprovider-token-exchange`) also does it for GCP, verified on GKE. AWS STS isn't an RFC 8693 endpoint, and AWS needs signing, not a bearer token, so `tokenExchange` can't do AWS as it stands. It is the closest model for gateway federation's exchange: the same minting and per-actor caching, plus a signing step. It also shows the design maintainers accepted: the endpoint named in the policy, the exchange done in the gateway.

**What this changes.** The configuration surface should follow #974 rather than a new AWS-specific Substrate field, so this plan doesn't propose one up front. Two AgentGateway changes are needed whichever way the configuration arrives: web identity with the actor's JWT, and S3 body handling. Phase 2 made both.

# Gateway federation

In gateway federation, Substrate's egress gateway (AgentGateway, in `atenet-egress`) does the AWS federation for the actor. It exchanges the actor's JWT for AWS credentials and signs each S3 request with them. The actor holds only placeholder keys.

It works end to end on Substrate v1.0.1 with a patched AgentGateway (upstream `main` plus `patches/`). Walkthrough step 10 runs it. The README explains [broker federation](../README.md#broker-federation), the approach that works today with released versions. This page assumes you've read it. [aws-concepts.md](aws-concepts.md) defines the AWS pieces both approaches use. [gateway-federation-plan.md](gateway-federation-plan.md) has the status, the remaining phases, and the research behind them.

## Why

Broker federation works, but the actor ends up holding real AWS credentials:

- **They work wherever they're copied.** Walkthrough step 7 uses an actor's key, secret, and session token from CloudShell. An `aws:SourceIp` condition limits that to the cluster's egress address, but anything else behind that address can still use them.
- **They're in the actor's memory for up to an hour.** Snapshots capture them, so they survive suspend and resume (step 6).
- **The gateway can't see the S3 calls.** S3 is `tlsPassthrough` so the SDK's signature reaches AWS unchanged. The gateway logs connections, not requests.

Gateway federation keeps the AWS credentials, and the JWT, in the gateway. The actor never has anything worth copying, and the gateway sees and logs every S3 request with the actor that made it.

## How it works

![Gateway federation flow: the SDK signs with placeholder keys; the gateway removes that signature, mints the actor's JWT, exchanges it at STS for one-hour credentials it caches per actor, and signs the request with them](diagrams/gateway-federation-flow.svg)

1. **The actor's SDK signs with placeholder keys.** The ActorTemplate sets `AWS_ACCESS_KEY_ID=AKIAPLACEHOLDER00000`, a placeholder secret, and a placeholder session token. boto3 finds them first in its credential chain, so it never fetches credentials. It signs each request as usual, and the signature is worthless.
2. **The connection reaches the egress gateway.** It goes through `atunnel` as in broker federation, and the `worker-for-actor` certificate tells the gateway which actor it is.
3. **The egress policy's `https` rule for S3 makes the gateway terminate TLS.** Broker federation uses `tlsPassthrough` for S3 instead. With TLS terminated, the request matches the gateway's signing route, `aws-s3-signing`. The route keeps `substrateEgress`, so the actor is still authorized and its egress policy still applies. Then it removes the SDK's `authorization`, `x-amz-date`, and `x-amz-security-token` headers.
4. **The gateway gets credentials for this actor.** If it has none cached, or they expire within a minute, it mints an actor JWT for the actor through ate-api-server (`aud=sts.amazonaws.com`, `sub=actor/aws-fed/s3-signed-1`). It's the same kind of JWT the gateway adds to the broker request in broker federation. It passes the JWT to STS `AssumeRoleWithWebIdentity` with session name `aws-fed.s3-signed-1`. That call is unsigned, so the gateway needs no AWS identity of its own. STS checks the JWT exactly as it does for the broker and returns one-hour credentials. The gateway caches them per actor.
5. **The gateway signs and forwards.** It signs the request with the actor's credentials, over the payload hash the SDK declared (see change 2 below), and sends it to S3 over a new TLS connection.
6. **S3 applies the same policy as in broker federation.** The role's `${sub}` resource limits each actor's session to its own prefix.

What's the same as broker federation: the issuer, the OIDC provider, the actor role and its trust policy, and the per-actor prefixes. AWS-side setup from step 1 is reused unchanged. What's gone: the broker, the container credential provider, the placeholder `Authorization` header, and any AWS credential in the actor.

## What we built

### Actor and egress policy (configuration only)

- **`manifests/actor-template-signed.yaml.tmpl`:** ActorTemplate `s3-agent-signed`. Same image as `s3-agent`, with the three placeholder variables and no container credential variables.
- **`manifests/egress-policy-signed.yaml.tmpl`:** an `https` rule for `*.s3.us-west-2.amazonaws.com` and `s3.us-west-2.amazonaws.com`, with no effects. It has no STS rule: if STS were on a signing route, the actor could call `AssumeRole` through the gateway and read real credentials in the response.

### Egress gateway configuration (hand-edited)

The egress gateway's configuration is a static AgentGateway file in ConfigMap `atenet-egress-agentgateway-config`. The Substrate chart doesn't expose routes or backend auth, so `scripts/72-gateway-config.sh web-identity` edits the ConfigMap. It adds a copy of the HTTPS listener's catch-all route ahead of it, limited to the S3 hosts:

```yaml
name: aws-s3-signing
hostnames: ["*.s3.us-west-2.amazonaws.com", "s3.us-west-2.amazonaws.com"]
policies:
  substrateEgress: { ... }        # kept from the catch-all route
  requestHeaderModifier:
    remove: [authorization, x-amz-date, x-amz-security-token]
backends:
- dynamic: {}                     # the catch-all's backend
  policies:
    backendTLS: { ... }           # kept from the catch-all route
    backendAuth:
      aws:
        region: us-west-2
        serviceName: s3
        substrateWebIdentity:
          roleArn: arn:aws:iam::606469916935:role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev
          audiences: [sts.amazonaws.com]
```

The script validates the result with the image the gateway runs, then restarts the gateway. Running `kubectl ate install` again puts the shipped configuration back. The route holds no credentials, only the role. One role serves every actor, because the JWT's `sub` decides the session and the prefix. Making this a supported configuration is phase 3 of the plan.

### AgentGateway: two changes

Stock AgentGateway (v1.8.1, and `main`) already signs with SigV4 through `backendAuth: aws`, but it can't do gateway federation. The patch is one commit on `main` at `722c4f1bca` (`patches/0001-…`). It's committed on branch `aws-web-identity` in `~/rust/agentgateway-awsfed`, and `scripts/73-build-agentgateway.sh` builds it.

**Change 1: `substrateWebIdentity`, per-actor credentials.** Stock `backendAuth: aws` signs with the gateway's own AWS credentials, from explicit keys or the default provider chain, optionally followed by `AssumeRole`. It has no `AssumeRoleWithWebIdentity`, and the signer can't tell which actor a request belongs to. The patch:

- has `substrateEgress` put a JWT minter for the request's actor on the request. It uses the same ate-api-server client and JWT cache `substrateEgress` already uses for `replaceHeaders` (only the egress gateway may mint actor JWTs).
- adds `substrateWebIdentity { roleArn, audiences }` to `backendAuth: aws`. The signer mints the actor's JWT (15 minutes), calls `AssumeRoleWithWebIdentity`, and caches the credentials per actor and role until a minute before they expire. It names the session `<atespace>.<actor>`, as the broker does.

**Change 2: sign the payload hash the SDK declared.** Stock AgentGateway buffers the whole body, up to `maxBufferSize` (2 MiB by default), and signs its SHA-256. It leaves the client's `x-amz-content-sha256` header in place, though. Over HTTPS, boto3 declares `UNSIGNED-PAYLOAD` there by default, which wouldn't match the signature. Uploads over 2 MiB would be refused outright. The patch reads `x-amz-content-sha256` and signs that value as is: a SHA-256 digest, `UNSIGNED-PAYLOAD`, or `STREAMING-UNSIGNED-PAYLOAD-TRAILER`. The body then streams through without buffering. Chunk-signed uploads (`STREAMING-AWS4-HMAC-SHA256-PAYLOAD` and similar) chain a signature per chunk from the client's key, so the gateway refuses them. OpenShell's supervisor handles the payload the same way.

Step 9 tests what stock AgentGateway does without change 2. It hasn't run yet (see below).

The patch has unit tests for the session name, the declared hash, and parsing the new configuration. AgentGateway's existing AWS, Substrate, and auth tests pass with it.

## What we proved

Walkthrough step 10, run on 2026-12-07 on kind with Substrate v1.0.1 and the patched AgentGateway in `atenet-egress` and `atenet-router`:

| Test | Result | Step |
|---|---|---|
| The actor has only the placeholder key | `{"method":"env","accessKeyId":"AKIAPLACEHOLDER00000"}` | 9.7, 10.5 |
| Put, list, and get on its own prefix, default boto3 settings | all succeed | 10.5 |
| `s3-signed-2` reads `s3-signed-1`'s prefix | `AccessDenied`, naming session `aws-fed.s3-signed-2` | 10.6 |
| 5 MiB put, 2 × 5 MiB multipart upload | both succeed (over the stock 2 MiB buffer) | 10.7 |
| Payload signing on, `when_required` checksums | both succeed | 10.7 |
| Presigned URL | fails, `Only one auth mechanism allowed` | 10.8 |
| Actor without an egress policy | refused at DNS | 10.9 |
| Signed actor calls STS | can't connect: no STS rule | 10.9 |
| Suspend, then a request resumes the actor | works; nothing to carry over | 10.10 |
| Gateway log | every S3 request with its status and actor | 10.11 |
| A broker federation actor on the same gateway | keeps working (`/whoami` `aws-fed.s3-agent-1`) | |

Not yet captured: the CloudTrail rows for the gateway's exchanges (10.12). They need an AWS session. The expected result is one `AssumeRoleWithWebIdentity` per signed actor, from the cluster's egress address instead of the Lambda's.

## What doesn't work, and what's untested

- **Presigned URLs.** A presigned URL is for handing to someone who has no credentials, so the secret has to be in the client. S3 browser POST policies have the same problem.
- **Chunk-signed uploads.** The gateway refuses them. boto3 doesn't use them over HTTPS by default.
- **The configuration is hand-edited.** A reinstall removes the route. Phase 3 of the plan is about a supported surface.
- **Untested: an actor outside the trust policy** (step 5.4 for broker federation). The patch returns a failed exchange as a backend auth error, so the actor probably sees a gateway error instead of STS's `AccessDenied`.
- **Implementation notes for an upstream PR:** the AWS SDK in the gateway probes IMDS for a region the first time it loads its configuration (harmless, the region is set). `substrateEgress` clones its ate-api-server client into every request for the minter, which upstream would want lighter.

## Broker federation and gateway federation

| | Broker federation | Gateway federation |
|---|---|---|
| Who calls `AssumeRoleWithWebIdentity` | the broker (Lambda) | the egress gateway |
| Who signs S3 requests | the actor's SDK | the egress gateway |
| What the actor holds | AWS credentials, up to an hour | placeholder keys |
| A copied key works elsewhere | yes, unless locked to the egress address (step 7) | nothing to copy |
| Snapshots hold credentials | yes | no |
| Egress rule for S3 | `tlsPassthrough` | `https` (the gateway terminates TLS) |
| The gateway sees S3 requests | no | yes, with the actor |
| Presigned URLs | work | don't |
| AWS trust and per-actor prefixes | actor JWT, `sub`, `${sub}` | the same |
| STS sees exchanges from | the Lambda | the cluster's egress address |
| Extra components | the broker Lambda | none |
| Versions | Substrate v1.0.1, stock AgentGateway | Substrate v1.0.1, patched AgentGateway |

Both run side by side on the same gateway: each actor's egress policy picks one, through `tlsPassthrough` or `https` for S3.

## The shared-session experiment (step 9)

Step 9 isn't a third approach. It's an experiment that answers one question: can released AgentGateway sign S3 requests from an actor that holds only placeholders? It gives stock AgentGateway v1.8.1 one hour of credentials for one test role (`scripts/71-shared-session-role.sh`, then `scripts/72-gateway-config.sh shared-session`). Every actor's requests are then signed with that one session, so AWS can't tell the actors apart.

The run is still pending. It needs an AWS session to create the role and assume it. It shows whether stock AgentGateway works with boto3's defaults, which is the evidence for change 2.

## What's next

See [gateway-federation-plan.md](gateway-federation-plan.md):

- **Phase 3: a supported configuration surface.** It follows enterprise-kagent#974: a broad AWS signing policy over xDS for the S3 hosts, or a per-actor policy in the EgressPolicy.
- **Phase 4: hardening.** Deny STS calls in the role policy, map the trust-policy failure, and write the comparison up.
- **Upstream.** Propose the two AgentGateway changes as a PR on `main`.

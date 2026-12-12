# Substrate actor → AWS federation POC

An Agent Substrate Actor calls S3 with credentials AWS issued to that Actor's own identity. AWS verifies a JWT that Substrate minted for the Actor, through an IAM OIDC provider that trusts Substrate's issuer. Substrate runs on a local kind cluster; nothing in AWS can reach the cluster.

A [3½-minute video](demo/gateway-federation.mp4) shows gateway federation running end to end, recorded live from the gateway walkthrough (its steps were numbered 9.x then).

The POC shows two ways to do it, named after where the AWS token exchange happens:

| | Broker federation | Gateway federation |
|---|---|---|
| Who calls STS `AssumeRoleWithWebIdentity` | a small broker (Lambda) in AWS | Substrate's egress gateway (AgentGateway) |
| What the actor holds | real AWS credentials, valid for up to an hour | placeholder keys only |
| Who signs S3 requests | the actor's SDK | the egress gateway |
| What AWS sees per actor | its own session, with the JWT's `sub`; the broker names it `aws-fed.s3-agent-1` | the same; the gateway names it `aws-fed.s3-signed-1` |
| What it needs | Substrate v1.0.1 and AgentGateway as released | an AgentGateway patch (`patches/`) |
| Explained in | [docs/broker-federation.md](docs/broker-federation.md) | [docs/gateway-federation.md](docs/gateway-federation.md) |
| Walkthrough | [docs/walkthrough-broker.md](docs/walkthrough-broker.md): `./walkthrough.sh broker` | [docs/walkthrough-gateway.md](docs/walkthrough-gateway.md): `./walkthrough.sh gateway` |

Broker federation is how it can be done today. Gateway federation is the alternative this POC proves out: the actor never holds anything worth copying. Both use the same issuer, OIDC provider, role, and per-actor prefixes, and both can run side by side on the same gateway.

New to IAM federation? [docs/aws-concepts.md](docs/aws-concepts.md) explains the AWS pieces this POC uses, such as OIDC providers, `AssumeRoleWithWebIdentity`, SigV4, and CloudTrail, with real values from the walkthrough.

`./walkthrough.sh broker` and `./walkthrough.sh gateway` set the POC up and walk through one approach, one command at a time (see "Run it"). Both start with [docs/walkthrough.md](docs/walkthrough.md): the setup and the trust both approaches use. [docs/walkthrough-broker.md](docs/walkthrough-broker.md) and [docs/walkthrough-gateway.md](docs/walkthrough-gateway.md) have every command with a fuller explanation. [docs/plan.md](docs/plan.md) has the milestones, decisions, and problems found along the way, and [docs/gateway-federation-plan.md](docs/gateway-federation-plan.md) the status and remaining phases of gateway federation.

## Broker federation

![Credential flow: the SDK calls the broker with a placeholder; the gateway replaces it with the actor's JWT; the broker trades it with STS for one-hour credentials; S3 calls pass through and own-prefix allows only the actor's prefix](docs/diagrams/credential-flow.svg)

A small broker in AWS (a Lambda function URL) trades the actor's JWT for AWS credentials, and the actor's own SDK signs with them:

1. The actor's SDK finds no keys, so its container credential provider fetches credentials from the broker's URL, with `Authorization: placeholder`.
2. The egress gateway's `https` rule for the broker replaces the placeholder with the actor's JWT.
3. The broker passes the JWT to STS `AssumeRoleWithWebIdentity`, which checks it against Substrate's issuer and the role's trust policy, and returns one-hour credentials for that actor.
4. The SDK keeps the credentials in memory and signs its S3 requests with them. S3 passes through the gateway untouched (`tlsPassthrough`).
5. The role's `${sub}` policy limits each actor to its own prefix.

It works with released versions. Its cost is that the actor holds real AWS credentials for up to an hour, and they work wherever they're copied. [docs/broker-federation.md](docs/broker-federation.md) explains it in detail: the container credential provider with real requests, where the broker URL comes from, and the broker itself. Walkthrough steps 1 to 8 run it (`./walkthrough.sh broker`).

## Gateway federation

![Gateway federation flow: the SDK signs with placeholder keys; the gateway removes that signature, mints the actor's JWT, exchanges it at STS for one-hour credentials it caches per actor, and signs the request with them](docs/diagrams/gateway-federation-flow.svg)

There's no broker. The egress gateway, running AgentGateway with this POC's patch, exchanges the actor's JWT and signs the actor's S3 requests itself:

1. The actor's template has placeholder AWS keys, so its SDK signs S3 requests with worthless keys and never fetches credentials.
2. The actor's egress policy has an `https` rule for S3, so the gateway terminates TLS, and the request reaches the gateway's signing route.
3. The route removes the SDK's signature: `Authorization` (where the `Signature` is), `X-Amz-Date`, and `X-Amz-Security-Token`. It keeps `X-Amz-Content-SHA256`, which describes the body, and signs over it.
4. The gateway mints the actor's JWT and passes it to STS `AssumeRoleWithWebIdentity`, which checks it exactly as for the broker and returns credentials for that actor, for one hour by default. The gateway names the session `<atespace>.<name>`, or as the route's `sessionName` says, and AWS doesn't check the name ([details](docs/gateway-federation.md#how-the-gateway-names-each-actors-session)). It caches the credentials per actor.
5. The gateway signs the request with them and sends it to S3, where the same `${sub}` policy limits the actor to its own prefix.

The actor never holds anything worth copying, and the gateway logs every S3 request with the actor that made it. It doesn't work on stock AgentGateway 1.8.1: it needs [two changes in AgentGateway](docs/gateway-federation.md#what-agentgateway-needs-stock-v181-and-the-patch), in this POC's patch, plus a hand-edited gateway configuration. Presigned URLs stop working. [docs/gateway-federation.md](docs/gateway-federation.md) explains it in detail: the actor's template and policy, an S3 request captured before and after the gateway, the signing route, what the patch changes, and what we proved. The [gateway walkthrough](docs/walkthrough-gateway.md) runs it (`./walkthrough.sh gateway`). Its step 6 is an optional experiment with stock AgentGateway.

## Run it

Requirements: Docker, Go (to install kind v0.33 into `bin/`), kubectl, helm, the AWS CLI with a logged-in session, jq, curl, and gh. The region is `us-west-2`; override with `AWS_REGION`. Step 7 of the walkthrough also uses AWS CloudShell.

One script manages the POC and walks through it:

| Command | Does |
|---|---|
| `./walkthrough.sh status` | what is deployed and running, and what is missing |
| `./walkthrough.sh up` | create whatever is missing, then status (about 20 minutes from nothing, most of it CloudFront) |
| `./walkthrough.sh broker` | the broker federation walkthrough, one command at a time (`--list`, `--help`): setup, step 1 (the trust), then steps 2 to 8 |
| `./walkthrough.sh gateway` | the gateway federation walkthrough: setup, step 1, then steps 2 to 6 (6 is an optional experiment with stock AgentGateway) |
| `./walkthrough.sh broker 5-` | start at step 5 |
| `./walkthrough.sh gateway --yes` | run it unattended, skipping the long steps and the CloudShell ones (`--yes --all` runs the long ones too) |
| `./walkthrough.sh reset` | back to the starting point: stop the proxies, delete the actors, remove the source IP lock |
| `./walkthrough.sh down` | delete the kind cluster and both AWS stacks (`down kind`, `down aws`: one side; asks first) |
| `./walkthrough.sh proxy ACTOR...` | a local port to each actor, in the background |
| `./walkthrough.sh logs gateway\|broker\|signing` | broker calls in the egress gateway's log, the broker's own log, or the S3 requests the gateway signed |
| `./walkthrough.sh trail` | `AssumeRoleWithWebIdentity` in CloudTrail |

Each walkthrough command is shown before it runs, with what to look for. You can paste any of them into bash or zsh after `eval "$(scripts/env.sh)"`. `./walkthrough.sh check-doc` checks that the walkthrough docs have every command, word for word, under the same number.

What `walkthrough.sh up` calls, if you want the pieces:

| Script | Does |
|---|---|
| `scripts/00-check-prereqs.sh` | tools, Docker, AWS session; downloads `kubectl-ate` v1.0.1 and installs kind v0.33 into `bin/` |
| `scripts/10-aws-issuer.sh` | S3 + CloudFront stack for the public issuer (`aws/issuer.yaml`) |
| `scripts/20-kind-up.sh` | kind cluster `aws-fed` with the pod certificate feature gates |
| `scripts/30-install-substrate.sh` | RS256 JWT pool, then `kubectl ate install` with the issuer set |
| `scripts/40-publish-issuer.sh` | copies the discovery document and key set to the issuer bucket and checks them; rerun after a key rotation |
| `scripts/50-aws-federation.sh` | IAM OIDC provider, actor role, data bucket, and broker Lambda (`aws/federation.yaml.tmpl`, `broker/app.py`); `ALLOWED_SOURCE_CIDR` adds the source IP lock |
| `scripts/60-deploy-actor.sh` | builds the actor image, creates the WorkerPool, atespace, and an ActorTemplate: `s3-agent` (broker federation), or `s3-agent-signed` with `TEMPLATE=s3-agent-signed` (gateway federation); `REPLACE=1` recreates it |
| `scripts/70-agentgateway.sh` | sets the egress gateway's and router's AgentGateway to `AGW_IMAGE` (v1.8.1 by default; Substrate v1.0.1 ships v1.7.0) |
| `scripts/71-shared-session-role.sh` | the role for the gateway walkthrough's shared-session experiment (step 6) (`aws/shared-session-role.yaml`) |
| `scripts/72-gateway-config.sh off\|shared-session\|web-identity` | the egress gateway's S3 signing route: none, one shared session of the test role (gateway step 6), or each actor's web identity (gateway federation, gateway step 2, patched AgentGateway); validates before applying |
| `scripts/73-build-agentgateway.sh` | builds AgentGateway with the gateway federation patches (`patches/`) from a checkout (`AGW_SRC`) and pushes it to the kind registry |
| `scripts/90-teardown.sh` | deletes the cluster and the stacks (`kind` or `aws` for one side); `walkthrough.sh down` calls it |
| `scripts/env.sh` | prints the shell settings the walkthrough's commands use |
| `scripts/lib.sh` | shared names and helpers |

## Layout

| Path | What |
|---|---|
| `walkthrough.sh` | status, setup, reset, teardown, and the walkthrough |
| `docs/` | each approach in detail, AWS concepts, the walkthrough, the gateway federation plan, the overall plan, and the diagrams (`docs/diagrams/`) |
| `scripts/` | setup and teardown, called by `walkthrough.sh` |
| `aws/` | CloudFormation templates |
| `broker/` | credentials broker for broker federation (Lambda) |
| `actor/` | demo actor image |
| `manifests/` | Substrate resources for the demo |
| `patches/` | AgentGateway patch for gateway federation: branch `aws-web-identity`, based on upstream `main` |
| `.state/` | generated config, fetched documents, proxy logs, the `ate-client` token (git-ignored) |

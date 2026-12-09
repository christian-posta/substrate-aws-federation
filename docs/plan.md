# Plan and progress

Goal: show an Agent Substrate Actor calling AWS (S3) with credentials that AWS issues to that Actor's own identity, through OIDC federation with Substrate's actor JWT issuer. Substrate runs on kind; AWS sits only on the trust side.

Milestones 1 to 6 build broker federation: a broker in AWS exchanges the actor's JWT, and the actor's SDK signs. Milestone 7 builds gateway federation: the egress gateway exchanges and signs, and the actor holds only placeholders.

## Milestones

- [x] **1. Cluster and Substrate.** kind cluster `aws-fed` with the pod certificate feature gates; Substrate v1.0.1 installed from the kagent Helm charts with `kubectl ate install`; RS256 actor JWT pool.
- [x] **2. Public issuer.** S3 + CloudFront stack; `ateApi.actorJWTIssuer` set to the CloudFront URL; discovery document and JWKS published and reachable from the internet.
- [x] **3. AWS federation.** IAM OIDC provider for the issuer, data bucket, IAM role with a trust policy on `sub` and per-actor S3 prefixes via `${<issuer>:sub}`, and the credentials broker as a Lambda function URL.
- [x] **4. Actor.** Python + boto3 image, ActorTemplate, EgressPolicy with an `https` rule for the broker (actor JWT injected into `Authorization`) and a `tlsPassthrough` rule for S3.
- [x] **5. Demo.** Two actors; each writes and reads its own prefix; actor 2 is denied actor 1's prefix. Also the failure cases (no egress policy, other atespace, forged JWT), credentials surviving suspend and resume, refresh after expiry, and CloudTrail showing the `AssumeRoleWithWebIdentity` subject. `./walkthrough.sh` runs it all; [walkthrough.md](walkthrough.md) explains each command.
- [x] **6. Hardening.** Optional `aws:SourceIp` condition on the role (`ALLOWED_SOURCE_CIDR`), so credentials that leave the actor don't work from elsewhere. Verified with a throwaway Lambda as the "elsewhere"; the walkthrough uses CloudShell.
- [ ] **7. Gateway federation.** The egress gateway exchanges each actor's JWT for AWS credentials and signs the actor's S3 requests, so the actor holds only placeholder keys. Explained in [gateway-federation.md](gateway-federation.md); status and remaining phases in [gateway-federation-plan.md](gateway-federation-plan.md). Broker federation stays as the baseline. Gateway federation works with a patched AgentGateway (walkthrough step 9). The stock AgentGateway experiment (step 10) confirmed the patch's payload change is needed. Phases 3 and 4 haven't started.

## Decisions

| Decision | Why |
|---|---|
| kind v0.33 (Kubernetes 1.37), not EKS | The charts need `ClusterTrustBundle`, `ClusterTrustBundleProjection`, `PodCertificateRequest`, and `certificates.k8s.io/v1beta1`, which EKS doesn't let you enable. kind also makes it obvious that AWS trusts the issuer, not the network. v0.33 is what v1.0.1 is tested with; on 1.35 nodes `kubectl ate proxy` fails because the v1.0.1 CLI sends the 1.37 PodCertificateRequest shape. The scripts install kind v0.33 into `bin/` instead of changing the system kind. |
| Substrate v1.0.1 via `kubectl ate install` | It is the kagent fork's tested Helm path (its `helm-e2e` workflow). It installs the four Helm releases from charts built into the v1.0.1 binary and creates the CA pools, database, and identity secrets the charts expect. `helm list` shows the releases. |
| Issuer on S3 + CloudFront | Public WebPKI certificate on a bare host (Substrate's issuer can't have a path), no domain needed, and no inbound path to the cluster. The cost: rerun `40-publish-issuer.sh` after key rotation. |
| RS256 signing key | Avoids depending on STS ES256 support. `kubectl ate install` only creates an ES256 pool when none exists, so we create the RS256 pool first. |
| Container-credentials broker | AWS APIs need SigV4 on every request, so the gateway can't inject a static header the way it can for a GCP bearer token. The SDK's `AWS_CONTAINER_CREDENTIALS_FULL_URI` provider gets credentials from the broker; the gateway swaps the placeholder `Authorization` header for the actor JWT; the broker calls `AssumeRoleWithWebIdentity`. The broker holds no AWS credentials. |
| Broker as a Lambda function URL | Public HTTPS with no cluster ingress. |
| `aws:SourceIp` off by default | The walkthrough shows leaked credentials working first, then locks them. The condition is left out entirely when `ALLOWED_SOURCE_CIDR` is empty, because `IpAddress` fails when the key is missing (for example, through a VPC endpoint). |
| 3600s role sessions | botocore refreshes container credentials once fewer than 15 minutes remain, so 900s sessions made it call the broker on every API call. |
| Diagrams: hand-written SVG in `docs/diagrams/` | Five at the start of walkthrough steps 1, 3, 5, 6, and 7, plus the container credential provider on ECS, EKS Pod Identity, and here (broker-federation.md): components and trust, the credential flow, which check stops each attempt, the key across suspend and refresh, and the source IP lock. Plain SVG renders on GitHub and in editors with no build step, and switches colors with `prefers-color-scheme`. Same approach as the AgentGateway credential broker demo; values shown come from the 2026-12-04 run. `gateway-federation-flow.svg` (README, step 9, and gateway-federation.md) is the gateway federation counterpart of the credential flow. `broker-url.png` and `request-rewrite.png` are rendered from their SVGs with `rsvg-convert -z 2`. |

## Known tradeoffs to state in the write-up

- The actor holds short-lived AWS credentials in memory, and full snapshots capture them until they expire. The actor never holds the JWT, so it can't get credentials for another actor.
- Gateway federation removes the credentials from the actor, but needs an AgentGateway patch and a hand-edited gateway configuration, and presigned URLs stop working. See [gateway-federation.md](gateway-federation.md).
- Substrate's issue for native AWS exchange is [agent-substrate/substrate#1661](https://github.com/agent-substrate/substrate/issues/1661).

## Gotchas found while building

- `kubectl ate install` (Helm chart default) leaves `atenetRouter.ingressAllowedSPIFFEIDs` empty, which denies all ingress. `kubectl ate proxy` needs `spiffe://cluster.local/ns/ate-system/sa/atenet-client` in it. Changing it on an existing install updates the ConfigMap but needs a router restart.
- `kubectl ate get egress-policy` exits 0 when the actor has no policy.
- A `tlsPassthrough` rule requires `ports`.
- boto3 reads `AWS_DEFAULT_REGION`, not `AWS_REGION`. With no region it calls the global `sts.amazonaws.com` and `<bucket>.s3.amazonaws.com`, and Substrate's DNS filter refuses those names because the policy only allows the regional ones.
- botocore's container credential provider ignores `AWS_CA_BUNDLE` and uses its bundled `cacert.pem`. The actor image links that file to Substrate's projected trust bundle so the SDK trusts the gateway's certificate for the broker.

- The SDK retries a failed credential fetch, so a refused actor shows up as three `denied` broker events and three CloudTrail events.
- `aws:SourceIp` only limits what the role's policy grants. `sts GetCallerIdentity` needs no permissions and still works with leaked credentials from anywhere.
- On kind, the allowed source address is the laptop's public address, shared by everything on that network.
- Without `--token-file`, every `kubectl ate` command warns that it acts as the shared `ate-client` identity. A token for that ServiceAccount with audience `api.ate-system.svc` (the `api` Service) is the same identity without the warning; `scripts/env.sh` mints one.
- After an image change or a restart, the old `atenet-egress` pod took about four minutes to finish terminating on kind, despite a 60-second grace period, and `rollout status` didn't always wait for it. S3 requests sent in that window failed with a closed connection. `rollout` in `scripts/lib.sh` waits for the old pods to be gone.
- A backgrounded shell function (`k ... &`, `ate ... &`) leaves `$!` pointing at a subshell, so killing it orphans the real process. The scripts start background `kubectl` and `kubectl-ate` processes directly.

## Log

- 2026-12-02: Project created. Confirmed kagent publishes charts and `kubectl-ate` binaries for v1.0.1; images are tagged `v1.0.1`.
- 2026-12-02: Milestones 1 through 4 working, and the core of 5: issuer at `https://d3l6degu2gkqs3.cloudfront.net`, broker issuing one session per actor, per-actor S3 prefixes enforced through `${<issuer>:sub}`, and the cross-actor reads and writes denied.
- 2026-12-02: Milestones 5 and 6. Credentials refreshed when an idle actor's session expired, and survived suspend and resume (same key, no broker call). CloudTrail shows `userName: actor/aws-fed/s3-agent-1` for each exchange. With the role locked to the laptop's /32, the same leaked credentials were denied from a Lambda and still worked from the actor. Added WALKTHROUGH.md, `env.sh`, and `80-reset-demo.sh`, and ran the walkthrough end to end in zsh.
- 2026-12-04: Replaced `70-demo.sh`, `80-reset-demo.sh`, and WALKTHROUGH.md with `./walkthrough.sh` (status, up, reset, down, proxy, logs, trail, and the walkthrough, one command at a time) and `docs/walkthrough.md`, in the style of the AgentGateway credential broker demo. `check-doc` keeps the two in step. Ran steps 0 through 8 unattended, step 7 with the lock.
- 2026-12-07: Added `docs/diagrams/` and embedded them in the walkthrough and README.
- 2026-12-07: Planned milestone 7 (gateway signing) after reading AgentGateway v1.7.0 and v1.8.1 and OpenShell's AWS design. Revised it after enterprise-kagent#974 and Substrate's RFC 8693 `tokenExchange`: the core work is web identity and S3 body handling in AgentGateway, and the configuration surface follows #974. Added the container credential provider explanation and diagrams to the README.
- 2026-12-07: AgentGateway v1.8.1 in the egress gateway and router; the broker walkthrough works on it. Phase 2 of gateway signing works end to end with a patch on AgentGateway `main` (`patches/`): actors with placeholder keys, the gateway exchanging each actor's JWT at `AssumeRoleWithWebIdentity`, per-actor sessions and prefixes, large and multipart uploads. Walkthrough steps 9 and 10. Phase 1's run waits for an AWS session.
- 2026-12-08: Named the two approaches broker federation and gateway federation. Added `docs/gateway-federation.md` (what it is, why, how it works, what we built and proved) with a flow diagram, and cut the plan down to status and phases as `docs/gateway-federation-plan.md`. Renamed the phase 1 pieces after what they test: `scripts/71-shared-session-role.sh`, `aws/shared-session-role.yaml`, and `scripts/72-gateway-config.sh shared-session`.
- 2026-12-08: Added `docs/aws-concepts.md`: the AWS pieces this POC uses (OIDC provider, role, trust conditions, policy variables, STS calls, SigV4, `X-Amz-Content-SHA256`, the SDK credential chain, S3, CloudTrail) and how each approach uses them.
- 2026-12-09: `docs/diagrams/broker-url.png` (rendered from `broker-url.svg` with `rsvg-convert -z 2`) shows where the broker URL comes from and the two resources it goes into. Docs use rendered diagrams, not text sketches.
- 2026-12-09: The README explains gateway federation in the same depth as broker federation: the steps, the actor's template and policy, an S3 request captured before and after the gateway (`docs/diagrams/request-rewrite.png`), the payload hashes boto3 declares, the signing route, and the patch. The captures showed boto3 1.44 uploads as `aws-chunked` with `STREAMING-UNSIGNED-PAYLOAD-TRAILER` by default, even with `payloadSigning`, and signs the empty body's hash on reads. Fixed the docs that said `UNSIGNED-PAYLOAD`, and steps 9.9 and 9.10 now add `checksum: when_required` so the SDK really declares the body's hash.
- 2026-12-09: The README is now a short, matching overview of each approach, linking to `docs/broker-federation.md` (new, from the README's old broker section) and `docs/gateway-federation.md` (now with the request captures and the signing route). Walkthrough step 9 is gateway federation and runs on its own after setup (`./walkthrough.sh gateway`); the stock AgentGateway experiment moved to step 10, is optional, uses step 9's actor, and ends by putting gateway federation back. `./walkthrough.sh broker` runs steps 1 to 8.
- 2026-12-09: Ran the restructured walkthrough unattended from a reset. Step 9 passed, and its CloudTrail rows show one exchange per actor from the cluster's address. Step 10 ran on stock v1.8.1: the default put fails with `SignatureDoesNotMatch`, the hashed put works, and the 5 MiB put hits the 2 MiB buffer, so phase 1 is done. The runs found three script bugs: a leftover placeholder had broken `scripts/72-gateway-config.sh` since the renaming, `status` misread the signing mode (yq's precedence differs from jq's), and the switching scripts didn't wait for the old egress pod.

# Walkthrough: actor → AWS federation

There are two walkthroughs, one per approach, and both start on this page. "Before you start" sets everything up, and step 1 shows the trust AWS has in Substrate's actor JWT issuer, which both approaches rely on. Then pick one:

- **[Broker federation](walkthrough-broker.md)**, steps 2 to 8 ([broker-federation.md](broker-federation.md)): how this can be done today. Two actors get AWS credentials for their own identities from a broker. The walkthrough then tries to break it, suspends and resumes the actors, locks the credentials to the egress address, and shows what AWS saw.
- **[Gateway federation](walkthrough-gateway.md)**, steps 2 to 6 ([gateway-federation.md](gateway-federation.md)): the egress gateway exchanges each actor's JWT and signs its S3 requests, so the actor holds no AWS credentials. Step 6 is an optional experiment with stock AgentGateway.

Neither walkthrough needs the other. `./walkthrough.sh broker` and `./walkthrough.sh gateway` run one, one command at a time, starting with "Before you start" and step 1; the step and command numbers on each page match what the script prints. For background, read the README first; [aws-concepts.md](aws-concepts.md) defines the AWS pieces.

The output in step 1 was captured on 2026-12-04. Your keys, UIDs, addresses, and timestamps will differ.

## Running it

| Command | Does |
|---|---|
| `aws sso login` | an AWS session; every command needs one |
| `./walkthrough.sh status` | what is deployed and running, and what is missing |
| `./walkthrough.sh up` | create whatever is missing (about 20 minutes from nothing, most of it CloudFront; seconds when all is up) |
| `./walkthrough.sh broker` | broker federation: "Before you start", step 1, then steps 2 to 8 |
| `./walkthrough.sh gateway` | gateway federation: "Before you start", step 1, then steps 2 to 6 |
| `./walkthrough.sh gateway --list` | a walkthrough's step numbers and titles |

To run only some steps, give their numbers after the walkthrough's name: `./walkthrough.sh broker 5` (just step 5), `./walkthrough.sh broker 6-` (step 6 to the end), `./walkthrough.sh gateway 2-4`, or `./walkthrough.sh broker 1,8`. In the broker walkthrough, steps 3 to 8 use the actors that step 2 creates. In the gateway walkthrough, step 2 sets up the gateway, step 3 creates the actors, and steps 4 to 6 use them. So after a reset, start at step 2 or earlier.

For each command the script prints its number and title, where it runs, the command itself, and what to look for. Then:

- **Enter** runs it, **s** skips it, **q** quits. Ctrl-C stops the command that's running, not the walkthrough.
- `--yes` runs everything without stopping, except the commands marked ⏱ (long ones) and the CloudShell ones. `--yes --all` runs the long ones too.
- `--no-setup` skips "Before you start".

When you're done:

| Command | Does |
|---|---|
| `./walkthrough.sh reset` | stop the proxies, delete the walkthroughs' actors and the `aws-fed-other` atespace, empty the bucket's `actor/` and `gateway-signed/` prefixes, remove the source IP lock, remove the egress gateway's S3 signing route (it leaves the AgentGateway image as it is) |
| `./walkthrough.sh down` | delete the kind cluster and both AWS stacks; `down kind` or `down aws` deletes one side (asks first) |

`reset` is also the way back to a clean starting point. Both walkthroughs create actors with fixed names, so a second run needs a reset first; "Before you start" does one.

### Where the commands run

- **[laptop]** commands run on your machine, from the repo root.
- **[in CloudShell]** commands run in [AWS CloudShell](https://us-west-2.console.aws.amazon.com/cloudshell/home?region=us-west-2), which has its own public address. Broker step 7 needs a second place to try leaked credentials from; on kind, the actors' egress address is your laptop's. The script only shows these commands.

### Running the commands yourself

Every laptop command can be pasted into bash or zsh after:

```bash
eval "$(scripts/env.sh)"
```

That sets `$ISSUER`, `$BROKER_URL`, `$BROKER_HOST`, `$BROKER_FN`, `$BUCKET`, `$ROLE_NAME`, `$OIDC_PROVIDER_ARN`, and `$AWS_REGION` from the stacks, and defines `ate` as `bin/kubectl-ate --context kind-aws-fed`. `ate` acts as the install's shared `ate-client` ServiceAccount, which is what `kubectl ate` falls back to anyway; `env.sh` mints that account's token and passes it with `--token-file`, so the CLI doesn't warn about the shared identity on every command.

The helpers in `walkthrough.sh`:

| Helper | Does |
|---|---|
| `./walkthrough.sh proxy ACTOR...` | `kubectl ate proxy actor` in the background, one local port per actor: `s3-agent-1` → 18081, `s3-agent-2` → 18082, `s3-agent-3` → 18083, `intruder-1` (atespace `aws-fed-other`) → 18084, `s3-signed-1` → 18085, `s3-signed-2` → 18086, `s3-signed-3` → 18087. Runs until `reset`. |
| `./walkthrough.sh logs gateway [MIN]` | broker requests in the egress gateway's log, one line each: time, status, atespace/actor, actor UID |
| `./walkthrough.sh logs broker [MIN]` | the broker's `issued` and `denied` events from CloudWatch Logs |
| `./walkthrough.sh logs signing [MIN]` | S3 requests the egress gateway signed (the gateway walkthrough): time, status, method, path, atespace/actor |
| `./walkthrough.sh trail [MIN]` | `AssumeRoleWithWebIdentity` events for this issuer in CloudTrail |

The actor's API, on each proxy port:

| Route | Does |
|---|---|
| `GET /whoami` | `sts:GetCallerIdentity` with the SDK's credentials |
| `GET /creds` | the SDK's credentials: method, access key id, expiration; `?reveal=true` adds the secret and the session token |
| `POST /put`, `/get`, `/list` | S3 `PutObject`, `GetObject`, `ListObjectsV2` in the data bucket, from a JSON body (`key`, `body`, `prefix`). `/put` also takes `size` (that many bytes) instead of `body`. |
| `POST /multipart` | a multipart upload: `parts` parts (default 2) of `partSize` bytes (default 5 MiB) |
| `POST /presign` | presigns a `GetObject` URL for `key` with the SDK's credentials, then fetches it |

The S3 routes take two optional fields that change what the SDK declares in `x-amz-content-sha256`: `payloadSigning` (`true`: sign the body's SHA-256) and `checksum` (`when_supported`, the SDK's default, or `when_required`). With the default checksum, boto3 uploads as `aws-chunked` with a CRC32 trailer and declares `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, even with `payloadSigning`. `checksum: when_required` alone gives `UNSIGNED-PAYLOAD`, and both together give the body's SHA-256. [gateway-federation.md](gateway-federation.md#the-request-before-and-after-the-gateway) has a table.

## Before you start

`./walkthrough.sh up` checks every piece and runs the setup script for anything missing, in order: `scripts/00-check-prereqs.sh` (tools), `10-aws-issuer.sh` (S3 + CloudFront), `20-kind-up.sh`, `30-install-substrate.sh`, `40-publish-issuer.sh`, `50-aws-federation.sh`, `60-deploy-actor.sh`, and `70-agentgateway.sh` (AgentGateway v1.8.1 in place of the v1.7.0 Substrate ships). Then `./walkthrough.sh reset` clears what an earlier run left. Look for ✓ on every line, then `Ready.`, and `actors: none`, `proxies: none`, `source IP lock: none`.

## Step 1: The trust: AWS trusts Substrate's actor JWT issuer

AWS trusts one thing about the cluster: the issuer of its actor JWTs. `ate-idp-server` publishes the issuer's discovery document and key set; a CloudFront copy makes them public. An IAM OIDC provider names that issuer, and one IAM role trusts it for any actor in atespace `aws-fed`. Nothing in AWS can reach the cluster.

![Components and trust: the gateway gets actor JWTs from ate-api-server; ate-idp-server's public keys are copied to an S3 + CloudFront issuer that STS reads; the broker passes the JWT to STS](diagrams/components.svg)

### 1.1 The issuer's discovery document, from CloudFront

**[laptop]**

```bash
curl -s "$ISSUER/.well-known/openid-configuration" | jq '{issuer, jwks_uri, id_token_signing_alg_values_supported}'
```

```json
{
  "issuer": "https://d3l6degu2gkqs3.cloudfront.net",
  "jwks_uri": "https://d3l6degu2gkqs3.cloudfront.net/openid/v1/jwks",
  "id_token_signing_alg_values_supported": ["RS256"]
}
```

Look for: `issuer` is the CloudFront URL. It's the value of `ateApi.actorJWTIssuer` in the install, so every actor JWT carries it as `iss`. `RS256` is the key `scripts/30-install-substrate.sh` created before the install (`kubectl ate install` would otherwise create an ES256 key).

### 1.2 The key AWS sees, and the key the cluster signs with

**[laptop]**

```bash
echo "CloudFront: $(curl -s "$ISSUER/openid/v1/jwks" | jq -r '.keys[] | "\(.kid) \(.alg)"')"
kubectl --context kind-aws-fed -n ate-system port-forward svc/idp 18444:443 >/dev/null & sleep 2
echo "cluster:    $(curl -sk https://localhost:18444/openid/v1/jwks | jq -r '.keys[] | "\(.kid) \(.alg)"')"; kill $!
```

```
CloudFront: THGEo4HELynUf1mkb12s6yMmlTH76TP8CevW_ZLCmtM RS256
cluster:    THGEo4HELynUf1mkb12s6yMmlTH76TP8CevW_ZLCmtM RS256
```

Look for: the same `kid` on both lines. The CloudFront copy is static: after a key rotation or a new cluster the two differ, STS can't verify new JWTs, and `scripts/40-publish-issuer.sh` publishes again. `./walkthrough.sh status` checks this.

### 1.3 The IAM OIDC provider for that issuer

**[laptop]**

```bash
aws iam get-open-id-connect-provider --open-id-connect-provider-arn "$OIDC_PROVIDER_ARN" --query '{url:Url,audiences:ClientIDList}'
```

Look for: `url` is the CloudFront host, and `audiences` is `sts.amazonaws.com`. That's the `aud` the egress gateway puts in the actor JWTs it mints: for the broker in broker federation (broker step 2.3), and for its own exchange in gateway federation (gateway step 2.4). STS checks the JWT's signature against the provider's key set, fetched from CloudFront, which has a public certificate.

### 1.4 Who may assume the actor role

**[laptop]**

```bash
aws iam get-role --role-name "$ROLE_NAME" --query 'Role.AssumeRolePolicyDocument.Statement[0].{principal:Principal.Federated,action:Action,condition:Condition}'
```

```json
{
  "principal": "arn:aws:iam::606469916935:oidc-provider/d3l6degu2gkqs3.cloudfront.net",
  "action": "sts:AssumeRoleWithWebIdentity",
  "condition": {
    "StringEquals": { "d3l6degu2gkqs3.cloudfront.net:aud": "sts.amazonaws.com" },
    "StringLike": { "d3l6degu2gkqs3.cloudfront.net:sub": "actor/aws-fed/*" }
  }
}
```

Look for: only `sts:AssumeRoleWithWebIdentity`, only through that provider, only with that audience, and only for a `sub` matching `actor/aws-fed/*`. Substrate sets `sub` to `actor/<atespace>/<name>`, so any actor in atespace `aws-fed` qualifies and no other does (broker step 5.4).

### 1.5 What the role allows: one prefix per actor

**[laptop]**

```bash
aws iam get-role-policy --role-name "$ROLE_NAME" --policy-name own-prefix --query 'PolicyDocument.Statement[].{sid:Sid,action:Action,resource:Resource,condition:Condition}'
```

Look for: the object statement's resource ends in `/${d3l6degu2gkqs3.cloudfront.net:sub}/*`, and the list statement allows only `s3:prefix` like `${…:sub}/*`. AWS fills in the session's `sub` when it evaluates the policy, so every actor shares the role and each reaches only `actor/aws-fed/<its name>/`. No `IpAddress` condition yet: broker step 7 adds one.

In the AWS console (us-west-2):
- **IAM → Identity providers → `<host>.cloudfront.net`**: the audience `sts.amazonaws.com`.
- **IAM → Roles → `substrate-aws-fed-federation-ActorRole-…`**: Trust relationships (the `sub` condition) and Permissions (`own-prefix`).

## Next

- [Broker federation](walkthrough-broker.md#step-2-two-actors-from-one-template-each-with-an-egress-policy): `./walkthrough.sh broker 2-`
- [Gateway federation](walkthrough-gateway.md#step-2-patch-the-egress-gateway-to-sign-with-each-actors-web-identity): `./walkthrough.sh gateway 2-`

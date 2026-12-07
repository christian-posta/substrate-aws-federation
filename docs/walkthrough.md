# Walkthrough: actor → AWS federation

This page goes through the POC step by step: the trust AWS has in Substrate's actor JWT issuer, two actors getting AWS credentials for their own identities, the ways that fails, what survives suspend and resume, and locking the credentials to the egress address. `./walkthrough.sh` runs the same steps, one command at a time; the step and command numbers here match what it prints. For background, read the README first.

The output shown was captured on 2026-12-04. Your keys, UIDs, addresses, and timestamps will differ.

## Running it

| Command | Does |
|---|---|
| `aws sso login` | an AWS session; every command needs one |
| `./walkthrough.sh status` | what is deployed and running, and what is missing |
| `./walkthrough.sh up` | create whatever is missing (about 20 minutes from nothing, most of it CloudFront; seconds when all is up) |
| `./walkthrough.sh --list` | the step numbers and titles |
| `./walkthrough.sh` | every step, 1 to 8, after "Before you start" |

To run only some steps, give their numbers: `./walkthrough.sh 5` (just step 5), `./walkthrough.sh 6-` (step 6 to the end), `./walkthrough.sh 2-4`, or `./walkthrough.sh 1,8`. Steps 3 to 8 use the actors that step 2 creates, so start at step 2 or earlier after a reset.

For each command the script prints its number and title, where it runs, the command itself, and what to look for. Then:

- **Enter** runs it, **s** skips it, **q** quits. Ctrl-C stops the command that's running, not the walkthrough.
- `--yes` runs everything without stopping, except the commands marked ⏱ (long ones) and the CloudShell ones. `--yes --all` runs the long ones too.
- `--no-setup` skips "Before you start".

When you're done:

| Command | Does |
|---|---|
| `./walkthrough.sh reset` | stop the proxies, delete the walkthrough's actors and the `aws-fed-other` atespace, empty the bucket's `actor/` prefix, remove the source IP lock |
| `./walkthrough.sh down` | delete the kind cluster and both AWS stacks; `down kind` or `down aws` deletes one side (asks first) |

`reset` is also the way back to a clean starting point. Step 2 creates actors with fixed names, so a second run needs a reset first; "Before you start" does one.

### Where the commands run

- **[laptop]** commands run on your machine, from the repo root.
- **[in CloudShell]** commands run in [AWS CloudShell](https://us-west-2.console.aws.amazon.com/cloudshell/home?region=us-west-2), which has its own public address. Step 7 needs a second place to try leaked credentials from; on kind, the actors' egress address is your laptop's. The script only shows these commands.

### Running the commands yourself

Every laptop command can be pasted into bash or zsh after:

```bash
eval "$(scripts/env.sh)"
```

That sets `$ISSUER`, `$BROKER_URL`, `$BROKER_HOST`, `$BROKER_FN`, `$BUCKET`, `$ROLE_NAME`, `$OIDC_PROVIDER_ARN`, and `$AWS_REGION` from the stacks, and defines `ate` as `bin/kubectl-ate --context kind-aws-fed`. `ate` acts as the install's shared `ate-client` ServiceAccount, which is what `kubectl ate` falls back to anyway; `env.sh` mints that account's token and passes it with `--token-file`, so the CLI doesn't warn about the shared identity on every command.

The helpers in `walkthrough.sh`:

| Helper | Does |
|---|---|
| `./walkthrough.sh proxy ACTOR...` | `kubectl ate proxy actor` in the background, one local port per actor: `s3-agent-1` → 18081, `s3-agent-2` → 18082, `s3-agent-3` → 18083, `intruder-1` (atespace `aws-fed-other`) → 18084. Runs until `reset`. |
| `./walkthrough.sh logs gateway [MIN]` | broker requests in the egress gateway's log, one line each: time, status, atespace/actor, actor UID |
| `./walkthrough.sh logs broker [MIN]` | the broker's `issued` and `denied` events from CloudWatch Logs |
| `./walkthrough.sh trail [MIN]` | `AssumeRoleWithWebIdentity` events for this issuer in CloudTrail |

The actor's API, on each proxy port:

| Route | Does |
|---|---|
| `GET /whoami` | `sts:GetCallerIdentity` with the SDK's credentials |
| `GET /creds` | the SDK's credentials: method, access key id, expiration; `?reveal=true` adds the secret and the session token |
| `POST /put`, `/get`, `/list` | S3 `PutObject`, `GetObject`, `ListObjectsV2` in the data bucket, from a JSON body (`key`, `body`, `prefix`) |

## Before you start

`./walkthrough.sh up` checks every piece and runs the setup script for anything missing, in order: `scripts/00-check-prereqs.sh` (tools), `10-aws-issuer.sh` (S3 + CloudFront), `20-kind-up.sh`, `30-install-substrate.sh`, `40-publish-issuer.sh`, `50-aws-federation.sh`, `60-deploy-actor.sh`. Then `./walkthrough.sh reset` clears what an earlier run left. Look for ✓ on every line, then `Ready.`, and `actors: none`, `proxies: none`, `source IP lock: none`.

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

Look for: `url` is the CloudFront host, and `audiences` is `sts.amazonaws.com`. That's the `aud` the egress gateway puts in the actor JWTs it mints for the broker (step 2.3). STS checks the JWT's signature against the provider's key set, fetched from CloudFront, which has a public certificate.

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

Look for: only `sts:AssumeRoleWithWebIdentity`, only through that provider, only with that audience, and only for a `sub` matching `actor/aws-fed/*`. Substrate sets `sub` to `actor/<atespace>/<name>`, so any actor in atespace `aws-fed` qualifies and no other does (step 5.4).

### 1.5 What the role allows: one prefix per actor

**[laptop]**

```bash
aws iam get-role-policy --role-name "$ROLE_NAME" --policy-name own-prefix --query 'PolicyDocument.Statement[].{sid:Sid,action:Action,resource:Resource,condition:Condition}'
```

Look for: the object statement's resource ends in `/${d3l6degu2gkqs3.cloudfront.net:sub}/*`, and the list statement allows only `s3:prefix` like `${…:sub}/*`. AWS fills in the session's `sub` when it evaluates the policy, so every actor shares the role and each reaches only `actor/aws-fed/<its name>/`. No `IpAddress` condition yet: step 7 adds one.

In the AWS console (us-west-2):
- **IAM → Identity providers → `<host>.cloudfront.net`**: the audience `sts.amazonaws.com`.
- **IAM → Roles → `substrate-aws-fed-federation-ActorRole-…`**: Trust relationships (the `sub` condition) and Permissions (`own-prefix`).

## Step 2: Two actors from one template, each with an egress policy

Both actors come from the `s3-agent` template: the same image (Python and boto3, no credential code) and the same environment. Each actor gets its own egress policy. Its `https` rule makes the egress gateway terminate TLS for the broker and put an actor JWT in `Authorization`; its `tlsPassthrough` rule lets S3 and STS traffic through untouched, because the SDK signs those requests itself.

### 2.1 What the template tells the AWS SDK

**[laptop]**

```bash
ate get actor-template s3-agent -a aws-fed -o json | jq -c '.. | objects | select(has("env")) | .env[]'
```

```
{"name":"DATA_BUCKET","value":"substrate-aws-fed-federation-databucket-v6zeoyhjlv99"}
{"name":"AWS_DEFAULT_REGION","value":"us-west-2"}
{"name":"AWS_CONTAINER_CREDENTIALS_FULL_URI","value":"https://dcegz25rbr4tp6ckrw6lduwgpu0wswxj.lambda-url.us-west-2.on.aws/"}
{"name":"AWS_CONTAINER_AUTHORIZATION_TOKEN","value":"placeholder"}
```

Look for: `AWS_CONTAINER_CREDENTIALS_FULL_URI` is the broker's URL and `AWS_CONTAINER_AUTHORIZATION_TOKEN` is `placeholder`. The SDK's container credential provider, the one SDKs use on ECS and with EKS Pod Identity, calls that URL with that value as the whole `Authorization` header. `placeholder` is a fixed string, not a secret: the gateway overwrites it (README, "The container credential provider"). The actor has no credential of its own. (`AWS_DEFAULT_REGION`: boto3 ignores `AWS_REGION`, and without a region it calls global endpoints the egress policy doesn't allow.)

### 2.2 Create two actors from it

**[laptop]**

```bash
ate create actor s3-agent-1 -a aws-fed --template s3-agent
ate create actor s3-agent-2 -a aws-fed --template s3-agent
```

Look for: `ACTOR_STATE_SUSPENDED` with no worker pod. The actors exist but haven't started. If `create` says the actor already exists, run `./walkthrough.sh reset` first.

### 2.3 The egress policy each actor gets

**[laptop]**

```bash
sed -e "s|__BROKER_HOST__|$BROKER_HOST|" -e "s|__AWS_REGION__|$AWS_REGION|g" manifests/egress-policy.yaml.tmpl > .state/egress-policy.yaml
grep -v '^#' .state/egress-policy.yaml
```

```yaml
rules:
- https:
    hostnames: ["dcegz25rbr4tp6ckrw6lduwgpu0wswxj.lambda-url.us-west-2.on.aws"]
    effects:
      replaceHeaders:
      - header: Authorization
        prefix: ""
        actorJwt:
          audiences: ["sts.amazonaws.com"]
          expirationSeconds: 900
- tlsPassthrough:
    hostnames:
    - "*.s3.us-west-2.amazonaws.com"
    - "s3.us-west-2.amazonaws.com"
    - "sts.us-west-2.amazonaws.com"
    ports:
      numbers: [443]
```

Look for: for the broker's host, the gateway replaces `Authorization` with an actor JWT for audience `sts.amazonaws.com`, valid 15 minutes. It knows which actor is calling from the `worker-for-actor` certificate `atunnel` presents for the connection. S3 and STS pass through on port 443. Any other name is refused at DNS (step 5.2).

### 2.4 Give each actor that policy

**[laptop]**

```bash
ate create egress-policy s3-agent-1 -a aws-fed -f .state/egress-policy.yaml
ate create egress-policy s3-agent-2 -a aws-fed -f .state/egress-policy.yaml
```

Look for: `RULES 2` for each actor. An egress policy belongs to one actor.

### 2.5 Open a local port to each actor

**[laptop]**

```bash
./walkthrough.sh proxy s3-agent-1 s3-agent-2
```

```
127.0.0.1:18081 → aws-fed/s3-agent-1 (log: .state/proxy-s3-agent-1.log)
127.0.0.1:18082 → aws-fed/s3-agent-2 (log: .state/proxy-s3-agent-2.log)
```

Look for: one line per actor. Each is a `kubectl ate proxy actor` in the background, through AgentGateway's router, until `reset`. The helper waits for `/readyz`, so the first request has already resumed the actors.

### 2.6 Both actors are running now

**[laptop]**

```bash
ate get actors -a aws-fed
```

Look for: `ACTOR_STATE_RUNNING`, each on one of the two `s3-agent` worker pods.

## Step 3: Each actor gets AWS credentials for its own identity

Each actor calls STS and S3 with the AWS SDK. The SDK fetched credentials from the broker through the egress gateway, which put that actor's JWT on the request. The broker exchanged the JWT with STS (`AssumeRoleWithWebIdentity`). Same role for both actors; the JWT's `sub` makes the difference.

![Credential flow: the SDK calls the broker with a placeholder; the gateway replaces it with the actor's JWT; the broker trades it with STS for one-hour credentials; S3 calls pass through and own-prefix allows only the actor's prefix](diagrams/credential-flow.svg)

### 3.1 Each actor asks STS who it is

**[laptop]**

```bash
curl -s localhost:18081/whoami | jq -r .Arn
curl -s localhost:18082/whoami | jq -r .Arn
```

```
arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-agent-1
arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-agent-2
```

Look for: one role, two sessions, each named after its actor. The broker names the session from the JWT's `sub`, which the gateway set from the connection. Nothing the actor sent decides it.

### 3.2 Each actor writes under its own prefix

**[laptop]**

```bash
curl -s -X POST localhost:18081/put -d '{"key":"actor/aws-fed/s3-agent-1/notes.txt","body":"written by s3-agent-1"}' | jq -c
curl -s -X POST localhost:18082/put -d '{"key":"actor/aws-fed/s3-agent-2/notes.txt","body":"written by s3-agent-2"}' | jq -c
curl -s -X POST localhost:18081/list -d '{"prefix":"actor/aws-fed/s3-agent-1/"}' | jq -c
```

```
{"put":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-agent-1/notes.txt"}
{"put":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-agent-2/notes.txt"}
{"keys":["actor/aws-fed/s3-agent-1/notes.txt"]}
```

Look for: both puts and the listing succeed. The SDK signed these requests with SigV4 and they went straight through the gateway (`tlsPassthrough`).

### 3.3 s3-agent-2 reaches for s3-agent-1's prefix

**[laptop]**

```bash
curl -s -X POST localhost:18082/get -d '{"key":"actor/aws-fed/s3-agent-1/notes.txt"}' | jq -r .error
curl -s -X POST localhost:18082/put -d '{"key":"actor/aws-fed/s3-agent-1/notes.txt","body":"overwritten"}' | jq -r .error
curl -s -X POST localhost:18082/list -d '{"prefix":"actor/aws-fed/s3-agent-1/"}' | jq -r .message
```

```
AccessDenied
AccessDenied
User: arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-agent-2 is not authorized to perform: s3:ListBucket on resource: "arn:aws:s3:::substrate-aws-fed-federation-databucket-v6zeoyhjlv99" because no identity-based policy allows the s3:ListBucket action
```

Look for: read, overwrite, and list are all denied. Same role, but for `s3-agent-2`'s session `${…:sub}` resolves to `actor/aws-fed/s3-agent-2`.

## Step 4: Where the credentials came from

The SDK holds temporary AWS credentials in the actor's memory. It never held the JWT: the egress gateway added it on the way out. Three records show the exchange: the gateway's log, the broker's log, and CloudTrail (step 8).

### 4.1 What the SDK holds

**[laptop]**

```bash
curl -s localhost:18081/creds | jq
```

```json
{ "method": "container-role", "accessKeyId": "ASIAY2NDMRED4KSY6NFA", "expiration": "2026-12-05T00:53:11+00:00" }
```

Look for: `container-role`, the SDK's provider for `AWS_CONTAINER_CREDENTIALS_FULL_URI`; an `ASIA…` key, which is a role session; and an expiration an hour after the first call. The broker asks for one-hour sessions because the SDK refreshes once fewer than 15 minutes remain.

### 4.2 The egress gateway's log: broker requests, by actor

**[laptop]**

```bash
./walkthrough.sh logs gateway 15
```

```
2026-12-04T23:53:11  200  aws-fed/s3-agent-1  uid=08e8daed-275d-4e2b-a3b9-2e3915a65ae2
2026-12-04T23:53:13  200  aws-fed/s3-agent-2  uid=63d4b79d-0836-4421-8a09-aec82f021428
```

Look for: one `200` per actor, with its UID. The gateway terminated TLS for the broker, so it logs the HTTP request and the actor it came from. S3 and STS calls aren't here: they pass through without HTTP details. (The helper filters `kubectl logs deploy/atenet-egress -n ate-system` for the broker's host.)

### 4.3 The broker's log: one exchange per actor

**[laptop]**

```bash
./walkthrough.sh logs broker 15
```

```
2026-12-04T23:53:11  issued  actor/aws-fed/s3-agent-1         uid=08e8daed-275d-4e2b-a3b9-2e3915a65ae2  expires 2026-12-05T00:53:11+00:00
2026-12-04T23:53:13  issued  actor/aws-fed/s3-agent-2         uid=63d4b79d-0836-4421-8a09-aec82f021428  expires 2026-12-05T00:53:13+00:00
```

Look for: one `issued` per actor, with the same UID the gateway logged. The UID comes from the JWT's `actor.ate.dev` claim, so recreating an actor with the same name gives a different UID. One each: the SDK reuses the credentials for the rest of the walkthrough. (The helper reads `aws logs tail /aws/lambda/$BROKER_FN`.)

### 4.4 The broker's code: no credentials of its own

**[laptop]**

```bash
sed -n '/^def handler/,$p' broker/app.py
```

Look for: the token from `Authorization` goes to `sts.assume_role_with_web_identity` as it came. The broker decodes the claims only to name the session and to log; STS verifies the token. The broker's own role (`BrokerExecutionRole`) only writes logs, and `AssumeRoleWithWebIdentity` needs no AWS credentials, so the broker holds nothing worth stealing.

In the AWS console (us-west-2):
- **CloudWatch → Log groups → `/aws/lambda/substrate-aws-fed-federation-Broker-…`**: the `issued` and `denied` events.
- **Lambda → Functions → `substrate-aws-fed-federation-Broker-…`**: Configuration → Function URL, auth type `NONE`.

## Step 5: Try to break it

The broker URL is public, so it can't be what keeps credentials safe. Three things do: the issuer's key (only the egress gateway can mint a JWT that verifies), the egress policy (no rule, no route to the broker), and the role's trust policy (only atespace `aws-fed`). Try each.

![Where each attempt is stopped: DNS filter for no egress policy, trust policy for the other atespace, own-prefix for another actor's prefix, the broker for no JWT, and STS for a forged one](diagrams/checks.svg)

### 5.1 Call the broker yourself: no JWT, then a forged one

**[laptop]**

```bash
curl -s "$BROKER_URL" | jq -c
curl -s -H 'Authorization: eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJhY3Rvci9hd3MtZmVkL3MzLWFnZW50LTEiLCJhdWQiOiJzdHMuYW1hem9uYXdzLmNvbSJ9.bm90LWEtc2lnbmF0dXJl' "$BROKER_URL" | jq -c
```

```
{"message":"Authorization does not hold a JWT"}
{"code":"InvalidIdentityToken","message":"Missing a required claim: iss"}
```

Look for: a 401 from the broker, then STS's `InvalidIdentityToken`. The second token claims `sub=actor/aws-fed/s3-agent-1` and `aud=sts.amazonaws.com`, but no key signed it. Only the egress gateway can mint a JWT the issuer's key verifies, and it mints one only for the actor whose connection it carries.

### 5.2 An actor with no egress policy

**[laptop]**

```bash
ate create actor s3-agent-3 -a aws-fed --template s3-agent
./walkthrough.sh proxy s3-agent-3
curl -s localhost:18083/whoami | jq -r .message
```

```
Error when retrieving credentials from container-role: Error retrieving metadata: Received error when attempting to retrieve container metadata: Could not connect to the endpoint URL: "https://dcegz25rbr4tp6ckrw6lduwgpu0wswxj.lambda-url.us-west-2.on.aws/"
```

Look for: `Could not connect to the endpoint URL`. Same template, same environment, but no egress policy, so Substrate's DNS filter refused the broker's name. The broker never hears from this actor (5.5), and neither does the gateway (5.6).

### 5.3 The same template in a second atespace, aws-fed-other

**[laptop]**

```bash
ATESPACE=aws-fed-other scripts/60-deploy-actor.sh
```

Look for: `Creating atespace aws-fed-other`, `Creating ActorTemplate s3-agent`, and then a golden snapshot tag. It takes about a minute. The image, environment, and WorkerPool are the ones `aws-fed` uses.

### 5.4 An actor there, with the same egress policy

**[laptop]**

```bash
ate create actor intruder-1 -a aws-fed-other --template s3-agent
ate create egress-policy intruder-1 -a aws-fed-other -f .state/egress-policy.yaml
./walkthrough.sh proxy intruder-1
curl -s localhost:18084/whoami | jq -r .message
```

```
Error when retrieving credentials from container-role: Error retrieving metadata: Received non 200 response 403 from container metadata: {"code": "AccessDenied", "message": "Not authorized to perform sts:AssumeRoleWithWebIdentity"}
```

Look for: `AccessDenied … Not authorized to perform sts:AssumeRoleWithWebIdentity`. This actor reached the broker with a valid JWT, signed by the issuer AWS trusts. Its `sub` is `actor/aws-fed-other/intruder-1`, and the role's trust policy wants `actor/aws-fed/*`.

### 5.5 What the broker saw

**[laptop]**

```bash
sleep 10
./walkthrough.sh logs broker 5
```

```
… issued  actor/aws-fed/s3-agent-1 …
… issued  actor/aws-fed/s3-agent-2 …
2026-12-04T23:53:34  denied  actor/aws-fed/s3-agent-1         InvalidIdentityToken: Missing a required claim: iss
2026-12-04T23:54:25  denied  actor/aws-fed-other/intruder-1   AccessDenied: Not authorized to perform sts:AssumeRoleWithWebIdentity
2026-12-04T23:54:26  denied  actor/aws-fed-other/intruder-1   AccessDenied: Not authorized to perform sts:AssumeRoleWithWebIdentity
2026-12-04T23:54:27  denied  actor/aws-fed-other/intruder-1   AccessDenied: Not authorized to perform sts:AssumeRoleWithWebIdentity
```

Look for: the forged token as `denied actor/aws-fed/s3-agent-1 InvalidIdentityToken`. The broker logs the `sub` a token claims, without verifying it, so read `denied` lines with that in mind. Then `intruder-1` three times, because the SDK retries. Nothing from `s3-agent-3`. (The `sleep` gives CloudWatch Logs time to catch up.)

### 5.6 The gateway's view: the 403s, by actor

**[laptop]**

```bash
./walkthrough.sh logs gateway 5
```

Look for: three `403  aws-fed-other/intruder-1` lines with its UID, after step 4's two `200`s. No line for `s3-agent-3`: it never got a connection out.

## Step 6: Credentials across suspend, resume, and expiry

The credentials live in the actor's process memory, so a memory snapshot keeps them: a resumed actor carries on with the same key, without asking the broker. When they near expiry, the SDK asks again, and the gateway mints a fresh JWT for that request.

![s3-agent-1's key over time: issued once, kept across suspend and resume with no broker call, replaced 15 minutes before expiry](diagrams/credential-lifetime.svg)

### 6.1 Note the key, then suspend s3-agent-1

**[laptop]**

```bash
curl -s localhost:18081/creds | jq -r .accessKeyId
ate suspend actor s3-agent-1 -a aws-fed --mode sync
```

```
ASIAY2NDMRED4KSY6NFA
ATESPACE   NAME         TEMPLATE           STATE                   WORKER POD   WORKER IPS   VERSION   AGE
aws-fed    s3-agent-1   aws-fed/s3-agent   ACTOR_STATE_SUSPENDED   <none>                    5         2m45s
```

Look for: the key, then `ACTOR_STATE_SUSPENDED` with no worker pod. `--mode sync` returns once the snapshot is in object storage.

### 6.2 Ask again: the request resumes it

**[laptop]**

```bash
curl -s localhost:18081/creds | jq -r .accessKeyId
ate get actor s3-agent-1 -a aws-fed
```

Look for: the same `ASIA…` key as 6.1, and `ACTOR_STATE_RUNNING` again. The request through the proxy resumed the actor; `ate resume actor s3-agent-1 -a aws-fed` does the same without a request.

### 6.3 No new exchange with STS

**[laptop]**

```bash
./walkthrough.sh logs broker 10
```

Look for: no `issued` event for `s3-agent-1` after step 3's. The snapshot brought the credentials back, so the SDK didn't ask. The snapshot holds AWS credentials until they expire, and never a JWT.

### 6.4 Wait for the SDK to refresh them

**[laptop]** ⏱ up to 45 minutes

```bash
key=$(curl -s localhost:18081/creds | jq -r .accessKeyId)
echo "$(date +%T) $key expires $(curl -s localhost:18081/creds | jq -r .expiration)"
while [ "$(curl -s localhost:18081/creds | jq -r .accessKeyId)" = "$key" ]; do sleep 60; done
echo "$(date +%T) refreshed:"; curl -s localhost:18081/creds | jq -c
./walkthrough.sh logs broker 5
```

```
16:57:48 ASIAY2NDMRED4KSY6NFA expires 2026-12-05T00:53:11+00:00
17:38:55 refreshed:
{"method":"container-role","accessKeyId":"ASIAY2NDMREDY4FNBULG","expiration":"2026-12-05T01:38:55+00:00"}
2026-12-05T00:38:55  issued  actor/aws-fed/s3-agent-1         uid=08e8daed-275d-4e2b-a3b9-2e3915a65ae2  expires 2026-12-05T01:38:55+00:00
```

Look for: about 45 minutes after the first call (15 before expiry), a new `ASIA…` key with an expiration an hour later, and one new `issued` event for `s3-agent-1`. Each `/creds` call reads the credentials, which is when the SDK checks their expiry. An actor that resumes after its credentials have run out does the same on its first AWS call. Ctrl-C stops the wait.

## Step 7: Lock the credentials to the egress address

Credentials that leave the actor work anywhere until they expire. The role can require that S3 requests come from the egress address, with `aws:SourceIp`. On kind, that's your laptop's public address. To try the credentials from somewhere else, open AWS CloudShell in us-west-2: it has its own address.

![The source IP lock: the actor's S3 calls come from your address and keep working; the same key from CloudShell works before the lock and is denied after it](diagrams/source-ip-lock.svg)

### 7.1 Copy s3-agent-1's credentials, as if they leaked

**[laptop]**

```bash
curl -s 'localhost:18081/creds?reveal=true' | jq -r '"export AWS_ACCESS_KEY_ID=\(.accessKeyId) AWS_SECRET_ACCESS_KEY=\(.secretAccessKey) AWS_SESSION_TOKEN=\(.sessionToken)"'
echo "export BUCKET=$BUCKET"
```

Look for: two `export` lines. Paste both into CloudShell. (`?reveal=true` stands in for any way credentials leave an actor: a log line, a compromised dependency, a copied snapshot.)

### 7.2 Use them from CloudShell

**[in CloudShell]**

```bash
curl -s https://checkip.amazonaws.com
aws sts get-caller-identity --query Arn --output text
aws s3 ls "s3://$BUCKET/actor/aws-fed/s3-agent-1/"
```

Look for: an AWS address, not yours; `…/aws-fed.s3-agent-1`; and `notes.txt`. The leaked credentials work from anywhere.

### 7.3 Lock the role to your public address

**[laptop]** ⏱ about a minute

```bash
ALLOWED_SOURCE_CIDR="$(curl -s https://checkip.amazonaws.com)/32" scripts/50-aws-federation.sh
```

Look for: `source <your address>/32`, then `Successfully created/updated stack`. The stack adds an `IpAddress` condition to both statements of `own-prefix`. Without `ALLOWED_SOURCE_CIDR`, the template leaves the condition out entirely.

### 7.4 The condition, on both statements

**[laptop]**

```bash
aws iam get-role-policy --role-name "$ROLE_NAME" --policy-name own-prefix --query 'PolicyDocument.Statement[].Condition'
```

Look for: `"IpAddress": {"aws:SourceIp": "<your address>/32"}` in both entries, next to the list statement's `s3:prefix` condition.

### 7.5 Try again from CloudShell

**[in CloudShell]**

```bash
curl -s https://checkip.amazonaws.com
aws sts get-caller-identity --query Arn --output text
aws s3 ls "s3://$BUCKET/actor/aws-fed/s3-agent-1/"
```

Look for: `AccessDenied … is not authorized to perform: s3:ListBucket … because no identity-based policy allows the s3:ListBucket action`, with the same credentials. `get-caller-identity` still answers: it needs no permissions, so IAM can't deny it. It shows the identity and grants nothing.

### 7.6 The actor still works, with the same key

**[laptop]**

```bash
curl -s localhost:18081/creds | jq -r .accessKeyId
curl -s -X POST localhost:18081/list -d '{"prefix":"actor/aws-fed/s3-agent-1/"}' | jq -c
curl -s -X POST localhost:18081/put -d '{"key":"actor/aws-fed/s3-agent-1/locked.txt","body":"after the lock"}' | jq -c
```

```
ASIAY2NDMRED4KSY6NFA
{"keys":["actor/aws-fed/s3-agent-1/notes.txt"]}
{"put":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-agent-1/locked.txt"}
```

Look for: the key from 7.1, the listing, and a successful put. The actor's S3 traffic leaves through the egress gateway from the allowed address. IAM checks the condition on every request, so the credentials didn't have to change.

### 7.7 Remove the lock

**[laptop]** ⏱ about a minute

```bash
scripts/50-aws-federation.sh
```

Look for: `source any`. Two limits apply to the lock on kind. Everything behind your router shares the allowed address, including your own AWS CLI. And if your address changes (a VPN, another network), the actors' S3 calls fail until you lock it again or remove the lock. On a real cluster the allowed address is the egress NAT's.

In the AWS console (us-west-2):
- **CloudShell**: the terminal icon in the console's top bar. When done, `unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN`. The copied credentials stay valid until their expiration.
- **IAM → Roles → `substrate-aws-fed-federation-ActorRole-…` → `own-prefix`**: the `IpAddress` condition while the lock is on.

## Step 8: What AWS saw: the broker log and CloudTrail

The broker logs each exchange with the JWT's `sub` and the actor's UID. CloudTrail is AWS's own record of each `AssumeRoleWithWebIdentity`: the subject, the OIDC provider, the session, and the key it issued. It is 5 to 15 minutes behind.

### 8.1 The broker, last hour

**[laptop]**

```bash
./walkthrough.sh logs broker 60
```

Look for: `issued` for `s3-agent-1` and `s3-agent-2`; `denied` for the forged token and for `intruder-1`; and a second `issued` for `s3-agent-1` if 6.4 ran.

### 8.2 AssumeRoleWithWebIdentity in CloudTrail, last hour

**[laptop]**

```bash
./walkthrough.sh trail 60
```

```
2026-12-04T23:53:11Z  ok                    user=actor/aws-fed/s3-agent-1         session=aws-fed.s3-agent-1   akid=ASIAY2NDMRED4KSY6NFA from=35.93.252.235
2026-12-04T23:53:13Z  ok                    user=actor/aws-fed/s3-agent-2         session=aws-fed.s3-agent-2   akid=ASIAY2NDMREDUU637SVU from=35.93.252.235
2026-12-04T23:54:25Z  AccessDenied          user=actor/aws-fed-other/intruder-1   session=-                    akid=-                    from=35.93.252.235
2026-12-04T23:54:26Z  AccessDenied          user=actor/aws-fed-other/intruder-1   session=-                    akid=-                    from=35.93.252.235
2026-12-04T23:54:27Z  AccessDenied          user=actor/aws-fed-other/intruder-1   session=-                    akid=-                    from=35.93.252.235
```

Look for: `user` is the actor's `sub`, as AWS read it from the verified JWT. `akid` for `s3-agent-1` is the key from 6.1, so every S3 call made with that key traces back to this exchange and this actor. `AccessDenied` rows are the trust policy's refusals of `intruder-1`: no session, no key. The forged token from 5.1 has no event in CloudTrail at all. `from` is the broker's address (Lambda), not the cluster's. (The helper runs `aws cloudtrail lookup-events` for `AssumeRoleWithWebIdentity` and keeps the events for this issuer.)

In the AWS console (us-west-2):
- **CloudTrail → Event history**: lookup attribute Event name = `AssumeRoleWithWebIdentity`. Open an event: `userIdentity.userName` is the actor's `sub`, and `responseElements` has `subjectFromWebIdentityToken`, the provider, and the audience.

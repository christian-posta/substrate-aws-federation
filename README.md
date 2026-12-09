# Substrate actor → AWS federation POC

An Agent Substrate Actor calls S3 with credentials AWS issued to that Actor's own identity. AWS verifies a JWT that Substrate minted for the Actor, through an IAM OIDC provider that trusts Substrate's issuer. Substrate runs on a local kind cluster; nothing in AWS can reach the cluster.

The POC shows two ways to do it, named after where the AWS token exchange happens:

| | Broker federation | Gateway federation |
|---|---|---|
| Who calls STS `AssumeRoleWithWebIdentity` | a small broker (Lambda) in AWS | Substrate's egress gateway (AgentGateway) |
| What the actor holds | real AWS credentials, valid for up to an hour | placeholder keys only |
| Who signs S3 requests | the actor's SDK | the egress gateway |
| What AWS sees per actor | its own session, `aws-fed.s3-agent-1` | the same, `aws-fed.s3-signed-1` |
| What it needs | Substrate v1.0.1 and AgentGateway as released | an AgentGateway patch (`patches/`) |
| Explained in | this README | [docs/gateway-federation.md](docs/gateway-federation.md) |
| Walkthrough | steps 1 to 8 | step 10 (step 9 is an experiment for it) |

Broker federation is how it can be done today. Gateway federation is the alternative this POC proves out: the actor never holds anything worth copying. Both use the same issuer, OIDC provider, role, and per-actor prefixes, and both can run side by side on the same gateway.

New to IAM federation? [docs/aws-concepts.md](docs/aws-concepts.md) explains the AWS pieces this POC uses, such as OIDC providers, `AssumeRoleWithWebIdentity`, SigV4, and CloudTrail, with real values from the walkthrough.

`./walkthrough.sh` sets the POC up and walks through it one command at a time (see "Run it"). [docs/walkthrough.md](docs/walkthrough.md) has every command with a fuller explanation. [docs/plan.md](docs/plan.md) has the milestones, decisions, and problems found along the way, and [docs/gateway-federation-plan.md](docs/gateway-federation-plan.md) the status and remaining phases of gateway federation.

## Broker federation

![Credential flow: the SDK calls the broker with a placeholder; the gateway replaces it with the actor's JWT; the broker trades it with STS for one-hour credentials; S3 calls pass through and own-prefix allows only the actor's prefix](docs/diagrams/credential-flow.svg)

Three parties take part: the actor (Python with boto3, no credential code), Substrate's egress gateway, and a small credentials broker in AWS. The actor makes two kinds of requests, each with its own `Authorization` header:

| Request | When | `Authorization` |
|---|---|---|
| Credential fetch: `GET <broker URL>` | before the first AWS call, then about every 45 minutes | `placeholder` on the way out; the gateway replaces it with the actor's JWT |
| AWS calls: S3 `PutObject`, STS `GetCallerIdentity`, … | every call | `AWS4-HMAC-SHA256 …`, a SigV4 signature the SDK computes with the fetched credentials |

1. The SDK needs credentials before it can sign any AWS request. When the actor's code creates its first S3 or STS client, boto3 walks its default credential chain. The chain finds no keys in the environment, no profile, and no web identity token file. Then it reaches the container credential provider, because the ActorTemplate sets `AWS_CONTAINER_CREDENTIALS_FULL_URI` to the broker's URL. That provider sends a plain `GET` to the URL, with the value of `AWS_CONTAINER_AUTHORIZATION_TOKEN` (here `placeholder`) as the whole `Authorization` header, no `Bearer`. The next section explains the provider. The actor can't use the web identity token file instead, which would have the SDK call `AssumeRoleWithWebIdentity` itself. That needs a JWT on disk, and the actor never has one: the gateway adds it to the request on the wire.
2. The actor's connection goes through `atunnel` to the egress gateway. The gateway knows which actor is calling from the `worker-for-actor` certificate `atunnel` presents. The actor's egress policy has an `https` rule for the broker's host. Under that rule, the gateway terminates TLS and gets an actor JWT for that actor (`sub=actor/<atespace>/<name>`, `aud=sts.amazonaws.com`). It replaces the placeholder with the JWT and forwards the request to the broker over a new TLS connection.
3. The broker passes the JWT to STS `AssumeRoleWithWebIdentity`. STS fetches the issuer's discovery document and key set from CloudFront, then checks the signature, `aud`, and the role's trust policy on `sub`.
4. The broker returns the temporary credentials (`AccessKeyId`, `SecretAccessKey`, `Token`, `Expiration`) back through the gateway in the JSON shape the SDK expects. The SDK keeps them in memory.
5. The SDK signs each S3 request itself. The egress policy passes S3 and STS through untouched (`tlsPassthrough`), so the gateway doesn't see those requests' contents. The role's permissions use `${<issuer>:sub}`, so each actor can reach only its own prefix.

### The container credential provider

Every AWS SDK, and the AWS CLI, can get credentials by calling an HTTP endpoint instead of reading keys. Environment variables turn it on. If `AWS_CONTAINER_CREDENTIALS_RELATIVE_URI` or `AWS_CONTAINER_CREDENTIALS_FULL_URI` is set, the SDK calls that address the first time it needs credentials, and again shortly before they expire. AWS built it for ECS. EKS Pod Identity uses it too, and this POC points it at the broker.

![The container credential provider on ECS, with EKS Pod Identity, and in this POC: the same GET and JSON response, with different endpoints and tokens](docs/diagrams/container-credentials.svg)

**On ECS**, ECS sets one variable in each task's containers:

```
AWS_CONTAINER_CREDENTIALS_RELATIVE_URI=/v2/credentials/<uuid>
```

The SDK puts the ECS agent's address in front of it and sends no `Authorization` header:

```
GET http://169.254.170.2/v2/credentials/<uuid>
```

The agent answers with the task role's credentials, which ECS gave it:

```json
{"RoleArn": "arn:aws:iam::123456789012:role/my-task-role", "AccessKeyId": "ASIA…", "SecretAccessKey": "…", "Token": "…", "Expiration": "2026-12-07T23:00:00Z"}
```

**With EKS Pod Identity**, the Pod Identity webhook sets two variables in the pod:

```
AWS_CONTAINER_CREDENTIALS_FULL_URI=http://169.254.170.23/v1/credentials
AWS_CONTAINER_AUTHORIZATION_TOKEN_FILE=/var/run/secrets/pods.eks.amazonaws.com/serviceaccount/eks-pod-identity-token
```

The SDK reads the file, a projected Kubernetes service account token, and sends its contents as the header:

```
GET http://169.254.170.23/v1/credentials
Authorization: eyJhbGciOiJSUzI1NiIs…
```

The Pod Identity agent on the node passes that token to EKS Auth (`AssumeRoleForPodIdentity`) and returns the credentials in the same JSON shape.

**In this POC**, the ActorTemplate sets (walkthrough step 2.1):

```
AWS_CONTAINER_CREDENTIALS_FULL_URI=https://dcegz25rbr4tp6ckrw6lduwgpu0wswxj.lambda-url.us-west-2.on.aws/
AWS_CONTAINER_AUTHORIZATION_TOKEN=placeholder
```

**Where the URL comes from.** It's the broker's public address. AWS makes it up when we deploy the broker, and we write it into two Substrate resources: the actor's template, so the SDK knows where to fetch credentials, and the actor's egress policy, so the gateway knows which requests get the JWT.

```
AWS creates the broker      BrokerUrl = https://dcegz25rbr4tp6ckrw6lduwgpu0wswxj.lambda-url.us-west-2.on.aws/
        │
        ├──► ActorTemplate env   AWS_CONTAINER_CREDENTIALS_FULL_URI = <that URL>   the SDK calls it
        └──► EgressPolicy rule   https: hostnames: [<that host>]                  the gateway adds the JWT
```

1. **AWS creates the address.** `scripts/50-aws-federation.sh` deploys the federation stack, which includes the broker as a Lambda function with a function URL (`AWS::Lambda::Url` in `aws/federation.yaml.tmpl`). AWS generates the URL, random part included, and the stack publishes it as the output `BrokerUrl`:

   ```bash
   $ aws cloudformation describe-stacks --stack-name substrate-aws-fed-federation \
       --query "Stacks[0].Outputs[?OutputKey=='BrokerUrl'].OutputValue" --output text
   https://dcegz25rbr4tp6ckrw6lduwgpu0wswxj.lambda-url.us-west-2.on.aws/
   ```

2. **The ActorTemplate gets the full URL.** `scripts/60-deploy-actor.sh` reads `BrokerUrl` and fills it into `manifests/actor-template.yaml.tmpl`. Every actor created from the template starts with this environment:

   ```yaml
   env:
   - name: AWS_CONTAINER_CREDENTIALS_FULL_URI
     value: https://dcegz25rbr4tp6ckrw6lduwgpu0wswxj.lambda-url.us-west-2.on.aws/
   - name: AWS_CONTAINER_AUTHORIZATION_TOKEN
     value: placeholder
   ```

3. **The EgressPolicy gets the host.** Walkthrough step 2.3 fills the host into `manifests/egress-policy.yaml.tmpl`. This rule makes the gateway terminate TLS for that host and replace `Authorization` with the actor's JWT:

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
   ```

The two must name the same host. If the template pointed at a host the policy doesn't name, the SDK's credential fetch would be refused at DNS, as any unlisted name is (walkthrough 5.2). A new federation stack gets a new URL: `./walkthrough.sh status` flags a template that points at another broker, `./walkthrough.sh up` recreates it, and step 2 recreates the egress policies. In your shell, `eval "$(scripts/env.sh)"` sets `$BROKER_URL` and `$BROKER_HOST`.

This is the request boto3 sends, captured by running the actor image with the URL pointed at a local listener instead of the broker. `Host` is the listener's; the rest is as the SDK sends it:

```
GET / HTTP/1.1
Host: localhost:9911
Accept-Encoding: identity
User-Agent: python-urllib3/2.8.0
Accept: application/json
Authorization: placeholder
```

`placeholder` is the variable's value, sent as the whole header: no `Bearer`, no encoding. It isn't random or secret, and nothing checks it. On the way out, the egress gateway replaces it, so the broker receives `Authorization: eyJhbGciOiJSUzI1NiIs…`, an actor JWT. Decoded, with `s3-agent-1`'s values from the walkthrough run:

```json
{
  "iss": "https://d3l6degu2gkqs3.cloudfront.net",
  "sub": "actor/aws-fed/s3-agent-1",
  "aud": ["sts.amazonaws.com"],
  "actor.ate.dev": {"atespace": "aws-fed", "actorName": "s3-agent-1", "actorUID": "08e8daed-275d-4e2b-a3b9-2e3915a65ae2"}
}
```

The JWT also has `iat`, `nbf`, `exp`, and `jti`. `exp` is 15 minutes after `iat`, from the egress policy's `expirationSeconds: 900`. The broker trades the JWT at STS and answers in the provider's JSON shape. The key ID and expiry below are real, from the run; the secret and session token are cut:

```json
{"AccessKeyId": "ASIAY2NDMRED4KSY6NFA", "SecretAccessKey": "…", "Token": "…", "Expiration": "2026-12-05T00:53:11Z"}
```

Now the SDK can sign. Its S3 requests carry a different `Authorization` header: a SigV4 signature made with the secret key, plus the session token in `X-Amz-Security-Token`. This one was captured the same way, with the listener's fake secret and session token and the real key ID. Against S3, the bucket goes in the host name instead of the path:

```
PUT /substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-agent-1/notes.txt HTTP/1.1
X-Amz-Date: 20261207T225909Z
X-Amz-Security-Token: example-session-token
X-Amz-Content-SHA256: 44f8a2b3763876bb4264ef28aef70cb078bde0164d786cd68a728ae5723300f9
Authorization: AWS4-HMAC-SHA256 Credential=ASIAY2NDMRED4KSY6NFA/20261207/us-west-2/s3/aws4_request, SignedHeaders=host;x-amz-checksum-crc32;x-amz-content-sha256;x-amz-date;x-amz-sdk-checksum-algorithm;x-amz-security-token, Signature=99729c8a3e1281248f3fb2b99b52427368c1bdb3b9432d679cbd69c988b0339e
```

The signature covers this request's method, path, headers, time, and body hash, so every request has a different one. That's why the gateway can't add it, and why the SDK needs the secret key.

A few rules from the SDK:

- It asks for new credentials once fewer than 15 minutes remain (botocore), which is about every 45 minutes with the broker's one-hour sessions.
- It allows plain HTTP only to the ECS and EKS agent addresses or localhost. Any HTTPS URL is allowed.
- The token is optional for the SDK, but this POC needs it. Substrate's gateway replaces a header only when the actor's request already carries it, and forwards requests without it unchanged. Without `placeholder`, the broker would get no JWT and answer 401 `Authorization does not hold a JWT`.

### The broker

The broker is `broker/app.py`, an 86-line Python Lambda function behind a public Lambda function URL. `scripts/50-aws-federation.sh` deploys it with the IAM role and the data bucket.

- **Why it exists:** the gateway can put a JWT in a request, but AWS APIs don't accept JWTs. Every S3 request needs a SigV4 signature computed from a secret key. The signature is different for each request, so no header the gateway adds once would work. Something has to trade the JWT for AWS credentials and give them to the SDK, which then signs. The SDK already knows how to fetch credentials from a URL, and the broker is that URL.
- **Who calls it:** the actor's SDK. The gateway sends nothing on its own: it is in the path of the SDK's request and only swaps the placeholder for the actor's JWT.
- **What it does:** it reads the JWT from `Authorization` and calls `AssumeRoleWithWebIdentity` with it. It names the session after the JWT's `sub` and asks for one hour. It returns the credentials, or STS's error as a 403. It decodes the JWT's claims only to name the session and to log. It doesn't verify them: STS does.
- **When it's called:** when the SDK first needs credentials, then again once fewer than 15 minutes remain, so about every 45 minutes per actor. S3 calls never go through it.
- **What it holds:** nothing worth stealing. `AssumeRoleWithWebIdentity` needs no AWS credentials, and the broker's own role only writes CloudWatch logs. The URL needs no authentication, because a caller gets credentials only with a JWT that STS accepts. Only the egress gateway can get one, and only for the actor whose connection it carries. Step 5 of the walkthrough tries a missing JWT, a forged one, and an actor from another atespace.
- **What it doesn't solve:** the actor holds AWS credentials in memory for up to an hour, and they work wherever they're copied to. Step 7 of the walkthrough locks them to the egress address. Gateway federation removes them from the actor.

## Gateway federation

![Gateway federation flow: the SDK signs with placeholder keys; the gateway removes that signature, mints the actor's JWT, exchanges it at STS for one-hour credentials it caches per actor, and signs the request with them](docs/diagrams/gateway-federation-flow.svg)

The egress gateway does the broker's job and the SDK's signing. The actor's template sets placeholder AWS keys, so its SDK signs with worthless keys and never fetches credentials. The actor's egress policy has an `https` rule for S3, so the gateway terminates TLS. A signing route in the gateway removes the SDK's signature. It mints the actor's JWT, trades it at STS `AssumeRoleWithWebIdentity` for that actor's credentials, caches them per actor, and signs the request with them. AWS sees the same per-actor sessions as with the broker.

Stock AgentGateway can't do this, so the POC patches it in two ways: per-actor web identity credentials, and signing the payload hash the SDK declares so large uploads stream through. Presigned URLs stop working, because the client has no real secret. [docs/gateway-federation.md](docs/gateway-federation.md) explains it in full: why, how, what we built, and what we proved.

## Run it

Requirements: Docker, Go (to install kind v0.33 into `bin/`), kubectl, helm, the AWS CLI with a logged-in session, jq, curl, and gh. The region is `us-west-2`; override with `AWS_REGION`. Step 7 of the walkthrough also uses AWS CloudShell.

One script manages the POC and walks through it:

| Command | Does |
|---|---|
| `./walkthrough.sh status` | what is deployed and running, and what is missing |
| `./walkthrough.sh up` | create whatever is missing, then status (about 20 minutes from nothing, most of it CloudFront) |
| `./walkthrough.sh` | the walkthrough, one command at a time (`--list`, `--help`): steps 1 to 8 are broker federation, steps 9 and 10 gateway federation |
| `./walkthrough.sh 5-` | start at step 5 |
| `./walkthrough.sh --yes` | run it unattended, skipping the long steps and the CloudShell ones (`--yes --all` runs the long ones too) |
| `./walkthrough.sh reset` | back to the starting point: stop the proxies, delete the actors, remove the source IP lock |
| `./walkthrough.sh down` | delete the kind cluster and both AWS stacks (`down kind`, `down aws`: one side; asks first) |
| `./walkthrough.sh proxy ACTOR...` | a local port to each actor, in the background |
| `./walkthrough.sh logs gateway\|broker\|signing` | broker calls in the egress gateway's log, the broker's own log, or the S3 requests the gateway signed |
| `./walkthrough.sh trail` | `AssumeRoleWithWebIdentity` in CloudTrail |

Each walkthrough command is shown before it runs, with what to look for. You can paste any of them into bash or zsh after `eval "$(scripts/env.sh)"`. `./walkthrough.sh check-doc` checks that `docs/walkthrough.md` has every command, word for word, under the same number.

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
| `scripts/71-shared-session-role.sh` | the role for step 9's shared-session experiment (`aws/shared-session-role.yaml`) |
| `scripts/72-gateway-config.sh off\|shared-session\|web-identity` | the egress gateway's S3 signing route: none, one shared session of the test role (step 9), or each actor's web identity (gateway federation, step 10, patched AgentGateway); validates before applying |
| `scripts/73-build-agentgateway.sh` | builds AgentGateway with the gateway federation patches (`patches/`) from a checkout (`AGW_SRC`) and pushes it to the kind registry |
| `scripts/90-teardown.sh` | deletes the cluster and the stacks (`kind` or `aws` for one side); `walkthrough.sh down` calls it |
| `scripts/env.sh` | prints the shell settings the walkthrough's commands use |
| `scripts/lib.sh` | shared names and helpers |

## Layout

| Path | What |
|---|---|
| `walkthrough.sh` | status, setup, reset, teardown, and the walkthrough |
| `docs/` | the walkthrough, AWS concepts, gateway federation and its plan, the overall plan, and the diagrams (`docs/diagrams/`) |
| `scripts/` | setup and teardown, called by `walkthrough.sh` |
| `aws/` | CloudFormation templates |
| `broker/` | credentials broker for broker federation (Lambda) |
| `actor/` | demo actor image |
| `manifests/` | Substrate resources for the demo |
| `patches/` | AgentGateway patches for gateway federation, on upstream `main` |
| `.state/` | generated config, fetched documents, proxy logs, the `ate-client` token (git-ignored) |

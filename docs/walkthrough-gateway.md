# Gateway federation walkthrough

![Gateway federation flow: the SDK signs with placeholder keys; the gateway removes that signature, mints the actor's JWT, exchanges it at STS for one-hour credentials it caches per actor, and signs the request with them](diagrams/gateway-federation-flow.svg)

In gateway federation ([gateway-federation.md](gateway-federation.md)), the actor gets placeholder keys, its SDK signs with them, and the egress gateway removes that signature and signs again. The gateway runs AgentGateway with this POC's patch (`patches/`, a branch based on upstream `main`). On its signing route, it mints the actor's JWT, exchanges it at STS `AssumeRoleWithWebIdentity`, caches the credentials per actor, and signs with them. That's the trust of step 1 and the same per-actor prefixes as broker federation, with no broker and no AWS key in the actor.

Start with "Before you start" and step 1 in [walkthrough.md](walkthrough.md), which also says how to run the commands yourself. `./walkthrough.sh gateway` runs all of it, one command at a time. It doesn't need the [broker walkthrough](walkthrough-broker.md).

The output was captured between 2026-12-07 and 2026-12-12. Your keys, UIDs, addresses, and timestamps will differ.

## Step 2: Patch the egress gateway to sign with each actor's web identity

Build AgentGateway with the patch, run it in the egress gateway and the router, and add the S3 signing route. The route's `backendAuth` names the actor role and `token.substrate`, and holds no keys.

### 2.1 Build AgentGateway with the patches

**[laptop]** ⏱ about 5 minutes, about 25 the first time

```bash
scripts/73-build-agentgateway.sh | tee .state/agw-image.txt
```

```
==> Building localhost:5001/agentgateway:awsfed-4f8a711afb from /Users/ceposta/rust/agentgateway-awsfed (quick-release profile; the first build takes a while)
localhost:5001/agentgateway:awsfed-4f8a711afb@sha256:e22db0d810538662b8d7dbc75ba55f94f6041d7939f1cdc36eb9daa1a78e8717
```

Look for: the image on the last line. The script builds from an AgentGateway checkout (`AGW_SRC`, default `~/rust/agentgateway-awsfed`) with `patches/` applied on `AGW_BASE`, and refuses one without them; its header says how to make one. The patch:

- adds `webIdentity` to `backendAuth.aws`, which exchanges a JWT at STS and signs with the result. With `token.substrate`, `substrateEgress` puts a minter for the request's actor on the request; the signer mints that actor's JWT, calls `AssumeRoleWithWebIdentity` (an unsigned call, so the gateway needs no AWS credentials), and caches the credentials per actor, getting new ones up to five minutes before they expire. The session is named `<atespace>.<actor>`, as the broker names it, unless the route's `sessionName` sets a fixed name or a CEL expression over the actor JWT's claims ([gateway-federation.md](gateway-federation.md#how-the-gateway-names-each-actors-session)). `token.request` exchanges a JWT from the request instead, without Substrate ([Other token sources](gateway-federation.md#other-token-sources)). `duration` sets the credentials' lifetime, one hour by default ([how the gateway holds them](gateway-federation.md#how-the-gateway-holds-each-actors-credentials)).
- signs the payload hash the client declared in `x-amz-content-sha256` (a SHA-256 digest, `UNSIGNED-PAYLOAD`, or `STREAMING-UNSIGNED-PAYLOAD-TRAILER`) instead of buffering the body. Chunk-signed uploads are refused.

### 2.2 Run it in the egress gateway and the router

**[laptop]**

```bash
AGW_IMAGE="$(tail -1 .state/agw-image.txt)" scripts/70-agentgateway.sh
```

Look for: `Setting atenet-egress to localhost:5001/agentgateway:awsfed-…` and `atenet-router` the same, each `successfully rolled out`. The patched build serves broker federation unchanged; a broker actor's S3 traffic is `tlsPassthrough`, so it never reaches the signing route.

### 2.3 Sign with each actor's web identity

**[laptop]**

```bash
scripts/72-gateway-config.sh web-identity
```

```
==> Validating with localhost:5001/agentgateway:awsfed-4f8a711afb@sha256:e22db0d810538662b8d7dbc75ba55f94f6041d7939f1cdc36eb9daa1a78e8717
Configuration is valid!

==> Applying atenet-egress-agentgateway-config (web-identity)
configmap/atenet-egress-agentgateway-config configured
deployment.apps/atenet-egress restarted
deployment "atenet-egress" successfully rolled out
rendered configuration: /Users/ceposta/go/src/github.com/agent-substrate/substrate-aws-federation/.state/egress-config.web-identity.yaml
```

Look for: `Configuration is valid!`. Stock AgentGateway rejects this configuration: `data did not match any variant of untagged enum BackendAuthCompat`.

### 2.4 The signing route: a role, no keys

The egress gateway's configuration is AgentGateway's own config file, which Substrate installs as `config.yaml` in the ConfigMap `atenet-egress-agentgateway-config`. There is no Substrate API for this route. 2.3 copied the HTTPS listener's catch-all route, limited the copy to the S3 hosts, added `backendAuth`, put it first so S3 requests match it, and replaced the ConfigMap. This reads the route back from the cluster, leaving out the TLS settings it shares with the catch-all route. The whole file is in `.state/egress-config.web-identity.yaml`.

**[laptop]**

```bash
kubectl --context kind-aws-fed -n ate-system get configmap atenet-egress-agentgateway-config -o jsonpath='{.data.config\.yaml}' |
  yq '.binds[].listeners[].routes[] | select(.name == "aws-s3-signing")
    | del(.policies.substrateEgress.policies, .policies.substrateEgress.credentialProviders, .backends[0].policies.backendTLS)
    | {"name": .name, "hostnames": .hostnames, "policies": .policies, "backends": .backends} | (.. | key) style="" | .. style=""'
```

```yaml
name: aws-s3-signing
hostnames:
  - '*.s3.us-west-2.amazonaws.com'
  - s3.us-west-2.amazonaws.com
policies:
  substrateEgress:
    host: api.ate-system.svc:443
  requestHeaderModifier:
    remove:
      - authorization
      - x-amz-date
      - x-amz-security-token
backends:
  - dynamic: {}
    policies:
      backendAuth:
        aws:
          region: us-west-2
          serviceName: s3
          webIdentity:
            roleArn: arn:aws:iam::606469916935:role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev
            token:
              substrate:
                audiences:
                  - sts.amazonaws.com
```

Look for:

- `substrateEgress`, as on the catch-all route. It identifies the actor from `atunnel`'s `worker-for-actor` certificate, applies the actor's egress policy, and gives `token.substrate` a minter for that actor's JWT. `webIdentity` with `token.substrate` fails on a route without it.
- `requestHeaderModifier` removes the signature the actor's SDK made with its placeholder keys.
- `backendAuth.aws.webIdentity`: the actor role from step 1, and `token.substrate`, so the gateway mints the actor's JWT with the audience the OIDC provider expects. No keys anywhere. One role serves every actor, because the JWT's `sub` decides the session and, through `${sub}` in the role's policy, the prefix. `sessionName` and `duration` are optional and go next to `roleArn` (`SESSION_NAME`, `SESSION_NAME_EXPR`, and `DURATION` in 2.3's script).

`kubectl ate install` puts the shipped configuration back, and `scripts/72-gateway-config.sh off` does the same.

## Step 3: Actors with placeholder keys, signed by the gateway

Actors from the `s3-agent-signed` template get placeholder keys and an `https` egress rule for S3. Their SDK signs with the placeholders. The gateway removes that signature and signs with credentials for the actor's own identity, so each actor reaches only its own prefix, and large and multipart uploads stream through.

### 3.1 A template with placeholder keys

**[laptop]**

```bash
TEMPLATE=s3-agent-signed scripts/60-deploy-actor.sh
```

Look for: `Creating ActorTemplate s3-agent-signed`, then a golden snapshot tag, which takes about a minute. If the template is already there, the script says so and shows it. Same image as `s3-agent`, different environment.

### 3.2 What the actor gets: placeholder keys, and an https rule for S3

**[laptop]**

```bash
ate get actor-template s3-agent-signed -a aws-fed -o json | jq -c '.. | objects | select(has("env")) | .env[] | select(.name | startswith("AWS_"))'
sed -e "s|__AWS_REGION__|$AWS_REGION|g" manifests/egress-policy-signed.yaml.tmpl > .state/egress-policy-signed.yaml
grep -v '^#' .state/egress-policy-signed.yaml
```

```
{"name":"AWS_DEFAULT_REGION","value":"us-west-2"}
{"name":"AWS_ACCESS_KEY_ID","value":"AKIAPLACEHOLDER00000"}
{"name":"AWS_SECRET_ACCESS_KEY","value":"placeholder-secret-access-key"}
{"name":"AWS_SESSION_TOKEN","value":"placeholder-session-token"}
rules:
- https:
    hostnames:
    - "*.s3.us-west-2.amazonaws.com"
    - "s3.us-west-2.amazonaws.com"
```

Look for: placeholder keys, and no container credential variables, so the SDK uses the keys from its environment. The egress policy has an `https` rule for S3 with no effects: the gateway terminates TLS for S3, which is what sends the requests to its signing route. A `tlsPassthrough` rule, as in broker step 2, would pass them through unsigned. There is no STS rule: a signing gateway must not sign STS calls, or the actor could ask STS for credentials of its own.

### 3.3 A signed actor

**[laptop]**

```bash
ate create actor s3-signed-1 -a aws-fed --template s3-agent-signed
ate create egress-policy s3-signed-1 -a aws-fed -f .state/egress-policy-signed.yaml
./walkthrough.sh proxy s3-signed-1
curl -s localhost:18085/creds | jq -c
```

```
127.0.0.1:18085 → aws-fed/s3-signed-1 (log: .state/proxy-s3-signed-1.log)
{"method":"env","accessKeyId":"AKIAPLACEHOLDER00000","expiration":null}
```

Look for: `method` `env` and the placeholder key. That's all the SDK has.

### 3.4 s3-signed-1 writes under its own prefix

**[laptop]**

```bash
curl -s -X POST localhost:18085/put -d '{"key":"actor/aws-fed/s3-signed-1/notes.txt","body":"written by s3-signed-1, signed by the gateway"}' | jq -c
curl -s -X POST localhost:18085/list -d '{"prefix":"actor/aws-fed/s3-signed-1/"}' | jq -c
curl -s -X POST localhost:18085/get -d '{"key":"actor/aws-fed/s3-signed-1/notes.txt"}' | jq -c
```

```
{"put":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-signed-1/notes.txt","bytes":45}
{"keys":["actor/aws-fed/s3-signed-1/notes.txt"]}
{"key":"actor/aws-fed/s3-signed-1/notes.txt","body":"written by s3-signed-1, signed by the gateway"}
```

Look for: the put, listing, and get succeed, with the SDK's default settings. The gateway signed them with credentials for `s3-signed-1`'s own identity.

### 3.5 A second signed actor reaches for the first's prefix

**[laptop]**

```bash
ate create actor s3-signed-2 -a aws-fed --template s3-agent-signed
ate create egress-policy s3-signed-2 -a aws-fed -f .state/egress-policy-signed.yaml
./walkthrough.sh proxy s3-signed-2
curl -s -X POST localhost:18086/put -d '{"key":"actor/aws-fed/s3-signed-2/notes.txt","body":"written by s3-signed-2"}' | jq -c
curl -s -X POST localhost:18086/get -d '{"key":"actor/aws-fed/s3-signed-1/notes.txt"}' | jq -r .error
curl -s -X POST localhost:18086/list -d '{"prefix":"actor/aws-fed/s3-signed-1/"}' | jq -r .message
```

```
{"put":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-signed-2/notes.txt","bytes":22}
AccessDenied
User: arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-signed-2 is not authorized to perform: s3:ListBucket on resource: "arn:aws:s3:::substrate-aws-fed-federation-databucket-v6zeoyhjlv99" because no identity-based policy allows the s3:ListBucket action
```

Look for: the session `aws-fed.s3-signed-2` in the denial. The gateway signed `s3-signed-2`'s requests with `s3-signed-2`'s credentials, from the actor whose connection it carried, so `${sub}` resolves to its prefix, exactly as with the broker (broker step 3.3).

### 3.6 Large and multipart uploads

**[laptop]**

```bash
curl -s -X POST localhost:18085/put -d '{"key":"actor/aws-fed/s3-signed-1/big.bin","size":5242880}' | jq -c
curl -s -X POST localhost:18085/multipart -d '{"key":"actor/aws-fed/s3-signed-1/multi.bin"}' | jq -c
```

```
{"put":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-signed-1/big.bin","bytes":5242880}
{"multipart":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-signed-1/multi.bin","parts":2,"partSize":5242880}
```

Look for: both succeed. The patched gateway signs the payload hash the SDK declared and streams the body, so the 2 MiB buffer limit doesn't apply. The same works with `"payloadSigning":true` and `"checksum":"when_required"`.

## Step 4: What gateway federation can't do, and suspend and resume

A presigned URL can't work, an actor without an S3 rule can't reach S3, and no signed actor can reach STS. A suspended actor resumes with nothing to carry over, because it holds no AWS credentials.

### 4.1 What gateway federation can't do: a presigned URL

**[laptop]**

```bash
curl -s -X POST localhost:18085/presign -d '{"key":"actor/aws-fed/s3-signed-1/notes.txt"}' | jq -c
```

```
{"status":400,"body":"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<Error><Code>InvalidArgument</Code><Message>Only one auth mechanism allowed; only the X-Amz-Algorithm query parameter, Signature query string parameter or the Authorization header should be specified</Message><ArgumentName>Authorization</ArgumentName><ArgumentV"}
```

Look for: `Only one auth mechanism allowed`. The URL carries a signature the SDK made with the placeholder secret, and the gateway adds its own `Authorization`. A presigned URL is meant to be handed to someone without credentials, which needs the secret in the client. Gateway federation can't provide that by design.

### 4.2 No egress rule for S3, and none for STS

**[laptop]**

```bash
ate create actor s3-signed-3 -a aws-fed --template s3-agent-signed
./walkthrough.sh proxy s3-signed-3
curl -s -X POST localhost:18087/list -d '{"prefix":"actor/aws-fed/s3-signed-3/"}' | jq -r .message
curl -s localhost:18085/whoami | jq -r .message
```

```
Could not connect to the endpoint URL: "https://substrate-aws-fed-federation-databucket-v6zeoyhjlv99.s3.us-west-2.amazonaws.com/?list-type=2&prefix=actor%2Faws-fed%2Fs3-signed-3%2F&encoding-type=url"
Could not connect to the endpoint URL: "https://sts.us-west-2.amazonaws.com/"
```

Look for: `s3-signed-3` has no egress policy, so DNS refuses S3, as for `s3-agent-3` in broker step 5.2. And no signed actor can reach STS, so none can get credentials of its own.

### 4.3 Suspend and resume: nothing to carry over

**[laptop]**

```bash
ate suspend actor s3-signed-1 -a aws-fed --mode sync
curl -s -X POST localhost:18085/list -d '{"prefix":"actor/aws-fed/s3-signed-1/"}' | jq -c
ate get actor s3-signed-1 -a aws-fed
```

Look for: `ACTOR_STATE_SUSPENDED`, then the listing (the request resumed the actor), then `ACTOR_STATE_RUNNING`. Unlike broker step 6, the snapshot holds no AWS credentials. The gateway's cache has them, per actor, and the gateway exchanges again up to five minutes before they expire.

## Step 5: What the gateway and AWS saw

The gateway logs every S3 request it signed, with the actor it came from. CloudTrail shows one `AssumeRoleWithWebIdentity` per actor, from the cluster's address. CloudTrail is 5 to 15 minutes behind.

### 5.1 The requests the gateway signed

**[laptop]**

```bash
./walkthrough.sh logs signing 30
```

```
2026-12-08T00:21:51  200  POST   /actor/aws-fed/s3-signed-1/multi.bin?…                      aws-fed/s3-signed-1
2026-12-08T00:26:26  200  PUT    /actor/aws-fed/s3-signed-2/notes.txt                          aws-fed/s3-signed-2
2026-12-08T00:26:27  403  GET    /actor/aws-fed/s3-signed-1/notes.txt                          aws-fed/s3-signed-2
2026-12-08T00:26:27  403  GET    /?…                                                         aws-fed/s3-signed-2
2026-12-08T00:27:33  400  GET    /actor/aws-fed/s3-signed-1/notes.txt?…                      aws-fed/s3-signed-1
2026-12-08T00:28:14  200  GET    /?…                                                         aws-fed/s3-signed-1
```

Look for: 200s for each actor's own prefix, the 403s from 3.5, and the 400 from 4.1. The gateway terminated TLS for S3, so unlike broker step 4.2 it logs every S3 request and the actor it came from.

### 5.2 AssumeRoleWithWebIdentity in CloudTrail, last hour

**[laptop]**

```bash
./walkthrough.sh trail 60
```

```
2026-12-09T21:11:56Z  ok                    user=actor/aws-fed/s3-signed-1        session=aws-fed.s3-signed-1  akid=ASIAY2NDMREDX2SYEVJJ from=72.208.175.26
2026-12-09T21:12:09Z  ok                    user=actor/aws-fed/s3-signed-2        session=aws-fed.s3-signed-2  akid=ASIAY2NDMRED24EUW37T from=72.208.175.26
```

Look for: one `ok` event per signed actor, `user=actor/aws-fed/s3-signed-1` with `session=aws-fed.s3-signed-1`, and the same for `s3-signed-2`. One exchange each covers all of that actor's requests in this step, because the gateway caches the credentials. These are the gateway's exchanges, so `from` is the cluster's egress address (your public address on kind), not the Lambda's as in broker step 8.2.

In the AWS console (us-west-2):
- **CloudTrail → Event history**: Event name = `AssumeRoleWithWebIdentity`. The gateway's exchanges carry the same `userIdentity` (the actor's `sub`) as the broker's, from the cluster's address.

## Step 6: Optional experiment: stock AgentGateway signs with one shared session

This step is optional, and runs after step 3. It asks what released AgentGateway can do without the patch. Stock v1.8.1 has no web identity, so this step gives it one hour of credentials for a test role. It then signs every actor's requests with that one shared session, so AWS can't tell the actors apart: this isn't federation. What it shows is whether stock AgentGateway's signing works with the payload hashes the SDK declares, which is the evidence for the patch's second change. It uses step 3's `s3-signed-1`, and 6.9 puts gateway federation back.

### 6.1 Stock AgentGateway in the egress gateway

**[laptop]**

```bash
scripts/72-gateway-config.sh off
scripts/70-agentgateway.sh
```

Look for: `configmap … replaced` with the shipped configuration, then `agentgateway:v1.8.1` on `atenet-egress` and `atenet-router`, or "already runs". Stock AgentGateway rejects step 2's `webIdentity` route, so the first command removes it; otherwise the stock pod can't start and the rollout times out. The script waits until the old pods are gone, which can take a few minutes on kind. Substrate v1.0.1 ships v1.7.0; running `kubectl ate install` again puts that back. Broker federation works the same on v1.8.1.

### 6.2 A test role for the gateway

**[laptop]** ⏱ about a minute

```bash
scripts/71-shared-session-role.sh
```

Look for: `Successfully created/updated stack`, then the role's ARN. `aws/shared-session-role.yaml` creates a role that principals in your account may assume, with access to `gateway-signed/` in the data bucket and nothing else. Steps 2 to 5 don't use it.

### 6.3 Give the gateway one hour of the role's credentials

**[laptop]**

```bash
scripts/72-gateway-config.sh shared-session
```

Look for: `Configuration is valid!`, then `configmap/atenet-egress-agentgateway-config configured` and the rollout. The script assumes the test role for an hour, adds a signing route to the egress gateway's configuration, validates it with the image the gateway runs, and restarts the gateway. The credentials sit in the ConfigMap until they expire; rerun the script to renew them. `kubectl ate install` would put the shipped configuration back, and `./walkthrough.sh reset` turns signing off.

### 6.4 The signing route

**[laptop]**

```bash
yq '.binds[0].listeners[0].routes[0] | {"name": .name, "hostnames": .hostnames, "removes": .policies.requestHeaderModifier.remove, "signsWith": (.backends[0].policies.backendAuth.aws | del(.secretAccessKey, .sessionToken))}' .state/egress-config.shared-session.yaml
```

Look for: a route named `aws-s3-signing` for `*.s3.us-west-2.amazonaws.com` and `s3.us-west-2.amazonaws.com`, ahead of the gateway's catch-all route. It's a copy of the catch-all, so it keeps `substrateEgress`: the actor's identity is checked and its egress policy still applies. It removes the SDK's `authorization`, `x-amz-date`, and `x-amz-security-token`, and `backendAuth.aws` signs with the test role's `ASIA…` key, region `us-west-2`, service `s3`.

### 6.5 S3, with the SDK's default settings

**[laptop]**

```bash
curl -s -X POST localhost:18085/put -d '{"key":"gateway-signed/notes.txt","body":"signed by stock AgentGateway"}' | jq -c
curl -s -X POST localhost:18085/list -d '{"prefix":"gateway-signed/"}' | jq -c
```

```
{"error":"SignatureDoesNotMatch","message":"The request signature we calculated does not match the signature you provided. Check your key and signing method."}
{"keys":[]}
```

Look for: `SignatureDoesNotMatch` on the put, and an empty listing that succeeds. boto3's default upload declares `STREAMING-UNSIGNED-PAYLOAD-TRAILER` in `x-amz-content-sha256`. Stock AgentGateway buffers the body and signs its hash, while the request still carries the client's declared value, so S3 computes a different signature. The list declares the empty body's SHA-256, which is what stock AgentGateway signs, so it works. Released AgentGateway can't sign the SDK's default uploads: that's why the patch signs the declared hash.

### 6.6 The same put, with the SDK declaring the body's hash

**[laptop]**

```bash
curl -s -X POST localhost:18085/put -d '{"key":"gateway-signed/hashed.txt","body":"signed by stock AgentGateway","payloadSigning":true,"checksum":"when_required"}' | jq -c
```

```
{"put":"s3://substrate-aws-fed-federation-databucket-v6zeoyhjlv99/gateway-signed/hashed.txt","bytes":28}
```

Look for: the put succeeds. With `payloadSigning` and `checksum: when_required`, the SDK declares the body's SHA-256, which is the same hash stock AgentGateway signs. `payloadSigning` alone isn't enough: with the default checksum, boto3 still uploads with a streaming trailer.

### 6.7 A 5 MiB put, over the gateway's 2 MiB buffer

**[laptop]**

```bash
curl -s -X POST localhost:18085/put -d '{"key":"gateway-signed/big.bin","size":5242880,"payloadSigning":true,"checksum":"when_required"}' | jq -c
```

```
{"error":"500","message":"Internal Server Error"}
```

Look for: a 500 from the gateway. Stock AgentGateway buffers the whole body to sign it, up to `maxBufferSize` (2 MiB by default), so it refuses a larger body before it reaches S3. Its log says `backend authentication failed: request body exceeds buffer limit of 2097152 bytes`. boto3 retries a 500, so the log has three of them.

### 6.8 The requests the gateway signed

**[laptop]**

```bash
./walkthrough.sh logs signing 10
```

```
2026-12-09T21:24:49  403  PUT    /gateway-signed/notes.txt                                     aws-fed/s3-signed-1
2026-12-09T21:24:49  200  GET    /?…                                                         aws-fed/s3-signed-1
2026-12-09T21:24:49  200  PUT    /gateway-signed/hashed.txt                                    aws-fed/s3-signed-1
2026-12-09T21:24:50  500  PUT    /gateway-signed/big.bin                                       aws-fed/s3-signed-1
2026-12-09T21:24:50  500  PUT    /gateway-signed/big.bin                                       aws-fed/s3-signed-1
2026-12-09T21:24:50  500  PUT    /gateway-signed/big.bin                                       aws-fed/s3-signed-1
```

Look for: one line per S3 request on the `aws-s3-signing` route, with its status and the actor it came from. AWS saw only the test role's session for all of them.

### 6.9 Back to gateway federation

**[laptop]**

```bash
AGW_IMAGE="$(tail -1 .state/agw-image.txt)" scripts/70-agentgateway.sh
scripts/72-gateway-config.sh web-identity
```

Look for: the patched image on `atenet-egress` and `atenet-router`, then `Configuration is valid!` and the rollout. The gateway is back where step 5 left it.


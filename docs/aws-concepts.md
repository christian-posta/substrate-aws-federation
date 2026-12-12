# AWS concepts used here

This POC depends on a handful of AWS pieces. This page defines each one and goes into the detail this POC needs, with the real values from the walkthrough. If you know IAM federation, skip to [how the two approaches use them](#how-the-two-approaches-use-them).

## The pattern: OIDC federation

This POC uses AWS's standard way to give a workload outside AWS a role session: you set up trust in an identity provider ahead of time, then exchange that provider's JWTs for role sessions at runtime. Google Cloud calls this workload identity federation. AWS calls it OIDC federation, or web identity federation.

**Set up once, ahead of time** (walkthrough step 1; `scripts/10-aws-issuer.sh`, `40-publish-issuer.sh`, and `50-aws-federation.sh`):
1. Publish the issuer: an OIDC discovery document and key set at a public HTTPS URL. Here, Substrate's actor JWT issuer, copied to CloudFront.
2. Create an IAM OIDC identity provider for that issuer, with the audiences it accepts.
3. Create a role whose trust policy allows `AssumeRoleWithWebIdentity` from that provider, with conditions on the JWT's `sub` and `aud`. Its permissions policy says what sessions may do.

**At runtime, every time:** something presents a fresh JWT from that issuer to STS `AssumeRoleWithWebIdentity`. STS checks it against that setup and returns a role session. AWS never calls the workload, and no AWS key is stored anywhere.

"Web identity" is historical. The call was first built for mobile and web apps signing users in with Google, Facebook, or Amazon, and AWS now points those apps to Cognito. Today it's mostly used by workloads:
- EKS service account roles (IRSA): a pod's projected service account token is the JWT.
- CI systems: GitHub Actions, GitLab, and Terraform Cloud mint an OIDC token per job.
- Any Kubernetes cluster or SPIFFE deployment that publishes OIDC discovery. Substrate's actor JWTs in this POC are the same pattern.

Related AWS options, for comparison. This POC uses none of them:
- **EKS Pod Identity** (`AssumeRoleForPodIdentity`): EKS only, with no OIDC provider to set up. broker-federation.md's [container credential provider](broker-federation.md#the-container-credential-provider) section shows it.
- **IAM Roles Anywhere:** the same idea with X.509 certificates instead of JWTs. It could fit Substrate's `worker-for-actor` certificates.
- **`AssumeRoleWithSAML`:** for human single sign-on, not workloads.

Substrate is the identity provider here, and AWS trusts its issuer. The two approaches differ only in who presents the actor's JWT to STS: the broker in broker federation, or the egress gateway in gateway federation. The rest of this page defines each piece.

## Who AWS trusts

- **IAM OIDC identity provider.** An IAM resource that tells AWS to trust JWTs from one issuer. It holds the issuer URL and a list of allowed audiences (`ClientIdList`). This POC's provider is `arn:aws:iam::606469916935:oidc-provider/d3l6degu2gkqs3.cloudfront.net`, with audience `sts.amazonaws.com` (walkthrough 1.3). When STS gets a JWT from this issuer, it fetches the issuer's discovery document (`/.well-known/openid-configuration`) and key set (`jwks_uri`) and checks the signature. AWS must reach both over HTTPS with a publicly trusted certificate. Substrate's `ate-idp-server` serves them inside the cluster, so `scripts/40-publish-issuer.sh` copies them to S3 behind CloudFront. Nothing in AWS calls the cluster.
- **IAM role.** An AWS identity with permissions but no password or long-term keys. Something has to *assume* it to use it. A role has two policies:
  - its **trust policy**, who may assume it and how;
  - its **permissions policy**, what a session of the role may do.

  This POC has one role for every actor, `substrate-aws-fed-federation-ActorRole-aUT6u80ByLev`, with `MaxSessionDuration: 3600`.
- **The actor role's trust policy.** This is the policy that decides who may get a session of the actor role. It has one statement (walkthrough 1.4):

  ```json
  "Principal": {"Federated": "arn:aws:iam::606469916935:oidc-provider/d3l6degu2gkqs3.cloudfront.net"},
  "Action": "sts:AssumeRoleWithWebIdentity",
  "Condition": {
    "StringEquals": {"d3l6degu2gkqs3.cloudfront.net:aud": "sts.amazonaws.com"},
    "StringLike":   {"d3l6degu2gkqs3.cloudfront.net:sub": "actor/aws-fed/*"}
  }
  ```

  Read it as: *allow `AssumeRoleWithWebIdentity` for a JWT from Substrate's issuer, if the JWT was minted for STS and names an actor in atespace `aws-fed`.*
  - `Principal` names the OIDC provider, not an AWS account or user. The caller is whoever presents a JWT that this issuer signed.
  - `Action` allows only `AssumeRoleWithWebIdentity`, so no AWS identity can use the role through `AssumeRole`.
  - The `aud` condition requires a JWT minted for STS. An actor JWT minted for some other service, with a different audience, can't be replayed here.
  - The `sub` condition is a wildcard match on the actor's name. Substrate sets `sub` to `actor/<atespace>/<name>`.

  | JWT `sub` | Allowed? |
  |---|---|
  | `actor/aws-fed/s3-agent-1` | yes |
  | `actor/aws-fed/s3-signed-2` | yes |
  | `actor/aws-fed-other/intruder-1` | no: `aws-fed-other/…` doesn't match `aws-fed/*` (broker walkthrough 5.4) |
  | a JWT signed by some other key | no: STS rejects the signature before reading the policy (broker walkthrough 5.1) |

  So yes: any actor in atespace `aws-fed` may assume the role. Two things keep that safe:
  - **The actor never makes the call itself.** It never holds a JWT. Only the egress gateway may mint actor JWTs, and only for the actor whose connection it carries. The broker or the gateway then calls STS with it. An actor can't get a JWT that names another actor.
  - **Getting a session isn't getting access.** The trust policy only decides who gets in. The permissions policy (below) decides what each session may touch, and through `${sub}`, that's only the actor's own prefix.

  To narrow who gets in, tighten the `sub` condition, for example `StringEquals` on `actor/aws-fed/s3-agent-1` for a role only that actor may use. The JWT carries no template or label to match on.
- **Policy variables.** A permissions policy can include a value from the caller's session, written `${...}`, and AWS fills it in for each request. A web identity session carries the JWT's `sub` as `${d3l6degu2gkqs3.cloudfront.net:sub}`. The actor role's permissions use it to limit each session to its own prefix:

  ```
  arn:aws:s3:::<bucket>/${d3l6degu2gkqs3.cloudfront.net:sub}/*     →  actor/aws-fed/s3-agent-1/*
  ```

  That's why one role serves every actor. The role decides what kind of access, and the JWT's `sub` decides where. [Per-actor isolation with `${sub}`](#per-actor-isolation-with-sub) goes through it with examples.
- **`aws:SourceIp`.** A global condition key: the public address a request came from. Broker walkthrough step 7 adds it to the role's permissions so copied credentials work only from the cluster's egress address. It limits only what the policy grants: `sts:GetCallerIdentity` needs no permission, so it still works from anywhere. It's also absent for requests through a VPC endpoint, which is why the POC leaves the condition out entirely unless `ALLOWED_SOURCE_CIDR` is set.

## Per-actor isolation with `${sub}`

Every actor uses the same role and the same permissions policy, yet each one can reach only its own objects. The policy doesn't list actors. It names one path pattern with a variable in it, and AWS fills in the variable from the session that signed each request.

![One role and one policy: AWS fills in each session's sub, so s3-agent-1's session may reach only actor/aws-fed/s3-agent-1/* and s3-agent-2's only actor/aws-fed/s3-agent-2/*](diagrams/sub-isolation.png)

### The role, complete

This is everything on the actor role, as `aws iam get-role` and `aws iam get-role-policy` show it. Nothing else grants it anything: it has one inline policy and no attached managed policies.

| Setting | Value |
|---|---|
| Name | `substrate-aws-fed-federation-ActorRole-aUT6u80ByLev` |
| ARN | `arn:aws:iam::606469916935:role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev` |
| Maximum session | 3600 seconds |
| Inline policies | `own-prefix` |
| Attached managed policies | none |

**Trust policy: who may get a session of the role.**

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Principal": {"Federated": "arn:aws:iam::606469916935:oidc-provider/d3l6degu2gkqs3.cloudfront.net"},
      "Action": "sts:AssumeRoleWithWebIdentity",
      "Condition": {
        "StringEquals": {"d3l6degu2gkqs3.cloudfront.net:aud": "sts.amazonaws.com"},
        "StringLike": {"d3l6degu2gkqs3.cloudfront.net:sub": "actor/aws-fed/*"}
      }
    }
  ]
}
```

**Permissions policy `own-prefix`: what a session may do.**

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "ObjectsUnderOwnPrefix",
      "Effect": "Allow",
      "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"],
      "Resource": "arn:aws:s3:::substrate-aws-fed-federation-databucket-v6zeoyhjlv99/${d3l6degu2gkqs3.cloudfront.net:sub}/*"
    },
    {
      "Sid": "ListOwnPrefix",
      "Effect": "Allow",
      "Action": "s3:ListBucket",
      "Resource": "arn:aws:s3:::substrate-aws-fed-federation-databucket-v6zeoyhjlv99",
      "Condition": {"StringLike": {"s3:prefix": ["${d3l6degu2gkqs3.cloudfront.net:sub}/*"]}}
    }
  ]
}
```

AWS evaluates the two policies at different times:

1. **When someone calls `AssumeRoleWithWebIdentity`,** the trust policy decides whether to create a session at all.
2. **On every request made with a session,** the permissions policy decides whether to allow it, with `${…:sub}` filled in from that session.

Broker walkthrough step 7 can add an `aws:SourceIp` condition to both statements (`ALLOWED_SOURCE_CIDR`). It isn't there now.

### Step 1: who gets a session (the trust policy)

STS checks the JWT's signature against the issuer's keys, its `aud` against the condition, and its `sub` against `actor/aws-fed/*`. Results from the walkthroughs (broker, unless it says gateway):

| JWT | Result | Where |
|---|---|---|
| `sub=actor/aws-fed/s3-agent-1`, `aud=sts.amazonaws.com`, minted by the gateway | session `aws-fed.s3-agent-1` | 3.1 |
| `sub=actor/aws-fed/s3-signed-2`, minted by the gateway | session `aws-fed.s3-signed-2` | gateway 5.2 |
| `sub=actor/aws-fed-other/intruder-1`, minted by the gateway | `AccessDenied`: `Not authorized to perform sts:AssumeRoleWithWebIdentity`. `aws-fed-other/…` doesn't match `aws-fed/*`. | 5.4 |
| claims `sub=actor/aws-fed/s3-agent-1`, but no key signed it | `InvalidIdentityToken`: STS rejects it before reading the trust policy | 5.1 |

So any actor in atespace `aws-fed` gets a session, and nothing else does. Each session carries its actor's `sub`.

### Where `sub` comes from

The value is attached to the session, not to the request:

1. The egress gateway knows which actor holds the connection, from the `worker-for-actor` certificate `atunnel` presents.
2. It mints a JWT for that actor: `sub=actor/aws-fed/s3-agent-1`.
3. STS verifies the JWT in `AssumeRoleWithWebIdentity` and records its `sub` with the new session. The session's access key ID, `ASIA…`, now stands for that `sub`.
4. Every request signed with that session's key carries the session's context. When AWS evaluates the role's policy for the request, `${d3l6degu2gkqs3.cloudfront.net:sub}` becomes `actor/aws-fed/s3-agent-1`.

A request can name any key it likes, but it can't change which session signed it. An actor can't get a session for another `sub` either: it never holds a JWT, and the gateway mints one only for the actor whose connection it carries.

### Step 2: what each session may do (the permissions policy)

The two statements in `own-prefix`:

- **`ObjectsUnderOwnPrefix`** covers reading, writing, and deleting objects. Object actions apply to an object's ARN, `arn:aws:s3:::<bucket>/<key>`, so the variable goes in the `Resource`. For `s3-agent-1`'s session it reads `arn:aws:s3:::<bucket>/actor/aws-fed/s3-agent-1/*`.
- **`ListOwnPrefix`** covers listing. Listing is an action on the bucket, not on keys, so the resource is the bucket and the variable goes in a condition on the request's `prefix` parameter. For `s3-agent-1`'s session, the prefix must match `actor/aws-fed/s3-agent-1/*`.
- **Anything else is denied.** IAM allows only what some statement allows. There's no deny statement; a request no statement allows gets `AccessDenied`.

The bucket's keys are laid out as `actor/<atespace>/<name>/` on purpose: that's exactly Substrate's `sub`, so `${…:sub}/*` is the actor's own prefix.

These requests were sent to AWS on 2026-12-09 with the real role sessions of two broker federation actors, using the AWS CLI with the credentials each actor's SDK held. Every row is AWS's actual answer.

**Allowed**

| Session | Request | Why |
|---|---|---|
| `aws-fed.s3-agent-1` | `PutObject actor/aws-fed/s3-agent-1/notes.txt` | the key matches `actor/aws-fed/s3-agent-1/*` |
| `aws-fed.s3-agent-1` | `PutObject actor/aws-fed/s3-agent-1/reports/2026/q4.csv` | `*` matches any depth below the prefix |
| `aws-fed.s3-agent-1` | `GetObject actor/aws-fed/s3-agent-1/notes.txt` | same statement |
| `aws-fed.s3-agent-1` | `DeleteObject actor/aws-fed/s3-agent-1/notes.txt` | same statement |
| `aws-fed.s3-agent-1` | `ListObjectsV2`, prefix `actor/aws-fed/s3-agent-1/` | the prefix matches `actor/aws-fed/s3-agent-1/*` |
| `aws-fed.s3-agent-1` | `ListObjectsV2`, prefix `actor/aws-fed/s3-agent-1/reports/` | so does a deeper prefix |
| `aws-fed.s3-agent-2` | `PutObject actor/aws-fed/s3-agent-2/notes.txt` | its own session, its own prefix |
| `aws-fed.s3-agent-1` | `sts:GetCallerIdentity` | needs no permission at all |

**Denied, all with `AccessDenied`**

| Session | Request | Why |
|---|---|---|
| `aws-fed.s3-agent-1` | `GetObject actor/aws-fed/s3-agent-2/notes.txt` | the key doesn't match `actor/aws-fed/s3-agent-1/*` |
| `aws-fed.s3-agent-1` | `PutObject actor/aws-fed/s3-agent-2/notes.txt` | same |
| `aws-fed.s3-agent-1` | `DeleteObject actor/aws-fed/s3-agent-2/notes.txt` | same |
| `aws-fed.s3-agent-1` | `ListObjectsV2`, prefix `actor/aws-fed/s3-agent-2/` | the prefix doesn't match `actor/aws-fed/s3-agent-1/*` |
| `aws-fed.s3-agent-1` | `ListObjectsV2`, prefix `actor/aws-fed/` | too broad: it would list every actor's keys |
| `aws-fed.s3-agent-1` | `ListObjectsV2`, no prefix | no prefix, so the condition can't match |
| `aws-fed.s3-agent-1` | `PutObject actor/aws-fed/s3-agent-10/notes.txt` | `s3-agent-10/` isn't under `s3-agent-1/`: the `/` in the pattern matters |
| `aws-fed.s3-agent-1` | `PutObject gateway-signed/notes.txt` | outside `actor/…` entirely |
| `aws-fed.s3-agent-1` | `PutObjectAcl actor/aws-fed/s3-agent-1/notes.txt` | its own object, but `s3:PutObjectAcl` isn't an allowed action |
| `aws-fed.s3-agent-1` | `ListBuckets` | not an allowed action |
| `aws-fed.s3-agent-1` | `sts:AssumeRole` on the actor role | not an allowed action, so a session can't get another session |
| `aws-fed.s3-agent-2` | `GetObject actor/aws-fed/s3-agent-1/notes.txt` | the key doesn't match `actor/aws-fed/s3-agent-2/*` (also broker walkthrough 3.3) |
| `aws-fed.s3-agent-2` | `ListObjectsV2`, prefix `actor/aws-fed/s3-agent-1/` | the prefix doesn't match `actor/aws-fed/s3-agent-2/*` |

The denials name the session, which shows which `sub` AWS used:

```
User: arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-agent-1 is not authorized to perform: s3:GetObject on resource: "arn:aws:s3:::substrate-aws-fed-federation-databucket-v6zeoyhjlv99/actor/aws-fed/s3-agent-2/notes.txt" because no identity-based policy allows the s3:GetObject action
```

```
User: arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-agent-1 is not authorized to perform: s3:ListBucket on resource: "arn:aws:s3:::substrate-aws-fed-federation-databucket-v6zeoyhjlv99" because no identity-based policy allows the s3:ListBucket action
```

Gateway federation gives the same answers. The gateway's session for `s3-signed-2` carries `sub=actor/aws-fed/s3-signed-2`, so its denial in gateway walkthrough 3.5 reads the same way.

When we tried IAM's policy simulator (`aws iam simulate-custom-policy`) with `sub` given as a context value, it answered `implicitDeny` for every row, including the ones AWS allows. Test this kind of policy with real sessions, as above.

### Building other policies on `sub`

The same idea works for anything whose resource name or request parameters can contain the actor's `sub`. These examples aren't deployed in the POC; they show the shape. `<issuer>` stands for `d3l6degu2gkqs3.cloudfront.net`.

**A shared area next to the private one.** Every actor may read `shared/`, and only its own prefix is writable. A statement without the variable applies to every session of the role:

```json
{
  "Effect": "Allow",
  "Action": "s3:GetObject",
  "Resource": "arn:aws:s3:::<bucket>/shared/*"
}
```

**One role for several atespaces, with an area per atespace.** Policy variables replace the whole value, so a policy can't pull the atespace out of `sub`. It can match `sub` with a wildcard in a condition instead. Here the role's trust policy allows `actor/team-a/*` and `actor/team-b/*`, and only team A's actors may read `teams/team-a/`:

```json
{
  "Effect": "Allow",
  "Action": "s3:GetObject",
  "Resource": "arn:aws:s3:::<bucket>/teams/team-a/*",
  "Condition": {"StringLike": {"<issuer>:sub": "actor/team-a/*"}}
}
```

**DynamoDB items keyed by actor.** If a table's partition key is the actor's `sub`, `dynamodb:LeadingKeys` limits each actor to its own items:

```json
{
  "Effect": "Allow",
  "Action": ["dynamodb:GetItem", "dynamodb:PutItem", "dynamodb:Query"],
  "Resource": "arn:aws:dynamodb:us-west-2:606469916935:table/actor-state",
  "Condition": {"ForAllValues:StringEquals": {"dynamodb:LeadingKeys": ["${<issuer>:sub}"]}}
}
```

**Secrets per actor.** Secrets Manager names can contain `/`, so secrets named after the actor's `sub` can be limited the same way as S3 keys:

```json
{
  "Effect": "Allow",
  "Action": "secretsmanager:GetSecretValue",
  "Resource": "arn:aws:secretsmanager:us-west-2:606469916935:secret:${<issuer>:sub}/*"
}
```

### Limits

- **Only standard claims are available.** AWS exposes a few standard claims from an OIDC JWT, such as `sub` and `aud`, as condition keys and variables. It doesn't expose custom claims, so Substrate's `actor.ate.dev` claim, with the actor's UID, can't be used in a policy.
- **No string functions.** A variable stands for the whole `sub`. Matching part of it, such as the atespace, takes a wildcard condition like the one above.
- **`sub` names the actor, not one incarnation of it.** It's `actor/<atespace>/<name>`, with no UID. An actor deleted and created again with the same name gets the same `sub`, so it can reach the objects its predecessor left. Clean up an actor's prefix when you delete it, or don't reuse names.
- **The key layout has to follow `sub`.** Isolation works because the objects live under the actor's `sub`. An object an actor wrote somewhere else isn't covered by `${sub}` at all.

## Getting credentials: STS

- **STS (Security Token Service).** The AWS service that hands out temporary credentials. The POC uses the regional endpoint, `sts.us-west-2.amazonaws.com`.
- **Temporary credentials.** What assuming a role returns: an access key ID, a secret access key, a session token, and an expiration time. A temporary access key ID starts with `ASIA`; a long-term IAM user key starts with `AKIA`. Gateway federation's placeholder, `AKIAPLACEHOLDER00000`, only has to look like a key to the SDK. The secret key never travels on the wire; the session token does (see SigV4).
- **Role session and session name.** One set of temporary credentials is a *role session*. The caller names it when it assumes the role (2 to 64 characters from `[\w+=,.@-]`). The name appears in the session's ARN, and so in every error and CloudTrail entry for calls made with it:

  ```
  arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-signed-2
  ```

  Both approaches name the session `<atespace>.<actor>`, so an `AccessDenied` says which actor was refused (broker walkthrough 3.3, gateway walkthrough 3.5). AWS doesn't choose the name: it's the `RoleSessionName` parameter of the STS call, and our code builds it. The broker takes the JWT's `sub`, drops `actor/`, and turns `/` into `.` (`broker/app.py`), because a session name can't contain `/`. The patched gateway builds it from the same actor identity it puts in the JWT, unless its route's `sessionName` sets a fixed name or a CEL expression over the JWT's claims. AWS compares the name with the JWT only when the JWT has an `https://aws.amazon.com/role_session_name` claim, and Substrate's JWT doesn't, so STS checks only the format. An EKS pod's SDK, for comparison, names its sessions `botocore-session-<timestamp>`. IAM can use the name, in `aws:userid` (`<role ID>:<session name>`) and in resource policies that name an assumed-role ARN, but nothing in the POC's policies does: here it's a label for people reading errors and CloudTrail. [How the gateway names each actor's session](gateway-federation.md#how-the-gateway-names-each-actors-session) shows the CloudTrail record and what a policy keyed on the name would trust. What AWS takes from the JWT on its own is `sub`: STS keeps it with the session, CloudTrail records it as the web identity user, and the role's policy reads it as `${d3l6degu2gkqs3.cloudfront.net:sub}` (see [Per-actor isolation](#per-actor-isolation-with-sub)).
- **`AssumeRoleWithWebIdentity`.** The STS call at the center of this POC. It trades a JWT for temporary credentials for a role. It doesn't touch S3 or any other service: it's how you get credentials, and the credentials are what call S3, within the role's permissions.

  The request carries the role ARN, a session name, the JWT, and optionally a duration (900 seconds up to the role's `MaxSessionDuration`). The caller always names the role: STS doesn't choose one from the JWT, and the OIDC provider holds no mapping from tokens to roles. The trust policy only decides whether this JWT may assume the role that was named. So whoever makes the call keeps the role's ARN in its configuration: the broker's `ROLE_ARN`, the egress gateway's `roleArn`, or `AWS_ROLE_ARN` in an EKS pod. Naming a role grants nothing; with a JWT the trust policy doesn't allow, STS answers `AccessDenied`. The same call from the AWS CLI:

  ```bash
  aws sts assume-role-with-web-identity \
    --role-arn arn:aws:iam::606469916935:role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev \
    --role-session-name aws-fed.s3-agent-1 \
    --web-identity-token eyJhbGciOiJSUzI1NiIs…   # the actor JWT
  ```

  STS checks:
  1. the JWT's `iss` matches an OIDC provider in the role's account;
  2. the signature, against the issuer's key set;
  3. `exp`, and `aud` against the provider's audiences;
  4. the role's trust policy, including the `sub` and `aud` conditions.

  Then it returns a role session. The key ID and expiry are from the walkthrough run; the secret and session token are cut:

  ```json
  {
    "Credentials": {
      "AccessKeyId": "ASIAY2NDMRED4KSY6NFA",
      "SecretAccessKey": "…",
      "SessionToken": "…",
      "Expiration": "2026-12-05T00:53:11Z"
    },
    "AssumedRoleUser": {"Arn": "arn:aws:sts::606469916935:assumed-role/substrate-aws-fed-federation-ActorRole-aUT6u80ByLev/aws-fed.s3-agent-1"},
    "SubjectFromWebIdentityToken": "actor/aws-fed/s3-agent-1"
  }
  ```

  Whoever holds those three credential values can sign AWS requests as that session until it expires, and do only what the role's permissions policy allows. AWS keeps the JWT's `sub` with the session, which is how `${sub}` in that policy resolves to the actor's own prefix. To keep going after it expires, the caller calls again with a fresh JWT.

  The call is **unsigned**: the caller needs no AWS credentials, only a JWT that passes those checks. That's what lets a workload outside AWS get AWS credentials with no AWS key stored anywhere, and it's why the broker holds no credentials, and the egress gateway doesn't either. EKS service account roles (IRSA) and GitHub Actions' OIDC login work the same way. It also means anyone who holds a valid JWT can make the call, which is why the actor never holds one. In broker federation the broker makes the call (`broker/app.py`); in gateway federation the egress gateway does.
- **`AssumeRole`.** The ordinary way to assume a role. Unlike `AssumeRoleWithWebIdentity`, the caller signs it with AWS credentials it already has, and the role's trust policy names AWS principals. The POC uses it only in gateway walkthrough step 6's shared-session experiment: `scripts/72-gateway-config.sh shared-session` runs `aws sts assume-role` with your own AWS session, and the test role trusts any principal in the account.
- **`GetCallerIdentity`.** Returns the ARN of whoever signed the request. It needs no permissions. The actor's `/whoami` route uses it to show which session the SDK holds.

## Calling AWS: signing

- **SigV4 (Signature Version 4).** How every AWS API request proves who sent it. The signer derives a key from the secret key, the date, the region, and the service. With that key it signs a canonical form of the request: the method, the path and query, the headers it chose, and a hash of the body. The request carries:

  | Header | Holds |
  |---|---|
  | `Authorization` | `AWS4-HMAC-SHA256 Credential=<key ID>/<date>/<region>/<service>/aws4_request, SignedHeaders=…, Signature=…` |
  | `X-Amz-Date` | the signing time; AWS rejects requests too far from it |
  | `X-Amz-Security-Token` | the session token, for temporary credentials |
  | `X-Amz-Content-SHA256` | the body's hash, or a word saying it isn't signed (S3 only, below) |

  AWS recomputes the signature with its copy of the secret. Every request has a different signature, so no fixed header can stand in for one. That's why the egress gateway can't simply add a credential the way it adds a bearer token. Either the actor's SDK signs with real credentials (broker federation), or the gateway removes the SDK's signature and signs again (gateway federation). Real captures are in broker-federation.md's [container credential provider](broker-federation.md#the-container-credential-provider) section and gateway-federation.md's [request before and after the gateway](gateway-federation.md#the-request-before-and-after-the-gateway).
- **`X-Amz-Content-SHA256`.** S3 requires it on every request. It holds one of:
  - the hex SHA-256 of the body, so the body is signed;
  - `UNSIGNED-PAYLOAD`, so the body isn't signed; TLS already protects it;
  - `STREAMING-UNSIGNED-PAYLOAD-TRAILER`, for an unsigned body sent in chunks (`aws-chunked`), with a checksum at the end. boto3 uses this for uploads over HTTPS by default, and signs the empty body's hash on reads (table in [gateway-federation.md](gateway-federation.md#the-request-before-and-after-the-gateway));
  - `STREAMING-AWS4-HMAC-SHA256-PAYLOAD` and similar, where every chunk carries its own signature chained from the signing key.

  The signature covers this header, so the signer has to sign the value the request actually carries. Gateway federation's second AgentGateway change is about exactly this. It signs the declared value and refuses the chunk-signed forms, since those need the client's key for every chunk.
- **Presigned URL.** A SigV4 signature in the query string (`X-Amz-Algorithm`, `X-Amz-Credential`, `X-Amz-Signature`, …) instead of headers, so anyone can use the URL until it expires, without credentials. The client computes it locally with the secret key. In gateway federation the client's secret is a placeholder, so presigned URLs don't work (gateway walkthrough 4.1).

## The SDK's side

- **Credential chain.** The order in which an AWS SDK looks for credentials. For boto3, environment variables (`AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`) come first. Later come profiles, a web identity token file (`AWS_WEB_IDENTITY_TOKEN_FILE` with `AWS_ROLE_ARN`), the container credential provider, and finally the EC2 instance metadata service (IMDS). The first source that answers wins.
  - Broker federation sets no keys, so boto3 reaches the container credential provider.
  - Gateway federation sets placeholder keys, so boto3 stops at the environment and never fetches anything.
  - Neither uses the web identity token file, because the actor never has a JWT to put in it.
- **Container credential provider.** The step of the chain that fetches credentials from a URL: `AWS_CONTAINER_CREDENTIALS_FULL_URI`, with `AWS_CONTAINER_AUTHORIZATION_TOKEN` as the `Authorization` header. ECS and EKS Pod Identity use it. Broker federation points it at the broker. broker-federation.md [explains it with real requests](broker-federation.md#the-container-credential-provider).
- **Region.** boto3 reads `AWS_DEFAULT_REGION`, not `AWS_REGION`. Without a region it calls global endpoints (`sts.amazonaws.com`, `<bucket>.s3.amazonaws.com`), which the actors' egress policies don't allow. Both templates set `AWS_DEFAULT_REGION=us-west-2`.

## S3

- **Bucket and keys.** The data bucket is `substrate-aws-fed-federation-databucket-v6zeoyhjlv99`. Each actor's objects live under `actor/<atespace>/<name>/`, which is the JWT's `sub`, so `${…:sub}` in the policy matches it. Gateway walkthrough step 6's experiment writes under `gateway-signed/` instead, the only prefix its test role reaches.
- **Virtual-hosted addressing.** boto3 puts the bucket in the host name: `<bucket>.s3.us-west-2.amazonaws.com`. The egress policies match it with `*.s3.us-west-2.amazonaws.com`. A broker federation actor has a `tlsPassthrough` rule for that host; a gateway federation actor has an `https` rule.
- **`ListBucket` and `s3:prefix`.** Listing is an action on the bucket, not on keys. The role allows it only when the request's `prefix` parameter matches `${…:sub}/*`, so an actor can list only its own prefix.
- **Multipart upload.** Large objects go up in parts: `CreateMultipartUpload`, then each part (at least 5 MiB, except the last), then `CompleteMultipartUpload`. `s3:PutObject` covers all of them. Gateway walkthrough 3.6 uses it to show that gateway federation streams large bodies.

## Audit: CloudTrail

- **CloudTrail.** AWS's audit log. Event history keeps the account's management events, including every `AssumeRoleWithWebIdentity`, for 90 days with no setup. For those events:
  - `userIdentity.userName` is the JWT's `sub`;
  - `responseElements` has the provider, the audience, and the new session's access key ID;
  - `sourceIPAddress` is whoever made the call: the Lambda for broker federation, the cluster's egress address for gateway federation.

  `./walkthrough.sh trail` lists these events. S3 object calls (`GetObject`, `PutObject`) are data events, which CloudTrail doesn't record unless a trail is set up for them. The POC doesn't set one up. To see which actor made each S3 call, it relies on the session's access key ID, or, in gateway federation, on the gateway's own log.

## AWS infrastructure in the POC

- **CloudFormation stacks**, one per concern:
  - `substrate-aws-fed-issuer`: the S3 bucket and CloudFront distribution that publish the issuer;
  - `substrate-aws-fed-federation`: the OIDC provider, the actor role, the data bucket, and the broker;
  - `substrate-aws-fed-shared-session`: gateway walkthrough step 6's test role.
- **CloudFront.** Serves the issuer's discovery document and key set from S3 at `https://d3l6degu2gkqs3.cloudfront.net`, with a public certificate and no domain needed. Substrate's issuer URL can't have a path, so a bare host is required.
- **Lambda function URL.** A public HTTPS endpoint for one Lambda function, with no API Gateway. The broker's URL has `AuthType: NONE`: it answers only with credentials STS issued for a valid JWT, so the URL needs no protection of its own. Gateway federation doesn't use it.

## How the two approaches use them

| | Broker federation | Gateway federation |
|---|---|---|
| OIDC provider, actor role, trust policy, `${sub}` | used | the same, unchanged |
| Who calls `AssumeRoleWithWebIdentity` | the broker Lambda | the egress gateway |
| Who holds the temporary credentials | the actor's SDK, in memory | the gateway, cached per actor |
| How boto3 gets credentials | container credential provider → broker | environment: placeholder `AKIA…` keys |
| Who signs with SigV4 | the actor's SDK | the gateway, after removing the SDK's signature |
| `X-Amz-Content-SHA256` | the SDK's value, signed by the SDK | the SDK's value, signed by the gateway |
| Presigned URLs | work | don't |
| `aws:SourceIp` lock | limits copied credentials to the egress address | not needed: the actor has nothing to copy |
| CloudTrail `sourceIPAddress` of the exchange | the Lambda | the cluster's egress address |
| Egress rule for S3 | `tlsPassthrough` | `https` |

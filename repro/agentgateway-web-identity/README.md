# AgentGateway `webIdentity` with `token.request`

Live test for PR 2 in [docs/agentgateway-prs.md](../../docs/agentgateway-prs.md). Each caller sends their own OIDC token, and the gateway exchanges it at STS (`AssumeRoleWithWebIdentity`) and signs as that caller.

Tokens come from a test IdP, so no Substrate cluster is needed. `scripts/74-test-idp.sh` creates it: an RSA key in `.state/test-idp/`, its discovery document and key set under `/test-idp` on the issuer's CloudFront host, and the `substrate-aws-fed-test-idp` stack (an IAM OIDC provider and a role that gives each `sub` its own `web-identity/<sub>/` prefix in the data bucket). `scripts/75-test-idp-token.sh alice` mints a token.

```bash
scripts/74-test-idp.sh
AGW_BIN=~/rust/agentgateway-awsfed/target/debug/agentgateway repro/agentgateway-web-identity/run.sh
```

`AGW_BIN` must be a build of the `aws-backend-auth-web-identity` branch. The script checks GetCallerIdentity for two callers, a missing, expired, and tampered token, and S3 access to each caller's own prefix and to another's.

Teardown:

```bash
source scripts/lib.sh
aws cloudformation delete-stack --stack-name "${TEST_IDP_STACK}"
aws s3 rm "s3://$(stack_output "${ISSUER_STACK}" BucketName)/test-idp/" --recursive
aws s3 rm "s3://$(stack_output "${FEDERATION_STACK}" DataBucketName)/web-identity/" --recursive
```

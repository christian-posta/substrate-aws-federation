# AgentGateway: S3 uploads through backendAuth.aws

Reproduces PR 1 in [docs/agentgateway-prs.md](../../docs/agentgateway-prs.md) without Substrate. The AWS CLI, with placeholder keys and its default settings, sends S3 requests to AgentGateway over HTTPS. The route removes the CLI's signature and `backendAuth.aws` signs again with your credentials (`config.yaml.tmpl`).

```bash
BUCKET=my-bucket AWS_REGION=us-west-2 ./run.sh                                      # stock v1.8.1
BUCKET=my-bucket AWS_REGION=us-west-2 AGW_BIN=target/debug/agentgateway ./run.sh   # a local build
```

It puts `agentgateway-repro/small.txt` (5 bytes) and `agentgateway-repro/big.bin` (5 MiB) in the bucket, and lists the prefix. On stock v1.8.1, the small put gets `SignatureDoesNotMatch` and the big put a 500 (`request body exceeds buffer limit of 2097152 bytes`). With the fix, all three succeed. Remove the objects with `aws s3 rm --recursive s3://$BUCKET/agentgateway-repro/`.

The client has to use HTTPS: over plain HTTP the CLI signs the payload itself, which hides the first failure.

FROM python:3.13-slim

RUN pip install --no-cache-dir boto3

# botocore verifies TLS against its bundled cacert.pem, and its container
# credential provider ignores AWS_CA_BUNDLE. Point the bundled file at the
# trust bundle Substrate projects into the actor: public roots plus the egress
# gateway's CA, which signs the certificate the actor sees for the broker.
RUN ln -sf /run/ate/egress-trust-bundle/trust-bundle.pem \
      "$(python -c 'import botocore, os; print(os.path.dirname(botocore.__file__))')/cacert.pem"

COPY app.py /app/app.py
ENV PYTHONUNBUFFERED=1
CMD ["python", "/app/app.py"]

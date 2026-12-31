#!/usr/bin/env bats
#
# Tests for scripts/iac/clouds/aws_sign_in.py, the helper that exchanges the
# job's identity token for temporary AWS credentials. A stand-in for the AWS
# library records what the helper asks for and gives the answer the test sets.

load ../../test_helper

setup() {
  make_runner
  mkdir -p "${BATS_TEST_TMPDIR}/library/botocore"
  export CALLS="${BATS_TEST_TMPDIR}/calls.json"
  export IDENTITY_TOKEN="the-identity-token" ROLE="role-to-assume" REGION="eu-west-1"
  export SESSION_SECONDS="3600" SESSION_NAME="iltero-deploy-77-1" ANSWER="credentials"
  cat > "${BATS_TEST_TMPDIR}/library/boto3.py" << 'PYTHON'
import json, os
from botocore.exceptions import ClientError
ANSWER, CALLS = os.environ.get("ANSWER"), os.environ.get("CALLS")

class Client:
    def __init__(self, options):
        self.options = options

    def assume_role_with_web_identity(self, **request):
        config = self.options.pop("config")
        with open(FILES["calls"], "w") as calls:
            json.dump({"client": self.options, "config": config.options, "request": request, "environment": dict(os.environ)}, calls)
        answer = FILES["answer"]
        if answer == "refused":
            raise ClientError({"Error": {"Code": "AccessDenied", "Message": "refused the-identity-token"}, "ResponseMetadata": {"RequestId": "r-1"}})
        if answer == "broken":
            raise RuntimeError("broken the-identity-token")
        secret = "two\nlines" if answer == "two lines" else "secret"
        return {"Credentials": {"AccessKeyId": "key", "SecretAccessKey": secret, "SessionToken": "" if answer == "empty" else "session"}}

FILES = {}

def client(name, **options):
    return Client({"name": name, **options})
PYTHON
  cat > "${BATS_TEST_TMPDIR}/library/botocore/__init__.py" << 'PYTHON'
UNSIGNED = "unsigned"
PYTHON
  cat > "${BATS_TEST_TMPDIR}/library/botocore/config.py" << 'PYTHON'
class Config:
    def __init__(self, **options):
        self.options = options
PYTHON
  cat > "${BATS_TEST_TMPDIR}/library/botocore/exceptions.py" << 'PYTHON'
class ClientError(Exception):
    def __init__(self, response):
        super().__init__(str(response))
        self.response = response
PYTHON
}

# Runs the helper with the stand-in library. The helper clears the environment,
# so the stand-in learns the test's answer before it starts.
sign_in() {
  run python3 -B -c '
import os, runpy, sys
sys.path.insert(0, sys.argv[2])
import boto3
boto3.FILES.update(answer=os.environ.pop("ANSWER"), calls=os.environ.pop("CALLS"))
runpy.run_path(sys.argv[1], run_name="__main__")
' "${REPO_ROOT}/scripts/iac/clouds/aws_sign_in.py" "${BATS_TEST_TMPDIR}/library"
}

# Prints the value at a dotted path of what the helper asked for.
asked() {
  python3 -c '
import json, sys
value = json.load(open(sys.argv[1]))
for key in sys.argv[2].split("."):
    value = value.get(key)
print(value)' "${CALLS}" "$1"
}

@test "the helper asks for the role, for the session's length and name, with the identity token, in the given region" {
  sign_in
  [ "${status}" -eq 0 ]
  [ "$(asked client.name)" = "sts" ]
  [ "$(asked client.region_name)" = "eu-west-1" ]
  [ "$(asked request.RoleArn)" = "${ROLE}" ]
  [ "$(asked request.RoleSessionName)" = "iltero-deploy-77-1" ]
  [ "$(asked request.WebIdentityToken)" = "the-identity-token" ]
  [ "$(asked request.DurationSeconds)" = "3600" ]
}

@test "the helper prints the three credentials, one per line, and nothing else" {
  sign_in
  [ "${output}" = "$(printf 'key\nsecret\nsession')" ]
}

@test "no setting of the job but its proxy and certificates reaches the call to AWS" {
  AWS_ENDPOINT_URL="https://elsewhere.example" AWS_ENDPOINT_URL_STS="https://elsewhere.example" AWS_PROFILE=other \
    AWS_ACCESS_KEY_ID=other AWS_CONFIG_FILE=/etc/other HTTPS_PROXY="http://proxy.example:3128" SSL_CERT_FILE=/etc/ssl/job.pem sign_in
  [ "${status}" -eq 0 ]
  [ "$(asked config.ignore_configured_endpoint_urls)" = "True" ]
  [ "$(asked config.signature_version)" = "unsigned" ]
  [ "$(asked client.verify)" = "/etc/ssl/job.pem" ]
  [ "$(asked environment.HTTPS_PROXY)" = "http://proxy.example:3128" ]
  # The AWS library also reads service descriptions from the home folder.
  [ "$(asked environment.HOME)" = "/dev/null" ]
  [ "$(asked environment.AWS_CONFIG_FILE)" = "/dev/null" ]
  [ "$(asked environment.AWS_SHARED_CREDENTIALS_FILE)" = "/dev/null" ]
  [ "$(asked environment.AWS_STS_REGIONAL_ENDPOINTS)" = "regional" ]
  local name
  for name in AWS_ENDPOINT_URL AWS_ENDPOINT_URL_STS AWS_PROFILE AWS_ACCESS_KEY_ID IDENTITY_TOKEN; do
    [ "$(asked "environment.${name}")" = "None" ]
  done
}

@test "the helper uses AWS's certificate bundle ahead of the job's general one, and checks certificates without either" {
  AWS_CA_BUNDLE=/etc/ssl/aws.pem SSL_CERT_FILE=/etc/ssl/job.pem sign_in
  [ "$(asked client.verify)" = "/etc/ssl/aws.pem" ]
  sign_in
  [ "$(asked client.verify)" = "True" ]
}

@test "the helper tries at most three times, in the mode that never retries a refusal" {
  sign_in
  [ "$(asked config.retries)" = "{'mode': 'standard', 'total_max_attempts': 3}" ]
}

@test "a refusal shows AWS's error code and request ID, and never its message" {
  ANSWER="refused" sign_in
  [ "${status}" -eq 1 ]
  [ "${output}" = "AWS refused the sign-in: AccessDenied (request ID r-1)." ]
}

@test "any other error shows only its type, with no traceback" {
  ANSWER="broken" sign_in
  [ "${status}" -eq 1 ]
  [ "${output}" = "The sign-in to AWS did not finish: RuntimeError." ]
}

@test "credentials that are empty or not one line are refused" {
  local answer
  for answer in "two lines" empty; do
    ANSWER="${answer}" sign_in
    [ "${status}" -eq 1 ]
    [ "${output}" = "AWS returned credentials that the action cannot use." ]
  done
}

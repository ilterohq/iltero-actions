"""Exchange the job's GitHub identity token for temporary AWS credentials.

Reads its input from the environment: IDENTITY_TOKEN, ROLE, REGION, SESSION_SECONDS and SESSION_NAME. Prints the access
key ID, the secret access key and the session token, one per line, for the caller to capture. On failure it prints one
line with AWS's error code and request ID on stderr, and exits with 1.
"""

from __future__ import annotations

import os
import sys
from typing import NoReturn

INPUT_NAMES = ("IDENTITY_TOKEN", "ROLE", "REGION", "SESSION_SECONDS", "SESSION_NAME")
# The job's network settings, which the call to AWS follows.
NETWORK_NAMES = ("HTTPS_PROXY", "HTTP_PROXY", "NO_PROXY", "https_proxy", "http_proxy", "no_proxy")
CONNECT_TIMEOUT_SECONDS = 10
READ_TIMEOUT_SECONDS = 30
# The first try and two more, for throttling and for server and network errors only. A refusal is never retried.
TOTAL_ATTEMPTS = 3


def fail(message: str) -> NoReturn:
    print(message, file=sys.stderr)
    sys.exit(1)


def main() -> None:
    given = {name: os.environ[name] for name in INPUT_NAMES}
    network = {name: os.environ[name] for name in NETWORK_NAMES if os.environ.get(name)}
    certificates = os.environ.get("AWS_CA_BUNDLE") or os.environ.get("SSL_CERT_FILE")
    # No other setting of the job, such as another endpoint or a profile, may change where the token goes. The AWS library
    # also reads service descriptions from the home folder, so it gets a home folder that cannot exist.
    os.environ.clear()
    os.environ.update(
        network,
        HOME=os.devnull,
        AWS_CONFIG_FILE=os.devnull,
        AWS_SHARED_CREDENTIALS_FILE=os.devnull,
        AWS_EC2_METADATA_DISABLED="true",
        AWS_STS_REGIONAL_ENDPOINTS="regional",
    )

    import boto3
    from botocore import UNSIGNED
    from botocore.config import Config
    from botocore.exceptions import ClientError

    try:
        client = boto3.client(
            "sts",
            region_name=given["REGION"],
            verify=certificates or True,
            config=Config(
                signature_version=UNSIGNED,
                ignore_configured_endpoint_urls=True,
                connect_timeout=CONNECT_TIMEOUT_SECONDS,
                read_timeout=READ_TIMEOUT_SECONDS,
                retries={"mode": "standard", "total_max_attempts": TOTAL_ATTEMPTS},
            ),
        )
        credentials = client.assume_role_with_web_identity(
            RoleArn=given["ROLE"],
            RoleSessionName=given["SESSION_NAME"],
            WebIdentityToken=given["IDENTITY_TOKEN"],
            DurationSeconds=int(given["SESSION_SECONDS"]),
        )["Credentials"]
    except ClientError as error:
        # AWS's message can repeat parts of the request, so only its code and request ID are shown.
        code = error.response.get("Error", {}).get("Code", "unknown")
        request_id = error.response.get("ResponseMetadata", {}).get("RequestId", "unknown")
        fail(f"AWS refused the sign-in: {code} (request ID {request_id}).")
    except Exception as error:  # noqa: BLE001 - an error's own text can repeat the request, so only its type is shown.
        fail(f"The sign-in to AWS did not finish: {type(error).__name__}.")
    values = [credentials["AccessKeyId"], credentials["SecretAccessKey"], credentials["SessionToken"]]
    if not all(value and value.isprintable() and " " not in value for value in values):
        fail("AWS returned credentials that the action cannot use.")
    print("\n".join(values))


if __name__ == "__main__":
    main()

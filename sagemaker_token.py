"""Prints a SageMaker bearer token, using only the Python standard library.

Same format as sagemaker.core.token_generator in the SageMaker SDK: a base64
SigV4 presigned URL. Reads credentials from the standard AWS_* variables.
Usage: sagemaker_token.py REGION EXPIRES_SECONDS
"""
import base64
import hashlib
import hmac
import os
import sys
from datetime import datetime, timezone
from urllib.parse import quote

HOST = "sagemaker.amazonaws.com"


def make_token(key_id, secret, session, region, expires, now):
    stamp, day = now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")
    scope = f"{day}/{region}/sagemaker/aws4_request"
    params = {
        "Action": "CallWithBearerToken",
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256",
        "X-Amz-Credential": f"{key_id}/{scope}",
        "X-Amz-Date": stamp,
        "X-Amz-Expires": str(expires),
        "X-Amz-SignedHeaders": "host",
    }
    if session:
        params["X-Amz-Security-Token"] = session
    enc = {k: quote(v, safe="-_.~") for k, v in params.items()}
    canonical = "&".join(f"{k}={enc[k]}" for k in sorted(enc))
    request = f"POST\n/\n{canonical}\nhost:{HOST}\n\nhost\n{hashlib.sha256(b'').hexdigest()}"
    to_sign = f"AWS4-HMAC-SHA256\n{stamp}\n{scope}\n{hashlib.sha256(request.encode()).hexdigest()}"
    key = ("AWS4" + secret).encode()
    for part in (day, region, "sagemaker", "aws4_request"):
        key = hmac.new(key, part.encode(), hashlib.sha256).digest()
    signature = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    url = f"{HOST}/?{canonical}&X-Amz-Signature={signature}&Version=1"
    return "sagemaker-api-key-" + base64.b64encode(url.encode()).decode()


if __name__ == "__main__":
    env = os.environ
    print(make_token(env["AWS_ACCESS_KEY_ID"], env["AWS_SECRET_ACCESS_KEY"], env.get("AWS_SESSION_TOKEN"),
                     sys.argv[1], int(sys.argv[2]), datetime.now(timezone.utc)))

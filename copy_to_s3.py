"""Runs inside a SageMaker Processing job: streams a Hugging Face repo to S3.

Nothing is written to disk. Each file's checksum is verified before S3 commits
the object, and files that are already in S3 are skipped, so reruns resume.
Usage: copy_to_s3.py REPO REVISION BUCKET PREFIX MARKER_KEY
"""
import hashlib
import json
import ssl
import sys
import time
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor

from botocore.httpsession import get_cert_path

HF = "https://huggingface.co"
# Use boto's certificates so this doesn't depend on the container having its own.
TLS = ssl.create_default_context(cafile=get_cert_path(True))


class VerifiedStream:
    """Raises if the download is short or corrupt, which aborts the S3 upload."""

    def __init__(self, raw, info):
        self.raw, self.size, self.done = raw, info["size"], 0
        lfs = info.get("lfs")
        if lfs:
            self.want, self.hash = lfs["oid"], hashlib.sha256()
        else:  # small files are identified by their git blob hash
            self.want = info["oid"]
            self.hash = hashlib.sha1(b"blob %d\0" % self.size)

    def read(self, n=-1):
        if n == 0:
            return b""
        data = self.raw.read() if n is None or n < 0 else self.raw.read(n)
        self.hash.update(data)
        self.done += len(data)
        if not data and self.done < self.size:
            raise IOError("download ended early (%d of %d bytes)" % (self.done, self.size))
        if self.done >= self.size and self.hash.hexdigest() != self.want:
            raise IOError("checksum mismatch")
        return data


def list_files(repo, rev):
    files, url = [], f"{HF}/api/models/{repo}/tree/{rev}?recursive=true"
    while url:
        with urllib.request.urlopen(url, timeout=60, context=TLS) as r:
            files += [f for f in json.load(r) if f["type"] == "file"]
            link = r.headers.get("Link") or ""
        url = link.split(";")[0].strip("<> ") if 'rel="next"' in link else None
    return files


def main():
    import boto3
    from boto3.s3.transfer import TransferConfig

    repo, rev, bucket, prefix, marker = sys.argv[1:6]
    s3 = boto3.client("s3")
    config = TransferConfig(multipart_chunksize=64 * 2**20, max_concurrency=4)
    files = list_files(repo, rev)

    existing = {}
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix):
        existing.update({o["Key"]: o["Size"] for o in page.get("Contents", [])})

    def copy(f):
        key = prefix + f["path"]
        if existing.get(key) == f["size"]:
            print("skip", f["path"], flush=True)
            return
        url = f"{HF}/{repo}/resolve/{rev}/{urllib.parse.quote(f['path'])}"
        for attempt in range(1, 6):
            try:
                start = time.time()
                with urllib.request.urlopen(url, timeout=120, context=TLS) as r:
                    s3.upload_fileobj(VerifiedStream(r, f), bucket, key, Config=config,
                                      ExtraArgs={"StorageClass": "INTELLIGENT_TIERING"})
                print("done %s %.2f GB in %ds" % (f["path"], f["size"] / 1e9, time.time() - start), flush=True)
                return
            except Exception as e:
                print("retry", attempt, f["path"], repr(e), flush=True)
                if attempt == 5:
                    raise
                time.sleep(5 * attempt)

    with ThreadPoolExecutor(4) as pool:
        list(pool.map(copy, files))

    # Written last: its presence means the copy is complete.
    s3.put_object(Bucket=bucket, Key=marker, Body=json.dumps(
        {"repo": repo, "revision": rev, "files": len(files), "bytes": sum(f["size"] for f in files)}))
    print("copy complete:", len(files), "files", flush=True)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
import sys, os, json, hashlib, hmac, datetime, urllib.request, urllib.parse, xml.etree.ElementTree as ET
sys.path.insert(0, "/opt/muse/skills/custom-connector-setup/bin")
from dynamic_credentials import add_surrogate_to_request

ACCOUNT = "83852d2c77b0fad4addf919fb580c34e"
BUCKET = "windy-city-dreams-assets"
KEY = "redunator/redunator-fastest-tuned-q8_0.gguf"
FILE = os.path.expanduser("~/workspace/redunator/tuned-fastest/redunator-fastest-tuned-q8_0.gguf")
HOST = f"{ACCOUNT}.r2.cloudflarestorage.com"
PART = 8 * 1024 * 1024

def cf(method, path, body=None):
    req = urllib.request.Request("https://api.cloudflare.com/client/v4" + path,
        data=json.dumps(body).encode() if body is not None else None, method=method)
    if body is not None:
        req.add_header("Content-Type", "application/json")
    add_surrogate_to_request(req, "custom.cloudflare", allowed_hosts=["api.cloudflare.com"])
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)

parent = cf("GET", f"/accounts/{ACCOUNT}/tokens/verify")["result"]["id"]
creds = cf("POST", f"/accounts/{ACCOUNT}/r2/temp-access-credentials", {
    "bucket": BUCKET, "parentAccessKeyId": parent,
    "permission": "object-read-write", "objects": [KEY], "ttlSeconds": 3600,
})["result"]
AK, SK, ST = creds["accessKeyId"], creds["secretAccessKey"], creds["sessionToken"]
print("temp credentials obtained (scoped, 1h)")

def sign(method, path, query, payload_hash, extra=None):
    now = datetime.datetime.now(datetime.timezone.utc)
    amz = now.strftime("%Y%m%dT%H%M%SZ"); day = now.strftime("%Y%m%d")
    headers = {"host": HOST, "x-amz-content-sha256": payload_hash,
               "x-amz-date": amz, "x-amz-security-token": ST}
    if extra: headers.update(extra)
    signed = ";".join(sorted(headers))
    canon_headers = "".join(f"{k}:{headers[k].strip()}\n" for k in sorted(headers))
    canon = "\n".join([method, path, query, canon_headers, signed, payload_hash])
    scope = f"{day}/auto/s3/aws4_request"
    sts = "\n".join(["AWS4-HMAC-SHA256", amz, scope,
                     hashlib.sha256(canon.encode()).hexdigest()])
    def H(key, msg): return hmac.new(key, msg.encode(), hashlib.sha256).digest()
    k = H(H(H(H(("AWS4" + SK).encode(), day), "auto"), "s3"), "aws4_request")
    sig = hmac.new(k, sts.encode(), hashlib.sha256).hexdigest()
    headers["Authorization"] = (f"AWS4-HMAC-SHA256 Credential={AK}/{scope}, "
                                f"SignedHeaders={signed}, Signature={sig}")
    return headers

def s3(method, query="", data=b"", extra=None):
    path = f"/{BUCKET}/" + urllib.parse.quote(KEY, safe="/")
    ph = hashlib.sha256(data).hexdigest()
    headers = sign(method, path, query, ph, extra)
    url = f"https://{HOST}{path}" + (f"?{query}" if query else "")
    req = urllib.request.Request(url, data=data if method != "GET" else None,
                                 method=method, headers=headers)
    try:
        with urllib.request.urlopen(req, timeout=300) as r:
            return r.status, dict(r.headers), r.read()
    except urllib.error.HTTPError as e:
        raise SystemExit(f"S3 {method} ?{query} HTTP {e.code}: {e.read().decode('utf-8','replace')[:400]}")

NS = {"s": "http://s3.amazonaws.com/doc/2006-03-01/"}
_, _, body = s3("POST", "uploads=", b"", {"content-type": "application/octet-stream"})
upload_id = ET.fromstring(body).findtext("s:UploadId", namespaces=NS)
print("multipart initiated")
parts = []
try:
    size = os.path.getsize(FILE)
    with open(FILE, "rb") as f:
        n = 0
        while True:
            chunk = f.read(PART)
            if not chunk: break
            n += 1
            q = urllib.parse.urlencode({"partNumber": n, "uploadId": upload_id})
            for attempt in range(5):
                try:
                    _, hdrs, _ = s3("PUT", q, chunk); break
                except Exception as e:
                    print(f"part {n} attempt {attempt+1} failed: {e}", flush=True)
                    if attempt == 4: raise
                    import time; time.sleep(5 * (attempt + 1))
            etag = hdrs.get("ETag") or hdrs.get("etag")
            parts.append((n, etag))
            print(f"part {n} {len(chunk)} bytes etag={etag}", flush=True)
    xml = "<CompleteMultipartUpload>" + "".join(
        f"<Part><PartNumber>{n}</PartNumber><ETag>{e}</ETag></Part>" for n, e in parts
    ) + "</CompleteMultipartUpload>"
    q = urllib.parse.urlencode({"uploadId": upload_id})
    status, _, body = s3("POST", q, xml.encode(), {"content-type": "application/xml"})
    if b"<Error>" in body:
        raise SystemExit(f"complete error: {body[:400]}")
    print("complete status", status, "parts", len(parts), "size", size)
except BaseException:
    try:
        q = urllib.parse.urlencode({"uploadId": upload_id})
        s3("DELETE", q)
        print("aborted multipart")
    except Exception as e:
        print("abort failed", e)
    raise

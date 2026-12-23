#!/usr/bin/env python3
"""Tiny S3-compatible server for the end-to-end tests.

It intentionally ignores signatures: the goal is to exercise the real AWS SDK
serialization/deserialization and the app's listing/metadata code, not auth.

Run: python3 scripts/fake_s3.py 0   # prints "LISTENING <port>"
Endpoints: /__stats, /__reset, /__last_put, /__health
Errors: access key E2E-REJECTED-KEY gets InvalidAccessKeyId; bucket "missing"
gets NoSuchBucket.

FAKE_S3_LAB=1 adds a "lab mode" for the Windows UI tests (windows/e2e): the
buckets "lab" and "lab-archive" (plus any bucket created with CreateBucket)
behave like real storage, with per-bucket objects and real delimiter listings;
FAKE_S3_CREDENTIALS="AKID:secret[,AKID:secret]" makes it verify SigV4
signatures, so a wrong secret fails as on S3; and /__lab/* control endpoints
seed objects, report them, or simulate a server outage. Without FAKE_S3_LAB
nothing changes for the macOS suite.
"""
import base64
import hashlib
import hmac
import http.server
import json
import os
import re
import socket
import sys
import threading
import time
import urllib.parse
import xml.etree.ElementTree as ET
from datetime import datetime, timezone
from email.utils import formatdate

STATS = {}
LAST_PUT = {"key": "", "size": 0}
LAST_DELETE = {"key": ""}
LIST_TIMES = []
ACTIVE_LIST = 0
MAX_ACTIVE_LIST = 0
MULTIPART = {}
# Stored objects, keyed by (bucket, key).
OBJECTS = {}
HISTORY = {"gone_restored": False}
FAILED_PARTS = set()
NEXT_UPLOAD = 0
MULTIPART_DELAY = float(os.environ.get("FAKE_MULTIPART_DELAY", "0"))
MULTIPART_STAGGER = os.environ.get("FAKE_MULTIPART_STAGGER", "0") == "1"
GET_DELAY = float(os.environ.get("FAKE_GET_DELAY", "0"))
LOCK = threading.Lock()
XMLNS = "http://s3.amazonaws.com/doc/2006-03-01/"
DATE = "2026-01-02T03:04:05.000Z"
HTTP_DATE = formatdate(time.time(), usegmt=True)
RESUME_DATA = bytes(i % 251 for i in range(2 * 1024 * 1024))
RESUME_ETAG = '"etag-resume"'
# Requests signed with this access key fail as an unknown key does on S3, and
# this bucket does not exist, so clients can test those error paths.
REJECTED_ACCESS_KEY = "E2E-REJECTED-KEY"
MISSING_BUCKET = "missing"


def decode_aws_chunked(body):
    """Decode the aws-chunked request body used by the AWS SDKs.

    Real S3 decodes this framing before storing the object. The fixture has to
    do the same or download tests see chunk signatures and trailers.
    """
    if not body:
        return body
    decoded = bytearray()
    position = 0
    try:
        while True:
            line_end = body.index(b"\r\n", position)
            size_line = body[position:line_end].split(b";", 1)[0]
            size = int(size_line, 16)
            position = line_end + 2
            if size == 0:
                return bytes(decoded)
            if position + size > len(body):
                return body
            decoded.extend(body[position:position + size])
            position += size
            if body[position:position + 2] != b"\r\n":
                return body
            position += 2
    except (ValueError, IndexError):
        return body


def read_request_body(handler):
    length = int(handler.headers.get("Content-Length", "0") or 0)
    body = handler.rfile.read(length) if length else b""
    content_sha = (handler.headers.get("x-amz-content-sha256") or "").upper()
    content_encoding = (handler.headers.get("Content-Encoding") or "").lower()
    if content_sha.startswith("STREAMING-") or "aws-chunked" in content_encoding:
        return decode_aws_chunked(body)
    return body


def bump(name):
    with LOCK:
        STATS[name] = STATS.get(name, 0) + 1


def xml_response(handler, body, status=200, content_type="application/xml"):
    data = body.encode("utf-8")
    handler.send_response(status)
    handler.send_header("Content-Type", content_type)
    handler.send_header("Content-Length", str(len(data)))
    handler.end_headers()
    handler.wfile.write(data)


def error_response(handler, code, message, status=403):
    xml_response(
        handler,
        f'<?xml version="1.0" encoding="UTF-8"?><Error><Code>{code}</Code>'
        f"<Message>{message}</Message><RequestId>e2e</RequestId></Error>",
        status=status,
    )


def contents_xml(rows):
    out = []
    for key, size in rows:
        out.append(
            "<Contents>"
            f"<Key>{key}</Key><LastModified>{DATE}</LastModified>"
            '<ETag>&quot;etag1&quot;</ETag>'
            f"<Size>{size}</Size><StorageClass>STANDARD</StorageClass>"
            "</Contents>"
        )
    return "".join(out)


def prefixes_xml(prefixes):
    return "".join(f"<CommonPrefixes><Prefix>{p}</Prefix></CommonPrefixes>" for p in prefixes)


# --- Lab mode (FAKE_S3_LAB=1), used only by the Windows UI tests -------------
LAB_MODE = os.environ.get("FAKE_S3_LAB") == "1"
BASE_BUCKETS = ["alpha", "beta", "denied", "fast", "slow"]
LAB_BUCKETS = ["lab", "lab-archive"]
LAB = {}  # (bucket, key) -> {"body", "content_type", "modified"}
LAB_UPLOADS = {}  # upload id -> {"bucket", "key", "content_type", "parts": {number: bytes}}
LAB_CREDENTIALS = dict(
    pair.split(":", 1)
    for pair in os.environ.get("FAKE_S3_CREDENTIALS", "").split(",")
    if ":" in pair
)
SERVER = {"server": None, "outage": 0.0, "connections": set()}
AUTH_RE = re.compile(
    r"AWS4-HMAC-SHA256\s+Credential=([^/,\s]+)/([^,\s]+),\s*"
    r"SignedHeaders=([^,\s]+),\s*Signature=([0-9a-f]+)"
)


def xml_escape(value):
    return value.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def lab_etag(body):
    return hashlib.md5(body).hexdigest()


def lab_listing_xml(bucket, query):
    prefix = query.get("prefix", [""])[0]
    delimiter = query.get("delimiter", [None])[0] or None
    with LOCK:
        stored = {k: v for (b, k), v in LAB.items() if b == bucket and k.startswith(prefix)}
    rows, prefixes = [], []
    for key in sorted(stored):
        rest = key[len(prefix):]
        if delimiter and delimiter in rest:
            common = prefix + rest.split(delimiter, 1)[0] + delimiter
            if common not in prefixes:
                prefixes.append(common)
        else:
            rows.append(key)
    contents = "".join(
        "<Contents>"
        f"<Key>{xml_escape(key)}</Key><LastModified>{stored[key]['modified']}</LastModified>"
        f"<ETag>&quot;{lab_etag(stored[key]['body'])}&quot;</ETag>"
        f"<Size>{len(stored[key]['body'])}</Size><StorageClass>STANDARD</StorageClass>"
        "</Contents>"
        for key in rows
    )
    common_xml = "".join(
        f"<CommonPrefixes><Prefix>{xml_escape(p)}</Prefix></CommonPrefixes>" for p in prefixes
    )
    return (
        f'<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="{XMLNS}">'
        f"<Name>{bucket}</Name><Prefix>{xml_escape(prefix)}</Prefix>"
        f"<KeyCount>{len(rows) + len(prefixes)}</KeyCount><MaxKeys>1000</MaxKeys>"
        f"<IsTruncated>false</IsTruncated>{common_xml}{contents}</ListBucketResult>"
    )


def lab_range(header, size):
    """(start, end) for a single "bytes=" range, or None for the whole body.
    Handles "a-b", "a-" and the suffix form "-n" (the last n bytes)."""
    if not header.startswith("bytes=") or not size:
        return None
    first, _, last = header[6:].split(",")[0].strip().partition("-")
    if first == "":
        return max(0, size - int(last or 0)), size - 1
    start = int(first)
    end = min(int(last), size - 1) if last else size - 1
    return start, end


def lab_store(bucket, key, body, content_type="application/octet-stream"):
    with LOCK:
        LAB[(bucket, key)] = {
            "body": body,
            "content_type": content_type,
            "modified": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"),
        }


def start_outage(seconds):
    """Close the listener and every open connection, then listen again later."""
    def run():
        SERVER["outage"] = seconds
        SERVER["server"].shutdown()
        with LOCK:
            connections = list(SERVER["connections"])
        for connection in connections:
            try:
                connection.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
    threading.Thread(target=run, daemon=True).start()


def sigv4_problem(handler):
    """None when the request is unsigned, no credentials are configured, or the
    SigV4 signature matches; otherwise an (S3 code, message) pair."""
    auth = handler.headers.get("Authorization")
    if not LAB_CREDENTIALS or not auth:
        return None
    match = AUTH_RE.match(auth)
    if not match:
        return ("AccessDenied", "Unsupported Authorization header.")
    access_key, scope, signed_headers, signature = match.groups()
    secret = LAB_CREDENTIALS.get(access_key)
    if secret is None:
        return ("InvalidAccessKeyId", "The AWS Access Key Id you provided does not exist in our records.")
    parsed = urllib.parse.urlsplit(handler.path)

    def encode(value):
        return urllib.parse.quote(value, safe="-_.~")

    query = "&".join(
        f"{k}={v}"
        for k, v in sorted(
            (encode(k), encode(v))
            for k, v in urllib.parse.parse_qsl(parsed.query, keep_blank_values=True)
        )
    )
    headers = "".join(
        f"{name}:{','.join(' '.join(value.split()) for value in handler.headers.get_all(name, []))}\n"
        for name in signed_headers.split(";")
    )
    payload = handler.headers.get("x-amz-content-sha256", "UNSIGNED-PAYLOAD")
    canonical = "\n".join(
        [handler.command, parsed.path or "/", query, headers, signed_headers, payload]
    )
    to_sign = "\n".join([
        "AWS4-HMAC-SHA256",
        handler.headers.get("x-amz-date", ""),
        scope,
        hashlib.sha256(canonical.encode()).hexdigest(),
    ])
    key = ("AWS4" + secret).encode()
    for part in scope.split("/"):
        key = hmac.new(key, part.encode(), hashlib.sha256).digest()
    expected = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    if hmac.compare_digest(expected, signature):
        return None
    print(f"SIGV4 MISMATCH for {access_key}; canonical request:\n{canonical}\n---", flush=True)
    return (
        "SignatureDoesNotMatch",
        "The request signature we calculated does not match the signature you provided. "
        "Check your key and signing method.",
    )


def refuse(handler, bucket, has_body=False):
    """Answers a request with a rejected key or for the missing bucket."""
    authorization = handler.headers.get("Authorization", "")
    if f"Credential={REJECTED_ACCESS_KEY}/" in authorization:
        code, message, status = (
            "InvalidAccessKeyId",
            "The AWS Access Key Id you provided does not exist in our records.",
            403,
        )
    elif bucket == MISSING_BUCKET:
        code, message, status = "NoSuchBucket", "The specified bucket does not exist", 404
    else:
        return False
    if has_body:
        # Drain the body so a kept-alive connection stays in sync.
        read_request_body(handler)
    bump(code)
    if handler.command == "HEAD":
        handler.send_response(status)
        handler.send_header("Content-Length", "0")
        handler.end_headers()
    else:
        error_response(handler, code, message, status)
    return True


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def setup(self):
        super().setup()
        if LAB_MODE:
            with LOCK:
                SERVER["connections"].add(self.connection)

    def finish(self):
        try:
            super().finish()
        finally:
            if LAB_MODE:
                with LOCK:
                    SERVER["connections"].discard(self.connection)

    def empty_response(self, status, headers=()):
        self.send_response(status)
        for name, value in headers:
            self.send_header(name, value)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def lab(self):
        """Answers lab-mode requests; False lets the fixtures below answer."""
        if not LAB_MODE:
            return False
        bucket, key, query = self.split()
        method = self.command
        if bucket == "__lab":
            if key == "objects":
                with LOCK:
                    body = json.dumps({f"{b}/{k}": len(v["body"]) for (b, k), v in LAB.items()})
                xml_response(self, body, content_type="application/json")
            elif key == "seed" and method == "PUT":
                body = read_request_body(self)
                with LOCK:
                    if query["bucket"][0] not in LAB_BUCKETS:
                        LAB_BUCKETS.append(query["bucket"][0])
                lab_store(query["bucket"][0], query["key"][0], body, "text/plain")
                xml_response(self, "{}", content_type="application/json")
            elif key == "outage":
                xml_response(self, "{}", content_type="application/json")
                start_outage(float(query.get("seconds", ["10"])[0]))
            else:
                error_response(self, "NotFound", "Unknown lab endpoint", 404)
            return True
        # The rejected key and the missing bucket fail here as everywhere else.
        if refuse(self, bucket, has_body=method in ("PUT", "POST")):
            return True
        problem = sigv4_problem(self)
        if problem:
            if method in ("PUT", "POST"):
                read_request_body(self)
            if method == "HEAD":
                self.empty_response(403)
            else:
                error_response(self, problem[0], problem[1], 403)
            return True
        if bucket is None:
            if method != "GET":
                return False
            bump("listBuckets")
            buckets = "".join(
                f"<Bucket><Name>{name}</Name><CreationDate>{DATE}</CreationDate></Bucket>"
                for name in BASE_BUCKETS + LAB_BUCKETS
            )
            xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><ListAllMyBucketsResult xmlns="{XMLNS}">'
                "<Owner><ID>e2e</ID><DisplayName>e2e</DisplayName></Owner>"
                f"<Buckets>{buckets}</Buckets></ListAllMyBucketsResult>",
            )
            return True
        if key == "" and method == "PUT" and bucket not in BASE_BUCKETS:
            read_request_body(self)
            with LOCK:
                exists = bucket in LAB_BUCKETS
                if not exists:
                    LAB_BUCKETS.append(bucket)
            if exists:
                error_response(self, "BucketAlreadyOwnedByYou", "You already own this bucket.", 409)
            else:
                self.empty_response(200, [("Location", f"/{bucket}")])
            return True
        if bucket not in LAB_BUCKETS:
            return False
        if key == "":
            if method == "GET" and "list-type" in query:
                bump("list")
                xml_response(self, lab_listing_xml(bucket, query))
            elif method == "HEAD":
                self.empty_response(200, [("x-amz-bucket-region", "us-east-1")])
            elif method == "DELETE":
                with LOCK:
                    empty = not any(b == bucket for (b, _) in LAB)
                    if empty:
                        LAB_BUCKETS.remove(bucket)
                if empty:
                    self.empty_response(204)
                else:
                    error_response(self, "BucketNotEmpty", "The bucket you tried to delete is not empty", 409)
            else:
                error_response(self, "NotImplemented", "Not supported by the lab", 501)
            return True
        if self.lab_multipart(bucket, key, query):
            return True
        if method in ("GET", "HEAD"):
            with LOCK:
                stored = LAB.get((bucket, key))
            if stored is None:
                if method == "HEAD":
                    self.empty_response(404)
                else:
                    error_response(self, "NoSuchKey", "The specified key does not exist.", 404)
                return True
            full = stored["body"]
            body, status, extra = full, 200, []
            span = lab_range(self.headers.get("Range", ""), len(full)) if method == "GET" else None
            if span:
                start, end = span
                extra.append(("Content-Range", f"bytes {start}-{end}/{len(full)}"))
                body, status = full[start:end + 1], 206
            if method == "GET":
                bump("getObject")
            self.send_response(status)
            self.send_header("Content-Type", stored["content_type"])
            self.send_header("Content-Length", str(len(body)))
            self.send_header("ETag", f'"{lab_etag(full)}"')
            self.send_header("Last-Modified", HTTP_DATE)
            self.send_header("Accept-Ranges", "bytes")
            for name, value in extra:
                self.send_header(name, value)
            self.end_headers()
            if method == "GET":
                self.wfile.write(body)
            return True
        if method == "PUT" and "partNumber" not in query:
            body = read_request_body(self)
            copy_source = urllib.parse.unquote_plus(self.headers.get("x-amz-copy-source", ""))
            if copy_source:
                source_bucket, _, source_key = copy_source.lstrip("/").partition("/")
                with LOCK:
                    source = LAB.get((source_bucket, source_key))
                if source is None:
                    error_response(self, "NoSuchKey", "The specified key does not exist.", 404)
                    return True
                lab_store(bucket, key, source["body"], source["content_type"])
                bump(f"copySource:{copy_source.lstrip('/')}")
                xml_response(
                    self,
                    f'<?xml version="1.0" encoding="UTF-8"?><CopyObjectResult xmlns="{XMLNS}">'
                    f"<LastModified>{DATE}</LastModified>"
                    f"<ETag>&quot;{lab_etag(source['body'])}&quot;</ETag></CopyObjectResult>",
                )
                return True
            lab_store(bucket, key, body, self.headers.get("Content-Type", "application/octet-stream"))
            bump("put")
            self.empty_response(200, [("ETag", f'"{lab_etag(body)}"')])
            return True
        if method == "DELETE" and "uploadId" not in query:
            with LOCK:
                LAB.pop((bucket, key), None)
            bump("delete")
            self.empty_response(204)
            return True
        return False

    def lab_multipart(self, bucket, key, query):
        """Multipart upload and UploadPartCopy into lab buckets."""
        method = self.command
        upload_id = query.get("uploadId", [None])[0]
        if method == "POST" and "uploads" in query:
            read_request_body(self)
            with LOCK:
                upload_id = f"lab-upload-{len(LAB_UPLOADS) + 1}-{time.time_ns()}"
                LAB_UPLOADS[upload_id] = {
                    "bucket": bucket,
                    "key": key,
                    "content_type": self.headers.get("Content-Type", "application/octet-stream"),
                    "parts": {},
                }
            bump("createMultipart")
            xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><InitiateMultipartUploadResult xmlns="{XMLNS}">'
                f"<Bucket>{bucket}</Bucket><Key>{xml_escape(key)}</Key><UploadId>{upload_id}</UploadId>"
                "</InitiateMultipartUploadResult>",
            )
            return True
        if not upload_id:
            return False
        with LOCK:
            upload = LAB_UPLOADS.get(upload_id)
        if upload is None:
            if method in ("PUT", "POST"):
                read_request_body(self)
            error_response(self, "NoSuchUpload", "The upload does not exist", 404)
            return True
        if method == "PUT" and "partNumber" in query:
            number = int(query["partNumber"][0])
            body = read_request_body(self)
            copy_source = urllib.parse.unquote_plus(self.headers.get("x-amz-copy-source", ""))
            if copy_source:
                source_bucket, _, source_key = copy_source.lstrip("/").partition("/")
                with LOCK:
                    source = LAB.get((source_bucket, source_key))
                if source is None:
                    error_response(self, "NoSuchKey", "The specified key does not exist.", 404)
                    return True
                data = source["body"]
                span = lab_range(self.headers.get("x-amz-copy-source-range", ""), len(data))
                body = data[span[0]:span[1] + 1] if span else data
            with LOCK:
                upload["parts"][number] = body
            bump("uploadPart")
            if copy_source:
                xml_response(
                    self,
                    f'<?xml version="1.0" encoding="UTF-8"?><CopyPartResult xmlns="{XMLNS}">'
                    f"<LastModified>{DATE}</LastModified><ETag>&quot;{lab_etag(body)}&quot;</ETag></CopyPartResult>",
                )
            else:
                self.empty_response(200, [("ETag", f'"{lab_etag(body)}"')])
            return True
        if method == "POST":
            body = read_request_body(self)
            try:
                ns = {"s3": XMLNS}
                root = ET.fromstring(body)
                numbers = [int(part.findtext("s3:PartNumber", namespaces=ns)) for part in root.findall(".//s3:Part", ns)]
                if not numbers:
                    numbers = [int(part.findtext("PartNumber")) for part in root.findall(".//Part")]
                with LOCK:
                    payload = b"".join(upload["parts"][number] for number in numbers or sorted(upload["parts"]))
                    LAB_UPLOADS.pop(upload_id, None)
            except (ET.ParseError, KeyError, TypeError, ValueError):
                error_response(self, "InvalidPart", "Missing or invalid parts", 400)
                return True
            lab_store(upload["bucket"], upload["key"], payload, upload["content_type"])
            bump("completeMultipart")
            xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><CompleteMultipartUploadResult xmlns="{XMLNS}">'
                f"<Bucket>{upload['bucket']}</Bucket><Key>{xml_escape(upload['key'])}</Key>"
                f"<ETag>&quot;{lab_etag(payload)}-{len(numbers)}&quot;</ETag></CompleteMultipartUploadResult>",
            )
            return True
        if method == "DELETE":
            with LOCK:
                LAB_UPLOADS.pop(upload_id, None)
            bump("abortMultipart")
            self.empty_response(204)
            return True
        return False


    def split(self):
        parsed = urllib.parse.urlparse(self.path)
        path = urllib.parse.unquote(parsed.path)
        parts = path.lstrip("/").split("/", 1)
        bucket = parts[0] if parts and parts[0] else None
        key = parts[1] if len(parts) > 1 else ""
        query = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        return bucket, key, query

    def do_GET(self):
        global MAX_ACTIVE_LIST
        if self.lab():
            return
        bucket, key, query = self.split()
        if refuse(self, bucket):
            return
        if bucket is None:
            bump("listBuckets")
            buckets = "".join(
                f"<Bucket><Name>{name}</Name><CreationDate>{DATE}</CreationDate></Bucket>"
                for name in BASE_BUCKETS
            )
            return xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><ListAllMyBucketsResult xmlns="{XMLNS}">'
                "<Owner><ID>e2e</ID><DisplayName>e2e</DisplayName></Owner>"
                f"<Buckets>{buckets}</Buckets></ListAllMyBucketsResult>",
            )
        if bucket == "__stats":
            with LOCK:
                body = json.dumps(STATS)
            return xml_response(self, body, content_type="application/json")
        if bucket == "__seed_multipart":
            upload_id = query.get("id", ["orphan-upload"])[0]
            with LOCK:
                MULTIPART[upload_id] = {
                    "bucket": query.get("bucket", ["alpha"])[0],
                    "key": query.get("key", ["orphan.bin"])[0],
                    "content_type": "application/octet-stream",
                    "parts": {},
                }
            return xml_response(self, '{"seeded": true}', content_type="application/json")
        if bucket == "__objects":
            # Sizes by key; ?bucket=NAME limits them to one bucket.
            only = query.get("bucket", [None])[0]
            with LOCK:
                body = json.dumps({
                    k: len(v["body"]) for (b, k), v in OBJECTS.items() if only is None or b == only
                })
            return xml_response(self, body, content_type="application/json")
        if bucket == "__reset":
            with LOCK:
                STATS.clear()
                LAST_PUT.update(key="", size=0)
                LAST_DELETE.update(key="")
                LIST_TIMES.clear()
                MAX_ACTIVE_LIST = 0
                MULTIPART.clear()
                OBJECTS.clear()
                HISTORY["gone_restored"] = False
                FAILED_PARTS.clear()
            return xml_response(self, "{}", content_type="application/json")
        if bucket == "__last_put":
            with LOCK:
                body = json.dumps(LAST_PUT)
            return xml_response(self, body, content_type="application/json")
        if bucket == "__last_delete":
            with LOCK:
                body = json.dumps(LAST_DELETE)
            return xml_response(self, body, content_type="application/json")
        if bucket == "__times":
            with LOCK:
                body = json.dumps({"times": LIST_TIMES, "max_active": MAX_ACTIVE_LIST})
            return xml_response(self, body, content_type="application/json")
        if bucket == "__health":
            return xml_response(self, "ok", content_type="text/plain")
        if "list-type" in query:
            return self.list_objects(bucket, query)
        if "versions" in query:
            return self.list_versions(bucket, key, query)
        if "tagging" in query:
            bump("tags")
            return xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><Tagging xmlns="{XMLNS}"><TagSet>'
                "<Tag><Key>team</Key><Value>design</Value></Tag>"
                "<Tag><Key>stage</Key><Value>e2e</Value></Tag>"
                "</TagSet></Tagging>",
            )
        if "acl" in query:
            bump("acl")
            return xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><AccessControlPolicy xmlns="{XMLNS}">'
                "<Owner><ID>owner</ID><DisplayName>owner</DisplayName></Owner>"
                "<AccessControlList><Grant>"
                '<Grantee xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" '
                'xsi:type="CanonicalUser"><ID>owner</ID><DisplayName>owner</DisplayName></Grantee>'
                "<Permission>FULL_CONTROL</Permission>"
                "</Grant></AccessControlList></AccessControlPolicy>",
            )
        if bucket == "denied":
            bump("denied")
            return error_response(self, "AccessDenied", "Access Denied")
        with LOCK:
            stored = OBJECTS.get((bucket, key))
        if stored:
            if key.startswith("slowcopy/") or GET_DELAY:
                time.sleep(GET_DELAY or 0.5)
            bump("getObject")
            body = stored["body"]
            self.send_response(200)
            self.send_header("Content-Type", stored["content_type"])
            self.send_header("Content-Length", str(len(body)))
            self.send_header("ETag", '"etag-multipart"')
            self.send_header("Last-Modified", HTTP_DATE)
            self.end_headers()
            self.wfile.write(body)
            return
        bump("getObject")
        if key == "resume.bin":
            if_match = self.headers.get("If-Match")
            if if_match and if_match != RESUME_ETAG:
                bump("precondition")
                return error_response(self, "PreconditionFailed", "ETag changed", status=412)
            range_header = self.headers.get("Range", "")
            if range_header.startswith("bytes="):
                start = int(range_header.split("=", 1)[1].split("-", 1)[0])
                start = max(0, min(start, len(RESUME_DATA)))
                body = RESUME_DATA[start:]
                bump("rangeRequests")
                self.send_response(206)
                self.send_header("Content-Type", "application/octet-stream")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Content-Range", f"bytes {start}-{len(RESUME_DATA) - 1}/{len(RESUME_DATA)}")
                self.send_header("ETag", RESUME_ETAG)
                self.send_header("Last-Modified", HTTP_DATE)
                self.end_headers()
                self.wfile.write(body)
                return
            self.send_response(200)
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(RESUME_DATA)))
            self.send_header("ETag", RESUME_ETAG)
            self.send_header("Last-Modified", HTTP_DATE)
            self.end_headers()
            self.wfile.write(RESUME_DATA)
            return
        content_type = "text/plain"
        if key == "readme.txt":
            body = b"hello from fake s3"
        elif key == "photos/a.jpg":
            body = base64.b64decode(
                "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl2n1kAAAAASUVORK5CYII="
            )
            content_type = "image/png"
        else:
            body = f"body of {key}".encode()
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("ETag", '"etag1"')
        self.send_header("Last-Modified", HTTP_DATE)
        self.end_headers()
        self.wfile.write(body)

    def do_HEAD(self):
        if self.lab():
            return
        bucket, key, query = self.split()
        if refuse(self, bucket):
            return
        with LOCK:
            stored = OBJECTS.get((bucket, key))
        if stored:
            bump("head")
            content_length = len(stored["body"])
            if key.startswith("verify-fail/"):
                content_length += 1
            e_tag = '"head-etag"' if key.startswith("mutating/") else '"etag-multipart"'
            self.send_response(200)
            self.send_header("Content-Type", stored["content_type"])
            self.send_header("Content-Length", str(content_length))
            self.send_header("ETag", e_tag)
            self.send_header("Last-Modified", HTTP_DATE)
            self.end_headers()
            return
        if key.startswith("head-503/"):
            # A bodyless non-404 failure: the SDK reports it as an unknown
            # service error, which a conflict check must not read as "absent".
            bump("head503")
            self.send_response(503)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if bucket != "alpha" or key != "readme.txt":
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        bump("head")
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", "12")
        self.send_header("ETag", '"etag1"')
        self.send_header("Last-Modified", HTTP_DATE)
        self.send_header("x-amz-meta-owner", "e2e")
        self.send_header("x-amz-version-id", "v1")
        self.send_header("Accept-Ranges", "bytes")
        self.end_headers()

    def do_PUT(self):
        if self.lab():
            return
        bucket, key, query = self.split()
        if refuse(self, bucket, has_body=True):
            return
        if bucket == "denied":
            # Drain the body so a kept-alive connection stays in sync.
            read_request_body(self)
            bump("deniedPut")
            return error_response(self, "AccessDenied", "Access Denied", 403)
        body = read_request_body(self)
        upload_id = query.get("uploadId", [None])[0]
        part_number = query.get("partNumber", [None])[0]
        if upload_id and part_number:
            if MULTIPART_DELAY:
                delay = MULTIPART_DELAY
                if MULTIPART_STAGGER:
                    delay *= 1 + 0.4 * (int(part_number) - 1)
                if key.startswith("large-cancel/"):
                    delay = 0.1 if int(part_number) == 1 else 5.0
                time.sleep(delay)
            with LOCK:
                upload = MULTIPART.get(upload_id)
                should_fail = (
                    key.startswith("fail/")
                    and int(part_number) == 2
                    and upload_id not in FAILED_PARTS
                )
                if should_fail:
                    FAILED_PARTS.add(upload_id)
                elif upload is not None:
                    upload["parts"][int(part_number)] = body
            if should_fail:
                bump("failPart")
                return error_response(self, "BadDigest", "Injected part failure", 400)
            if upload is None:
                return error_response(self, "NoSuchUpload", "The upload does not exist", 404)
            bump("uploadPart")
            self.send_response(200)
            self.send_header("ETag", f'"part-{part_number}"')
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        # AWS decodes x-amz-copy-source like a form value, so a raw "+" means a
        # space. Mirror that so clients that leave "+" unencoded are caught.
        copy_source = urllib.parse.unquote_plus(self.headers.get("x-amz-copy-source", ""))
        if copy_source and "?versionId=" not in copy_source:
            bump(f"copySource:{copy_source.lstrip('/')}")
        if "?versionId=" in copy_source:
            source, version_id = copy_source.split("?versionId=", 1)
            if source.lstrip("/") == f"{bucket}/{key}":
                bump(f"restoreVersion:{version_id}")
            return xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><CopyObjectResult xmlns="{XMLNS}">'
                f'<LastModified>{DATE}</LastModified><ETag>&quot;etag-restored&quot;</ETag></CopyObjectResult>',
            )
        content_type = self.headers.get("Content-Type", "application/octet-stream")
        if copy_source:
            # A copy stores the source object's bytes, as S3 does. A missing
            # source still succeeds (with an empty body) for tests that only
            # check copy-source encoding.
            source_bucket, _, source_key = copy_source.lstrip("/").partition("/")
            with LOCK:
                source_object = OBJECTS.get((source_bucket, source_key))
            if source_object is not None:
                body = source_object["body"]
                content_type = source_object["content_type"]
        with LOCK:
            LAST_PUT.update(key=key, size=len(body))
            OBJECTS[(bucket, key)] = {
                "body": body,
                "content_type": content_type,
            }
        bump("put")
        self.send_response(200)
        self.send_header("ETag", '"etag-put"')
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_POST(self):
        global NEXT_UPLOAD
        if self.lab():
            return
        bucket, key, query = self.split()
        if refuse(self, bucket, has_body=True):
            return
        if bucket == "denied":
            # Drain the body so a kept-alive connection stays in sync.
            read_request_body(self)
            bump("deniedPost")
            return error_response(self, "AccessDenied", "Access Denied", 403)
        if "uploads" in query:
            with LOCK:
                NEXT_UPLOAD += 1
                upload_id = f"upload-{NEXT_UPLOAD}"
                MULTIPART[upload_id] = {
                    "bucket": bucket,
                    "key": key,
                    "parts": {},
                    "content_type": self.headers.get("Content-Type", "application/octet-stream"),
                }
            bump("createMultipart")
            return xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><InitiateMultipartUploadResult xmlns="{XMLNS}">'
                f"<Bucket>{bucket}</Bucket><Key>{key}</Key><UploadId>{upload_id}</UploadId>"
                "</InitiateMultipartUploadResult>",
            )
        upload_id = query.get("uploadId", [None])[0]
        if upload_id:
            body = read_request_body(self)
            with LOCK:
                upload = MULTIPART.get(upload_id)
            if upload is None:
                return error_response(self, "NoSuchUpload", "The upload does not exist", 404)
            try:
                root = ET.fromstring(body)
                ns = {"s3": XMLNS}
                requested = []
                for part in root.findall(".//s3:Part", ns):
                    number = int(part.findtext("s3:PartNumber", namespaces=ns))
                    requested.append(number)
                if not requested:
                    requested = sorted(upload["parts"])
                payload = b"".join(upload["parts"][number] for number in requested)
            except (ET.ParseError, KeyError, TypeError, ValueError):
                return error_response(self, "InvalidPart", "Missing or invalid parts", 400)
            with LOCK:
                OBJECTS[(upload["bucket"], upload["key"])] = {
                    "body": payload,
                    "content_type": upload["content_type"],
                }
                MULTIPART.pop(upload_id, None)
            bump("completeMultipart")
            return xml_response(
                self,
                f'<?xml version="1.0" encoding="UTF-8"?><CompleteMultipartUploadResult xmlns="{XMLNS}">'
                f"<Location>http://127.0.0.1/{upload['bucket']}/{upload['key']}</Location>"
                f"<Bucket>{upload['bucket']}</Bucket><Key>{upload['key']}</Key>"
                '<ETag>&quot;etag-multipart&quot;</ETag></CompleteMultipartUploadResult>',
            )
        return error_response(self, "InvalidRequest", "Unsupported POST", 400)

    def do_DELETE(self):
        if self.lab():
            return
        bucket, key, query = self.split()
        if refuse(self, bucket):
            return
        upload_id = query.get("uploadId", [None])[0]
        if upload_id:
            with LOCK:
                upload = MULTIPART.pop(upload_id, None)
            if upload is None:
                return error_response(self, "NoSuchUpload", "The upload does not exist", 404)
            bump("abortMultipart")
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        version_id = query.get("versionId", [None])[0]
        if version_id:
            bump(f"deleteVersion:{version_id}")
            if bucket == "history" and key == "gone.txt" and version_id == "dm-gone":
                HISTORY["gone_restored"] = True
            self.send_response(204)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        with LOCK:
            LAST_DELETE.update(key=key)
            OBJECTS.pop((bucket, key), None)
        bump("delete")
        self.send_response(204)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def list_objects(self, bucket, query):
        global ACTIVE_LIST, MAX_ACTIVE_LIST
        bump("list")
        with LOCK:
            ACTIVE_LIST += 1
            MAX_ACTIVE_LIST = max(MAX_ACTIVE_LIST, ACTIVE_LIST)
            LIST_TIMES.append(time.time())
        try:
            return self._list_objects(bucket, query)
        finally:
            with LOCK:
                ACTIVE_LIST -= 1

    def _list_objects(self, bucket, query):
        prefix = query.get("prefix", [""])[0]
        delimiter = query.get("delimiter", [None])[0]
        recursive = delimiter is None

        if bucket == "denied" or (bucket == "alpha" and prefix == "deniedfolder/"):
            return error_response(self, "AccessDenied", "Access Denied")

        if bucket == "slow":
            time.sleep(1.0)
            rows, prefixes = [("slow-item.txt", 4)], []
        elif bucket == "throttle":
            time.sleep(0.25)
            rows, prefixes = [(f"{prefix}item.txt", 1)], []
        elif bucket == "fast":
            rows, prefixes = [("fast-item.txt", 4)], []
        elif bucket == "beta":
            if prefix == "beta-folder/":
                rows, prefixes = [("beta-folder/item.txt", 3)], []
            else:
                rows, prefixes = [("beta-item.txt", 4)], []
        elif bucket == "alpha" and recursive:
            if prefix == "slowfolder/":
                time.sleep(0.5)
                rows, prefixes = [("slowfolder/item.txt", 9)], []
            elif prefix in ("photos/", "paged/"):
                # Keep scans alive long enough to prove the concurrency cap.
                time.sleep(0.2)
                rows, prefixes = self.alpha_recursive(prefix)
            else:
                rows, prefixes = self.alpha_recursive(prefix)
        elif bucket == "alpha":
            rows, prefixes = self.alpha_direct(prefix)
        elif bucket == "history":
            rows, prefixes = ([("kept.txt", 4)], []) if prefix == "" else ([], [])
            if prefix == "" and HISTORY["gone_restored"]:
                rows.append(("gone.txt", 5))
        else:
            rows, prefixes = [], []

        if bucket == "alpha":
            with LOCK:
                stored = [
                    (stored_key, len(value["body"]))
                    for (stored_bucket, stored_key), value in OBJECTS.items()
                    if stored_bucket == bucket and stored_key.startswith(prefix)
                ]
            for stored_key, size in stored:
                rest = stored_key[len(prefix):]
                if recursive or "/" not in rest:
                    rows.append((stored_key, size))
                else:
                    # As S3 does, a delimited listing rolls deeper keys up
                    # into their folder.
                    folder = prefix + rest.split("/", 1)[0] + "/"
                    if folder not in prefixes:
                        prefixes.append(folder)

        next_token = None
        if bucket == "alpha" and recursive and prefix == "paged/":
            try:
                start = int(query.get("continuation-token", ["0"])[0] or 0)
            except ValueError:
                start = 0
            rows = rows[start:start + 2]
            if start + 2 < 5:
                next_token = str(start + 2)

        body = (
            f'<?xml version="1.0" encoding="UTF-8"?><ListBucketResult xmlns="{XMLNS}">'
            f"<Name>{bucket}</Name><Prefix>{prefix}</Prefix>"
            f"<KeyCount>{len(rows)}</KeyCount><MaxKeys>1000</MaxKeys>"
            f"<IsTruncated>{'true' if next_token else 'false'}</IsTruncated>"
            + (f"<NextContinuationToken>{next_token}</NextContinuationToken>" if next_token else "")
            + f"{prefixes_xml(prefixes)}{contents_xml(rows)}</ListBucketResult>"
        )
        return xml_response(self, body)

    def alpha_direct(self, prefix):
        if prefix == "":
            return (
                [("readme.txt", 12), ("notes.txt", 5), ("marker/", 0)],
                ["photos/", "paged/", "deniedfolder/", "marker/", "emptyfolder/", "slowfolder/"],
            )
        if prefix == "photos/":
            return [("photos/a.jpg", 100)], ["photos/2026/"]
        if prefix == "paged/":
            return [("paged/1.txt", 10), ("paged/2.txt", 20), ("paged/3.txt", 30),
                    ("paged/4.txt", 40), ("paged/5.txt", 50)], []
        if prefix == "marker/":
            return [("marker/x.txt", 5)], []
        if prefix == "folder/":
            with LOCK:
                if LAST_PUT["key"].startswith("folder/"):
                    return [(LAST_PUT["key"], LAST_PUT["size"])], []
            return [], []
        return [], []

    def alpha_recursive(self, prefix):
        data = [
            ("readme.txt", 12),
            ("notes.txt", 5),
            ("photos/a.jpg", 100),
            ("photos/2026/b.jpg", 200),
            ("photos/2026/c.jpg", 300),
            ("paged/1.txt", 10),
            ("paged/2.txt", 20),
            ("paged/3.txt", 30),
            ("paged/4.txt", 40),
            ("paged/5.txt", 50),
            ("deniedfolder/x.txt", 7),
            ("marker/", 0),
            ("marker/x.txt", 5),
        ]
        if prefix == "":
            return data, []
        if prefix == "paged/":
            return [(k, n) for k, n in data if k.startswith("paged/")], []
        if prefix in ("deniedfolder/", "marker/", "folder/") or prefix.startswith("photos/"):
            return [(k, n) for k, n in data if k.startswith(prefix)], []
        return [], []

    def history_versions(self, query):
        prefix = query.get("prefix", [""])[0]
        delimited = "delimiter" in query
        restored = HISTORY["gone_restored"]

        def version(key, vid, latest, size):
            return (f"<Version><Key>{key}</Key><VersionId>{vid}</VersionId>"
                    f"<IsLatest>{str(latest).lower()}</IsLatest><LastModified>{DATE}</LastModified>"
                    f"<ETag>&quot;{vid}&quot;</ETag><Size>{size}</Size><StorageClass>STANDARD</StorageClass></Version>")

        def marker(key, vid):
            return (f"<DeleteMarker><Key>{key}</Key><VersionId>{vid}</VersionId>"
                    f"<IsLatest>true</IsLatest><LastModified>{DATE}</LastModified></DeleteMarker>")

        entries, prefixes = [], []
        if delimited and prefix == "":
            entries.append(version("kept.txt", "v-kept", True, 4))
            entries.append(version("gone.txt", "v-gone", restored, 5))
            if not restored:
                entries.append(marker("gone.txt", "dm-gone"))
            prefixes.append("gone-folder/")
        elif delimited and prefix == "gone-folder/":
            entries.append(version("gone-folder/old.txt", "v-old", False, 3))
            entries.append(marker("gone-folder/old.txt", "dm-old"))
        elif prefix == "gone.txt":
            entries.append(version("gone.txt", "v-gone", restored, 5))
            if not restored:
                entries.append(marker("gone.txt", "dm-gone"))
        common = "".join(f"<CommonPrefixes><Prefix>{p}</Prefix></CommonPrefixes>" for p in prefixes)
        body = (
            f'<?xml version="1.0" encoding="UTF-8"?><ListVersionsResult xmlns="{XMLNS}">'
            f"<Name>history</Name><Prefix>{prefix}</Prefix><KeyMarker></KeyMarker>"
            "<VersionIdMarker></VersionIdMarker><MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated>"
            f"{''.join(entries)}{common}</ListVersionsResult>"
        )
        return xml_response(self, body)

    def list_versions(self, bucket, key, query):
        bump("versions")
        if bucket == "history":
            return self.history_versions(query)
        prefix = query.get("prefix", ["readme.txt"])[0]
        body = (
            f'<?xml version="1.0" encoding="UTF-8"?><ListVersionsResult xmlns="{XMLNS}">'
            f"<Name>{bucket}</Name><Prefix>{prefix}</Prefix>"
            "<KeyMarker></KeyMarker><VersionIdMarker></VersionIdMarker>"
            "<MaxKeys>1000</MaxKeys><IsTruncated>false</IsTruncated>"
            "<Version><Key>readme.txt</Key><VersionId>v1</VersionId><IsLatest>true</IsLatest>"
            f"<LastModified>{DATE}</LastModified><ETag>&quot;etag1&quot;</ETag>"
            "<Size>12</Size><StorageClass>STANDARD</StorageClass></Version>"
            "</ListVersionsResult>"
        )
        return xml_response(self, body)


def main():
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 0
    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    port = server.server_address[1]
    print(f"LISTENING {port}", flush=True)
    while True:
        SERVER["server"] = server
        server.serve_forever()
        # Only a lab-mode outage stops serve_forever; listen again after it.
        server.server_close()
        print(f"OUTAGE {SERVER['outage']}s", flush=True)
        time.sleep(SERVER["outage"])
        server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
        print(f"LISTENING {port}", flush=True)


if __name__ == "__main__":
    main()

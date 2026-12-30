"""A local server for `test_aws_sigv4.mojo` that works out each request's AWS signature for itself.

It answers every request with `name=value` lines that say what arrived, starting with `signature=` and one of
`valid`, `wrong` or `none`. Prints its port, then serves in the background so the caller does not wait. It stops
on `GET /shutdown`, or by itself after two minutes in case the tests crash.
"""

import hashlib
import hmac
import os
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, unquote

SECRET = "secret/with:odd+chars"
flaky_requests = 0


def sign(key, message):
    return hmac.new(key, message.encode(), hashlib.sha256).digest()


def check_signature(method, target, headers, body):
    """Follows https://docs.aws.amazon.com/IAM/latest/UserGuide/reference_sigv-create-signed-request.html"""
    algorithm, _, rest = headers.get("authorization", "").partition(" ")
    if algorithm != "AWS4-HMAC-SHA256":
        return "none"
    fields = dict(field.strip().split("=", 1) for field in rest.split(","))
    _, date, region, service, _ = fields["Credential"].rsplit("/", 4)

    path, _, query = target.partition("?")
    # S3 encodes the path once, and every other service twice.
    path = quote(unquote(path) if service == "s3" else path, safe="/~")
    pairs = [pair.partition("=") for pair in query.split("&") if pair]
    query = "&".join(
        sorted(f"{quote(unquote(name), safe='~')}={quote(unquote(value), safe='~')}" for name, _, value in pairs)
    )
    signed = fields["SignedHeaders"]
    signed_headers = "".join(f"{name}:{' '.join(headers[name].split())}\n" for name in signed.split(";"))

    actual_hash = hashlib.sha256(body).hexdigest()
    payload_hash = headers.get("x-amz-content-sha256", actual_hash)
    if payload_hash not in (actual_hash, "UNSIGNED-PAYLOAD"):
        return "wrong"

    request = "\n".join([method, path, query, signed_headers, signed, payload_hash])
    scope = f"{date}/{region}/{service}/aws4_request"
    to_sign = "\n".join([algorithm, headers["x-amz-date"], scope, hashlib.sha256(request.encode()).hexdigest()])
    key = f"AWS4{SECRET}".encode()
    for part in (date, region, service, "aws4_request"):
        key = sign(key, part)
    return "valid" if sign(key, to_sign).hex() == fields["Signature"] else "wrong"


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def read_body(self):
        if self.headers.get("Transfer-Encoding") != "chunked":
            return self.rfile.read(int(self.headers.get("Content-Length", 0)))
        data = b""
        while size := int(self.rfile.readline(), 16):
            data += self.rfile.read(size)
            self.rfile.readline()
        self.rfile.readline()
        return data

    def handle_request(self):
        global flaky_requests
        body = self.read_body()
        headers = {name.lower(): value for name, value in self.headers.items()}
        signature = check_signature(self.command, self.path, headers, body)

        code, location = 200, None
        if self.path == "/redirect":
            # The same server, but another host as far as libcurl can tell.
            code, location = 307, f"http://localhost:{self.server.server_port}/landed"
        elif self.path == "/flaky":
            flaky_requests += 1
            # Fail an attempt with the wrong signature for good, so that a retry must be signed properly too.
            code = 403 if signature != "valid" else 503 if flaky_requests % 3 else 200

        lines = [f"signature={signature}", f"path={self.path}", f"body={body.decode()}"]
        for name in ("content-length", "transfer-encoding", "x-amz-content-sha256", "x-amz-security-token"):
            lines.append(f"{name}={headers.get(name, '-')}")
        lines.append(f"credential={headers.get('authorization', '-').partition('Credential=')[2].partition(',')[0]}")
        answer = "\n".join(lines).encode() + b"\n"

        self.send_response(code)
        if location:
            self.send_header("Location", location)
        self.send_header("Content-Length", str(len(answer)))
        self.send_header("X-Signature", signature)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(answer)
        if self.path == "/shutdown":
            threading.Thread(target=self.server.shutdown).start()

    do_GET = handle_request
    do_HEAD = handle_request
    do_POST = handle_request
    do_PUT = handle_request
    do_PATCH = handle_request
    do_DELETE = handle_request
    do_OPTIONS = handle_request


class Server(ThreadingHTTPServer):
    daemon_threads = True


server = Server(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
if os.fork():
    os._exit(0)
null = os.open(os.devnull, os.O_RDWR)
for fd in range(3):
    os.dup2(null, fd)
os.setsid()
threading.Timer(120, os._exit, (0,)).start()
server.serve_forever()
os._exit(0)

"""A local server for `test_streaming.mojo`, with responses that arrive slowly, break off or never end.

Prints its port, then serves in the background so the caller does not wait. It stops on `GET /shutdown`,
or by itself after two minutes in case the tests crash.
"""

import os
import re
import select
import socket
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

flaky_requests = 0
REDIRECT_TO_ECHO = re.compile(r"/redirect-(\d{3})")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def head(self, code=200, **headers):
        self.send_response(code)
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.end_headers()
        self.wfile.flush()

    def write(self, data):
        self.wfile.write(data)
        self.wfile.flush()

    def chunk(self, data):
        self.write(b"%x\r\n%s\r\n" % (len(data), data))

    def body(self, data, code=200, **headers):
        self.head(code, Content_Length=str(len(data)), **headers)
        self.write(data)

    def do_GET(self):
        global flaky_requests
        path = self.path
        if path == "/echo" or REDIRECT_TO_ECHO.fullmatch(path):
            return self.do_POST()
        elif path == "/events":
            self.head(Content_Type="text/event-stream", Transfer_Encoding="chunked")
            for i in range(3):
                time.sleep(0.4)
                self.chunk(b"data: %d\n\n" % i)
            self.chunk(b"")
        elif path == "/redirect":
            self.body(b"not this", 302, Location="/events")
        elif path == "/redirect-without-location":
            self.body(b"choose", 300)
        elif path == "/early-hints":
            self.write(b"HTTP/1.1 103 Early Hints\r\nLink: </a>\r\n\r\n")
            time.sleep(0.2)
            self.body(b"final")
        elif path == "/large":
            block = b"x" * 65536
            self.head(Content_Length=str(len(block) * 1600))
            for _ in range(1600):
                self.wfile.write(block)
        elif path == "/dropped":
            self.head(Content_Length="1000")
            self.write(b"one\ntwo\npart")
            self.close_connection = True
        elif path == "/no-response":
            self.close_connection = True
        elif path == "/stalled":
            self.head(Content_Length="1000")
            self.write(b"start")
            time.sleep(5)
            self.close_connection = True
        elif path == "/slow-headers":
            time.sleep(3)
            self.body(b"late")
        elif path == "/late-error":
            self.head(500, Transfer_Encoding="chunked")
            time.sleep(1.5)
            self.chunk(b"late")
            self.chunk(b"")
        elif path == "/endless-error":
            self.head(500, Transfer_Encoding="chunked")
            self.chunk(b"what went wrong")
            time.sleep(5)
            self.close_connection = True
        elif path == "/trailers":
            self.head(Transfer_Encoding="chunked", Trailer="X-Sum")
            self.chunk(b"body")
            self.write(b"0\r\nX-Sum: 1\r\n\r\n")
        elif path == "/empty":
            self.head(204)
        elif path == "/flaky":
            flaky_requests += 1
            if flaky_requests % 3:
                self.body(b"try again", 503)
            else:
                self.body(b"worked")
        elif path == "/set-cookie":
            self.body(b"", Set_Cookie="flavor=oat; Path=/")
        elif path == "/client":
            self.body(b"%d %s" % (self.client_address[1], self.headers.get("Cookie", "-").encode()))
        elif path == "/shutdown":
            self.body(b"")
            threading.Thread(target=self.server.shutdown).start()
        else:
            self.body(b"", 404)

    def read_body(self):
        if self.headers.get("Transfer-Encoding") != "chunked":
            return self.rfile.read(int(self.headers.get("Content-Length", 0)))
        data = b""
        while size := int(self.rfile.readline(), 16):
            data += self.rfile.read(size)
            self.rfile.readline()
        self.rfile.readline()
        return data

    def do_POST(self):
        global flaky_requests
        if self.path == "/reject-early":
            # Answer before reading the body, then read it slowly.
            self.head(Transfer_Encoding="chunked")
            self.chunk(b"early")
            time.sleep(0.3)
            data = self.read_body()
            self.chunk(b" %d %d" % (len(data), data.count(b"y")))
            self.chunk(b"")
        elif self.path == "/redirect":
            self.read_body()
            self.body(b"", 307, Location="/echo")
        elif redirect := REDIRECT_TO_ECHO.fullmatch(self.path):
            # `/redirect-301` and so on: any method, with its body, is sent on to `/echo`.
            self.read_body()
            self.body(b"", int(redirect[1]), Location="/echo")
        elif self.path == "/flaky":
            data = self.read_body()
            flaky_requests += 1
            self.body(data, 200 if flaky_requests % 3 == 0 else 503)
        else:
            data = self.read_body()
            self.body(
                self.command.encode() + b" " + self.headers.get("Content-Type", "-").encode() + b" " + data
            )

    do_PUT = do_POST
    do_PATCH = do_POST
    do_DELETE = do_POST
    do_OPTIONS = do_POST
    do_QUERY = do_POST

    def do_CONNECT(self):
        """Acts as a proxy for an HTTPS request."""
        host, port = self.path.rsplit(":", 1)
        with socket.create_connection((host, int(port)), timeout=30) as upstream:
            self.write(b"HTTP/1.1 200 Connection established\r\nX-From: proxy\r\n\r\n")
            sockets = [self.connection, upstream]
            while True:
                for source in select.select(sockets, [], [])[0]:
                    data = source.recv(65536)
                    if not data:
                        self.close_connection = True
                        return
                    (upstream if source is self.connection else self.connection).sendall(data)


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, request, client_address):
        pass  # Tests close connections early on purpose.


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

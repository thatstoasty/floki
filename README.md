# floki

A `requests` like HTTP client for Mojo, leveraging `libcurl` under the hood.

![Mojo Version](https://img.shields.io/badge/Mojo%F0%9F%94%A5-1.3.0-orange)
![Build Status](https://github.com/thatstoasty/floki/actions/workflows/build.yml/badge.svg)
![Test Status](https://github.com/thatstoasty/floki/actions/workflows/test.yml/badge.svg)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

```mojo no_run
import floki

def main() raises -> None:
    var response = floki.get("https://example.com")
    for pair in response.headers.items():
        print(pair.key, ": ", pair.value)
    print(response.as_text())
```

## Adding the `floki` package to your project

### Pre-requisites

You'll need to enable the `pixi-build` preview by adding this to the workspace section of your `pixi.toml` file.

```bash
preview = ["pixi-build"]
```

Then, add `"https://prefix.dev/pixi-build-backends"` to the list of channels in your `pixi.toml` file. You can add it with:

```bash
pixi workspace channel add "https://prefix.dev/pixi-build-backends"
```

Next, ensure that Modular's `mojo-forge` Conda channel is included in your `Pixi` project's workspace channel list. You can add it with:

```bash
pixi workspace channel add "https://forge.mojolang.org"
```

### Installing it from `mojo-forge`

Add `floki` to your project's dependencies and install it from Modular's `mojo-forge` Conda channel with the following command:

```bash
pixi add floki && pixi install
```

This will add `floki` to your project's dependencies and install it along with its dependencies.

### Building it from source

There's two ways to build `floki` from source: directly from the Git repository or by cloning the repository locally.

#### Building from source: Git

Run the following commands in your terminal:

```bash
pixi add floki --git "https://github.com/thatstoasty/floki.git" --tag "v0.7.0" && pixi install
```

#### Building from source: Local

```bash
# Clone the repository to your local machine
git clone https://github.com/thatstoasty/floki.git

# Add the package to your project from the local path
pixi add -s ./path/to/floki && pixi install
```

## Configuring library paths

Floki leverages `mojo-curl` as an FFI interface to `libcurl`, which it loads as a dynamic library at runtime. `mojo-curl` looks for `libcurl` in this order:

1. The `LIBCURL_LIB_PATH` compile-time define (`-D LIBCURL_LIB_PATH=...`).
2. The `LIBCURL_LIB_PATH` environment variable.
3. The active Pixi environment, via `$CONDA_PREFIX`:

| macOS | Linux |
| --- | --- |
| `$CONDA_PREFIX/lib/libcurl.dylib` | `$CONDA_PREFIX/lib/libcurl.so` |

If you run your program through `pixi run` (or inside `pixi shell`), `CONDA_PREFIX` is set and `libcurl` is already in the expected location, so no additional configuration is needed.

### Custom library paths

If you run outside of the Pixi environment, such as a binary compiled with `mojo build`, or want to load a different `libcurl`, point Floki at it with either an **environment variable** or a **compile-time define**.

#### Environment variable

Set `LIBCURL_LIB_PATH` before running your program:

```bash
mojo build my_program.mojo -o my_program
LIBCURL_LIB_PATH="/usr/lib/libcurl.so" ./my_program
```

See [`examples/env_var_loading`](examples/env_var_loading) for a runnable version of this, which builds a binary and runs it with only `LIBCURL_LIB_PATH` to find `libcurl`.

#### Compile-time define

Pass the path as a `-D` flag when compiling or running:

```bash
mojo build -D LIBCURL_LIB_PATH="/usr/lib/libcurl.so" my_program.mojo -o my_program
```

The compile-time define takes priority over the environment variable, which takes priority over the Pixi environment.

## Features

Floki aims to provide a `requests`-like experience on top of `libcurl`.

- All standard HTTP methods: `get`, `post`, `put`, `patch`, `delete`, `head`, and `options`.
- `query` for the QUERY method ([RFC 10008](https://www.rfc-editor.org/rfc/rfc10008.html)): a safe, idempotent request that carries its query in the body.
- One-shot free functions (`floki.get(...)`) or a reusable `Session` that persists configuration across requests.
- Request bodies from JSON, form-encoded data, raw bytes, files, or your own structs.
- Authentication helpers (Basic, Bearer, AWS SigV4) plus a pluggable `Auth` trait for custom schemes.
- Query parameters, custom headers, and automatic redirect handling.
- Cookie parsing and a cookie jar.
- Ergonomic responses: status-class checks, body as text/bytes/typed or dynamic JSON, and case-insensitive headers.
- Streaming responses: read large downloads, NDJSON and server-sent events while they arrive.
- Session-level timeout, retry-with-backoff, proxy, and TLS verification controls.

### Methods

Every method is available both as a free function and as a `Session` method:

```mojo no_run
import floki
from floki.session import Session

def main() raises -> None:
    var r = floki.get("https://httpbin.org/get")

    var session = Session()
    var r2 = session.delete("https://httpbin.org/delete")
    var r3 = session.query("https://httpbingo.org/anything", data={"limit": 10})
```

### Request bodies: JSON, forms, and more

Pass a dictionary literal to send JSON, or wrap it in `FormData` for
`application/x-www-form-urlencoded`:

```mojo no_run
import floki
from floki.forms import FormData

def main() raises -> None:
    # JSON body (Content-Type: application/json)
    var r = floki.post("https://httpbin.org/post", data={"key": "value"})

    # Form-encoded body (Content-Type: application/x-www-form-urlencoded)
    var r2 = floki.post("https://httpbin.org/post", data=FormData({"key": "value"}))
```

Raw bytes, file handles, and arbitrary `Writable` structs can also be sent as the body.

### Working with responses

A `Response` exposes the status, headers, and body, with convenience accessors for
the common cases:

```mojo no_run
import floki

def main() raises -> None:
    var r = floki.get("https://httpbin.org/get")

    # Status checks by class (1xx-5xx), plus the exact `is_ok` (200 only).
    if r.is_success():        # any 2xx
        print(r.status.code, r.reason())
    if r.is_client_error() or r.is_server_error():
        r.raise_for_status()  # raises HTTPError on a non-2xx response

    # Body as text, raw bytes, or JSON.
    print(r.as_text())                    # StringSpan over the body
    var data = r.as_json()                # dynamic JSON, e.g. data["url"]

    # Headers are looked up case-insensitively.
    print(r.content_type())            # value of the Content-Type header
    print(r.header("x-request-id", "<none>"))
```

For typed JSON, deserialize straight into a struct with `r.as[T]()`:

```mojo no_run
import floki

@fieldwise_init
struct Todo(Defaultable):
    var id: Int
    var title: String

    def __init__(out self):
        self.id = 0
        self.title = ""

def main() raises -> None:
    var r = floki.get("https://jsonplaceholder.typicode.com/todos/1")
    var todo = r.as[Todo]()
    print(todo.id, todo.title)
```

`raise_for_status()` treats any 2xx as success, so `201 Created` and `204 No Content`
do not raise.

### Streaming responses

Pass `stream=True` as a parameter to the Session HTTP methods or free functions to return as soon as the status and headers arrive. The
response is then a `StreamingResponse`, whose body is read while it arrives instead of being held
in memory as a whole:

```mojo no_run
from floki.session import Session

def main() raises -> None:
    var session = Session()
    var response = session.get[stream=True]("https://httpbingo.org/drip")
    response.raise_for_status()
    while case .some(chunk) = response.next_chunk():
        print(len(chunk), "bytes")
```

| Method | Returns |
| --- | --- |
| `next_chunk()` | The bytes that have arrived, or `None` at the end of the body. |
| `next_line()` | The next line, such as one document of an NDJSON response, or `None`. |
| `next_event()` | The next server-sent event, or `None`. |
| `read()` | The rest of the body, e.g. `response.read().as_json()`. |
| `write_to(path)` | Writes the rest of the body to a file, and returns its size. |

Every request method but `head`, on a `Session` or as a free function such as `floki.get`, takes
`stream=True`, and with it the same arguments as without, such as
`data` for `post`, including an open file. For example, to read server-sent events
from an API that takes JSON:

```mojo no_run
from floki.session import Session
from floki.timeout import Timeout

def main() raises -> None:
    var session = Session(timeout=Timeout(connect=5.0, total=30.0, idle=60.0))
    var response = session.post[stream=True]("https://api.example.com/chat", data={"prompt": "Hello"})
    response.raise_for_status()
    while case .some(event) = response.next_event():
        print(event.event, event.data)

    var updated = session.put[stream=True]("https://api.example.com/chat", data={"prompt": "Hi"})
```

- These methods raise a `RequestError` if the connection fails, so a body that was cut off
  does not look complete.
- `Timeout.total` ends when the headers arrive. Use `Timeout.idle` to limit each wait for more data.
- Retries stop once the streaming request returns, since part of the body may have been used by then.
- The session stays usable during a stream, also for other streams, which share its cookies and
  connections. Use a session and its streams from one thread at a time.
- The connection is closed when the response is no longer used, or with `close()`.

`chunks()`, `lines()` and `events()` do the same in a `for` loop. Mojo's `for` loops cannot raise,
so a failed connection just ends the loop. Always call `raise_if_error()` after it, or a body that
was cut off looks complete:

```mojo no_run
from floki.session import Session

def main() raises -> None:
    var session = Session()
    var response = session.get[stream=True]("https://httpbingo.org/stream/3")
    response.raise_for_status()
    for line in response.lines():
        print(line)
    response.raise_if_error()
```

### Handling request errors

When a request fails *before* a usable response comes back — a DNS failure, a refused
connection, a timeout, a TLS problem — floki raises a `RequestError`. (This is distinct
from `HTTPError`, which `raise_for_status()` raises when a response *was* received but
carried a non-2xx status.)

`RequestError` is a union with one case per category of failure:

| Case | Raised when |
| --- | --- |
| `.timeout(error)` | The request exceeded its configured timeout. |
| `.connection(error)` | The server couldn't be reached (DNS failure, refused/dropped connection). |
| `.tls(error)` | A TLS/SSL handshake or certificate-verification failure. |
| `.too_many_redirects(error)` | The request followed more redirects than allowed. |
| `.transport(error)` | Any other transport-level failure. |
| `.libcurl(error)` | libcurl failed outside the transfer, e.g. it rejected an option or ran out of memory. |
| `.other(error)` | The request could not be prepared, e.g. its body could not be serialized. |

In the transport cases, `error` is the `CurlError` behind the failure: `error.code` is libcurl's
result code, and `error.detail` its detailed message, if any. In `.libcurl`, it is a `LibcurlError`, with
one case for each error `mojo-curl` raises, and in `.other` a plain `Error`.
Use `match` to branch on the category:

```mojo no_run
import floki

def main() raises -> None:
    try:
        var r = floki.get("https://example.com")
        print(r.status.code)
    except e:  # `e` is a `RequestError`
        match e:
            case .timeout(_):
                print("Timed out:", e)
            case .connection(_):
                print("Could not connect:", e)
            case .tls(_):
                print("TLS failure:", e)
            case _:
                print("Request failed:", e)
```

If you don't need to branch on the category, a `RequestError` is `Writable`, so you can
print or format it directly for a human-readable message.

### Authentication

Basic and Bearer helpers are built in, and any type implementing the `Auth` trait
can supply its own headers. Authentication is provided per request:

```mojo no_run
import floki
from floki import Headers
from floki.auth import Auth, BasicAuth, BearerAuth

def main() raises -> None:
    var r = floki.get("https://httpbin.org/basic-auth/user/pass", auth=BasicAuth("user", "pass"))
    var r2 = floki.get("https://api.example.com/me", auth=BearerAuth("my-token"))

# Custom scheme: implement `apply` to set whatever headers you need.
@fieldwise_init
struct ApiKeyAuth(Auth):
    var key: String

    def apply(self, mut headers: Headers):
        headers["X-Api-Key"] = self.key
```

A header you set explicitly on the request always takes precedence over the `auth` argument.

#### AWS requests

`AwsSigV4Auth` signs requests to AWS APIs, and to S3-compatible services, with Signature Version 4:

```mojo no_run
import floki
from floki.auth import AwsSigV4Auth

def main() raises -> None:
    # Reads AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_SESSION_TOKEN and AWS_REGION.
    var auth = AwsSigV4Auth.from_env(service="dynamodb")
    var r = floki.post(
        "https://dynamodb.us-east-1.amazonaws.com/",
        headers={
            "X-Amz-Target": "DynamoDB_20120810.ListTables",
            "Content-Type": "application/x-amz-json-1.0",
        },
        data={"Limit": 10},
        auth=auth,
    )

    # Or pass the credentials yourself.
    var s3 = AwsSigV4Auth("AKIA...", "secret", region="us-east-1", service="s3")
    with open("photo.jpg", "r") as f:
        _ = floki.put("https://my-bucket.s3.us-east-1.amazonaws.com/photo.jpg", data=f, auth=s3)
```

- Signed requests do not follow redirects unless the request passes `allow_redirects=True`, since the session
  token would be sent to the new host.
- To send a file to a service other than S3, set the `X-Amz-Content-Sha256` header to the hex SHA-256 of its contents.
- It cannot be used with `Session(path_as_is=True)`, and does not create presigned URLs.

### Query parameters

```mojo no_run
import floki

def main() raises -> None:
    var r = floki.get("https://httpbin.org/get", query_parameters={"q": "mojo", "page": "1"})
```

### Timeouts

Configure granular connect/total/idle timeouts (in seconds) on a `Session`. `idle` limits how
long a request may go without any data moving. A bare number is treated as the total timeout:

```mojo no_run
from floki.session import Session
from floki.timeout import Timeout

def main() raises -> None:
    var session = Session(timeout=Timeout(connect=5.0, total=30.0, idle=10.0))
    var quick = Session(timeout=10)  # 10 second total timeout
    var r = session.get("https://example.com")
```

### Retries with backoff

Retry failed transfers and retryable status codes with exponential backoff:

```mojo no_run
from floki.session import Session
from floki.retry import Retry

def main() raises -> None:
    var session = Session(
        retry=Retry(max_retries=3, backoff_factor=0.5, status_forcelist=[500, 502, 503, 504])
    )
    var r = session.get("https://example.com")
```

The delay before retry *n* is `backoff_factor * 2 ** (n - 1)` seconds.

### Proxies

```mojo no_run
from floki.session import Session
from floki.proxy import Proxy

def main() raises -> None:
    var session = Session(proxy=Proxy("http://proxy.example:8080"))

    # With credentials and a bypass list:
    var authed = Session(
        proxy=Proxy(
            "http://proxy.example:8080",
            username="user",
            password="secret",
            no_proxy=["localhost", "127.0.0.1"],
        )
    )
    var r = session.get("https://example.com")
```

### TLS verification

TLS certificate and hostname verification is enabled by default. It can be disabled
(use with great caution) or pointed at a custom certificate authority bundle:

```mojo no_run
from std.pathlib import Path
from floki.session import Session
from floki.tls import TLS

def main() raises -> None:
    # Disable verification — only for testing or trusted networks.
    var insecure = Session(tls=TLS(verify=False))

    # Use a custom CA bundle (e.g. a private PKI or self-signed cert).
    var custom = Session(tls=TLS(ca_bundle=Path("/path/to/ca-bundle.pem")))
    var r = custom.get("https://internal.example.com")
```

> `timeout`, `retry`, `proxy`, and `tls` are also accepted directly by the free
> functions (e.g. `floki.get(url, timeout=10)`), which forward them to the one-shot
> `Session` they create internally.

## TODO

### TODO: Features

- Free functions for streaming.
- `multipart/form-data` file uploads (files=): today only `x-www-form-urlencoded` is supported, so real file uploads aren't possible.
- Response encoding awareness: `as_text()` assumes UTF-8 and raises otherwise; it ignores the charset in `Content-Type`. At minimum, expose a lossy decode fallback.
- `Accept-Encoding` / transparent decompression: ability to set it so gzip/deflate responses come back decoded (libcurl does this if you enable it).
- Multi-value response headers: Headers wraps `Dict[String, String]`, so repeated headers collapse (`Set-Cookie` is handled separately by the jar, but others are lost).
- Add support for passing Dict data to session methods. Just passing a dict literal is a little limiting. I've tried, but it gets very hairy trying to convert it to an emberjson Value object.

### TODO: Optimizations

- Cleanup cookie parsing code, it seems pretty slow.
- I should update `mojo-curl` bindings to indicate which Easy handle methods mutate the handle. It's deceptive that they're all marked as borrowing self immutably, because it can update the Easy handle's internal state via FFI.

### TODO: Bugs

- Sus out the myriad of bugs and edge cases that may arise as libcurl and requests can do A LOT of things, that I've never used before. Please open issues and open PRs to help address these gaps where possible.

Reminder, this is a hobby project! You're free to fork it and make changes as you see fit.

# Floki

An HTTP client for Mojo with a `requests`-like API, built on `libcurl`.

![Mojo Version](https://img.shields.io/badge/Mojo%F0%9F%94%A5-1.3.0-orange)
![Build Status](https://github.com/thatstoasty/floki/actions/workflows/build.yml/badge.svg)
![Test Status](https://github.com/thatstoasty/floki/actions/workflows/test.yml/badge.svg)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

```mojo no_run
import floki

def main() raises -> None:
    var response = floki.get("https://example.com")
    print(response.status.code)
    print(response.as_text())
```

**Contents:** [Features](#features) · [Installation](#installation) · [Quick start](#quick-start) ·
[Requests](#requests) · [Responses](#responses) · [Errors](#errors) · [Sessions](#sessions) ·
[Streaming](#streaming) · [AWS requests](#aws-requests) · [Library paths](#library-paths) ·
[Examples](#examples) · [Limitations](#limitations) · [Contributing](#contributing)

## Features

- [All standard HTTP methods](#methods), and the QUERY method.
- [Request bodies](#request-bodies) from JSON, forms, bytes, files, or your own structs.
- [Authentication](#authentication) with Basic, Bearer, [AWS SigV4](#aws-requests), or your own scheme.
- [Responses](#responses) as text, bytes, dynamic JSON, or typed JSON.
- [Sessions](#sessions) that share cookies, connections, and settings across requests.
- [Timeouts](#timeouts), [retries](#retries), [proxies](#proxies), and [TLS settings](#tls-verification).
- [Streaming](#streaming) for large downloads, NDJSON, and server-sent events.

## Installation

Floki requires Mojo 1.3.0 and [Pixi](https://pixi.sh). It supports macOS on ARM, and Linux on x86-64 and ARM.

### Add the channels

Every install method needs these channels in your Pixi project. The first supplies Mojo, and the second supplies
Floki's Mojo dependencies:

```bash
pixi workspace channel add "https://conda.modular.com/max"
pixi workspace channel add "https://forge.mojolang.org"
```

Your project also needs `conda-forge`, which `pixi init` adds by default.

### Install from `mojo-forge`

```bash
pixi add floki
```

### Build from source

Source builds use a Pixi preview feature. Enable it first:

```bash
pixi workspace preview add pixi-build
```

Then add Floki from Git:

```bash
pixi add floki --git "https://github.com/thatstoasty/floki.git" --tag "v0.7.0"
```

Or add it from a local clone:

```bash
git clone https://github.com/thatstoasty/floki.git ../floki
pixi add floki --path ../floki
```

## Quick start

This program sends a GET request with query parameters, then sends JSON with a POST request:

```mojo no_run
import floki

def main() raises -> None:
    var r = floki.get("https://httpbin.org/get", query_parameters={"q": "mojo"})
    r.raise_for_status()
    print(r.as_json()["url"])

    var created = floki.post("https://httpbin.org/post", data={"name": "floki"})
    created.raise_for_status()
    print(created.as_text())
```

Save it as `main.mojo`, and run it in your Pixi environment:

```bash
pixi run mojo main.mojo
```

## Requests

### Methods

Floki has a function for each method: `get`, `post`, `put`, `patch`, `delete`, `head`, `options`, and `query`.
Each one is also a method of [`Session`](#sessions).

```mojo no_run
import floki
from floki import Session

def main() raises -> None:
    var r = floki.get("https://httpbin.org/get")

    var session = Session()
    var r2 = session.delete("https://httpbin.org/delete")
    var r3 = session.query("https://httpbingo.org/anything", data={"limit": 10})
```

`query` sends the QUERY method ([RFC 10008](https://www.rfc-editor.org/rfc/rfc10008.html)). It is a safe, idempotent
request that carries its query in the body.

### Query parameters and headers

```mojo no_run
import floki

def main() raises -> None:
    var r = floki.get(
        "https://httpbin.org/get",
        query_parameters={"q": "mojo", "page": "1"},
        headers={"Accept": "application/json"},
    )
```

### Request bodies

The type of `data` decides what Floki sends:

| Type of `data` | Body | Default `Content-Type` |
| --- | --- | --- |
| Dictionary | JSON | `application/json` |
| `FormData` | Encoded form fields | `application/x-www-form-urlencoded` |
| `String`, `Span[Byte]`, or `List[Byte]` | The bytes, unchanged | None |
| `FileHandle` | The file, from its current position | None |
| Your own struct | The struct, serialized to JSON | `application/json` |

```mojo no_run
import floki
from floki import FormData

@fieldwise_init
struct Point:
    var x: Int
    var y: Int

def main() raises -> None:
    var url = "https://httpbin.org/post"
    var json = floki.post(url, data={"key": "value"})
    var form = floki.post(url, data=FormData({"key": "value"}))
    var raw = floki.post(url, data="hello".as_bytes(), headers={"Content-Type": "text/plain"})
    var typed = floki.post(url, data=Point(1, 2))

    with open("data.json", "r") as f:
        var file = floki.post(url, data=f, headers={"Content-Type": "application/json"})
```

A `Content-Type` header that you set takes precedence over the default. Set one for bytes and files, because
Floki does not guess their type.

These defaults match Python's `requests`, with one exception. In `requests`, `data={...}` sends a form. In Floki, it
sends JSON. Use `FormData` to send a form.

### Authentication

Pass `BasicAuth` or `BearerAuth` as the `auth` argument. For any other scheme, implement the `Auth` trait:

```mojo no_run
import floki
from floki import Auth, BasicAuth, BearerAuth, Headers

@fieldwise_init
struct ApiKeyAuth(Auth):
    var key: String

    def apply(self, mut headers: Headers):
        headers["X-Api-Key"] = self.key

def main() raises -> None:
    var basic = floki.get("https://httpbin.org/basic-auth/user/pass", auth=BasicAuth("user", "pass"))
    var bearer = floki.get("https://api.example.com/me", auth=BearerAuth("my-token"))
    var custom = floki.get("https://api.example.com/me", auth=ApiKeyAuth("my-key"))
```

A header that you set on the request takes precedence over the `auth` argument. To sign requests to AWS, see
[AWS requests](#aws-requests).

## Responses

A `Response` holds the status, headers, cookies, and body:

```mojo no_run
import floki

def main() raises -> None:
    var r = floki.get("https://httpbin.org/get")

    # Status
    print(r.status.code, r.reason())
    print(r.is_success())    # True for any 2xx status
    r.raise_for_status()     # Raises HTTPError unless the status is 2xx

    # Headers. Names are not case-sensitive.
    print(r.content_type())
    print(r.header("x-request-id", "<none>"))
    for pair in r.headers.items():
        print(pair.key, ": ", pair.value)

    # Body
    print(r.as_text())           # Raises if the body is not valid UTF-8
    print(len(r.as_bytes()))
    print(r.as_json()["url"])
```

`is_ok()` is true only for status 200. To check for other kinds of status, use `is_informational()`, `is_redirect()`,
`is_client_error()`, and `is_server_error()`.

### Typed JSON

`r.as[T]()` deserializes the body into a struct:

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

### Cookies

`r.cookies` is a `CookieJar`. To find a cookie, give its name and domain. The path defaults to `/`:

```mojo no_run
from floki import CookieKey, Session

def main() raises -> None:
    var session = Session()
    var r = session.get("https://httpbingo.org/cookies/set?theme=dark")
    if case .some(cookie) = r.cookies.get(CookieKey("theme", domain="httpbingo.org")):
        print(cookie.value)

    # The session sends the cookie with later requests to the same site.
    print(session.get("https://httpbingo.org/cookies").as_text())
```

## Errors

Floki reports two kinds of failure:

- **`HTTPError`**: the server responded, but the status was not 2xx. Only `raise_for_status()` raises it.
- **`RequestError`**: the request failed before a usable response arrived. Every request function can raise it.

Use `match` to handle each kind of `RequestError`:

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

If the kind does not matter, print the error directly.

| Case | Raised when | Type of `error` |
| --- | --- | --- |
| `.timeout(error)` | The request exceeded its timeout. | `CurlError` |
| `.connection(error)` | Floki could not reach the server, or the connection dropped. | `CurlError` |
| `.tls(error)` | The TLS handshake or certificate check failed. | `CurlError` |
| `.too_many_redirects(error)` | The request followed more redirects than allowed. | `CurlError` |
| `.transport(error)` | Any other transfer failure occurred. | `CurlError` |
| `.libcurl(error)` | `libcurl` failed outside the transfer. For example, it rejected an option. | `LibcurlError` |
| `.other(error)` | Floki could not prepare the request. For example, the body did not serialize. | `Error` |

For a `CurlError`, `error.code` is the `libcurl` result code. `error.detail` is the detailed message, if there is one.

## Sessions

Use a `Session` when you send more than one request. Its requests share cookies, open connections, default headers, and
the settings in this section.

```mojo no_run
from floki import Session

def main() raises -> None:
    var session = Session(headers={"Accept": "application/json"}, timeout=10)
    var first = session.get("https://httpbin.org/get")
    var second = session.get("https://httpbin.org/headers")
```

For a single request, you can pass `timeout`, `retry`, `proxy`, and `tls` to a free function instead. For example:
`floki.get(url, timeout=10)`.

### Timeouts

All times are in seconds. A bare number sets the total timeout:

```mojo no_run
from floki import Session, Timeout

def main() raises -> None:
    var quick = Session(timeout=10)
    var session = Session(timeout=Timeout(connect=5.0, total=30.0, idle=10.0))
    var r = session.get("https://example.com")
```

- `connect` limits the time to connect.
- `total` limits the whole request.
- `idle` limits the time that passes without any data.

### Retries

```mojo no_run
from floki import Retry, Session

def main() raises -> None:
    var session = Session(
        retry=Retry(max_retries=3, backoff_factor=0.5, status_forcelist=[500, 502, 503, 504])
    )
    var r = session.get("https://example.com")
```

Floki retries failed transfers and the status codes in `status_forcelist`. The delay before retry *n* is
`backoff_factor * 2 ** (n - 1)` seconds.

> [!NOTE]
> Retries apply to every method, including `post`. The server may receive the same request more than once.

### Proxies

```mojo no_run
from floki import Proxy, Session

def main() raises -> None:
    var session = Session(proxy=Proxy("http://proxy.example:8080"))

    # With credentials, and hosts that do not use the proxy:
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

Floki checks TLS certificates and host names by default. To trust a private certificate authority, pass its bundle:

```mojo no_run
from std.pathlib import Path
from floki import Session, TLS

def main() raises -> None:
    var session = Session(tls=TLS(ca_bundle=Path("/path/to/ca-bundle.pem")))
    var r = session.get("https://internal.example.com")
```

> [!WARNING]
> `TLS(verify=False)` disables verification. Use it only for tests or on trusted networks.

### Redirects

Sessions follow redirects by default. Set `allow_redirects` on the session, or on one of its requests:

```mojo no_run
from floki import Session

def main() raises -> None:
    var session = Session(allow_redirects=False)
    var r = session.get("https://httpbingo.org/redirect/1")
    print(r.is_redirect())

    var followed = session.get("https://httpbingo.org/redirect/1", allow_redirects=True)
    print(followed.url)
```

The free functions do not accept `allow_redirects`.

## Streaming

Add `[stream=True]` to a request to read the body while it arrives. The request returns a `StreamingResponse` as soon as
the status and headers arrive:

```mojo no_run
import floki

def main() raises -> None:
    var response = floki.get[stream=True]("https://httpbingo.org/drip")
    response.raise_for_status()
    while case .some(chunk) = response.next_chunk():
        print(len(chunk), "bytes")
```

Every function and `Session` method except `head` supports streaming. The other arguments stay the same.

| Method | Returns |
| --- | --- |
| `next_chunk()` | The bytes that have arrived, or `None` at the end of the body. |
| `next_line()` | The next line, such as one NDJSON document, or `None`. |
| `next_event()` | The next server-sent event, or `None`. |
| `read()` | The rest of the body. For example: `response.read().as_json()`. |
| `write_to(path)` | The number of bytes written, after it saves the rest of the body to a file. |

These methods raise a `RequestError` if the connection fails.

This example sends JSON and reads server-sent events:

```mojo no_run
from floki import Session, Timeout

def main() raises -> None:
    var session = Session(timeout=Timeout(connect=5.0, total=30.0, idle=60.0))
    var response = session.post[stream=True]("https://api.example.com/chat", data={"prompt": "Hello"})
    response.raise_for_status()
    while case .some(event) = response.next_event():
        print(event.event, event.data)
```

### Read a stream with a `for` loop

`chunks()`, `lines()`, and `events()` work in a `for` loop:

```mojo no_run
import floki

def main() raises -> None:
    var response = floki.get[stream=True]("https://httpbingo.org/stream/3")
    response.raise_for_status()
    for line in response.lines():
        print(line)
    response.raise_if_error()
```

> [!WARNING]
> Always call `raise_if_error()` after the loop. A Mojo `for` loop cannot raise, so a failed connection only ends the
> loop. Without this call, an incomplete body looks complete.

### Streaming behavior

- **Timeouts:** `Timeout.total` ends when the headers arrive. Use `Timeout.idle` to limit each wait for more data.
- **Retries:** these stop when the request returns, because your program may have used part of the body.
- **Sessions:** you can send other requests, including other streams, while a stream is open. Use a session and its
  streams from one thread at a time.
- **Closing:** the connection closes when the response is no longer used, or when you call `close()`.

## AWS requests

`AwsSigV4Auth` signs requests to AWS and to S3-compatible services with Signature Version 4:

```mojo no_run
import floki
from floki import AwsSigV4Auth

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

- **Redirects:** signed requests do not follow redirects, because the new host would receive the session token. To
  follow them, pass `allow_redirects=True` to a `Session` method.
- **Files:** to send a file to a service other than S3, set the `X-Amz-Content-Sha256` header to the hex SHA-256 of its
  contents.
- **Not supported:** `AwsSigV4Auth` does not work with `Session(path_as_is=True)`, and does not create presigned URLs.

## Library paths

Floki loads `libcurl` at runtime through `mojo-curl`. Programs that you run with `pixi run` or in `pixi shell` need no
setup.

Set the path yourself in two cases: you run outside the Pixi environment, or you want a different `libcurl`. For
example, a binary from `mojo build` may run outside the environment. `mojo-curl` checks these locations in order:

1. The `LIBCURL_LIB_PATH` compile-time define.
2. The `LIBCURL_LIB_PATH` environment variable.
3. The active Pixi environment: `$CONDA_PREFIX/lib/libcurl.dylib` on macOS, or `$CONDA_PREFIX/lib/libcurl.so` on Linux.

To set the path when you run the program:

```bash
mojo build my_program.mojo -o my_program
LIBCURL_LIB_PATH="/usr/lib/libcurl.so" ./my_program
```

To set the path when you compile the program:

```bash
mojo build -D LIBCURL_LIB_PATH="/usr/lib/libcurl.so" my_program.mojo -o my_program
```

See [`examples/env_var_loading`](examples/env_var_loading) for a complete example.

## Examples

| Example | Shows |
| --- | --- |
| [`request.mojo`](examples/request.mojo) | Common requests and responses |
| [`error_handling.mojo`](examples/error_handling.mojo) | Each kind of `RequestError` |
| [`streaming.mojo`](examples/streaming.mojo) | Server-sent events, NDJSON, and downloads |
| [`flurl`](examples/flurl) | A small `curl`-like command-line tool |
| [`server_client`](examples/server_client) | A client and a local server |
| [`todo`](examples/todo) | A client for a server that uses SQLite |
| [`sqlite_tui`](examples/sqlite_tui) | A terminal interface that looks up users |
| [`env_var_loading`](examples/env_var_loading) | A binary that finds `libcurl` through an environment variable |

![The flurl example sends requests from a terminal](examples/flurl/flurl.gif)

## Limitations

- **File uploads:** Floki does not support `multipart/form-data`. You can send a file as the whole request body.
- **Text encoding:** `as_text()` supports only UTF-8, and ignores the charset in `Content-Type`. Use `as_bytes()` for
  other encodings.
- **Compression:** Floki has no option to request and decompress gzip or deflate responses.
- **Repeated headers:** Floki joins the values with a comma. For `Set-Cookie`, use `r.cookies`.

## Contributing

Floki is a hobby project. Issues and pull requests are welcome, and you are free to fork it. `libcurl` has many features
that Floki does not test yet, so reports of bugs and edge cases are especially useful.

To run the tests:

```bash
pixi run tests
```

These changes would also help:

- Add support for the features in [Limitations](#limitations).
- Make cookie parsing faster.

## License

Floki uses the [MIT License](LICENSE).

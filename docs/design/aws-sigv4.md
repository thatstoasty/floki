# AWS SigV4 request signing

Status: implemented in `floki/auth.mojo`, with tests in `test/test_aws_sigv4.mojo`.

## Summary

Add an `AwsSigV4Auth` scheme that has libcurl sign each request through `CURLOPT_AWS_SIGV4`:

```mojo
from floki.auth import AwsSigV4Auth

def main() raises:
    var auth = AwsSigV4Auth(
        "AKIA...", "secret", region="us-east-1", service="dynamodb", session_token=None
    )
    var r = floki.post(
        "https://dynamodb.us-east-1.amazonaws.com/",
        headers={
            "X-Amz-Target": "DynamoDB_20120810.ListTables",
            "Content-Type": "application/x-amz-json-1.0",
        },
        data={"Limit": "10"},
        auth=auth,
    )
```

No new dependency is needed: mojo-curl v0.7.1 already binds `Easy.aws_sigv4`, `username` and `password`.
The work in Floki is one new hook on `Auth`, the scheme itself, and two fixes around file bodies and redirects.

## How libcurl signs

`CURLOPT_AWS_SIGV4` takes `provider1[:provider2[:region[:service]]]`, which is `aws:amz:<region>:<service>` for AWS.
The key and secret are the handle's username and password. libcurl then builds `X-Amz-Date` and `Authorization`
when it sends the request. From the 8.24.0 source (the version in `pixi.lock`):

| Topic | Behavior | What it means for Floki |
|---|---|---|
| Signed headers | `Host`, `X-Amz-Date`, and every header in `CURLOPT_HTTPHEADER` | Floki's headers, including `User-Agent`, are signed. A proxy that rewrites one breaks the signature. |
| curl's own headers | Not signed | This includes the default `Content-Type: application/x-www-form-urlencoded`. Callers should set `Content-Type`. |
| Session token | No support | Floki must add `X-Amz-Security-Token`. libcurl then signs it like any other header. |
| Payload hash | Hashes `POSTFIELDS`; otherwise uses the hash of an empty body | Floki sends in-memory bodies as post fields for every method, so they work. File bodies do not. |
| S3 payload | Adds `X-Amz-Content-Sha256`, using `UNSIGNED-PAYLOAD` when the body is unknown | S3 file uploads can be signed, but the body is not covered by the signature. |
| Caller's `X-Amz-Content-Sha256` | Used as given | The way to sign a file body for other services. |
| Path | Encoded again, except for S3 services | Matches AWS. The check is case-sensitive, so the service must be `s3`, not `S3`. |
| Caller's `X-Amz-Date` | Used as the signing time | Allows fixed dates in tests, but retries then reuse that date. |
| Existing `Authorization` | Skips signing | Matches Floki's rule that explicit headers win. |
| `PATH_AS_IS` | The transfer fails with `CURLE_BAD_FUNCTION_ARGUMENT` | Cannot be used with `Session(path_as_is=True)`. |
| Missing region or service | Guessed from the host's first labels | Wrong for `bucket.s3.us-east-1.amazonaws.com`, so Floki requires both. |

**libcurl version.** mojo-curl allows `>=8.17`. Up to 8.23, libcurl signs S3 paths exactly as sent; 8.24 also encodes
reserved characters such as `=` and `(` that the URL left raw. On older versions, S3 keys containing them must be
percent-encoded in the URL. Floki therefore requires `libcurl >=8.24`.

## Design

### 1. A second hook on `Auth`

`Auth.apply` only sees headers, so it cannot turn on signing. Add a hook with a default body, so existing custom
schemes keep compiling:

```mojo
trait Auth(Copyable):
    comptime FOLLOWS_REDIRECTS: Bool = True
    """Whether redirects are followed when a request does not say."""

    def apply(self, mut headers: Headers):
        ...

    def configure(self, mut easy: Easy, headers: Headers, data: RequestData[_]) raises RequestError:
        """Sets the libcurl options this scheme needs. By default, none."""
        pass
```

`_configure` in `session.mojo` calls it after merging headers and before creating the `CurlList`, which must not leak
if the hook raises. That one call covers buffered and streamed requests, and the existing `easy.reset()` clears the
credentials afterwards.

```mojo
comptime if A != NoAuth:
    auth.configure(easy, headers, data)
```

This puts mojo-curl's `Easy` in a public trait. `Session.easy` is already public, and the hook would also allow
Digest or NTLM later.

### 2. `AwsSigV4Auth`

```mojo
struct AwsSigV4Auth(Auth):
    comptime FOLLOWS_REDIRECTS: Bool = False

    var access_key_id: String
    var secret_access_key: String
    var region: String
    var service: String
    var session_token: Optional[String]

    def apply(self, mut headers: Headers):
        if case .some(token) = self.session_token:
            if "X-Amz-Security-Token" not in headers:
                headers["X-Amz-Security-Token"] = token.copy()

    def configure(self, mut easy: Easy, headers: Headers, data: RequestData[_]) raises RequestError:
        if "Authorization" in headers:
            return
        if case .file(_) = data:
            if self.service != "s3" and "X-Amz-Content-Sha256" not in headers:
                raise RequestError("AWS SigV4 cannot sign a file body unless X-Amz-Content-Sha256 is set.")
        try:
            _ = easy.aws_sigv4(String(t"aws:amz:{self.region}:{self.service}"))
            _ = easy.username(self.access_key_id.copy())
            _ = easy.password(self.secret_access_key.copy())
        except e:
            raise RequestError(LibcurlError(e^))
```

- Use `username` and `password`, not `USERPWD`, which splits on `:`.
- `region` and `service` must not be empty, contain `:`, or exceed 64 bytes (libcurl's limit). libcurl would
  otherwise guess them from the host.
- Do not make the struct `Writable`, so that printing it cannot reveal the secret.
- Add `AwsSigV4Auth.from_env(service=...)`, reading `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY`, `AWS_SESSION_TOKEN`,
  and `AWS_REGION` or `AWS_DEFAULT_REGION`. Profiles, SSO and instance roles belong in `aws-sdk-mojo`.

### 3. No redirects by default

libcurl drops the credentials on a cross-host redirect, but it still sends custom headers. In the prototype, the other
host received `X-Amz-Security-Token`. So a signed request follows redirects only if the *request* passes
`allow_redirects=True`; the session's setting is not enough:

```mojo
allow_redirects.or_else(self.allow_redirects and A.FOLLOWS_REDIRECTS)
```

This applies in both `_perform` and `_stream`.

### 4. Send a length for file bodies

Floki used to send files chunked, with no `Content-Length`, and S3 rejects that with a 411. `FileUpload` now
records its remaining length when the file is seekable, and `_set_file_body` passes it on:

```mojo
if case .some(length) = data[]._length:
    _ = easy.read_file_size(length).post_field_size_large(length)
```

This is independent of AWS and changes what every file upload sends. Pipes stay
chunked, so they still cannot be uploaded to S3.

## Prototype results

Run against a local MinIO, and a server that recomputes each signature independently. Not run against AWS itself.

| Case | Result |
|---|---|
| JSON POST, query parameters, encoded paths (S3 and other services) | Valid |
| S3 bucket create, PUT, GET, HEAD, list, DELETE on MinIO | 2xx |
| STS `AssumeRole`, then S3 with the returned session token | 200; 403 without the token |
| Wrong secret; unsigned request | 403 |
| Retries after a 503 | Each attempt signed again with a new date |
| Streamed response | Valid |
| Next request on the same session without `auth` | Unsigned, no token |
| File body to a service other than S3 | **Wrong signature** without the check in §2; raises with it |
| S3 file upload on MinIO | **411** without §4; 200 with it |
| Cross-host redirect | **Token leaked** without §3; not followed with it |
| `path_as_is=True` | Fails with libcurl's message |

## Limits

libcurl cannot do these, and this design does not try to:

- Presigned URLs, SigV4a (multi-region), and S3's signed chunked uploads.
- S3 keys with `.` or `..` segments, because `path_as_is` is rejected.
- Returning a signature without sending the request, or signing only some of the headers it is given.

For these reasons `aws-sdk-mojo` should keep `sigv4-mojo`, which already covers presigning and literal paths.
`AwsSigV4Auth` is for calling an AWS API directly from Floki.

**Alternative: use `sigv4-mojo` in Floki.** It would remove most of these limits, but adds a dependency for every Floki
user, and Floki would have to sign exactly the URL and headers libcurl later sends, and sign again for each retry.

## Sources

- [CURLOPT_AWS_SIGV4 documentation](https://curl.se/libcurl/c/CURLOPT_AWS_SIGV4.html)
- [`http_aws_sigv4.c` in curl 8.24.0](https://github.com/curl/curl/blob/curl-8_24_0/lib/http_aws_sigv4.c)

"""Authentication schemes that can be applied to outgoing HTTP requests."""
from floki.data import RequestData
from floki.errors import LibcurlError, RequestError
from floki.headers import Headers
from mojo_curl.easy import Easy
from std import base64
from std.os import getenv


comptime _MAX_SIGV4_LENGTH = 64
"""The longest region or service name libcurl accepts, in bytes."""


trait Auth(Copyable):
    """A strategy for authenticating an HTTP request.

    Implement this trait to define a custom authentication scheme. The `apply`
    method receives the request's headers and may add whatever headers the scheme
    requires (an `Authorization` header, an `X-Api-Key` header, a signed request
    header, etc.). A scheme that libcurl implements can turn it on in `configure`.

    #### Examples:
    ```mojo
    from floki.auth import Auth
    from floki.headers import Headers

    @fieldwise_init
    struct ApiKeyAuth(Auth):
        var key: String

        def apply(self, mut headers: Headers):
            headers["X-Api-Key"] = self.key
    ```
    """

    comptime FOLLOWS_REDIRECTS: Bool = True
    """Whether the session's `allow_redirects` applies to requests that use this scheme.

    If False, redirects are only followed when the request itself passes `allow_redirects=True`. Set it for a
    scheme whose headers must not reach another host: libcurl only withholds `Authorization` and `Cookie`.
    """

    def apply(self, mut headers: Headers):
        """Applies this authentication scheme to the request headers.

        Apply should not override any headers that are already present in `headers`.

        Args:
            headers: The request headers to mutate in place.
        """
        ...

    def configure(self, mut easy: Easy, headers: Headers, data: RequestData[_]) raises RequestError:
        """Sets the libcurl options this scheme needs. By default, none.

        This runs once per request, after everything else about it has been set up. The options are cleared once
        the request is done.

        Args:
            easy: The libcurl easy handle that will send the request.
            headers: All the headers the request will be sent with, including the session's.
            data: The request body.

        Raises:
            RequestError: If the request cannot be authenticated.
        """
        pass


@fieldwise_init
struct NoAuth(Auth):
    """An `Auth` scheme that applies no authentication.

    Used as the default when no `auth` argument is supplied to a request.
    """

    def apply(self, mut headers: Headers):
        """Applies no authentication, leaving the headers unchanged.

        Args:
            headers: The request headers (left unchanged).
        """
        pass


@fieldwise_init
struct BasicAuth(Auth):
    """HTTP Basic authentication credentials (RFC 7617)."""

    var username: String
    """The username to authenticate with."""
    var password: String
    """The password to authenticate with."""

    def header_value(self) -> String:
        """Builds the `Authorization` header value for these credentials.

        Returns:
            The `Basic <base64>` credential string, per RFC 7617.
        """
        return String(t"Basic {base64.b64encode(String(t'{self.username}:{self.password}'))}")

    def apply(self, mut headers: Headers):
        """Adds a Basic `Authorization` header to the request.

        Args:
            headers: The request headers to mutate in place.
        """
        if "Authorization" not in headers:
            headers["Authorization"] = self.header_value()


@fieldwise_init
struct BearerAuth(Auth):
    """HTTP Bearer token authentication credentials (RFC 6750)."""

    var token: String
    """The bearer token to authenticate with."""

    def header_value(self) -> String:
        """Builds the `Authorization` header value for this token.

        Returns:
            The `Bearer <token>` credential string, per RFC 6750.
        """
        return String(t"Bearer {self.token}")

    def apply(self, mut headers: Headers):
        """Adds a Bearer `Authorization` header to the request.

        Args:
            headers: The request headers to mutate in place.
        """
        if "Authorization" not in headers:
            headers["Authorization"] = self.header_value()


struct AwsSigV4Auth(Auth):
    """AWS Signature Version 4 request signing, done by libcurl.

    Every header on the request is signed, and so is its body. A retry is signed again. Things to know:

    - A session token would be sent on to any host the request is redirected to, so redirects are only followed
      when the request passes `allow_redirects=True`.
    - The contents of a file sent to S3 are not signed (S3 calls this `UNSIGNED-PAYLOAD`), and S3 needs their size,
      so it does not accept a pipe. Other services need the hex SHA-256 of a file in an `X-Amz-Content-Sha256`
      header.
    - A request with an `Authorization` header, its own or the session's, is not signed.
    - It cannot be used with `Session(path_as_is=True)`, which libcurl rejects.

    #### Examples:
    ```mojo
    import floki
    from floki.auth import AwsSigV4Auth

    def main() raises:
        var r = floki.post(
            "https://dynamodb.us-east-1.amazonaws.com/",
            headers={
                "X-Amz-Target": "DynamoDB_20120810.ListTables",
                "Content-Type": "application/x-amz-json-1.0",
            },
            data={"Limit": 10},
            auth=AwsSigV4Auth.from_env(region="us-east-1", service="dynamodb"),
        )
    ```
    """

    comptime FOLLOWS_REDIRECTS: Bool = False
    """Redirects are not followed by default, as they would send the session token to another host."""

    var access_key_id: String
    """The access key ID to sign with."""
    var secret_access_key: String
    """The secret access key to sign with. It is never sent."""
    var region: String
    """The region to sign for, such as `us-east-1`."""
    var service: String
    """The service's signing name in lowercase, such as `s3` or `execute-api`."""
    var session_token: Optional[String]
    """The session token that comes with temporary credentials."""

    def __init__(
        out self,
        var access_key_id: String,
        var secret_access_key: String,
        *,
        var region: String,
        var service: String,
        var session_token: Optional[String] = None,
    ):
        """Constructs a signing scheme from credentials.

        Args:
            access_key_id: The access key ID to sign with.
            secret_access_key: The secret access key to sign with.
            region: The region to sign for, such as `us-east-1`.
            service: The service's signing name in lowercase, such as `s3` or `execute-api`.
            session_token: The session token that comes with temporary credentials.
        """
        self.access_key_id = access_key_id^
        self.secret_access_key = secret_access_key^
        self.region = region^
        self.service = service^
        self.session_token = session_token^

    @staticmethod
    def from_env(*, var service: String, var region: Optional[String] = None) raises -> Self:
        """Constructs a signing scheme from the standard AWS environment variables.

        It reads `AWS_ACCESS_KEY_ID`, `AWS_SECRET_ACCESS_KEY` and, if set, `AWS_SESSION_TOKEN`. Profiles and other
        sources of credentials are not consulted.

        Args:
            service: The service's signing name in lowercase, such as `s3` or `execute-api`.
            region: The region to sign for. By default, `AWS_REGION` or else `AWS_DEFAULT_REGION`.

        Returns:
            The signing scheme.

        Raises:
            Error: If the credentials or the region are not set.
        """
        var access_key_id = getenv("AWS_ACCESS_KEY_ID")
        var secret_access_key = getenv("AWS_SECRET_ACCESS_KEY")
        if not access_key_id or not secret_access_key:
            raise Error("AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY must be set.")

        var signing_region = region.or_else(getenv("AWS_REGION", getenv("AWS_DEFAULT_REGION")))
        if not signing_region:
            raise Error("No AWS region: pass `region`, or set AWS_REGION or AWS_DEFAULT_REGION.")

        var session_token: Optional[String] = None
        var token = getenv("AWS_SESSION_TOKEN")
        if token:
            session_token = token^
        return Self(
            access_key_id^,
            secret_access_key^,
            region=signing_region^,
            service=service^,
            session_token=session_token^,
        )

    def apply(self, mut headers: Headers):
        """Adds the session token, if there is one. libcurl adds the other headers when it signs.

        Args:
            headers: The request headers to mutate in place.
        """
        # A request with its own `Authorization` is not signed, so it has no use for the token.
        if "Authorization" in headers:
            return
        if case .some(token) = self.session_token:
            if "X-Amz-Security-Token" not in headers:
                headers["X-Amz-Security-Token"] = token.copy()

    def configure(self, mut easy: Easy, headers: Headers, data: RequestData[_]) raises RequestError:
        """Has libcurl sign the request when it sends it.

        Args:
            easy: The libcurl easy handle that will send the request.
            headers: All the headers the request will be sent with, including the session's.
            data: The request body.

        Raises:
            RequestError: If the region or service is not valid, or the body is a file whose hash is needed but not
                given.
        """
        if "Authorization" in headers:
            return

        _check_sigv4_name("region", self.region)
        _check_sigv4_name("service", self.service)
        if case .file(_) = data:
            # libcurl would sign the file as if it were empty.
            if self.service != "s3" and "X-Amz-Content-Sha256" not in headers:
                raise RequestError(
                    "To sign a file for an AWS service other than S3, set the X-Amz-Content-Sha256 header to the hex"
                    " SHA-256 of its contents."
                )

        try:
            _ = easy.aws_sigv4(String(t"aws:amz:{self.region}:{self.service}"))
            _ = easy.username(self.access_key_id.copy())
            _ = easy.password(self.secret_access_key.copy())
        except e:
            raise RequestError(LibcurlError(e^))


def _check_sigv4_name(what: StaticString, name: String) raises RequestError:
    """Checks a region or service, as libcurl would guess at one it cannot parse from the host name.

    Args:
        what: What is being checked, `region` or `service`.
        name: Its value.

    Raises:
        RequestError: If libcurl could not parse it.
    """
    if not name or name.byte_length() > _MAX_SIGV4_LENGTH or ":" in name:
        raise RequestError(String(t"Not a valid AWS {what}: '{name}'"))

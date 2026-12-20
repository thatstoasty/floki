"""HTTP Client."""
import emberjson
from floki.auth import Auth, NoAuth
from floki.body import Body
from floki.callbacks import FileUpload, write_callback
from floki.cookie.cookie_jar import CookieJar
from floki.data import RequestData
from floki.errors import RequestError
from floki.forms import FormData
from floki.handlers import (
    _follow_method_redirects,
    _handle_delete,
    _handle_head,
    _handle_options,
    _handle_patch,
    _handle_post,
    _handle_put,
    _handle_query,
)
from floki.headers import Headers
from floki.http import Protocol, RequestMethod, Status
from floki.proxy import Proxy
from floki.response import Response
from floki.retry import Retry
from floki.timeout import Timeout
from floki.tls import TLS
from mojo_curl.curl.functions import curl_easy_nextheader
from mojo_curl.curl.types import MutExternalPointer, curl_header
from mojo_curl.easy import Easy
from mojo_curl.header import HeaderOrigin
from mojo_curl.list import CurlList
from mojo_curl.result import Result
from std.pathlib import Path
from std.time import sleep


def _build_url_with_query(url: String, query_parameters: Dict[String, String], mut easy: Easy) raises -> String:
    """Builds a URL with query parameters appended.

    Args:
        url: The base URL to which query parameters will be appended.
        query_parameters: A dictionary of query parameters to append to the URL.
        easy: An instance of `Easy` used for URL encoding.

    Returns:
        The full URL with query parameters appended.

    Raises:
        Error: If there is a failure in URL encoding or setting the URL.
    """
    # The query goes before any fragment, which is never sent to the server.
    var end = url.find("#").or_else(url.byte_length())
    var base = url[byte=0:end]
    # Preserve any query string already present on the URL: the first appended
    # parameter needs `&` rather than `?` in that case, or nothing if it already ends in one.
    var separator = "?"
    if base.endswith("?") or base.endswith("&"):
        separator = ""
    elif "?" in base:
        separator = "&"
    var full_url = String(t"{base}{separator}")
    for i, pair in enumerate(query_parameters.items()):
        full_url.write(t"{easy.escape(pair.key)}={easy.escape(pair.value)}")
        if i != len(query_parameters) - 1:
            full_url.write("&")

    full_url.write(url[byte=end:])
    return full_url^


def _check_header(name: String, value: String) raises:
    """Rejects a header that would not be sent as the single header it is meant to be.

    libcurl sends headers as given, so a line break in one would let its value add headers
    of its own, or even a second request.

    Args:
        name: The header name.
        value: The header value.

    Raises:
        Error: If the name or value contains a line break or NUL byte, or the name a colon.
    """
    for b in name.as_bytes():
        if b == 0 or b == 10 or b == 13 or b == 58:  # NUL, LF, CR, `:`
            raise Error("Header names cannot contain a line break, NUL byte or colon.")
    for b in value.as_bytes():
        if b == 0 or b == 10 or b == 13:
            # The value may be a credential, so it is left out of the message.
            raise Error(t"The value of header '{name}' contains a line break or NUL byte.")


def _response_headers(mut easy: Easy) -> Headers:
    """Reads the headers of the final response, joining repeated ones with a comma.

    RFC 9110, section 5.3 makes the two forms equivalent, except for `Set-Cookie`, whose values
    can contain commas. Only its last value is kept here; `Response.cookies` has them all.

    Args:
        easy: The handle that performed the transfer.

    Returns:
        The response headers.
    """
    var headers = Headers()
    var previous: Optional[MutExternalPointer[curl_header]] = None
    while True:
        # Request -1 is the last one, so a redirected transfer gives the final response's headers.
        previous = curl_easy_nextheader(easy.inner.unsafe_ptr(), HeaderOrigin.HEADER.value, -1, previous)
        guard case .some(header) = previous else:
            break
        var name = String(unsafe_from_utf8_ptr=header[].name)
        var value = String(unsafe_from_utf8_ptr=header[].value)
        if name in headers and name.lower() != "set-cookie":
            value = String(headers.get(name), ", ", value)
        headers[name] = value^
    return headers^


def _milliseconds(seconds: Float64) -> Int:
    """Converts a timeout to the whole milliseconds libcurl expects.

    Args:
        seconds: The timeout in seconds.

    Returns:
        The timeout in milliseconds. A positive timeout is at least 1, since 0 means no limit.
    """
    var milliseconds = Int(seconds * 1000)
    return 1 if milliseconds == 0 and seconds > 0 else milliseconds


struct Session(Movable):
    """A Session object to manage and persist settings across multiple HTTP requests."""

    var easy: Easy
    """Wraps a libcurl easy handle, which is used to configure and perform HTTP requests."""
    var allow_redirects: Bool
    """Indicates whether the session should automatically follow HTTP redirects."""
    var headers: Headers
    """Default headers to include in every request made with this session."""
    var verbose: Bool
    """Indicates whether libcurl's verbose logging mode is enabled for this session."""
    var timeout: Timeout
    """Timeout configuration applied to every request made with this session."""
    var retry: Optional[Retry]
    """Retry policy applied to every request made with this session."""
    var proxy: Optional[Proxy]
    """Proxy configuration applied to every request made with this session."""
    var tls: Optional[TLS]
    """TLS/SSL verification settings applied to every request made with this session."""
    var path_as_is: Bool
    """Indicates whether URL paths are sent exactly as given, without collapsing `.` and `..` segments."""

    comptime DEFAULT_HEADERS = {
        "User-Agent": "floki/0.5.0",
    }
    """Default headers that are included in every request made with this session, unless overridden by request-specific headers."""

    def __init__(
        out self,
        allow_redirects: Bool = True,
        var headers: Headers = Headers(),
        verbose: Bool = False,
        var timeout: Timeout = Timeout(),
        var retry: Optional[Retry] = None,
        var proxy: Optional[Proxy] = None,
        var tls: Optional[TLS] = None,
        path_as_is: Bool = False,
    ) raises:
        """Initialize a new Session.

        Args:
            allow_redirects: Whether to follow HTTP redirects automatically.
            headers: Default headers to include in requests.
            verbose: If True, enables libcurl's verbose logging mode for debugging.
            timeout: Timeout configuration applied to every request made with this session.
            retry: Retry policy applied to every request made with this session.
            proxy: Proxy configuration applied to every request made with this session.
            tls: TLS/SSL verification settings applied to every request made with this session.
            path_as_is: If True, send URL paths exactly as given. By default libcurl collapses `.` and `..`
                segments, which breaks protocols that sign the literal path (such as AWS SigV4 for S3).

        Raises:
            Error: If there is a failure in initializing the libcurl easy handle or setting options.
        """
        self.easy = Easy()
        self.allow_redirects = allow_redirects
        self.headers = Headers(materialize[Self.DEFAULT_HEADERS]())
        self.headers.update(headers)
        self.verbose = verbose
        self.timeout = timeout^
        self.retry = retry^
        self.proxy = proxy^
        self.tls = tls^
        self.path_as_is = path_as_is
        if self.verbose:
            _ = self.easy.verbose()

    def __enter__(var self) -> Self:
        """Context manager entry point.

        Returns the Session by value for use in a `with` statement. The underlying
        libcurl easy handle is released when the Session is destroyed at the end of
        the block; call `close()` to release it sooner.

        Returns:
            The Session instance by value.
        """
        return self^

    def close(deinit self):
        """Cleans up the resources associated with the Session.

        Calling this is optional: the underlying libcurl easy handle is also
        cleaned up when the `Session` is destroyed. Call it to release the
        handle deterministically rather than at end of scope.
        """
        self.easy^.close()

    def send[
        origin: ImmOrigin, //, method: RequestMethod, A: Auth = NoAuth
    ](
        mut self,
        url: String,
        var headers: Headers,
        data: RequestData[origin],
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends an HTTP request and returns the corresponding response.

        The session's `timeout` and `retry` configuration is applied to the request.

        Parameters:
            origin: The origin of the request data.
            method: The HTTP method to use for the request.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: A dictionary of HTTP headers to include in the request.
            data: An optional `RequestData` variant representing the request body.
            query_parameters: An optional dictionary of query parameters to include in the URL. Appended to the request URL regardless of HTTP method.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.
        """
        # The transfer's result is raised as a classified `RequestError` only after leaving the
        # `try` blocks below. Raising it inside them would unify it with the plain `Error`s raised
        # by the setup calls, flattening it to an `Error` and losing its kind (timeout, TLS, etc.).
        var perform_result: Result
        var response: Optional[Response] = None
        # What is being attempted, so a setup failure says which step libcurl rejected.
        var stage: StaticString = "Failed to set URL:"
        try:
            # Set the url
            if query_parameters:
                # Append the query parameters to the URL.
                var full_url = _build_url_with_query(url, query_parameters, self.easy)
                stage = "Failed to set URL with query parameters:"
                _ = self.easy.url(full_url)
            else:
                stage = "Failed to set URL:"
                _ = self.easy.url(url)

            # Set the buffer to load the response into
            var response_body = List[Byte](capacity=8192)
            stage = "Failed to set write data:"
            _ = self.easy.write_data(Pointer(to=response_body).unsafe_bitcast[NoneType]())

            # Set the write callback to load the response data into the above buffer.
            stage = "Failed to set write function:"
            _ = self.easy.write_function(write_callback)

            # A file is read through this, which can rewind it if it has to be sent again.
            # libcurl points at it until the transfer ends.
            var upload: Optional[FileUpload] = None
            if case .file(file) = data:
                upload = FileUpload(file[])

            # Set method specific curl options
            stage = "Failed to set request method and body:"
            comptime if method == RequestMethod.POST:
                match data:
                    case .bytes(bytes):
                        _handle_post(self.easy, bytes)
                    case .file(_):
                        _handle_post(self.easy, ImmPointer(to=upload.value()))
            elif method == RequestMethod.PUT:
                match data:
                    case .bytes(bytes):
                        _handle_put(self.easy, bytes)
                    case .file(_):
                        _handle_put(self.easy, ImmPointer(to=upload.value()))
            elif method == RequestMethod.DELETE:
                _handle_delete(self.easy)
            elif method == RequestMethod.PATCH:
                match data:
                    case .bytes(bytes):
                        _handle_patch(self.easy, bytes)
                    case .file(_):
                        _handle_patch(self.easy, ImmPointer(to=upload.value()))
            elif method == RequestMethod.HEAD:
                _handle_head(self.easy)
            elif method == RequestMethod.OPTIONS:
                _handle_options(self.easy)
            elif method == RequestMethod.QUERY:
                match data:
                    case .bytes(bytes):
                        _handle_query(self.easy, bytes)
                    case .file(_):
                        _handle_query(self.easy, ImmPointer(to=upload.value()))

            # Resolve whether to follow redirects: a per-request override takes
            # precedence over the session default.
            var follow_redirects = allow_redirects.value() if allow_redirects else self.allow_redirects
            stage = "Failed to set follow location:"
            _ = self.easy.follow_location(enable=follow_redirects)
            comptime if (
                method == RequestMethod.PUT
                or method == RequestMethod.PATCH
                or method == RequestMethod.DELETE
                or method == RequestMethod.QUERY
            ):
                if follow_redirects:
                    _follow_method_redirects(self.easy)
            if self.path_as_is:
                stage = "Failed to set path as is:"
                _ = self.easy.path_as_is()

            # Apply the session's timeout configuration. libcurl expects milliseconds.
            if case .some(connect_timeout) = self.timeout.connect:
                stage = "Failed to set connect timeout:"
                _ = self.easy.connect_timeout(_milliseconds(connect_timeout))
            if case .some(total_timeout) = self.timeout.total:
                stage = "Failed to set timeout:"
                _ = self.easy.timeout(_milliseconds(total_timeout))

            # Apply the session's proxy configuration.
            if case .some(proxy) = self.proxy:
                stage = "Failed to set proxy:"
                _ = self.easy.proxy(proxy.url.copy())
                if case .some(username) = proxy.username:
                    stage = "Failed to set proxy username:"
                    _ = self.easy.proxy_username(username.copy())
                if case .some(password) = proxy.password:
                    stage = "Failed to set proxy password:"
                    _ = self.easy.proxy_password(password.copy())
                if proxy.no_proxy:
                    stage = "Failed to set no_proxy:"
                    _ = self.easy.no_proxy(",".join(proxy.no_proxy))

            # Apply the session's TLS verification settings. Disabling verification
            # is dangerous and should only be used for testing or trusted networks.
            if case .some(tls) = self.tls:
                if not tls.verify:
                    stage = "Failed to disable TLS peer verification:"
                    _ = self.easy.ssl_verify_peer(verify=False)
                    stage = "Failed to disable TLS host verification:"
                    _ = self.easy.ssl_verify_host(verify=False)
                if case .some(ca_bundle) = tls.ca_bundle:
                    stage = "Failed to set TLS CA bundle:"
                    _ = self.easy.ca_info(ca_bundle)
                if case .some(ca_path) = tls.ca_path:
                    stage = "Failed to set TLS CA path:"
                    _ = self.easy.ca_path(ca_path)

            # Apply the authentication scheme. A per-request auth takes precedence
            # over the session-level default. Headers already present on the
            # request take precedence over auth-supplied headers.
            if case .some(req_auth) = auth:
                req_auth.apply(headers)

            # Add the session's headers, except those set on the request, which take precedence.
            stage = "Failed to set HTTP headers:"
            for header in self.headers.items():
                if header.key not in headers:
                    headers[header.key] = header.value
            for header in headers.items():
                _check_header(header.key, header.value)
            var header_list = CurlList(headers._inner)
            # The easy handle takes ownership of the list, and frees it when it is reset below.
            _ = self.easy.http_headers(header_list^)

            # Enable the cookie engine
            stage = "Failed to enable cookie engine:"
            _ = self.easy.cookie_file(None)

            # Perform the transfer, retrying per the session's retry policy on
            # transfer errors or retryable status codes.
            stage = "Failed to read response:"
            var attempt = 0
            while True:
                response_body.clear()  # Discard any partial body from a previous attempt.
                perform_result = Result.OK
                try:
                    self.easy.perform()
                except e:
                    perform_result = e.code
                var status_code = Int(self.easy.response_code()) if perform_result == Result.OK else 0

                if case .some(retry) = self.retry:
                    var should_retry = perform_result != Result.OK or retry.should_retry(status_code)
                    # A file was read by the last attempt. If it cannot be rewound, sending the rest
                    # of it would look like success, so that attempt's result stands.
                    if should_retry and attempt < retry.max_retries and (not upload or upload.value().seek(0)):
                        attempt += 1
                        sleep(retry.backoff_time(attempt))
                        continue

                # Retries (if any) are exhausted.
                break
            _ = upload  # libcurl read from this until now.

            if perform_result == Result.OK:
                response = Response(
                    body=response_body^,
                    headers=_response_headers(self.easy),
                    protocol=Protocol(self.easy.get_scheme()),
                    status=Status(Int(self.easy.response_code())),
                    cookies=CookieJar(self.easy.cookies()),
                    url=self.easy.effective_url(),
                )
        except e:
            raise RequestError(Error(stage, " ", e))
        finally:
            self.easy.reset()  # Reset the easy handle to clear any state for the next request.
            if self.verbose:
                try:
                    _ = self.easy.verbose()
                except:
                    pass  # Losing the debug log must not fail the request.

        # A failed transfer is surfaced as a classified `RequestError` so callers can tell a
        # timeout from a connection failure from a TLS problem.
        if perform_result != Result.OK:
            raise RequestError(perform_result)
        return response.take()

    def get[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a GET request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session
        from floki.auth import BasicAuth

        def main() raises:
            var session = Session()
            var r = session.get("https://httpbin.org/get", auth=BasicAuth("user", "pass"))
        ```
        """
        return self.send[RequestMethod.GET](
            url=url,
            headers=headers^,
            data=RequestData(List[Byte]()),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def post[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        var data: emberjson.Object = {},
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a POST request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The data to include in the body of the POST request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.post("https://httpbin.org/post", data={"key": "value"})
        ```
        """
        if "Content-Type" not in headers and "Content-Type" not in self.headers:
            headers["Content-Type"] = "application/json"

        var json: String
        try:
            json = emberjson.to_json(data)
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

        var json_data = json.as_bytes()
        return self.send[RequestMethod.POST](
            url=url,
            headers=headers^,
            data=RequestData(json_data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def post[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: FormData,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a POST request with `application/x-www-form-urlencoded` data to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The form fields to include in the body of the POST request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session
        from floki.forms import FormData

        def main() raises:
            var session = Session()
            var r = session.post("https://httpbin.org/post", data=FormData({"key": "value"}))
        ```
        """
        if "Content-Type" not in headers:
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        var encoded = data.encode()
        return self.send[RequestMethod.POST](
            url=url,
            headers=headers^,
            data=RequestData(encoded.as_bytes()),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def post[
        T: Deinitable, A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: T,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a POST request to the specified URL.

        Parameters:
            T: The type of the data to serialize into the request body.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the POST request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        @fieldwise_init
        struct Point(Deinitable):
            var x: Int
            var y: Int

        def main() raises:
            var session = Session()
            var r = session.post("https://httpbin.org/post", data=Point(0, 1))
        ```
        """
        if "Content-Type" not in headers and "Content-Type" not in self.headers:
            headers["Content-Type"] = "application/json"
        var json: String
        try:
            json = emberjson.to_json(data)
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

        var json_data = json.as_bytes()
        return self.send[RequestMethod.POST](
            url=url,
            headers=headers^,
            data=RequestData(json_data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def post[
        mut: Bool, origin: Origin[mut=mut], A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: Span[Byte, origin],
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a POST request to the specified URL.

        Parameters:
            mut: Whether the data span is mutable.
            origin: The origin of the data span.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the POST request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.post("https://httpbin.org/post", data="hello".as_bytes())
        ```
        """
        return self.send[RequestMethod.POST](
            url=url,
            headers=headers^,
            data=RequestData[ImmOrigin(origin)](data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def post[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: FileHandle,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a POST request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the POST request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            with open("data.json", "r") as file:
                var r = session.post("https://httpbin.org/post", data=file)
        ```
        """
        return self.send[RequestMethod.POST](
            url=url,
            headers=headers^,
            data=RequestData(Pointer(to=data)),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def query[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        var data: emberjson.Object = {},
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a QUERY request to the specified URL.

        QUERY (RFC 10008) is safe and idempotent like GET, but carries its query in the request
        body. Redirects keep the method and body, except a 303, which is followed with a GET.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The data to include in the body of the QUERY request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.query("https://httpbingo.org/anything", data={"key": "value"})
        ```
        """
        if "Content-Type" not in headers and "Content-Type" not in self.headers:
            headers["Content-Type"] = "application/json"

        var json: String
        try:
            json = emberjson.to_json(data)
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

        var json_data = json.as_bytes()
        return self.send[RequestMethod.QUERY](
            url=url,
            headers=headers^,
            data=RequestData(json_data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def query[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: FormData,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a QUERY request with `application/x-www-form-urlencoded` data to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The form fields to include in the body of the QUERY request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session
        from floki.forms import FormData

        def main() raises:
            var session = Session()
            var r = session.query("https://httpbingo.org/anything", data=FormData({"key": "value"}))
        ```
        """
        if "Content-Type" not in headers:
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        var encoded = data.encode()
        return self.send[RequestMethod.QUERY](
            url=url,
            headers=headers^,
            data=RequestData(encoded.as_bytes()),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def query[
        T: Deinitable, A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: T,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a QUERY request to the specified URL.

        Parameters:
            T: The type of the data to serialize into the request body.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the QUERY request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        @fieldwise_init
        struct Point(Deinitable):
            var x: Int
            var y: Int

        def main() raises:
            var session = Session()
            var r = session.query("https://httpbingo.org/anything", data=Point(0, 1))
        ```
        """
        if "Content-Type" not in headers and "Content-Type" not in self.headers:
            headers["Content-Type"] = "application/json"
        var json: String
        try:
            json = emberjson.to_json(data)
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

        var json_data = json.as_bytes()
        return self.send[RequestMethod.QUERY](
            url=url,
            headers=headers^,
            data=RequestData(json_data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def query[
        mut: Bool, origin: Origin[mut=mut], A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: Span[Byte, origin],
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a QUERY request to the specified URL.

        Set the `Content-Type` header to the format of `data`: servers use it to interpret the
        query, and libcurl labels the body `application/x-www-form-urlencoded` without it.

        Parameters:
            mut: Whether the data span is mutable.
            origin: The origin of the data span.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the QUERY request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.query("https://httpbingo.org/anything", data="SELECT 1".as_bytes(), headers={"Content-Type": "application/sql"})
        ```
        """
        return self.send[RequestMethod.QUERY](
            url=url,
            headers=headers^,
            data=RequestData[ImmOrigin(origin)](data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def query[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: FileHandle,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a QUERY request to the specified URL.

        Set the `Content-Type` header to the format of `data`: servers use it to interpret the
        query, and libcurl labels the body `application/x-www-form-urlencoded` without it.

        A file that cannot be rewound, such as a pipe, cannot be sent twice, so a redirect that
        repeats the request (301, 302, 307 or 308) raises a `RequestError`.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the QUERY request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            with open("data.json", "r") as file:
                var r = session.query("https://httpbingo.org/anything", data=file, headers={"Content-Type": "application/json"})
        ```
        """
        return self.send[RequestMethod.QUERY](
            url=url,
            headers=headers^,
            data=RequestData(Pointer(to=data)),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def put[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        var data: emberjson.Object = {},
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PUT request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The data to include in the body of the PUT request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.put("https://httpbin.org/put", data={"key": "value"})
        ```
        """
        if "Content-Type" not in headers and "Content-Type" not in self.headers:
            headers["Content-Type"] = "application/json"
        var json: String
        try:
            json = emberjson.to_json(data)
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

        var json_data = json.as_bytes()
        return self.send[RequestMethod.PUT](
            url=url,
            headers=headers^,
            data=RequestData(json_data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def put[
        T: Deinitable, A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: T,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PUT request to the specified URL.

        Parameters:
            T: The type of the data to serialize into the request body.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the PUT request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        @fieldwise_init
        struct Point:
            var x: Int
            var y: Int

        def main() raises:
            var session = Session()
            var r = session.put("https://httpbin.org/put", data=Point(0, 1))
        ```
        """
        if "Content-Type" not in headers and "Content-Type" not in self.headers:
            headers["Content-Type"] = "application/json"

        var json_data: String
        try:
            json_data = emberjson.to_json(data)
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

        var json_bytes = json_data.as_bytes()
        return self.send[RequestMethod.PUT](
            url=url,
            headers=headers^,
            data=RequestData(json_bytes),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def put[
        mut: Bool, origin: Origin[mut=mut], A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: Span[Byte, origin],
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PUT request to the specified URL.

        Parameters:
            mut: Whether the data span is mutable.
            origin: The origin of the data span.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the PUT request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.put("https://httpbin.org/put", data="hello".as_bytes())
        ```
        """
        return self.send[RequestMethod.PUT](
            url=url,
            headers=headers^,
            data=RequestData[ImmOrigin(origin)](data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def put[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: FileHandle,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PUT request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the PUT request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            with open("data.json", "r") as file:
                var r = session.put("https://httpbin.org/put", data=file)
        ```
        """
        return self.send[RequestMethod.PUT](
            url=url,
            headers=headers^,
            data=Pointer(to=data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def delete[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a DELETE request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.delete("https://httpbin.org/delete")
        ```
        """
        return self.send[RequestMethod.DELETE](
            url=url,
            headers=headers^,
            data=RequestData(List[Byte]()),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def patch[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        var data: emberjson.Object = {},
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PATCH request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The data to include in the body of the PATCH request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.patch("https://httpbin.org/patch", data={"key": "value"})
        ```
        """
        if "Content-Type" not in headers and "Content-Type" not in self.headers:
            headers["Content-Type"] = "application/json"
        var json: String
        try:
            json = emberjson.to_json(data)
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

        var json_data = json.as_bytes()
        return self.send[RequestMethod.PATCH](
            url=url,
            headers=headers^,
            data=RequestData(json_data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def patch[
        T: Deinitable, A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: T,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PATCH request to the specified URL.

        Parameters:
            T: The type of the data to serialize into the request body.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the PATCH request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        @fieldwise_init
        struct Point:
            var x: Int
            var y: Int

        def main() raises:
            var session = Session()
            var r = session.patch("https://httpbin.org/patch", data=Point(0, 1))
        ```
        """
        if "Content-Type" not in headers and "Content-Type" not in self.headers:
            headers["Content-Type"] = "application/json"
        var json: String
        try:
            json = emberjson.to_json(data)
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

        var json_data = json.as_bytes()
        return self.send[RequestMethod.PATCH](
            url=url,
            headers=headers^,
            data=RequestData(json_data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def patch[
        mut: Bool, origin: Origin[mut=mut], A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: Span[Byte, origin],
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PATCH request to the specified URL.

        Parameters:
            mut: Whether the data span is mutable.
            origin: The origin of the data span.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the PATCH request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.patch("https://httpbin.org/patch", data="hello".as_bytes())
        ```
        """
        return self.send[RequestMethod.PATCH](
            url=url,
            headers=headers^,
            data=RequestData[ImmOrigin(origin)](data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def patch[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: FileHandle,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PATCH request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The data to include in the body of the PATCH request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            with open("data.json", "r") as file:
                var r = session.patch("https://httpbin.org/patch", data=file)
        ```
        """
        return self.send[RequestMethod.PATCH](
            url=url,
            headers=headers^,
            data=Pointer(to=data),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def head[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a HEAD request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.head("https://httpbin.org/get")
        ```
        """
        return self.send[RequestMethod.HEAD](
            url=url,
            headers=headers^,
            data=RequestData(List[Byte]()),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def options[
        A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends an OPTIONS request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.options("https://httpbin.org/get")
        ```
        """
        return self.send[RequestMethod.OPTIONS](
            url=url,
            headers=headers^,
            data=RequestData(List[Byte]()),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

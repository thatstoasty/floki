"""HTTP Client."""
import emberjson
from floki.auth import Auth, NoAuth
from floki.body import Body
from floki.callbacks import IdleTimer, idle_callback, write_callback
from floki.cookie.cookie_jar import CookieJar
from floki.data import Payload, RequestBody, RequestData
from floki.errors import RequestError
from floki.handlers import (
    _follow_method_redirects,
    _handle_delete,
    _handle_get,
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
from floki.response import Response, _response_headers
from floki.retry import Retry
from floki.streaming import StreamingResponse, _ResponseHandler, _Transfer
from floki.timeout import Timeout
from floki.tls import TLS
from mojo_curl.easy import Easy
from mojo_curl.list import CurlList
from mojo_curl.result import Result
from mojo_curl.share import Share, ShareData
from std.pathlib import Path
from std.builtin.rebind import downcast
from std.time import perf_counter_ns, sleep
from std.sys.defines import get_defined_int


comptime _NUL: Byte = 0
comptime _LF: Byte = 10
comptime _CR: Byte = 13
comptime _COLON: Byte = 58

# TODO: Add mention of configuring response buffer size in README
comptime RESPONSE_BUFFER_SIZE = get_defined_int["FLOKI_RESPONSE_BUFFER_SIZE", 8192]()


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
        if b == _NUL or b == _LF or b == _CR or b == _COLON:  # NUL, LF, CR, `:`
            raise Error("Header names cannot contain a line break, NUL byte or colon.")

    for b in value.as_bytes():
        if b == _NUL or b == _LF or b == _CR:
            # The value may be a credential, so it is left out of the message.
            raise Error(t"The value of header '{name}' contains a line break or NUL byte.")


def _milliseconds(seconds: Float64) -> Int:
    """Converts a timeout to the whole milliseconds libcurl expects.

    Args:
        seconds: The timeout in seconds.

    Returns:
        The timeout in milliseconds. A positive timeout is at least 1, since 0 means no limit.
    """
    var milliseconds = Int(seconds * 1000)
    return 1 if milliseconds == 0 and seconds > 0 else milliseconds


def _set_content_type[P: Payload](mut headers: Headers, session_headers: Headers, data: P):
    """Sets the `Content-Type` of a payload, unless the request or the session has one.

    Parameters:
        P: The type of the payload.

    Args:
        headers: The request's headers.
        session_headers: The session's headers.
        data: The payload.
    """
    if case .some(media_type) = data.content_type():
        if "Content-Type" not in headers and "Content-Type" not in session_headers:
            headers["Content-Type"] = String(media_type)


def _json(data: emberjson.Object, mut headers: Headers, session_headers: Headers) raises RequestError -> String:
    """Serializes a JSON object for a request's body.

    Sets the request's `Content-Type` to `application/json`, unless the request or the session has one.

    Args:
        data: The object to send.
        headers: The request's headers.
        session_headers: The session's headers.

    Returns:
        The serialized object.

    Raises:
        RequestError: If the object cannot be serialized.
    """
    if "Content-Type" not in headers and "Content-Type" not in session_headers:
        headers["Content-Type"] = "application/json"
    try:
        return emberjson.to_json(data)
    except e:
        raise RequestError(String(t"Failed to serialize data to JSON: {e}"))


def _borrowed_body[
    P: Payload, origin: ImmOrigin, //
](ref[origin] data: P, mut storage: RequestBody) raises RequestError -> RequestData[
    ImmOrigin(origin_of(origin, storage))
]:
    """Returns a payload's body, borrowed from it or kept in `storage`.

    Parameters:
        P: The type of the payload.
        origin: The origin of the payload.

    Args:
        data: The payload.
        storage: Where to keep a body that has to be produced.

    Returns:
        The body.

    Raises:
        RequestError: If the body cannot be produced.
    """
    try:
        return data.borrowed_body(storage)
    except e:
        raise RequestError(e^)


def _set_body[method: RequestMethod](mut easy: Easy, data: RequestData[_]) raises:
    """Sets the request's method and body.

    Parameters:
        method: The HTTP method to use for the request.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body. It must outlive the transfer, and stay in place until then.

    Raises:
        Error: If libcurl rejects an option, or the request is a HEAD with a body.
    """
    match method:
        case .get:
            match data:
                case .bytes(bytes):
                    _handle_get(easy, bytes)
                case .file(upload):
                    _handle_get(easy, upload)
        case .post:
            match data:
                case .bytes(bytes):
                    _handle_post(easy, bytes)
                case .file(upload):
                    _handle_post(easy, upload)
        case .put:
            match data:
                case .bytes(bytes):
                    _handle_put(easy, bytes)
                case .file(upload):
                    _handle_put(easy, upload)
        case .delete:
            match data:
                case .bytes(bytes):
                    _handle_delete(easy, bytes)
                case .file(upload):
                    _handle_delete(easy, upload)
        case .patch:
            match data:
                case .bytes(bytes):
                    _handle_patch(easy, bytes)
                case .file(upload):
                    _handle_patch(easy, upload)
        case .head:
            # A HEAD response has no body, and libcurl cannot send one with the request either.
            match data:
                case .bytes(bytes):
                    if len(bytes) > 0:
                        raise Error("A HEAD request cannot have a body.")
                case .file(_):
                    raise Error("A HEAD request cannot have a body.")
            _handle_head(easy)
        case .options:
            match data:
                case .bytes(bytes):
                    _handle_options(easy, bytes)
                case .file(upload):
                    _handle_options(easy, upload)
        case .query:
            match data:
                case .bytes(bytes):
                    _handle_query(easy, bytes)
                case .file(upload):
                    _handle_query(easy, upload)


def _configure[
    method: RequestMethod, A: Auth
](
    mut easy: Easy,
    url: String,
    var headers: Headers,
    data: RequestData[_],
    query_parameters: Dict[String, String],
    auth: Optional[A],
    follow_redirects: Bool,
    session_headers: Headers,
    connect_timeout: Optional[Float64],
    proxy: Optional[Proxy],
    tls: Optional[TLS],
    path_as_is: Bool,
) raises:
    """Sets everything about a request that does not depend on how its response is read.

    Parameters:
        method: The HTTP method to use for the request.
        A: The concrete `Auth` scheme type.

    Args:
        easy: The libcurl easy handle to configure.
        url: The URL to which the request is sent.
        headers: The request's own headers.
        data: The request body. It must outlive the transfer, and stay in place until then.
        query_parameters: Query parameters to append to the URL.
        auth: An optional authentication scheme to apply to the request.
        follow_redirects: Whether to follow redirects.
        session_headers: The session's headers, which the request's own take precedence over.
        connect_timeout: The longest the connection phase may take, in seconds.
        proxy: The proxy to use, if any.
        tls: TLS verification settings, if any.
        path_as_is: Whether to send the URL path exactly as given.

    Raises:
        Error: If an option is rejected, saying which step failed.
    """
    # What is being attempted, so a setup failure says which step libcurl rejected.
    var stage: StaticString = "Failed to set URL:"
    try:
        # Set the url
        if query_parameters:
            # Append the query parameters to the URL.
            var full_url = _build_url_with_query(url, query_parameters, easy)
            stage = "Failed to set URL with query parameters:"
            _ = easy.url(full_url)
        else:
            stage = "Failed to set URL:"
            _ = easy.url(url)

        stage = "Failed to set request method and body:"
        _set_body[method](easy, data)

        stage = "Failed to set follow location:"
        _ = easy.follow_location(enable=follow_redirects)
        comptime match method:
            case .put | .patch | .delete | .query:
                if follow_redirects:
                    _follow_method_redirects(easy)
            case _:
                pass

        if path_as_is:
            stage = "Failed to set path as is:"
            _ = easy.path_as_is()

        # Apply the session's timeout configuration. libcurl expects milliseconds.
        if case .some(seconds) = connect_timeout:
            stage = "Failed to set connect timeout:"
            _ = easy.connect_timeout(_milliseconds(seconds))

        # Apply the session's proxy configuration.
        if case .some(settings) = proxy:
            stage = "Failed to set proxy:"
            _ = easy.proxy(settings.url.copy())
            if case .some(username) = settings.username:
                stage = "Failed to set proxy username:"
                _ = easy.proxy_username(username.copy())
            if case .some(password) = settings.password:
                stage = "Failed to set proxy password:"
                _ = easy.proxy_password(password.copy())
            if settings.no_proxy:
                stage = "Failed to set no_proxy:"
                _ = easy.no_proxy(",".join(settings.no_proxy))

        # Apply the session's TLS verification settings. Disabling verification
        # is dangerous and should only be used for testing or trusted networks.
        if case .some(settings) = tls:
            if not settings.verify:
                stage = "Failed to disable TLS peer verification:"
                _ = easy.ssl_verify_peer(verify=False)
                stage = "Failed to disable TLS host verification:"
                _ = easy.ssl_verify_host(verify=False)
            if case .some(ca_bundle) = settings.ca_bundle:
                stage = "Failed to set TLS CA bundle:"
                _ = easy.ca_info(ca_bundle)
            if case .some(ca_path) = settings.ca_path:
                stage = "Failed to set TLS CA path:"
                _ = easy.ca_path(ca_path)

        # Apply the authentication scheme. A per-request auth takes precedence
        # over the session-level default. Headers already present on the
        # request take precedence over auth-supplied headers.
        if case .some(req_auth) = auth:
            req_auth.apply(headers)

        # Add the session's headers, except those set on the request, which take precedence.
        stage = "Failed to set HTTP headers:"
        for header in session_headers.items():
            if header.key not in headers:
                headers[header.key] = header.value

        for header in headers.items():
            _check_header(header.key, header.value)

        var header_list = CurlList(headers._inner)
        # The easy handle takes ownership of the list, and frees it when it is reset below.
        _ = easy.http_headers(header_list^)

        # Enable the cookie engine
        stage = "Failed to enable cookie engine:"
        _ = easy.cookie_file(None)
    except e:
        raise Error(stage, " ", e)


struct Session:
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
    var _share: Share
    """Lets streams use the cookies and open connections of `easy`, and the other way round."""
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
        self._share = Share()
        for data in [ShareData.cookie, ShareData.dns, ShareData.ssl_session, ShareData.connect]:
            _ = self._share.share(data)
        _ = self.easy.share(self._share)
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

    def _send[
        A: Auth, //, method: RequestMethod
    ](
        mut self,
        url: String,
        var headers: Headers,
        data: RequestData[_],
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends an HTTP request whose body is already a `RequestData`, and returns the response.

        The session's `timeout` and `retry` configuration is applied to the request.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            method: The HTTP method to use for the request.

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
        var stage: StaticString = ""
        try:
            _configure[method](
                self.easy,
                url,
                headers^,
                data,
                query_parameters,
                auth,
                allow_redirects.or_else(self.allow_redirects),
                self.headers,
                self.timeout.connect,
                self.proxy,
                self.tls,
                self.path_as_is,
            )

            # Set the write callback to load the response data into this buffer.
            var response_body = List[Byte](capacity=RESPONSE_BUFFER_SIZE)
            _ = self.easy.write_data(Pointer(to=response_body).unsafe_bitcast[NoneType]()).write_function(
                write_callback
            )

            if case .some(total_timeout) = self.timeout.total:
                _ = self.easy.timeout(_milliseconds(total_timeout))
            # libcurl has no idle timeout, only a limit on the average speed, so the progress is watched instead.
            var idle_timer = IdleTimer(self.easy.inner.easy, self.timeout.idle.or_else(0))
            if self.timeout.idle:
                var timer = Pointer(to=idle_timer).unsafe_bitcast[NoneType]()
                _ = self.easy.progress().progress_function(idle_callback).progress_data(timer)

            # Perform the transfer, retrying per the session's retry policy on
            # transfer errors or retryable status codes.
            stage = "Failed to read response: "
            var attempt = 0
            while True:
                response_body.clear()  # Discard any partial body from a previous attempt.
                idle_timer.restart()
                perform_result = Result.OK
                try:
                    self.easy.perform()
                except e:
                    # Stopping for being idle looks like any other callback's abort to libcurl.
                    perform_result = Result.OPERATION_TIMEDOUT if idle_timer.expired else e.code
                var status_code = Int(self.easy.response_code()) if perform_result == Result.OK else 0

                if case .some(retry) = self.retry:
                    var should_retry = perform_result != Result.OK or retry.should_retry(status_code)
                    # A file was read by the last attempt. If it cannot be rewound, sending the rest
                    # of it would look like success, so that attempt's result stands.
                    if should_retry and attempt < retry.max_retries and data.rewind():
                        attempt += 1
                        sleep(retry.backoff_time(attempt))
                        continue

                # Retries (if any) are exhausted.
                break
            _ = idle_timer  # libcurl read from this until now.

            if perform_result == Result.OK:
                response = Response(
                    body=response_body^,
                    headers=_response_headers(self.easy.inner.easy),
                    protocol=Protocol(self.easy.get_scheme()),
                    status=Status(Int(self.easy.response_code())),
                    cookies=CookieJar(self.easy.cookies()),
                    url=self.easy.effective_url(),
                )
        except e:
            raise RequestError(Error(stage, e))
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

    def send[
        D: Deinitable, A: Auth = NoAuth, //, method: RequestMethod
    ](
        mut self,
        url: String,
        var headers: Headers,
        data: D,
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends an HTTP request and returns the corresponding response.

        This is what the methods named after HTTP methods call. `data` is sent as by `post`, but must be a `Payload`,
        such as a `Span[Byte]`, a `String`, a `FormData`, a `FileHandle` or a `RequestData`. Its bytes are borrowed
        where they can be, so it must not change until this returns.

        The session's `timeout` and `retry` configuration is applied to the request.

        Parameters:
            D: The type of `data`, which must conform to `Payload`.
            A: The concrete `Auth` scheme type, inferred from `auth`.
            method: The HTTP method to use for the request.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The body of the request.
            query_parameters: Query parameters to include in the request URL, regardless of HTTP method.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If the body cannot be produced, or there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.send[.put]("https://httpbingo.org/anything", {}, "hello".as_bytes())
        ```
        """
        # `D` is checked here, not declared as a `Payload`: a parameter declared that way does not accept a type that
        # conforms through an extension, such as `Span`.
        comptime assert conforms_to(D, Payload), "data must conform to Payload"
        ref payload = rebind[downcast[D, Payload]](data)
        _set_content_type(headers, self.headers, payload)
        var storage = RequestBody(List[Byte]())
        var body = _borrowed_body(payload, storage)
        return self._send[method](url, headers^, body, query_parameters, auth, allow_redirects)

    def _stream_payload[
        D: Deinitable, A: Auth, //, method: RequestMethod
    ](
        mut self,
        url: String,
        var headers: Headers,
        data: D,
        query_parameters: Dict[String, String],
        auth: Optional[A],
        allow_redirects: Optional[Bool],
    ) raises RequestError -> StreamingResponse:
        """Streams a request whose body is a `Payload`, which the request owns.

        Parameters:
            D: The type of `data`, which must conform to `Payload`.
            A: The concrete `Auth` scheme type.
            method: The HTTP method to use for the request.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The body of the request.
            query_parameters: Query parameters to include in the request.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects.

        Returns:
            The response, once its headers have arrived.

        Raises:
            RequestError: If the body cannot be produced, or the request fails before the response's headers arrive.
        """
        # See `send` for why `D` is checked here.
        comptime assert conforms_to(D, Payload), "data must conform to Payload"
        ref payload = rebind[downcast[D, Payload]](data)
        _set_content_type(headers, self.headers, payload)
        var body: RequestBody
        try:
            body = payload.owned_body()
        except e:
            raise RequestError(e^)
        return self._stream[method](url, headers^, body^, query_parameters, auth, allow_redirects)

    def stream[
        A: Auth = NoAuth, //, method: RequestMethod = .get
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse:
        """Sends a request, and returns as soon as the response's headers arrive.

        The body is then read from the returned `StreamingResponse` while it arrives. Use this for server-sent
        events and other responses that go on for long, and for bodies too large to hold in memory.

        The session can be used while the response is being read, including for other streams. They share its
        cookies and open connections. The response may also outlive the session.

        `Timeout.total` only limits the time until the headers arrive, and `Timeout.idle` each wait for more data.
        The session's `retry` policy applies until this returns: a failure while the body is read is raised by the
        method that reads it, since part of the body may have been used already.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            method: The HTTP method to use for the request.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response. Its status and headers have been received, and its body is read from it.

        Raises:
            RequestError: If the request fails before the response's headers have been received.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var response = session.stream("https://httpbingo.org/sse")
            response.raise_for_status()
            while case .some(event) = response.next_event():
                print(event.data)
        ```
        """
        return self._stream[method](url, headers^, List[Byte](), query_parameters, auth, allow_redirects)

    def stream[
        A: Auth = NoAuth, //, method: RequestMethod = .post
    ](
        mut self,
        var url: String,
        var data: emberjson.Object,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse:
        """Sends a request with a JSON object, and returns as soon as the response's headers arrive.

        See `stream` without `data` for how timeouts, retries and the session apply.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            method: The HTTP method to use for the request.

        Args:
            url: The URL to which the request is sent.
            data: The JSON object to send.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response. Its status and headers have been received, and its body is read from it.

        Raises:
            RequestError: If the request fails before the response's headers have been received.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var response = session.stream("https://httpbingo.org/anything", data={"key": "value"})
            while case .some(line) = response.next_line():
                print(line)
        ```
        """
        var json = _json(data, headers, self.headers)
        return self._stream[method](url, headers^, List[Byte](json.as_bytes()), query_parameters, auth, allow_redirects)

    def stream[
        D: Deinitable, A: Auth = NoAuth, //, method: RequestMethod = .post
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse:
        """Sends a request with a body, and returns as soon as the response's headers arrive.

        `data` is sent as by `post`, except that the request owns its body, so it may outlive `data`: bytes are
        copied, and a file may be closed once this returns, even if the server has not received all of it yet.

        See `stream` without `data` for how timeouts, retries and the session apply.

        Parameters:
            D: The type of `data`.
            A: The concrete `Auth` scheme type, inferred from `auth`.
            method: The HTTP method to use for the request.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response. Its status and headers have been received, and its body is read from it.

        Raises:
            RequestError: If the body cannot be produced, or the request fails before the response's headers have been
                received.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            with open("data.json", "r") as file:
                var response = session.stream("https://httpbingo.org/anything", data=file)
                while case .some(line) = response.next_line():
                    print(line)
        ```
        """
        comptime if conforms_to(D, Payload):
            return self._stream_payload[method](url, headers^, data, query_parameters, auth, allow_redirects)
        else:
            if "Content-Type" not in headers and "Content-Type" not in self.headers:
                headers["Content-Type"] = "application/json"

            var json: String
            try:
                json = emberjson.to_json(data)
            except e:
                raise RequestError(String(t"Failed to serialize data to JSON: {e}"))
            return self._stream[method](
                url, headers^, List[Byte](json.as_bytes()), query_parameters, auth, allow_redirects
            )

    def _stream[
        method: RequestMethod, A: Auth
    ](
        mut self,
        url: String,
        var headers: Headers,
        var body: RequestBody,
        query_parameters: Dict[String, String],
        auth: Optional[A],
        allow_redirects: Optional[Bool],
    ) raises RequestError -> StreamingResponse:
        """Sends a request, and returns as soon as the response's headers arrive.

        Parameters:
            method: The HTTP method to use for the request.
            A: The concrete `Auth` scheme type.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            body: The request's body.
            query_parameters: Query parameters to include in the request.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects.

        Returns:
            The response.

        Raises:
            RequestError: If the request fails before the response's headers have been received.
        """
        var follow_redirects = allow_redirects.or_else(self.allow_redirects)
        var transfer: _Transfer
        try:
            # A handle of its own lets the session go on, and the share gives it the session's cookies and connections.
            var easy = Easy()
            _ = easy.share(self._share)
            if self.verbose:
                _ = easy.verbose()
            # A proxy's answer to CONNECT would look like the response. The environment may set a proxy too.
            _ = easy.suppress_connect_headers()
            _configure[method](
                easy,
                url,
                headers^,
                body.view(),  # The handler keeps the body, whose contents stay in place when it moves.
                query_parameters,
                auth,
                follow_redirects,
                self.headers,
                self.timeout.connect,
                self.proxy,
                self.tls,
                self.path_as_is,
            )
            transfer = _Transfer(easy^, _ResponseHandler(body^, follow_redirects))
        except e:
            raise RequestError(e^)

        var attempt = 0
        while True:
            var failure = Result.OK
            try:
                self._await_headers(transfer)
                # If the transfer fails after the headers, reading the body raises the error.
                if not transfer.handler().headers_complete:
                    failure = transfer.result()
            except e:
                raise RequestError(e^)

            if case .some(retry) = self.retry:
                var should_retry = failure != Result.OK or retry.should_retry(transfer.handler()._status)
                # As in `send`, a file that cannot be rewound is sent only once.
                if should_retry and attempt < retry.max_retries and transfer.handler().request_body.view().rewind():
                    attempt += 1
                    sleep(retry.backoff_time(attempt))
                    try:
                        transfer.restart()
                    except e:
                        raise RequestError(e^)
                    continue

            if failure != Result.OK:
                raise RequestError(failure)
            break

        try:
            return StreamingResponse(_transfer=transfer^, idle_timeout=self.timeout.idle)
        except e:
            raise RequestError(Error("Failed to read response: ", e))

    def _await_headers(self, mut transfer: _Transfer) raises:
        """Runs a transfer until the final response's headers are in, it fails, or it takes too long.

        Args:
            transfer: The transfer.

        Raises:
            Error: If libcurl cannot run it.
        """
        var deadline: Optional[Int] = None
        if case .some(total) = self.timeout.total:
            if total > 0:  # 0 means no limit, as for other requests.
                deadline = Int(perf_counter_ns()) + Int(total * 1e9)

        while not transfer.handler().headers_complete and not transfer.ended():
            transfer.step(self.timeout.idle, deadline)
            if case .some(time) = deadline:
                if Int(perf_counter_ns()) >= time and not transfer.handler().headers_complete and not transfer.ended():
                    transfer.time_out()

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
        return self.send[.get](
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
        var json = _json(data, headers, self.headers)
        return self.send[.post](url, headers^, json, query_parameters, auth, allow_redirects)

    def post[
        D: Deinitable, A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a POST request with a body to the specified URL.

        What is sent depends on the type of `data`:

        - `String`, `StringSpan` or `Span[Byte]`: the bytes as they are.
        - `FormData`: the encoded fields, as `application/x-www-form-urlencoded`.
        - `FileHandle`: the file's contents from its current position. Its position does not move, and a file that
          cannot be rewound, such as a pipe, is not sent again on a retry.
        - Any other `Payload`: what it produces.
        - Anything else: the value serialized to JSON by reflection, as `application/json`.

        A `Content-Type` set on the request or the session takes precedence.

        Parameters:
            D: The type of `data`.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If the body cannot be produced, or there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        @fieldwise_init
        struct Point:
            var x: Int
            var y: Int

        def main() raises:
            var session = Session()
            var r = session.post("https://httpbingo.org/anything", data="hello".as_bytes())
            r = session.post("https://httpbingo.org/anything", data=FormData({"key": "value"}))
            r = session.post("https://httpbingo.org/anything", data=Point(0, 1))
            with open("data.json", "r") as file:
                r = session.post("https://httpbingo.org/anything", data=file)
        ```
        """
        comptime if conforms_to(D, Payload):
            return self.send[.post](url, headers^, data, query_parameters, auth, allow_redirects)
        else:
            if "Content-Type" not in headers and "Content-Type" not in self.headers:
                headers["Content-Type"] = "application/json"

            var json: String
            try:
                json = emberjson.to_json(data)
            except e:
                raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

            var json_data = json.as_bytes()
            return self.send[.post](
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
        var json = _json(data, headers, self.headers)
        return self.send[.query](url, headers^, json, query_parameters, auth, allow_redirects)

    def query[
        D: Deinitable, A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a QUERY request with a body to the specified URL.

        What is sent depends on the type of `data`:

        - `String`, `StringSpan` or `Span[Byte]`: the bytes as they are.
        - `FormData`: the encoded fields, as `application/x-www-form-urlencoded`.
        - `FileHandle`: the file's contents from its current position. Its position does not move, and a file that
          cannot be rewound, such as a pipe, is not sent again on a retry.
        - Any other `Payload`: what it produces.
        - Anything else: the value serialized to JSON by reflection, as `application/json`.

        A `Content-Type` set on the request or the session takes precedence.

        Parameters:
            D: The type of `data`.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If the body cannot be produced, or there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        @fieldwise_init
        struct Point:
            var x: Int
            var y: Int

        def main() raises:
            var session = Session()
            var r = session.query("https://httpbingo.org/anything", data="hello".as_bytes())
            r = session.query("https://httpbingo.org/anything", data=FormData({"key": "value"}))
            r = session.query("https://httpbingo.org/anything", data=Point(0, 1))
            with open("data.json", "r") as file:
                r = session.query("https://httpbingo.org/anything", data=file)
        ```
        """
        comptime if conforms_to(D, Payload):
            return self.send[.query](url, headers^, data, query_parameters, auth, allow_redirects)
        else:
            if "Content-Type" not in headers and "Content-Type" not in self.headers:
                headers["Content-Type"] = "application/json"

            var json: String
            try:
                json = emberjson.to_json(data)
            except e:
                raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

            var json_data = json.as_bytes()
            return self.send[.query](
                url=url,
                headers=headers^,
                data=RequestData(json_data),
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
        var json = _json(data, headers, self.headers)
        return self.send[.put](url, headers^, json, query_parameters, auth, allow_redirects)

    def put[
        D: Deinitable, A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PUT request with a body to the specified URL.

        What is sent depends on the type of `data`:

        - `String`, `StringSpan` or `Span[Byte]`: the bytes as they are.
        - `FormData`: the encoded fields, as `application/x-www-form-urlencoded`.
        - `FileHandle`: the file's contents from its current position. Its position does not move, and a file that
          cannot be rewound, such as a pipe, is not sent again on a retry.
        - Any other `Payload`: what it produces.
        - Anything else: the value serialized to JSON by reflection, as `application/json`.

        A `Content-Type` set on the request or the session takes precedence.

        Parameters:
            D: The type of `data`.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If the body cannot be produced, or there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        @fieldwise_init
        struct Point:
            var x: Int
            var y: Int

        def main() raises:
            var session = Session()
            var r = session.put("https://httpbingo.org/anything", data="hello".as_bytes())
            r = session.put("https://httpbingo.org/anything", data=FormData({"key": "value"}))
            r = session.put("https://httpbingo.org/anything", data=Point(0, 1))
            with open("data.json", "r") as file:
                r = session.put("https://httpbingo.org/anything", data=file)
        ```
        """
        comptime if conforms_to(D, Payload):
            return self.send[.put](url, headers^, data, query_parameters, auth, allow_redirects)
        else:
            if "Content-Type" not in headers and "Content-Type" not in self.headers:
                headers["Content-Type"] = "application/json"

            var json_data: String
            try:
                json_data = emberjson.to_json(data)
            except e:
                raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

            var json_bytes = json_data.as_bytes()
            return self.send[.put](
                url=url,
                headers=headers^,
                data=RequestData(json_bytes),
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
        return self.send[.delete](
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
        var json = _json(data, headers, self.headers)
        return self.send[.patch](url, headers^, json, query_parameters, auth, allow_redirects)

    def patch[
        D: Deinitable, A: Auth = NoAuth, //
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = {},
        auth: Optional[A] = None,
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a PATCH request with a body to the specified URL.

        What is sent depends on the type of `data`:

        - `String`, `StringSpan` or `Span[Byte]`: the bytes as they are.
        - `FormData`: the encoded fields, as `application/x-www-form-urlencoded`.
        - `FileHandle`: the file's contents from its current position. Its position does not move, and a file that
          cannot be rewound, such as a pipe, is not sent again on a retry.
        - Any other `Payload`: what it produces.
        - Anything else: the value serialized to JSON by reflection, as `application/json`.

        A `Content-Type` set on the request or the session takes precedence.

        Parameters:
            D: The type of `data`.
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: An optional authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If the body cannot be produced, or there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        @fieldwise_init
        struct Point:
            var x: Int
            var y: Int

        def main() raises:
            var session = Session()
            var r = session.patch("https://httpbingo.org/anything", data="hello".as_bytes())
            r = session.patch("https://httpbingo.org/anything", data=FormData({"key": "value"}))
            r = session.patch("https://httpbingo.org/anything", data=Point(0, 1))
            with open("data.json", "r") as file:
                r = session.patch("https://httpbingo.org/anything", data=file)
        ```
        """
        comptime if conforms_to(D, Payload):
            return self.send[.patch](url, headers^, data, query_parameters, auth, allow_redirects)
        else:
            if "Content-Type" not in headers and "Content-Type" not in self.headers:
                headers["Content-Type"] = "application/json"

            var json: String
            try:
                json = emberjson.to_json(data)
            except e:
                raise RequestError(String(t"Failed to serialize data to JSON: {e}"))

            var json_data = json.as_bytes()
            return self.send[.patch](
                url=url,
                headers=headers^,
                data=RequestData(json_data),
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
        return self.send[.head](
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
        return self.send[.options](
            url=url,
            headers=headers^,
            data=RequestData(List[Byte]()),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

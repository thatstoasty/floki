"""HTTP Client."""
import emberjson
from floki.auth import Auth, NoAuth
from floki.body import Body
from floki.callbacks import IdleTimer, idle_callback, write_callback
from floki.cookie.cookie_jar import CookieJar
from floki.data import Payload, RequestBody, RequestData
from floki.errors import LibcurlError, RequestError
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
from floki.headers import Headers, _check_header
from floki.http import Protocol, RequestMethod, Status
from floki.proxy import Proxy
from floki.response import Response, _response_headers
from floki.retry import Retry
from floki.streaming import StreamingResponse, _ResponseHandler, _Transfer
from floki.timeout import Timeout
from floki.tls import TLS
from mojo_curl.easy import Easy
from mojo_curl.error import CurlError, OutOfMemoryError
from mojo_curl.list import CurlList
from mojo_curl.result import Result
from mojo_curl.share import Share, ShareData
from std.pathlib import Path
from std.builtin.rebind import downcast
from std.time import perf_counter_ns, sleep
from std.sys.defines import get_defined_int


# TODO: Add mention of configuring response buffer size in README
comptime RESPONSE_BUFFER_SIZE = get_defined_int["FLOKI_RESPONSE_BUFFER_SIZE", 8192]()
"""The initial capacity, in bytes, of the buffer a buffered response's body is read into.

Set it with `-D FLOKI_RESPONSE_BUFFER_SIZE=<bytes>`. The buffer grows past it for larger bodies.
"""


def _rejected(step: StaticString, error: CurlError) -> RequestError:
    """Returns the error for an option libcurl rejected, saying which step it was.

    Args:
        step: What was being set, such as "Failed to set proxy".
        error: The error libcurl returned.

    Returns:
        A `RequestError.libcurl` with the step in front of libcurl's detail.
    """
    var detail = String(step, ": ", error.detail) if error.detail else String(step)
    return RequestError(LibcurlError(CurlError(error.code, detail^)))


def _build_url_with_query(
    url: String, query_parameters: Dict[String, String], mut easy: Easy
) raises OutOfMemoryError -> String:
    """Builds a URL with query parameters appended.

    Args:
        url: The base URL to which query parameters will be appended.
        query_parameters: A dictionary of query parameters to append to the URL.
        easy: An instance of `Easy` used for URL encoding.

    Returns:
        The full URL with query parameters appended.

    Raises:
        OutOfMemoryError: If libcurl cannot encode a parameter.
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


def _milliseconds(seconds: Float64) -> Int:
    """Converts a timeout to the whole milliseconds libcurl expects.

    Args:
        seconds: The timeout in seconds.

    Returns:
        The timeout in milliseconds. A positive timeout is at least 1, since 0 means no limit.
    """
    var milliseconds = Int(seconds * 1000)
    return 1 if milliseconds == 0 and seconds > 0 else milliseconds


def _set_content_type[P: Payload, //](mut headers: Headers, session_headers: Headers, data: P):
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


def _owned_body[
    D: Deinitable, //
](data: D, mut headers: Headers, session_headers: Headers) raises RequestError -> RequestBody:
    """Turns a request's `data` into a body of its own, and sets its `Content-Type`.

    A `Payload` produces its body. Anything else is serialized to JSON by reflection. The `Content-Type` is set
    unless the request or the session has one.

    Parameters:
        D: The type of `data`. If it conforms to `Payload`, this function will use it's `owned_body` method. Otherwise, data will be seralized to a JSON string.

    Args:
        data: The data to send.
        headers: The request's headers.
        session_headers: The session's headers.

    Returns:
        The body.

    Raises:
        RequestError: If the body cannot be produced.
    """
    comptime if conforms_to(D, Payload):
        ref payload = rebind[downcast[D, Payload]](data)
        _set_content_type(headers, session_headers, payload)
        return payload.owned_body()
    else:
        if "Content-Type" not in headers and "Content-Type" not in session_headers:
            headers["Content-Type"] = "application/json"

        try:
            return RequestBody(List[Byte](emberjson.to_json(data).as_bytes()))
        except e:
            raise RequestError(String(t"Failed to serialize data to JSON: {e}"))


def _has_body(data: RequestData[_]) -> Bool:
    """Returns whether a request body has anything to send.

    Args:
        data: The request body.

    Returns:
        True for a file, or for bytes that are not empty.
    """
    if case .bytes(bytes) = data:
        return len(bytes) > 0
    return True


def _set_body[method: RequestMethod](mut easy: Easy, data: RequestData[_]) raises RequestError:
    """Sets the request's method and body.

    Parameters:
        method: The HTTP method to use for the request.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body. It must outlive the transfer, and stay in place until then.

    Raises:
        RequestError: If libcurl rejects an option, or the request is a HEAD with a body.
    """
    if method == RequestMethod.head and _has_body(data):
        # A HEAD response has no body, and libcurl cannot send one with the request either.
        raise RequestError("A HEAD request cannot have a body.")

    try:
        _set_method_and_body[method](easy, data)
    except e:
        raise _rejected("Failed to set request method and body", e)


def _set_method_and_body[method: RequestMethod](mut easy: Easy, data: RequestData[_]) raises CurlError:
    """Sets the request's method and body, which `_set_body` has checked.

    Parameters:
        method: The HTTP method to use for the request.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body. It must outlive the transfer, and stay in place until then.

    Raises:
        CurlError: If libcurl rejects an option.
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
    A: Auth, //, method: RequestMethod
](
    mut easy: Easy,
    var url: String,
    var headers: Headers,
    data: RequestData[_],
    query_parameters: Dict[String, String],
    auth: A,
    follow_redirects: Bool,
    session_headers: Headers,
    connect_timeout: Optional[Float64],
    proxy: Optional[Proxy],
    tls: Optional[TLS],
    path_as_is: Bool,
) raises RequestError:
    """Sets everything about a request that does not depend on how its response is read.

    Parameters:
        A: The concrete `Auth` scheme type.
        method: The HTTP method to use for the request.

    Args:
        easy: The libcurl easy handle to configure.
        url: The URL to which the request is sent.
        headers: The request's own headers.
        data: The request body. It must outlive the transfer, and stay in place until then.
        query_parameters: Query parameters to append to the URL.
        auth: The authentication scheme to apply to the request.
        follow_redirects: Whether to follow redirects.
        session_headers: The session's headers, which the request's own take precedence over.
        connect_timeout: The longest the connection phase may take, in seconds.
        proxy: The proxy to use, if any.
        tls: TLS verification settings, if any.
        path_as_is: Whether to send the URL path exactly as given.

    Raises:
        RequestError: `.libcurl` if libcurl rejects an option, saying which step failed, or `.other` if a header is
            not valid.
    """
    var full_url: String
    if query_parameters:
        try:
            full_url = _build_url_with_query(url, query_parameters, easy)
        except e:
            raise RequestError(e^)
    else:
        full_url = url^

    _set_body[method](easy, data)

    # Apply the authentication scheme, which is `NoAuth` unless the request names one.
    # Headers already present on the request take precedence over auth-supplied headers.
    comptime if A != NoAuth:
        auth.apply(headers)

    # Add the session's headers, except those set on the request, which take precedence.
    for header in session_headers.items():
        if header.key not in headers:
            headers[header.key] = header.value

    for header in headers.items():
        _check_header(header.key, header.value)

    # What is being attempted, so a rejected option says which step it was.
    var stage: StaticString = "Failed to set URL"
    try:
        _ = easy.url(full_url^)

        stage = "Failed to set follow location"
        _ = easy.follow_location(enable=follow_redirects)
        comptime match method:
            case .put | .patch | .delete | .query:
                if follow_redirects:
                    _follow_method_redirects(easy)
            case .get | .options:
                # A body makes libcurl treat these like a POST, which it would turn into a bodiless request after a
                # 301 or 302, and keep the method of after a 303. Without one, they are followed as they are.
                if follow_redirects and _has_body(data):
                    _follow_method_redirects(easy)
            case .post | .head:
                pass

        if path_as_is:
            stage = "Failed to set path as is"
            _ = easy.path_as_is()

        # Apply the session's timeout configuration. libcurl expects milliseconds.
        if case .some(seconds) = connect_timeout:
            stage = "Failed to set connect timeout"
            _ = easy.connect_timeout(_milliseconds(seconds))

        # Apply the session's proxy configuration.
        if case .some(settings) = proxy:
            stage = "Failed to set proxy"
            _ = easy.proxy(settings.url.copy())
            if case .some(username) = settings.username:
                stage = "Failed to set proxy username"
                _ = easy.proxy_username(username.copy())
            if case .some(password) = settings.password:
                stage = "Failed to set proxy password"
                _ = easy.proxy_password(password.copy())
            if settings.no_proxy:
                stage = "Failed to set no_proxy"
                _ = easy.no_proxy(",".join(settings.no_proxy))

        # Apply the session's TLS verification settings. Disabling verification
        # is dangerous and should only be used for testing or trusted networks.
        if case .some(settings) = tls:
            if not settings.verify:
                stage = "Failed to disable TLS peer verification"
                _ = easy.ssl_verify_peer(verify=False)
                stage = "Failed to disable TLS host verification"
                _ = easy.ssl_verify_host(verify=False)
            if case .some(ca_bundle) = settings.ca_bundle:
                stage = "Failed to set TLS CA bundle"
                _ = easy.ca_info(ca_bundle)
            if case .some(ca_path) = settings.ca_path:
                stage = "Failed to set TLS CA path"
                _ = easy.ca_path(ca_path)

        stage = "Failed to enable cookie engine"
        _ = easy.cookie_file(None)
    except e:
        raise _rejected(stage, e)

    # The list is made last, as it must be freed: nothing else may fail while it is held.
    var header_list = CurlList(headers._inner)

    try:
        # The easy handle takes ownership of the list, and frees it when it is reset.
        _ = easy.http_headers(header_list^)
    except e:
        raise _rejected("Failed to set HTTP headers", e)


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
    ) raises RequestError:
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
            RequestError: `.libcurl` if libcurl cannot create or set up the session's handles.
        """
        var easy = Easy()
        var share = Share()
        for data in [ShareData.cookie, ShareData.dns, ShareData.ssl_session, ShareData.connect]:
            _ = share.share(data)
        
        try:
            _ = easy.share(share)
            if verbose:
                _ = easy.verbose()
        except e:
            raise _rejected("Failed to set up the session's handle", e)

        self.easy = easy^
        self._share = share^
        self.allow_redirects = allow_redirects
        self.headers = Headers(materialize[Self.DEFAULT_HEADERS]())
        self.headers.update(headers)
        self.verbose = verbose
        self.timeout = timeout^
        self.retry = retry^
        self.proxy = proxy^
        self.tls = tls^
        self.path_as_is = path_as_is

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
        var url: String,
        var headers: Headers,
        data: RequestData[_],
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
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
            auth: The authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.
        """
        try:
            return self._perform[method](url^, headers^, data, query_parameters, auth, allow_redirects)
        finally:
            self.easy.reset()  # Reset the easy handle to clear any state for the next request.
            if self.verbose:
                try:
                    _ = self.easy.verbose()
                except:
                    pass  # Losing the debug log must not fail the request.
    
    def _setup_transfer_callbacks_and_timeout(mut self, mut response_body: List[Byte], mut idle_timer: IdleTimer) raises RequestError:
        try:
            # Set the write callback to load the response data into this buffer.
            _ = self.easy.write_data(Pointer(to=response_body).unsafe_bitcast[NoneType]()).write_function(
                write_callback
            )
            if case .some(total_timeout) = self.timeout.total:
                _ = self.easy.timeout(_milliseconds(total_timeout))
            
            if self.timeout.idle:
                var timer = Pointer(to=idle_timer).unsafe_bitcast[NoneType]()
                _ = self.easy.progress().progress_function(idle_callback).progress_data(timer)
        except e:
            raise _rejected("Failed to set up the transfer", e)

    def _perform[
        A: Auth, //, method: RequestMethod
    ](
        mut self,
        var url: String,
        var headers: Headers,
        data: RequestData[_],
        query_parameters: Dict[String, String],
        auth: A,
        allow_redirects: Optional[Bool],
    ) raises RequestError -> Response:
        """Configures the session's handle for a request, and performs it. `_send` resets the handle afterwards.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            method: The HTTP method to use for the request.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The request body.
            query_parameters: Query parameters to append to the URL.
            auth: The authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The received response.

        Raises:
            RequestError: If the request cannot be set up, or the transfer fails.
        """
        _configure[method](
            self.easy,
            url^,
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

        # libcurl has no idle timeout, only a limit on the average speed, so the progress is watched instead.
        var idle_timer = IdleTimer(self.easy.inner.easy, self.timeout.idle.or_else(0))
        var response_body = List[Byte](capacity=RESPONSE_BUFFER_SIZE)
        self._setup_transfer_callbacks_and_timeout(response_body, idle_timer)

        # Perform the transfer, retrying per the session's retry policy on
        # transfer errors or retryable status codes.
        var failure: Optional[CurlError]
        var status_code: Int
        var attempt = 0
        while True:
            response_body.clear()  # Discard any partial body from a previous attempt.
            idle_timer.restart()
            failure = None
            status_code = 0
            try:
                self.easy.perform()
            except e:
                if idle_timer.expired:
                    # Stopping for being idle looks like any other callback's abort to libcurl.
                    var seconds = self.timeout.idle.or_else(0)
                    failure = CurlError(
                        Result.OPERATION_TIMEDOUT,
                        String(t"No data arrived for {seconds} seconds"),
                    )
                else:
                    failure = e^

            if not failure:
                try:
                    status_code = Int(self.easy.response_code())
                except e:
                    raise _rejected("Failed to read the response's status code", e)

            if case .some(retry) = self.retry:
                var should_retry = Bool(failure) or retry.should_retry(status_code)
                # A file was read by the last attempt. If it cannot be rewound, sending the rest
                # of it would look like success, so that attempt's result stands.
                if should_retry and attempt < retry.max_retries and data.rewind():
                    attempt += 1
                    sleep(retry.backoff_time(attempt))
                    continue

            # Retries (if any) are exhausted.
            break
        _ = idle_timer  # libcurl read from this until now.

        # A failed transfer is raised in the case of its result code, so callers can tell a
        # timeout from a connection failure from a TLS problem.
        if failure:
            raise RequestError(transfer=failure.take())

        var scheme = self.easy.get_scheme()
        var final_url = self.easy.effective_url()
        var cookie_list: CurlList
        try:
            cookie_list = self.easy.cookies()
        except e:
            raise _rejected("Failed to read the response's cookies", e)

        try:
            var cookies = CookieJar(cookie_list^)
            return Response(
                body=response_body^,
                headers=_response_headers(self.easy.inner.easy),
                protocol=Protocol(scheme),
                status=Status(status_code),
                cookies=cookies^,
                url=final_url^,
            )
        except e:
            raise RequestError.other(Error("Failed to read response: ", e))

    def send[
        D: Deinitable, A: Auth, //, method: RequestMethod
    ](
        mut self,
        var url: String,
        var headers: Headers,
        data: D,
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends an HTTP request and returns the corresponding response.

        This is what the methods named after HTTP methods call. `data` is sent as by `post`. The bytes of a
        `Span[Byte]`, `String` or `RequestData` are borrowed, so they must not change until this returns.

        The session's `timeout` and `retry` configuration is applied to the request.

        Parameters:
            D: The type of `data`. If it conforms to `Payload`, this function will use it's `owned_body` method. Otherwise, data will be seralized to a JSON string.
            A: The concrete `Auth` scheme type, inferred from `auth`.
            method: The HTTP method to use for the request.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The body of the request.
            query_parameters: Query parameters to include in the request URL, regardless of HTTP method.
            auth: The authentication scheme to apply to the request. By default, none.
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
        comptime if conforms_to(D, Payload):
            ref payload = rebind[downcast[D, Payload]](data)
            _set_content_type(headers, self.headers, payload)
            var storage = RequestBody(List[Byte]())
            var body = payload.borrowed_body(storage)
            return self._send[method](
                url^,
                headers^,
                body,
                query_parameters,
                auth,
                allow_redirects
            )
        else:
            var storage = _owned_body(data, headers, self.headers)
            return self._send[method](
                url^,
                headers^,
                storage.view(),
                query_parameters,
                auth,
                allow_redirects,
            )

    def _stream[
        A: Auth, //, method: RequestMethod
    ](
        mut self,
        var url: String,
        var headers: Headers,
        var body: RequestBody,
        query_parameters: Dict[String, String],
        auth: A,
        allow_redirects: Optional[Bool],
    ) raises RequestError -> StreamingResponse:
        """Sends a request, and returns as soon as the response's headers arrive.

        Parameters:
            method: The HTTP method to use for the request.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            body: The request's body.
            query_parameters: Query parameters to include in the request.
            auth: The authentication scheme to apply to the request.
            allow_redirects: Per-request override for following redirects.

        Returns:
            The response.

        Raises:
            RequestError: If the request fails before the response's headers have been received.
        """
        var follow_redirects = allow_redirects.or_else(self.allow_redirects)

        # A handle of its own lets the session go on, and the share gives it the session's cookies and connections.
        var easy = Easy()
        try:
            _ = easy.share(self._share)
            if self.verbose:
                _ = easy.verbose()
            # A proxy's answer to CONNECT would look like the response. The environment may set a proxy too.
            _ = easy.suppress_connect_headers()
        except e:
            raise _rejected("Failed to set up the stream's handle", e)

        _configure[method](
            easy,
            url^,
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
        var transfer = _Transfer(easy^, _ResponseHandler(body^, follow_redirects))

        var attempt = 0
        while True:
            var failure: Optional[RequestError] = None
            transfer._await_headers(self.timeout.total, self.timeout.idle)

            # If the transfer fails after the headers, reading the body raises the error.
            if not transfer.handler().headers_complete:
                failure = transfer.result()

            if case .some(retry) = self.retry:
                var should_retry = Bool(failure) or retry.should_retry(transfer.handler()._status)
                # As in `send`, a file that cannot be rewound is sent only once.
                if should_retry and attempt < retry.max_retries and transfer.handler().request_body.view().rewind():
                    attempt += 1
                    sleep(retry.backoff_time(attempt))
                    transfer.restart()
                    continue

            if failure:
                raise failure.take()
            break

        return StreamingResponse(_transfer=transfer^, idle_timeout=self.timeout.idle)

    def get[
        A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
        """Sends a GET request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session
        from floki.auth import BasicAuth

        def main() raises:
            var session = Session()
            var r = session.get("https://httpbin.org/get", auth=BasicAuth("user", "pass"))

            # Read the body while it arrives.
            var events = session.get[stream=True]("https://httpbingo.org/sse")
            while case .some(event) = events.next_event():
                print(event.data)
        ```
        """
        comptime if stream:
            return self._stream[.get](
                url=url^,
                headers=headers^,
                body=List[Byte](),
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.get](
                url=url^,
                headers=headers^,
                data=List[Byte](),
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def post[
        A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        data: emberjson.Object = emberjson.Object(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
        """Sends a POST request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The data to include in the body of the POST request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

        Raises:
            RequestError: If there is a failure in sending or receiving the message.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var r = session.post("https://httpbin.org/post", data={"key": "value"})

            # Read the body while it arrives.
            var streamed = session.post[stream=True]("https://httpbingo.org/anything", data={"key": "value"})
            print(streamed.read().as_json())
        ```
        """
        comptime if stream:
            var body = _owned_body(data, headers, self.headers)
            return self._stream[.post](
                url=url^,
                headers=headers^,
                body=body^,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.post](
                url=url^,
                headers=headers^,
                data=data,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def post[
        D: Deinitable, A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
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
            D: The type of `data`. If it conforms to `Payload`, this function will use it's `owned_body` method. Otherwise, data will be seralized to a JSON string.
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            var body = _owned_body(data, headers, self.headers)
            return self._stream[.post](
                url=url^,
                headers=headers^,
                body=body^,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.post](
                url=url^,
                headers=headers^,
                data=data,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def query[
        A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        data: emberjson.Object = emberjson.Object(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
        """Sends a QUERY request to the specified URL.

        QUERY (RFC 10008) is safe and idempotent like GET, but carries its query in the request
        body. Redirects keep the method and body, except a 303, which is followed with a GET.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The data to include in the body of the QUERY request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            var body = _owned_body(data, headers, self.headers)
            return self._stream[.query](
                url=url^,
                headers=headers^,
                body=body^,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.query](
                url=url^,
                headers=headers^,
                data=data,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def query[
        D: Deinitable, A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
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
            D: The type of `data`. If it conforms to `Payload`, this function will use it's `owned_body` method. Otherwise, data will be seralized to a JSON string.
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            var body = _owned_body(data, headers, self.headers)
            return self._stream[.query](
                url=url^,
                headers=headers^,
                body=body^,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.query](
                url=url^,
                headers=headers^,
                data=data,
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
        struct Point:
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
        A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        data: emberjson.Object = emberjson.Object(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
        """Sends a PUT request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The data to include in the body of the PUT request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            var body = _owned_body(data, headers, self.headers)
            return self._stream[.put](
                url=url^,
                headers=headers^,
                body=body^,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.put](
                url=url^,
                headers=headers^,
                data=data,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def put[
        D: Deinitable, A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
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
            D: The type of `data`. If it conforms to `Payload`, this function will use it's `owned_body` method. Otherwise, data will be seralized to a JSON string.
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            var body = _owned_body(data, headers, self.headers)
            return self._stream[.put](
                url=url^,
                headers=headers^,
                body=body^,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.put](
                url=url^,
                headers=headers^,
                data=data,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def delete[
        A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
        """Sends a DELETE request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            return self._stream[.delete](
                url=url^,
                headers=headers^,
                body=List[Byte](),
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.delete](
                url=url^,
                headers=headers^,
                data=List[Byte](),
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def patch[
        A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        data: emberjson.Object = emberjson.Object(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
        """Sends a PATCH request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            data: The data to include in the body of the PATCH request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            var body = _owned_body(data, headers, self.headers)
            return self._stream[.patch](
                url=url^,
                headers=headers^,
                body=body^,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.patch](
                url=url^,
                headers=headers^,
                data=data,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def patch[
        D: Deinitable, A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        data: D,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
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
            D: The type of `data`. If it conforms to `Payload`, this function will use it's `owned_body` method. Otherwise, data will be seralized to a JSON string.
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            data: The body of the request.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            var body = _owned_body(data, headers, self.headers)
            return self._stream[.patch](
                url=url^,
                headers=headers^,
                body=body^,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.patch](
                url=url^,
                headers=headers^,
                data=data,
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

    def head[
        A: Auth, //
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> Response:
        """Sends a HEAD request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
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
            data=List[Byte](),
            query_parameters=query_parameters,
            auth=auth,
            allow_redirects=allow_redirects,
        )

    def options[
        A: Auth, //, stream: Bool = False
    ](
        mut self,
        var url: String,
        var headers: Headers = Headers(),
        query_parameters: Dict[String, String] = Dict[String, String](),
        auth: A = NoAuth(),
        allow_redirects: Optional[Bool] = None,
    ) raises RequestError -> StreamingResponse if stream else Response:
        """Sends an OPTIONS request to the specified URL.

        Parameters:
            A: The concrete `Auth` scheme type, inferred from `auth`.
            stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
                is read while it arrives. See `StreamingResponse` for how timeouts, retries and the session apply then.

        Args:
            url: The URL to which the request is sent.
            headers: HTTP headers to include in the request.
            query_parameters: Query parameters to include in the request URL.
            auth: The authentication scheme to apply to the request. By default, none.
            allow_redirects: Per-request override for following redirects; falls back to the session default when None.

        Returns:
            The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
            is true.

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
        comptime if stream:
            return self._stream[.options](
                url=url^,
                headers=headers^,
                body=List[Byte](),
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )
        else:
            return self.send[.options](
                url=url^,
                headers=headers^,
                data=List[Byte](),
                query_parameters=query_parameters,
                auth=auth,
                allow_redirects=allow_redirects,
            )

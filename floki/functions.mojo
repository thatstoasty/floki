"""Module-level convenience functions for sending requests without a `Session`."""
import emberjson
from floki.auth import Auth, NoAuth
from floki.body import Body
from floki.errors import RequestError
from floki.headers import Headers
from floki.http import RequestMethod
from floki.proxy import Proxy
from floki.response import Response
from floki.retry import Retry
from floki.session import RequestData, Session
from floki.streaming import StreamingResponse
from floki.timeout import Timeout
from floki.tls import TLS


def get[
    A: Auth, //, stream: Bool = False
](
    var url: String,
    var headers: Headers = Headers(),
    query_parameters: Dict[String, String] = Dict[String, String](),
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a GET request to the specified URL.

    Parameters:
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        headers: HTTP headers to include in the request.
        query_parameters: Query parameters to include in the request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the request fails.

    #### Examples:
    ```mojo
    import floki
    from floki.auth import BasicAuth

    def main() raises:
        var r = floki.get("https://httpbin.org/get", auth=BasicAuth("user", "pass"))
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.get[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        auth=auth,
    )


def post[
    A: Auth, //, stream: Bool = False
](
    var url: String,
    var headers: Headers = Headers(),
    data: emberjson.Object = {},
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a POST request to the specified URL.

    Parameters:
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        headers: HTTP headers to include in the request.
        data: The data to include in the body of the POST request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the data cannot be serialized to JSON or if the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.post("https://httpbin.org/post", data={"key": "value"})
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.post[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        data=data,
        auth=auth,
    )


def post[
    D: Deinitable, A: Auth, //, stream: Bool = False
](
    var url: String,
    data: D,
    var headers: Headers = Headers(),
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a POST request with a body to the specified URL.

    `data` is sent as by `Session.post`: a `String`, `StringSpan`, `Span[Byte]` or `List[Byte]` as it is, a `FormData` as encoded form fields, a `FileHandle`
    as the file's contents, `None` as an empty body, any other `Payload` as what it produces, and anything else as JSON.

    Parameters:
        D: The type of `data`.
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        data: The body of the request.
        headers: HTTP headers to include in the request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the body cannot be produced, or the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.post("https://httpbingo.org/anything", data="hello".as_bytes())
        r = floki.post("https://httpbingo.org/anything", data=FormData({"key": "value"}))
        with open("data.json", "r") as file:
            r = floki.post("https://httpbingo.org/anything", data=file)
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.post[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        data=data,
        auth=auth,
    )


def query[
    A: Auth, //, stream: Bool = False
](
    var url: String,
    var headers: Headers = Headers(),
    data: emberjson.Object = {},
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a QUERY request to the specified URL.

    QUERY (RFC 10008) is safe and idempotent like GET, but carries its query in the request
    body. Redirects keep the method and body, except a 303, which is followed with a GET.

    Parameters:
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        headers: HTTP headers to include in the request.
        data: The data to include in the body of the QUERY request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the data cannot be serialized to JSON or if the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.query("https://httpbingo.org/anything", data={"key": "value"})
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.query[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        data=data,
        auth=auth,
    )


def query[
    D: Deinitable, A: Auth, //, stream: Bool = False
](
    var url: String,
    data: D,
    var headers: Headers = Headers(),
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a QUERY request with a body to the specified URL.

    `data` is sent as by `Session.query`: a `String`, `StringSpan`, `Span[Byte]` or `List[Byte]` as it is, a `FormData` as encoded form fields, a `FileHandle`
    as the file's contents, `None` as an empty body, any other `Payload` as what it produces, and anything else as JSON.

    Parameters:
        D: The type of `data`.
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        data: The body of the request.
        headers: HTTP headers to include in the request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the body cannot be produced, or the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.query("https://httpbingo.org/anything", data="hello".as_bytes())
        r = floki.query("https://httpbingo.org/anything", data=FormData({"key": "value"}))
        with open("data.json", "r") as file:
            r = floki.query("https://httpbingo.org/anything", data=file)
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.query[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        data=data,
        auth=auth,
    )


def put[
    A: Auth, //, stream: Bool = False
](
    var url: String,
    var headers: Headers = Headers(),
    data: emberjson.Object = {},
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a PUT request to the specified URL.

    Parameters:
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        headers: HTTP headers to include in the request.
        data: The data to include in the body of the PUT request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the data cannot be serialized to JSON or if the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.put("https://httpbin.org/put", data={"key": "value"})
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.put[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        data=data,
        auth=auth,
    )


def put[
    D: Deinitable, A: Auth, //, stream: Bool = False
](
    var url: String,
    data: D,
    var headers: Headers = Headers(),
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a PUT request with a body to the specified URL.

    `data` is sent as by `Session.put`: a `String`, `StringSpan`, `Span[Byte]` or `List[Byte]` as it is, a `FormData` as encoded form fields, a `FileHandle`
    as the file's contents, `None` as an empty body, any other `Payload` as what it produces, and anything else as JSON.

    Parameters:
        D: The type of `data`.
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        data: The body of the request.
        headers: HTTP headers to include in the request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the body cannot be produced, or the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.put("https://httpbingo.org/anything", data="hello".as_bytes())
        r = floki.put("https://httpbingo.org/anything", data=FormData({"key": "value"}))
        with open("data.json", "r") as file:
            r = floki.put("https://httpbingo.org/anything", data=file)
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.put[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        data=data,
        auth=auth,
    )


def delete[
    A: Auth, //, stream: Bool = False
](
    var url: String,
    var headers: Headers = Headers(),
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a DELETE request to the specified URL.

    Parameters:
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        headers: HTTP headers to include in the request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.delete("https://httpbin.org/delete")
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.delete[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        auth=auth,
    )


def patch[
    A: Auth, //, stream: Bool = False
](
    var url: String,
    var headers: Headers = Headers(),
    data: emberjson.Object = {},
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a PATCH request to the specified URL.

    Parameters:
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        headers: HTTP headers to include in the request.
        data: The data to include in the body of the PATCH request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the data cannot be serialized to JSON or if the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.patch("https://httpbin.org/patch", data={"key": "value"})
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.patch[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        data=data,
        auth=auth,
    )


def patch[
    D: Deinitable, A: Auth, //, stream: Bool = False
](
    var url: String,
    data: D,
    var headers: Headers = Headers(),
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends a PATCH request with a body to the specified URL.

    `data` is sent as by `Session.patch`: a `String`, `StringSpan`, `Span[Byte]` or `List[Byte]` as it is, a `FormData` as encoded form fields, a `FileHandle`
    as the file's contents, `None` as an empty body, any other `Payload` as what it produces, and anything else as JSON.

    Parameters:
        D: The type of `data`.
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        data: The body of the request.
        headers: HTTP headers to include in the request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the body cannot be produced, or the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.patch("https://httpbingo.org/anything", data="hello".as_bytes())
        r = floki.patch("https://httpbingo.org/anything", data=FormData({"key": "value"}))
        with open("data.json", "r") as file:
            r = floki.patch("https://httpbingo.org/anything", data=file)
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.patch[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        data=data,
        auth=auth,
    )


def head[
    A: Auth, //
](
    var url: String,
    var headers: Headers = Headers(),
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> Response:
    """Sends a HEAD request to the specified URL.

    Parameters:
        A: The concrete `Auth` scheme type, inferred from `auth`.

    Args:
        url: The URL to which the request is sent.
        headers: HTTP headers to include in the request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The received response as an `Response` object.

    Raises:
        RequestError: If the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.head("https://httpbin.org/get")
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.head(
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        auth=auth,
    )


def options[
    A: Auth, //, stream: Bool = False
](
    var url: String,
    var headers: Headers = Headers(),
    var timeout: Timeout = Timeout(),
    var retry: Optional[Retry] = None,
    var proxy: Optional[Proxy] = None,
    var tls: Optional[TLS] = None,
    query_parameters: Dict[String, String] = Dict[String, String](),
    auth: A = NoAuth(),
) raises RequestError -> StreamingResponse if stream else Response:
    """Sends an OPTIONS request to the specified URL.

    Parameters:
        A: The concrete `Auth` scheme type, inferred from `auth`.
        stream: Whether to return as soon as the response's headers arrive, as a `StreamingResponse` whose body
            is read while it arrives. See `StreamingResponse` for how timeouts and retries apply then.

    Args:
        url: The URL to which the request is sent.
        headers: HTTP headers to include in the request.
        timeout: An optional timeout in seconds for the request.
        retry: An optional retry policy for the request.
        proxy: An optional proxy configuration for the request.
        tls: TLS verification settings for the request, or `None` for the defaults.
        query_parameters: Query parameters to include in the request URL.
        auth: The authentication scheme to apply to the request. By default, none.

    Returns:
        The response: buffered whole, or a `StreamingResponse` whose body is read while it arrives if `stream`
        is true.

    Raises:
        RequestError: If the request fails.

    #### Examples:
    ```mojo
    import floki

    def main() raises:
        var r = floki.options("https://httpbin.org/get")
    ```
    """
    var session = Session(timeout=timeout^, retry=retry^, proxy=proxy^, tls=tls^)
    return session.options[stream=stream](
        url=url,
        headers=headers^,
        query_parameters=query_parameters,
        auth=auth,
    )

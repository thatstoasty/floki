"""Typed errors raised by floki when an HTTP request fails at the transport level."""
from mojo_curl.easy import Result


union RequestError(Copyable, Writable):
    """An error raised when an HTTP request fails before a usable response is received.

    Unlike `HTTPError` (which represents a response that *was* received but carried a
    non-2xx status), a `RequestError` represents a transport-level failure: the request
    never completed. Match on it to branch on the category of the failure. The transport
    cases carry the libcurl result code behind the failure.
    """

    case connection(Result)
    """The server couldn't be reached, such as when DNS resolution fails, the connection is refused, or the connection is dropped mid-transfer."""
    case timeout(Result)
    """The request took longer than the timeout specified in the session configuration."""
    case tls(Result)
    """A TLS/SSL failure, such as a failed handshake or certificate verification."""
    case too_many_redirects(Result)
    """The request exceeded the maximum number of redirects allowed by libcurl, indicating a potential redirect loop or misconfiguration."""
    case transport(Result)
    """Any other transport-level failure."""
    case other(Error)
    """A failure outside the transfer itself, such as a body that cannot be serialized or an option libcurl rejects."""

    def __init__(out self, code: Result):
        """Constructs a `RequestError` from a libcurl result code.

        Args:
            code: The libcurl result code from a failed transfer.
        """
        if code == Result.OPERATION_TIMEDOUT:
            self = .timeout(code)
        elif code == Result.TOO_MANY_REDIRECTS:
            self = .too_many_redirects(code)
        elif (
            code == Result.COULDNT_CONNECT
            or code == Result.COULDNT_RESOLVE_HOST
            or code == Result.COULDNT_RESOLVE_PROXY
            or code == Result.GOT_NOTHING
            or code == Result.SEND_ERROR
            or code == Result.RECV_ERROR
            or code == Result.PARTIAL_FILE
        ):
            self = .connection(code)
        elif (
            code == Result.SSL_CONNECT_ERROR
            or code == Result.PEER_FAILED_VERIFICATION
            or code == Result.SSL_CERT_PROBLEM
            or code == Result.SSL_CACERT_BAD_FILE
        ):
            self = .tls(code)
        else:
            self = .transport(code)

    @implicit
    def __init__(out self, var e: Error):
        """Constructs a `RequestError` from a low-level `Error`.

        Args:
            e: The underlying `Error`.
        """
        self = .other(e^)

    @implicit
    def __init__(out self, var message: String):
        """Constructs a `RequestError` wrapping an `Error` with the given message.

        Args:
            message: The error message.
        """
        self = .other(Error(message^))

    def write_to(self, mut writer: Some[Writer]):
        """Writes a human-readable representation of the error.

        Args:
            writer: The writer to which the error will be written.
        """
        match self:
            case .connection(_):
                writer.write("ConnectionError: A Connection error occurred.")
            case .timeout(_):
                writer.write("TimeoutError: The request exceeded its configured timeout.")
            case .tls(_):
                writer.write("TLSError: A TLS/SSL error occurred.")
            case .too_many_redirects(_):
                writer.write("TooManyRedirectsError: The request followed too many redirects.")
            case .transport(_):
                writer.write("TransportError: A transport-level failure occurred.")
            case .other(e):
                writer.write(e)

    def to_error(self) -> Error:
        """Converts the `RequestError` into a low-level `Error` with the same message.

        Returns:
            An `Error` representing the underlying failure.
        """
        return Error(self)

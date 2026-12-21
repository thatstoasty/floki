"""Typed errors raised by floki when an HTTP request fails at the transport level."""
from mojo_curl.easy import Result
from mojo_curl.error import CurlError, EasyInitError, InfoError, OutOfMemoryError
from mojo_curl.multi import MultiError
from mojo_curl.share import ShareError


union LibcurlError(Copyable, Writable):
    """A libcurl call that failed while preparing or running a request, rather than the transfer itself.

    Each case carries the error `mojo-curl` raised, so nothing about it is lost.
    """

    case option(CurlError)
    """libcurl rejected an option, or could not report something about a transfer. Its `detail` says which step
    failed."""
    case easy_init(EasyInitError)
    """libcurl could not create an easy handle."""
    case multi(MultiError)
    """A multi handle call failed, which a streamed request uses to run."""
    case share(ShareError)
    """A share handle call failed, which a session uses to share cookies and connections with its streams."""
    case out_of_memory(OutOfMemoryError)
    """libcurl could not allocate memory."""
    case info(InfoError)
    """libcurl could not report something about a transfer, such as its final URL."""

    @implicit
    def __init__(out self, var error: CurlError):
        """Constructs a `LibcurlError` from a rejected option.

        Args:
            error: The error.
        """
        self = .option(error^)

    @implicit
    def __init__(out self, var error: EasyInitError):
        """Constructs a `LibcurlError` from a failure to create an easy handle.

        Args:
            error: The error.
        """
        self = .easy_init(error^)

    @implicit
    def __init__(out self, var error: MultiError):
        """Constructs a `LibcurlError` from a failed multi handle call.

        Args:
            error: The error.
        """
        self = .multi(error^)

    @implicit
    def __init__(out self, var error: ShareError):
        """Constructs a `LibcurlError` from a failed share handle call.

        Args:
            error: The error.
        """
        self = .share(error^)

    @implicit
    def __init__(out self, var error: OutOfMemoryError):
        """Constructs a `LibcurlError` from a failed allocation.

        Args:
            error: The error.
        """
        self = .out_of_memory(error^)

    @implicit
    def __init__(out self, var error: InfoError):
        """Constructs a `LibcurlError` from a failure to read information about a transfer.

        Args:
            error: The error.
        """
        self = .info(error^)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error that `mojo-curl` raised.

        Args:
            writer: The writer to which the error will be written.
        """
        match self:
            case .option(e):
                writer.write(e)
            case .easy_init(e):
                writer.write(e)
            case .multi(e):
                writer.write(e)
            case .share(e):
                writer.write(e)
            case .out_of_memory(e):
                writer.write(e)
            case .info(e):
                writer.write(e)


union RequestError(Copyable, Writable):
    """An error raised when an HTTP request fails before a usable response is received.

    Unlike `HTTPError` (which represents a response that *was* received but carried a
    non-2xx status), a `RequestError` represents a transport-level failure: the request
    never completed. Match on it to branch on the category of the failure. The transport
    cases carry the `CurlError` behind the failure: its `code`, and libcurl's `detail`.
    """

    case connection(CurlError)
    """The server couldn't be reached, such as when DNS resolution fails, the connection is refused, or the connection is dropped mid-transfer."""
    case timeout(CurlError)
    """The request took longer than the timeout specified in the session configuration."""
    case tls(CurlError)
    """A TLS/SSL failure, such as a failed handshake or certificate verification."""
    case too_many_redirects(CurlError)
    """The request exceeded the maximum number of redirects allowed by libcurl, indicating a potential redirect loop or misconfiguration."""
    case transport(CurlError)
    """Any other transport-level failure."""
    case libcurl(LibcurlError)
    """libcurl failed while the request was prepared or run, such as by rejecting an option or running out of memory."""
    case other(Error)
    """A failure outside libcurl, such as a body that cannot be serialized or a header that is not valid."""

    def __init__(out self, code: Result):
        """Constructs a `RequestError` from a libcurl result code, without libcurl's detail.

        Args:
            code: The libcurl result code from a failed transfer.
        """
        self = Self(transfer=CurlError(code))

    def __init__(out self, *, var transfer: CurlError):
        """Constructs a `RequestError` from a failed transfer, in the case its result code falls into.

        Args:
            transfer: The error the transfer ended with.
        """
        var code = transfer.code
        if code == Result.OPERATION_TIMEDOUT:
            self = .timeout(transfer^)
        elif code == Result.TOO_MANY_REDIRECTS:
            self = .too_many_redirects(transfer^)
        elif (
            code == Result.COULDNT_CONNECT
            or code == Result.COULDNT_RESOLVE_HOST
            or code == Result.COULDNT_RESOLVE_PROXY
            or code == Result.GOT_NOTHING
            or code == Result.SEND_ERROR
            or code == Result.RECV_ERROR
            or code == Result.PARTIAL_FILE
        ):
            self = .connection(transfer^)
        elif (
            code == Result.SSL_CONNECT_ERROR
            or code == Result.PEER_FAILED_VERIFICATION
            or code == Result.SSL_CERT_PROBLEM
            or code == Result.SSL_CACERT_BAD_FILE
        ):
            self = .tls(transfer^)
        else:
            self = .transport(transfer^)

    @implicit
    def __init__(out self, var e: LibcurlError):
        """Constructs a `RequestError` from a libcurl call that failed outside the transfer.

        A `CurlError` from a transfer goes to `RequestError(transfer=...)` instead.

        Args:
            e: The error.
        """
        self = .libcurl(e^)

    @implicit
    def __init__(out self, var e: EasyInitError):
        """Constructs a `RequestError` from a failure to create an easy handle.

        Args:
            e: The error.
        """
        self = .libcurl(e^)

    @implicit
    def __init__(out self, var e: MultiError):
        """Constructs a `RequestError` from a failed multi handle call.

        Args:
            e: The error.
        """
        self = .libcurl(e^)

    @implicit
    def __init__(out self, var e: ShareError):
        """Constructs a `RequestError` from a failed share handle call.

        Args:
            e: The error.
        """
        self = .libcurl(e^)

    @implicit
    def __init__(out self, var e: OutOfMemoryError):
        """Constructs a `RequestError` from a failed allocation.

        Args:
            e: The error.
        """
        self = .libcurl(e^)

    @implicit
    def __init__(out self, var e: InfoError):
        """Constructs a `RequestError` from a failure to read information about a transfer.

        Args:
            e: The error.
        """
        self = .libcurl(e^)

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
        """Writes a human-readable representation of the error, with what libcurl said about it.

        Args:
            writer: The writer to which the error will be written.
        """
        match self:
            case .connection(e):
                writer.write("ConnectionError: A Connection error occurred: ", e)
            case .timeout(e):
                writer.write("TimeoutError: The request exceeded its configured timeout: ", e)
            case .tls(e):
                writer.write("TLSError: A TLS/SSL error occurred: ", e)
            case .too_many_redirects(e):
                writer.write("TooManyRedirectsError: The request followed too many redirects: ", e)
            case .transport(e):
                writer.write("TransportError: A transport-level failure occurred: ", e)
            case .libcurl(e):
                writer.write("LibcurlError: ", e)
            case .other(e):
                writer.write(e)

    def to_error(self) -> Error:
        """Converts the `RequestError` into a low-level `Error` with the same message.

        Returns:
            An `Error` representing the underlying failure.
        """
        return Error(self)

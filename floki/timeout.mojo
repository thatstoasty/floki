"""The `Timeout` type used to configure timeouts for requests made by a `Session`."""


struct Timeout(Copyable, Equatable, Writable):
    """Granular timeout configuration for a request, expressed in seconds.

    Each field limits a different phase of the request lifecycle. A field set to
    `None` leaves that timeout unset, imposing no limit.

    A bare number can be passed wherever a `Timeout` is expected; it is treated
    as the total request timeout in seconds (e.g. `timeout=30`).
    """

    var connect: Optional[Float64]
    """Maximum time (seconds) allowed for the connection phase, or `None` for no limit."""
    var total: Optional[Float64]
    """Maximum time (seconds) allowed for the entire request, or `None` for no limit.

    For a streamed response, this ends when the response's headers arrive. Its body may take any time, with `idle`
    as the limit for each wait.
    """
    var idle: Optional[Float64]
    """Maximum time (seconds) to wait without any data arriving or being sent, or `None` for no limit.

    For a streamed response, the time between two reads does not count, so the caller can take its time. For requests
    that return the whole body at once, this is only checked about once a second, so they can take that much longer
    to fail. The time to connect does not count either: `connect` limits that.
    """

    def __init__(
        out self,
        *,
        connect: Optional[Float64] = None,
        total: Optional[Float64] = None,
        idle: Optional[Float64] = None,
    ):
        """Constructs a `Timeout` from individual phase limits.

        Args:
            connect: Maximum time (seconds) for the connection phase, or `None`.
            total: Maximum time (seconds) for the entire request, or `None`.
            idle: Maximum time (seconds) without any data, or `None`.
        """
        self.connect = connect
        self.total = total
        self.idle = idle

    @implicit
    def __init__(out self, total: Float64):
        """Constructs a `Timeout` limiting only the total request duration.

        Args:
            total: The maximum total request duration, in seconds.
        """
        self.connect = None
        self.total = total
        self.idle = None

    @implicit
    def __init__(out self, total: Int):
        """Constructs a `Timeout` limiting only the total request duration.

        Args:
            total: The maximum total request duration, in seconds.
        """
        self.connect = None
        self.total = Float64(total)
        self.idle = None

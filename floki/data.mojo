"""The `RequestData` union used to represent request bodies as either bytes or a file."""


union RequestData[origin: ImmOrigin](ImplicitlyCopyable):
    """A request body: either a span of bytes or a file to read from.

    Parameters:
        origin: The origin of the borrowed bytes or file handle.
    """

    case bytes(Span[Byte, Self.origin])
    """The bytes to send."""
    case file(Pointer[FileHandle, Self.origin])
    """The file whose contents are sent."""

    @implicit
    def __init__(out self, data: Span[Byte, Self.origin]):
        """Constructs a request body from a span of bytes.

        Args:
            data: The bytes to send.
        """
        self = .bytes(data)

    @implicit
    def __init__(out self, data: Pointer[FileHandle, Self.origin]):
        """Constructs a request body from a file.

        Args:
            data: A pointer to the file whose contents are sent.
        """
        self = .file(data)

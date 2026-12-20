"""Request bodies, as either bytes or a file: `RequestData` borrows one, and `RequestBody` owns one."""
from floki.callbacks import FileUpload
from std.memory import OwnedPointer


union RequestData[origin: ImmOrigin](ImplicitlyCopyable):
    """A borrowed request body: either a span of bytes or a file to read from.

    Parameters:
        origin: The origin of the borrowed bytes or file.
    """

    case bytes(Span[Byte, Self.origin])
    """The bytes to send."""
    case file(Pointer[FileUpload, Self.origin])
    """The file whose contents are sent."""

    @implicit
    def __init__(out self, data: Span[Byte, Self.origin]):
        """Constructs a request body from a span of bytes.

        Args:
            data: The bytes to send.
        """
        self = .bytes(data)

    @implicit
    def __init__(out self, data: Pointer[FileUpload, Self.origin]):
        """Constructs a request body from a file.

        Args:
            data: A pointer to the file whose contents are sent.
        """
        self = .file(data)

    def rewind(self) -> Bool:
        """Goes back to the start of the body, to send it again.

        Returns:
            True if it can be sent again, False if it is a file that cannot be rewound.
        """
        match self:
            case .bytes(_):
                return True
            case .file(upload):
                # SAFETY: only libcurl's callbacks use the upload too, and none runs between two transfers.
                return upload.unsafe_mut_cast[True]()[].seek(0)


union RequestBody(Movable):
    """An owned request body, for a request that goes on after the call that started it.

    The contents stay at the same address when this moves, so libcurl can keep pointing at them.
    """

    case bytes(List[Byte])
    """The bytes to send."""
    case file(OwnedPointer[FileUpload])
    """The file whose contents are sent."""

    @implicit
    def __init__(out self, var data: List[Byte]):
        """Constructs a request body from bytes.

        Args:
            data: The bytes to send.
        """
        self = .bytes(data^)

    @implicit
    def __init__(out self, var upload: FileUpload):
        """Constructs a request body from a file.

        Args:
            upload: The file whose contents are sent.
        """
        self = .file(OwnedPointer(upload^))

    def view(self) -> RequestData[ImmOrigin(origin_of(self))]:
        """Borrows the body.

        Returns:
            The same body, as `RequestData`.
        """
        # SAFETY: both casts only widen the origin from the contents to this value, which owns them.
        match self:
            case .bytes(data):
                return RequestData(Span(data).unsafe_origin_cast[ImmOrigin(origin_of(self))]())
            case .file(upload):
                return RequestData(Pointer(to=upload[]).unsafe_origin_cast[ImmOrigin(origin_of(self))]())

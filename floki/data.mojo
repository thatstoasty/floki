"""Request bodies, as either bytes or a file: `RequestData` borrows one, `RequestBody` owns one, and `Payload` is what
can be turned into either."""
import emberjson
from emberjson import Object
from floki.callbacks import FileUpload
from std.memory import OwnedPointer


union RequestData[origin: ImmOrigin](ImplicitlyCopyable, Payload):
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

    def unsafe_origin_cast[target: ImmOrigin](self) -> RequestData[target]:
        """Changes the origin the body is tied to.

        Parameters:
            target: The new origin.

        Returns:
            The same body.

        Safety:
            Whatever the body borrows must live as long as `target`.
        """
        match self:
            case .bytes(data):
                return RequestData(data.unsafe_origin_cast[target]())
            case .file(upload):
                return RequestData(upload.unsafe_origin_cast[target]())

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

    def content_type(self) -> Optional[StaticString]:
        """Returns the `Content-Type` to send, unless the request sets one.

        Returns:
            The media type, or `None` to send none.
        """
        return None

    def owned_body(self) raises -> RequestBody:
        """Copies the bytes, or duplicates the file so the copy can be sent on its own.

        Returns:
            The body.

        Raises:
            Error: If the file cannot be duplicated.
        """
        match self:
            case .bytes(data):
                return RequestBody(List[Byte](data))
            case .file(upload):
                return RequestBody(FileUpload(duplicate=upload[]))

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Returns this body as it is.

        Parameters:
            value_origin: The origin of this value.

        Args:
            storage: Not used.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        # SAFETY: what this borrows outlives this value, as a span's bytes outlive the span.
        return self.unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]()


union RequestBody:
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
        # SAFETY: both only widen the origin from the contents to this value, which owns them.
        match self:
            case .bytes(data):
                return RequestData(Span(data)).unsafe_origin_cast[ImmOrigin(origin_of(self))]()
            case .file(upload):
                return RequestData(Pointer(to=upload[])).unsafe_origin_cast[ImmOrigin(origin_of(self))]()


trait Payload:
    """A value that can be sent as a request's body.

    `Session` methods take their `data` as any type, and check for this trait when they are compiled.
    """

    def content_type(self) -> Optional[StaticString]:
        """Returns the `Content-Type` to send, unless the request sets one.

        Returns:
            The media type, or `None` to send none.
        """
        ...

    def owned_body(self) raises -> RequestBody:
        """Returns the body as a value of its own, for a request that may outlive this one.

        Returns:
            The body.

        Raises:
            Error: If the body cannot be produced.
        """
        ...

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Returns the body, borrowed from this value or kept in `storage`.

        A type whose bytes can be sent as they are borrows them. Others produce the body with `owned_body`, and keep
        it in `storage`.

        Parameters:
            value_origin: The origin of this value.

        Args:
            storage: Where to keep a body that has to be produced.

        Returns:
            The body, which may borrow from this value and from `storage`.

        Raises:
            Error: If the body cannot be produced.
        """
        ...


__extension Span(Payload):
    def content_type(self) -> Optional[StaticString]:
        """Returns no media type: the request's headers say what the bytes are.

        Returns:
            `None`.
        """
        return None

    def owned_body(self) raises -> RequestBody:
        """Copies the bytes.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        comptime assert Self.T == Byte, "only a span of bytes can be sent as a request body"
        return RequestBody(List[Byte](rebind[Span[Byte, Self.origin]](self)))

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Borrows the bytes, which are sent as they are.

        Parameters:
            value_origin: The origin of the span value.

        Args:
            storage: Not used.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        comptime assert Self.T == Byte, "only a span of bytes can be sent as a request body"
        var bytes: Span[Byte, ImmOrigin(Self.origin)] = rebind[Span[Byte, Self.origin]](self)
        # SAFETY: the bytes outlive the span that points at them.
        return RequestData(bytes.unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]())


__extension List(Payload):
    # An extension cannot conform for one element type only, so this covers every list: bytes are sent as they are,
    # and any other list as the JSON it would be without this.

    def content_type(self) -> Optional[StaticString]:
        """Returns no media type for bytes, as the request's headers say what they are, and that of JSON otherwise.

        Returns:
            `None` for a list of bytes, or `application/json`.
        """
        comptime if Self.T == Byte:
            return None
        else:
            return StaticString("application/json")

    def owned_body(self) raises -> RequestBody:
        """Copies the bytes, or serializes a list of anything else.

        Returns:
            The body.

        Raises:
            Error: If the list cannot be serialized.
        """
        comptime if Self.T == Byte:
            return RequestBody(rebind[List[Byte]](self).copy())
        else:
            try:
                return RequestBody(List[Byte](emberjson.to_json(self).as_bytes()))
            except e:
                raise Error("Failed to serialize data to JSON: ", e)

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Borrows the bytes, or serializes a list of anything else and keeps the result in `storage`.

        Parameters:
            value_origin: The origin of this value.

        Args:
            storage: Where to keep the body of a list that is not bytes.

        Returns:
            The body.

        Raises:
            Error: If the list cannot be serialized.
        """
        comptime if Self.T == Byte:
            # SAFETY: the bytes belong to this value, whose origin the returned one includes.
            return RequestData(Span(rebind[List[Byte]](self))).unsafe_origin_cast[
                ImmOrigin(origin_of(value_origin, storage))
            ]()
        else:
            storage = self.owned_body()
            # SAFETY: the body is kept in `storage`, which the returned origin includes.
            return storage.view().unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]()


__extension NoneType(Payload):
    def content_type(self) -> Optional[StaticString]:
        """Returns no media type, as there is no body.

        Returns:
            `None`.
        """
        return None

    def owned_body(self) raises -> RequestBody:
        """Returns an empty body.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        return RequestBody(List[Byte]())

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Returns an empty body, kept in `storage`.

        Parameters:
            value_origin: The origin of this value.

        Args:
            storage: Where to keep the body.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        storage = self.owned_body()
        # SAFETY: the body is kept in `storage`, which the returned origin includes.
        return storage.view().unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]()


__extension String(Payload):
    def content_type(self) -> Optional[StaticString]:
        """Returns no media type: the request's headers say what the text is.

        Returns:
            `None`.
        """
        return None

    def owned_body(self) raises -> RequestBody:
        """Copies the string's bytes.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        return RequestBody(List[Byte](self.as_bytes()))

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Borrows the string's bytes, which are sent as they are.

        Parameters:
            value_origin: The origin of the string.

        Args:
            storage: Not used.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        var bytes = self.as_bytes()
        # SAFETY: only widens the origin from the string's bytes to the string and `storage`.
        return RequestData(bytes.unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]())


__extension StringSpan(Payload):
    def content_type(self) -> Optional[StaticString]:
        """Returns no media type: the request's headers say what the text is.

        Returns:
            `None`.
        """
        return None

    def owned_body(self) raises -> RequestBody:
        """Copies the text's bytes.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        return RequestBody(List[Byte](self.as_bytes()))

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Borrows the text's bytes, which are sent as they are.

        Parameters:
            value_origin: The origin of the span value.

        Args:
            storage: Not used.

        Returns:
            The body.

        Raises:
            Error: Never.
        """
        var bytes: Span[Byte, ImmOrigin(Self.origin)] = self.as_bytes()
        # SAFETY: the bytes outlive the span that points at them.
        return RequestData(bytes.unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]())


__extension FileHandle(Payload):
    def content_type(self) -> Optional[StaticString]:
        """Returns no media type: the request's headers say what the bytes are.

        Returns:
            `None`.
        """
        return None

    def owned_body(self) raises -> RequestBody:
        """Prepares the file for sending from its current position.

        Returns:
            The body, which does not need this file to stay open.

        Raises:
            Error: If the file is not open, or too many files are.
        """
        return RequestBody(FileUpload(self))

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Produces the body and keeps it in `storage`.

        Parameters:
            value_origin: The origin of this value.

        Args:
            storage: Where to keep the body.

        Returns:
            The body, borrowed from `storage`.

        Raises:
            Error: If the body cannot be produced.
        """
        storage = self.owned_body()
        # SAFETY: the body is kept in `storage`, which the returned origin includes.
        return storage.view().unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]()


__extension Object(Payload):
    def content_type(self) -> Optional[StaticString]:
        """Returns the media type of JSON.

        Returns:
            `application/json`.
        """
        return StaticString("application/json")

    def owned_body(self) raises -> RequestBody:
        """Serializes the object.

        Returns:
            The body.

        Raises:
            Error: If the object cannot be serialized.
        """
        try:
            return RequestBody(List[Byte](emberjson.to_json(self).as_bytes()))
        except e:
            raise Error("Failed to serialize data to JSON: ", e)

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        """Serializes the object and keeps the result in `storage`.

        Parameters:
            value_origin: The origin of this value.

        Args:
            storage: Where to keep the body.

        Returns:
            The body, borrowed from `storage`.

        Raises:
            Error: If the object cannot be serialized.
        """
        storage = self.owned_body()
        # SAFETY: the body is kept in `storage`, which the returned origin includes.
        return storage.view().unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]()

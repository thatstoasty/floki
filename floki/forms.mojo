"""The `FormData` type used to represent `application/x-www-form-urlencoded` request bodies."""
from floki.data import Payload, RequestBody, RequestData
from floki.encoding import urlencode


@fieldwise_init
struct FormData(Movable, Payload):
    """Represents `application/x-www-form-urlencoded` form data for a request body.

    Wrapping a `Dict[String, String]` in `FormData` (rather than accepting a bare
    dictionary) keeps it unambiguous from the JSON `data={...}` overloads, which take
    an `emberjson.Object`.
    """

    var fields: Dict[String, String]
    """The form fields to encode into the request body."""

    def encode(self) -> String:
        """Encodes the form fields as `application/x-www-form-urlencoded` data.

        Returns:
            The encoded form body, e.g. `key1=value1&key2=value2`.
        """
        return urlencode(self.fields)

    def content_type(self) -> Optional[StaticString]:
        """Returns the media type of form data.

        Returns:
            `application/x-www-form-urlencoded`.
        """
        return StaticString("application/x-www-form-urlencoded")

    def owned_body(self) raises -> RequestBody:
        """Encodes the form fields.

        Returns:
            The encoded fields.

        Raises:
            Error: Never.
        """
        return RequestBody(List[Byte](self.encode().as_bytes()))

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

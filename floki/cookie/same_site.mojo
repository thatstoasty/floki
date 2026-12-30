"""The `SameSite` type representing the `SameSite` attribute of a cookie."""


enum SameSite(Equatable, ImplicitlyCopyable, Writable):
    """Represents the SameSite attribute of an HTTP cookie, which controls when cookies are sent with cross-site requests.
    """

    case none
    """The cookie will be sent in all contexts, i.e. in responses to both first-party and cross-origin requests. If SameSite=None is used, the cookie Secure attribute must also be set (i.e. the cookie is only sent over secure connections)."""
    case lax
    """The cookie is not sent on normal cross-site subrequests (for example to load images or frames into a third party site), but is sent when a user is navigating to the origin site (i.e. when following a link). This is the default value when SameSite isn't specified."""
    case strict
    """The cookie is only sent in a first-party context and not with requests initiated by third party websites."""

    def __init__(out self, text: StringSpan) raises:
        """Constructs a SameSite from its string representation.

        Args:
            text: The string value ("none", "lax", or "strict").

        Raises:
            Error: If the string does not match a known SameSite value.
        """
        if text == "none":
            self = .none
        elif text == "lax":
            self = .lax
        elif text == "strict":
            self = .strict
        else:
            raise Error("Invalid SameSite value: ", text)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the SameSite policy name to a writer.

        Args:
            writer: The writer to which the policy name will be written.
        """
        match self:
            case .none:
                writer.write("none")
            case .lax:
                writer.write("lax")
            case .strict:
                writer.write("strict")

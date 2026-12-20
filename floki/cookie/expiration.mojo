"""The `Expiration` type used to represent a cookie's session or datetime expiry."""
from mojo_datetime import TZ_UTC, DateTime, SITimeUnit, TimeDelta, TimeZone
from mojo_datetime.calendar import UTCFastCal


comptime HTTP_DATE_FORMAT = "%a, %d %b %Y %H:%M:%S GMT"
"""The date format used for the `Expires` attribute of cookies, following the HTTP-date format specified in RFC 7231."""


union Expiration(Copyable, Defaultable, Equatable, Writable):
    """Represents the expiration setting for a cookie, which can be either session-scoped (no explicit expiry) or a specific datetime.
    Provides methods for constructing, comparing, and formatting expiration values.
    """

    case session()
    """The cookie has no explicit expiry and lasts for the session."""
    case datetime(DateTime[TZ_UTC, UTCFastCal])
    """The cookie expires at a specific datetime."""

    def __init__(out self):
        """Constructs a session-scoped Expiration (no explicit expiry)."""
        self = .session()

    def __init__(out self, time: DateTime[TZ_UTC, UTCFastCal]):
        """Constructs an Expiration with a specific datetime.

        Args:
            time: The expiration datetime.
        """
        self = .datetime(time)

    def __init__(out self, text: StringSpan) raises:
        """Constructs an Expiration by parsing an HTTP date string.

        Args:
            text: The string representation of the expiration date, or "0" for session-scoped.

        Raises:
            Error: If the string cannot be parsed as a valid date.
        """
        if text == "0":
            self = .session()
        else:
            self = .datetime(DateTime[TZ_UTC, UTCFastCal].parse[fmt_str=HTTP_DATE_FORMAT](text))

    @staticmethod
    def from_libcurl_expires(text: StringSpan) raises -> Self:
        """Constructs an Expiration from libcurl's cookie-list expires field.

        Args:
            text: The libcurl cookie-list expiration value, either "0" for a session cookie or a Unix
                timestamp in seconds.

        Returns:
            An Expiration parsed from the libcurl expires value.

        Raises:
            Error: If the timestamp cannot be parsed into a valid date.
        """
        var expires_timestamp = atol(text)
        if expires_timestamp == 0:
            return Self()
        return Self(DateTime.from_unix_epoch(TimeDelta(expires_timestamp)))

    @staticmethod
    def invalidate() -> Self:
        """Creates an Expiration set to the Unix epoch, effectively invalidating the cookie.

        Returns:
            An Expiration representing January 1, 1970.
        """
        return .datetime(DateTime[TZ_UTC, UTCFastCal](1970, 1, 1, 0, 0, 0, 0))

    def is_session(self) -> Bool:
        """Checks if this is a session-scoped expiration (no explicit expiry).

        Returns:
            True if the expiration is session-scoped.
        """
        if case .session() = self:
            return True
        return False

    def is_datetime(self) -> Bool:
        """Checks if this expiration has an explicit datetime.

        Returns:
            True if the expiration is set to a specific datetime.
        """
        return not self.is_session()

    def http_date_timestamp(self) -> Optional[String]:
        """Formats the expiration datetime as an HTTP date string.

        Returns:
            The formatted date string, or None if no datetime is set.
        """
        match self:
            case .session():
                return None
            case .datetime(time):
                var result = String()
                time.write_to[HTTP_DATE_FORMAT](result)
                return result^

    def __eq__(self, other: Self) -> Bool:
        """Compares two Expiration instances for equality.

        Args:
            other: The Expiration to compare with.

        Returns:
            True if both instances represent the same expiration.
        """
        match self:
            case .session():
                return other.is_session()
            case .datetime(time):
                if case .datetime(other_time) = other:
                    return time == other_time
                return False

    def write_to(self, mut writer: Some[Writer]):
        """Writes the expiration to a writer: "session", or the datetime as an HTTP date.

        Args:
            writer: The writer to which the expiration will be written.
        """
        match self:
            case .session():
                writer.write("session")
            case .datetime(time):
                time.write_to[HTTP_DATE_FORMAT](writer)

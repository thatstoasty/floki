"""The `DateTime` type used for cookie expiry: a UTC date and time with second resolution."""
from std.ffi import external_call


comptime _WEEKDAYS = "ThuFriSatSunMonTueWed"
"""Weekday names, starting from the weekday of the Unix epoch."""
comptime _MONTHS = "JanFebMarAprMayJunJulAugSepOctNovDec"
comptime _SECONDS_PER_DAY = 86400
comptime _MAX_UNIX_TIMESTAMP = 253402300799
"""9999-12-31 23:59:59, the last time an HTTP date can represent."""
comptime _HTTP_DATE_LENGTH = 29
"""The length of an HTTP date, such as `Tue, 14 Nov 2023 22:13:20 GMT`."""

# The date conversions count years from March 1st, which puts the leap day at the end of the year, and
# group them into 400-year eras, which all have the same number of days.
# See https://howardhinnant.github.io/date_algorithms.html.
comptime _DAYS_PER_ERA = 146097
comptime _EPOCH_DAYS = 719468
"""Days from 0000-03-01 to the Unix epoch."""


struct DateTime(Comparable, ImplicitlyCopyable, Writable):
    """A UTC date and time with second resolution, from 1970-01-01 00:00:00 to 9999-12-31 23:59:59."""

    var year: Int
    """The year."""
    var month: Int
    """The month, from 1 to 12."""
    var day: Int
    """The day of the month, from 1 to 31."""
    var hour: Int
    """The hour, from 0 to 23."""
    var minute: Int
    """The minute, from 0 to 59."""
    var second: Int
    """The second, from 0 to 59."""

    def __init__(out self, year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0):
        """Constructs a DateTime from its components, which must form a valid date and time.

        Args:
            year: The year.
            month: The month, from 1 to 12.
            day: The day of the month, from 1 to 31.
            hour: The hour, from 0 to 23.
            minute: The minute, from 0 to 59.
            second: The second, from 0 to 59.
        """
        self.year = year
        self.month = month
        self.day = day
        self.hour = hour
        self.minute = minute
        self.second = second

    @staticmethod
    def from_unix_timestamp(timestamp: Int) -> Self:
        """Constructs a DateTime from a Unix timestamp.

        Args:
            timestamp: Seconds since the Unix epoch. Values outside the supported range are clamped to it.

        Returns:
            The date and time of the timestamp.
        """
        var clamped = max(0, min(timestamp, _MAX_UNIX_TIMESTAMP))
        var days = clamped // _SECONDS_PER_DAY + _EPOCH_DAYS
        var seconds = clamped % _SECONDS_PER_DAY

        var era = days // _DAYS_PER_ERA
        var day_of_era = days % _DAYS_PER_ERA
        var year_of_era = (day_of_era - day_of_era // 1460 + day_of_era // 36524 - day_of_era // 146096) // 365
        var day_of_year = day_of_era - (365 * year_of_era + year_of_era // 4 - year_of_era // 100)
        var months_since_march = (5 * day_of_year + 2) // 153
        var month = months_since_march + 3 if months_since_march < 10 else months_since_march - 9
        return Self(
            year=era * 400 + year_of_era + (1 if month <= 2 else 0),
            month=month,
            day=day_of_year - (153 * months_since_march + 2) // 5 + 1,
            hour=seconds // 3600,
            minute=seconds % 3600 // 60,
            second=seconds % 60,
        )

    @staticmethod
    def now() -> Self:
        """Returns the current time.

        Returns:
            The current time in UTC.
        """
        # `time(NULL)`. `time_t` is 64 bits wide on every platform floki supports.
        return Self.from_unix_timestamp(external_call["time", Int](Int(0)))

    @staticmethod
    def parse_http_date(text: StringSpan) raises -> Self:
        """Parses an HTTP date, such as `Tue, 14 Nov 2023 22:13:20 GMT`.

        The older cookie style with dashes in the date, `Tue, 14-Nov-2023 22:13:20 GMT`, is accepted too.
        The weekday is not checked against the date.

        Args:
            text: The text to parse.

        Returns:
            The parsed date and time.

        Raises:
            Error: If the text is not an HTTP date, or the date does not exist or is outside the supported range.
        """
        var bytes = text.as_bytes()
        if len(bytes) != _HTTP_DATE_LENGTH:
            raise Error(t"Invalid HTTP date: '{text}'")

        # `d` stands for a digit, `-` for a space or a dash, and `?` for a name, which is checked elsewhere or ignored.
        var pattern = "???, dd-???-dddd dd:dd:dd GMT".as_bytes()
        for i in range(_HTTP_DATE_LENGTH):
            var byte = bytes[i]
            var expected = pattern[i]
            var matches: Bool
            if expected == Byte(ord("?")):
                matches = True
            elif expected == Byte(ord("d")):
                matches = Byte(ord("0")) <= byte <= Byte(ord("9"))
            elif expected == Byte(ord("-")):
                matches = byte == Byte(ord(" ")) or byte == Byte(ord("-"))
            else:
                matches = byte == expected
            if not matches:
                raise Error(t"Invalid HTTP date: '{text}'")

        def number(start: Int, end: Int) {imm bytes} -> Int:
            var result = 0
            for i in range(start, end):
                result = result * 10 + Int(bytes[i]) - ord("0")
            return result

        var month = 0
        var months = _MONTHS.as_bytes()
        for i in range(12):
            if bytes[8] == months[i * 3] and bytes[9] == months[i * 3 + 1] and bytes[10] == months[i * 3 + 2]:
                month = i + 1

        var result = Self(number(12, 16), month, number(5, 7), number(17, 19), number(20, 22), number(23, 25))
        # A component that is out of range, such as February 31st, comes back different.
        if month == 0 or Self.from_unix_timestamp(result.unix_timestamp()) != result:
            raise Error(t"Invalid HTTP date: '{text}'")
        return result

    def unix_timestamp(self) -> Int:
        """Converts to a Unix timestamp.

        Returns:
            Seconds since the Unix epoch.
        """
        var year = self.year - (1 if self.month <= 2 else 0)
        var year_of_era = year % 400
        var months_since_march = self.month - 3 if self.month > 2 else self.month + 9
        var day_of_year = (153 * months_since_march + 2) // 5 + self.day - 1
        var day_of_era = year_of_era * 365 + year_of_era // 4 - year_of_era // 100 + day_of_year
        var days = year // 400 * _DAYS_PER_ERA + day_of_era - _EPOCH_DAYS
        return days * _SECONDS_PER_DAY + self.hour * 3600 + self.minute * 60 + self.second

    def __eq__(self, other: Self) -> Bool:
        """Compares two DateTime instances for equality.

        Args:
            other: The DateTime to compare with.

        Returns:
            True if both are the same date and time.
        """
        return (
            self.year == other.year
            and self.month == other.month
            and self.day == other.day
            and self.hour == other.hour
            and self.minute == other.minute
            and self.second == other.second
        )

    def __lt__(self, other: Self) -> Bool:
        """Checks if this DateTime is earlier than another.

        Args:
            other: The DateTime to compare with.

        Returns:
            True if this DateTime is earlier than `other`.
        """
        return self.unix_timestamp() < other.unix_timestamp()

    def write_to(self, mut writer: Some[Writer]):
        """Writes the DateTime as an HTTP date, such as `Tue, 14 Nov 2023 22:13:20 GMT`.

        Args:
            writer: The writer to which the DateTime will be written.
        """
        var weekday = self.unix_timestamp() // _SECONDS_PER_DAY % 7 * 3
        var month = (self.month - 1) * 3
        writer.write(_WEEKDAYS[byte = weekday : weekday + 3], ", ")
        _write_padded(writer, self.day)
        writer.write(" ", _MONTHS[byte = month : month + 3], " ", self.year, " ")
        _write_padded(writer, self.hour)
        writer.write(":")
        _write_padded(writer, self.minute)
        writer.write(":")
        _write_padded(writer, self.second)
        writer.write(" GMT")


def _write_padded(mut writer: Some[Writer], value: Int):
    """Writes a number with at least two digits."""
    if value < 10:
        writer.write("0")
    writer.write(value)

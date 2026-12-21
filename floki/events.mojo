"""Splits a streamed body into lines, and parses server-sent events."""


comptime _LF = Byte(10)
comptime _CR = Byte(13)


@fieldwise_init
struct ServerSentEvent(Copyable, Equatable, Writable):
    """One event of a `text/event-stream` response."""

    var event: String
    """The event's type, or `message` if the server did not name one."""
    var data: String
    """The event's data. Several lines of data are joined with a line feed."""
    var id: String
    """The ID of the last event that had one, for a `Last-Event-ID` header, or an empty string."""
    var retry: Optional[Int]
    """How long the server asks to wait before connecting again, in milliseconds, if this event says so."""


struct _LineBuffer(Movable, Sized):
    """Holds received data until it is returned, as a whole or line by line."""

    var _data: List[Byte]
    """The data. What comes before `_start` has been returned already."""
    var _start: Int
    """Where the data that was not returned yet begins."""
    var _scanned: Int
    """Where to look for the next line ending: there is none between `_start` and here."""
    var _skip_line_feed: Bool
    """Whether the last line ended with a carriage return, so that a line feed right after it belongs to it."""

    def __init__(out self):
        self._data = List[Byte]()
        self._start = 0
        self._scanned = 0
        self._skip_line_feed = False

    def __len__(self) -> Int:
        return len(self._data) - self._start

    def as_bytes(self) -> Span[Byte, origin_of(self._data)._get_owned_interior["element"]]:
        """Returns a view of the data that was not returned yet."""
        return Span(self._data)[self._start :]

    def push(mut self, var data: List[Byte]):
        """Adds received data."""
        if not data:
            return

        if len(self) == 0:
            self._data = data^
            self._start = 0
            self._scanned = 0
        else:
            if self._start > 0:
                # Drop what was returned, so the buffer does not keep growing.
                var rest = List[Byte](self.as_bytes())
                self._data = rest^
                self._scanned -= self._start
                self._start = 0
            self._data.extend(data^)

        if self._skip_line_feed:
            self._skip_line_feed = False
            if self._data[self._start] == _LF:
                self._start += 1
                self._scanned = self._start

    def take(mut self) -> List[Byte]:
        """Returns all data that was not returned yet."""
        var data = List[Byte]()
        if self._start == 0:
            swap(data, self._data)
        else:
            data.extend(self.as_bytes())
            self._data.clear()

        self._start = 0
        self._scanned = 0
        return data^

    def next_line(mut self) -> Optional[String]:
        """Returns the next line without its ending, or `None` if no complete line has been received."""
        var end = self._scanned
        while end < len(self._data) and self._data[end] != _LF and self._data[end] != _CR:
            end += 1

        if end == len(self._data):
            self._scanned = end
            return None

        var line = String(from_utf8_lossy=self._data[self._start : end])
        self._start = end + 1
        if self._data[end] == _CR:
            # Return the line now rather than wait to see whether a line feed follows.
            if self._start == len(self._data):
                self._skip_line_feed = True
            elif self._data[self._start] == _LF:
                self._start += 1

        self._scanned = self._start
        return line^

    def take_last_line(mut self) -> Optional[String]:
        """Returns what follows the last line ending, or `None` if nothing does."""
        if len(self) == 0:
            return None

        return String(from_utf8_lossy=self.take())


struct _EventParser(Defaultable):
    """Puts events together from lines, as the HTML standard describes."""

    var _event: String
    """The type of the event being received."""
    var _data: String
    """The data of the event being received."""
    var _has_data: Bool
    """Whether the event being received has a `data` field, which may be empty."""
    var _id: String
    """The last ID received."""
    var _retry: Optional[Int]
    """The `retry` field of the event being received."""
    var _at_start: Bool
    """Whether no line has been received, so the next one may start with a byte order mark."""

    def __init__(out self):
        self._event = ""
        self._data = ""
        self._has_data = False
        self._id = ""
        self._retry = None
        self._at_start = True

    def feed(mut self, line: String) -> Optional[ServerSentEvent]:
        """Takes the next line, and returns an event if the line ends one."""
        var text = line.removeprefix("\ufeff") if self._at_start else StringSpan(line)
        self._at_start = False
        if not text:
            return self._finish()

        var colon = text.find(":").or_else(text.byte_length())
        var name = text[byte=0:colon]
        # One space after the colon is not part of the value.
        var value = text[byte = min(colon + 1, text.byte_length()) :].removeprefix(" ")
        if name == "data":
            if self._has_data:
                self._data += "\n"
            self._data += value
            self._has_data = True
        elif name == "event":
            self._event = String(value)
        elif name == "id":
            if "\0" not in value:
                self._id = String(value)
        elif name == "retry":
            if value and _all_digits(value):
                try:
                    self._retry = Int(value)
                except:
                    pass  # Too large to mean anything.
        # Anything else is unknown, or a comment, whose name is empty.

        return None

    def _finish(mut self) -> Optional[ServerSentEvent]:
        """Returns the event received so far, if it has data, and starts the next one."""
        var event: Optional[ServerSentEvent] = None
        if self._has_data:
            event = ServerSentEvent(
                event=self._event if self._event else "message",
                data=self._data,
                id=self._id,
                retry=self._retry
            )
            self._retry = None

        # `retry` applies to the whole stream, so without data it is kept for the next event.
        self._event = ""
        self._data = ""
        self._has_data = False
        return event^

comptime _0 = Byte(48)
comptime _9 = Byte(57)


def _all_digits(text: StringSpan) -> Bool:
    """Returns whether the text has only ASCII digits."""
    for b in text.as_bytes():
        if b < _0 or b > _9:
            return False
    return True

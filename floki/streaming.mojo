"""The `StreamingResponse` type, whose body is read piece by piece as it arrives."""
from floki.body import Body
from floki.callbacks import is_connected
from floki.cookie.cookie_jar import CookieJar
from floki.data import RequestBody
from floki.errors import RequestError
from floki.events import ServerSentEvent, _EventParser, _LineBuffer
from floki.headers import Headers
from floki.http import Protocol, Status
from floki.response import HTTPError, _error_snippet, _response_headers
from mojo_curl.callbacks import TransferHandler, TransferProgress
from mojo_curl.curl.functions import curl_easy_getinfo
from mojo_curl.curl.types import CURL
from mojo_curl.easy import Easy
from mojo_curl.error import CurlError
from mojo_curl.info import Info
from mojo_curl.list import CurlList
from mojo_curl.multi import FinishedTransfer, Multi, MultiError, TransferId
from mojo_curl.result import Result
from std.ffi import c_char
from std.pathlib import Path
from std.time import perf_counter_ns


comptime _MAX_POLL_MS = 1000
"""The longest single wait. libcurl also ends a wait early for its own timeouts."""
comptime _SNIPPET_SIZE = 512
"""How much of an error's body `raise_for_status` reads."""
comptime _SNIPPET_NANOSECONDS = 1_000_000_000
"""How long `raise_for_status` waits for that, in total."""


struct _ResponseHandler(TransferHandler):
    """Collects what libcurl receives until the next read, and notices when the final headers are in."""

    comptime wants_header = True
    comptime wants_progress = True

    var request_body: RequestBody
    """The request's body. libcurl points at its contents, and may still be sending it while the response is read."""
    var received: List[Byte]
    """The response data that has not been read yet."""
    var follow_redirects: Bool
    """Whether libcurl follows redirects, so that their headers are not the final ones."""
    var headers_complete: Bool
    """Whether the headers of the final response are in."""
    var last_activity: Int
    """When data last moved in either direction, in `perf_counter_ns` time."""
    var _status: Int
    """The status code of the headers being received."""
    var _has_location: Bool
    """Whether the headers being received have a `Location`."""
    var _uploaded: Int
    """How much of the request's body was sent at the last progress report."""

    def __init__(out self, var request_body: RequestBody, follow_redirects: Bool):
        self.request_body = request_body^
        self.received = List[Byte]()
        self.follow_redirects = follow_redirects
        self.headers_complete = False
        self.last_activity = Int(perf_counter_ns())
        self._status = 0
        self._has_location = False
        self._uploaded = 0

    def restart(mut self):
        """Forgets the response, to send the request again."""
        self.received.clear()
        self.headers_complete = False
        self.last_activity = Int(perf_counter_ns())
        self._uploaded = 0

    def on_body(mut self, chunk: Span[UInt8, _]) raises:
        self.received.extend(chunk)
        self.last_activity = Int(perf_counter_ns())

    def on_header(mut self, line: Span[UInt8, _]) raises:
        self.last_activity = Int(perf_counter_ns())
        if self.headers_complete:
            return  # Trailers, which follow the body.

        var text = String(from_utf8_lossy=line)
        if text.startswith("HTTP/"):
            # Each response starts over: there can be several, such as `100 Continue` or a redirect.
            self._has_location = False
            self._status = 0
            var parts = text.split()
            if len(parts) > 1:
                self._status = Int(parts[1])
        elif not text.strip():
            var followed = self.follow_redirects and self._has_location and 300 <= self._status < 400
            self.headers_complete = self._status >= 200 and not followed
        elif text.lower().startswith("location:"):
            self._has_location = Bool(text[byte=9:].strip())

    def on_progress(mut self, progress: TransferProgress) raises:
        if Int(progress.uploaded) != self._uploaded:
            self._uploaded = Int(progress.uploaded)
            self.last_activity = Int(perf_counter_ns())


struct _Transfer:
    """One running request. Data only moves during calls to it, so an unread body stays on the server."""

    var multi: Multi[_ResponseHandler]
    """Runs the transfer."""
    var id: TransferId
    """The transfer's ID in `multi`."""
    var handle: CURL
    """The libcurl handle, which either `multi` or `finished` keeps open."""
    var finished: Optional[FinishedTransfer[_ResponseHandler]]
    """The transfer once it has ended."""
    var failure: Optional[CurlError]
    """Why this side gave up on the transfer, if it did."""

    def __init__(out self, var easy: Easy, var handler: _ResponseHandler) raises RequestError:
        """Starts a transfer.

        Args:
            easy: The configured handle.
            handler: The handler that receives the response.

        Raises:
            RequestError: `.libcurl` if libcurl cannot create the multi handle, or add the transfer to it.
        """
        try:
            self.multi = Multi[_ResponseHandler]()
        except e:
            raise RequestError(e^)
        self.handle = easy.inner.easy
        try:
            self.id = self.multi.add(easy^, handler^)
        except e:
            raise RequestError(e^)
        self.finished = None
        self.failure = None

    def restart(mut self) raises MultiError:
        """Sends the request again, dropping what was received."""
        var easy: Easy
        var handler: _ResponseHandler
        if self.finished:
            easy, handler = self.finished.take().into_parts()
            self.finished = None
        else:
            var cancelled = self.multi.cancel(self.id)
            easy, handler = cancelled.take().into_parts()

        handler.restart()
        self.failure = None
        self.id = self.multi.add(easy^, handler^)

    def handler(mut self) -> ref[self] _ResponseHandler:
        """Returns the handler, wherever it is."""
        if self.finished:
            # SAFETY: the handler is part of this value either way, and the caller borrows all of it.
            return Pointer(to=self.finished.value().handler).unsafe_origin_cast[origin_of(self)]()[]

        return self.multi.handler(self.id).value()[]

    def ended(self) -> Bool:
        """Returns whether no more data will arrive."""
        return Bool(self.finished) or Bool(self.failure)

    def drained(mut self) -> Bool:
        """Returns whether the transfer has ended and all its data was taken."""
        return self.ended() and not self.handler().received

    def take_received(mut self) -> List[Byte]:
        """Returns the data received since the last call."""
        var data = List[Byte]()
        swap(data, self.handler().received)
        return data^

    def result(self) -> Optional[RequestError]:
        """Returns why the transfer failed, or `None` if it succeeded or is still running."""
        if case .some(e) = self.failure:
            return RequestError(transfer=e.copy())

        if self.finished:
            if case .some(error) = self.finished.value().error:
                match error:
                    case .curl(e):
                        return RequestError(transfer=e.copy())
                    case .callback(e):
                        # One of floki's own callbacks failed, such as on a status line that is not valid.
                        return RequestError(e.copy())

        return None

    def step(mut self, idle_timeout: Optional[Float64], deadline: Optional[Int]) raises MultiError:
        """Moves the transfer forward, waiting for data if there is none yet.

        This returns at least once every `_MAX_POLL_MS`, with or without new data.

        Args:
            idle_timeout: The longest time without any data before giving up, in seconds.
            deadline: When to stop waiting, in `perf_counter_ns` time. The transfer goes on.
        """
        if self.ended():
            return
        elif self._advance():
            return

        var now = perf_counter_ns()
        var wait = _MAX_POLL_MS
        if case .some(seconds) = idle_timeout:
            var remaining = self.handler().last_activity + Int(seconds * 1e9) - now
            if remaining <= 0:
                if self._is_connected():
                    self.time_out(String(t"No data arrived for {seconds} seconds"))
                    return
                # The time to connect has a limit of its own.
                self.handler().last_activity = now
                remaining = Int(seconds * 1e9)
            wait = min(wait, remaining // 1_000_000 + 1)

        if case .some(time) = deadline:
            wait = min(wait, max(time - now, 0) // 1_000_000 + 1)

        _ = self.multi.poll(wait)
        _ = self._advance()

    def _advance(mut self) raises MultiError -> Bool:
        """Does what is possible without waiting. Returns whether there is something new to look at."""
        var had_headers = self.handler().headers_complete
        _ = self.multi.perform()
        var next = self.multi.next_finished()
        if next:
            self.finished = next.take()
            return True

        return len(self.handler().received) > 0 or self.handler().headers_complete != had_headers

    def time_out(mut self, var reason: String):
        """Gives up on the transfer because it took too long.

        Args:
            reason: Which limit it went over, which the `RequestError.timeout` reports.
        """
        self.failure = CurlError(Result.OPERATION_TIMEDOUT, reason^)

    def _is_connected(self) -> Bool:
        """Returns whether the request was about to be sent, or later."""
        return is_connected(self.handle)

    def _await_headers(
        mut self,
        total_timeout: Optional[Float64],
        idle_timeout: Optional[Float64],
    ) raises MultiError:
        """Runs a transfer until the final response's headers are in, it fails, or it takes too long.

        Args:
            total_timeout: The total timeout limit for the transfer.
            idle_timeout: The idling timeout limit for the transfer.

        Raises:
            MultiError: If libcurl cannot run it.
        """
        var deadline: Optional[Int] = None
        if case .some(total) = total_timeout:
            if total > 0:  # 0 means no limit, as for other requests.
                deadline = perf_counter_ns() + Int(total * 1e9)

        while not self.handler().headers_complete and not self.ended():
            self.step(idle_timeout, deadline)
            if case .some(time) = deadline:
                if perf_counter_ns() >= time and not self.handler().headers_complete and not self.ended():
                    self.time_out(String(t"The headers did not arrive within {total_timeout.value()} seconds"))


def _info_text(handle: CURL, info: Info) -> String:
    """Reads text about a transfer that may still be running.

    Args:
        handle: The transfer's handle.
        info: What to read.

    Returns:
        The text, or an empty string if there is none.
    """
    var text: Optional[MutPointer[c_char, MutUntrackedOrigin]] = None
    if curl_easy_getinfo(handle, info.value, Pointer(to=text)) != 0:
        return ""

    guard case .some(pointer) = text else:
        return ""

    return String(unsafe_from_utf8_ptr=pointer)


def _cookies(handle: CURL) raises -> CookieJar:
    """Reads all cookies libcurl knows.

    Args:
        handle: The handle of a transfer that may still be running.

    Returns:
        The cookies.

    Raises:
        Error: If a cookie cannot be parsed.
    """
    var list = CurlList()
    # On failure the list stays empty.
    _ = curl_easy_getinfo(handle, Info.COOKIE_LIST.value, Pointer(to=list.data))
    return CookieJar(list^)


struct StreamingResponse(Boolable):
    """An HTTP response whose body is read while it arrives.

    A request method of `Session`, or a module-level function such as `floki.get`, returns one when called with
    `stream=True`, such as `get[stream=True]`: every method but `head`, which has no body. It returns as soon as the
    response's headers arrive.

    The status and headers are there from the start. The body is not: read it with one of `next_chunk`,
    `next_line`, `next_event`, `read` and `write_to`, or loop over `chunks`, `lines` or `events`. Each continues
    where the one before stopped, and nothing is kept once it has been returned.

    Data is only received during those calls. When the caller is slow, the server has to wait, so a large
    body does not fill the memory.

    `Timeout.total` only limits the time until the headers arrive, and `Timeout.idle` each wait for more data.
    The session's `retry` policy applies until the request returns: a failure while the body is read is raised
    by the method that reads it, since part of the body may have been used already.

    The session can be used while the body is being read, including for other streams. They share its cookies
    and open connections, and the response may also outlive the session. Use a session and its streams from one
    thread at a time.

    The connection is closed when this is destroyed, which happens after its last use, or with `close`.
    Once the body was read to its end, the session can use the connection again instead.
    """

    var headers: Headers
    """The HTTP headers included in the response. Values of a repeated header are joined with a comma, except `Set-Cookie`, for which only the last is kept: use `cookies` instead."""
    var cookies: CookieJar
    """The cookies included in the response."""
    var status: Status
    """The HTTP status code of the response."""
    var protocol: Protocol
    """The HTTP protocol used in the response."""
    var url: String
    """The final URL of the request, after any redirects."""
    var _transfer: _Transfer
    """The request, which may still be running."""
    var _buffer: _LineBuffer
    """Data that was received but not returned yet."""
    var _events: _EventParser
    """The state of `next_event`."""
    var _idle_timeout: Optional[Float64]
    """The longest wait for more data, in seconds."""
    var _loop_error: Optional[RequestError]
    """What ended a `for` loop over the body, if it was not the end of the body."""

    def __init__(out self, *, var _transfer: _Transfer, idle_timeout: Optional[Float64]) raises:
        """Constructs a response from a transfer whose headers have been received.

        Args:
            _transfer: The transfer.
            idle_timeout: The longest wait for more data, in seconds.

        Raises:
            Error: If the scheme is not HTTP or a cookie cannot be parsed.
        """
        self.headers = _response_headers(_transfer.handle)
        self.cookies = _cookies(_transfer.handle)
        self.status = Status(_transfer.handler()._status)
        self.protocol = Protocol(_info_text(_transfer.handle, Info.SCHEME).lower())
        self.url = _info_text(_transfer.handle, Info.EFFECTIVE_URL)
        self._transfer = _transfer^
        self._buffer = _LineBuffer()
        self._events = _EventParser()
        self._idle_timeout = idle_timeout
        self._loop_error = None

    def __enter__(var self) -> Self:
        """Context manager entry point.

        Returns:
            The response by value. It is closed when the block no longer uses it.
        """
        return self^

    def close(deinit self):
        """Stops the transfer and closes its connection.

        Calling this is optional: it also happens when the response is destroyed.
        """
        pass

    def is_success(self) -> Bool:
        """Checks if the response status code indicates success (2xx).

        Returns:
            True if the status code is in the range 200-299, False otherwise.
        """
        return 200 <= self.status.code < 300

    def __bool__(self) -> Bool:
        """Reports whether the response was successful (a 2xx status code).

        Returns:
            True if the status code is in the 2xx range, False otherwise.
        """
        return self.is_success()

    def header(self, name: StringSpan, default: String = "") -> String:
        """Looks up a response header by name, case-insensitively.

        Args:
            name: The header name to look up.
            default: The value to return if the header is not present.

        Returns:
            The header value, or `default` if the header is not present.
        """
        return self.headers.get(name, default)

    def content_type(self) -> String:
        """Returns the value of the `Content-Type` header, or an empty string if absent.

        Returns:
            The `Content-Type` header value, e.g. "text/event-stream".
        """
        return self.header("Content-Type")

    def raise_for_status(mut self) raises HTTPError:
        """Raises an `HTTPError` if the response was not successful (i.e., not a 2xx status).

        The error includes the start of the body. This waits up to a second for that, so an error whose body
        arrives slowly, or never ends, does not block. What it read can still be read afterwards.

        Raises:
            HTTPError: If the response status code is not in the 2xx range.
        """
        if self.is_success():
            return

        self._start_waiting()
        var deadline = Int(perf_counter_ns()) + _SNIPPET_NANOSECONDS
        try:
            while (
                len(self._buffer) < _SNIPPET_SIZE and not self._transfer.drained() and Int(perf_counter_ns()) < deadline
            ):
                self._receive(deadline)
        except:
            pass  # The status matters more than why its body could not be read.

        raise HTTPError(status=self.status, url=self.url, body=_error_snippet(self._buffer.as_bytes()))

    def next_chunk(mut self) raises RequestError -> Optional[List[Byte]]:
        """Waits for more of the body, and returns all that has arrived.

        The size of a chunk depends on the network. It does not correspond to what the server wrote at once.

        Returns:
            The data, which is never empty, or `None` at the end of the body.

        Raises:
            RequestError: If the connection fails before the end of the body, or no data arrives for as long
                as `Timeout.idle`. Data that arrived before is returned first.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var response = session.get[stream=True]("https://httpbingo.org/drip")
            while case .some(chunk) = response.next_chunk():
                print(len(chunk), "bytes")
        ```
        """
        self._start_waiting()
        while True:
            var chunk = self._buffer.take()
            if chunk:
                return chunk^
            elif self._at_end():
                return None

            self._receive()

    def next_line(mut self) raises RequestError -> Optional[String]:
        """Waits for the next line of the body, such as one JSON document of an NDJSON response.

        Lines end with a line feed, a carriage return, or both. Bytes that are not valid UTF-8 are replaced.

        Returns:
            The line without its ending, or `None` at the end of the body. The last line does not need an ending.

        Raises:
            RequestError: If the connection fails before the end of the body, or no data arrives for as long
                as `Timeout.idle`. Complete lines that arrived before are returned first.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var response = session.get[stream=True]("https://httpbingo.org/stream/3")
            while case .some(line) = response.next_line():
                print(line)
        ```
        """
        self._start_waiting()
        while True:
            if case .some(line) = self._buffer.next_line():
                return line
            elif self._at_end():
                return self._buffer.take_last_line()

            self._receive()

    def next_event(mut self) raises RequestError -> Optional[ServerSentEvent]:
        """Waits for the next server-sent event of a `text/event-stream` response.

        An event the server did not finish before the end of the body is dropped, as the standard asks for.
        Comments, which servers send to keep the connection open, are skipped, but count as data for
        `Timeout.idle`.

        This does not reconnect. To do so, send the last event's `id` in a `Last-Event-ID` header.

        Returns:
            The event, or `None` at the end of the body.

        Raises:
            RequestError: If the connection fails before the end of the body, or no data arrives for as long
                as `Timeout.idle`.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var response = session.get[stream=True]("https://httpbingo.org/sse")
            while case .some(event) = response.next_event():
                print(event.event, event.data)
        ```
        """
        while case .some(line) = self.next_line():
            if case .some(event) = self._events.feed(line):
                return event.copy()

        return None

    def chunks(mut self) -> ChunkIterator[origin_of(self)]:
        """Returns an iterator over the rest of the body as it arrives, for a `for` loop.

        A `for` loop cannot raise, so if the connection fails, the loop just ends. Always call `raise_if_error`
        after it: otherwise a body that was cut off looks complete. `next_chunk` raises by itself instead.

        The loop can be left early, and the rest of the body read in any other way.

        Returns:
            The iterator, which borrows this response.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var response = session.get[stream=True]("https://httpbingo.org/drip")
            for chunk in response.chunks():
                print(len(chunk), "bytes")
            response.raise_if_error()
        ```
        """
        return ChunkIterator(Pointer(to=self))

    def lines(mut self) -> LineIterator[origin_of(self)]:
        """Returns an iterator over the remaining lines of the body, for a `for` loop.

        A `for` loop cannot raise, so if the connection fails, the loop just ends. Always call `raise_if_error`
        after it: otherwise a body that was cut off looks complete. `next_line` raises by itself instead.

        The loop can be left early, and the rest of the body read in any other way.

        Returns:
            The iterator, which borrows this response.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var response = session.get[stream=True]("https://httpbingo.org/stream/3")
            for line in response.lines():
                print(line)
            response.raise_if_error()
        ```
        """
        return LineIterator(Pointer(to=self))

    def events(mut self) -> EventIterator[origin_of(self)]:
        """Returns an iterator over the remaining server-sent events, for a `for` loop.

        A `for` loop cannot raise, so if the connection fails, the loop just ends. Always call `raise_if_error`
        after it: otherwise a body that was cut off looks complete. `next_event` raises by itself instead.

        The loop can be left early, and the rest of the body read in any other way.

        Returns:
            The iterator, which borrows this response.

        #### Examples:
        ```mojo
        from floki.session import Session

        def main() raises:
            var session = Session()
            var response = session.get[stream=True]("https://httpbingo.org/sse")
            for event in response.events():
                print(event.event, event.data)
            response.raise_if_error()
        ```
        """
        return EventIterator(Pointer(to=self))

    def raise_if_error(self) raises RequestError:
        """Raises the error that ended a loop over `chunks`, `lines` or `events`, if there was one.

        This raises each time it is called after such a loop. It does nothing if the loop reached the end of the
        body, or was left early.

        Raises:
            RequestError: The error that ended the loop.
        """
        if case .some(error) = self._loop_error:
            raise error.copy()

    def read(mut self) raises RequestError -> Body:
        """Waits for the rest of the body, and returns it as a whole.

        For example, to read a JSON error after looking at the status: `response.read().as_json()`.

        Returns:
            The rest of the body.

        Raises:
            RequestError: If the connection fails before the end of the body, or no data arrives for as long
                as `Timeout.idle`.
        """
        var data = List[Byte]()
        while case .some(chunk) = self.next_chunk():
            data.extend(Span(chunk))

        return Body(data^)

    def write_to(mut self, path: Path) raises RequestError -> Int:
        """Writes the rest of the body to a file, without holding all of it in memory.

        An existing file is replaced. If this raises, the file has what arrived until then.

        Args:
            path: The file to write.

        Returns:
            The number of bytes written.

        Raises:
            RequestError: If the connection fails before the end of the body, no data arrives for as long as
                `Timeout.idle`, or the file cannot be written.

        #### Examples:
        ```mojo
        from floki.session import Session
        from std.pathlib import Path

        def main() raises:
            var session = Session()
            var response = session.get[stream=True]("https://httpbingo.org/bytes/100000")
            response.raise_for_status()
            print(response.write_to(Path("/tmp/download.bin")), "bytes")
        ```
        """
        var file: FileHandle
        try:
            file = open(path, "w")
        except e:
            raise RequestError(e)

        var written = 0
        while case .some(chunk) = self.next_chunk():
            try:
                # `write_bytes` would abort the program if the disk is full.
                file.write_all(Span(chunk))
            except e:
                raise RequestError(e)
            written += len(chunk)

        try:
            file^.close()
        except e:
            raise RequestError(e)
        return written

    def _start_waiting(mut self):
        """Starts the idle timeout over, so the time the caller took since the last read does not count."""
        self._transfer.handler().last_activity = Int(perf_counter_ns())

    def _at_end(mut self) raises RequestError -> Bool:
        """Returns whether the whole body was received, or raises if the transfer failed."""
        if not self._transfer.drained():
            return False

        if case .some(e) = self._transfer.result():
            raise e.copy()

        return True

    def _receive(mut self, deadline: Optional[Int] = None) raises RequestError:
        """Moves data that arrived into the buffer, waiting for some if there is none."""
        try:
            # Data may have come with the headers, before anything was read.
            if not self._transfer.handler().received:
                self._transfer.step(self._idle_timeout, deadline)
        except e:
            raise RequestError(e^)
        self._buffer.push(self._transfer.take_received())


struct ChunkIterator[origin: MutOrigin](Iterator, Movable):
    """Iterates over the chunks of a `StreamingResponse`, which keeps the error if that fails.

    Parameters:
        origin: The origin of the response.
    """

    comptime Element = List[Byte]
    """The type of elements produced by this iterator."""

    var _response: Pointer[StreamingResponse, Self.origin]
    """The response to read from."""

    def __init__(out self, response: Pointer[StreamingResponse, Self.origin]):
        """Constructs an iterator.

        Args:
            response: The response to read from.
        """
        self._response = response

    def __iter__(var self) -> Self:
        """Returns this iterator, so that a `for` loop can use it.

        Returns:
            The iterator.
        """
        return self^

    def __next__(mut self) raises StopIteration -> Self.Element:
        """Waits for the next element.

        Returns:
            The next element.

        Raises:
            StopIteration: At the end of the body, or after an error, which `raise_if_error` then raises.
        """
        try:
            var next = self._response[].next_chunk()
            if next:
                return next.take()
        except e:
            self._response[]._loop_error = e^
        raise StopIteration()


struct LineIterator[origin: MutOrigin](Iterator, Movable):
    """Iterates over the lines of a `StreamingResponse`, which keeps the error if that fails.

    Parameters:
        origin: The origin of the response.
    """

    comptime Element = String
    """The type of elements produced by this iterator."""

    var _response: Pointer[StreamingResponse, Self.origin]
    """The response to read from."""

    def __init__(out self, response: Pointer[StreamingResponse, Self.origin]):
        """Constructs an iterator.

        Args:
            response: The response to read from.
        """
        self._response = response

    def __iter__(var self) -> Self:
        """Returns this iterator, so that a `for` loop can use it.

        Returns:
            The iterator.
        """
        return self^

    def __next__(mut self) raises StopIteration -> Self.Element:
        """Waits for the next element.

        Returns:
            The next element.

        Raises:
            StopIteration: At the end of the body, or after an error, which `raise_if_error` then raises.
        """
        try:
            var next = self._response[].next_line()
            if next:
                return next.take()
        except e:
            self._response[]._loop_error = e^
        raise StopIteration()


struct EventIterator[origin: MutOrigin](Iterator, Movable):
    """Iterates over the server-sent events of a `StreamingResponse`, which keeps the error if that fails.

    Parameters:
        origin: The origin of the response.
    """

    comptime Element = ServerSentEvent
    """The type of elements produced by this iterator."""

    var _response: Pointer[StreamingResponse, Self.origin]
    """The response to read from."""

    def __init__(out self, response: Pointer[StreamingResponse, Self.origin]):
        """Constructs an iterator.

        Args:
            response: The response to read from.
        """
        self._response = response

    def __iter__(var self) -> Self:
        """Returns this iterator, so that a `for` loop can use it.

        Returns:
            The iterator.
        """
        return self^

    def __next__(mut self) raises StopIteration -> Self.Element:
        """Waits for the next element.

        Returns:
            The next element.

        Raises:
            StopIteration: At the end of the body, or after an error, which `raise_if_error` then raises.
        """
        try:
            var next = self._response[].next_event()
            if next:
                return next.take()
        except e:
            self._response[]._loop_error = e^
        raise StopIteration()

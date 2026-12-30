"""Streaming responses. Most tests use `streaming_server.py`, which `main` starts."""
import emberjson
import floki
from floki.callbacks import FileUpload
from floki.data import RequestData
from floki.errors import RequestError
from floki.events import ServerSentEvent, _EventParser, _LineBuffer
from floki.forms import FormData
from floki.http import Protocol, RequestMethod, Status
from floki.proxy import Proxy
from floki.retry import Retry
from floki.session import Session
from floki.streaming import StreamingResponse
from floki.timeout import Timeout
from harness import TEST_ENDPOINT, run_suite
from mojo_curl.result import Result
from std.os import getenv, listdir, makedirs, remove, setenv
from std.pathlib import Path
from std.subprocess import run
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import perf_counter_ns, sleep


comptime SERVER = "FLOKI_STREAMING_SERVER"
"""The environment variable with the local server's base URL."""


def _url(path: String) -> String:
    return getenv(SERVER) + path


def _seconds_since(start: Int) -> Float64:
    return Float64(Int(perf_counter_ns()) - start) / 1e9


def _text(mut response: StreamingResponse) raises -> String:
    return String(response.read().as_text())


def _lines(var chunks: List[String]) -> List[String]:
    """Splits text that arrives in the given chunks into lines."""
    var buffer = _LineBuffer()
    var lines = List[String]()
    for chunk in chunks:
        buffer.push(List[Byte](chunk.as_bytes()))
        while case .some(line) = buffer.next_line():
            lines.append(line)
    if case .some(line) = buffer.take_last_line():
        lines.append(line)
    return lines^


def _events(text: String) -> List[ServerSentEvent]:
    var parser = _EventParser()
    var events = List[ServerSentEvent]()
    for line in _lines([text]):
        if case .some(event) = parser.feed(line):
            events.append(event.copy())
    return events^


# --- Lines and events (no network) ---


def test_lines_with_every_ending() raises -> None:
    assert_equal(_lines(["a\nb\r\nc\rd"]), ["a", "b", "c", "d"])
    assert_equal(_lines(["\n\r\n\r"]), ["", "", ""])
    assert_equal(_lines(["a\n"]), ["a"])


def test_lines_split_across_chunks() raises -> None:
    assert_equal(_lines(["on", "e\ntw", "o\n"]), ["one", "two"])
    # The line feed belongs to the carriage return before it.
    assert_equal(_lines(["one\r", "\ntwo"]), ["one", "two"])
    assert_equal(_lines(["one\r", "two"]), ["one", "two"])
    assert_equal(_lines(["one\r", "\n"]), ["one"])


def test_character_split_across_chunks() raises -> None:
    var buffer = _LineBuffer()
    var bytes = List[Byte]("é\n".as_bytes())
    buffer.push([bytes[0]])
    assert_false(Bool(buffer.next_line()))
    buffer.push([bytes[1], bytes[2]])
    assert_equal(buffer.next_line().value(), "é")


def test_taking_the_rest_after_a_line() raises -> None:
    var buffer = _LineBuffer()
    buffer.push(List[Byte]("one\ntwo\nthree".as_bytes()))
    assert_equal(buffer.next_line().value(), "one")
    buffer.push(List[Byte]("!".as_bytes()))
    assert_equal(String(from_utf8_lossy=buffer.take()), "two\nthree!")
    assert_equal(len(buffer), 0)


def test_event_fields() raises -> None:
    var events = _events("event: add\nid: 7\nretry: 1500\ndata: one\ndata:two\ndata:  three\n\ndata: next\n\n")
    assert_equal(len(events), 2)
    assert_equal(events[0].event, "add")
    assert_equal(events[0].id, "7")
    assert_equal(events[0].retry.value(), 1500)
    assert_equal(events[0].data, "one\ntwo\n three")
    # Only the ID carries over.
    assert_equal(events[1].event, "message")
    assert_equal(events[1].id, "7")
    assert_false(Bool(events[1].retry))


def test_events_skip_comments_and_unfinished_ones() raises -> None:
    var events = _events(
        "\ufeff: hello\n\nevent: no-data\n\ndata\n\nunknown: x\nretry: 1x\ndata: a:b\n\ndata: unfinished"
    )
    assert_equal(len(events), 2)
    assert_equal(events[0].data, "")
    assert_equal(events[0].event, "message")
    assert_equal(events[1].data, "a:b")
    assert_false(Bool(events[1].retry))


def test_byte_order_mark_is_skipped() raises -> None:
    assert_equal(_events("\ufeffdata: a\n\n")[0].data, "a")


# --- Reading while the response arrives ---


def test_headers_and_events_arrive_before_the_end() raises -> None:
    var session = Session()
    for path in ["/events", "/redirect"]:
        var start = Int(perf_counter_ns())
        var response = session.get[stream=True](_url(path))
        # The first event is sent after 0.4 seconds, and the last after 1.2.
        assert_true(_seconds_since(start) < 0.35, "the headers had to wait for the body")
        assert_equal(response.status, Status.OK)
        assert_equal(response.content_type(), "text/event-stream")
        assert_equal(response.protocol, Protocol.HTTP)
        assert_equal(response.url, _url("/events"))
        response.raise_for_status()
        assert_equal(response.next_event().value().data, "0")
        assert_true(_seconds_since(start) < 0.75, "the first event had to wait for the next")
        assert_equal(response.next_event().value().data, "1")
        assert_equal(response.next_event().value().data, "2")
        assert_false(Bool(response.next_event()))
        assert_false(Bool(response.next_event()))


def test_redirect_is_returned_when_not_followed() raises -> None:
    var session = Session()
    var response = session.get[stream=True](_url("/redirect"), allow_redirects=False)
    assert_equal(response.status.code, 302)
    assert_equal(response.header("location"), "/events")
    assert_equal(_text(response), "not this")
    var no_location = session.get[stream=True](_url("/redirect-without-location"))
    assert_equal(no_location.status.code, 300)
    assert_equal(_text(no_location), "choose")


def test_get_and_options_keep_their_body_after_a_redirect() raises -> None:
    # Like other methods, they are repeated with their body, except after a 303, which turns them into a GET.
    var session = Session()
    var body = "BODY".as_bytes()
    for code in ["301", "302", "307", "308"]:
        var url = _url(String("/redirect-", code))
        var get = session.send[.get](url, {"Content-Type": "text/plain"}, body)
        assert_equal(get.as_text(), "GET text/plain BODY")
        var options = session.send[.options](url, {"Content-Type": "text/plain"}, body)
        assert_equal(options.as_text(), "OPTIONS text/plain BODY")
    var after_303 = session.send[.options](_url("/redirect-303"), {"Content-Type": "text/plain"}, body)
    assert_equal(after_303.as_text(), "GET text/plain ")
    # Without a body, a GET is sent as one again.
    assert_equal(session.get(_url("/redirect-301")).as_text(), "GET - ")


def test_early_hints_are_not_the_response() raises -> None:
    var session = Session()
    var response = session.get[stream=True](_url("/early-hints"))
    assert_equal(response.status, Status.OK)
    assert_equal(response.header("link"), "")
    assert_equal(_text(response), "final")


def test_proxy_connect_is_not_the_response() raises -> None:
    # Always over HTTPS, because only that makes libcurl send a CONNECT.
    var session = Session(proxy=Proxy(_url("")))
    var response = session.get[stream=True]("https://httpbingo.org/status/418")
    assert_equal(response.status.code, 418)
    assert_equal(response.header("x-from"), "")


def test_empty_body_and_trailers() raises -> None:
    var session = Session()
    var empty = session.get[stream=True](_url("/empty"))
    assert_equal(empty.status, Status.NO_CONTENT)
    assert_false(Bool(empty.next_chunk()))
    var trailers = session.get[stream=True](_url("/trailers"))
    assert_equal(_text(trailers), "body")


def test_large_body_arrives_in_small_chunks() raises -> None:
    var session = Session()
    var response = session.get[stream=True](_url("/large"))
    var total = 0
    var largest = 0
    while case .some(chunk) = response.next_chunk():
        total += len(chunk)
        largest = max(largest, len(chunk))
    assert_equal(total, 65536 * 1600)
    assert_true(largest < 8 * 1024 * 1024, "the body was buffered")


def test_write_to_a_file() raises -> None:
    var session = Session()
    var response = session.get[stream=True](_url("/large"))
    var path = Path(getenv("FLOKI_STREAMING_FILE"))
    var first = len(response.next_chunk().value())
    assert_equal(response.write_to(path), 65536 * 1600 - first)
    assert_equal(path.stat().st_size, 65536 * 1600 - first)
    remove(path)
    var failed = False
    var other = session.get[stream=True](_url("/client"))
    try:
        _ = other.write_to(Path("/no/such/directory/file"))
    except e:
        match e:
            case .other(_):
                failed = True
            case _:
                pass
    assert_true(failed)


# --- Failures ---


def test_dropped_connection_raises_after_the_data() raises -> None:
    var session = Session()
    var response = session.get[stream=True](_url("/dropped"))
    assert_equal(response.next_line().value(), "one")
    assert_equal(response.next_line().value(), "two")
    # It raises again rather than look like the end of the body.
    for _ in range(2):
        var dropped = False
        try:
            _ = response.next_line()
        except e:
            match e:
                case .connection(_):
                    dropped = True
                case _:
                    pass
        assert_true(dropped)
    assert_equal(String(from_utf8_lossy=response.next_chunk().value()), "part")


def _loop_outcome(response: StreamingResponse) -> String:
    """Returns which error `raise_if_error` raises."""
    try:
        response.raise_if_error()
    except e:
        match e:
            case .connection(_):
                return "connection"
            case .timeout(_):
                return "timeout"
            case _:
                return String(e)
    return "nothing"


def test_loops_read_to_the_end() raises -> None:
    var session = Session()
    var by_chunk = session.get[stream=True](_url("/large"))
    var total = 0
    for chunk in by_chunk.chunks():
        total += len(chunk)
    by_chunk.raise_if_error()
    assert_equal(total, 65536 * 1600)

    var by_event = session.get[stream=True](_url("/events"))
    var data = List[String]()
    for event in by_event.events():
        data.append(event.data)
    by_event.raise_if_error()
    assert_equal(data, ["0", "1", "2"])


def test_error_in_a_loop_is_kept() raises -> None:
    var session = Session(timeout=Timeout(idle=0.3))
    var dropped = session.get[stream=True](_url("/dropped"))
    assert_equal(_loop_outcome(dropped), "nothing")
    var lines = List[String]()
    for line in dropped.lines():
        lines.append(line)
    assert_equal(lines, ["one", "two"])
    # Checking once does not make it go away.
    for _ in range(2):
        assert_equal(_loop_outcome(dropped), "connection")

    var stalled = session.get[stream=True](_url("/stalled"))
    var received = List[Byte]()
    for chunk in stalled.chunks():
        received.extend(Span(chunk))
    assert_equal(String(from_utf8_lossy=received), "start")
    assert_equal(_loop_outcome(stalled), "timeout")

    var events = session.get[stream=True](_url("/dropped"))
    for _ in events.events():
        assert_true(False, "there are no events")
    assert_equal(_loop_outcome(events), "connection")


def test_leaving_a_loop_early() raises -> None:
    var session = Session()
    var response = session.get[stream=True](_url("/events"))
    for event in response.events():
        assert_equal(event.data, "0")
        break
    response.raise_if_error()
    assert_equal(response.next_event().value().data, "1")
    for event in response.events():
        assert_equal(event.data, "2")
    response.raise_if_error()


def _fails_to_stream(mut session: Session, path: String) raises -> String:
    """Returns which case of `RequestError` `get[stream=True]` raises."""
    try:
        _ = session.get[stream=True](_url(path))
    except e:
        match e:
            case .connection(_):
                return "connection"
            case .timeout(_):
                return "timeout"
            case .too_many_redirects(_):
                return "redirects"
            case _:
                return String(e)
    return "nothing"


def test_failures_before_the_headers() raises -> None:
    var session = Session()
    assert_equal(_fails_to_stream(session, "/no-response"), "connection")
    var total = Session(timeout=Timeout(total=0.3))
    var start = Int(perf_counter_ns())
    assert_equal(_fails_to_stream(total, "/slow-headers"), "timeout")
    var idle = Session(timeout=Timeout(idle=0.3))
    assert_equal(_fails_to_stream(idle, "/slow-headers"), "timeout")
    assert_true(_seconds_since(start) < 2)


def _timeout_detail(mut session: Session, path: String, *, buffered: Bool = False) raises -> String:
    """Returns the detail of the timeout a request to `path` raises."""
    try:
        if buffered:
            _ = session.get(_url(path))
        else:
            _ = session.get[stream=True](_url(path))
    except e:
        guard case .timeout(error) = e else:
            raise Error(t"Expected a timeout, got: {e}")
        assert_true(error.code == Result.OPERATION_TIMEDOUT)
        return error.detail
    raise Error("Expected the request to time out.")


def test_timeouts_say_which_limit() raises -> None:
    var total = Session(timeout=Timeout(total=0.3))
    assert_equal(_timeout_detail(total, "/slow-headers"), "The headers did not arrive within 0.3 seconds")
    var idle = Session(timeout=Timeout(idle=0.3))
    assert_equal(_timeout_detail(idle, "/slow-headers"), "No data arrived for 0.3 seconds")
    var buffered = Session(timeout=Timeout(idle=1.0))
    assert_equal(_timeout_detail(buffered, "/stalled", buffered=True), "No data arrived for 1.0 seconds")


def test_invalid_header_is_refused() raises -> None:
    var session = Session()
    var message = String("")
    try:
        _ = session.get[stream=True](_url("/client"), headers={"X": "a\nb"})
    except e:
        message = String(e)
    assert_true("line break" in message, message)


def test_idle_timeout_while_reading() raises -> None:
    var session = Session(timeout=Timeout(idle=0.5))
    var response = session.get[stream=True](_url("/stalled"))
    assert_equal(String(from_utf8_lossy=response.next_chunk().value()), "start")
    var start = Int(perf_counter_ns())
    var timed_out = False
    try:
        _ = response.next_chunk()
    except e:
        match e:
            case .timeout(_):
                timed_out = True
            case _:
                pass
    assert_true(timed_out)
    assert_true(0.4 < _seconds_since(start) < 2)


def test_timeouts_allow_a_long_stream_and_a_slow_reader() raises -> None:
    # The stream takes 1.2 seconds in total, and at most 0.4 between events.
    var session = Session(timeout=Timeout(total=0.7, idle=0.7))
    var response = session.get[stream=True](_url("/events"))
    var count = 0
    while case .some(_) = response.next_event():
        count += 1
        if count == 1:
            sleep(1.0)
    assert_equal(count, 3)


def test_idle_timeout_of_a_buffered_request() raises -> None:
    var session = Session(timeout=Timeout(idle=1.0))
    var timed_out = False
    try:
        _ = session.get(_url("/stalled"))
    except e:
        match e:
            case .timeout(_):
                timed_out = True
            case _:
                pass
    assert_true(timed_out)


def test_raise_for_status_does_not_wait_for_an_endless_body() raises -> None:
    var session = Session()
    var response = session.get[stream=True](_url("/endless-error"))
    assert_false(Bool(response))
    var start = Int(perf_counter_ns())
    var snippet = String("")
    try:
        response.raise_for_status()
    except e:
        assert_equal(e.status.code, 500)
        snippet = e.body
    assert_equal(snippet, "what went wrong")
    assert_true(_seconds_since(start) < 3)
    # The error body is still there to read.
    assert_equal(String(from_utf8_lossy=response.next_chunk().value()), "what went wrong")


def test_raise_for_status_after_the_caller_took_its_time() raises -> None:
    # Waiting longer than `idle` between `get[stream=True]` and `raise_for_status` must not count as idle time.
    var session = Session(timeout=Timeout(idle=1.0))
    var response = session.get[stream=True](_url("/late-error"))
    sleep(1.2)
    var snippet = String("")
    try:
        response.raise_for_status()
    except e:
        assert_equal(e.status.code, 500)
        snippet = e.body
    assert_equal(snippet, "late")
    assert_equal(_text(response), "late")


def test_retry_until_the_headers_are_good() raises -> None:
    var session = Session(retry=Retry(max_retries=2, status_forcelist=[503]))
    var response = session.get[stream=True](_url("/flaky"))
    assert_equal(response.status, Status.OK)
    assert_equal(_text(response), "worked")
    # Once the retries are used up, the last response is returned.
    var once = Session(retry=Retry(max_retries=1, status_forcelist=[503]))
    var failed = once.get[stream=True](_url("/flaky"))
    assert_equal(failed.status.code, 503)
    assert_equal(_text(failed), "try again")


# --- Request bodies ---


@fieldwise_init
struct Point:
    var x: Int


def test_request_bodies() raises -> None:
    var session = Session()
    var json = session.post[stream=True](_url("/echo"), data={"a": "b"})
    assert_equal(_text(json), 'POST application/json {"a":"b"}')
    var value = session.put[stream=True](_url("/echo"), data=Point(1))
    assert_equal(_text(value), 'PUT application/json {"x":1}')
    var form = session.post[stream=True](_url("/echo"), data=FormData({"a": "b"}))
    assert_equal(_text(form), "POST application/x-www-form-urlencoded a=b")
    var bytes = session.post[stream=True](_url("/echo"), data="raw".as_bytes(), headers={"Content-Type": "text/plain"})
    assert_equal(_text(bytes), "POST text/plain raw")


def test_every_method_but_head_streams() raises -> None:
    var session = Session()
    var patch = session.patch[stream=True](_url("/echo"), data={"a": "b"})
    assert_equal(_text(patch), 'PATCH application/json {"a":"b"}')
    var patch_bytes = session.patch[stream=True](
        _url("/echo"), data="raw".as_bytes(), headers={"Content-Type": "text/plain"}
    )
    assert_equal(_text(patch_bytes), "PATCH text/plain raw")
    var query = session.query[stream=True](_url("/echo"), data={"a": "b"})
    assert_equal(_text(query), 'QUERY application/json {"a":"b"}')
    var query_form = session.query[stream=True](_url("/echo"), data=FormData({"a": "b"}))
    assert_equal(_text(query_form), "QUERY application/x-www-form-urlencoded a=b")
    var put = session.put[stream=True](_url("/echo"), data={"a": "b"})
    assert_equal(_text(put), 'PUT application/json {"a":"b"}')
    var options = session.options[stream=True](_url("/echo"))
    assert_equal(_text(options), "OPTIONS - ")


def test_json_objects_take_every_path() raises -> None:
    var session = Session()
    # A literal with mixed value types needs the `emberjson.Object` overloads.
    var mixed = session.post(_url("/echo"), data={"a": 1, "b": "c"})
    assert_equal(String(mixed.as_text()), 'POST application/json {"a":1,"b":"c"}')
    var streamed = session.put[stream=True](_url("/echo"), data={"a": 1, "b": "c"})
    assert_equal(_text(streamed), 'PUT application/json {"a":1,"b":"c"}')
    # An object is a `Payload`, so `send` takes it like any other body.
    var object: emberjson.Object = {"n": 2}
    var sent = session.send[.patch](_url("/echo"), {}, object)
    assert_equal(String(sent.as_text()), 'PATCH application/json {"n":2}')
    # A session's `Content-Type` still wins.
    var typed = Session(headers={"Content-Type": "text/x-json"})
    var kept = typed.post(_url("/echo"), data={"a": 1, "b": "c"})
    assert_equal(String(kept.as_text()), 'POST text/x-json {"a":1,"b":"c"}')


def test_request_bodies_for_methods_that_usually_have_none() raises -> None:
    var session = Session()
    # Their own methods take no body, so it goes through `send`.
    var object: emberjson.Object = {"a": "b"}
    var get = session.send[.get](_url("/echo"), {}, object)
    assert_equal(String(get.as_text()), 'GET application/json {"a":"b"}')
    var delete = session.send[.delete](_url("/echo"), {"Content-Type": "text/plain"}, "raw".as_bytes())
    assert_equal(String(delete.as_text()), "DELETE text/plain raw")
    var options = session.send[.options](_url("/echo"), {}, FormData({"a": "b"}))
    assert_equal(String(options.as_text()), "OPTIONS application/x-www-form-urlencoded a=b")
    # Without a body, nothing changes.
    var empty = session.delete[stream=True](_url("/echo"))
    assert_equal(_text(empty), "DELETE - ")

    var message = String("")
    try:
        _ = session.send[.head](_url("/echo"), {}, "raw".as_bytes())
    except e:
        message = String(e)
    assert_true("HEAD request cannot have a body" in message, message)


def test_body_is_still_sent_after_the_response_starts() raises -> None:
    var session = Session()
    var size = 20_000_000
    var response: StreamingResponse
    # The caller's copy of the body is gone once `post[stream=True]` returns.
    response = session.post[stream=True](_url("/reject-early"), data=Span(List[Byte](length=size, fill=Byte(ord("y")))))
    assert_equal(response.status, Status.OK)
    assert_equal(_text(response), String("early ", size, " ", size))


def test_stream_a_file() raises -> None:
    var session = Session(retry=Retry(max_retries=2, status_forcelist=[503]))
    var content: String
    with open("test/integration/data/file.json", "r") as f:
        content = f.read()
    for path in ["/echo", "/redirect"]:
        with open("test/integration/data/file.json", "r") as f:
            var response = session.post[stream=True](_url(path), data=f, headers={"Content-Type": "text/plain"})
            assert_equal(_text(response), "POST text/plain " + content)
            # Sending the file does not move the caller's position.
            assert_equal(f.read(), content)
    # A retry starts where the first attempt did.
    with open("test/integration/data/file.json", "r") as f:
        _ = f.seek(5)
        var response = session.post[stream=True](_url("/flaky"), data=f)
        assert_equal(response.status, Status.OK)
        assert_equal(_text(response), String(content[byte=5:]))


def test_stream_request_data() raises -> None:
    var session = Session()
    var text = String("raw")
    var response = session.post[stream=True](
        _url("/echo"),
        data=RequestData(text.as_bytes()),
        headers={"Content-Type": "text/plain"},
    )
    assert_equal(_text(response), "POST text/plain raw")
    # The stream sends a duplicate of the upload, which starts from the body's beginning.
    var content: String
    var upload: FileUpload
    with open("test/integration/data/file.json", "r") as f:
        content = f.read()
        _ = f.seek(0)
        upload = FileUpload(f)
    response = session.post[stream=True](
        _url("/echo"),
        data=RequestData(Pointer(to=upload)),
        headers={"Content-Type": "text/plain"},
    )
    _ = upload^
    assert_equal(_text(response), "POST text/plain " + content)


def test_file_may_be_closed_while_it_is_sent() raises -> None:
    var session = Session()
    var size = 20_000_000
    var path = Path(getenv("FLOKI_STREAMING_FILE") + ".upload")
    path.write_bytes(List[Byte](length=size, fill=Byte(ord("y"))))
    var response: StreamingResponse
    with open(path, "r") as f:
        response = session.post[stream=True](_url("/reject-early"), data=f)
    remove(path)
    assert_equal(_text(response), String("early ", size, " ", size))


def test_pipe_is_sent_once() raises -> None:
    var session = Session(retry=Retry(max_retries=2, status_forcelist=[503]))
    var path = getenv("FLOKI_STREAMING_FILE") + ".pipe"
    _ = run(String("mkfifo ", path, " && (printf piped > ", path, " &) > /dev/null 2>&1"))
    with open(path, "r") as f:
        var response = session.post[stream=True](_url("/flaky"), data=f)
        # A retry would have nothing left to send.
        assert_equal(_text(response), "piped")
    remove(path)


def test_sent_files_are_closed() raises -> None:
    var session = Session()
    with open("test/integration/data/file.json", "r") as f:
        _ = session.post(_url("/echo"), data=f)
        var before = len(listdir("/dev/fd"))
        for _ in range(10):
            _ = session.post(_url("/echo"), data=f)
            var response = session.post[stream=True](_url("/echo"), data=f)
            _ = response.read()
        assert_equal(len(listdir("/dev/fd")), before)
    _ = session^  # Its own descriptors must stay open until they have been counted.


# --- Sharing with the session ---


def test_stream_shares_cookies_with_the_session() raises -> None:
    var session = Session()
    var first = session.get[stream=True](_url("/set-cookie"))
    assert_equal(len(first.cookies), 1)
    assert_true("flavor=oat" in session.get(_url("/client")).as_text())
    var second = session.get[stream=True](_url("/client"))
    assert_true("flavor=oat" in _text(second))
    var other = Session()
    assert_false("flavor=oat" in other.get(_url("/client")).as_text())


def test_stream_shares_connections_with_the_session() raises -> None:
    var session = Session()
    var first = String(session.get(_url("/client")).as_text())
    for _ in range(2):
        var response = session.get[stream=True](_url("/client"))
        assert_equal(_text(response), first)
    assert_equal(session.get(_url("/client")).as_text(), first)


def test_session_is_usable_during_a_stream() raises -> None:
    var session = Session()
    var a = session.get[stream=True](_url("/events"))
    var b = session.get[stream=True](_url("/events"))
    assert_equal(a.next_event().value().data, "0")
    assert_equal(session.get(_url("/client")).status, Status.OK)
    assert_equal(b.next_event().value().data, "0")
    assert_equal(a.next_event().value().data, "1")
    # Stopping one early does not affect the rest.
    a^.close()
    assert_equal(session.get(_url("/client")).status, Status.OK)
    assert_equal(b.next_event().value().data, "1")


def _stream_from_temporary_session() raises -> StreamingResponse:
    var session = Session()
    return session.get[stream=True](_url("/events"))


def test_stream_outlives_its_session() raises -> None:
    var response = _stream_from_temporary_session()
    var count = 0
    while case .some(_) = response.next_event():
        count += 1
    assert_equal(count, 3)


def test_free_functions_stream() raises -> None:
    # Each makes a session of its own, which is gone by the time the body is read.
    var events = floki.get[stream=True](_url("/events"))
    var count = 0
    while case .some(_) = events.next_event():
        count += 1
    assert_equal(count, 3)
    var echo = floki.post[stream=True](_url("/echo"), data="BODY".as_bytes(), headers={"Content-Type": "text/plain"})
    assert_equal(_text(echo), "POST text/plain BODY")
    var options = floki.options[stream=True](_url("/echo"))
    assert_equal(_text(options), "OPTIONS - ")


def test_stream_in_a_with_block() raises -> None:
    var session = Session()
    with session.get[stream=True](_url("/client")) as response:
        assert_true(response.read().as_bytes()[0] > 0)


# --- A real server, over HTTPS unless TEST_ENDPOINT says otherwise ---


def test_stream_from_endpoint() raises -> None:
    var session = Session()
    var response = session.get[stream=True](String(TEST_ENDPOINT, "/sse?count=3&duration=300ms&delay=0s"))
    response.raise_for_status()
    var count = 0
    while case .some(event) = response.next_event():
        assert_equal(event.event, "ping")
        assert_true(event.data.startswith("{"))
        count += 1
    assert_equal(count, 3)

    var lines = session.get[stream=True](String(TEST_ENDPOINT, "/stream/4"))
    count = 0
    while case .some(line) = lines.next_line():
        assert_true(line.startswith("{"))
        count += 1
    assert_equal(count, 4)

    var bytes = session.get[stream=True](String(TEST_ENDPOINT, "/bytes/50000"))
    assert_equal(len(bytes.read()), 50000)


def main() raises -> None:
    # The tests write files there.
    makedirs("build", exist_ok=True)
    var port = run("python3 test/integration/streaming_server.py").strip()
    _ = setenv(SERVER, String("http://127.0.0.1:", port))
    _ = setenv("FLOKI_STREAMING_FILE", String("build/streaming-", port, ".bin"))
    try:
        run_suite(TestSuite.discover_tests[__functions_in_module()]())
    finally:
        var session = Session()
        _ = session.get(_url("/shutdown"))

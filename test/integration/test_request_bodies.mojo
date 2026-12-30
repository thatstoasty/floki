from floki.data import Payload, RequestBody, RequestData
from floki.forms import FormData
from floki.http import RequestMethod, Status
from floki.session import Session
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from harness import TEST_ENDPOINT, run_suite

import floki


# httpbingo echoes the body as a base64url `data:` URL, and header values as lists.
comptime ECHO = String(TEST_ENDPOINT, "/anything")
comptime BINARY_DATA_URL = "data:application/octet-stream;base64,AAH_"
"""The echo of the bytes 0x00 0x01 0xFF."""


def _binary_payload() -> List[Byte]:
    return [0x00, 0x01, 0xFF]


def _echoed_data(response: floki.Response) raises -> String:
    match response.as_json()["data"]:
        case .string(s):
            return s
        case _:
            raise Error("Expected string.")


def _echoed_header(response: floki.Response, name: String) raises -> String:
    match response.as_json()["headers"][name][0]:
        case .string(s):
            return s
        case _:
            raise Error("Expected string.")


def _assert_no_content_type(response: floki.Response) raises:
    assert_equal(response.status, Status.OK)
    assert_false('"Content-Type"' in response.as_text(), String(response.as_text()))


def test_untyped_bodies_send_no_content_type() raises -> None:
    # libcurl used to label these `application/x-www-form-urlencoded`. Python's `requests` sends no type either.
    var body = String("hello")
    var session = Session()
    _assert_no_content_type(session.post(ECHO, data=body))
    _assert_no_content_type(session.post(ECHO, data=body.as_bytes()))
    _assert_no_content_type(session.post(ECHO, data=_binary_payload()))
    _assert_no_content_type(session.put(ECHO, data=body.as_bytes()))
    _assert_no_content_type(session.patch(ECHO, data=body.as_bytes()))
    _assert_no_content_type(session.query(ECHO, data=body.as_bytes()))
    _assert_no_content_type(floki.post(ECHO, data=body))


def test_untyped_files_send_no_content_type() raises -> None:
    var session = Session()
    with open("test/integration/data/file.txt", "r") as file:
        _assert_no_content_type(session.post(ECHO, data=file))
        _assert_no_content_type(session.put(ECHO, data=file))
        _assert_no_content_type(session.patch(ECHO, data=file))


def test_untyped_streamed_request_sends_no_content_type() raises -> None:
    var session = Session()
    var stream = session.post[stream=True](ECHO, data="hello".as_bytes())
    stream.raise_for_status()
    var body = stream.read()
    assert_false('"Content-Type"' in body.as_text(), String(body.as_text()))


def test_session_content_type_applies_to_untyped_bodies() raises -> None:
    var session = Session(headers={"content-type": "text/plain"})
    var response = session.post(ECHO, data="hello".as_bytes())
    assert_equal(_echoed_header(response, "Content-Type"), "text/plain")


def test_put_mutable_span_sends_raw_bytes() raises -> None:
    # A mutable span used to resolve to the generic JSON overload and arrive as `[0,1,255]`.
    var payload = _binary_payload()
    var session = Session()
    var response = session.put(ECHO, data=Span(payload), headers={"Content-Type": "application/octet-stream"})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_data(response), BINARY_DATA_URL)
    assert_equal(_echoed_header(response, "Content-Type"), "application/octet-stream")


def test_list_of_bytes_sends_raw_bytes() raises -> None:
    # Used to be serialized to JSON, and arrive as `[0,1,255]`.
    var headers = {"Content-Type": "application/octet-stream"}
    var session = Session()
    assert_equal(_echoed_data(session.post(ECHO, data=_binary_payload(), headers=headers.copy())), BINARY_DATA_URL)
    assert_equal(_echoed_data(floki.put(ECHO, data=_binary_payload(), headers=headers.copy())), BINARY_DATA_URL)
    var streamed = session.post[stream=True](ECHO, data=_binary_payload(), headers=headers^)
    var received = List[Byte]()
    while case .some(chunk) = streamed.next_chunk():
        received.extend(chunk.copy())
    assert_true(BINARY_DATA_URL in String(from_utf8=received))


def test_empty_list_of_bytes_sends_nothing() raises -> None:
    var session = Session()
    var response = session.put(ECHO, data=List[Byte]())
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Length"), "0")


def test_none_sends_an_empty_body() raises -> None:
    # Used to be serialized to JSON, and arrive as `null`.
    var session = Session()
    var response = session.post(ECHO, data=None)
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_data(response), "")
    assert_equal(_echoed_header(response, "Content-Length"), "0")
    # Not JSON, nor libcurl's default for a POST.
    _assert_no_content_type(response)
    var empty = List[Byte]()
    var from_span = session.post(ECHO, data=Span(empty))
    _assert_no_content_type(from_span)
    assert_equal(_echoed_header(floki.put(ECHO, data=None), "Content-Length"), "0")
    assert_equal(session.send[.head](String(TEST_ENDPOINT, "/head"), {}, None).status, Status.OK)
    # The literal's type is not `NoneType`, so both have to work.
    assert_equal(_echoed_header(session.post(ECHO, data=NoneType()), "Content-Length"), "0")
    var streamed = session.patch[stream=True](ECHO, data=None)
    assert_equal(streamed.status, Status.OK)


def test_other_lists_are_sent_as_json() raises -> None:
    var numbers: List[Int] = [1, 2, 3]
    var session = Session()
    var response = session.post(ECHO, data=numbers)
    assert_equal(_echoed_header(response, "Content-Type"), "application/json")
    assert_equal(_echoed_header(response, "Content-Length"), "7")
    var words: List[String] = ["a", "b"]
    response = floki.put(ECHO, data=words)
    assert_equal(_echoed_header(response, "Content-Type"), "application/json")
    assert_equal(_echoed_header(response, "Content-Length"), "9")


def test_post_string_bytes_sends_raw_bytes() raises -> None:
    var body = String("<Delete><Object><Key>a</Key></Object></Delete>")
    var session = Session()
    var response = session.post(ECHO, data=body.as_bytes(), headers={"Content-Type": "application/xml"})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Type"), "application/xml")
    assert_equal(_echoed_header(response, "Content-Length"), String(body.byte_length()))


def test_patch_mutable_span_sends_raw_bytes() raises -> None:
    var payload = _binary_payload()
    var session = Session()
    var response = session.patch(ECHO, data=Span(payload), headers={"Content-Type": "application/octet-stream"})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_data(response), BINARY_DATA_URL)


def test_free_function_put_mutable_span_sends_raw_bytes() raises -> None:
    var payload = _binary_payload()
    var response = floki.put(ECHO, data=Span(payload), headers={"Content-Type": "application/octet-stream"})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_data(response), BINARY_DATA_URL)


def test_put_empty_body() raises -> None:
    # Used to crash inside libcurl: the post fields pointed at a destroyed temporary.
    var empty = List[Byte]()
    var session = Session()
    var response = session.put(ECHO, data=Span(empty))
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_data(response), "")
    assert_equal(_echoed_header(response, "Content-Length"), "0")


def test_post_empty_body_is_not_chunked() raises -> None:
    # Used to fall back to `Transfer-Encoding: chunked` with `Expect: 100-continue`.
    var empty = List[Byte]()
    var session = Session()
    var response = session.send[.post](ECHO, {}, RequestData(ImmSpan(empty)))
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Length"), "0")
    match response.as_json()["headers"]:
        case .object(obj):
            assert_false("Transfer-Encoding" in obj)
        case _:
            raise Error("Expected object.")


def test_patch_empty_body() raises -> None:
    var empty = List[Byte]()
    var session = Session()
    var response = session.patch(ECHO, data=Span(empty))
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Length"), "0")


def test_post_string_sends_its_bytes() raises -> None:
    # A String used to be serialized to JSON, quotes and all.
    var body = "<a>b</a>"
    var session = Session()
    var response = session.post(ECHO, data=body, headers={"Content-Type": "application/xml"})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Type"), "application/xml")
    assert_equal(_echoed_header(response, "Content-Length"), String(body.byte_length()))
    response = floki.put(ECHO, data=body)
    assert_equal(_echoed_header(response, "Content-Length"), String(body.byte_length()))


def test_post_string_span_sends_its_bytes() raises -> None:
    var body = "<a>b</a>"
    var session = Session()
    var response = session.post(ECHO, data=StringSpan(body))
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Length"), String(body.byte_length()))
    # Slices and static strings are string spans too.
    response = session.post(ECHO, data=body[byte=0:3])
    assert_equal(_echoed_header(response, "Content-Length"), "3")
    response = floki.patch(ECHO, data=StaticString("abcd"))
    assert_equal(_echoed_header(response, "Content-Length"), "4")


def test_post_static_string_sends_its_bytes() raises -> None:
    comptime body = "<a>b</a>"
    var session = Session()
    var response = session.post(ECHO, data=body)
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Length"), String(body.byte_length()))
    # Slices and static strings are string spans too.
    response = session.post(ECHO, data=body[byte=0:3])
    assert_equal(_echoed_header(response, "Content-Length"), "3")
    response = floki.patch(ECHO, data=StaticString("abcd"))
    assert_equal(_echoed_header(response, "Content-Length"), "4")


def test_send_takes_any_payload() raises -> None:
    var session = Session()
    var response = session.send[.put](ECHO, {}, String("hello"))
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Length"), "5")
    response = session.send[.post](ECHO, {}, FormData({"a": "b"}))
    assert_equal(_echoed_header(response, "Content-Type"), "application/x-www-form-urlencoded")


def test_put_form_data() raises -> None:
    # PUT and PATCH had no form data overload before they took any payload.
    var session = Session()
    var response = session.put(ECHO, data=FormData({"a": "b c"}))
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Type"), "application/x-www-form-urlencoded")
    assert_equal(_echoed_header(response, "Content-Length"), "5")


@fieldwise_init
struct _Lines(Payload):
    """A payload defined outside floki."""

    var lines: List[String]

    def content_type(self) -> Optional[StaticString]:
        return StaticString("text/plain")

    def owned_body(self) raises -> RequestBody:
        return RequestBody(List[Byte](String("\n").join(self.lines).as_bytes()))

    def borrowed_body[
        value_origin: ImmOrigin, //
    ](ref[value_origin] self, mut storage: RequestBody) raises -> RequestData[
        ImmOrigin(origin_of(value_origin, storage))
    ]:
        storage = self.owned_body()
        return storage.view().unsafe_origin_cast[ImmOrigin(origin_of(value_origin, storage))]()


def test_post_a_payload_of_its_own() raises -> None:
    var session = Session()
    var response = session.post(ECHO, data=_Lines(["a", "bc"]))
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed_header(response, "Content-Type"), "text/plain")
    assert_equal(_echoed_header(response, "Content-Length"), "4")
    # A content type set on the request wins.
    response = session.post(ECHO, data=_Lines(["a"]), headers={"Content-Type": "text/csv"})
    assert_equal(_echoed_header(response, "Content-Type"), "text/csv")


def test_dot_segments_are_collapsed_by_default() raises -> None:
    # httpbingo redirects a path with dot segments to its cleaned form, so a 200 means
    # libcurl already collapsed `/a/../b` before sending.
    var session = Session(allow_redirects=False)
    assert_equal(session.get(ECHO + "/a/../b").status, Status.OK)


def test_path_as_is_sends_dot_segments() raises -> None:
    var session = Session(allow_redirects=False, path_as_is=True)
    assert_equal(session.get(ECHO + "/a/../b").status, Status.TEMPORARY_REDIRECT)
    # The option is reapplied after the handle is reset between requests.
    assert_equal(session.get(ECHO + "/c/./d").status, Status.TEMPORARY_REDIRECT)


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())

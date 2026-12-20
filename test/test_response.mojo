from floki.body import Body
from floki.cookie.cookie_jar import CookieJar
from floki.http import Protocol, Status
from floki.response import Response
from std.testing import TestSuite, assert_equal, assert_true
from harness import run_suite


# === Status ===


def test_status_from_int_200() raises -> None:
    var s = Status(200)
    assert_true(s == Status.OK)


def test_status_from_int_201() raises -> None:
    var s = Status(201)
    assert_true(s == Status.CREATED)


def test_status_from_int_404() raises -> None:
    var s = Status(404)
    assert_true(s == Status.NOT_FOUND)


def test_status_from_int_500() raises -> None:
    var s = Status(500)
    assert_true(s == Status.INTERNAL_ERROR)


def test_status_from_int_unknown_is_best_effort() raises -> None:
    # Unrecognized codes must not raise; the raw code is preserved and the
    # reason phrase falls back to "Unknown" so uncommon/vendor codes stay usable.
    var s = Status(999)
    assert_equal(s.code, 999)
    assert_equal(String(s.message), "Unknown")


def test_status_equality() raises -> None:
    assert_true(Status.OK == Status.OK)
    assert_true(not (Status.OK == Status.NOT_FOUND))


def test_status_eq_int() raises -> None:
    assert_true(Status.OK == 200)
    assert_true(not (Status.OK == 201))


def test_status_write_to_ok() raises -> None:
    assert_equal(String(Status.OK), "200 OK")


def test_status_write_to_not_found() raises -> None:
    assert_equal(String(Status.NOT_FOUND), "404 Not Found")


# === Protocol ===


def test_protocol_from_string_http() raises -> None:
    var p = Protocol("http")
    assert_true(p == Protocol.HTTP)


def test_protocol_from_string_https() raises -> None:
    var p = Protocol("https")
    assert_true(p == Protocol.HTTPS)


def test_protocol_invalid_raises() raises -> None:
    var raised = False
    try:
        var _ = Protocol("ftp")
    except:
        raised = True
    assert_true(raised)


def test_protocol_write_to_http() raises -> None:
    assert_equal(String(Protocol.HTTP), "http")


def test_protocol_write_to_https() raises -> None:
    assert_equal(String(Protocol.HTTPS), "https")


# === Body ===


def test_body_valid_utf8_from_span() raises -> None:
    var body = Body("hello".as_bytes())
    assert_equal(len(body), 5)


def test_body_empty() raises -> None:
    var body = Body(List[Byte]())
    assert_equal(len(body), 0)


def test_body_as_text() raises -> None:
    var body = Body("hello world".as_bytes())
    assert_equal(String(body.as_text()), "hello world")


def test_body_as_bytes_len() raises -> None:
    var body = Body("hello".as_bytes())
    assert_equal(len(body.as_bytes()), 5)


def test_body_len() raises -> None:
    var body = Body("hello".as_bytes())
    assert_equal(len(body), 5)


struct TestJSON(Defaultable, Deinitable, Movable):
    var name: String

    def __init__(out self):
        self.name = ""


def test_body_as_json_object() raises -> None:
    var body = Body('{"name": "floki"}'.as_bytes())
    assert_equal(body.as[TestJSON]().name, "floki")


def test_body_as_json_empty_raises() raises -> None:
    var raised = False
    var body = Body(List[Byte]())
    try:
        var _ = body.as[TestJSON]()
    except:
        raised = True
    assert_true(raised)


def test_body_consume() raises -> None:
    var body = Body("hello".as_bytes())
    var bytes = body^.take_bytes()
    assert_equal(len(bytes), 5)


# === Response ===


def test_http_response_take_body_moves_the_bytes() raises -> None:
    var body: List[Byte] = [0x00, 0x01, 0xFF]
    var address = Int(body.unsafe_ptr())
    var response = Response(body=body^, cookies=CookieJar(), status=Status.OK, protocol=Protocol.HTTPS)
    var taken = response^.take_body()
    assert_equal(len(taken), 3)
    assert_equal(Int(taken[2]), 0xFF)
    # The same allocation comes back: nothing was copied.
    assert_equal(Int(taken.unsafe_ptr()), address)


def test_http_response_is_ok_true() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.OK,
        protocol=Protocol.HTTPS,
    )
    assert_true(response.is_ok())


def test_http_response_is_ok_false_for_201() raises -> None:
    # is_ok() only matches status 200 exactly — 201 Created also returns False
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.CREATED,
        protocol=Protocol.HTTPS,
    )
    assert_true(not response.is_ok())


def test_http_response_is_ok_false_for_404() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.NOT_FOUND,
        protocol=Protocol.HTTPS,
    )
    assert_true(not response.is_ok())


def test_http_response_is_redirect_301() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.MOVED_PERMANENTLY,
        protocol=Protocol.HTTP,
    )
    assert_true(response.is_redirect())


def test_http_response_is_redirect_302() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.FOUND,
        protocol=Protocol.HTTP,
    )
    assert_true(response.is_redirect())


def test_http_response_is_redirect_307() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.TEMPORARY_REDIRECT,
        protocol=Protocol.HTTP,
    )
    assert_true(response.is_redirect())


def test_http_response_is_redirect_308() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.PERMANENT_REDIRECT,
        protocol=Protocol.HTTP,
    )
    assert_true(response.is_redirect())


def test_http_response_is_not_redirect_200() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.OK,
        protocol=Protocol.HTTPS,
    )
    assert_true(not response.is_redirect())


def test_http_response_raise_for_status_passes_on_200() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.OK,
        protocol=Protocol.HTTPS,
    )
    try:
        response.raise_for_status()  # must not raise
    except e:
        raise Error(t"raise_for_status raised unexpectedly on 200 OK: {e}")


def test_http_response_raise_for_status_raises_on_404() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.NOT_FOUND,
        protocol=Protocol.HTTPS,
    )
    try:
        response.raise_for_status()
    except HTTPError:
        return

    raise Error("raise_for_status did not raise on 404")


def test_http_response_raise_for_status_raises_on_500() raises -> None:
    var response = Response(
        body=List[Byte](),
        cookies=CookieJar(),
        status=Status.INTERNAL_ERROR,
        protocol=Protocol.HTTP,
    )
    try:
        response.raise_for_status()
    except:
        return

    raise Error("raise_for_status did not raise on 500")


# === Response ergonomics ===


def _response(var body: List[Byte], status: Status, var headers: Dict[String, String] = {}) raises -> Response:
    return Response(body=body^, cookies=CookieJar(), status=status, protocol=Protocol.HTTPS, headers=headers^)


def test_is_success_for_2xx() raises -> None:
    assert_true(_response(List[Byte](), Status.OK).is_success())
    assert_true(_response(List[Byte](), Status.CREATED).is_success())
    assert_true(_response(List[Byte](), Status.NO_CONTENT).is_success())


def test_is_success_false_for_non_2xx() raises -> None:
    assert_true(not _response(List[Byte](), Status.MOVED_PERMANENTLY).is_success())
    assert_true(not _response(List[Byte](), Status.NOT_FOUND).is_success())
    assert_true(not _response(List[Byte](), Status.INTERNAL_ERROR).is_success())


def test_is_client_error() raises -> None:
    assert_true(_response(List[Byte](), Status.NOT_FOUND).is_client_error())
    assert_true(not _response(List[Byte](), Status.OK).is_client_error())
    assert_true(not _response(List[Byte](), Status.INTERNAL_ERROR).is_client_error())


def test_is_server_error() raises -> None:
    assert_true(_response(List[Byte](), Status.INTERNAL_ERROR).is_server_error())
    assert_true(not _response(List[Byte](), Status.NOT_FOUND).is_server_error())


def test_is_informational() raises -> None:
    assert_true(_response(List[Byte](), Status.CONTINUE).is_informational())
    assert_true(not _response(List[Byte](), Status.OK).is_informational())


def test_raise_for_status_passes_on_201() raises -> None:
    # 201 Created is a success and must not raise (regression test for the old 200-only bug).
    _response(List[Byte](), Status.CREATED).raise_for_status()


def test_raise_for_status_passes_on_204() raises -> None:
    _response(List[Byte](), Status.NO_CONTENT).raise_for_status()


def test_response_bool() raises -> None:
    assert_true(Bool(_response(List[Byte](), Status.OK)))
    assert_true(not Bool(_response(List[Byte](), Status.NOT_FOUND)))


def test_response_reason() raises -> None:
    assert_equal(_response(List[Byte](), Status.NOT_FOUND).reason(), String("Not Found"))


def test_response_as_text() raises -> None:
    var response = _response(List[Byte](String("hello world").as_bytes()), Status.OK)
    assert_equal(String(response.as_text()), "hello world")


def test_response_bytes() raises -> None:
    var response = _response(List[Byte](String("hello").as_bytes()), Status.OK)
    assert_equal(len(response.as_bytes()), 5)


def test_response_json_dynamic() raises -> None:
    var response = _response(List[Byte](String('{"name": "floki", "n": 7}').as_bytes()), Status.OK)
    var j = response.as_json()
    assert_true("name" in j)
    match j["name"]:
        case .string(s):
            assert_equal(s, "floki")
        case _:
            raise Error("Expected string.")


def test_response_as_json_typed() raises -> None:
    var response = _response(List[Byte](String('{"name": "floki"}').as_bytes()), Status.OK)
    assert_equal(response.as[TestJSON]().name, "floki")


def test_response_header_case_insensitive() raises -> None:
    var response = _response(List[Byte](), Status.OK, headers={"content-type": "application/json"})
    assert_equal(response.header("Content-Type"), String("application/json"))
    assert_equal(response.content_type(), String("application/json"))
    assert_equal(response.header("X-Missing", "fallback"), String("fallback"))


def test_raise_for_status_cuts_body_between_characters() raises -> None:
    # One ASCII byte, then two-byte characters: byte 512 falls inside one of them.
    var text = String("a")
    for _ in range(400):
        text += "é"
    var response = Response(
        body=List[Byte](text.as_bytes()),
        cookies=CookieJar(),
        status=Status.INTERNAL_ERROR,
        protocol=Protocol.HTTPS,
    )
    try:
        response.raise_for_status()
    except e:
        assert_equal(e.body.byte_length(), 511)
        assert_true(text.startswith(e.body))
        return
    raise Error("Expected an HTTPError.")


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())

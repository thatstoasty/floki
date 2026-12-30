from floki.forms import FormData
from floki.http import RequestMethod, Status
from floki.session import Session
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from harness import TEST_ENDPOINT, run_suite

import floki


# httpbingo accepts QUERY on these endpoints, and echoes the method and body it received.
comptime ECHO = String(TEST_ENDPOINT, "/anything")
comptime REDIRECT = String(TEST_ENDPOINT, "/redirect-to?url=/anything&status_code=")


@fieldwise_init
struct Filter(Copyable):
    var limit: Int


def _echoed(response: floki.Response, key: String) raises -> String:
    match response.as_json()[key]:
        case .string(s):
            return s
        case _:
            raise Error("Expected string.")


def _echoed_content_type(response: floki.Response) raises -> String:
    match response.as_json()["headers"]["Content-Type"][0]:
        case .string(s):
            return s
        case _:
            raise Error("Expected string.")


def _assert_query_repeated(status_code: String) raises:
    var session = Session()
    var response = session.query(REDIRECT + status_code, data={"a": 1})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed(response, "data"), '{"a":1}')
    assert_equal(_echoed_content_type(response), "application/json")


def test_request_method_from_string() raises -> None:
    assert_true(RequestMethod("QUERY") == .query)


def test_request_method_writes_its_name() raises -> None:
    for name in ["GET", "POST", "PUT", "DELETE", "HEAD", "PATCH", "OPTIONS", "QUERY"]:
        assert_equal(String(RequestMethod(name)), name)


def test_query_object() raises -> None:
    var session = Session()
    var response = session.query(ECHO, data={"a": 1}, query_parameters={"page": "2"})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed(response, "data"), '{"a":1}')
    assert_equal(_echoed_content_type(response), "application/json")
    assert_true("page=2" in _echoed(response, "url"))


def test_query_struct() raises -> None:
    var session = Session()
    var response = session.query(ECHO, data=Filter(10))
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed(response, "data"), '{"limit":10}')


def test_query_form() raises -> None:
    var session = Session()
    var response = session.query(ECHO, data=FormData({"q": "foo"}))
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed(response, "data"), "q=foo")
    assert_equal(_echoed_content_type(response), "application/x-www-form-urlencoded")


def test_query_bytes() raises -> None:
    var session = Session()
    var response = session.query(
        ECHO,
        data="SELECT 1".as_bytes(),
        headers={"Content-Type": "application/sql"},
    )
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed_content_type(response), "application/sql")


def test_query_file() raises -> None:
    var session = Session()
    with open("test/integration/data/file.json", "r") as file:
        var response = session.query(ECHO, data=file, headers={"Content-Type": "application/json"})
        assert_equal(response.status, Status.OK)
        assert_equal(_echoed(response, "method"), "QUERY")
        assert_false(_echoed(response, "data") == "")


def test_free_function_query_object() raises -> None:
    var response = floki.query(ECHO, data={"a": 1}, query_parameters={"page": "2"})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed(response, "data"), '{"a":1}')
    assert_equal(_echoed_content_type(response), "application/json")
    assert_true("page=2" in _echoed(response, "url"))


def test_free_function_query_struct() raises -> None:
    var response = floki.query(ECHO, data=Filter(10))
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed(response, "data"), '{"limit":10}')


def test_free_function_query_form() raises -> None:
    var response = floki.query(ECHO, data=FormData({"q": "foo"}))
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed(response, "data"), "q=foo")


def test_free_function_query_bytes() raises -> None:
    var response = floki.query(
        ECHO,
        data="SELECT 1".as_bytes(),
        headers={"Content-Type": "application/sql"},
    )
    assert_equal(_echoed(response, "method"), "QUERY")
    assert_equal(_echoed_content_type(response), "application/sql")


def test_free_function_query_file() raises -> None:
    with open("test/integration/data/file.json", "r") as file:
        var response = floki.query(ECHO, data=file, headers={"Content-Type": "application/json"})
        assert_equal(_echoed(response, "method"), "QUERY")
        assert_false(_echoed(response, "data") == "")


# RFC 10008, section 2.5: the exceptions that turn a redirected POST into a GET do not apply.
def test_query_is_repeated_after_301() raises -> None:
    _assert_query_repeated("301")


def test_query_is_repeated_after_302() raises -> None:
    _assert_query_repeated("302")


def test_query_is_repeated_after_307() raises -> None:
    _assert_query_repeated("307")


def test_query_is_repeated_after_308() raises -> None:
    _assert_query_repeated("308")


def test_query_becomes_get_after_303() raises -> None:
    var session = Session()
    var response = session.query(REDIRECT + "303", data={"a": 1})
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed(response, "method"), "GET")
    assert_equal(_echoed(response, "data"), "")


def test_query_redirects_can_be_disabled() raises -> None:
    var session = Session()
    var response = session.query(REDIRECT + "302", data={"a": 1}, allow_redirects=False)
    assert_equal(response.status, Status.FOUND)


def test_query_settings_do_not_leak_into_the_next_request() raises -> None:
    # A redirected POST still becomes a GET, as it does without a QUERY before it.
    var session = Session()
    _ = session.query(ECHO, data={"a": 1})
    var response = session.post(REDIRECT + "302", data={"a": 1})
    assert_equal(_echoed(response, "method"), "GET")


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())

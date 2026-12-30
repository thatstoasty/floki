"""What a session puts on the wire besides the body, and what it reads back."""
from floki.cookie.cookie_jar import CookieKey
from floki.session import Session, _build_url_with_query, _check_header, _milliseconds
from mojo_curl.easy import Easy
from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true
from harness import TEST_ENDPOINT, endpoint_host, run_suite

import floki


comptime ECHO = String(TEST_ENDPOINT, "/anything")


def _echoed_header(response: floki.Response, name: String) raises -> String:
    match response.as_json()["headers"][name][0]:
        case .string(s):
            return s
        case _:
            raise Error("Expected string.")


def test_query_parameters_go_before_the_fragment() raises -> None:
    var easy = Easy()
    var query = {"a": "1", "b": "x y"}
    assert_equal(_build_url_with_query("http://h/p", query, easy), "http://h/p?a=1&b=x%20y")
    assert_equal(_build_url_with_query("http://h/p#top", query, easy), "http://h/p?a=1&b=x%20y#top")
    assert_equal(_build_url_with_query("http://h/p?c=2#top", query, easy), "http://h/p?c=2&a=1&b=x%20y#top")
    # A `?` inside the fragment does not start a query.
    assert_equal(_build_url_with_query("http://h/p#a?b", query, easy), "http://h/p?a=1&b=x%20y#a?b")


def test_query_parameters_do_not_repeat_the_separator() raises -> None:
    var easy = Easy()
    var query = {"a": "1"}
    assert_equal(_build_url_with_query("http://h/p?", query, easy), "http://h/p?a=1")
    assert_equal(_build_url_with_query("http://h/p?c=2&", query, easy), "http://h/p?c=2&a=1")


def test_positive_timeouts_never_become_unlimited() raises -> None:
    assert_equal(_milliseconds(0.0005), 1)
    assert_equal(_milliseconds(1.5), 1500)
    # 0 is how libcurl spells "no limit".
    assert_equal(_milliseconds(0), 0)


def test_header_with_line_break_is_rejected() raises -> None:
    for value in ["v\r\nX-Injected: yes", "v\nX-Injected: yes", "v\rx"]:
        with assert_raises(contains="line break"):
            _check_header("x-a", value)
    with assert_raises(contains="Header names"):
        _check_header("x-a: 1\r\nx-b", "2")
    with assert_raises(contains="Header names"):
        _check_header("x-a: 1", "2")
    _check_header("x-a", "plain: value, with punctuation")


def test_request_with_header_line_break_is_not_sent() raises -> None:
    var session = Session()
    # Nothing listens here, so a connection error would mean the request was attempted.
    with assert_raises(contains="line break"):
        _ = session.get("http://localhost:1", headers={"X-A": "v\r\nX-Injected: yes"})
    var unsafe = Session(headers={"X-A": "v\r\nX-Injected: yes"})
    with assert_raises(contains="line break"):
        _ = unsafe.get("http://localhost:1")


def test_session_content_type_is_kept_for_json() raises -> None:
    var session = Session(headers={"Content-Type": "application/vnd.api+json"})
    assert_equal(_echoed_header(session.post(ECHO, data={"a": 1}), "Content-Type"), "application/vnd.api+json")
    # The request's own header still wins.
    var response = session.post(ECHO, data={"a": 1}, headers={"Content-Type": "application/json"})
    assert_equal(_echoed_header(response, "Content-Type"), "application/json")


def test_empty_session_header_is_sent() raises -> None:
    var session = Session(headers={"X-Empty": ""})
    match session.get(ECHO).as_json()["headers"]:
        case .object(headers):
            assert_true("X-Empty" in headers)
        case _:
            raise Error("Expected object.")


def test_repeated_response_headers_are_joined() raises -> None:
    var response = floki.get(String(TEST_ENDPOINT, "/response-headers?X-Dup=one&X-Dup=two"))
    assert_equal(response.header("X-Dup"), "one, two")


def test_http_only_cookie_is_found_by_domain() raises -> None:
    var response = floki.get(
        String(TEST_ENDPOINT, "/response-headers?Set-Cookie=sid%3D1%3B%20Path%3D%2F%3B%20HttpOnly")
    )
    assert_equal(len(response.cookies), 1)
    assert_true(CookieKey("sid", endpoint_host(), String("/")) in response.cookies)


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())

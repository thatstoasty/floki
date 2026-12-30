"""Requests that are sent more than once: redirected or retried."""
from floki.http import Status
from floki.retry import Retry
from floki.session import Session
from std.testing import TestSuite, assert_equal, assert_true
from harness import TEST_ENDPOINT, run_suite

import floki


# httpbingo accepts every method on these endpoints, and echoes the method and body it received.
comptime ECHO = String(TEST_ENDPOINT, "/anything")
comptime REDIRECT = String(TEST_ENDPOINT, "/redirect-to?url=/anything&status_code=")


def _echoed(response: floki.Response, key: String) raises -> String:
    match response.as_json()[key]:
        case .string(s):
            return s
        case _:
            raise Error("Expected string.")


def _assert_echo(response: floki.Response, method: String, data: String) raises:
    assert_equal(response.status, Status.OK)
    assert_equal(_echoed(response, "method"), method)
    assert_equal(_echoed(response, "data"), data)


def _retry_once_on_success() -> Retry:
    # Retrying a 200 makes the final response the echo of the second attempt.
    return Retry(max_retries=1, status_forcelist=[200])


def test_put_and_patch_keep_their_body_after_a_redirect() raises -> None:
    var session = Session()
    for code in ["301", "302", "307", "308"]:
        var headers = {"Content-Type": "text/plain"}
        _assert_echo(session.put(REDIRECT + code, data="BODY".as_bytes(), headers=headers.copy()), "PUT", "BODY")
        _assert_echo(session.patch(REDIRECT + code, data="BODY".as_bytes(), headers=headers^), "PATCH", "BODY")


def test_delete_is_repeated_after_a_redirect() raises -> None:
    var session = Session()
    for code in ["301", "302", "307", "308"]:
        _assert_echo(session.delete(REDIRECT + code), "DELETE", "")


def test_303_is_followed_with_a_get() raises -> None:
    var session = Session()
    _assert_echo(session.put(REDIRECT + "303", data="BODY".as_bytes()), "GET", "")
    _assert_echo(session.patch(REDIRECT + "303", data="BODY".as_bytes()), "GET", "")
    _assert_echo(session.delete(REDIRECT + "303"), "GET", "")


def test_file_is_sent_again_after_a_redirect() raises -> None:
    var session = Session()
    var content: String
    with open("test/integration/data/file.json", "r") as f:
        content = f.read()
    var headers = {"Content-Type": "text/plain"}
    with open("test/integration/data/file.json", "r") as f:
        _assert_echo(session.put(REDIRECT + "307", data=f, headers=headers.copy()), "PUT", content)
    with open("test/integration/data/file.json", "r") as f:
        _assert_echo(session.post(REDIRECT + "307", data=f, headers=headers.copy()), "POST", content)
    with open("test/integration/data/file.json", "r") as f:
        _assert_echo(session.query(REDIRECT + "302", data=f, headers=headers^), "QUERY", content)


def test_file_is_sent_again_on_retry() raises -> None:
    var session = Session(retry=_retry_once_on_success())
    var content: String
    with open("test/integration/data/file.json", "r") as f:
        content = f.read()
    with open("test/integration/data/file.json", "r") as f:
        _assert_echo(session.post(ECHO, data=f, headers={"Content-Type": "text/plain"}), "POST", content)


def test_retried_file_starts_where_the_first_attempt_did() raises -> None:
    var session = Session(retry=_retry_once_on_success())
    with open("test/integration/data/file.json", "r") as f:
        _ = f.seek(5)
        var rest = f.read()
        _ = f.seek(5)
        assert_true(rest.byte_length() > 0)
        _assert_echo(session.post(ECHO, data=f, headers={"Content-Type": "text/plain"}), "POST", rest)


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())

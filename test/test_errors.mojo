from floki.errors import RequestError
from floki.session import Session
from floki.timeout import Timeout
from mojo_curl.easy import Result
from std.testing import TestSuite, assert_equal, assert_true
from harness import TEST_ENDPOINT, run_suite


def _kind(e: RequestError) -> String:
    match e:
        case .connection(_):
            return "connection"
        case .timeout(_):
            return "timeout"
        case .tls(_):
            return "tls"
        case .too_many_redirects(_):
            return "too_many_redirects"
        case .transport(_):
            return "transport"
        case .other(_):
            return "other"


def test_request_error_classifies_result_codes() raises -> None:
    assert_equal(_kind(RequestError(Result.OPERATION_TIMEDOUT)), "timeout")
    for code in [
        Result.COULDNT_CONNECT,
        Result.COULDNT_RESOLVE_HOST,
        Result.COULDNT_RESOLVE_PROXY,
        Result.GOT_NOTHING,
        Result.SEND_ERROR,
        Result.RECV_ERROR,
    ]:
        assert_equal(_kind(RequestError(code)), "connection")
    for code in [
        Result.SSL_CONNECT_ERROR,
        Result.PEER_FAILED_VERIFICATION,
        Result.SSL_CERT_PROBLEM,
        Result.SSL_CACERT_BAD_FILE,
    ]:
        assert_equal(_kind(RequestError(code)), "tls")
    assert_equal(_kind(RequestError(Result.TOO_MANY_REDIRECTS)), "too_many_redirects")
    assert_equal(_kind(RequestError(Result.WRITE_ERROR)), "transport")


def test_request_error_carries_result_code() raises -> None:
    var e = RequestError(Result.COULDNT_RESOLVE_HOST)
    guard case .connection(code) = e else:
        raise Error("Expected a connection error.")
    assert_true(code == Result.COULDNT_RESOLVE_HOST)


def test_request_error_from_string_wraps_error() raises -> None:
    var e = RequestError(String("Failed to serialize data to JSON"))
    assert_equal(_kind(e), "other")
    assert_equal(String(e), "Failed to serialize data to JSON")
    assert_equal(String(e.to_error()), "Failed to serialize data to JSON")


def test_request_error_writes_message() raises -> None:
    var e = RequestError(Result.OPERATION_TIMEDOUT)
    assert_equal(String(e), "TimeoutError: The request exceeded its configured timeout.")
    assert_equal(String(e.to_error()), String(e))


def test_too_many_redirects_is_reported() raises -> None:
    # libcurl gives up after 30 redirects.
    var session = Session()
    try:
        _ = session.get(String(TEST_ENDPOINT, "/redirect/40"))
    except e:
        assert_equal(_kind(e), "too_many_redirects")
        return
    raise Error("Expected the request to fail.")


def test_refused_connection_raises_connection_error() raises -> None:
    var session = Session()
    try:
        _ = session.get("http://localhost:1")
    except e:
        assert_equal(_kind(e), "connection")
        return
    raise Error("Expected the request to fail.")


def test_timeout_raises_timeout_error() raises -> None:
    var session = Session(timeout=Timeout(total=1))
    try:
        _ = session.get(String(TEST_ENDPOINT, "/delay/3"))
    except e:
        assert_equal(_kind(e), "timeout")
        return
    raise Error("Expected the request to time out.")


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())

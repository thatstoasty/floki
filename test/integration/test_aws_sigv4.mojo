"""AWS SigV4 signing. The tests use `sigv4_server.py`, which `main` starts and which checks each signature itself."""
import floki
from floki.auth import AwsSigV4Auth
from floki.http import Status
from floki.retry import Retry
from floki.session import Session
from harness import run_suite
from std.os import getenv, makedirs, remove, setenv, unsetenv
from std.pathlib import Path
from std.subprocess import run
from std.testing import TestSuite, assert_equal, assert_false, assert_raises, assert_true


comptime SERVER = "FLOKI_SIGV4_SERVER"
"""The environment variable with the local server's base URL."""
comptime SECRET = "secret/with:odd+chars"
"""The secret access key that `sigv4_server.py` checks signatures with."""
comptime FILE = "test/integration/data/file.txt"
"""A file to send."""


def _url(path: String) -> String:
    return getenv(SERVER) + path


def _auth(service: String, token: Optional[String] = None) -> AwsSigV4Auth:
    return AwsSigV4Auth("AKID", SECRET, region="us-east-1", service=service, session_token=token.copy())


def _field(answer: String, name: String) raises -> String:
    """Returns one of the values in the server's answer."""
    for line in answer.splitlines():
        if line.startswith(name + "="):
            return String(line.removeprefix(name + "="))
    raise Error(t"No {name} in: {answer}")


def _assert_valid(answer: String) raises:
    assert_equal(_field(answer, "signature"), "valid", answer)


def test_signs_json() raises -> None:
    var response = floki.post(
        _url("/"),
        headers={"X-Amz-Target": "DynamoDB_20120810.ListTables", "Content-Type": "application/x-amz-json-1.0"},
        data={"Limit": 10},
        auth=_auth("dynamodb"),
    )
    var answer = String(response.body.as_text())
    _assert_valid(answer)
    assert_true(_field(answer, "credential").startswith("AKID/"), answer)
    assert_true(_field(answer, "credential").endswith("/us-east-1/dynamodb/aws4_request"), answer)


def test_wrong_secret_is_detected() raises -> None:
    # Checks the server, which the other tests rely on.
    var auth = AwsSigV4Auth("AKID", "wrong", region="us-east-1", service="dynamodb")
    assert_equal(_field(String(floki.get(_url("/"), auth=auth).body.as_text()), "signature"), "wrong")


def test_signs_every_method() raises -> None:
    var session = Session()
    for service in ["s3", "lambda"]:
        var auth = _auth(service)
        var body = String("some bytes")
        _assert_valid(String(session.get(_url("/a"), auth=auth).body.as_text()))
        _assert_valid(String(session.post(_url("/a"), data=body.as_bytes(), auth=auth).body.as_text()))
        _assert_valid(String(session.put(_url("/a"), data=body.as_bytes(), auth=auth).body.as_text()))
        _assert_valid(String(session.put(_url("/a"), data="".as_bytes(), auth=auth).body.as_text()))
        _assert_valid(String(session.patch(_url("/a"), data=body.as_bytes(), auth=auth).body.as_text()))
        _assert_valid(String(session.delete(_url("/a"), auth=auth).body.as_text()))
        _assert_valid(String(session.options(_url("/a"), auth=auth).body.as_text()))
        assert_equal(session.head(_url("/a"), auth=auth).headers["X-Signature"], "valid")


def test_signs_paths_and_queries() raises -> None:
    var session = Session()
    for service in ["s3", "execute-api"]:
        for path in ["/a%20b/c%3Ad", "/a+b=(1)/%C3%A9.txt", "/a?z=1&b=&a=x%2By"]:
            _assert_valid(String(session.get(_url(path), auth=_auth(service)).body.as_text()))
        var response = session.get(
            _url("/a"), query_parameters={"z": "x y+z/é", "b": "", "a": "1=2&3"}, auth=_auth(service)
        )
        _assert_valid(String(response.body.as_text()))


def test_signs_session_headers() raises -> None:
    var session = Session(headers={"X-Amz-Meta-Color": "blue  green"})
    _assert_valid(String(session.get(_url("/a"), auth=_auth("s3")).body.as_text()))


def test_session_token() raises -> None:
    var session = Session()
    var answer = String(session.get(_url("/a"), auth=_auth("s3", String("TOKEN=="))).body.as_text())
    _assert_valid(answer)
    assert_equal(_field(answer, "x-amz-security-token"), "TOKEN==")
    # Neither the signing nor the token carries over to the session's next request.
    answer = String(session.get(_url("/a")).body.as_text())
    assert_equal(_field(answer, "signature"), "none")
    assert_equal(_field(answer, "x-amz-security-token"), "-")


def test_retries_and_streams_are_signed() raises -> None:
    # `/flaky` answers 503 twice, but 403 as soon as a signature is wrong.
    var session = Session(retry=Retry(max_retries=2, status_forcelist=[503]))
    var response = session.get(_url("/flaky"), auth=_auth("lambda"))
    assert_equal(response.status, Status.OK)
    var stream = session.post[stream=True](_url("/flaky"), data="body".as_bytes(), auth=_auth("lambda"))
    assert_equal(stream.status, Status.OK)
    _assert_valid(String(stream.read().as_text()))


def test_redirects_need_opting_in() raises -> None:
    # Following this one sends the token to another host.
    var session = Session()
    var auth = _auth("lambda", String("TOKEN"))
    assert_equal(session.get(_url("/redirect"), auth=auth).status, Status.TEMPORARY_REDIRECT)
    var stream = session.get[stream=True](_url("/redirect"), auth=auth)
    assert_equal(stream.status, Status.TEMPORARY_REDIRECT)
    _ = stream.read()

    var answer = String(session.get(_url("/redirect"), auth=auth, allow_redirects=True).body.as_text())
    assert_equal(_field(answer, "path"), "/landed")
    # Other requests still follow them.
    assert_equal(session.get(_url("/redirect")).status, Status.OK)


def test_file_to_s3() raises -> None:
    var content = Path(FILE).read_text()
    var session = Session()
    with open(FILE, "r") as f:
        var answer = String(session.put(_url("/bucket/key"), data=f, auth=_auth("s3")).body.as_text())
        _assert_valid(answer)
        assert_equal(_field(answer, "x-amz-content-sha256"), "UNSIGNED-PAYLOAD")
        # S3 rejects an upload without a length.
        assert_equal(_field(answer, "content-length"), String(content.byte_length()))
        assert_equal(_field(answer, "transfer-encoding"), "-")


def test_file_to_other_services_needs_its_hash() raises -> None:
    var session = Session()
    with open(FILE, "r") as f:
        with assert_raises(contains="X-Amz-Content-Sha256"):
            _ = session.post(_url("/a"), data=f, auth=_auth("lambda"))
        var digest = run(String("python3 -c \"import hashlib; print(hashlib.sha256(open('", FILE, "','rb').read()).hexdigest())\""))
        var response = session.post(
            _url("/a"), data=f, headers={"X-Amz-Content-Sha256": String(digest.strip())}, auth=_auth("lambda")
        )
        _assert_valid(String(response.body.as_text()))


def test_file_length() raises -> None:
    var session = Session()
    var content = Path(FILE).read_text()
    with open(FILE, "r") as f:
        for _ in range(2):  # Finding the size does not move the caller's position.
            var answer = String(session.post(_url("/a"), data=f).body.as_text())
            assert_equal(_field(answer, "content-length"), String(content.byte_length()))
        _ = f.seek(3)
        var rest = String(session.put(_url("/a"), data=f).body.as_text())
        assert_equal(_field(rest, "content-length"), String(content.byte_length() - 3))
        assert_equal(_field(rest, "body"), String(content[byte=3:].splitlines()[0]))
        var stream = session.post[stream=True](_url("/a"), data=f)
        assert_equal(_field(String(stream.read().as_text()), "content-length"), String(content.byte_length() - 3))

    var path = getenv("FLOKI_SIGV4_FILE")
    Path(path).write_text("")
    with open(path, "r") as f:
        assert_equal(_field(String(session.post(_url("/a"), data=f).body.as_text()), "content-length"), "0")
        assert_equal(_field(String(session.put(_url("/a"), data=f).body.as_text()), "content-length"), "0")
    remove(path)


def test_authorization_header_wins() raises -> None:
    var response = floki.get(_url("/a"), headers={"Authorization": "mine"}, auth=_auth("s3", String("TOKEN")))
    var answer = String(response.body.as_text())
    assert_equal(_field(answer, "signature"), "none")
    assert_equal(_field(answer, "x-amz-security-token"), "-")


def test_invalid_region_or_service() raises -> None:
    for region in ["", "us:east", "x" * 65]:
        with assert_raises(contains="Not a valid AWS region"):
            _ = floki.get(_url("/a"), auth=AwsSigV4Auth("AKID", SECRET, region=region, service="s3"))
    with assert_raises(contains="Not a valid AWS service"):
        _ = floki.get(_url("/a"), auth=_auth(""))


def test_path_as_is_is_rejected() raises -> None:
    var session = Session(path_as_is=True)
    with assert_raises(contains="path-as-is"):
        _ = session.get(_url("/a"), auth=_auth("s3"))


def test_from_env() raises -> None:
    var names: List[String] = [
        "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN", "AWS_REGION", "AWS_DEFAULT_REGION"
    ]
    for name in names:
        _ = unsetenv(name)
    with assert_raises(contains="AWS_ACCESS_KEY_ID"):
        _ = AwsSigV4Auth.from_env(service="s3")

    _ = setenv("AWS_ACCESS_KEY_ID", "AKID")
    _ = setenv("AWS_SECRET_ACCESS_KEY", SECRET)
    with assert_raises(contains="No AWS region"):
        _ = AwsSigV4Auth.from_env(service="s3")

    _ = setenv("AWS_DEFAULT_REGION", "eu-west-1")
    _ = setenv("AWS_SESSION_TOKEN", "")
    var auth = AwsSigV4Auth.from_env(service="s3")
    assert_equal(auth.region, "eu-west-1")
    assert_false(auth.session_token)

    _ = setenv("AWS_REGION", "eu-west-2")
    _ = setenv("AWS_SESSION_TOKEN", "TOKEN")
    auth = AwsSigV4Auth.from_env(service="s3")
    assert_equal(auth.region, "eu-west-2")
    assert_equal(auth.session_token.or_else(""), "TOKEN")
    _assert_valid(String(floki.get(_url("/a"), auth=auth).body.as_text()))
    assert_equal(AwsSigV4Auth.from_env(service="s3", region="us-west-2").region, "us-west-2")


def main() raises -> None:
    # The tests write files there.
    makedirs("build", exist_ok=True)
    var port = run("python3 test/integration/sigv4_server.py").strip()
    _ = setenv(SERVER, String("http://127.0.0.1:", port))
    _ = setenv("FLOKI_SIGV4_FILE", String("build/sigv4-", port, ".bin"))
    try:
        run_suite(TestSuite.discover_tests[__functions_in_module()]())
    finally:
        _ = floki.get(_url("/shutdown"))

import emberjson
from floki.cookie.cookie_jar import CookieKey
from floki.http import Protocol, Status
from floki.session import Session
from std.pathlib import Path
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.utils import Variant
from harness import TEST_ENDPOINT, endpoint_host, run_suite

from floki.cookie.cookie import Cookie


comptime TODO = String(
    TEST_ENDPOINT, "/base64/eyJ1c2VySWQiOjEsImlkIjoxLCJ0aXRsZSI6ImRlbGVjdHVzIGF1dCBhdXRlbSIsImNvbXBsZXRlZCI6ZmFsc2V9"
)
"""Replies with the JSON encoded in the URL:
`{"userId":1,"id":1,"title":"delectus aut autem","completed":false}`."""


@fieldwise_init
struct Todo(Defaultable, Equatable, Writable):
    var userId: Int
    var id: Int
    var title: String
    var completed: Bool

    def __init__(out self):
        self.userId = 0
        self.id = 0
        self.title = ""
        self.completed = False


def test_get() raises -> None:
    var session = Session()
    var response = session.get(TODO)
    assert_equal(response.status, Status.OK)

    var todo = response.body.as[Todo]()
    assert_equal(todo.userId, 1)
    assert_equal(todo.id, 1)
    assert_equal(todo.title, "delectus aut autem")
    assert_equal(todo.completed, False)


@fieldwise_init
struct Record(Defaultable, Equatable, Writable):
    var userId: Int
    var body: String
    var title: String
    var active: Bool

    def __init__(out self):
        self.userId = 0
        self.body = ""
        self.title = ""
        self.active = False


@fieldwise_init
struct ServerPostResponse(Defaultable, Equatable, Writable):
    var args: Dict[String, String]
    var headers: Dict[String, emberjson.Value]
    var method: String
    var origin: String
    var url: String
    var data: String
    var files: Dict[String, String]
    var form: Dict[String, String]
    var json: Record

    def __init__(out self):
        self.args = Dict[String, String]()
        self.headers = Dict[String, emberjson.Value]()
        self.method = ""
        self.origin = ""
        self.url = ""
        self.data = ""
        self.files = Dict[String, String]()
        self.form = Dict[String, String]()
        self.json = Record()


def test_post() raises -> None:
    var session = Session()
    var response = session.post(
        String(TEST_ENDPOINT, "/post"),
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
            "User-Agent": "floki-test-client/0.1",
        },
        data={"title": "booggg", "body": "bar", "userId": 1, "active": True},
    )

    assert_equal(response.status, Status.OK)  # Should be 201, but httpbingo returns 200?

    var post_response = response.body.as[ServerPostResponse]()
    assert_equal(post_response.json.userId, 1)
    assert_equal(post_response.json.body, "bar")
    assert_equal(post_response.json.title, "booggg")
    assert_equal(post_response.json.active, True)


struct Echo[T: Movable & Deinitable & Defaultable](Defaultable):
    """The part of the server's echo that holds the JSON body it was sent."""

    var json: Self.T

    def __init__(out self):
        self.json = Self.T()


struct Content(Defaultable, Equatable, Writable):
    var recently_edited: List[String]

    def __init__(out self):
        self.recently_edited = List[String]()


struct FileContent(Defaultable, Equatable, Writable):
    var name: String
    var content: Content

    def __init__(out self):
        self.name = ""
        self.content = Content()


def test_post_file() raises -> None:
    with open("test/integration/data/file.json", "r") as f:
        var session = Session()
        var response = session.post(
            String(TEST_ENDPOINT, "/post"),
            headers={
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
            data=f,
        )
        assert_equal(response.status, Status.OK)

        var file_content = response.body.as[Echo[FileContent]]()
        assert_equal(file_content.json.name, "file.json")
        assert_equal(file_content.json.content.recently_edited, ["floki/session.mojo"])


struct PutResponse(Defaultable, Equatable, Writable):
    var key1: String
    var key2: String

    def __init__(out self):
        self.key1 = ""
        self.key2 = ""


def test_put() raises -> None:
    var session = Session()
    var response = session.put(
        String(TEST_ENDPOINT, "/put"),
        {
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        data={"key1": "updated_value1", "key2": "updated_value2"},
    )
    assert_equal(response.status, Status.OK)

    var put_response = response.body.as[Echo[PutResponse]]()
    assert_equal(put_response.json.key1, "updated_value1")
    assert_equal(put_response.json.key2, "updated_value2")


struct UpdateResponse(Defaultable, Equatable, Writable):
    var key1: String

    def __init__(out self):
        self.key1 = ""


def test_put_file() raises -> None:
    with open("test/integration/data/update.json", "r") as f:
        var session = Session()
        var response = session.put(
            String(TEST_ENDPOINT, "/put"),
            headers={
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
            data=f,
        )
        assert_equal(response.status, Status.OK)

        var put_file_response = response.body.as[Echo[UpdateResponse]]()
        assert_equal(put_file_response.json.key1, "patched_value")


def test_patch() raises -> None:
    var session = Session()
    var response = session.patch(
        String(TEST_ENDPOINT, "/patch"),
        {
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        data={"key1": "patched_value"},
    )
    assert_equal(response.status, Status.OK)

    var patched_todo = response.body.as[Echo[UpdateResponse]]()
    assert_equal(patched_todo.json.key1, "patched_value")


def test_patch_file() raises -> None:
    with open("test/integration/data/update.json", "r") as f:
        var session = Session()
        var response = session.patch(
            String(TEST_ENDPOINT, "/patch"),
            headers={
                "Content-Type": "application/json",
                "Accept": "application/json",
            },
            data=f,
        )
        assert_equal(response.status, Status.OK)

        var patched_todo = response.body.as[Echo[UpdateResponse]]()
        assert_equal(patched_todo.json.key1, "patched_value")


def test_delete() raises -> None:
    var session = Session()
    var response = session.delete(String(TEST_ENDPOINT, "/delete"))
    assert_equal(response.status, Status.OK)


def test_head() raises -> None:
    var session = Session()
    var response = session.head(String(TEST_ENDPOINT, "/head"))
    assert_equal(response.status, Status.OK)


def test_options() raises -> None:
    var session = Session()
    var response = session.options(String(TEST_ENDPOINT, "/anything"))
    assert_equal(response.status, Status.OK)
    var allowed = response.headers["access-control-allow-methods"]
    for method in ["GET", "POST", "PUT", "DELETE"]:
        assert_true(method in allowed, String(t"expected {method} in {allowed}"))


def test_cookie_parsing() raises -> None:
    var session = Session()
    var response = session.get(
        String(TEST_ENDPOINT, "/cookies/set"),
        query_parameters={"freeform": "my_val"},
    )
    assert_equal(response.status, Status.OK)
    assert_equal(response.cookies[CookieKey("freeform", endpoint_host(), path="/")].value, "my_val")


def test_session_reuse() raises -> None:
    var session = Session()
    var r1 = session.get(String(TEST_ENDPOINT, "/get"))
    assert_equal(r1.status, Status.OK)
    var r2 = session.get(String(TEST_ENDPOINT, "/get"))
    assert_equal(r2.status, Status.OK)


@fieldwise_init
struct ServerGetResponse(Defaultable):
    var args: Dict[String, String]
    var headers: Dict[String, List[String]]
    var origin: String
    var url: String

    def __init__(out self):
        self.args = Dict[String, String]()
        self.headers = Dict[String, List[String]]()
        self.origin = ""
        self.url = ""


def test_session_level_headers() raises -> None:
    var session = Session(headers={"X-Floki-Test": "session-headers"})
    var response = session.get(
        String(TEST_ENDPOINT, "/get"),
    )
    assert_equal(response.status, Status.OK)
    assert_equal(
        response.body.as[ServerGetResponse]().headers["X-Floki-Test"][0],
        "session-headers",
    )


def test_session_no_redirects() raises -> None:
    var session = Session(allow_redirects=False)
    var response = session.get(String(TEST_ENDPOINT, "/redirect/1"))
    assert_true(response.is_redirect())


def test_response_is_ok() raises -> None:
    var session = Session()
    var response = session.get(String(TEST_ENDPOINT, "/get"))
    assert_true(response.is_ok())


def test_response_body_as_bytes() raises -> None:
    var session = Session()
    var response = session.get(String(TEST_ENDPOINT, "/get"))
    assert_true(len(response.body.as_bytes()) > 0)


def test_response_protocol_is_https() raises -> None:
    var session = Session()
    # Always a real HTTPS server, whatever `TEST_ENDPOINT` is.
    var response = session.get("https://httpbingo.org/get")
    assert_true(response.protocol == Protocol.HTTPS)


def test_response_raise_for_status_passes_on_200() raises -> None:
    var session = Session()
    var response = session.get(String(TEST_ENDPOINT, "/get"))
    try:
        response.raise_for_status()  # must not raise
    except e:
        raise Error(t"raise_for_status raised unexpectedly on 200 OK: {e}")


def test_response_raise_for_status_raises_on_4xx() raises -> None:
    var raised = False
    var session = Session()
    var response = session.get(String(TEST_ENDPOINT, "/status/404"))
    try:
        response.raise_for_status()
    except:
        raised = True
    assert_true(raised)


def test_post_struct() raises -> None:
    var session = Session()
    var response = session.post(
        String(TEST_ENDPOINT, "/post"),
        data=Record(userId=1, body="bar", title="booggg", active=True),
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    assert_equal(response.status, Status.OK)
    var post_response = response.body.as[ServerPostResponse]()
    assert_equal(post_response.json.userId, 1)
    assert_equal(post_response.json.body, "bar")
    assert_equal(post_response.json.title, "booggg")
    assert_equal(post_response.json.active, True)


@fieldwise_init
struct PutStructData(Equatable, Writable):
    var key1: String
    var key2: String


def test_put_struct() raises -> None:
    var session = Session()
    var response = session.put(
        String(TEST_ENDPOINT, "/put"),
        data=PutStructData(key1="updated_value1", key2="updated_value2"),
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    assert_equal(response.status, Status.OK)
    var put_response = response.body.as[Echo[PutResponse]]()
    assert_equal(put_response.json.key1, "updated_value1")
    assert_equal(put_response.json.key2, "updated_value2")


@fieldwise_init
struct PatchStructData(Equatable, Writable):
    var key1: String


def test_patch_struct() raises -> None:
    var session = Session()
    var response = session.patch(
        String(TEST_ENDPOINT, "/patch"),
        data=PatchStructData(key1="patched_value"),
        headers={
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
    )
    assert_equal(response.status, Status.OK)
    var patched_todo = response.body.as[Echo[UpdateResponse]]()
    assert_equal(patched_todo.json.key1, "patched_value")


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())
    # var suite = TestSuite()
    # suite.test[test_tls_settings]()
    # suite^.run()

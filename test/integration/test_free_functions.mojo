from floki.http import Status
from std.testing import TestSuite, assert_equal, assert_true
from harness import TEST_ENDPOINT, run_suite

import floki


def test_get() raises -> None:
    var response = floki.get(String(TEST_ENDPOINT, "/get"))
    assert_equal(response.status, Status.OK)


def test_post() raises -> None:
    var response = floki.post(
        String(TEST_ENDPOINT, "/post"),
        {
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        data={"key1": "value1", "key2": {"subkey": "value"}},
    )
    assert_equal(response.status, Status.OK)


def test_put() raises -> None:
    var response = floki.put(
        String(TEST_ENDPOINT, "/put"),
        {
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        data={"key1": "updated_value1", "key2": "updated_value2"},
    )
    assert_equal(response.status, Status.OK)


def test_patch() raises -> None:
    var response = floki.patch(
        String(TEST_ENDPOINT, "/patch"),
        {
            "Content-Type": "application/json",
            "Accept": "application/json",
        },
        data={"key1": "patched_value"},
    )
    assert_equal(response.status, Status.OK)


def test_delete() raises -> None:
    var response = floki.delete(String(TEST_ENDPOINT, "/delete"))
    assert_equal(response.status, Status.OK)


def test_head() raises -> None:
    var response = floki.head(String(TEST_ENDPOINT, "/head"))
    assert_equal(response.status, Status.OK)


def test_options() raises -> None:
    var response = floki.options(String(TEST_ENDPOINT, "/anything"))
    assert_equal(response.status, Status.OK)
    var allowed = response.headers["access-control-allow-methods"]
    for method in ["GET", "POST", "PUT", "DELETE"]:
        assert_true(method in allowed, String(t"expected {method} in {allowed}"))


@fieldwise_init
struct QueryParameters(Defaultable):
    var foo: List[String]

    def __init__(out self):
        self.foo = List[String]()


@fieldwise_init
struct ArgResponse(Defaultable):
    var args: QueryParameters
    var headers: Dict[String, List[String]]
    var origin: String
    var url: String

    def __init__(out self):
        self.args = QueryParameters()
        self.headers = Dict[String, List[String]]()
        self.origin = ""
        self.url = ""


def test_get_with_query_parameters() raises -> None:
    var response = floki.get(
        String(TEST_ENDPOINT, "/get"),
        query_parameters={"foo": "bar"},
    )
    assert_equal(response.status, Status.OK)
    assert_equal(response.body.as[ArgResponse]().args.foo[0], "bar")


@fieldwise_init
struct CustomHeaderResponse(Defaultable):
    var args: Dict[String, String]
    var headers: Dict[String, List[String]]
    var origin: String
    var url: String

    def __init__(out self):
        self.args = Dict[String, String]()
        self.headers = Dict[String, List[String]]()
        self.origin = ""
        self.url = ""


def test_get_with_custom_headers() raises -> None:
    var response = floki.get(
        String(TEST_ENDPOINT, "/get"),
        headers={"X-Custom-Header": "floki-test"},
    )
    assert_equal(response.status, Status.OK)
    assert_equal(
        response.body.as[CustomHeaderResponse]().headers["X-Custom-Header"][0],
        "floki-test",
    )


def test_post_raw_bytes() raises -> None:
    var payload = '{"raw": true}'.as_bytes()
    var response = floki.post(
        String(TEST_ENDPOINT, "/post"),
        payload,
        headers={"Content-Type": "application/json"},
    )
    assert_equal(response.status, Status.OK)


def test_put_raw_bytes() raises -> None:
    var payload = '{"updated": true}'.as_bytes()
    var response = floki.put(
        String(TEST_ENDPOINT, "/put"),
        payload,
        headers={"Content-Type": "application/json"},
    )
    assert_equal(response.status, Status.OK)


def test_patch_raw_bytes() raises -> None:
    var payload = '{"patched": true}'.as_bytes()
    var response = floki.patch(
        String(TEST_ENDPOINT, "/patch"),
        payload,
        headers={"Content-Type": "application/json"},
    )
    assert_equal(response.status, Status.OK)


@fieldwise_init
struct PostPayload(Defaultable, Equatable, Writable):
    var title: String
    var body: String
    var userId: Int

    def __init__(out self):
        self.title = ""
        self.body = ""
        self.userId = 0


def test_post_struct() raises -> None:
    var response = floki.post(
        String(TEST_ENDPOINT, "/post"),
        data=PostPayload(title="test title", body="test body", userId=1),
        headers={"Content-Type": "application/json"},
    )
    assert_equal(response.status, Status.OK)


@fieldwise_init
struct UpdatePayload(Defaultable, Equatable, Writable):
    var key1: String
    var key2: String

    def __init__(out self):
        self.key1 = ""
        self.key2 = ""


def test_put_struct() raises -> None:
    var response = floki.put(
        String(TEST_ENDPOINT, "/put"),
        data=UpdatePayload(key1="updated_value1", key2="updated_value2"),
        headers={"Content-Type": "application/json"},
    )
    assert_equal(response.status, Status.OK)


@fieldwise_init
struct PatchPayload(Defaultable, Equatable, Writable):
    var key1: String

    def __init__(out self):
        self.key1 = ""


def test_patch_struct() raises -> None:
    var response = floki.patch(
        String(TEST_ENDPOINT, "/patch"),
        data=PatchPayload(key1="patched_value"),
        headers={"Content-Type": "application/json"},
    )
    assert_equal(response.status, Status.OK)


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())
    # var suite = TestSuite()
    # suite.test[test_patch]()
    # suite^.run()

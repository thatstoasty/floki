import emberjson
from floki.session import Session
from std.testing import TestSuite, assert_equal, assert_true
from std.utils import Variant
from harness import TEST_ENDPOINT, run_suite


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


def test_todo_deserialization() raises -> None:
    var session = Session()
    var response = session.get(TEST_ENDPOINT + "/base64/eyJ1c2VySWQiOjEsImlkIjoxLCJ0aXRsZSI6ImRlbGVjdHVzIGF1dCBhdXRlbSIsImNvbXBsZXRlZCI6ZmFsc2V9")
    var expected = Todo(userId=1, id=1, title="delectus aut autem", completed=False)
    assert_equal(response.body.as[Todo](), expected)


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())
    # var suite = TestSuite()
    # suite.test[test_options]()
    # suite^.run()

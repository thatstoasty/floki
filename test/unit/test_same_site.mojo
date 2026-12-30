from floki.cookie.same_site import SameSite
from std.testing import TestSuite, assert_equal, assert_true
from harness import run_suite


def test_same_site_from_string_none() raises -> None:
    var ss = SameSite("none")
    assert_true(ss == SameSite.none)


def test_same_site_from_string_lax() raises -> None:
    var ss = SameSite("lax")
    assert_true(ss == SameSite.lax)


def test_same_site_from_string_strict() raises -> None:
    var ss = SameSite("strict")
    assert_true(ss == SameSite.strict)


def test_same_site_invalid_string_raises() raises -> None:
    var raised = False
    try:
        var _ = SameSite("invalid")
    except:
        raised = True
    assert_true(raised)


def test_same_site_equality() raises -> None:
    assert_true(SameSite.none == SameSite.none)
    assert_true(SameSite.lax == SameSite.lax)
    assert_true(SameSite.strict == SameSite.strict)


def test_same_site_inequality() raises -> None:
    assert_true(not (SameSite.none == SameSite.lax))
    assert_true(not (SameSite.lax == SameSite.strict))
    assert_true(not (SameSite.none == SameSite.strict))


def test_same_site_write_to_none() raises -> None:
    assert_equal(String(SameSite.none), "none")


def test_same_site_write_to_lax() raises -> None:
    assert_equal(String(SameSite.lax), "lax")


def test_same_site_write_to_strict() raises -> None:
    assert_equal(String(SameSite.strict), "strict")


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())

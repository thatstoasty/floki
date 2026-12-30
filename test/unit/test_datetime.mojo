from floki.cookie.datetime import DateTime
from harness import run_suite
from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_raises, assert_true


def test_from_unix_timestamp() raises -> None:
    assert_equal(DateTime.from_unix_timestamp(0), DateTime(1970, 1, 1))
    assert_equal(DateTime.from_unix_timestamp(1700000000), DateTime(2023, 11, 14, 22, 13, 20))
    # Leap day in a century year, and the days around the one that 2100 does not have.
    assert_equal(DateTime.from_unix_timestamp(951782400), DateTime(2000, 2, 29))
    assert_equal(DateTime.from_unix_timestamp(4107542399), DateTime(2100, 2, 28, 23, 59, 59))
    assert_equal(DateTime.from_unix_timestamp(4107542400), DateTime(2100, 3, 1))


def test_from_unix_timestamp_clamps() raises -> None:
    assert_equal(DateTime.from_unix_timestamp(-1), DateTime(1970, 1, 1))
    assert_equal(DateTime.from_unix_timestamp(253402300799), DateTime(9999, 12, 31, 23, 59, 59))
    assert_equal(DateTime.from_unix_timestamp(253402300800), DateTime(9999, 12, 31, 23, 59, 59))


def test_round_trips() raises -> None:
    # Steps of about 13 days, so that every month of every year is covered, at varying times of day.
    for timestamp in range(0, 253402300799, 86400 * 13 + 3607):
        var time = DateTime.from_unix_timestamp(timestamp)
        assert_equal(time.unix_timestamp(), timestamp)
        assert_equal(DateTime.parse_http_date(String(time)), time)


def test_now_matches_system_clock() raises -> None:
    var before = external_call["time", Int](Int(0))
    var now = DateTime.now().unix_timestamp()
    var after = external_call["time", Int](Int(0))
    assert_true(before <= now <= after)


def test_write_http_date() raises -> None:
    assert_equal(String(DateTime(1970, 1, 1)), "Thu, 01 Jan 1970 00:00:00 GMT")
    assert_equal(String(DateTime(2023, 11, 14, 22, 13, 20)), "Tue, 14 Nov 2023 22:13:20 GMT")


def test_parse_http_date() raises -> None:
    var expected = DateTime(2023, 11, 14, 22, 13, 20)
    assert_equal(DateTime.parse_http_date("Tue, 14 Nov 2023 22:13:20 GMT"), expected)
    assert_equal(DateTime.parse_http_date("Tue, 14-Nov-2023 22:13:20 GMT"), expected)


def test_parse_http_date_rejects_invalid() raises -> None:
    var invalid: List[String] = [
        "",
        "junk",
        "Tue, 14 Nov 2023 22:13:20 PST",
        "Tue, 14 Nov 2023 22:13:20 GMTxyz",
        "Tue, 14 Foo 2023 22:13:20 GMT",
        "Tue, 1x Nov 2023 22:13:20 GMT",
        "Tue, 14/Nov/2023 22:13:20 GMT",
        "Fri, 31 Feb 2023 22:13:20 GMT",
        "Tue, 00 Nov 2023 22:13:20 GMT",
        "Tue, 14 Nov 2023 24:13:20 GMT",
        "Tue, 14 Nov 2023 22:60:20 GMT",
        "Tue, 14 Nov 2023 22:13:60 GMT",
        "Fri, 14 Nov 1969 22:13:20 GMT",
    ]
    for text in invalid:
        with assert_raises(contains="Invalid HTTP date"):
            _ = DateTime.parse_http_date(text)


def test_ordering() raises -> None:
    var time = DateTime(2023, 11, 14, 22, 13, 20)
    assert_true(time < DateTime(2023, 11, 14, 22, 13, 21))
    assert_true(time < DateTime(2024, 1, 1))
    assert_true(time <= time)
    assert_true(not (time < time))
    assert_true(DateTime(2024, 1, 1) > time)


def main() raises -> None:
    run_suite(TestSuite.discover_tests[__functions_in_module()]())

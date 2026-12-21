from floki.session import Session
from floki.timeout import Timeout

import floki


def main() raises -> None:
    # `floki.get` (and every other request function) raises `RequestError` when the
    # transfer fails before a response is received. `RequestError` is a
    # union with one case per category of failure; `match` on it to tell them apart.

    # A 1ms total timeout guarantees the transfer fails, so we can see the handling.
    var session = Session(timeout=Timeout(total=0.001))

    try:
        var r = session.get("https://example.com")
        print("Got a response:", r.status.code)
    except e:
        # `e` is a `RequestError`. The transport cases carry the `CurlError` behind the failure: libcurl's result
        # code, and its detailed message.
        match e:
            case .timeout(_):
                print("Request timed out:", e)
            case .connection(_):
                print("Could not reach the server:", e)
            case .tls(_):
                print("TLS/SSL failure:", e)
            case .too_many_redirects(_):
                print("Too many redirects:", e)
            case .transport(error):
                print("Transport-level failure:", e, "libcurl code:", error.code.value)
            case .libcurl(error):
                # libcurl failed outside the transfer, such as by rejecting an option or running out of memory.
                print("libcurl failed:", error)
            case .other(error):
                # Any other low-level error carried by the `RequestError`.
                print("Request failed:", error)

    # If you don't care about the category, the `RequestError` is `Writable`, so you
    # can print or format it directly for a human-readable message.
    try:
        _ = session.get("https://example.com")
    except e:
        print("Request failed:", e)

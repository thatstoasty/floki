import floki
from floki.session import Session
from floki.timeout import Timeout


def main() raises -> None:
    var session = Session(timeout=Timeout(connect=5.0, total=30.0, idle=10.0))

    # Server-sent events, printed as they arrive
    var events = session.get[stream=True]("https://httpbingo.org/sse?count=3&duration=2s")
    events.raise_for_status()
    while case .some(event) = events.next_event():
        print(event.event, event.data)

    # A JSON document per line
    var lines = session.get[stream=True]("https://httpbingo.org/stream/3")
    for line in lines.lines():
        print(line)
    lines.raise_if_error()  # A `for` loop can't raise the error that ended it.

    # A download, without holding all of it in memory
    var download = session.get[stream=True]("https://httpbingo.org/bytes/100000")
    download.raise_for_status()
    var total = 0
    while case .some(chunk) = download.next_chunk():
        total += len(chunk)
    print("Received", total, "bytes")

    # A one-off stream, without a session of your own. It takes the session's settings, such as `timeout`, itself.
    var drip = floki.get[stream=True]("https://httpbingo.org/drip?numbytes=5&duration=2", timeout=Timeout(idle=10.0))
    drip.raise_for_status()
    while case .some(chunk) = drip.next_chunk():
        print("Dripped", len(chunk), "bytes")

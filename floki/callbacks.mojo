"""Libcurl read/write callbacks used to stream request and response bodies."""
from mojo_curl.curl.functions import curl_easy_getinfo
from mojo_curl.curl.types import (
    CURL,
    CURL_READFUNC_ABORT,
    CURL_SEEKFUNC_CANTSEEK,
    CURL_SEEKFUNC_OK,
    ImmExternalPointer,
    MutExternalPointer,
    curl_off_t,
)
from mojo_curl.info import Info
from std.ffi import ErrNo, c_char, c_double, c_int, c_size_t, external_call, get_errno
from std.io import BorrowedFileDescriptor, FileDescriptor
from std.memory import unsafe_memcpy
from std.os import SEEK_CUR, SEEK_END, SEEK_SET
from std.sys import size_of, stderr
from std.time import perf_counter_ns


# To read HTTP response data into a list of bytes.
def write_callback(
    ptr: MutExternalPointer[c_char],
    size: c_size_t,
    nmemb: c_size_t,
    userdata: Optional[MutExternalPointer[NoneType]],
) abi("C") -> c_size_t:
    """Callback for libcurl to write received HTTP response data into a byte buffer.

    Args:
        ptr: Pointer to the received data.
        size: Size of each data element (always 1).
        nmemb: Number of data elements received.
        userdata: Pointer to the `List[UInt8]` buffer to append data to.

    Returns:
        The number of bytes handled, which must equal `size * nmemb` to indicate success.
    """
    guard case .some(user_ptr) = userdata else:
        return 0  # Fewer bytes than received, which makes libcurl abort the transfer.
    var body = user_ptr.unsafe_bitcast[List[UInt8]]()
    var s = Span(unsafe_ptr=ptr.unsafe_bitcast[UInt8](), length=Int(size * nmemb))
    body[].extend(s)
    return size * nmemb


@fieldwise_init
struct DataToRead:
    """Struct to hold data that will be read by the `read_callback` function for libcurl."""

    var data: ImmExternalPointer[Byte]
    """The pointer to the data that will be read by the `read_callback` function for libcurl."""
    var bytes_remaining: UInt
    """The total number of bytes remaining to be read from the data pointer."""


def read_callback(
    ptr: MutExternalPointer[c_char],
    size: c_size_t,
    nmemb: c_size_t,
    userdata: Optional[MutExternalPointer[NoneType]],
) abi("C") -> c_size_t:
    """Callback for libcurl to read request body data from a byte buffer.

    Args:
        ptr: Pointer to the buffer where data should be written.
        size: Size of each data element (always 1).
        nmemb: Number of data elements the buffer can hold.
        userdata: Pointer to a `DataToRead` struct containing the source data.

    Returns:
        The number of bytes copied into the buffer, or 0 when no data remains.
    """
    guard case .some(user_ptr) = userdata else:
        return CURL_READFUNC_ABORT
    var data = user_ptr.unsafe_bitcast[DataToRead]()
    var buffer_size = size * nmemb  # Max bytes we can write to ptr

    # Nothing to write
    if buffer_size < 1:
        return 0

    # We will copy as much data as possible into the 'ptr' buffer, but no more than 'size' * 'nmemb' bytes
    # Determine how much data to copy: either remaining data or buffer capacity
    var bytes_to_read = min(data[].bytes_remaining, buffer_size)
    if bytes_to_read > 0:
        # Copy the data into the buffer
        unsafe_memcpy(
            dest=ptr,
            src=data[].data.unsafe_bitcast[c_char](),
            count=Int(bytes_to_read),
        )

        # Update the userdata to reflect the consumed data
        data[].data = data[].data.unsafe_offset(bytes_to_read)
        data[].bytes_remaining -= UInt(bytes_to_read)

        return bytes_to_read

    return 0


struct FileUpload:
    """A file being sent as a request body, which can be rewound to send it again.

    This has its own descriptor for the file, so the caller may close theirs while it is being sent.
    """

    var _fd: FileDescriptor
    """A duplicate of the file's descriptor, which this closes."""
    var _start: Optional[Int]
    """Where the body starts in the file, or `None` if the file cannot be rewound (a pipe, say)."""
    var _length: Optional[Int]
    """The size of the body in bytes, or `None` if it is not known until it has been read."""
    var _position: Int
    """How much of the body has been read."""

    def __init__(out self, file: FileHandle) raises:
        """Constructs an upload that starts at the file's current position.

        Args:
            file: The open file to send. Unless it is something like a pipe, its position does not change.

        Raises:
            Error: If the file is not open, or too many files are.
        """
        self._fd = FileDescriptor(copy_borrowed=BorrowedFileDescriptor(file))
        self._position = 0
        self._start = None
        self._length = None
        try:
            var start = Int(file.seek(0, SEEK_CUR))
            self._start = start
            var end = Int(file.seek(0, SEEK_END))
            _ = file.seek(start, SEEK_SET)
            self._length = max(end - start, 0)
        except:
            pass  # It can still be sent once.

    def __deinit__(deinit self):
        """Closes the duplicate."""
        try:
            self._fd^.close()
        except:
            pass  # It was only read from, so no data is lost.

    def _raw_fd(self) -> c_int:
        """Returns the descriptor's number, which `pread` needs and the standard library does not give out."""
        comptime assert size_of[FileDescriptor]() == size_of[c_int](), "FileDescriptor is no longer a single C int"
        # SAFETY: a `FileDescriptor` consists of nothing but the number, as checked above.
        return Pointer(to=self._fd).unsafe_bitcast[c_int]()[]

    def __init__(out self, *, duplicate: Self) raises:
        """Constructs an upload of the same body, with a descriptor of its own, that starts again from its beginning.

        Args:
            duplicate: The upload to duplicate.

        Raises:
            Error: If too many files are open.
        """
        self._fd = FileDescriptor(copy_borrowed=BorrowedFileDescriptor(duplicate._fd))
        self._start = duplicate._start
        self._length = duplicate._length
        self._position = 0

    def seek(mut self, offset: Int) -> Bool:
        """Moves to a position in the body, so the next read continues from there.

        Args:
            offset: The position in bytes from the start of the body.

        Returns:
            True if the next read starts at that position, False if the file cannot be rewound.
        """
        if not self._start:
            return False

        self._position = offset
        return True

    def read(mut self, buffer: MutPointer[c_char, _], size: c_size_t) -> Int:
        """Reads the next part of the body.

        Args:
            buffer: Where to write it.
            size: The most bytes to read.

        Returns:
            The number of bytes read, 0 at the end of the file, or -1 on error.
        """
        var fd = self._raw_fd()
        while True:
            var count: Int
            if case .some(start) = self._start:
                # The duplicate shares its position with the caller's file, so leave that alone.
                count = external_call["pread", Int](fd, buffer, size, curl_off_t(start + self._position))
            else:
                count = external_call["read", Int](fd, buffer, size)

            if count < 0 and get_errno() == ErrNo.EINTR:
                continue

            self._position += max(count, 0)
            return count


def fd_seek_callback(
    userdata: Optional[MutExternalPointer[NoneType]],
    offset: curl_off_t,
    origin: c_int,
) abi("C") -> c_int:
    """Callback for libcurl to rewind a file it has to send again, such as after a redirect.

    Args:
        userdata: Pointer to the `FileUpload` being sent.
        offset: The position to move to. libcurl only ever counts it from the start of the body.
        origin: The `SEEK_*` mode, always `SEEK_SET`.

    Returns:
        `CURL_SEEKFUNC_OK`, or `CURL_SEEKFUNC_CANTSEEK` if the file cannot be rewound.
    """
    guard case .some(user_ptr) = userdata else:
        return c_int(CURL_SEEKFUNC_CANTSEEK)
    var moved = user_ptr.unsafe_bitcast[FileUpload]()[].seek(Int(offset))
    return c_int(CURL_SEEKFUNC_OK) if moved else c_int(CURL_SEEKFUNC_CANTSEEK)


def fd_read_callback(
    ptr: MutExternalPointer[c_char],
    size: c_size_t,
    nmemb: c_size_t,
    userdata: Optional[MutExternalPointer[NoneType]],
) abi("C") -> c_size_t:
    """Callback for libcurl to read request body data from a file descriptor.

    Args:
        ptr: Pointer to the buffer where data should be written.
        size: Size of each data element (always 1).
        nmemb: Number of data elements the buffer can hold.
        userdata: Pointer to the `FileUpload` to read from.

    Returns:
        The number of bytes read into the buffer, or an abort code on error.
    """
    guard case .some(user_ptr) = userdata else:
        return CURL_READFUNC_ABORT
    var upload = user_ptr.unsafe_bitcast[FileUpload]()
    var buffer_size = size * nmemb  # Max bytes we can write to ptr

    # Nothing to write
    if buffer_size < 1:
        return 0

    var count = upload[].read(ptr, buffer_size)
    if count < 0:
        print(t"fd_read_callback: Error reading from file descriptor. Errno: {get_errno()}", file=stderr)
        return CURL_READFUNC_ABORT

    return c_size_t(count)


def is_connected(handle: CURL) -> Bool:
    """Checks whether a running transfer got as far as sending its request.

    Args:
        handle: The transfer's handle.

    Returns:
        True if the request was about to be sent, or later. False while it is still connecting.
    """
    var seconds: c_double = 0
    _ = curl_easy_getinfo(handle, Info.PRE_TRANSFER_TIME.value, Pointer(to=seconds))
    return seconds > 0


struct IdleTimer(Movable):
    """Notices when a transfer has not moved any data for too long."""

    var handle: CURL
    """The transfer's handle."""
    var limit: Int
    """The longest time without any data, in nanoseconds."""
    var moved: curl_off_t
    """How much data the transfer had moved, in both directions, when it last moved any."""
    var last_activity: Int
    """When that was, in `perf_counter_ns` time."""
    var expired: Bool
    """Whether the transfer was stopped for being idle."""

    def __init__(out self, handle: CURL, limit: Float64):
        """Constructs a timer for one transfer.

        Args:
            handle: The transfer's handle.
            limit: The longest time without any data, in seconds.
        """
        self.handle = handle
        self.limit = Int(limit * 1e9)
        self.moved = 0
        self.last_activity = perf_counter_ns()
        self.expired = False

    def restart(mut self):
        """Starts over, before a transfer starts or is tried again."""
        self.moved = 0
        self.last_activity = perf_counter_ns()
        self.expired = False


def idle_callback(
    userdata: Optional[MutExternalPointer[NoneType]],
    download_total: curl_off_t,
    downloaded: curl_off_t,
    upload_total: curl_off_t,
    uploaded: curl_off_t,
) abi("C") -> c_int:
    """Callback for libcurl to report progress, which stops a transfer that is idle for too long.

    libcurl calls this about once a second when no data moves.

    Args:
        userdata: Pointer to the transfer's `IdleTimer`.
        download_total: The size of the response, if known.
        downloaded: How much of it was received.
        upload_total: The size of the request's body, if known.
        uploaded: How much of it was sent.

    Returns:
        0 to go on, or 1 to stop the transfer.
    """
    guard case .some(user_ptr) = userdata else:
        return 0

    ref timer = user_ptr.unsafe_bitcast[IdleTimer]()[]
    var now = perf_counter_ns()
    var moved = downloaded + uploaded
    # Connecting has a limit of its own.
    if moved != timer.moved or not is_connected(timer.handle):
        timer.moved = moved
        timer.last_activity = now
    elif now - timer.last_activity > timer.limit:
        timer.expired = True
        return 1

    return 0

"""Libcurl read/write callbacks used to stream request and response bodies."""
from mojo_curl.curl.types import CURL_READFUNC_ABORT, ImmExternalPointer, MutExternalPointer
from std.ffi import c_char, c_size_t, get_errno
from std.memory import unsafe_memcpy
from std.sys import stderr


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
        userdata: Pointer to a `FileHandle` to read from.

    Returns:
        The number of bytes read into the buffer, or an abort code on error.
    """
    guard case .some(user_ptr) = userdata else:
        return CURL_READFUNC_ABORT
    var file = user_ptr.unsafe_bitcast[FileHandle]()
    var buffer_size = size * nmemb  # Max bytes we can write to ptr

    # Nothing to write
    if buffer_size < 1:
        return 0

    # Copy the data into the buffer
    try:
        var fd = file[]._get_raw_fd()
        return c_size_t(fd.read_bytes(Span(unsafe_ptr=ptr.unsafe_bitcast[UInt8](), length=Int(buffer_size))))
    except e:
        print(t"fd_read_callback: Error reading from file descriptor: {e}. Errno: {get_errno()}", file=stderr)
        return CURL_READFUNC_ABORT

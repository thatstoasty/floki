"""Helpers for configuring a libcurl easy handle to send request bodies."""
from floki.callbacks import fd_read_callback, read_callback
from mojo_curl.easy import Easy
from mojo_curl.error import CurlError
from mojo_curl.option import Option
from std.ffi import c_long


comptime _FOLLOW_OBEY_CODE = c_long(2)
"""`CURLFOLLOW_OBEYCODE`: drop the custom method when the redirect's status code says to switch to GET. libcurl before 8.13 treats it as plain redirect following."""
comptime _REDIR_POST_301 = 1
"""`CURL_REDIR_POST_301`: keep the method and body after a 301."""
comptime _REDIR_POST_302 = 2
"""`CURL_REDIR_POST_302`: keep the method and body after a 302."""

comptime _EMPTY_BODY: StaticString = ""
"""Static storage for zero-length bodies: libcurl keeps the post fields pointer until the transfer ends, so it must outlive the request."""


def _set_post_fields[origin: ImmOrigin, //](mut easy: Easy, data: Span[Byte, origin]) raises CurlError:
    """Sets `data` as the request body, without copying it.

    `unsafe_post_fields` also sets the size, including for an empty body: without it
    libcurl falls back to `strlen` on the pointer, or to a chunked upload with
    `Expect: 100-continue` when no post fields are set at all.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body as a span of bytes. It must outlive the transfer.

    Raises:
        CurlError: If libcurl rejects an option.
    """
    if len(data) > 0:
        _ = easy.unsafe_post_fields(data)
    else:
        _ = easy.unsafe_post_fields(_EMPTY_BODY.as_bytes())


def _handle_post[origin: ImmOrigin, //](mut easy: Easy, data: Span[Byte, origin]) raises CurlError:
    """Configures the libcurl easy handle for a POST request with byte data.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body as a span of bytes.
    """
    _ = easy.post()
    _set_post_fields(easy, data)


def _handle_post[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileHandle, origin]) raises CurlError:
    """Configures the libcurl easy handle for a POST request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file handle to read request body data from.
    """
    _ = easy.post().read_function(fd_read_callback).read_data(Pointer(to=data[]).unsafe_bitcast[NoneType]())


def _handle_put[origin: ImmOrigin, //](mut easy: Easy, data: Span[Byte, origin]) raises CurlError:
    """Configures the libcurl easy handle for a PUT request with byte data.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body as a span of bytes.
    """
    comptime http_method = "PUT"
    _ = easy.custom_request(http_method)
    _set_post_fields(easy, data)


def _handle_put[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileHandle, origin]) raises CurlError:
    """Configures the libcurl easy handle for a PUT request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file handle to read request body data from.
    """
    comptime http_method = "PUT"
    _ = (
        easy.custom_request(http_method)
        .upload()
        .read_function(fd_read_callback)
        .read_data(Pointer(to=data[]).unsafe_bitcast[NoneType]())
    )
    # TODO: Need a way to set the file read size.
    # _ = easy.read_file_size(len(temp))


def _handle_delete(mut easy: Easy) raises CurlError:
    """Configures the libcurl easy handle for a DELETE request.

    Args:
        easy: The libcurl easy handle to configure.
    """
    comptime http_method = "DELETE"
    _ = easy.custom_request(http_method)


def _handle_patch[origin: ImmOrigin, //](mut easy: Easy, data: Span[Byte, origin]) raises CurlError:
    """Configures the libcurl easy handle for a PATCH request with byte data.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body as a span of bytes.
    """
    comptime http_method = "PATCH"
    _ = easy.custom_request(http_method)
    _set_post_fields(easy, data)


def _handle_patch[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileHandle, origin]) raises CurlError:
    """Configures the libcurl easy handle for a PATCH request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file handle to read request body data from.
    """
    comptime http_method = "PATCH"
    _ = (
        easy.custom_request(http_method)
        .post()
        .read_function(fd_read_callback)
        .read_data(Pointer(to=data[]).unsafe_bitcast[NoneType]())
    )


def _handle_query[origin: ImmOrigin, //](mut easy: Easy, data: Span[Byte, origin]) raises CurlError:
    """Configures the libcurl easy handle for a QUERY request with byte data.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body as a span of bytes.
    """
    comptime http_method = "QUERY"
    _ = easy.custom_request(http_method)
    _set_post_fields(easy, data)


def _handle_query[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileHandle, origin]) raises CurlError:
    """Configures the libcurl easy handle for a QUERY request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file handle to read request body data from.
    """
    comptime http_method = "QUERY"
    _ = (
        easy.custom_request(http_method)
        .post()
        .read_function(fd_read_callback)
        .read_data(Pointer(to=data[]).unsafe_bitcast[NoneType]())
    )


def _follow_query_redirects(mut easy: Easy) raises CurlError:
    """Follows redirects of a QUERY request the way RFC 10008, section 2.5 describes.

    A 301, 302, 307 or 308 repeats the QUERY with its body, and a 303 is followed with a GET.
    By default libcurl drops the body after a 301 or 302, as it does for a POST, and keeps
    sending the custom method after a 303.

    Args:
        easy: The libcurl easy handle to configure.

    Raises:
        CurlError: If libcurl rejects an option.
    """
    _ = easy.post_redirections(_REDIR_POST_301 | _REDIR_POST_302)
    _ = easy.set_option(Option.FOLLOW_LOCATION, _FOLLOW_OBEY_CODE)


def _handle_head(mut easy: Easy) raises CurlError:
    """Configures the libcurl easy handle for a HEAD request.

    Args:
        easy: The libcurl easy handle to configure.
    """
    # Set NOBODY to true to avoid downloading the body, also tells libcurl to use HEAD.
    _ = easy.nobody()


def _handle_options(mut easy: Easy) raises CurlError:
    """Configures the libcurl easy handle for an OPTIONS request.

    Args:
        easy: The libcurl easy handle to configure.
    """
    comptime http_method = "OPTIONS"
    _ = easy.custom_request(http_method)

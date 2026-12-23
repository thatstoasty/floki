"""Helpers for configuring a libcurl easy handle to send request bodies."""
from floki.callbacks import FileUpload, fd_read_callback, fd_seek_callback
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


def _set_file_body[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileUpload, origin]) raises CurlError:
    """Reads the request body from a file, rewinding it if libcurl has to send it again.

    The body is sent with a `Content-Length` if its size is known, and chunked otherwise.

    Parameters:
        origin: The origin of the upload.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file to send. It must stay in place until the transfer ends.

    Raises:
        CurlError: If libcurl rejects an option.
    """
    if case .some(length) = data[]._length:
        # The first applies to an upload (PUT), and the second to every other method.
        _ = easy.read_file_size(length).post_field_size_large(length)
    var userdata = Pointer(to=data[]).unsafe_bitcast[NoneType]()
    _ = easy.read_function(fd_read_callback).read_data(userdata)
    # The binding asks for a mutable pointer, but the callback only reads the upload.
    _ = easy.seek_function(fd_seek_callback).seek_data(userdata.unsafe_mut_cast[True]())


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


def _handle_post[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileUpload, origin]) raises CurlError:
    """Configures the libcurl easy handle for a POST request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file to send. It must stay in place until the transfer ends.
    """
    _ = easy.post()
    _set_file_body(easy, data)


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


def _handle_put[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileUpload, origin]) raises CurlError:
    """Configures the libcurl easy handle for a PUT request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file to send. It must stay in place until the transfer ends.
    """
    comptime http_method = "PUT"
    _ = easy.custom_request(http_method).upload()
    _set_file_body(easy, data)


def _handle_with_optional_body[
    origin: ImmOrigin, //
](mut easy: Easy, http_method: StaticString, data: Span[Byte, origin]) raises CurlError:
    """Configures a request whose method usually has no body, sending `data` if it is not empty.

    An empty body sends no `Content-Length`, as for a request without one.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        http_method: The method to send, such as `GET` or `DELETE`.
        data: The request body as a span of bytes. It must outlive the transfer.

    Raises:
        CurlError: If libcurl rejects an option.
    """
    if len(data) == 0:
        # libcurl sends GET by default, and setting it as a custom method would also apply to redirects.
        if http_method != "GET":
            _ = easy.custom_request(http_method)
        return

    # Post fields make libcurl send a body, and the custom method replaces the POST they imply.
    _ = easy.custom_request(http_method)
    _set_post_fields(easy, data)


def _handle_with_optional_body[
    origin: ImmOrigin, //
](mut easy: Easy, http_method: StaticString, data: Pointer[FileUpload, origin]) raises CurlError:
    """Configures a request whose method usually has no body, sending the file as its body.

    Parameters:
        origin: The origin of the upload.

    Args:
        easy: The libcurl easy handle to configure.
        http_method: The method to send, such as `GET` or `DELETE`.
        data: The file to send. It must stay in place until the transfer ends.

    Raises:
        CurlError: If libcurl rejects an option.
    """
    _ = easy.custom_request(http_method).post()
    _set_file_body(easy, data)


def _handle_get[origin: ImmOrigin, //](mut easy: Easy, data: Span[Byte, origin]) raises CurlError:
    """Configures the libcurl easy handle for a GET request, with a body if `data` is not empty.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body as a span of bytes.
    """
    _handle_with_optional_body(easy, "GET", data)


def _handle_get[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileUpload, origin]) raises CurlError:
    """Configures the libcurl easy handle for a GET request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file to send. It must stay in place until the transfer ends.
    """
    _handle_with_optional_body(easy, "GET", data)


def _handle_delete[origin: ImmOrigin, //](mut easy: Easy, data: Span[Byte, origin]) raises CurlError:
    """Configures the libcurl easy handle for a DELETE request, with a body if `data` is not empty.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body as a span of bytes.
    """
    _handle_with_optional_body(easy, "DELETE", data)


def _handle_delete[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileUpload, origin]) raises CurlError:
    """Configures the libcurl easy handle for a DELETE request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file to send. It must stay in place until the transfer ends.
    """
    _handle_with_optional_body(easy, "DELETE", data)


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


def _handle_patch[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileUpload, origin]) raises CurlError:
    """Configures the libcurl easy handle for a PATCH request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file to send. It must stay in place until the transfer ends.
    """
    comptime http_method = "PATCH"
    _ = easy.custom_request(http_method).post()
    _set_file_body(easy, data)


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


def _handle_query[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileUpload, origin]) raises CurlError:
    """Configures the libcurl easy handle for a QUERY request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file to send. It must stay in place until the transfer ends.
    """
    comptime http_method = "QUERY"
    _ = easy.custom_request(http_method).post()
    _set_file_body(easy, data)


def _follow_method_redirects(mut easy: Easy) raises CurlError:
    """Follows redirects without changing the method, except after a 303.

    RFC 9110, section 15.4 only lets a POST become a GET after a 301 or 302, so any other method
    is repeated with its body after a 301, 302, 307 or 308. A 303 is followed with a GET. (RFC
    10008, section 2.5 says the same for QUERY.) By default libcurl drops the body after a 301 or
    302, as it does for a POST, and keeps sending the custom method after a 303.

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


def _handle_options[origin: ImmOrigin, //](mut easy: Easy, data: Span[Byte, origin]) raises CurlError:
    """Configures the libcurl easy handle for an OPTIONS request, with a body if `data` is not empty.

    Parameters:
        origin: The origin of the data span.

    Args:
        easy: The libcurl easy handle to configure.
        data: The request body as a span of bytes.
    """
    _handle_with_optional_body(easy, "OPTIONS", data)


def _handle_options[origin: ImmOrigin, //](mut easy: Easy, data: Pointer[FileUpload, origin]) raises CurlError:
    """Configures the libcurl easy handle for an OPTIONS request with file data.

    Args:
        easy: The libcurl easy handle to configure.
        data: The file to send. It must stay in place until the transfer ends.
    """
    _handle_with_optional_body(easy, "OPTIONS", data)

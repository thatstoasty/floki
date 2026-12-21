import floki
from std import os


def main() raises -> None:
    # Floki loads libcurl at runtime through `mojo-curl`, which looks for it in this order:
    #   1. the `-D LIBCURL_LIB_PATH=...` compile-time define,
    #   2. the `LIBCURL_LIB_PATH` environment variable,
    #   3. `$CONDA_PREFIX/lib/libcurl.{dylib,so}` (the active Pixi environment).
    # This program is meant to be compiled with `mojo build` and then run outside of
    # the Pixi environment, so only the environment variable can point it at libcurl.
    # See `run.sh` next to this file.
    print("LIBCURL_LIB_PATH =", os.getenv("LIBCURL_LIB_PATH", "<unset>"))
    print("CONDA_PREFIX     =", os.getenv("CONDA_PREFIX", "<unset>"))

    var r = floki.get("https://example.com")
    print("GET https://example.com ->", r.status.code)

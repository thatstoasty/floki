#!/bin/sh
# Compile a floki program with `mojo build`, then run the binary with libcurl located
# only through the `LIBCURL_LIB_PATH` environment variable.
#
# Run from this directory through its Pixi project:
#   pixi run example
# Optionally pass the path of the libcurl to load instead of the Pixi one:
#   pixi run example /path/to/libcurl.so
set -eu

cd "$(dirname "$0")"

if [ -z "${CONDA_PREFIX:-}" ]; then
    echo "Run this inside the Pixi environment (pixi run example)." >&2
    exit 1
fi

case "$(uname -s)" in
    Darwin) default_lib="$CONDA_PREFIX/lib/libcurl.dylib" ;;
    *) default_lib="$CONDA_PREFIX/lib/libcurl.so" ;;
esac
libcurl="${1:-$default_lib}"
binary=build/env_var_loading

mkdir -p build
echo "== Building $binary"
mojo build main.mojo -o "$binary"

# `env -u CONDA_PREFIX` removes the Pixi fallback, so the binary has no way to find
# libcurl other than the environment variable.
echo
echo "== Without LIBCURL_LIB_PATH (expected to fail)"
if env -u CONDA_PREFIX -u LIBCURL_LIB_PATH "./$binary"; then
    echo "Unexpected: the binary found libcurl without LIBCURL_LIB_PATH." >&2
    exit 1
fi

echo
echo "== With LIBCURL_LIB_PATH=$libcurl"
env -u CONDA_PREFIX LIBCURL_LIB_PATH="$libcurl" "./$binary"

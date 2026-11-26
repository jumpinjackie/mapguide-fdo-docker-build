#!/bin/bash

# The ubuntu develop images install ninja-build; the generic ones do not, because their full
# builds copy a pinned ninja out of the mounted SDK directory instead. The CMakeCache of every
# build tree names that binary by absolute path (/usr/bin/ninja-build), so the inner-loop
# scripts have to put it back in a fresh generic container before invoking cmake --build.
#
# Idempotent: does nothing when the image already provides ninja (ubuntu), and otherwise links
# the two names to whichever one exists or copies the SDK's binary.

if [ -x /usr/bin/ninja-build ] && [ -x /usr/bin/ninja ]; then
    exit 0
fi

if command -v ninja >/dev/null 2>&1; then
    [ -e /usr/bin/ninja-build ] || ln -sf "$(command -v ninja)" /usr/bin/ninja-build
    exit 0
fi

if command -v ninja-build >/dev/null 2>&1; then
    [ -e /usr/bin/ninja ] || ln -sf "$(command -v ninja-build)" /usr/bin/ninja
    exit 0
fi

if [ -x /tmp/work/sdks/tools/ninja ]; then
    cp /tmp/work/sdks/tools/ninja /usr/bin/ninja
    ln -sf /usr/bin/ninja /usr/bin/ninja-build
    exit 0
fi

echo "FATAL: ninja is not available (no ninja/ninja-build in PATH and no /tmp/work/sdks/tools/ninja)"
exit 1

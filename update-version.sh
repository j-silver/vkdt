#!/bin/sh
# update-version.sh
VER=$(git -C ~/src/vkdt describe --tags --always --dirty)
echo "#define VKDT_VERSION \"$VER\"" > ~/src/vkdt/src/core/version.h

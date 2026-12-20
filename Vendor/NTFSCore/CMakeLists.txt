# SPDX-License-Identifier: GPL-2.0-only
cmake_minimum_required(VERSION 3.20)
project(NTFSCore C)
file(GLOB impl CONFIGURE_DEPENDS core/ntfs/*.c core/vfs/*.c core/logfile/*.c platform/src/*.c)
add_library(ntfscore STATIC ${impl} platform/pagecache/pagecache.c)
target_include_directories(ntfscore PUBLIC core/include platform/include)
target_compile_options(ntfscore PRIVATE -iquote ${CMAKE_CURRENT_SOURCE_DIR}/core/ntfs
    -fno-strict-aliasing -fwrapv -Werror=implicit-function-declaration)
set_target_properties(ntfscore PROPERTIES C_STANDARD 11 C_EXTENSIONS YES)

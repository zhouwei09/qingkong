cmake_minimum_required(VERSION 3.20)
project(qingkong_windows VERSION 1.2.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

if(NOT WIN32)
    message(STATUS "Configuring qingkong_windows outside Windows (syntax/IDE analysis mode)")
endif()

set(QINGKONG_CORE_INCLUDE_DIR
    "${CMAKE_CURRENT_SOURCE_DIR}/../../rust/qingkong-core/include"
    CACHE PATH "Path to qingkong_core.h"
)

set(QINGKONG_CORE_LIB
    ""
    CACHE FILEPATH "Path to compiled qingkong_core static/import library (qingkong_core.lib)"
)

add_library(qingkong_core INTERFACE)
target_include_directories(qingkong_core INTERFACE "${QINGKONG_CORE_INCLUDE_DIR}")
if(QINGKONG_CORE_LIB)
    target_link_libraries(qingkong_core INTERFACE "${QINGKONG_CORE_LIB}")
elseif(WIN32)
    # Default expected location when built by cargo on Windows (x86_64-pc-windows-msvc)
    find_library(QINGKONG_CORE_FOUND
        NAMES qingkong_core qingkong_core.dll.lib
        PATHS
            "${CMAKE_CURRENT_SOURCE_DIR}/../../rust/qingkong-core/target/release"
            "${CMAKE_CURRENT_SOURCE_DIR}/../../rust/qingkong-core/target/x86_64-pc-windows-msvc/release"
    )
    if(QINGKONG_CORE_FOUND)
        target_link_libraries(qingkong_core INTERFACE "${QINGKONG_CORE_FOUND}")
    endif()
endif()

set(QINGKONG_WIN_SOURCES
    src/main.cpp
    src/core_client.cpp
    src/dxgi_capture.cpp
    src/nvenc_encoder.cpp
    src/d3d_renderer.cpp
    src/virtual_devices.cpp
    src/input_injector.cpp
)

add_executable(qingkong_windows ${QINGKONG_WIN_SOURCES})

target_include_directories(qingkong_windows
    PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}/src"
        "${QINGKONG_CORE_INCLUDE_DIR}"
)

target_compile_definitions(qingkong_windows
    PRIVATE
        WIN32_LEAN_AND_MEAN
        NOMINMAX
        UNICODE
        _UNICODE
)

if(MSVC)
    target_compile_options(qingkong_windows PRIVATE /W4 /permissive- /Zc:__cplusplus)
else()
    target_compile_options(qingkong_windows PRIVATE -Wall -Wextra -Wpedantic)
endif()

target_link_libraries(qingkong_windows
    PRIVATE
        qingkong_core
)

if(WIN32)
    target_link_libraries(qingkong_windows
        PRIVATE
            d3d11
            dxgi
            d3d12
            ws2_32
            mmdevapi
            ole32
            user32
            avrt
            bcrypt
            ntdll
    )
endif()

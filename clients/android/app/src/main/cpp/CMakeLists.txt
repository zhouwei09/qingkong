cmake_minimum_required(VERSION 3.22.1)
project(qingkong_jni LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

set(QINGKONG_CORE_INCLUDE_DIR
    "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../../rust/qingkong-core/include"
    CACHE PATH "Path to qingkong_core.h"
)

set(QINGKONG_CORE_LIB
    ""
    CACHE FILEPATH "Path to libqingkong_core.a / libqingkong_core.so for arm64-v8a"
)

if(NOT QINGKONG_CORE_LIB)
    find_library(QINGKONG_CORE_FOUND
        NAMES qingkong_core
        PATHS
            "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../../rust/qingkong-core/target/aarch64-linux-android/release"
            "${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}"
    )
    if(QINGKONG_CORE_FOUND)
        set(QINGKONG_CORE_LIB "${QINGKONG_CORE_FOUND}")
    endif()
endif()

add_library(qingkong_jni SHARED
    aaudio_engine.cpp
    qingkong_jni.cpp
)

target_include_directories(qingkong_jni
    PRIVATE
        "${CMAKE_CURRENT_SOURCE_DIR}"
        "${QINGKONG_CORE_INCLUDE_DIR}"
)

target_compile_options(qingkong_jni PRIVATE -Wall -Wextra -Werror)

find_library(AAUDIO_LIB aaudio)
find_library(ANDROID_LIB android)
find_library(LOG_LIB log)

target_link_libraries(qingkong_jni
    PRIVATE
        ${AAUDIO_LIB}
        ${ANDROID_LIB}
        ${LOG_LIB}
)

if(QINGKONG_CORE_LIB)
    add_library(qingkong_core STATIC IMPORTED)
    set_target_properties(qingkong_core PROPERTIES IMPORTED_LOCATION "${QINGKONG_CORE_LIB}")
    target_link_libraries(qingkong_jni PRIVATE qingkong_core)
endif()

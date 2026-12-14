cmake_minimum_required(VERSION 3.20)
project(tangdeck_ref LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

add_library(tangdeck_ref STATIC
    src/tangdeck_ref.cpp
    src/dj_eq_filter.cpp
    src/deck_engine.cpp
    src/soft_limiter.cpp
)

target_include_directories(tangdeck_ref
    PUBLIC
        ${CMAKE_CURRENT_SOURCE_DIR}/include
)

if(CMAKE_CXX_COMPILER_ID MATCHES "Clang|GNU")
    set(TANGDECK_WARN_FLAGS -Wall -Wextra -Wpedantic -Werror)
elseif(MSVC)
    set(TANGDECK_WARN_FLAGS /W4 /WX /permissive-)
endif()

target_compile_options(tangdeck_ref PRIVATE ${TANGDECK_WARN_FLAGS})

add_executable(tangdeck_ref_cli
    src/tangdeck_ref_cli.cpp
)
target_link_libraries(tangdeck_ref_cli PRIVATE tangdeck_ref)
target_compile_options(tangdeck_ref_cli PRIVATE ${TANGDECK_WARN_FLAGS})

enable_testing()
add_executable(tangdeck_ref_tests
    tests/test_ref_model.cpp
)
target_link_libraries(tangdeck_ref_tests PRIVATE tangdeck_ref)
target_compile_options(tangdeck_ref_tests PRIVATE ${TANGDECK_WARN_FLAGS})

add_test(NAME tangdeck_ref_unit_tests COMMAND tangdeck_ref_tests)

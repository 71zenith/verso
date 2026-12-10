cmake_minimum_required(VERSION 3.24)
set(CMAKE_INTERPROCEDURAL_OPTIMIZATION_RELEASE ON)
project(verso VERSION 0.7.0 LANGUAGES C CXX)

set(CMAKE_C_STANDARD 11)
set(CMAKE_C_STANDARD_REQUIRED ON)
set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

include(GNUInstallDirs)

option(VERSO_WERROR "Treat compiler warnings as errors for verso targets" OFF)
option(VERSO_SANITIZERS "Build verso targets with ASan and UBSan" OFF)

# Single-source stylesheet: generate the embedded C++ fallback from src/ui/theme.css.
set(VERSO_THEME_CSS ${CMAKE_CURRENT_SOURCE_DIR}/src/ui/theme.css)
set(VERSO_THEME_DEFAULTS ${CMAKE_CURRENT_SOURCE_DIR}/src/ui/theme_defaults.css)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${VERSO_THEME_CSS} ${VERSO_THEME_DEFAULTS})
file(READ ${VERSO_THEME_CSS} VERSO_THEME_CSS_TEXT)
file(READ ${VERSO_THEME_DEFAULTS} VERSO_THEME_DEFAULTS_TEXT)
string(REPLACE "\\" "\\\\" VERSO_THEME_DEFAULTS_TEXT "${VERSO_THEME_DEFAULTS_TEXT}")
string(REPLACE "\"" "\\\"" VERSO_THEME_DEFAULTS_TEXT "${VERSO_THEME_DEFAULTS_TEXT}")
string(REPLACE "\n" "\\n" VERSO_THEME_DEFAULTS_TEXT "${VERSO_THEME_DEFAULTS_TEXT}")
string(REPLACE "\\" "\\\\" VERSO_THEME_CSS_TEXT "${VERSO_THEME_CSS_TEXT}")
string(REPLACE "\"" "\\\"" VERSO_THEME_CSS_TEXT "${VERSO_THEME_CSS_TEXT}")
string(REPLACE "\n" "\\n" VERSO_THEME_CSS_TEXT "${VERSO_THEME_CSS_TEXT}")
file(WRITE ${CMAKE_CURRENT_BINARY_DIR}/generated/ui/theme_css.hpp
  "#pragma once\nnamespace lr {\ninline constexpr const char *kDefaultThemeCss = \"${VERSO_THEME_DEFAULTS_TEXT}${VERSO_THEME_CSS_TEXT}\";\n}\n")

# Dependencies
find_package(PkgConfig REQUIRED)
pkg_check_modules(GTK4 REQUIRED IMPORTED_TARGET gtk4>=4.16)
pkg_check_modules(MUPDF REQUIRED IMPORTED_TARGET mupdf)
pkg_check_modules(SQLITE3 REQUIRED IMPORTED_TARGET sqlite3)
pkg_check_modules(CURL REQUIRED IMPORTED_TARGET libcurl)
pkg_check_modules(YYJSON REQUIRED IMPORTED_TARGET yyjson)
pkg_check_modules(LIBZIP REQUIRED IMPORTED_TARGET libzip)
pkg_check_modules(XXHASH REQUIRED IMPORTED_TARGET libxxhash)
pkg_check_modules(GDK_PIXBUF REQUIRED IMPORTED_TARGET gdk-pixbuf-2.0)
pkg_check_modules(GRAPHENE REQUIRED IMPORTED_TARGET graphene-gobject-1.0)
pkg_check_modules(OPENSSL REQUIRED IMPORTED_TARGET openssl)
pkg_check_modules(TESSERACT REQUIRED IMPORTED_TARGET tesseract)
pkg_check_modules(LEPTONICA REQUIRED IMPORTED_TARGET lept)
pkg_check_modules(PULSEAUDIO REQUIRED IMPORTED_TARGET libpulse)

# Vendored language runtime and audio backend
add_library(janet STATIC
  third_party/janet/janet.c
)
target_include_directories(janet PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/third_party/janet
)
target_compile_options(janet PRIVATE -w -O2)
target_link_libraries(janet PUBLIC m dl pthread)

add_library(miniaudio STATIC
  third_party/miniaudio/miniaudio.c
)
target_include_directories(miniaudio PUBLIC
  ${CMAKE_CURRENT_SOURCE_DIR}/third_party/miniaudio
)
target_compile_options(miniaudio PRIVATE -w -O2)
target_link_libraries(miniaudio PUBLIC m dl pthread)

# Native core: Janet VM, document backends, views and extension builtins
add_library(verso_core STATIC
  src/core/worker_pool.cpp
  src/core/database.cpp
  src/core/jobs.cpp
  src/core/ipc.cpp
  src/core/dir_scan.cpp
  src/janet/vm.cpp
  src/janet/bindings.cpp
  src/doc/mupdf_doc.cpp
  src/doc/cbz_doc.cpp
  src/doc/doc_view.cpp
  src/ui/buffer.cpp
  src/ui/buffer_view.cpp
  src/ui/editor.cpp
  src/ui/node.cpp
  src/ui/virtual_view.cpp
  src/ui/frame.cpp
  src/ui/overlay.cpp
  src/ui/popover.cpp
  src/ui/canvas_view.cpp
  src/ui/list_view.cpp
  src/ui/app.cpp
  src/ext/http_ext.cpp
  src/ext/http_batch_ext.cpp
  src/ext/json_ext.cpp
  src/ext/fs_watch_ext.cpp
  src/ext/fuzzy_ext.cpp
  src/ext/img_ext.cpp
  src/ext/zip_ext.cpp
  src/ext/zip_write_ext.cpp
  src/ext/crypto_ext.cpp
  src/ext/hash_ext.cpp
  src/ext/portal_ext.cpp
  src/ext/ocr_ext.cpp
  src/ext/discord_ext.cpp
  src/ext/audio_ext.cpp
  src/ext/proc_ext.cpp
)

target_include_directories(verso_core PUBLIC
  ${CMAKE_CURRENT_BINARY_DIR}/generated
  ${CMAKE_CURRENT_SOURCE_DIR}/src
  ${CMAKE_CURRENT_SOURCE_DIR}/third_party/janet
  ${CMAKE_CURRENT_SOURCE_DIR}/third_party/miniaudio
)

target_compile_options(verso_core PRIVATE
  -Wall
  -Wextra
  -Wformat=2
  -Wnull-dereference
  -Wshadow
  -Wno-unused-parameter
)

target_compile_definitions(verso_core PUBLIC
  VERSO_SOURCE_RUNTIME_DIR="${CMAKE_SOURCE_DIR}/runtime"
  VERSO_INSTALL_RUNTIME_DIR="${CMAKE_INSTALL_PREFIX}/share/verso/runtime"
  VERSO_VERSION="${PROJECT_VERSION}"
)

target_link_libraries(verso_core PUBLIC
  janet
  miniaudio
  PkgConfig::GTK4
  PkgConfig::MUPDF
  PkgConfig::SQLITE3
  PkgConfig::CURL
  PkgConfig::YYJSON
  PkgConfig::LIBZIP
  PkgConfig::XXHASH
  PkgConfig::GDK_PIXBUF
  PkgConfig::GRAPHENE
  PkgConfig::OPENSSL
  PkgConfig::TESSERACT
  PkgConfig::LEPTONICA
  PkgConfig::PULSEAUDIO
)

# CLI entry point
add_executable(verso
  src/main.cpp
)
target_link_libraries(verso PRIVATE verso_core)

# User systemd unit
configure_file(
  ${CMAKE_CURRENT_SOURCE_DIR}/packaging/verso.service.in
  ${CMAKE_CURRENT_BINARY_DIR}/verso.service
  @ONLY
)

install(TARGETS verso RUNTIME DESTINATION ${CMAKE_INSTALL_BINDIR})
install(DIRECTORY runtime/ DESTINATION ${CMAKE_INSTALL_DATADIR}/verso/runtime)
install(FILES packaging/verso.desktop DESTINATION ${CMAKE_INSTALL_DATADIR}/applications)
install(FILES ${CMAKE_CURRENT_BINARY_DIR}/verso.service DESTINATION ${CMAKE_INSTALL_LIBDIR}/systemd/user)

# Tests
enable_testing()
add_executable(verso-tests
  tests/unit/test_core.cpp
)
target_link_libraries(verso-tests PRIVATE verso_core)
target_compile_definitions(verso-tests PRIVATE
  VERSO_FIXTURES_DIR="${CMAKE_BINARY_DIR}/test_fixtures"
)
if(VERSO_WERROR)
  foreach(tgt verso_core verso verso-tests)
    target_compile_options(${tgt} PRIVATE -Werror)
  endforeach()
endif()
if(VERSO_SANITIZERS)
  foreach(tgt verso_core verso verso-tests)
    target_compile_options(${tgt} PRIVATE -fsanitize=address,undefined -fno-omit-frame-pointer)
    target_link_options(${tgt} PRIVATE -fsanitize=address,undefined)
  endforeach()
endif()

# Unit tests
add_test(NAME verso_unit_core COMMAND verso-tests)
set_tests_properties(verso_unit_core PROPERTIES TIMEOUT 60)

# Guard the compaction claim: buffer.cpp was pure layout reflow in
# the trim commit and must stay token-identical to the pre-trim baseline.
add_test(NAME verso_unit_buffer_token_stability
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/unit/check_token_stability.sh
          src/ui/buffer.cpp f9ba265^
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_unit_buffer_token_stability PROPERTIES TIMEOUT 30)

# Integration & compositor E2E suites
add_test(NAME verso_integration_ipc_e2e
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/integration/test_ipc_e2e.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_integration_ipc_e2e PROPERTIES TIMEOUT 180 SKIP_RETURN_CODE 77)

add_test(NAME verso_integration_command_behavior
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/integration/test_command_behavior.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_integration_command_behavior PROPERTIES TIMEOUT 90 SKIP_RETURN_CODE 77)

add_test(NAME verso_integration_fullscreen_toggle
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/integration/test_fullscreen_toggle.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_integration_fullscreen_toggle PROPERTIES TIMEOUT 60 SKIP_RETURN_CODE 77)

add_test(NAME verso_integration_robustness
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/integration/test_robustness.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_integration_robustness PROPERTIES TIMEOUT 90 SKIP_RETURN_CODE 77)

add_test(NAME verso_e2e_pickers_grid
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/e2e/test_pickers_grid.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_e2e_pickers_grid PROPERTIES TIMEOUT 120 SKIP_RETURN_CODE 77)

# Policy suites (label = policy)
add_test(NAME verso_policy_api_surface
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/test_api_surface.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_api_surface PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

foreach(psuite IN ITEMS
    errors context vars scope effect_prompt commands advice hooks help
    modes decorations keymaps config auto_rules)
  add_test(NAME verso_policy_${psuite}
    COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/test_${psuite}.sh
    WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
  set_tests_properties(verso_policy_${psuite} PROPERTIES
    LABELS "policy"
    TIMEOUT 60
    SKIP_RETURN_CODE 77)
endforeach()

add_test(NAME verso_policy_events
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/test_events.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_events PROPERTIES
  LABELS "policy"
  TIMEOUT 90
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_substrate_gate
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/test_substrate_gate.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_substrate_gate PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

foreach(jsuite IN ITEMS
    substrate ui_nodes ui_events ui_keys ui_views ui_grid ui_components ui_floats ui_sidebar ui_overlays ui_repl ui_panes)
  add_test(NAME verso_policy_${jsuite}
    COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_${jsuite}.janet
    WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
  set_tests_properties(verso_policy_${jsuite} PROPERTIES
    LABELS "policy"
    TIMEOUT 60
    SKIP_RETURN_CODE 77)
endforeach()

add_test(NAME verso_policy_links_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_links.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_links_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_async_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_async.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_async_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_limits_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_limits.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_limits_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

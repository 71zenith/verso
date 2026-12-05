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
  src/ui/editor.cpp
  src/ui/repl_view.cpp
  src/ui/pane.cpp
  src/ui/node.cpp
  src/ui/virtual_list.cpp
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
  tests/test_core.cpp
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
add_test(NAME verso_core_tests COMMAND verso-tests)
set_tests_properties(verso_core_tests PROPERTIES TIMEOUT 60)
# Guard the compaction claim: buffer.cpp was pure layout reflow in
# the trim commit and must stay token-identical to the pre-trim baseline.
# bindings.cpp and vm.cpp were also token-identical at trim time, but later
# intentional refactors (helper consolidation and M6-T1 hook dispatch) changed them,
# so they are no longer valid pre-trim guard targets.
add_test(NAME verso_token_stability_buffer
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/check_token_stability.sh
          src/ui/buffer.cpp f9ba265^
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_token_stability_buffer PROPERTIES TIMEOUT 30)
# Portable IPC suites (no compositor needed) so `ctest` catches command-level
# regressions, not just core/token stability. The wtype harnesses need niri and
# are intentionally excluded; they are run by the full battery script.
foreach(suite test_ipc_e2e.sh test_commands_b.sh test_commands_c.sh test_robustness.sh test_pickers_grid.sh)
  add_test(NAME verso_${suite}
    COMMAND bash ${CMAKE_SOURCE_DIR}/tests/${suite}
    WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
endforeach()
set_tests_properties(verso_test_ipc_e2e.sh PROPERTIES TIMEOUT 180 SKIP_RETURN_CODE 77)
set_tests_properties(verso_test_commands_b.sh PROPERTIES TIMEOUT 90 SKIP_RETURN_CODE 77)
set_tests_properties(verso_test_commands_c.sh PROPERTIES TIMEOUT 60 SKIP_RETURN_CODE 77)
set_tests_properties(verso_test_robustness.sh PROPERTIES TIMEOUT 90 SKIP_RETURN_CODE 77)
set_tests_properties(verso_test_pickers_grid.sh PROPERTIES TIMEOUT 120 SKIP_RETURN_CODE 77)
add_test(NAME verso_api_surface_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/api_surface_test.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_api_surface_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_errors_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_errors.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_errors_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_context_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_context.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_context_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_vars_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_vars.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_vars_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_scope_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_scope.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_scope_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_effect_prompt_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_effect_prompt.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_effect_prompt_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_commands_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_commands.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_commands_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_advice_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_advice.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_advice_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_hooks_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_hooks.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_hooks_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_help_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_help.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_help_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_m1_substrate_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_policy_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_m1_substrate.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_m1_substrate_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_m1_gate_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/test_m1_gate.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_m1_gate_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_modes_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_modes.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_modes_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)
add_test(NAME verso_policy_decorations_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_decorations.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_decorations_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_keymaps_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_keymaps.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_keymaps_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_config_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_config.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_config_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_auto_rules_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_auto_rules.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_auto_rules_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_events_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/test_policy_events.sh
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_events_test PROPERTIES
  LABELS "policy"
  TIMEOUT 90
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_ui_nodes_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_policy_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_ui_nodes.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_ui_nodes_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_ui_events_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_policy_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_ui_events.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_ui_events_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_ui_keys_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_policy_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_ui_keys.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_ui_keys_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_ui_views_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_policy_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_ui_views.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_ui_views_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_ui_grid_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_policy_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_ui_grid.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_ui_grid_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

add_test(NAME verso_policy_ui_components_test
  COMMAND bash ${CMAKE_SOURCE_DIR}/tests/policy/run_policy_suite.sh ${CMAKE_SOURCE_DIR}/tests/policy/test_ui_components.janet
  WORKING_DIRECTORY ${CMAKE_SOURCE_DIR})
set_tests_properties(verso_policy_ui_components_test PROPERTIES
  LABELS "policy"
  TIMEOUT 60
  SKIP_RETURN_CODE 77)

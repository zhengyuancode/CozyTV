# Project-level configuration.
cmake_minimum_required(VERSION 3.14)
project(cozytv LANGUAGES CXX)

# The name of the executable created for the application. Change this to change
# the on-disk name of your application.
set(BINARY_NAME "CozyTV")

# Explicitly opt in to modern CMake behaviors to avoid warnings with recent
# versions of CMake.
cmake_policy(VERSION 3.14...3.25)

# Define build configuration option.
get_property(IS_MULTICONFIG GLOBAL PROPERTY GENERATOR_IS_MULTI_CONFIG)
if(IS_MULTICONFIG)
  set(CMAKE_CONFIGURATION_TYPES "Debug;Profile;Release"
    CACHE STRING "" FORCE)
else()
  if(NOT CMAKE_BUILD_TYPE AND NOT CMAKE_CONFIGURATION_TYPES)
    set(CMAKE_BUILD_TYPE "Debug" CACHE
      STRING "Flutter build mode" FORCE)
    set_property(CACHE CMAKE_BUILD_TYPE PROPERTY STRINGS
      "Debug" "Profile" "Release")
  endif()
endif()
# Define settings for the Profile build mode.
set(CMAKE_EXE_LINKER_FLAGS_PROFILE "${CMAKE_EXE_LINKER_FLAGS_RELEASE}")
set(CMAKE_SHARED_LINKER_FLAGS_PROFILE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE}")
set(CMAKE_C_FLAGS_PROFILE "${CMAKE_C_FLAGS_RELEASE}")
set(CMAKE_CXX_FLAGS_PROFILE "${CMAKE_CXX_FLAGS_RELEASE}")

# Use Unicode for all projects.
add_definitions(-DUNICODE -D_UNICODE)

# Compilation settings that should be applied to most targets.
#
# Be cautious about adding new options here, as plugins use this function by
# default. In most cases, you should add new options to specific targets instead
# of modifying this function.
function(APPLY_STANDARD_SETTINGS TARGET)
  target_compile_features(${TARGET} PUBLIC cxx_std_17)
  target_compile_options(${TARGET} PRIVATE /W4 /WX /wd4100)
  target_compile_options(${TARGET} PRIVATE /EHsc)
  target_compile_definitions(${TARGET} PRIVATE "_HAS_EXCEPTIONS=0")
  target_compile_definitions(${TARGET} PRIVATE "$<$<CONFIG:Debug>:_DEBUG>")
endfunction()

# Flutter library and tool build rules.
set(FLUTTER_MANAGED_DIR "${CMAKE_CURRENT_SOURCE_DIR}/flutter")
add_subdirectory(${FLUTTER_MANAGED_DIR})

# Application build; see runner/CMakeLists.txt.
add_subdirectory("runner")


# Generated plugin build rules, which manage building the plugins and adding
# them to the application.
include(flutter/generated_plugins.cmake)


# === Installation ===
# Support files are copied into place next to the executable, so that it can
# run in place. This is done instead of making a separate bundle (as on Linux)
# so that building and running from within Visual Studio will work.
set(BUILD_BUNDLE_DIR "$<TARGET_FILE_DIR:${BINARY_NAME}>")
# Make the "install" step default, as it's required to run.
set(CMAKE_VS_INCLUDE_INSTALL_TO_DEFAULT_BUILD 1)
if(CMAKE_INSTALL_PREFIX_INITIALIZED_TO_DEFAULT)
  set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "..." FORCE)
endif()

set(INSTALL_BUNDLE_DATA_DIR "${CMAKE_INSTALL_PREFIX}/data")
set(INSTALL_BUNDLE_LIB_DIR "${CMAKE_INSTALL_PREFIX}")

install(TARGETS ${BINARY_NAME} RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  COMPONENT Runtime)

install(FILES "${FLUTTER_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
  COMPONENT Runtime)

if(PLUGIN_BUNDLED_LIBRARIES)
  install(FILES "${PLUGIN_BUNDLED_LIBRARIES}"
    DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
    COMPONENT Runtime)
endif()

# Copy the native assets provided by the hook/build.dart from all packages.
set(NATIVE_ASSETS_DIR "${PROJECT_BUILD_DIR}native_assets/windows/")
install(DIRECTORY "${NATIVE_ASSETS_DIR}"
   DESTINATION "${INSTALL_BUNDLE_LIB_DIR}"
   COMPONENT Runtime)

# Fully re-copy the assets directory on each build to avoid having stale files
# from a previous install.
set(FLUTTER_ASSET_DIR_NAME "flutter_assets")
install(CODE "
  file(REMOVE_RECURSE \"${INSTALL_BUNDLE_DATA_DIR}/${FLUTTER_ASSET_DIR_NAME}\")
  " COMPONENT Runtime)
install(DIRECTORY "${PROJECT_BUILD_DIR}/${FLUTTER_ASSET_DIR_NAME}"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}" COMPONENT Runtime)

# Install the AOT library on non-Debug builds only.
install(FILES "${AOT_LIBRARY}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"
  CONFIGURATIONS Profile;Release
  COMPONENT Runtime)

# Watch rooms use the signed iroh native library. Keep the version and hashes
# in sync with pubspec.yaml (iroh_quic), tool/irohdart_ffi.podspec and the
# Windows assets in https://github.com/snowpinelabs/iroh_dart/releases/tag/v1.7.0.
set(COZYTV_IROH_VERSION "1.7.0")
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(ARM64|arm64|aarch64)$" OR CMAKE_GENERATOR_PLATFORM MATCHES "^(ARM64|arm64)$")
  set(COZYTV_IROH_TRIPLE "aarch64-pc-windows-msvc")
  set(COZYTV_IROH_SHA256 "d75a4e48eee90951d0776bdd7cc294237baca5c896a44f057be2decc4ded7e54")
else()
  set(COZYTV_IROH_TRIPLE "x86_64-pc-windows-msvc")
  set(COZYTV_IROH_SHA256 "d3d8fa1e4adaea5f3b881945724fb29f98ced8bbbb185a6fbe0d2f7773478bc2")
endif()
set(COZYTV_IROH_DLL "${CMAKE_BINARY_DIR}/irohdart_ffi-${COZYTV_IROH_TRIPLE}.dll")
set(COZYTV_IROH_NEEDS_DOWNLOAD TRUE)
if(EXISTS "${COZYTV_IROH_DLL}")
  file(SHA256 "${COZYTV_IROH_DLL}" COZYTV_IROH_ACTUAL_SHA256)
  if(COZYTV_IROH_ACTUAL_SHA256 STREQUAL COZYTV_IROH_SHA256)
    set(COZYTV_IROH_NEEDS_DOWNLOAD FALSE)
  endif()
endif()
if(COZYTV_IROH_NEEDS_DOWNLOAD)
  message(STATUS "Downloading irohdart_ffi ${COZYTV_IROH_TRIPLE} v${COZYTV_IROH_VERSION}")
  file(REMOVE "${COZYTV_IROH_DLL}")
  file(DOWNLOAD
    "https://github.com/snowpinelabs/iroh_dart/releases/download/v${COZYTV_IROH_VERSION}/irohdart_ffi-${COZYTV_IROH_TRIPLE}.dll"
    "${COZYTV_IROH_DLL}"
    EXPECTED_HASH SHA256=${COZYTV_IROH_SHA256}
    TLS_VERIFY ON
    STATUS COZYTV_IROH_DOWNLOAD_STATUS)
  list(GET COZYTV_IROH_DOWNLOAD_STATUS 0 COZYTV_IROH_DOWNLOAD_CODE)
  if(NOT COZYTV_IROH_DOWNLOAD_CODE EQUAL 0)
    list(GET COZYTV_IROH_DOWNLOAD_STATUS 1 COZYTV_IROH_DOWNLOAD_ERROR)
    file(REMOVE "${COZYTV_IROH_DLL}")
    message(FATAL_ERROR "Failed to download irohdart_ffi: ${COZYTV_IROH_DOWNLOAD_ERROR}")
  endif()
endif()
install(FILES "${COZYTV_IROH_DLL}"
  DESTINATION "${CMAKE_INSTALL_PREFIX}"
  RENAME "irohdart_ffi.dll"
  COMPONENT Runtime)

# Ship a double-clickable uninstaller next to the executable so users can
# remove CozyTV and its local data without launching PowerShell themselves.
add_executable(CozyTVUninstaller WIN32
  "${CMAKE_CURRENT_SOURCE_DIR}/uninstaller/main.cpp"
)
set_target_properties(CozyTVUninstaller PROPERTIES OUTPUT_NAME "uninstall")
apply_standard_settings(CozyTVUninstaller)
# Sources are UTF-8 without BOM; without /utf-8 MSVC decodes them with the
# system code page, mangling Chinese strings and tripping C4819 under /WX.
target_compile_options(CozyTVUninstaller PRIVATE /utf-8)
target_link_libraries(CozyTVUninstaller PRIVATE
  user32
  shell32
  ole32
  uuid
  version
)
install(TARGETS CozyTVUninstaller RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

# Ship a small native update helper next to the executable. The running app
# hands the downloaded staging directory to it, exits, and lets the helper
# replace files and relaunch CozyTV without a console window.
add_executable(CozyTVUpdater WIN32
  "${CMAKE_CURRENT_SOURCE_DIR}/updater/main.cpp"
)
set_target_properties(CozyTVUpdater PROPERTIES OUTPUT_NAME "updater")
apply_standard_settings(CozyTVUpdater)
# See CozyTVUninstaller: keep UTF-8 sources decoded as UTF-8 on any locale.
target_compile_options(CozyTVUpdater PRIVATE /utf-8)
target_link_libraries(CozyTVUpdater PRIVATE
  user32
  shell32
  ole32
  uuid
  version
)
install(TARGETS CozyTVUpdater RUNTIME DESTINATION "${CMAKE_INSTALL_PREFIX}"
  COMPONENT Runtime)

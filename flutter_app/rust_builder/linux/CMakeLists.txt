# The Flutter tooling requires that developers have CMake 3.10 or later
# installed. You should not increase this version, as doing so will cause
# the plugin to fail to compile for some customers of the plugin.
cmake_minimum_required(VERSION 3.10)

# Project-level configuration.
set(PROJECT_NAME "poly_core")
project(${PROJECT_NAME} LANGUAGES CXX)

include("../cargokit/cmake/cargokit.cmake")
get_filename_component(_POLY_LIST_REALDIR "${CMAKE_CURRENT_LIST_DIR}" REALPATH)
get_filename_component(_POLY_RUST_REALDIR "${_POLY_LIST_REALDIR}/../../rust" REALPATH)
string(REGEX REPLACE "[^/]+" ".." _POLY_UP_SRC "${CMAKE_CURRENT_SOURCE_DIR}")
string(REGEX REPLACE "[^/]+" ".." _POLY_UP_REAL "${_POLY_LIST_REALDIR}")
string(REGEX REPLACE "^/" "" _POLY_UP_REL "${_POLY_UP_SRC}${_POLY_UP_REAL}")
set(_POLY_MANIFEST_DIR "${_POLY_UP_REL}${_POLY_RUST_REALDIR}")
apply_cargokit(${PROJECT_NAME} "${_POLY_MANIFEST_DIR}" poly_core "")

# List of absolute paths to libraries that should be bundled with the plugin.
# This list could contain prebuilt libraries, or libraries created by an
# external build triggered from this build file.
set(poly_core_bundled_libraries
  "${${PROJECT_NAME}_cargokit_lib}"
  PARENT_SCOPE
)

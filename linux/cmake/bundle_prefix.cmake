# SPDX-License-Identifier: MIT
# Packaging always produces a relocatable bundle, never a system installation.
# Force the current build path even after an interrupted configure cached the
# system default or a previous workspace. Establish this before plugin setup.
set(BUILD_BUNDLE_DIR "${PROJECT_BINARY_DIR}/bundle")
set(CMAKE_INSTALL_PREFIX "${BUILD_BUNDLE_DIR}" CACHE PATH "App bundle" FORCE)

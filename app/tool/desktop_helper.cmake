# Build with the SDK already selected by Flutter. End users run only the AOT executable.
get_directory_property(helper_sdk DIRECTORY "${FLUTTER_MANAGED_DIR}" DEFINITION FLUTTER_ROOT)
set(helper_dart "${helper_sdk}/bin/cache/dart-sdk/bin/dart${CMAKE_EXECUTABLE_SUFFIX}")
set(helper_app "${CMAKE_CURRENT_SOURCE_DIR}/..")
set(helper_source "${helper_app}/tool/dropdrawer_push.dart")
set(helper_binary "${CMAKE_CURRENT_BINARY_DIR}/helper/dropdrawer-push${CMAKE_EXECUTABLE_SUFFIX}")
if(FLUTTER_TARGET_PLATFORM MATCHES "-(arm64|x64)$")
  set(helper_arch "--target-arch=${CMAKE_MATCH_1}")
endif()
add_custom_command(OUTPUT "${helper_binary}"
  COMMAND "${CMAKE_COMMAND}" -E make_directory "${CMAKE_CURRENT_BINARY_DIR}/helper"
  COMMAND "${helper_dart}" compile exe ${helper_arch}
    "--packages=${helper_app}/.dart_tool/package_config.json" "${helper_source}" -o "${helper_binary}"
  DEPENDS "${helper_source}" "${helper_app}/tool/delivery_mcp.dart" "${helper_app}/pubspec.lock" "${helper_app}/.dart_tool/package_config.json" "${helper_dart}"
  VERBATIM)
add_custom_target(desktop_delivery_helper DEPENDS "${helper_binary}")
add_dependencies(${BINARY_NAME} desktop_delivery_helper)
install(PROGRAMS "${helper_binary}" DESTINATION "${CMAKE_INSTALL_PREFIX}" COMPONENT Runtime)

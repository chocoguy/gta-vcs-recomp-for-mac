# Host platform layer (docs/NATIVE_RENDERER.md, docs/MACOS.md): the AppKit window and event loop, GameController input,
# CoreAudio output and the Dear ImGui context with its macOS input backend (platform_macos.mm; no SDL since 2026-12-09).
# The runtime links it (with src/render) through ps2_host_backend (PS2X_HOST_PLATFORM_TARGET).
include(FetchContent)

# Same version the runtime's debug panel was written against; the runtime reuses this target.
FetchContent_Declare(
    imgui
    GIT_REPOSITORY "https://github.com/ocornut/imgui.git"
    GIT_TAG "v1.92.7-docking"
    GIT_SHALLOW TRUE
)
FetchContent_MakeAvailable(imgui)
add_library(imgui STATIC
    "${imgui_SOURCE_DIR}/imgui.cpp"
    "${imgui_SOURCE_DIR}/imgui_draw.cpp"
    "${imgui_SOURCE_DIR}/imgui_tables.cpp"
    "${imgui_SOURCE_DIR}/imgui_widgets.cpp"
    "${imgui_SOURCE_DIR}/imgui_demo.cpp"
)
target_include_directories(imgui PUBLIC "${imgui_SOURCE_DIR}")
set(VCS_IMGUI_BACKENDS_DIR "${imgui_SOURCE_DIR}/backends" CACHE INTERNAL "")

# deflate.cpp compresses the screenshots (writePng): no zlib since 2026-11-27 (DECISIONS.md)
add_library(vcs_platform STATIC
    platform_macos.mm
    deflate.cpp
    display_link.mm
    "${imgui_SOURCE_DIR}/backends/imgui_impl_osx.mm"
)
# Objective-C++ with ARC: the platform layer, the display link (docs/PERFORMANCE.md 34) and Dear ImGui's macOS backend
set_source_files_properties(platform_macos.mm display_link.mm "${imgui_SOURCE_DIR}/backends/imgui_impl_osx.mm"
                            PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
target_include_directories(vcs_platform PUBLIC "${CMAKE_SOURCE_DIR}/src"
                           PRIVATE "${imgui_SOURCE_DIR}/backends")
target_link_libraries(vcs_platform PUBLIC imgui PRIVATE
    "-framework AppKit" "-framework QuartzCore" "-framework GameController" "-framework CoreHaptics"
    "-framework AudioToolbox" "-framework CoreAudio")
# upstream's multi-viewport OpenGL call (not used: no viewports)
set_property(SOURCE "${imgui_SOURCE_DIR}/backends/imgui_impl_osx.mm" APPEND PROPERTY COMPILE_OPTIONS "-Wno-deprecated-declarations")

# Renderer pieces on top of the RHI: the window presenter and the HW GS renderer's shaders (docs/NATIVE_RENDERER.md).
# The shaders are hand-written MSL (shaders/*.metal, the source since 2026-12-09): each file's text goes into a header
# (shaders/msl/<name>.h, array k_<name>_msl) and the Metal device compiles it at run time - no shader compiler on a
# player's Mac. `python3 tools/shaders.py check` compiles every function and specialisation on this Mac's device.
set(VCS_SHADER_OUT "${CMAKE_CURRENT_BINARY_DIR}/shaders")
set(VCS_SHADER_DIR "${CMAKE_CURRENT_SOURCE_DIR}/shaders")
file(MAKE_DIRECTORY "${VCS_SHADER_OUT}/msl")

find_package(Python3 REQUIRED COMPONENTS Interpreter)
set(VCS_SHADER_HEADERS "")
file(GLOB _vcs_msl CONFIGURE_DEPENDS "${VCS_SHADER_DIR}/*.metal")
foreach(src IN LISTS _vcs_msl)
    get_filename_component(name "${src}" NAME_WE)
    set(out "${VCS_SHADER_OUT}/msl/${name}.h")
    add_custom_command(
        OUTPUT "${out}"
        COMMAND "${Python3_EXECUTABLE}" -I "${CMAKE_SOURCE_DIR}/tools/shaders.py" header --msl "${src}"
                --name k_${name}_msl --out "${out}"
        DEPENDS "${src}" "${CMAKE_SOURCE_DIR}/tools/shaders.py"
        COMMENT "msl ${name}.metal"
        VERBATIM)
    list(APPEND VCS_SHADER_HEADERS "${out}")
endforeach()

add_library(vcs_render STATIC
    presenter.cpp
    gs_shaders.cpp
    ui_renderer.cpp
    ${VCS_SHADER_HEADERS}
)
target_include_directories(vcs_render PUBLIC "${CMAKE_SOURCE_DIR}/src" PRIVATE "${VCS_SHADER_OUT}")
target_link_libraries(vcs_render PUBLIC vcs_rhi vcs_platform imgui)

# Render hardware interface (rhi.h) and its backends: Metal (rhi/metal; the only file that sees Metal) and null
# (VCS_RHI=null: no GPU work, for bring-up and tests of the CPU side). D3D11 and Vulkan went with the other platforms
# (DECISIONS.md 2026-12-08).
add_library(vcs_rhi STATIC rhi.cpp null/rhi_null.cpp metal/rhi_metal.mm)
target_include_directories(vcs_rhi PUBLIC "${CMAKE_SOURCE_DIR}/src" PRIVATE "${VCS_IMGUI_BACKENDS_DIR}")
target_link_libraries(vcs_rhi PUBLIC imgui)
# Objective-C++ with ARC; the MSL shaders are compiled by the device at run time (rhi_metal.mm)
set_source_files_properties(metal/rhi_metal.mm PROPERTIES COMPILE_OPTIONS "-fobjc-arc")
target_compile_definitions(vcs_rhi PUBLIC VCS_HAVE_METAL=1)
target_link_libraries(vcs_rhi PRIVATE "-framework Metal" "-framework QuartzCore" "-framework Foundation")

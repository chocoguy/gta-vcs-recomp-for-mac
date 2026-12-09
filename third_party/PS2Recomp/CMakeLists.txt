cmake_minimum_required(VERSION 3.21)

project(PS2RetroX)

# [gta-recomp] subprojects use this instead of CMAKE_SOURCE_DIR so the tree can be add_subdirectory()d
set(PS2X_ROOT_DIR "${CMAKE_CURRENT_SOURCE_DIR}")

set(CMAKE_EXPORT_COMPILE_COMMANDS ON)

option(PS2X_BUILD_RECOMP "Build ps2xRecomp" ON)
option(PS2X_BUILD_RUNTIME "Build ps2xRuntime" ON)
option(PS2X_BUILD_ANALYZER "Build ps2xAnalyzer" ON)
option(PS2X_BUILD_TEST "Build ps2xTest" ON)
option(PS2X_BUILD_STUDIO "Build ps2xStudio" ON)

# [gta-recomp] Apple Silicon only (DECISIONS.md 2026-12-08): the SSE code (the recompiled game, the runtime, the VU
# helpers) runs through sse2neon - the Vita / Android / Windows ARM / Linux ARM branches of upstream PS2Recomp went.
include(FetchContent)
FetchContent_Declare(
    sse2neon
    GIT_REPOSITORY https://github.com/DLTcollab/sse2neon.git
    GIT_TAG v1.9.1
    GIT_SHALLOW TRUE
)
FetchContent_MakeAvailable(sse2neon)

include_directories(${sse2neon_SOURCE_DIR})
add_compile_definitions(USE_SSE2NEON)
# [gta-recomp] The x86 results bit for bit (docs/MACOS.md): PS2 floats with an all-ones exponent are NaN on the host
# and go through minps / maxps (VMINI / VMAX), which return the second operand on NaN on x86 only with this; division
# and square root exact instead of NEON's estimates.
add_compile_definitions(SSE2NEON_PRECISE_MINMAX=1 SSE2NEON_PRECISE_DIV=1 SSE2NEON_PRECISE_SQRT=1
                        SSE2NEON_PRECISE_DP=1)

if(PS2X_BUILD_RECOMP)
    add_subdirectory("ps2xRecomp")
endif()

if(PS2X_BUILD_RUNTIME)
    add_subdirectory("ps2xIOP")
    add_subdirectory("ps2xRuntime")
endif()

if(PS2X_BUILD_ANALYZER)
    add_subdirectory("ps2xAnalyzer")
endif()

if(PS2X_BUILD_TEST)
    add_subdirectory("ps2xTest")
endif()

if(PS2X_BUILD_STUDIO)
    add_subdirectory("ps2xStudio")
endif()

include(CheckIPOSupported)

check_ipo_supported(RESULT IPO_SUPPORTED OUTPUT IPO_ERROR)

# [gta-recomp] Apple Silicon only (DECISIONS.md 2026-12-08): PS2X_CPU is ARM64, the M1 being the baseline of every
# M-series chip. The SSE code runs through sse2neon (../CMakeLists.txt, USE_SSE2NEON). The x86 levels (AVX2 / AVX /
# SSE4) went with Windows and Linux.
if(NOT PS2X_CPU)
    set(PS2X_CPU "ARM64")
endif()
string(TOUPPER "${PS2X_CPU}" PS2X_CPU)
if(NOT PS2X_CPU STREQUAL "ARM64")
    message(FATAL_ERROR "PS2X_CPU=${PS2X_CPU}: ARM64 (Apple Silicon) only")
endif()
set(_ps2x_arch_clang "-mcpu=apple-m1")

function(EnableFastReleaseMode TargetName)
    message("> Enabling optimization for: ${TargetName}")
    # [gta-recomp] Apple's clang. -ffp-contract=off in every configuration: arm64 always has FMA and clang would fuse
    # `a + b * c` into one rounding; the PS2's FMACs (VU and EE FPU) round the product and the sum separately. The runtime
    # and generated code read guest memory through casts: -fno-strict-aliasing. LTO is opt-in (PS2X_LTO=THIN|FULL): with
    # full LTO every relink of the 150 MB game re-codegens everything, which kills iteration time.
    target_compile_options(${TargetName} PRIVATE -ffp-contract=off -fno-strict-aliasing
        $<$<CONFIG:Release>:-O2 -DNDEBUG ${_ps2x_arch_clang} -fno-math-errno -fno-stack-protector>)
    get_target_property(_type ${TargetName} TYPE)
    if(PS2X_LTO STREQUAL "THIN")
        # [gta-recomp] Apple's linker (ld64) runs ThinLTO through libLTO: its own cache and object-path flags
        target_compile_options(${TargetName} PRIVATE $<$<CONFIG:Release>:-flto=thin>)
        if(_type STREQUAL "EXECUTABLE")
            target_link_options(${TargetName} PRIVATE $<$<CONFIG:Release>:-flto=thin
                                -Wl,-cache_path_lto,${CMAKE_BINARY_DIR}/lto-cache
                                -Wl,-prune_after_lto,259200 -Wl,-max_relative_cache_size_lto,10
                                -Wl,-object_path_lto,${CMAKE_BINARY_DIR}/lto-objects>)
            # (ld64 has no ThinLTO job count: libLTO takes one backend per core)
        endif()
    elseif(PS2X_LTO STREQUAL "FULL" AND IPO_SUPPORTED)
        set_property(TARGET ${TargetName} PROPERTY INTERPROCEDURAL_OPTIMIZATION_RELEASE TRUE)
    endif()
    # [gta-recomp] Profile-guided optimisation (PS2X_PGO, tools/build.py --opt pgo): GEN = instrumented build that
    # writes a .profraw when the game exits; a .profdata path = optimise with that profile. Functions the profile
    # doesn't match (code changed since) are optimised as without it.
    if(PS2X_PGO STREQUAL "GEN")
        target_compile_options(${TargetName} PRIVATE $<$<CONFIG:Release>:-fprofile-instr-generate>)
        target_compile_definitions(${TargetName} PRIVATE $<$<CONFIG:Release>:PS2X_PGO_GEN=1>)
        if(_type STREQUAL "EXECUTABLE")
            target_link_options(${TargetName} PRIVATE $<$<CONFIG:Release>:-fprofile-instr-generate>)
        endif()
    elseif(PS2X_PGO)
        target_compile_options(${TargetName} PRIVATE $<$<CONFIG:Release>:-fprofile-instr-use=${PS2X_PGO}
                               -Wno-profile-instr-out-of-date -Wno-profile-instr-unprofiled -Wno-profile-instr-missing
                               -Wno-backend-plugin>)
    endif()
endfunction()

#!/usr/bin/env python3
"""The Metal shaders. Since 2026-12-09 the hand-written MSL in src/render/shaders/*.metal is the source (DECISIONS.md;
before, HLSL through glslang and SPIRV-Cross). The build embeds each file's text as a C header; the Metal device compiles
it at run time (the Command Line Tools have no Metal compiler, a player's Mac needs none). Standard library only.

    python3 tools/shaders.py check [--quiet]   compile every source and every specialisation of SPECIALISED on this Mac's
                                               Metal device (a small helper built with Apple's clang): exit 1 on an
                                               error; 0 with a note when there is no Metal device (a virtual Mac)
    python3 tools/shaders.py header --msl F.metal --name N --out H [--source S --entry E]
                                               the C header the build includes: N = the file's text (--source / --entry
                                               only name it in the comment; the launcher's committed MSL uses them)
"""
import argparse
import itertools
import os
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
SOURCES = os.path.join(ROOT, "src", "render", "shaders")

# The functions of each source and the function-constant values each is used with (rhi::ShaderCode::constants):
# gs_draw_ps by sample mode 0..6, dual source, shader depth (render/gs_shaders.cpp)
SPECIALISED = {
    "gs_draw.metal": ["gs_draw_vs", "gs_world_vs", "gs_lit_vs"] +
                     ["gs_draw_ps:%d,%d,%d" % c for c in itertools.product(range(7), (0, 1), (0, 1))],
    "gs_util.metal": ["gs_quad_vs", "gs_blit_ps", "gs_fill_color_ps", "gs_fill_depth_ps"],
    "present.metal": ["present_vs", "present_ps"],
    "ui.metal": ["ui_vs", "ui_ps"],
}

# The helper: compiles one source as the game does (rhi_metal.mm: MSL 3.0, fast math off) and makes each function,
# specialised by int constants 0..n-1. Prints one line per failure.
HELPER = r'''
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <string>
int main(int argc, char **argv)
{
    @autoreleasepool
    {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) { std::printf("no-device\n"); return 3; }
        NSError *error = nil;
        NSString *text = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:argv[1]] encoding:NSUTF8StringEncoding error:&error];
        if (!text) { std::printf("error: cannot read %s\n", argv[1]); return 1; }
        MTLCompileOptions *options = [MTLCompileOptions new];
        options.mathMode = MTLMathModeSafe;
        options.languageVersion = MTLLanguageVersion3_0;
        id<MTLLibrary> library = [device newLibraryWithSource:text options:options error:&error];
        if (!library) { std::printf("error: %s\n", error.localizedDescription.UTF8String); return 1; }
        int failed = 0;
        for (int i = 2; i < argc; ++i)
        {
            std::string spec = argv[i], name = spec, values;
            const size_t colon = spec.find(':');
            if (colon != std::string::npos) { name = spec.substr(0, colon); values = spec.substr(colon + 1); }
            id<MTLFunction> fn = nil;
            NSString *ns = [NSString stringWithUTF8String:name.c_str()];
            if (values.empty())
                fn = [library newFunctionWithName:ns];
            else
            {
                MTLFunctionConstantValues *cv = [MTLFunctionConstantValues new];
                int index = 0;
                for (size_t at = 0; at <= values.size(); ++index)
                {
                    size_t next = values.find(',', at);
                    if (next == std::string::npos) next = values.size();
                    int v = std::atoi(values.substr(at, next - at).c_str());
                    [cv setConstantValue:&v type:MTLDataTypeInt atIndex:index];
                    at = next + 1;
                }
                fn = [library newFunctionWithName:ns constantValues:cv error:&error];
            }
            if (!fn)
            {
                std::printf("error: %s: %s\n", spec.c_str(), error ? error.localizedDescription.UTF8String : "no such function");
                ++failed;
            }
        }
        return failed ? 1 : 0;
    }
}
'''


def helper():
    """The helper's binary under build/ (made again when this script changes)."""
    out_dir = os.path.join(ROOT, "build", "shader_check")
    exe = os.path.join(out_dir, "msl_check")
    if os.path.isfile(exe) and os.path.getmtime(exe) >= os.path.getmtime(os.path.abspath(__file__)):
        return exe
    os.makedirs(out_dir, exist_ok=True)
    src = os.path.join(out_dir, "msl_check.mm")
    with open(src, "w", encoding="utf-8") as f:
        f.write(HELPER)
    subprocess.check_call(["xcrun", "clang++", "-std=c++17", "-fobjc-arc", "-O1", src, "-o", exe,
                           "-framework", "Metal", "-framework", "Foundation"])
    return exe


def check(quiet=False):
    exe = helper()
    bad = 0
    for name, functions in sorted(SPECIALISED.items()):
        path = os.path.join(SOURCES, name)
        r = subprocess.run([exe, path] + functions, capture_output=True, text=True)
        if r.returncode == 3:
            print("[shaders] no Metal device here: not checked")
            return True
        if r.returncode != 0:
            bad += 1
            print("[shaders] %s:\n%s" % (name, r.stdout.strip()))
        elif not quiet:
            print("[shaders] %s: %d functions" % (name, len(functions)))
    missing = sorted(n for n in os.listdir(SOURCES) if n.endswith(".metal") and n not in SPECIALISED)
    for n in missing:
        bad += 1
        print("[shaders] %s is not listed in tools/shaders.py SPECIALISED" % n)
    if not bad:
        print("[shaders] every shader compiles")
    return bad == 0


def check_if_changed():
    """check() when a source changed since the last check that passed (tools/build.py); True when all is well."""
    stamp = os.path.join(ROOT, "build", "shader_check", "passed")
    newest = max([os.path.getmtime(os.path.join(SOURCES, n)) for n in os.listdir(SOURCES) if n.endswith(".metal")] +
                 [os.path.getmtime(os.path.abspath(__file__))])
    if os.path.isfile(stamp) and os.path.getmtime(stamp) >= newest:
        return True
    print("[build] shaders changed: compiling them on this Mac's Metal device")
    if not check(quiet=True):
        return False
    os.makedirs(os.path.dirname(stamp), exist_ok=True)
    with open(stamp, "w", encoding="utf-8") as f:
        f.write("passed\n")
    return True


def header(a):
    with open(a.msl, encoding="utf-8") as f:
        msl = f.read()
    delimiter = "vcs_msl"
    if (")" + delimiter + '"') in msl:
        sys.exit("shaders: the MSL holds the raw string's delimiter")
    what = os.path.basename(a.source or a.msl) + (" (%s)" % a.entry if a.entry else "")
    lines = ["// Generated by tools/shaders.py from %s - do not edit." % what,
             "#pragma once",
             'static const char %s[] = R"%s(%s)%s";' % (a.name, delimiter, msl, delimiter)]
    tmp = a.out + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp, a.out)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("check")
    c.add_argument("--quiet", action="store_true")
    h = sub.add_parser("header")
    h.add_argument("--msl", required=True)
    h.add_argument("--name", required=True)
    h.add_argument("--out", required=True)
    h.add_argument("--source", default="")
    h.add_argument("--entry", default="")
    h.add_argument("-D", dest="defines", action="append", default=[])
    a = ap.parse_args()
    if a.cmd == "check":
        sys.exit(0 if check(a.quiet) else 1)
    header(a)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Approximate Metal Shading Language syntax/type lint for non-macOS hosts.

There is no Metal compiler on Linux, so this script rewrites every App/Shaders/*.metal
(and the headers they include) into C++ and compiles it with `clang++ -fsyntax-only`
against a generated mock of <metal_stdlib> built on clang ext_vector_type vectors.
It catches undeclared identifiers, wrong struct fields, wrong argument counts and most
vector type mismatches. It is NOT a substitute for `xcrun metal` (CI does that), and it
cannot see address-space errors (constant/device/thread are erased).

Usage: python3 scripts/metal_lint.py [--quiet]   (exit 0 = clean, 1 = errors, 2 = no clang)
"""
from __future__ import annotations

import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SHADERS = ROOT / "App" / "Shaders"

SCALARS = {"float": "float", "int": "int", "uint": "unsigned int", "bool": "bool",
           "short": "short", "ushort": "unsigned short", "uchar": "unsigned char", "char": "char"}


def gen_mock() -> str:
    L: list[str] = []
    a = L.append
    a("#pragma once")
    a("#include <stdint.h>")
    a("#define M_PI_F 3.14159265358979323846f")
    a("#define M_PI_H 3.14159265358979323846f")
    a("#define FLT_MAX 3.402823466e+38f")
    a("namespace metal {")
    a("typedef unsigned int uint; typedef unsigned short ushort; typedef unsigned char uchar;")
    for s, c in SCALARS.items():
        for n in (2, 3, 4):
            if s == "bool":
                a(f"typedef int {s}{n} __attribute__((ext_vector_type({n})));")
            else:
                a(f"typedef {c} {s}{n} __attribute__((ext_vector_type({n})));")
    # make_xN constructors (source rewrite floatN( -> make_floatN( )
    for s in ("float", "int", "uint", "bool", "short", "ushort", "uchar", "char"):
        base = SCALARS[s] if s != "bool" else "int"
        for n in (2, 3, 4):
            T = f"{s}{n}"
            a(f"inline {T} make_{T}(double x) {{ return ({T})(({base})x); }}")
            a(f"inline {T} make_{T}(float x) {{ return ({T})(({base})x); }}")
            a(f"inline {T} make_{T}(int x) {{ return ({T})(({base})x); }}")
            a(f"inline {T} make_{T}(unsigned int x) {{ return ({T})(({base})x); }}")
            a(f"inline {T} make_{T}(bool x) {{ return ({T})(({base})x); }}")
            # conversions from same-width vectors
            for s2 in ("float", "int", "uint", "short", "ushort", "uchar", "char"):
                a(f"inline {T} make_{T}({s2}{n} v) {{ return __builtin_convertvector(v, {T}); }}")
            if n == 2:
                a(f"inline {T} make_{T}(double x, double y) {{ {T} r; r.x = x; r.y = y; return r; }}")
            if n == 3:
                a(f"inline {T} make_{T}(double x, double y, double z) {{ {T} r; r.x = x; r.y = y; r.z = z; return r; }}")
                for s2 in ("float", "int", "uint"):
                    a(f"inline {T} make_{T}({s2}2 v, double z) {{ {T} r; r.x = v.x; r.y = v.y; r.z = z; return r; }}")
                    a(f"inline {T} make_{T}(double x, {s2}2 v) {{ {T} r; r.x = x; r.y = v.x; r.z = v.y; return r; }}")
            if n == 4:
                a(f"inline {T} make_{T}(double x, double y, double z, double w) {{ {T} r; r.x = x; r.y = y; r.z = z; r.w = w; return r; }}")
                for s2 in ("float", "int", "uint"):
                    a(f"inline {T} make_{T}({s2}3 v, double w) {{ {T} r; r.x = v.x; r.y = v.y; r.z = v.z; r.w = w; return r; }}")
                    a(f"inline {T} make_{T}(double x, {s2}3 v) {{ {T} r; r.x = x; r.y = v.x; r.z = v.y; r.w = v.z; return r; }}")
                    a(f"inline {T} make_{T}({s2}2 v, double z, double w) {{ {T} r; r.x = v.x; r.y = v.y; r.z = z; r.w = w; return r; }}")
                    a(f"inline {T} make_{T}({s2}2 v, {s2}2 u) {{ {T} r; r.x = v.x; r.y = v.y; r.z = u.x; r.w = u.y; return r; }}")
    FT = ["float2", "float3", "float4"]
    IT = ["int2", "int3", "int4", "uint2", "uint3", "uint4"]
    un = ["fabs", "floor", "ceil", "fract", "sqrt", "rsqrt", "exp", "exp2", "log", "log2", "sin", "cos",
          "tan", "asin", "acos", "atan", "sinh", "cosh", "tanh", "round", "trunc", "sign", "saturate", "abs"]
    a("inline float fract(float x) { return x - __builtin_floorf(x); }")
    a("inline float rsqrt(float x) { return 1.0f / __builtin_sqrtf(x); }")
    a("inline float saturate(float x) { return x < 0 ? 0.0f : (x > 1 ? 1.0f : x); }")
    a("inline float sign(float x) { return x > 0 ? 1.0f : (x < 0 ? -1.0f : 0.0f); }")
    for f in un:
        if f in ("fract", "rsqrt", "saturate", "sign"):
            continue
        cf = {"abs": "fabsf"}.get(f, f + "f")
        a(f"inline float {f}(float x) {{ return __builtin_{cf}(x); }}")
    a("inline int abs(int x) { return x < 0 ? -x : x; }")
    for T in FT:
        n = int(T[-1])
        for f in un:
            a(f"inline {T} {f}({T} v) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = {f}((float)v[i]); return r; }}")
    for T in ("int2", "int3", "int4"):
        n = int(T[-1])
        a(f"inline {T} abs({T} v) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = v[i] < 0 ? -v[i] : v[i]; return r; }}")
    # min/max/clamp
    for S in ("float", "int", "uint"):
        a(f"inline {SCALARS[S]} max({SCALARS[S]} x, {SCALARS[S]} y) {{ return x > y ? x : y; }}")
        a(f"inline {SCALARS[S]} min({SCALARS[S]} x, {SCALARS[S]} y) {{ return x < y ? x : y; }}")
        a(f"inline {SCALARS[S]} clamp({SCALARS[S]} x, {SCALARS[S]} lo, {SCALARS[S]} hi) {{ return min(max(x, lo), hi); }}")
    for T in FT + IT:
        n = int(T[-1])
        S = "float" if T.startswith("float") else ("int" if T.startswith("int") else "unsigned int")
        for f, op in (("max", ">"), ("min", "<")):
            a(f"inline {T} {f}({T} x, {T} y) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = x[i] {op} y[i] ? x[i] : y[i]; return r; }}")
            a(f"inline {T} {f}({T} x, {S} y) {{ return {f}(x, ({T})y); }}")
        a(f"inline {T} clamp({T} x, {T} lo, {T} hi) {{ return min(max(x, lo), hi); }}")
        a(f"inline {T} clamp({T} x, {S} lo, {S} hi) {{ return min(max(x, lo), hi); }}")
    for S, T in [("float", None)] + [("float", t) for t in FT]:
        if T is None:
            a("inline float pow(float x, float y) { return __builtin_powf(x, y); }")
            a("inline float atan2(float y, float x) { return __builtin_atan2f(y, x); }")
            a("inline float fmod(float x, float y) { return __builtin_fmodf(x, y); }")
            a("inline float step(float e, float x) { return x < e ? 0.0f : 1.0f; }")
            a("inline float mix(float x, float y, float t) { return x + (y - x) * t; }")
            a("inline float smoothstep(float e0, float e1, float x) { float t = saturate((x - e0) / (e1 - e0)); return t * t * (3 - 2 * t); }")
            a("inline float fma(float a, float b, float c) { return a * b + c; }")
            a("inline float dot(float a, float b) { return a * b; }")
            continue
        n = int(T[-1])
        a(f"inline {T} pow({T} x, {T} y) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = __builtin_powf(x[i], y[i]); return r; }}")
        a(f"inline {T} atan2({T} y, {T} x) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = __builtin_atan2f(y[i], x[i]); return r; }}")
        a(f"inline {T} fmod({T} x, {T} y) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = __builtin_fmodf(x[i], y[i]); return r; }}")
        a(f"inline {T} step({T} e, {T} x) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = step(e[i], x[i]); return r; }}")
        a(f"inline {T} step(float e, {T} x) {{ return step(({T})e, x); }}")
        a(f"inline {T} mix({T} x, {T} y, {T} t) {{ return x + (y - x) * t; }}")
        a(f"inline {T} mix({T} x, {T} y, float t) {{ return x + (y - x) * t; }}")
        a(f"inline {T} smoothstep({T} e0, {T} e1, {T} x) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = smoothstep(e0[i], e1[i], x[i]); return r; }}")
        a(f"inline {T} smoothstep(float e0, float e1, {T} x) {{ return smoothstep(({T})e0, ({T})e1, x); }}")
        a(f"inline {T} fma({T} a, {T} b, {T} c) {{ return a * b + c; }}")
        a(f"inline float dot({T} a, {T} b) {{ float s = 0; for (int i = 0; i < {n}; ++i) s += a[i] * b[i]; return s; }}")
        a(f"inline float length({T} v) {{ return __builtin_sqrtf(dot(v, v)); }}")
        a(f"inline float length_squared({T} v) {{ return dot(v, v); }}")
        a(f"inline float distance({T} a, {T} b) {{ return length(a - b); }}")
        a(f"inline {T} normalize({T} v) {{ return v * (1.0f / length(v)); }}")
        a(f"inline {T} reflect({T} i, {T} n) {{ return i - 2.0f * dot(n, i) * n; }}")
        a(f"inline {T} refract({T} i, {T} n, float eta) {{ return i * eta; }}")
        a(f"inline {T} faceforward({T} n, {T} i, {T} nref) {{ return dot(nref, i) < 0 ? n : -n; }}")
    a("inline float length(float v) { return __builtin_fabsf(v); }")
    a("inline float3 cross(float3 a, float3 b) { return a.yzx * b.zxy - a.zxy * b.yzx; }")
    # select / any / all
    for T in ["float", "int", "unsigned int"]:
        a(f"inline {T} select({T} a, {T} b, bool c) {{ return c ? b : a; }}")
    for T in FT + IT:
        n = int(T[-1])
        a(f"inline {T} select({T} a, {T} b, int{n} c) {{ {T} r; for (int i = 0; i < {n}; ++i) r[i] = c[i] ? b[i] : a[i]; return r; }}")
        a(f"inline {T} select({T} a, {T} b, bool c) {{ return c ? b : a; }}")
    for n in (2, 3, 4):
        a(f"inline bool any(int{n} c) {{ for (int i = 0; i < {n}; ++i) if (c[i]) return true; return false; }}")
        a(f"inline bool all(int{n} c) {{ for (int i = 0; i < {n}; ++i) if (!c[i]) return false; return true; }}")
    # matrices
    for n in (2, 3, 4):
        M, V = f"float{n}x{n}", f"float{n}"
        a(f"struct {M} {{ {V} c[{n}]; {M}() {{}} explicit {M}(float d) {{ for (int i = 0; i < {n}; ++i) {{ c[i] = ({V})0.0f; c[i][i] = d; }} }}")
        args = ", ".join(f"{V} a{i}" for i in range(n))
        sets = " ".join(f"c[{i}] = a{i};" for i in range(n))
        a(f"  {M}({args}) {{ {sets} }}")
        a(f"  {V} &operator[](int i) {{ return c[i]; }} const {V} &operator[](int i) const {{ return c[i]; }} }};")
        a(f"inline {V} operator*(const {M} &m, {V} v) {{ {V} r = ({V})0.0f; for (int i = 0; i < {n}; ++i) r += m.c[i] * v[i]; return r; }}")
        a(f"inline {M} operator*(const {M} &a, const {M} &b) {{ {M} r; for (int i = 0; i < {n}; ++i) r.c[i] = a * b.c[i]; return r; }}")
        a(f"inline {M} transpose(const {M} &m) {{ return m; }}")
    # textures & samplers
    a("enum class access { sample, read, write, read_write };")
    a("enum class address { clamp_to_edge, clamp_to_zero, clamp_to_border, repeat, mirrored_repeat };")
    a("enum class filter { nearest, linear };")
    a("enum class mip_filter { none, nearest, linear };")
    a("enum class coord { normalized, pixel };")
    a("enum class mem_flags { mem_none, mem_device, mem_threadgroup, mem_texture };")
    a("struct sampler { template <typename... A> constexpr sampler(A...) {} };")
    a("template <typename T> struct vec4_of;")
    a("template <> struct vec4_of<float> { typedef float4 type; };")
    a("template <> struct vec4_of<int> { typedef int4 type; };")
    a("template <> struct vec4_of<unsigned int> { typedef uint4 type; };")
    a("template <typename T, access A = access::sample> struct texture2d {")
    a("  typename vec4_of<T>::type sample(sampler s, float2 uv) const;")
    a("  typename vec4_of<T>::type sample(sampler s, float2 uv, int2 off) const;")
    a("  typename vec4_of<T>::type read(uint2 p, uint lod = 0) const;")
    a("  void write(typename vec4_of<T>::type v, uint2 p, uint lod = 0) const;")
    a("  uint get_width(uint lod = 0) const; uint get_height(uint lod = 0) const; };")
    a("template <typename T, access A = access::sample> struct texture3d {")
    a("  typename vec4_of<T>::type sample(sampler s, float3 uvw) const;")
    a("  typename vec4_of<T>::type read(uint3 p, uint lod = 0) const;")
    a("  void write(typename vec4_of<T>::type v, uint3 p, uint lod = 0) const;")
    a("  uint get_width(uint lod = 0) const; uint get_height(uint lod = 0) const; uint get_depth(uint lod = 0) const; };")
    a("template <typename T, access A = access::sample> struct depth2d {")
    a("  T sample(sampler s, float2 uv) const; T read(uint2 p, uint lod = 0) const;")
    a("  uint get_width(uint lod = 0) const; uint get_height(uint lod = 0) const; };")
    a("void discard_fragment();")
    a("void threadgroup_barrier(mem_flags f);")
    a("namespace raytracing {}")
    a("}  // namespace metal")
    return "\n".join(L) + "\n"


FLOAT_LIT_RE = re.compile(r"(?<![\w.])((?:\d+\.\d*|\.\d+)(?:[eE][+-]?\d+)?|\d+[eE][+-]?\d+)(?![\w.])")
CTOR_RE = re.compile(r"\b(float|int|uint|bool|short|ushort|uchar|char)([234])(\s*)\(")
QUAL_RE = re.compile(r"\b(vertex|fragment|kernel|constant|device|thread|threadgroup)\b(?!\s*::)")


def rewrite(text: str) -> str:
    out_lines = []
    for line in text.splitlines():
        stripped = line.lstrip()
        if stripped.startswith("#include") or stripped.startswith("//"):
            out_lines.append(line)
            continue
        # MSL has no double: unsuffixed floating literals are float
        line = FLOAT_LIT_RE.sub(lambda m: m.group(1) + "f", line)
        line = CTOR_RE.sub(lambda m: f"make_{m.group(1)}{m.group(2)}{m.group(3)}(", line)
        # address-space / stage qualifiers -> nothing (not inside comments after code; harmless)
        code, sep, comment = line.partition("//")
        code = QUAL_RE.sub("", code)
        out_lines.append(code + sep + comment)
    return "\n".join(out_lines) + "\n"


def static_rules(path: Path, text: str) -> list[str]:
    """Metal-3.0 specific textual rules the mock compiler cannot see."""
    errs = []
    for i, line in enumerate(text.splitlines(), 1):
        code = line.split("//")[0]
        if re.search(r"\bfloat\s+\w+\s*=\s*\w+\.sample\([^;]*\)\s*;", code) and not re.search(r"\)\s*\.\s*[rxyzw]\b", code):
            errs.append(f"{path.name}:{i}: texture sample assigned to scalar float without component select")
        if "<metal_raytracing>" in code:
            errs.append(f"{path.name}:{i}: <metal_raytracing> is not a valid header; use <metal_stdlib>")
        if re.search(r"\bhalf[234]?\b", code):
            errs.append(f"{path.name}:{i}: half types are not used in MetroRaze shaders (float/half mismatch risk)")
        if re.search(r"\[\[\s*depth\s*\(", code) and not re.search(r"\[\[\s*depth\s*\(\s*(any|greater|less)\s*\)\s*\]\]", code):
            errs.append(f"{path.name}:{i}: invalid depth attribute")
        if re.search(r"^\s*(constant|const)\s+\w+\s+\w+\s*\[\s*\w*\s*\]\s*=", code):
            errs.append(f"{path.name}:{i}: program-scope constant array (avoid; use switch/inline)")
    return errs


def main() -> int:
    quiet = "--quiet" in sys.argv
    clang = shutil.which("clang++")
    if not clang:
        print("metal_lint: clang++ not found — skipped")
        return 2
    metal_files = sorted(SHADERS.glob("*.metal"))
    headers = sorted(SHADERS.glob("*.h"))
    failures: list[str] = []
    with tempfile.TemporaryDirectory() as td:
        tdp = Path(td)
        inc = tdp / "inc"
        inc.mkdir()
        (inc / "metal_stdlib").write_text(gen_mock())
        for h in headers:
            (tdp / h.name).write_text(rewrite(h.read_text()))
        for m in metal_files:
            failures += static_rules(m, m.read_text())
            src = tdp / (m.stem + ".cpp")
            src.write_text("#define __METAL_VERSION__ 300\n" + rewrite(m.read_text()))
            cmd = [clang, "-std=c++17", "-fsyntax-only", "-ferror-limit=50",
                   "-Wno-unknown-attributes", "-Wno-unused-value", "-Wno-c++17-extensions",
                   "-Wno-ignored-attributes", "-Wno-undefined-inline",
                   "-I", str(inc), "-I", str(tdp), str(src)]
            r = subprocess.run(cmd, capture_output=True, text=True)
            diag = (r.stdout + r.stderr).strip()
            if r.returncode != 0 or "error" in diag:
                failures.append(f"{m.name}: mock compile failed\n{diag}")
            elif not quiet:
                print(f"  metal-lint OK {m.name}" + (f" ({len(diag.splitlines())} diag lines)" if diag else ""))
    if failures:
        print("\n".join(failures))
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())

"""
Copyright (C) 2026 Wenyi Tang.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
"""

TRT_BUILDER_RESOURCES = [
    "nvinfer_builder_resource",
    "nvinfer_builder_resource_ptx",
    "nvinfer_builder_resource_sm75",
    "nvinfer_builder_resource_sm80",
    "nvinfer_builder_resource_sm86",
    "nvinfer_builder_resource_sm89",
    "nvinfer_builder_resource_sm90",
    "nvinfer_builder_resource_sm120",
]

TRT_LIBS = [
    "nvinfer",
    "nvinfer_dispatch",
    "nvinfer_lean",
    "nvinfer_plugin",
    "nvinfer_vc_plugin",
    "nvonnxparser",
]

def _print_or_fail(ctx, _msg):
    if ctx.attr.required:
        fail(_msg)
    ctx.file("BUILD", """# tensorrt not found
cc_library(
    name = "tensorrt",
    visibility = ["//visibility:public"],
)
""")
    print("[WARNING] " + _msg)  # buildifier: disable=print

def _read_trt_version(ctx, version_file):
    contents = ctx.read(version_file).splitlines()
    macros = {}
    for line in contents:
        line = line.strip()
        if line.startswith("#define") and len(line.split(" ")) > 2:
            _, key, value = line.strip().split(" ", 2)
            macros[key] = value

    # Resolve macro value that may reference another macro (e.g. TRT 11's
    # NV_TENSORRT_MAJOR = TRT_MAJOR_ENTERPRISE). Works for both TRT 10 and 11.
    def _resolve(macro_name):
        val = macros.get(macro_name)
        if val != None:
            val = val.split(" ")[0]  # strip trailing comments e.g. "//!< ..."
        if val in macros:
            val = macros[val].split(" ")[0]
        return int(val) if val and val.lstrip("-").isdigit() else None

    return (
        _resolve("NV_TENSORRT_MAJOR") or 0,
        _resolve("NV_TENSORRT_MINOR") or 0,
        _resolve("NV_TENSORRT_PATCH") or 0,
    )

def _find_file(ctx, search_paths, filename):
    for p in search_paths:
        f = p.get_child(filename)
        if f.exists:
            return f
    return None

def _find_builder_resources(ctx, search_paths, versions):
    resources_found = []
    major, minor, patch = versions
    for res in TRT_BUILDER_RESOURCES:
        if "windows" in ctx.os.name.lower():
            res_file = _find_file(ctx, search_paths, "{}_{}.dll".format(res, major))
        elif "linux" in ctx.os.name.lower():
            res_file = _find_file(ctx, search_paths, "lib{}.so.{}.{}.{}".format(res, major, minor, patch))
        else:
            fail("MacOS is not supported!")
        if res_file:
            resources_found.append(res)
    return resources_found

def _mapping_headers(ctx, headers_path):
    for header_file in headers_path.readdir():
        name = header_file.basename
        if name.startswith("Nv") and name.endswith(".h"):
            ctx.symlink(header_file, "include/" + name)

def _mapping_libs(ctx, lib_path, search_paths, resources, versions):
    missing_libs = []
    major, minor, patch = versions
    for lib in resources:
        if "windows" in ctx.os.name.lower():
            # TRT 10 puts DLLs in lib/; TRT 11 puts them in bin/. Search both.
            dll_file = _find_file(ctx, search_paths, "{}_{}.dll".format(lib, major))
            lib_file = lib_path.get_child("{}_{}.lib".format(lib, major))
            if dll_file:
                ctx.symlink(dll_file, dll_file.basename)
            else:
                missing_libs.append(lib)
            if lib_file.exists:
                ctx.symlink(lib_file, lib_file.basename)
        elif "linux" in ctx.os.name.lower():
            lib_file = lib_path.get_child("lib{}.so.{}".format(lib, major))
            specific_lib_file = lib_path.get_child("lib{}.so.{}.{}.{}".format(lib, major, minor, patch))
            source_lib = lib_file if lib_file.exists else specific_lib_file
            if source_lib.exists:
                # rules_rust derives -l<lib> from the artifact basename and only
                # looks for lib<lib>.so; keep the SONAME names for rpath.
                ctx.symlink(source_lib, "lib{}.so".format(lib))
                ctx.symlink(source_lib, "lib{}.so.{}".format(lib, major))
                if specific_lib_file.exists:
                    ctx.symlink(source_lib, specific_lib_file.basename)
            else:
                missing_libs.append(lib)
        else:
            fail("MacOS is not supported!")
    if missing_libs:
        fail("Missing following libraries: {}".format(",".join(missing_libs)))

def _canonicalize_os_arch(ctx):
    _arch_to_arch = {
        "amd64": ["amd64", "x86_64"],
        "x86_64": ["amd64", "x86_64"],
        "aarch64": ["aarch64", "arm64"],
        "arm64": ["aarch64", "arm64"],
    }
    if ctx.os.arch not in _arch_to_arch:
        _print_or_fail(ctx, "unknown os architecture: %s" % ctx.os.arch)
        return ctx.os.arch
    if "linux" in ctx.os.name.lower():
        for arch in _arch_to_arch[ctx.os.arch]:
            headers_path = ctx.path("/usr/include/{}-linux-gnu".format(arch))
            if headers_path.exists:
                return arch
        _print_or_fail(ctx, "can't determine linux os arch for %s" % ctx.os.arch)

    # fallback
    return ctx.os.arch

def _impl(ctx):
    # Prefer the tensorrt_root attribute; fall back to the TENSORRT_ROOT environment variable
    tensorrt_root = ctx.attr.tensorrt_root or ctx.os.environ.get("TENSORRT_ROOT", "")
    if not tensorrt_root or not ctx.path(tensorrt_root).exists:
        if "linux" in ctx.os.name.lower():
            arch = _canonicalize_os_arch(ctx)
            headers_path = ctx.path("/usr/include/{}-linux-gnu".format(arch))
            lib_path = ctx.path("/usr/lib/{}-linux-gnu".format(arch))
            bin_path = lib_path
            if not headers_path.get_child("NvInferVersion.h").exists:
                for candidate in ("/opt/tensorrt", "/opt/nvidia/tensorrt"):
                    candidate_path = ctx.path(candidate)
                    if candidate_path.exists:
                        headers_path = candidate_path.get_child("include")
                        lib_path = candidate_path.get_child("lib")
                        bin_path = candidate_path.get_child("bin")
                        break
        else:
            _print_or_fail(ctx, "Either the 'tensorrt_root' attribute must be set, or the TENSORRT_ROOT environment variable must be defined.")
            return
    else:
        # Convert to an absolute path
        tensorrt_root = ctx.path(tensorrt_root)

        # Check that required directories exist
        headers_path = tensorrt_root.get_child("include")
        lib_path = tensorrt_root.get_child("lib")
        bin_path = tensorrt_root.get_child("bin")

    if not headers_path.exists:
        _print_or_fail(ctx, "TensorRT headers not found at %s" % headers_path)
        return
    if not lib_path.exists:
        _print_or_fail(ctx, "TensorRT libraries not found at %s" % lib_path)
        return

    # Read version
    nvinfer_version = headers_path.get_child("NvInferVersion.h")
    versions = _read_trt_version(ctx, nvinfer_version)
    trt_major, trt_minor, trt_patch = versions

    # TRT 10 puts DLLs in lib/; TRT 11 puts DLLs in bin/. Search both.
    search_paths = [bin_path, lib_path]
    builder_resources = _find_builder_resources(ctx, search_paths, versions)

    # link headers and libraries
    _mapping_headers(ctx, headers_path)
    _mapping_libs(ctx, lib_path, search_paths, builder_resources + TRT_LIBS, versions)

    # Generate the BUILD file content
    ctx.template(
        "BUILD.bazel",
        ctx.attr._build_file,
        substitutions = {
            "%{TENSORRT_MAJOR_VERSION}": str(trt_major),
            "%{TENSORRT_MINOR_VERSION}": str(trt_minor),
            "%{TENSORRT_PATCH_VERSION}": str(trt_patch),
            "%{TENSORRT_BUILDER_RESOURCES}": ",\n".join(['"' + r + '"' for r in builder_resources]),
        },
    )
    ctx.file("WORKSPACE", "")

config_tensorrt = repository_rule(
    implementation = _impl,
    attrs = {
        "tensorrt_root": attr.string(
            doc = "Path to the TensorRT installation root directory. If not provided, falls back to the TENSORRT_ROOT environment variable.",
        ),
        "required": attr.bool(default = True, doc = "fail(warning) if (not) required"),
        "_build_file": attr.label(default = "//private/template:trt.tpl", allow_single_file = True),
    },
    environ = ["TENSORRT_ROOT"],
    configure = True,
    local = True,
)

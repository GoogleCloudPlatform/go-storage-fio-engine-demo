# Copyright 2026 Google LLC
#
# Use of this source code is governed by an MIT-style
# license that can be found in the LICENSE file or at
# https://opensource.org/licenses/MIT.

"""Repository rule that fetches and installs storage-testbench hermetically."""

_PIP_WRAPPER = """\
import os, subprocess, sys
env = {k: v for k, v in os.environ.items() if not k.upper().startswith(("PIP_", "PYTHON"))}
env["PIP_CONFIG_FILE"] = os.devnull
sys.exit(subprocess.call([sys.executable, "-I", "-m", "pip"] + sys.argv[1:], env=env))
"""

_SERVER_PY = """\
import sys
from gunicorn.app.wsgiapp import run
sys.exit(run())
"""

_BUILD_CONTENT = """\
load("@rules_python//python:defs.bzl", "py_binary")

py_binary(
    name = "server",
    srcs = ["_storage_testbench_server.py"] + glob(["site-packages/**/*.py"]),
    data = glob(["site-packages/**"], exclude = ["site-packages/**/*.py", "**/* *"]),
    imports = ["site-packages"],
    legacy_create_init = False,
    main = "_storage_testbench_server.py",
    visibility = ["//visibility:public"],
)
"""

def _storage_testbench_repo_impl(rctx):
    rctx.download_and_extract(
        url = rctx.attr.urls,
        sha256 = rctx.attr.sha256,
        stripPrefix = rctx.attr.strip_prefix,
        output = "src",
    )

    res = rctx.execute([
        str(rctx.path(rctx.attr.python)),
        "-I",
        "-c",
        _PIP_WRAPPER,
        "install",
        "--isolated",
        "--disable-pip-version-check",
        "--quiet",
        "--prefer-binary",
        "--no-compile",
        "--no-cache-dir",
        "--index-url",
        "https://pypi.org/simple",
        "--target",
        str(rctx.path("site-packages")),
        str(rctx.path("src")),
    ])
    if res.return_code != 0:
        fail("Failed to install storage-testbench (exit code {}):\nstdout:\n{}\nstderr:\n{}".format(
            res.return_code,
            res.stdout,
            res.stderr,
        ))

    rctx.delete("src")
    rctx.delete("site-packages/bin")

    rctx.file("_storage_testbench_server.py", content = _SERVER_PY, executable = False)
    rctx.file("BUILD.bazel", content = _BUILD_CONTENT, executable = False)

storage_testbench_repo = repository_rule(
    implementation = _storage_testbench_repo_impl,
    attrs = {
        "python": attr.label(allow_single_file = True, mandatory = True),
        "sha256": attr.string(mandatory = True),
        "strip_prefix": attr.string(default = ""),
        "urls": attr.string_list(mandatory = True),
    },
)

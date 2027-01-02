#!/usr/bin/env python3
# audit-and-repair-wheel.py - Audit and repair a wheel.
#
# This file is a rewrite of the origin auditwheel. It doesn't
# work out-of-box for termux.
#
# Origin file: https://github.com/pypa/auditwheel/blob/99e5367c1a3fa22afd2e7c64f09fb912cca6e27a/src/auditwheel/main_repair.py
#
from __future__ import annotations

from typing import Iterable
import argparse
import logging
import os
from os.path import abspath, basename, exists, isfile
import re
from subprocess import check_call

import auditwheel.repair
import auditwheel.lddtree
import auditwheel.wheel_abi
from auditwheel.patcher import Patchelf
from auditwheel.repair import repair_wheel

TERMUX_PREFIX = os.environ.get("TERMUX_PREFIX", "/data/data/com.termux/files/usr")
TERMUX_LIB_DIR = os.path.join(TERMUX_PREFIX, "lib")

TERMUX_EXCLUDE_LIBRARIES = [
    # System provided libraries
    "libc.so", "libdl.so", "libm.so", "liblog.so",
    # C++ runtime library
    "libc++_shared.so",
    # Termux essentials
    "libandroid-support.so", "libtermux-exec.so", "libiconv.so",
    "libexpat.so.1", "libz.so.1", "liblzma.so.5", "libbz2.so.1.0",
    "libcurl.so", "libnghttp2.so", "libnghttp3.so", "libssh2.so",
    # libpython* libraries
    "libpython3.so",
    "libpython3.7m.so.1.0", "libpython3.8.so.1.0", "libpython3.9.so.1.0",
    "libpython3.10.so.1.0", "libpython3.11.so.1.0", "libpython3.12.so.1.0",
    "libpython3.13.so.1.0", "libpython3.14.so.1.0",
    # TODO: Python package dependencies
    # TODO: X related libraries
    "libX11.so", "libX11.so.6", "libXext.so", "libXrender.so", "libICE.so",
    "libSM.so", "libGL.so", "libxcb.so",
]

_LIBPYTHON_RE = re.compile(r"^libpython3(\.\d+m?)?\.so(\.\d+)*$")
_ACTIVE_EXCLUDES: set[str] = set()


def get_exclude_libraries(extra: list[str]) -> list[str]:
    excludes = list(TERMUX_EXCLUDE_LIBRARIES)
    pyver = os.environ.get("TERMUX_PYTHON_VERSION", "").strip()
    if pyver:
        for candidate in (f"libpython{pyver}.so.1.0", f"libpython{pyver}m.so.1.0"):
            if candidate not in excludes:
                excludes.append(candidate)
    if os.path.isdir(TERMUX_LIB_DIR):
        for entry in os.listdir(TERMUX_LIB_DIR):
            if _LIBPYTHON_RE.match(entry) and entry not in excludes:
                excludes.append(entry)
    for item in extra:
        if item not in excludes:
            excludes.append(item)
    return excludes


# Hook strip_symbols
def strip_symbols(libraries: Iterable[str]) -> None:
    # Make sure that we will not strip for Android.
    raise RuntimeError("strip_symbols must not be called when repairing Android wheels")


# Hook load_ld_paths
def load_ld_paths(root: str = "/", prefix: str = "") -> dict[str, list[str]]:
    return {"conf": [TERMUX_LIB_DIR], "env": [], "interp": []}


# Hook lddtree so excluded system/Termux libraries do not drag in their own
# transitive dependencies (e.g. libcurl.so pulling in libssl/libcrypto).
_orig_lddtree = auditwheel.lddtree.lddtree


def _pruned_lddtree(
    path: str,
    root: str = "/",
    prefix: str = "",
    ldpaths: dict[str, list[str]] | None = None,
    display: str | None = None,
    _first: bool = True,
    _all_libs: dict | None = None,
) -> dict:
    if _all_libs is None:
        _all_libs = {}
    if not _first and basename(display or path) in _ACTIVE_EXCLUDES:
        return {
            "interp": None,
            "path": path if display is None else display,
            "realpath": path,
            "needed": [],
            "rpath": [],
            "runpath": [],
            "libs": _all_libs,
        }
    return _orig_lddtree(
        path,
        root=root,
        prefix=prefix,
        ldpaths=ldpaths,
        display=display,
        _first=_first,
        _all_libs=_all_libs,
    )


auditwheel.repair.strip_symbols = strip_symbols
auditwheel.lddtree.load_ld_paths = load_ld_paths
auditwheel.lddtree.lddtree = _pruned_lddtree
auditwheel.wheel_abi.lddtree = _pruned_lddtree


class TermuxPatchelf(Patchelf):
    def set_rpath(self, file_name: str, rpath: str) -> None:
        rpathes: list[str] = []
        for rpath_ in rpath.split(":"):
            if not rpath_:
                continue
            # https://github.com/pypa/auditwheel/issues/344
            # https://github.com/pypa/auditwheel/pull/454
            if not rpath_.startswith("/") and not rpath_.startswith("$ORIGIN"):
                rpath_ = os.path.join("$ORIGIN", os.path.relpath(rpath_, os.path.dirname(file_name)))
            if rpath_ not in rpathes:
                rpathes.append(rpath_)
        # No matter what, add TERMUX_LIB_DIR
        if TERMUX_LIB_DIR not in rpathes:
            rpathes.append(TERMUX_LIB_DIR)
        rpath = ":".join(rpathes)
        check_call(["patchelf", "--remove-rpath", file_name])
        check_call(["patchelf", "--set-rpath", rpath, file_name])


logger = logging.getLogger(__name__)


def configure_parser(p):
    p.add_argument(
        "-L",
        "--lib-sdir",
        dest="LIB_SDIR",
        help=(
            "Subdirectory in packages to store copied libraries." ' (default: ".libs")'
        ),
        default=".libs",
    )
    p.add_argument(
        "-w",
        "--wheel-dir",
        dest="WHEEL_DIR",
        type=abspath,
        help=("Directory to store delocated wheels (default:" ' "wheelhouse/")'),
        default="wheelhouse/",
    )
    p.add_argument(
        "--no-update-tags",
        dest="UPDATE_TAGS",
        action="store_false",
        help=(
            "Do not update the wheel filename tags and WHEEL info"
            " to match the repaired platform tag."
        ),
        default=True,
    )
    p.add_argument(
        "--exclude",
        dest="EXCLUDE",
        help="Exclude SONAME from grafting into the resulting wheel "
        "(can be specified multiple times)",
        action="append",
        default=[],
    )
    p.add_argument("WHEEL_FILE", help="Path to wheel file.", nargs="+")
    p.set_defaults(func=execute)


def execute(args, p):
    excludes = get_exclude_libraries(args.EXCLUDE)
    _ACTIVE_EXCLUDES.clear()
    _ACTIVE_EXCLUDES.update(excludes)
    if hasattr(auditwheel.wheel_abi.get_wheel_elfdata, "cache_clear"):
        auditwheel.wheel_abi.get_wheel_elfdata.cache_clear()

    for wheel_file in args.WHEEL_FILE:
        if not isfile(wheel_file):
            p.error("cannot access %s. No such file" % wheel_file)

        logger.info("Repairing %s", basename(wheel_file))

        if not exists(args.WHEEL_DIR):
            os.makedirs(args.WHEEL_DIR)

        patcher = TermuxPatchelf()
        out_wheel = repair_wheel(
            wheel_path=wheel_file,
            abis=["linux_x86_64"],
            lib_sdir=args.LIB_SDIR,
            out_dir=args.WHEEL_DIR,
            update_tags=args.UPDATE_TAGS,
            patcher=patcher,
            exclude=excludes,
            strip=False,
        )

        if out_wheel is not None:
            logger.info("\nFixed-up wheel written to %s", out_wheel)


def main():
    p = argparse.ArgumentParser(description="Cross-distro Python wheels.")
    p.add_argument(
        "-v",
        "--verbose",
        action="count",
        dest="verbose",
        default=0,
        help="Give more output. Option is additive",
    )
    configure_parser(p)
    args = p.parse_args()
    logging.disable(logging.NOTSET)
    if args.verbose >= 1:
        logging.basicConfig(level=logging.DEBUG)
    else:
        logging.basicConfig(level=logging.INFO)
    args.func(args, p)


if __name__ == '__main__':
    main()

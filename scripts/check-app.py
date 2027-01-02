#!/usr/bin/env python3
"""Check a built Archify.app against the project: every binary in it, the
version of its helper, and the key that updates are signed with."""
import argparse
import plistlib
import struct
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
sys.dont_write_bytecode = True

import archify  # noqa: E402

ARCHITECTURES = {"arm64", "x86_64"}
HELPER = "Contents/Library/LaunchServices/com.oct4pie.archifyhelper"
LC_SEGMENT_64 = 0x19
LC_VERSION_MIN_MACOSX = 0x24
LC_BUILD_VERSION = 0x32
PLATFORM_MACOS = 1


def load_commands(data):
    """The ``(command, contents)`` pairs of one slice. Both kinds of Mac the
    app is for use this 64-bit header and byte order."""
    if data[:4] != b"\xcf\xfa\xed\xfe":
        raise ValueError("not a 64-bit Mach-O file")
    (count,) = struct.unpack_from("<I", data, 16)
    position = 32
    for _ in range(count):
        command, size = struct.unpack_from("<II", data, position)
        if size < 8:
            raise ValueError("damaged load commands")
        yield command, data[position:position + size]
        position += size


def minimum_macos(data):
    """The oldest macOS one slice opens on, as ``(major, minor)``."""
    for command, contents in load_commands(data):
        if command == LC_BUILD_VERSION:
            platform, version = struct.unpack_from("<II", contents, 8)
            if platform != PLATFORM_MACOS:
                raise ValueError(f"built for platform {platform}, not macOS")
        elif command == LC_VERSION_MIN_MACOSX:
            (version,) = struct.unpack_from("<I", contents, 8)
        else:
            continue
        return version >> 16, version >> 8 & 0xFF
    raise ValueError("no minimum macOS")


def embedded_info(data):
    """The Info.plist inside one slice of a program that has no bundle."""
    for command, contents in load_commands(data):
        if command != LC_SEGMENT_64:
            continue
        (count,) = struct.unpack_from("<I", contents, 64)
        for index in range(count):
            section = 72 + index * 80
            if contents[section:section + 16].rstrip(b"\0") == b"__info_plist":
                size, offset = struct.unpack_from("<QI", contents, section + 40)
                return plistlib.loads(data[offset:offset + size].rstrip(b"\0"))
    raise ValueError("no embedded Info.plist")


def problems(app, version, build):
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    project = plistlib.loads((ROOT / "archify/Info.plist").read_bytes())
    if info.get("SUPublicEDKey") != project["SUPublicEDKey"]:
        yield "the app checks updates with another key than the project's"
    if info.get("LSMinimumSystemVersion") != "12.0":
        yield "the app's LSMinimumSystemVersion must be 12.0"
    oldest = (12, 0)

    helper = app / HELPER
    binaries = [Path(path) for path in archify.mach_files(app)]
    if app / "Contents/MacOS/archify" not in binaries:
        yield "the main executable is missing"
    if helper not in binaries:
        yield "the helper is missing"
    for path in binaries:
        name = path.relative_to(app)
        contents = path.read_bytes()
        if b"/Build/Intermediates.noindex/" in contents or b"/Objects-normal/" in contents:
            yield f"{name} contains a local build path"
        slices = archify.get_mach_slice_ranges(path) or []
        missing = ARCHITECTURES - {architecture for architecture, _, _ in slices}
        if missing:
            yield f"{name} has no code for {', '.join(sorted(missing))}"
        for architecture, offset, size in slices:
            data = contents[offset:offset + size]
            try:
                needed = minimum_macos(data)
                if needed > oldest:
                    yield (
                        f"{name} ({architecture}) needs macOS "
                        f"{needed[0]}.{needed[1]}, but the app says "
                        f"{oldest[0]}.{oldest[1]}"
                    )
                if path == helper:
                    found = embedded_info(data)
                    for key, expected in (
                        ("CFBundleShortVersionString", version),
                        ("CFBundleVersion", build),
                    ):
                        if found.get(key) != expected:
                            yield (
                                f"the helper ({architecture}) has {key} "
                                f"{found.get(key)!r}, expected {expected!r}"
                            )
            except (ValueError, struct.error) as error:
                yield f"{name} ({architecture}): {error}"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--version", required=True)
    parser.add_argument("--build", required=True)
    args = parser.parse_args()
    try:
        found = list(problems(args.app, args.version, args.build))
    except OSError as error:
        raise SystemExit(f"FAIL: {error}") from None
    for problem in found:
        print(f"FAIL: {problem}", file=sys.stderr)
    if found:
        raise SystemExit(1)
    print("PASS: every binary, the helper's version, and the update key")


if __name__ == "__main__":
    main()

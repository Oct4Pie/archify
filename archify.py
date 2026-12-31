import argparse
import contextlib
import ctypes
import errno
import hashlib
import os
import plistlib
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

CODESIGN = "/usr/bin/codesign"
DITTO = "/usr/bin/ditto"
OPEN = "/usr/bin/open"
PS = "/bin/ps"
LDID = ""

MACH_O_MAGICS = {
    b"\xfe\xed\xfa\xce",  # MH_MAGIC
    b"\xce\xfa\xed\xfe",  # MH_CIGAM
    b"\xfe\xed\xfa\xcf",  # MH_MAGIC_64
    b"\xcf\xfa\xed\xfe",  # MH_CIGAM_64
    b"\xca\xfe\xba\xbe",  # FAT_MAGIC
    b"\xbe\xba\xfe\xca",  # FAT_CIGAM
    b"\xca\xfe\xba\xbf",  # FAT_MAGIC_64
    b"\xbf\xba\xfe\xca",  # FAT_CIGAM_64
}

# Byte order of each single-architecture header.
THIN_MACH_O_ORDERS = {
    b"\xfe\xed\xfa\xce": ">",
    b"\xfe\xed\xfa\xcf": ">",
    b"\xce\xfa\xed\xfe": "<",
    b"\xcf\xfa\xed\xfe": "<",
}

MH_EXECUTE = 2
# Programs, libraries and plug-ins: what macOS can run or load. Object files
# and debug symbols are Mach-O files too, but nothing loads them.
LOADABLE_TYPES = {MH_EXECUTE, 6, 8}  # MH_DYLIB, MH_BUNDLE


class Log:
    log_file = None

    @staticmethod
    def append(message):
        try:
            print(message)
        finally:
            # Closing Terminal can leave the log as the only way to find a copy.
            if Log.log_file:
                try:
                    Log.log_file.write(message + "\n")
                    Log.log_file.flush()
                except OSError as error:
                    Log.close_file()
                    print(f"Stopped writing the log: {error}", file=sys.stderr)

    @staticmethod
    def open_file(path):
        # The log lists local paths, so only this user may read it. It must
        # be a new file: nothing is overwritten or written through a link.
        fd = os.open(
            path,
            os.O_WRONLY
            | os.O_CREAT
            | os.O_EXCL
            | os.O_NOFOLLOW
            | os.O_CLOEXEC,
            0o600,
        )
        Log.log_file = os.fdopen(
            fd, "w", encoding="utf-8", errors="surrogateescape"
        )

    @staticmethod
    def close_file():
        if Log.log_file:
            try:
                Log.log_file.close()
            except OSError as error:
                print(f"Could not finish the log: {error}", file=sys.stderr)
            finally:
                Log.log_file = None


def run_process(arguments, **kwargs):
    return subprocess.run(arguments, check=False, **kwargs)


def is_mach(path):
    info = os.lstat(path)
    if not stat.S_ISREG(info.st_mode):
        return False
    with open(path, "rb") as file_handle:
        return file_handle.read(4) in MACH_O_MAGICS


def machine_architecture():
    if os.uname().sysname == "Darwin":
        try:
            libc = ctypes.CDLL(None)
            sysctlbyname = libc.sysctlbyname
            sysctlbyname.argtypes = [
                ctypes.c_char_p,
                ctypes.c_void_p,
                ctypes.POINTER(ctypes.c_size_t),
                ctypes.c_void_p,
                ctypes.c_size_t,
            ]
            sysctlbyname.restype = ctypes.c_int
            arm64_supported = ctypes.c_int(0)
            size = ctypes.c_size_t(
                ctypes.sizeof(arm64_supported)
            )
            if (
                sysctlbyname(
                    b"hw.optional.arm64",
                    ctypes.byref(arm64_supported),
                    ctypes.byref(size),
                    None,
                    0,
                )
                == 0
                and arm64_supported.value == 1
            ):
                return "arm64"
        except (AttributeError, OSError):
            pass

    return os.uname().machine


def _architecture_name(cpu_type, cpu_subtype):
    subtype = cpu_subtype & 0x00FFFFFF

    if cpu_type == 7:
        return "i386"
    if cpu_type == 0x01000007:
        if subtype == 3:
            return "x86_64"
        if subtype == 8:
            return "x86_64h"
        return f"x86_64_subtype_{subtype}"
    if cpu_type == 12:
        return "arm"
    if cpu_type == 0x0100000C:
        if subtype in {0, 1}:
            return "arm64"
        if subtype == 2:
            return "arm64e"
        if subtype == 12:
            return "arm64e.x1"
        return f"arm64_subtype_{subtype}"
    if cpu_type == 0x0200000C:
        return "arm64_32"
    if cpu_type == 18:
        return "ppc"
    if cpu_type == 0x01000012:
        return "ppc64"
    return f"cpu_{cpu_type}_subtype_{subtype}"


def get_mach_slices(path):
    """The ``(architecture, size)`` of each slice, or None if the file
    isn't a Mach-O file."""
    ranges = get_mach_slice_ranges(path)
    if ranges is None:
        return None
    return [(architecture, size) for architecture, _, size in ranges]


def get_mach_slice_ranges(path):
    """The ``(architecture, offset, size)`` of each slice, or None."""
    try:
        info = os.lstat(path)
    except OSError:
        return None

    if not stat.S_ISREG(info.st_mode):
        return None

    try:
        with open(path, "rb") as file_handle:
            prefix = file_handle.read(12)
            if len(prefix) < 4:
                return None

            magic = prefix[:4]
            fat_formats = {
                b"\xca\xfe\xba\xbe": (">", False),
                b"\xbe\xba\xfe\xca": ("<", False),
                b"\xca\xfe\xba\xbf": (">", True),
                b"\xbf\xba\xfe\xca": ("<", True),
            }

            if magic in THIN_MACH_O_ORDERS:
                if len(prefix) < 12:
                    return None
                order = THIN_MACH_O_ORDERS[magic]
                cpu_type, cpu_subtype = struct.unpack(
                    f"{order}II",
                    prefix[4:12],
                )
                return [
                    (
                        _architecture_name(
                            cpu_type,
                            cpu_subtype,
                        ),
                        0,
                        info.st_size,
                    )
                ]

            fat = fat_formats.get(magic)
            if fat is None or len(prefix) < 8:
                return None

            order, is_64_bit = fat
            (count,) = struct.unpack(
                f"{order}I",
                prefix[4:8],
            )
            if count <= 0 or count > 64:
                return None

            entry_size = 32 if is_64_bit else 20
            file_handle.seek(8)
            entries = file_handle.read(count * entry_size)
            if len(entries) != count * entry_size:
                return None

            slices = []
            for index in range(count):
                entry = entries[
                    index * entry_size:
                    (index + 1) * entry_size
                ]
                cpu_type, cpu_subtype = struct.unpack(
                    f"{order}II",
                    entry[:8],
                )
                if is_64_bit:
                    offset, size = struct.unpack(
                        f"{order}QQ",
                        entry[8:24],
                    )
                else:
                    offset, size = struct.unpack(
                        f"{order}II",
                        entry[8:16],
                    )
                slices.append(
                    (
                        _architecture_name(
                            cpu_type,
                            cpu_subtype,
                        ),
                        offset,
                        size,
                    )
                )
            return slices or None
    except (OSError, struct.error):
        return None


def get_architectures(path):
    slices = get_mach_slices(path)
    if not slices:
        return None
    return [architecture for architecture, _ in slices]


def preferred_architecture(architectures, target_arch):
    """The slice to keep of a universal file, or None to leave it whole.
    Never one of another CPU family than ``target_arch``."""
    if not architectures or len(architectures) <= 1:
        return None

    if target_arch in architectures:
        return target_arch

    if target_arch == "arm64" and "arm64e" in architectures:
        return "arm64e"

    if target_arch == "arm64" and "arm64e.x1" in architectures:
        return "arm64e.x1"

    if target_arch == "arm64e" and "arm64" in architectures:
        return "arm64"

    if target_arch == "arm64e" and "arm64e.x1" in architectures:
        return "arm64e.x1"

    if target_arch == "x86_64" and "x86_64h" in architectures:
        return "x86_64h"

    return None


def is_universal(path, target_arch):
    return preferred_architecture(get_architectures(path), target_arch)


APPLE_SILICON = {"arm64", "arm64e", "arm64e.x1"}
INTEL = {"x86_64", "x86_64h"}
MIXED_APP = (
    "Parts of this app need different kinds of code, "
    "so removing any could break it."
)


def mach_file_types(path):
    """The Mach-O file type of each slice that holds one."""
    types = set()
    with open(path, "rb") as file_handle:
        for _, offset, _ in get_mach_slice_ranges(path) or []:
            file_handle.seek(offset)
            header = file_handle.read(16)
            order = THIN_MACH_O_ORDERS.get(header[:4])
            if order and len(header) == 16:
                types.add(struct.unpack(f"{order}I", header[12:])[0])
    return types


def is_program(path):
    """Whether the file is a program macOS can start (MH_EXECUTE), not a
    library or plug-in that a program loads."""
    return MH_EXECUTE in mach_file_types(path)


def mach_files(app):
    """Every Mach-O file in the app, nested apps and helpers included."""
    def unreadable(error):
        # A library in a folder we skipped could need the other architecture.
        raise error

    found = []
    for root, directories, files in os.walk(
        str(app), followlinks=False, onerror=unreadable
    ):
        directories[:] = [
            directory
            for directory in directories
            if not os.path.islink(os.path.join(root, directory))
        ]
        for filename in files:
            file_path = os.path.join(root, filename)
            if is_mach(file_path):
                found.append(file_path)
    return sorted(found)


def architecture_to_keep(app, target_arch):
    """The architecture to thin the whole app to, or None if no code may be
    removed from it.

    A process can only load libraries that hold the architecture it runs as,
    and nothing in the files shows every library a program loads. So one CPU
    family is kept everywhere, and only if every program, library and plug-in
    in the app has it: one without it needs the other family in the rest.
    An app only for the other kind of Mac keeps that kind's code. The two
    Apple silicon instruction sets can't be mixed in a program either, so
    everything it may load needs the very one the programs keep.
    """
    if target_arch in APPLE_SILICON:
        wanted, other, other_arch = APPLE_SILICON, INTEL, "x86_64"
    else:
        wanted, other, other_arch = INTEL, APPLE_SILICON, "arm64"

    programs = []
    images = []
    for path in mach_files(app):
        architectures = set(get_architectures(path) or [])
        types = mach_file_types(path)
        # macOS can't run code of any other family, such as i386.
        if architectures & (wanted | other) and types & LOADABLE_TYPES:
            images.append(architectures)
            if MH_EXECUTE in types:
                programs.append(architectures)

    # The programs decide, or the libraries of an app without any.
    deciding = programs or images
    family = wanted
    if deciding and not any(found & wanted for found in deciding):
        family, target_arch = other, other_arch
    if any(not found & family for found in images):
        return None
    # The second entry stands in for a file with a single slice.
    kept = {
        preferred_architecture([*found, None], target_arch)
        for found in deciding
    } or {target_arch}
    if len(kept) > 1:
        return None
    choice = kept.pop()
    for found in images:
        # Intel code for newer processors also loads the general kind.
        if choice not in found and not (
            choice == "x86_64h" and "x86_64" in found
        ):
            return None
    return choice


def has_valid_code_signature(path, deep=False, strict=True):
    arguments = [
        CODESIGN,
        "--verify",
        "--all-architectures",
        "--verbose=0",
    ]
    if strict:
        arguments.append("--strict")
    if deep:
        arguments.append("--deep")
    arguments.append(path)
    try:
        result = run_process(
            arguments,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
    except OSError:
        return False
    return result.returncode == 0


COPYFILE_METADATA = 0x7  # ACL, STAT and XATTR
COPYFILE_NOFOLLOW = 0xC0000
XATTR_NOFOLLOW = 0x1


def extended_attributes(path):
    """The file's extended attributes, its resource fork included."""
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    libc.listxattr.argtypes = [
        ctypes.c_char_p, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_int,
    ]
    libc.listxattr.restype = ctypes.c_ssize_t
    libc.getxattr.argtypes = [
        ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p,
        ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int,
    ]
    libc.getxattr.restype = ctypes.c_ssize_t
    name = os.fsencode(path)

    def read(call):
        size = call(None, 0)
        buffer = ctypes.create_string_buffer(max(size, 1))
        if size >= 0:
            size = call(buffer, size)
        if size < 0:
            error = ctypes.get_errno()
            raise OSError(error, os.strerror(error), str(path))
        return buffer.raw[:size]

    names = read(
        lambda buffer, size: libc.listxattr(name, buffer, size, XATTR_NOFOLLOW)
    )
    return {
        attribute: read(
            lambda buffer, size, attribute=attribute: libc.getxattr(
                name, attribute, buffer, size, 0, XATTR_NOFOLLOW
            )
        )
        for attribute in names.split(b"\0")
        # macOS writes this one itself, for whichever program made the file.
        if attribute and attribute != b"com.apple.provenance"
    }


def copy_metadata(source, destination):
    """Copy permissions, times, flags, access lists, extended attributes and
    the resource fork. Raises OSError if an attribute isn't kept."""
    source_stat = os.stat(source, follow_symlinks=False)
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    libc.copyfile.argtypes = [
        ctypes.c_char_p, ctypes.c_char_p, ctypes.c_void_p, ctypes.c_uint32,
    ]
    if libc.copyfile(
        os.fsencode(source),
        os.fsencode(destination),
        None,
        COPYFILE_METADATA | COPYFILE_NOFOLLOW,
    ) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))

    # Preserve ownership when the caller has permission (for example root).
    try:
        os.chown(destination, source_stat.st_uid, source_stat.st_gid)
    except (AttributeError, PermissionError, OSError):
        pass

    if extended_attributes(source) != extended_attributes(destination):
        raise OSError(
            errno.EIO, "extended attributes were not kept", str(destination)
        )


COMPRESSION_CHUNK_SIZE = 64 * 1024
COMPRESSION_PIECE_SIZE = 1024 * 1024
COMPRESSION_LZFSE = 0x801
DECMPFS_LZFSE_RESOURCE_FORK = 12
UF_COMPRESSED = 0x20
XATTR_SHOWCOMPRESSION = 0x20
XATTR_CREATE = 0x2
DECMPFS_XATTR = b"com.apple.decmpfs"
RESOURCE_FORK_XATTR = b"com.apple.ResourceFork"


def _compression_libraries():
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    libc.fsetxattr.argtypes = [
        ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
        ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int,
    ]
    libc.fremovexattr.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
    libc.fgetxattr.argtypes = [
        ctypes.c_int, ctypes.c_char_p, ctypes.c_void_p,
        ctypes.c_size_t, ctypes.c_uint32, ctypes.c_int,
    ]
    libc.fgetxattr.restype = ctypes.c_ssize_t
    libc.fchflags.argtypes = [ctypes.c_int, ctypes.c_uint]
    compression = ctypes.CDLL("/usr/lib/libcompression.dylib")
    compression.compression_encode_scratch_buffer_size.argtypes = [ctypes.c_int]
    compression.compression_encode_scratch_buffer_size.restype = ctypes.c_size_t
    compression.compression_encode_buffer.argtypes = [
        ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p,
        ctypes.c_size_t, ctypes.c_void_p, ctypes.c_int,
    ]
    compression.compression_encode_buffer.restype = ctypes.c_size_t
    return libc, compression


def _write_resource_fork(fd, size, fork, original, compression):
    """Compress the open file into ``fork`` and copy it to ``original``, a
    chunk at a time. Returns False if that fails or saves nothing."""
    chunk_count = (size + COMPRESSION_CHUNK_SIZE - 1) // COMPRESSION_CHUNK_SIZE
    scratch = ctypes.create_string_buffer(
        compression.compression_encode_scratch_buffer_size(COMPRESSION_LZFSE)
    )
    # LZFSE stores incompressible input raw with a small header.
    encoded = ctypes.create_string_buffer(COMPRESSION_CHUNK_SIZE + 1024)
    offsets = [(chunk_count + 1) * 4]
    fork.seek(offsets[0])
    for index in range(chunk_count):
        start = index * COMPRESSION_CHUNK_SIZE
        chunk = os.pread(fd, COMPRESSION_CHUNK_SIZE, start)
        if len(chunk) != min(COMPRESSION_CHUNK_SIZE, size - start):
            return False
        length = compression.compression_encode_buffer(
            encoded, len(encoded), chunk, len(chunk), scratch, COMPRESSION_LZFSE
        )
        if length == 0:
            return False
        fork.write(memoryview(encoded)[:length])
        original.write(chunk)
        offsets.append(offsets[-1] + length)
        if offsets[-1] + 4096 > size:
            return False
    fork.seek(0)
    fork.write(struct.pack(f"<{len(offsets)}I", *offsets))
    fork.flush()
    original.flush()
    return True


def _pieces(file):
    file.seek(0)
    while piece := file.read(COMPRESSION_PIECE_SIZE):
        yield piece


def _reads_back_as(path, original):
    with open(path, "rb") as file:
        for piece in _pieces(original):
            if file.read(len(piece)) != piece:
                return False
        return not file.read(1)


def has_access_list(path):
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    libc.acl_get_link_np.argtypes = [ctypes.c_char_p, ctypes.c_int]
    libc.acl_get_link_np.restype = ctypes.c_void_p
    libc.acl_free.argtypes = [ctypes.c_void_p]
    access_list = libc.acl_get_link_np(os.fsencode(path), ACL_TYPE_EXTENDED)
    if access_list:
        libc.acl_free(access_list)
        return True
    return ctypes.get_errno() != errno.ENOENT


def compress_file(path):
    """Store a file with macOS transparent compression (LZFSE).

    The file reads back byte-for-byte unchanged, so code signatures are
    unaffected. Returns "compressed", "unchanged" (unsupported, nothing to
    gain, or a clean failure) or "damaged" (the original could not be
    restored). Call this only after every other metadata change: copying
    flags from an uncompressed file onto a compressed one empties it. Memory
    use stays the same for any size: the original and its compressed form
    are kept in unnamed temporary files beside it until the result is checked.
    """
    try:
        info = os.lstat(path)
    except OSError:
        return "unchanged"
    # Opening a compressed file for writing decompresses it.
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_flags & UF_COMPRESSED
        # Other links would change too.
        or info.st_nlink != 1
        or info.st_size == 0
        or info.st_size >= 0x7FFFFFFF
        # It could forbid a later step, with the file half converted.
        or has_access_list(path)
    ):
        return "unchanged"

    try:
        libc, compression = _compression_libraries()
    except OSError:
        return "unchanged"

    with contextlib.ExitStack() as cleanup:
        try:
            fd = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
            cleanup.callback(os.close, fd)
            folder = os.path.dirname(os.path.abspath(path))
            original = cleanup.enter_context(tempfile.TemporaryFile(dir=folder))
            fork = cleanup.enter_context(tempfile.TemporaryFile(dir=folder))
        except OSError:
            return "unchanged"

        # Check the file that was actually opened, not the earlier path.
        opened = os.fstat(fd)
        if (
            (opened.st_dev, opened.st_ino) != (info.st_dev, info.st_ino)
            or not stat.S_ISREG(opened.st_mode)
            or opened.st_flags & UF_COMPRESSED
            or opened.st_nlink != 1
            or opened.st_size != info.st_size
        ):
            return "unchanged"
        info = opened
        # Compression stores its data in these attributes, so an existing
        # resource fork would be overwritten. Anything but a clear "no such
        # attribute" counts as present.
        for name in (RESOURCE_FORK_XATTR, DECMPFS_XATTR):
            if libc.fgetxattr(fd, name, None, 0, 0, XATTR_SHOWCOMPRESSION) >= 0:
                return "unchanged"
            if ctypes.get_errno() != errno.ENOATTR:
                return "unchanged"
        try:
            if not _write_resource_fork(
                fd, info.st_size, fork, original, compression
            ):
                return "unchanged"
        except OSError:
            return "unchanged"

        header = b"fpmc" + struct.pack("<IQ", DECMPFS_LZFSE_RESOURCE_FORK, info.st_size)

        def remove_attributes():
            libc.fremovexattr(fd, DECMPFS_XATTR, XATTR_SHOWCOMPRESSION)
            libc.fremovexattr(fd, RESOURCE_FORK_XATTR, XATTR_SHOWCOMPRESSION)

        def restore_times():
            os.utime(fd, ns=(info.st_atime_ns, info.st_mtime_ns))

        def restore():
            if libc.fchflags(fd, info.st_flags & ~UF_COMPRESSED) != 0:
                return "damaged"
            remove_attributes()
            try:
                os.ftruncate(fd, 0)
                os.lseek(fd, 0, os.SEEK_SET)
                original.seek(0)
                with os.fdopen(os.dup(fd), "wb") as output:
                    shutil.copyfileobj(original, output)
                restore_times()
                restored = _reads_back_as(path, original)
            except OSError:
                return "damaged"
            return "unchanged" if restored else "damaged"

        # XATTR_CREATE never replaces an attribute that appeared since the
        # check; on failure only the attributes created here are removed.
        create = XATTR_SHOWCOMPRESSION | XATTR_CREATE
        position = 0
        for piece in _pieces(fork):
            if libc.fsetxattr(
                fd, RESOURCE_FORK_XATTR, piece, len(piece), position,
                XATTR_SHOWCOMPRESSION if position else create,
            ) != 0:
                if position:
                    libc.fremovexattr(
                        fd, RESOURCE_FORK_XATTR, XATTR_SHOWCOMPRESSION
                    )
                return "unchanged"
            position += len(piece)
        if libc.fsetxattr(fd, DECMPFS_XATTR, header, len(header), 0, create) != 0:
            libc.fremovexattr(fd, RESOURCE_FORK_XATTR, XATTR_SHOWCOMPRESSION)
            return "unchanged"
        try:
            os.ftruncate(fd, 0)
        except OSError:
            remove_attributes()
            return "unchanged"
        if libc.fchflags(fd, info.st_flags | UF_COMPRESSED) != 0:
            return restore()
        restore_times()
        try:
            matches = _reads_back_as(path, original)
        except OSError:
            matches = False
        return "compressed" if matches else restore()


def compress_files(paths):
    for path in paths:
        if compress_file(path) == "damaged":
            raise RuntimeError(f"Failed to compress {path}")


def locate_slice(path, architecture):
    """The ``(offset, size)`` of one architecture in a universal binary, or
    None when the slice holds no code to run, such as one of a universal
    static library. Raises ValueError if the file is damaged."""
    ranges = get_mach_slice_ranges(path) or []
    offset, size = next(
        (
            (offset, size)
            for name, offset, size in ranges
            if name == architecture
        ),
        (0, 0),
    )
    with open(path, "rb") as source:
        # Never trust the header: the slice must lie inside the file.
        file_size = os.fstat(source.fileno()).st_size
        if len(ranges) < 2 or offset <= 0 or size < 4 or offset + size > file_size:
            raise ValueError("the universal binary is damaged")
        source.seek(offset)
        if source.read(4) not in THIN_MACH_O_ORDERS:
            return None
    return offset, size


def extract_slice(path, architecture, output_path):
    """Writes one architecture of a universal binary to a new file: the
    slice's own bytes, exactly as ``lipo -thin`` would. The system's lipo
    isn't used because it only forwards to Xcode or the Command Line Tools.

    Returns False, and writes nothing, when the slice isn't a Mach-O file.
    """
    location = locate_slice(path, architecture)
    if location is None:
        return False
    offset, remaining = location
    with open(path, "rb") as source, open(output_path, "xb") as output:
        source.seek(offset)
        while remaining > 0:
            chunk = source.read(min(remaining, 1024 * 1024))
            if not chunk:
                raise ValueError("the universal binary ended early")
            output.write(chunk)
            remaining -= len(chunk)
    return True


def prepare_thinned_binary(
    bin_path,
    architecture,
    transaction_directory,
    compress=True,
):
    path = Path(bin_path)
    prepared_path = Path(transaction_directory) / (
        f"prepared-{uuid.uuid4().hex}"
    )
    try:
        if not extract_slice(str(path), architecture, str(prepared_path)):
            return None
    except (OSError, ValueError) as error:
        prepared_path.unlink(missing_ok=True)
        raise RuntimeError(f"Failed to thin {path}: {error}") from error

    if get_architectures(str(prepared_path)) != [architecture]:
        prepared_path.unlink(missing_ok=True)
        raise RuntimeError(
            f"Architecture validation failed for prepared binary: {path}"
        )

    try:
        copy_metadata(str(path), str(prepared_path))
    except OSError as error:
        prepared_path.unlink(missing_ok=True)
        Log.append(
            f"{path.name} keeps all its code, because its extended "
            f"attributes could not be copied: {error.strerror}"
        )
        return None

    if compress and compress_file(str(prepared_path)) == "damaged":
        prepared_path.unlink(missing_ok=True)
        raise RuntimeError(f"Failed to compress thinned binary: {path}")

    return prepared_path


class SealedResourceIndex:
    """Identifies files a bundle signature seals as plain resources.

    Nested code (frameworks, helpers, plug-ins) is sealed by cdhash and
    survives thinning. Any other file, including Mach-O files under
    Resources such as Electron ``.node`` modules, is sealed by a hash of
    its contents, so thinning it invalidates the bundle's signature.
    """

    def __init__(self, app_path):
        self.root = str(app_path)
        self._sealing_directories = {}
        self._sealed_resources = {}

    def is_sealed_resource(self, path):
        sealing_directory = self._sealing_directory(os.path.dirname(path))
        if sealing_directory is None:
            return False
        relative_path = os.path.relpath(path, sealing_directory)
        return relative_path in self._resources(sealing_directory)

    def _sealing_directory(self, directory):
        if directory in self._sealing_directories:
            return self._sealing_directories[directory]

        if directory != self.root and not directory.startswith(
            self.root + os.sep
        ):
            result = None
        elif os.path.isfile(self._code_resources_path(directory)):
            result = directory
        elif directory == self.root:
            result = None
        else:
            result = self._sealing_directory(os.path.dirname(directory))

        self._sealing_directories[directory] = result
        return result

    def _resources(self, directory):
        if directory in self._sealed_resources:
            return self._sealed_resources[directory]

        resources = set()
        try:
            with open(self._code_resources_path(directory), "rb") as handle:
                plist = plistlib.load(handle)
        except (OSError, plistlib.InvalidFileException, ValueError):
            plist = {}

        files = plist.get("files2") or plist.get("files") or {}
        for relative_path, entry in files.items():
            if isinstance(entry, dict) and (
                "cdhash" in entry or "symlink" in entry
            ):
                continue
            resources.add(relative_path)

        self._sealed_resources[directory] = resources
        return resources

    @staticmethod
    def _code_resources_path(directory):
        return os.path.join(directory, "_CodeSignature", "CodeResources")


# (deep, strict) codesign checks, strongest first. --strict also rejects
# extra metadata, such as the Finder flag Chromium's updater leaves on a
# framework; macOS still opens such an app.
SIGNATURE_CHECKS = ((True, True), (True, False), (False, True), (False, False))


def signature_baseline(app, will_resign):
    """The strongest ``(deep, strict)`` check the app's signature passes,
    which it must still pass after thinning.

    None when the caller re-signs the whole app afterwards, or when the
    signature fails every check already.
    """
    if will_resign:
        return None
    for deep, strict in SIGNATURE_CHECKS:
        if has_valid_code_signature(str(app), deep=deep, strict=strict):
            return deep, strict
    return None


def signature_state(app, strict=False):
    """Whether macOS accepts the app's signature, nested code included:
    "valid", "unsigned", "invalid", or "unchecked" if codesign can't tell."""
    arguments = [CODESIGN, "--verify", "--deep", "--all-architectures"]
    if strict:
        arguments.append("--strict")
    try:
        result = run_process(
            [*arguments, str(app)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            env={**os.environ, "LC_ALL": "C"},
        )
    except OSError:
        return "unchecked"
    if result.returncode == 0:
        return "valid"
    detail = result.stderr.decode(errors="replace")
    if "not signed at all" in detail and "In subcomponent" not in detail:
        return "unsigned"
    # It exits with 1 both for a bad signature and for a file it can't read.
    if result.returncode != 1 or any(
        reason in detail for reason in UNCHECKED_REASONS
    ):
        return "unchecked"
    return "invalid"


UNCHECKED_REASONS = (
    "Permission denied",
    "Operation not permitted",
    "No such file or directory",
    "Input/output error",
    "Too many open files",
    "internal error",
)
SOURCE_SIGNATURE_WARNINGS = {
    "unsigned": "The original app is not signed",
    "invalid": "The original app's signature was already not valid",
    "unchecked": "The original app's signature could not be checked",
}


def file_identity(path):
    try:
        info = os.lstat(path)
    except OSError:
        return None
    return (info.st_dev, info.st_ino)


def plan_thinning(app, target_arch, keep_signature):
    """The universal binaries thinning would change, as sorted
    ``(path, architecture to keep)`` pairs. Binaries sealed as resources
    are left out when the signature is kept, even if it fails a check
    already: changing them would break it for good."""
    sealed_resources = (
        SealedResourceIndex(app) if keep_signature else None
    )
    planned = []
    sealed_files = set()
    for file_path in mach_files(app):
        if sealed_resources and sealed_resources.is_sealed_resource(
            file_path
        ):
            sealed_files.add(file_identity(file_path))
            continue
        architecture = is_universal(file_path, target_arch)
        if not architecture:
            continue
        try:
            holds_code = locate_slice(file_path, architecture) is not None
        except (OSError, ValueError) as error:
            raise RuntimeError(
                f"Failed to thin {file_path}: {error}"
            ) from error
        if holds_code:
            planned.append((file_path, architecture))

    # A hard link to a sealed file is the same file under another name.
    return [
        item for item in planned if file_identity(item[0]) not in sealed_files
    ]


def removable_size(path, architecture):
    """About how many bytes on disk keeping one architecture would free."""
    slices = get_mach_slices(path) or []
    removable = sum(size for name, size in slices if name != architecture)
    info = os.lstat(path)
    if info.st_flags & UF_COMPRESSED and info.st_size:
        # The removed part only takes up its share of the compressed file.
        used = min(info.st_blocks * 512, info.st_size)
        removable = removable * used // info.st_size
    return removable


def dry_run(app_path, target_arch, will_resign):
    """Report what thinning a copy of the app would change, without
    copying or changing anything. Returns the bytes it would remove."""
    app = Path(app_path).expanduser().resolve(strict=True)
    if app.suffix.lower() != ".app" or not app.is_dir():
        raise RuntimeError(f"Input is not an application bundle: {app}")
    removable_total = 0
    Log.append(f"\n{app.name}")
    kept_arch = architecture_to_keep(app, target_arch)
    if kept_arch is None:
        Log.append(f"  {MIXED_APP}")
        Log.append(
            "  Nothing would be removed. The copy's binaries can only be "
            "compressed."
        )
        return 0

    listed = {}
    for file_path, architecture in plan_thinning(
        app, kept_arch, keep_signature=not will_resign
    ):
        name = os.path.relpath(file_path, app)
        first_name = listed.setdefault(file_identity(file_path), name)
        if first_name != name:
            Log.append(f"  {name}: the same file as {first_name}")
            continue
        removable = removable_size(file_path, architecture)
        removable_total += removable
        removed = ", ".join(
            other
            for other in get_architectures(file_path) or []
            if other != architecture
        )
        Log.append(
            f"  {name}: keep {architecture}, "
            f"remove {removed} ({human_readable_size(removable)})"
        )
    if removable_total:
        Log.append(
            f"  Would remove about {human_readable_size(removable_total)} "
            "before compression."
        )
    else:
        Log.append("  Nothing to remove.")
    return removable_total


def thin_app_transactionally(app_path, target_arch, will_resign=False, compress=True):
    """Thin every universal binary in the app.

    Unless the caller re-signs the whole app afterwards (``will_resign``),
    binaries sealed as resources are skipped in signed apps and the result
    is rolled back if the signature no longer passes the checks it passed
    before. Thinned binaries are stored compressed unless ``compress`` is
    false. Nothing is changed if ``architecture_to_keep`` allows no thinning.
    """
    app = Path(app_path).expanduser().resolve(strict=True)
    target_arch = architecture_to_keep(app, target_arch)
    if target_arch is None:
        return []

    baseline = signature_baseline(app, will_resign)
    planned = plan_thinning(app, target_arch, keep_signature=not will_resign)
    transaction_directory = Path(
        tempfile.mkdtemp(
            prefix=".archify-transaction-",
            dir=str(app.parent),
        )
    )
    transaction_directory.chmod(0o700)

    prepared = []
    prepared_files = {}
    try:
        for file_path, architecture in planned:
            # Hard links stay links to one thinned file.
            identity = file_identity(file_path)
            if identity in prepared_files:
                linked_path = transaction_directory / (
                    f"prepared-{uuid.uuid4().hex}"
                )
                os.link(prepared_files[identity], linked_path)
                prepared.append((file_path, linked_path))
                continue
            prepared_path = prepare_thinned_binary(
                file_path,
                architecture,
                transaction_directory,
                compress=compress,
            )
            # None when the file has to stay as it is.
            if prepared_path is not None:
                prepared.append((file_path, prepared_path))
                prepared_files[identity] = prepared_path
    except Exception:
        shutil.rmtree(
            transaction_directory,
            ignore_errors=True,
        )
        raise

    committed = []
    try:
        for original, prepared_path in prepared:
            backup_path = transaction_directory / (
                f"backup-{uuid.uuid4().hex}"
            )
            os.replace(original, backup_path)
            # Record the backup first: if installing the replacement fails,
            # rollback restores it, and keeps it if that fails too.
            committed.append((original, backup_path))
            os.replace(prepared_path, original)
    except Exception as error:
        rollback_errors = []
        for original, backup_path in reversed(committed):
            try:
                Path(original).unlink(missing_ok=True)
                os.replace(backup_path, original)
            except OSError as rollback_error:
                rollback_errors.append(str(rollback_error))

        rollback_detail = "; ".join(rollback_errors)
        if not rollback_errors:
            shutil.rmtree(
                transaction_directory,
                ignore_errors=True,
            )
        suffix = (
            f" Rollback also reported: {rollback_detail}"
            if rollback_detail
            else ""
        )
        recovery = (
            " Recovery data remains at "
            f"{transaction_directory}."
            if rollback_detail
            else ""
        )
        raise RuntimeError(
            "Failed to commit thinned binaries."
            f"{recovery}{suffix}"
        ) from error

    if baseline and not has_valid_code_signature(
        str(app),
        deep=baseline[0],
        strict=baseline[1],
    ):
        rollback_errors = []
        for original, backup_path in reversed(committed):
            try:
                Path(original).unlink(missing_ok=True)
                os.replace(backup_path, original)
            except OSError as rollback_error:
                rollback_errors.append(str(rollback_error))
        rollback_detail = "; ".join(rollback_errors)
        if not rollback_errors:
            shutil.rmtree(
                transaction_directory,
                ignore_errors=True,
            )
        suffix = (
            f" Rollback also reported: {rollback_detail}"
            if rollback_detail
            else ""
        )
        recovery = (
            " Recovery data remains at "
            f"{transaction_directory}."
            if rollback_detail
            else ""
        )
        raise RuntimeError(
            "Thinning would invalidate the application's existing "
            f"code signature.{recovery}{suffix}"
        )

    for _, backup_path in committed:
        try:
            Path(backup_path).unlink(missing_ok=True)
        except OSError as error:
            Log.append(
                f"Warning: failed to remove backup {backup_path}: {error}"
            )

    shutil.rmtree(
        transaction_directory,
        ignore_errors=True,
    )
    return [original for original, _ in prepared]


RENAME_EXCL = 0x4
ACL_TYPE_EXTENDED = 0x100
ACL_FIRST_ENTRY = 0
ACL_NEXT_ENTRY = -1
ACL_EXTENDED_ALLOW = 1
# Add file, delete, add subdirectory, delete child, write security, chown.
ACL_CHANGE_PERMISSIONS = (
    (1 << 2), (1 << 4), (1 << 5), (1 << 6), (1 << 12), (1 << 13)
)


def _acl_allows_others_to_change(path):
    """Whether an ACL lets anyone add, remove or rename entries, or change
    permissions or owner. Deny entries, such as the one on "/", are fine."""
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    libc.acl_get_link_np.argtypes = [ctypes.c_char_p, ctypes.c_int]
    libc.acl_get_link_np.restype = ctypes.c_void_p
    libc.acl_get_entry.argtypes = [
        ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_void_p)
    ]
    libc.acl_get_tag_type.argtypes = [
        ctypes.c_void_p, ctypes.POINTER(ctypes.c_int)
    ]
    libc.acl_get_permset.argtypes = [
        ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)
    ]
    libc.acl_get_perm_np.argtypes = [ctypes.c_void_p, ctypes.c_int]
    libc.acl_free.argtypes = [ctypes.c_void_p]

    acl = libc.acl_get_link_np(os.fsencode(path), ACL_TYPE_EXTENDED)
    if not acl:
        # No ACL, or one that cannot be read.
        return ctypes.get_errno() != errno.ENOENT
    try:
        entry = ctypes.c_void_p()
        which = ACL_FIRST_ENTRY
        while libc.acl_get_entry(acl, which, ctypes.byref(entry)) == 0:
            which = ACL_NEXT_ENTRY
            tag = ctypes.c_int()
            if libc.acl_get_tag_type(entry, ctypes.byref(tag)) != 0:
                return True
            if tag.value != ACL_EXTENDED_ALLOW:
                continue
            permissions = ctypes.c_void_p()
            if libc.acl_get_permset(entry, ctypes.byref(permissions)) != 0:
                return True
            if any(
                libc.acl_get_perm_np(permissions, permission) == 1
                for permission in ACL_CHANGE_PERMISSIONS
            ):
                return True
        return False
    finally:
        libc.acl_free(acl)


# wheel and admin: their members can already act as root, so a folder they
# can change, such as /Applications, is no less safe.
PRIVILEGED_GROUPS = (0, 80)


def is_trusted_directory(path):
    """Whether no one but this user and administrators can add, remove or
    rename entries in ``path`` or any folder above it. Sticky folders such as
    /tmp qualify, since others cannot rename what they don't own."""
    path = Path(path)
    if not path.is_absolute():
        return False
    user = os.geteuid()
    current = Path("/")
    for part in path.parts:
        current = current / part
        try:
            # lstat: a link anywhere in the path is refused, not followed.
            info = os.lstat(current)
        except OSError:
            return False
        if not stat.S_ISDIR(info.st_mode) or info.st_uid not in (0, user):
            return False
        if not info.st_mode & stat.S_ISVTX and (
            info.st_mode & 0o002
            or (info.st_mode & 0o020 and info.st_gid not in PRIVILEGED_GROUPS)
        ):
            return False
        if _acl_allows_others_to_change(str(current)):
            return False
    return True


def rename_exclusive(source, destination):
    """Rename that fails with FileExistsError if ``destination`` exists."""
    libc = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
    libc.renamex_np.argtypes = [ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint]
    libc.renamex_np.restype = ctypes.c_int
    if libc.renamex_np(
        os.fsencode(source), os.fsencode(destination), RENAME_EXCL
    ) != 0:
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(destination))


class CopyStillOpen(RuntimeError):
    """The copy was opened and hasn't quit, so it can't be removed yet."""

    folder = None


class StoppedWhileOpen(KeyboardInterrupt):
    """The run was stopped while the copy may be open."""

    folder = None


def inside_app(source_apps, folder):
    """Why writing to ``folder`` would change an app, or None."""
    sources = {file_identity(source) for source in source_apps}
    for current in (folder, *folder.parents):
        if current.suffix.lower() == ".app" or file_identity(current) in sources:
            return f"{folder} is inside the app {current}"
    return None


def output_overlap(source_apps, folder):
    """Why copies of these apps can't go in ``folder``, or None."""
    inside = inside_app(source_apps, folder)
    if inside:
        return inside
    for source in source_apps:
        if file_identity(source.parent) == file_identity(folder):
            return f"{source} is already in {folder}"
    return None


def duplicate_app(app_dir, output_dir, finish=None):
    """Copy the app into ``output_dir`` and return the copy's path.

    ``finish`` gets the path of the still hidden copy and does the rest of
    the work on it. The copy only appears under its name once that returned,
    so an unfinished one is never mistaken for a finished app.
    """
    source = Path(app_dir).expanduser().resolve(strict=True)
    # Check one resolved folder, then use exactly that path from here on.
    destination_root = Path(
        os.path.realpath(
            Path(output_dir).expanduser().resolve(strict=True)
        )
    )

    if source.suffix.lower() != ".app" or not source.is_dir():
        raise RuntimeError(
            f"Input is not an application bundle: {source}"
        )
    if not destination_root.is_dir():
        raise RuntimeError(
            f"Output directory does not exist: {destination_root}"
        )
    overlap = output_overlap([source], destination_root)
    if overlap:
        raise RuntimeError(f"Choose another output folder: {overlap}")

    destination = destination_root / source.name
    if os.path.lexists(destination):
        raise RuntimeError(
            "Destination already exists; refusing to merge into it: "
            f"{destination}"
        )

    # Work in a private folder, then move the copy into place only if
    # nothing exists there yet. A failure never touches, or cleans up,
    # anything Archify did not create. That folder could be swapped out if
    # other users can change the destination.
    if not is_trusted_directory(destination_root):
        raise RuntimeError(
            "Choose an output folder that other users can't change: "
            f"{destination_root}"
        )
    staging = Path(
        tempfile.mkdtemp(prefix=".archify-copy-", dir=str(destination_root))
    )
    keep_staging = False
    try:
        staged = staging / source.name
        environment = os.environ.copy()
        environment["DITTOABORT"] = "1"
        result = run_process(
            [
                DITTO,
                "--rsrc",
                "--extattr",
                "--acl",
                str(source),
                str(staged),
            ],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=environment,
        )
        if result.returncode != 0:
            detail = result.stderr.strip()
            raise RuntimeError(
                f"Failed to copy app: {detail or 'ditto failed'}"
            )
        if not staged.is_dir() or staged.is_symlink():
            raise RuntimeError(
                "Copy completed without a valid destination app bundle."
            )
        if finish:
            finish(str(staged))
        try:
            rename_exclusive(staged, destination)
        except FileExistsError:
            raise RuntimeError(
                "Destination already exists; refusing to merge into it: "
                f"{destination}"
            ) from None
    except (CopyStillOpen, StoppedWhileOpen) as error:
        keep_staging = True
        error.folder = staging
        raise
    finally:
        if not keep_staging:
            shutil.rmtree(staging, ignore_errors=True)
            if os.path.lexists(staging):
                Log.append(f"Unfinished files are still at {staging}")

    return str(destination)


def find_compatible_ldid(explicit_path=None):
    if explicit_path is not None:
        candidates = [explicit_path]
    else:
        candidates = [
            shutil.which("ldid") or "",
            "/opt/homebrew/bin/ldid",
            "/usr/local/bin/ldid",
        ]

    host_arch = machine_architecture()
    seen = set()
    for candidate in candidates:
        candidate = os.path.realpath(os.path.expanduser(candidate))
        if candidate in seen:
            continue
        seen.add(candidate)
        if (
            not os.path.isfile(candidate)
            or not os.access(candidate, os.X_OK)
        ):
            continue
        architectures = get_architectures(candidate)
        if architectures and host_arch in architectures:
            return candidate

    return None


def read_entitlements(path):
    """The entitlements a file is signed with, or None if it isn't signed."""
    result = run_process(
        [CODESIGN, "-d", "--entitlements", "-", "--xml", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    detail = result.stderr.decode(errors="replace").strip()
    if result.returncode != 0:
        if "not signed at all" in detail:
            return None
        raise RuntimeError(f"Failed to read entitlements: {detail}")
    if not result.stdout.strip():
        return {}
    try:
        return plistlib.loads(result.stdout)
    except (plistlib.InvalidFileException, ValueError) as error:
        raise RuntimeError(
            f"Failed to read the entitlements of {path}: {error}"
        ) from error


def works_ad_hoc(entitlement):
    """Whether a program without a developer's signature can have this
    entitlement. macOS stops a program that claims any other as it starts."""
    return (
        entitlement.startswith("com.apple.security.")
        or entitlement == "com.apple.application-identifier"
    )


def reusable_entitlements(name, entitlements):
    """The entitlements an ad-hoc signature can carry. Reports the rest."""
    lost = sorted(key for key in entitlements if not works_ad_hoc(key))
    if lost:
        Log.append(
            f"Warning: {name} loses entitlements that need its developer's "
            f"signature, so features that use them may stop working: "
            f"{', '.join(lost)}"
        )
    return {
        key: value for key, value in entitlements.items() if works_ad_hoc(key)
    }


@contextlib.contextmanager
def entitlements_file(entitlements):
    """The path of a temporary entitlements file, or None if there are none."""
    if not entitlements:
        yield None
        return
    with tempfile.NamedTemporaryFile(suffix=".plist") as file:
        file.write(plistlib.dumps(entitlements))
        file.flush()
        yield file.name


LC_CODE_SIGNATURE = 0x1D
SIGNATURE_MAGIC = 0xFADE0CC0
CODE_DIRECTORY_MAGIC = 0xFADE0C02
CODE_HASHES = {
    1: (hashlib.sha1, 20),
    2: (hashlib.sha256, 32),
    3: (hashlib.sha256, 20),
    4: (hashlib.sha384, 48),
}


def has_valid_code_hashes(path):
    """Whether a thin binary's signature covers its code as it is now.

    macOS runs what ldid signs, but codesign calls it unsigned because ldid
    leaves out an empty part, so it can't be used to check the result.
    """
    try:
        with open(path, "rb") as file:
            header = file.read(32)
            order = THIN_MACH_O_ORDERS.get(header[:4])
            if order is None:
                return False
            is_64_bit = header[:4] in (
                b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf"
            )
            count, commands_size = struct.unpack(f"{order}II", header[16:24])
            file.seek(32 if is_64_bit else 28)
            commands = file.read(commands_size)
            position = 0
            for _ in range(count):
                command, length = struct.unpack_from(
                    f"{order}II", commands, position
                )
                if command == LC_CODE_SIGNATURE:
                    break
                if length < 8:
                    return False
                position += length
            else:
                return False
            code_end, size = struct.unpack_from(
                f"{order}II", commands, position + 8
            )

            file.seek(code_end)
            signature = file.read(size)
            magic, _, count = struct.unpack_from(">III", signature)
            if magic != SIGNATURE_MAGIC:
                return False
            directories = 0
            for index in range(count):
                _, offset = struct.unpack_from(
                    ">II", signature, 12 + index * 8
                )
                if (
                    struct.unpack_from(">I", signature, offset)[0]
                    != CODE_DIRECTORY_MAGIC
                ):
                    continue
                directories += 1
                hashes, _, _, page_count, limit = struct.unpack_from(
                    ">IIIII", signature, offset + 16
                )
                stored_size, kind, _, page_bits = struct.unpack_from(
                    ">BBBB", signature, offset + 36
                )
                digest, digest_size = CODE_HASHES[kind]
                page_size = 1 << page_bits
                if (
                    limit != code_end
                    or stored_size != digest_size
                    or page_count != (limit + page_size - 1) // page_size
                ):
                    return False
                file.seek(0)
                for page in range(page_count):
                    data = file.read(min(page_size, limit - page * page_size))
                    start = offset + hashes + page * digest_size
                    if (
                        digest(data).digest()[:digest_size]
                        != signature[start:start + digest_size]
                    ):
                        return False
            return directories > 0
    except (OSError, KeyError, struct.error):
        return False


def sign_bin_with_ldid(bin_path, no_entitlements):
    name = os.path.basename(bin_path)
    entitlements = {}
    if not no_entitlements:
        try:
            entitlements = reusable_entitlements(
                name, read_entitlements(bin_path) or {}
            )
        except RuntimeError as error:
            Log.append(str(error))
            return False

    with entitlements_file(
        entitlements
    ) as entitlements_path, tempfile.NamedTemporaryFile() as metadata:
        try:
            copy_metadata(bin_path, metadata.name)
            result = run_process(
                [LDID, f"-S{entitlements_path or ''}", bin_path],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            # ldid writes a new file without the extended attributes.
            copy_metadata(metadata.name, bin_path)
        except OSError as error:
            Log.append(f"Failed to sign {name} with ldid: {error}")
            return False
    if result.returncode != 0:
        Log.append(
            f"Failed to sign {name} with ldid: "
            + result.stderr.decode(errors="replace").strip()
        )
        return False

    if not has_valid_code_hashes(bin_path):
        Log.append(f"The signature ldid made for {name} is not valid.")
        return False
    with contextlib.suppress(RuntimeError):
        # Some ldid versions write entitlements in a form macOS ignores.
        ignored = entitlements.keys() - (read_entitlements(bin_path) or {})
        if ignored:
            Log.append(
                f"Warning: macOS ignores the entitlements ldid gave {name}: "
                f"{', '.join(sorted(ignored))}. Use --codesign to keep them."
            )
    return True


def signed_bundles(app):
    """Every signed bundle in the app and the program each one runs, as
    ``{bundle path: program path}``."""
    bundles = {}
    for root, directories, _ in os.walk(str(app), followlinks=False):
        if not os.path.isfile(
            os.path.join(root, "_CodeSignature", "CodeResources")
        ):
            continue
        bundle = root
        if os.path.basename(root) == "Contents":
            bundle = os.path.dirname(root)
        result = run_process(
            [CODESIGN, "-d", bundle],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
        )
        for line in result.stderr.decode(errors="replace").splitlines():
            if result.returncode == 0 and line.startswith("Executable="):
                bundles[bundle] = os.path.realpath(line.partition("=")[2])
    return bundles


def sign_app_with_codesign(app_path, no_entitlements):
    """Ad-hoc sign the app and everything in it. Each program keeps its own
    entitlements, except those that only work with its developer's signature,
    which are reported."""
    app = os.path.realpath(app_path)

    def sign(path, *options):
        result = run_process(
            [CODESIGN, "--force", "--sign", "-", *options, path],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        return (
            result.returncode == 0,
            result.stderr.decode(errors="replace").strip(),
        )

    try:
        signed_programs = {}
        for path in mach_files(app):
            entitlements = read_entitlements(path) if is_program(path) else None
            if entitlements is not None:
                signed_programs[path] = (
                    {}
                    if no_entitlements
                    else reusable_entitlements(
                        os.path.relpath(path, app), entitlements
                    )
                )

        # --deep reaches all nested code, scripts included, but signs it
        # without entitlements. Combining it with --entitlements would give
        # every helper the app's own.
        succeeded, detail = sign(app, "--deep")
        if not succeeded:
            Log.append(f"Failed to ad-hoc sign {app} with codesign: {detail}")
            return False

        # So sign the programs and bundles again, each with its own, from the
        # inside out: a bundle's signature covers the code inside it.
        bundles = signed_bundles(app)
        components = {
            path: path
            for path in signed_programs
            if path not in bundles.values()
        }
        components.update(bundles)
        for path in sorted(
            components, key=lambda path: (-path.count(os.sep), path)
        ):
            entitlements = signed_programs.get(components[path])
            with entitlements_file(entitlements) as file:
                succeeded, detail = sign(
                    path, *(["--entitlements", file] if file else [])
                )
            # Code kept as a resource may have an intact signature that
            # codesign can't replace.
            if not succeeded and not has_valid_code_signature(
                path, deep=True, strict=False
            ):
                Log.append(
                    f"Failed to ad-hoc sign {path} with codesign: {detail}"
                )
                return False

        for path, expected in signed_programs.items():
            actual = read_entitlements(path) or {}
            lost = sorted(
                key for key in expected if actual.get(key) != expected[key]
            )
            if lost:
                Log.append(
                    f"Signing {os.path.relpath(path, app)} lost its "
                    f"entitlements: {', '.join(lost)}"
                )
                return False
    except RuntimeError as error:
        Log.append(str(error))
        return False

    Log.append(f"Ad-hoc signed {os.path.basename(app)} with codesign")
    return True


def processes_in(app_path):
    """The IDs of the processes that run a program inside the app."""
    folder = os.path.realpath(app_path) + os.sep
    result = run_process(
        [PS, "-axww", "-o", "pid=,comm="],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        errors="surrogateescape",
    )
    if result.returncode != 0:
        raise CopyStillOpen("Failed to list the running apps.")

    pids = set()
    for line in result.stdout.splitlines():
        pid, _, command = line.strip().partition(" ")
        if pid.isdigit() and os.path.realpath(command.strip()).startswith(
            folder
        ):
            pids.add(int(pid))
    return pids


def open_and_quit_app(app_path, open_time=10.0, quit_time=10.0):
    """Open the copy once, so it can set itself up, and end it.

    Only this run knows the hidden copy, so every process in it was started
    here. A normal Quit needs the Automation permission, so they get SIGTERM,
    which most apps don't answer by asking to save. One that handles it and
    stays open is left alone.
    """
    Log.append("Opening the copy once")
    started = False
    try:
        result = run_process(
            [OPEN, "-n", app_path],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        if result.returncode != 0:
            raise RuntimeError(
                "Failed to open the copy: "
                + (result.stderr.strip() or "open failed")
            )

        deadline = time.monotonic() + open_time
        while time.monotonic() < deadline:
            started = bool(processes_in(app_path)) or started
            time.sleep(0.25)
        if not started:
            raise CopyStillOpen(
                "The copy didn't open, or macOS opened it from another place."
            )
        end_processes(app_path, quit_time)
    except KeyboardInterrupt as interruption:
        # One that hasn't shown up yet may still be about to open.
        try:
            started = bool(processes_in(app_path)) or started
            end_processes(app_path, quit_time)
        except (CopyStillOpen, OSError):
            started = False
        if started:
            raise
        raise StoppedWhileOpen(*interruption.args) from None
    except OSError as error:
        # The process list or the log may fail while the copy is running.
        raise CopyStillOpen(f"Couldn't tell if the copy quit: {error}") from error


def end_processes(app_path, quit_time):
    """Ask the programs in the app to end, and wait until they have."""
    Log.append("Ending the copy")
    asked = set()
    deadline = time.monotonic() + quit_time
    while running := processes_in(app_path):
        if time.monotonic() >= deadline:
            raise CopyStillOpen("The copy is still open.")
        for pid in running - asked:
            asked.add(pid)
            try:
                os.kill(pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            except OSError as error:
                Log.append(f"Failed to end process {pid}: {error}")
        time.sleep(0.25)


def calculate_app_size(app_path):
    total_size = 0
    counted = set()
    errors = []
    for dirpath, dirnames, filenames in os.walk(
        app_path,
        followlinks=False,
        onerror=errors.append,
    ):
        dirnames[:] = [
            name
            for name in dirnames
            if not os.path.islink(
                os.path.join(dirpath, name)
            )
        ]
        for filename in filenames:
            file_path = os.path.join(dirpath, filename)
            if os.path.islink(file_path):
                continue
            try:
                info = os.lstat(file_path)
            except OSError:
                return None
            # Hard links are one file under several names.
            if info.st_nlink > 1:
                identity = (info.st_dev, info.st_ino)
                if identity in counted:
                    continue
                counted.add(identity)
            # Space on disk, so compression is reflected.
            total_size += info.st_blocks * 512
    return None if errors else total_size


def human_readable_size(size, decimal_places=2):
    size = max(0, size)
    for unit in ["B", "KB", "MB", "GB", "TB"]:
        if size < 1000:
            return f"{size:.{decimal_places}f} {unit}"
        size /= 1000
    return f"{size:.{decimal_places}f} PB"


def parse_arguments():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "-app",
        "--app_dir",
        nargs="+",
        type=str,
        required=True,
        help="The app to archify",
    )
    parser.add_argument(
        "-o",
        "--output_dir",
        type=str,
        default=os.getcwd(),
        help=(
            "Where the copy of the app is stored; "
            "defaults to working directory"
        ),
    )
    parser.add_argument(
        "-arch",
        "--arch",
        type=str,
        default=machine_architecture(),
        help=(
            "The architecture to archify to; "
            "default: this Mac's physical architecture"
        ),
    )
    parser.add_argument(
        "-ld",
        "--ldid",
        type=str,
        help=(
            "The path to a native ldid executable "
            "for resigning binaries"
        ),
    )
    parser.add_argument(
        "-Ns",
        "--no_sign",
        help="Do not sign the binaries with ldid",
        action="store_true",
    )
    parser.add_argument(
        "-Ne",
        "--no_entitlements",
        help=(
            "Do not reuse the original entitlements when signing"
        ),
        action="store_true",
    )
    parser.add_argument(
        "-cs",
        "--codesign",
        help="Ad-hoc sign the entire app with codesign",
        action="store_true",
    )
    launch = parser.add_mutually_exclusive_group()
    launch.add_argument(
        "--launch",
        default=False,
        help=(
            "Open the copy for about 10 seconds before processing, then end "
            "it with SIGTERM. That is not a normal Quit: the app may close "
            "without asking to save, so don't work in it. Stops if the copy "
            "doesn't open or stays open (default: off)"
        ),
        action="store_true",
    )
    launch.add_argument(
        "-l",
        "--no_launch",
        default=False,
        help=(
            "Do not launch the copied app before processing "
            "(now the default)"
        ),
        action="store_true",
    )
    parser.add_argument(
        "-L",
        "--log_file",
        type=str,
        help=(
            "Also save messages to a new file. Logs can include private paths. "
            "Existing files are never overwritten (default: no log)"
        ),
    )
    parser.add_argument(
        "-n",
        "--dry_run",
        default=False,
        help=(
            "Only report which binaries would be thinned and how much "
            "space that would free; no app is copied or changed"
        ),
        action="store_true",
    )
    parser.add_argument(
        "-Nc",
        "--no_compress",
        default=False,
        help=(
            "Do not store the binaries with macOS transparent "
            "compression"
        ),
        action="store_true",
    )
    return parser.parse_args()


def finish_copy(app, args, source_state, strict):
    """Optimize and check the still hidden copy. Raises if any step fails.
    ``source_state`` is the ``signature_state`` of the original app."""
    def check_signature():
        state = signature_state(app, strict=strict)
        if state != "valid":
            raise RuntimeError(
                "The copy's signature could not be checked."
                if state == "unchecked"
                else "The copy's signature is not valid."
            )

    # An update during the copy can leave parts of two versions. Don't
    # launch that copy or give it a fresh signature.
    if source_state == "valid":
        check_signature()
    if args.launch:
        open_and_quit_app(app)
        if source_state == "valid":
            check_signature()

    compress = not args.no_compress
    if architecture_to_keep(app, args.arch) is None:
        Log.append(f"\n{MIXED_APP}")
        changed_paths = []
        compressible_paths = mach_files(app)
    else:
        Log.append("\nExtracting the target binaries")
        changed_paths = thin_app_transactionally(
            app,
            args.arch,
            will_resign=args.codesign,
            # codesign rewrites the binaries, so compress them after it.
            compress=compress and not args.codesign,
        )
        compressible_paths = changed_paths

    if args.codesign:
        Log.append("Ad-hoc signing the entire app with codesign")
        if not sign_app_with_codesign(app, args.no_entitlements):
            raise RuntimeError("The copy could not be signed.")
    elif LDID and changed_paths:
        if has_valid_code_signature(app, strict=False):
            # Thinning kept the original signature valid; re-signing with
            # ldid would only replace it with an ad-hoc one.
            Log.append(
                "Existing code signature is still valid; "
                "skipping ldid re-signing"
            )
        else:
            for file_path in changed_paths:
                Log.append(f"Signing {os.path.relpath(file_path, app)}")
                if not sign_bin_with_ldid(file_path, args.no_entitlements):
                    raise RuntimeError("The copy could not be signed.")

    if compress:
        compress_files(compressible_paths)

    # A signature that was not valid before is reported, not a failure.
    if args.codesign or source_state == "valid":
        check_signature()


def unfinished_copy_advice(folder):
    return (
        "Quit it if it is open, then delete the unfinished copy, in the "
        f"hidden folder {folder}. To make a copy without opening it, leave "
        "out --launch."
    )


def process_app(source_app, output_dir, args):
    source = Path(source_app)
    if source.suffix.lower() != ".app" or not source.is_dir():
        Log.append(f"Input is not an application bundle: {source}")
        return False

    Log.append(
        f"\nCreating a copy at {output_dir} "
        f"({os.path.basename(source_app)})"
    )
    initial_size = calculate_app_size(source_app)
    if initial_size is not None:
        Log.append(f"Initial App Size: {human_readable_size(initial_size)}")
    source_state = signature_state(source_app)
    if source_state != "valid":
        Log.append(f"Warning: {SOURCE_SIGNATURE_WARNINGS[source_state]}.")
    strict = source_state == "valid" and has_valid_code_signature(
        source_app, deep=True
    )

    try:
        output_app = duplicate_app(
            source_app,
            output_dir,
            finish=lambda copy: finish_copy(copy, args, source_state, strict),
        )
    except CopyStillOpen as error:
        Log.append(
            f"Stopped: {error} {unfinished_copy_advice(error.folder)}"
        )
        return False
    except (OSError, RuntimeError) as error:
        Log.append(f"Failed: {error}")
        Log.append(
            "No optimized copy was made. The original app was not changed."
        )
        return False

    if source_state != "valid":
        Log.append(
            "The copy has a new ad-hoc signature, which is valid."
            if args.codesign
            else "The copy as a whole was not checked either, so open it "
            "before you delete the original."
        )

    final_size = calculate_app_size(output_app)
    if initial_size is None or final_size is None:
        Log.append("The copy was made, but its size could not be compared with the original.")
        return True
    saved_size = max(0, initial_size - final_size)
    saved_percent = (
        (saved_size / initial_size) * 100
        if initial_size
        else 0
    )
    Log.append(f"Final App Size: {human_readable_size(final_size)}")
    Log.append(
        f"\nSaved: {human_readable_size(saved_size)}, "
        f"{saved_percent:.2f}%"
    )
    Log.append(
        "This compares app sizes. The original is still there. "
        "Shared files can make the actual space saved smaller."
    )
    return True


def main():
    args = parse_arguments()

    # archify.py only changes copies in a folder you choose, so it never
    # needs root, and as root it could be redirected by other programs.
    if os.geteuid() == 0:
        Log.append(
            "Run archify.py as your own user, not as root or with sudo. "
            "It works on copies, so it doesn't need administrator rights."
        )
        return 1

    if args.arch not in APPLE_SILICON | INTEL:
        Log.append(f"Unknown architecture {args.arch}. Use arm64 or x86_64.")
        return 1

    # Writing inside an original app would change it, so check every app
    # against every place this run writes to before creating anything.
    # An app given twice, such as by a link to it, counts once.
    found = {}
    for app_dir in sorted(set(args.app_dir)):
        try:
            source = Path(app_dir).expanduser().resolve(strict=True)
        except (OSError, RuntimeError):
            # Older Python versions report a link loop as RuntimeError.
            found[app_dir] = app_dir
        else:
            found.setdefault(file_identity(source), source)
    app_dirs = [str(app) for app in found.values()]
    source_apps = [app for app in found.values() if isinstance(app, Path)]
    if not args.dry_run:
        names = {}
        for source in source_apps:
            other = names.setdefault(source.name.casefold(), source)
            if other is not source:
                Log.append(
                    "These apps have the same name, so their copies can't be "
                    f"in one folder: {other}, {source}. Run them separately, "
                    "with different output folders."
                )
                return 1
    checks = []
    if not args.dry_run:
        checks.append((args.output_dir, output_overlap))
    if args.log_file:
        checks.append(
            (os.path.dirname(args.log_file) or os.curdir, inside_app)
        )
    for folder, find_problem in checks:
        try:
            folder = Path(folder).expanduser().resolve(strict=True)
        except (OSError, RuntimeError) as error:
            Log.append(f"Output directory is not accessible: {error}")
            return 1
        if not folder.is_dir():
            Log.append(f"Output path is not a directory: {folder}")
            return 1
        problem = find_problem(source_apps, folder)
        if problem:
            Log.append(f"Choose another output folder: {problem}")
            return 1

    if args.log_file:
        try:
            Log.open_file(os.path.expanduser(args.log_file))
        except OSError as error:
            Log.append(f"Failed to create the log: {error}")
            return 1
    try:
        if args.dry_run:
            return report_dry_run(app_dirs, args)
        return process_apps(app_dirs, args)
    except KeyboardInterrupt as interruption:
        return report_stop(interruption)
    finally:
        Log.close_file()


def report_dry_run(app_dirs, args):
    exit_status = 0
    total = 0
    for app_dir in app_dirs:
        try:
            total += dry_run(app_dir, args.arch, args.codesign)
        except OSError as error:
            Log.append(f"App is not accessible: {app_dir}: {error}")
            exit_status = 1
        except RuntimeError as error:
            Log.append(str(error))
            exit_status = 1
    if len(app_dirs) > 1:
        Log.append(
            f"\nTotal: about {human_readable_size(total)} "
            "before compression."
        )
    Log.append("Dry run: no app was copied or changed.")
    if args.log_file and Log.log_file is not None:
        Log.append(f"Only the log was written: {args.log_file}")
    return exit_status


def process_apps(app_dirs, args):
    global LDID

    output_dir = os.path.realpath(os.path.expanduser(args.output_dir))
    # Every copy is written beneath this folder, so no other user may be
    # able to swap it, or a folder above it, out.
    if not is_trusted_directory(output_dir):
        Log.append(
            "Choose an output folder that other users can't change: "
            f"{output_dir}"
        )
        return 1

    LDID = ""
    if not args.no_sign and not args.codesign:
        LDID = find_compatible_ldid(args.ldid)
        if args.ldid and not LDID:
            Log.append(
                "Specified ldid is missing or incompatible "
                "with this Mac."
            )
        if not LDID:
            Log.append(
                "No compatible ldid found; "
                "continuing without LDID signing."
            )

    exit_status = 0
    for app_dir in app_dirs:
        try:
            source_app = str(
                Path(app_dir)
                .expanduser()
                .resolve(strict=True)
            )
        except (OSError, RuntimeError) as error:
            Log.append(
                f"App is not accessible: {app_dir}: {error}"
            )
            exit_status = 1
            continue
        if not process_app(source_app, output_dir, args):
            exit_status = 1
    return exit_status


def stop(signal_number, _frame):
    """Unwind like Ctrl-C does, so cleanup can run."""
    for number in STOP_SIGNALS:
        # A second one must not cut that short.
        signal.signal(number, signal.SIG_IGN)
    raise KeyboardInterrupt(signal_number)


# Ctrl-C, kill, and closing the Terminal window.
STOP_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)


def run():
    for number in STOP_SIGNALS:
        # nohup and background jobs ignore some of them on purpose.
        if signal.getsignal(number) != signal.SIG_IGN:
            signal.signal(number, stop)
    try:
        return main()
    except KeyboardInterrupt as interruption:
        return report_stop(interruption)


def report_stop(interruption):
    message = "Stopped."
    if isinstance(interruption, StoppedWhileOpen):
        message = (
            "Stopped. The unfinished copy may still be open. "
            + unfinished_copy_advice(interruption.folder)
        )
    # The window it would show in may be gone.
    with contextlib.suppress(OSError):
        Log.append(message)
    return 128 + (interruption.args or (signal.SIGINT,))[0]


if __name__ == "__main__":
    raise SystemExit(run())

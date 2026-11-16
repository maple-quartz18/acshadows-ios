"""移植工程自己用到的 Mach-O 读写（只处理 arm64 64 位文件）。"""
import hashlib
import struct

MH_MAGIC_64 = 0xFEEDFACF
CPU_TYPE_ARM64 = 0x0100000C
MH_EXECUTE = 2
MH_DYLIB = 6
LC_SEGMENT_64 = 0x19
LC_SYMTAB = 0x2
LC_LOAD_DYLIB = 0xC
LC_ID_DYLIB = 0xD
LC_CODE_SIGNATURE = 0x1D
LC_BUILD_VERSION = 0x32
LC_LOAD_WEAK_DYLIB = 0x80000018
LC_RPATH = 0x8000001C
LC_REEXPORT_DYLIB = 0x8000001F
LC_MAIN = 0x80000028
DYLIB_COMMANDS = (LC_LOAD_DYLIB, LC_LOAD_WEAK_DYLIB, LC_REEXPORT_DYLIB)


class MachOError(Exception):
    pass


def commands(data):
    if len(data) < 32 or struct.unpack_from("<I", data)[0] != MH_MAGIC_64:
        raise MachOError("不是小端 64 位 Mach-O 文件")
    count, total = struct.unpack_from("<II", data, 16)
    end = 32 + total
    if end > len(data) or count > total // 8:
        raise MachOError("load command 表损坏")
    offset = 32
    for _ in range(count):
        if offset + 8 > end:
            raise MachOError("load command 截断")
        kind, size = struct.unpack_from("<II", data, offset)
        if size < 8 or size % 8 or offset + size > end:
            raise MachOError(f"load command 尺寸非法: kind=0x{kind:x} size={size}")
        yield kind, offset, bytearray(data[offset:offset + size])
        offset += size
    if offset != end:
        raise MachOError("Mach-O 命令数量与长度不一致")


def filetype(data):
    return struct.unpack_from("<I", data, 12)[0]


def sections(data):
    for kind, _, command in commands(data):
        if kind != LC_SEGMENT_64:
            continue
        count = struct.unpack_from("<I", command, 64)[0]
        for i in range(count):
            at = 72 + i * 80
            name = command[at:at + 16].split(b"\0")[0].decode()
            size, offset = struct.unpack_from("<QI", command, at + 40)
            if offset and offset + size > len(data):
                raise MachOError(f"段 {name} 超出文件")
            yield name, offset, size


def code_hash(data):
    for name, offset, size in sections(data):
        if name == "__text":
            return hashlib.sha256(data[offset:offset + size]).hexdigest()
    raise MachOError("缺少 __text 段")


def string_command(kind, prefix, value):
    body = struct.pack("<II", kind, 0) + prefix + value.encode() + b"\0"
    body = bytearray(body.ljust((len(body) + 7) & ~7, b"\0"))
    struct.pack_into("<I", body, 4, len(body))
    return body


def command_string(kind, command):
    """取 dylib/rpath 命令里的路径。"""
    if kind == LC_RPATH:
        at = struct.unpack_from("<I", command, 8)[0]
    else:
        at = struct.unpack_from("<I", command, 8)[0]
    return bytes(command[at:]).split(b"\0")[0].decode()


def replace_commands(data, updated):
    header = b"".join(bytes(x) for x in updated)
    first = min((offset for _, offset, size in sections(data) if offset and size), default=len(data))
    if 32 + len(header) > first:
        raise MachOError("新的 load command 放不进第一个 section 之前")
    old_size = struct.unpack_from("<I", data, 20)[0]
    length = max(old_size, len(header))
    data[32:32 + length] = header.ljust(length, b"\0")
    struct.pack_into("<II", data, 16, len(updated), len(header))


def install_name(kind, command):
    at = struct.unpack_from("<I", command, 8)[0]
    return bytes(command[at:]).split(b"\0")[0].decode()


def rewrite_install_name(kind, command, value):
    """保留原有命令前缀（时间戳/版本），只改路径字符串。"""
    return string_command(kind, bytes(command[8:24]), value)

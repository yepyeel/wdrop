#!/usr/bin/env python3
"""D-64：生成和检查 DMG 的 Finder 布局，只使用 Python 标准库和 macOS 系统框架。"""

import argparse
import ctypes
import os
from pathlib import Path
import plistlib
import struct
import sys


def uint(value):
    return struct.pack(">I", value)


def background_alias(path):
    # Finder 要求 Alias 记录，不能用背景文件的路径字符串代替。
    # 在映像挂载后创建，记录其卷标识和文件 ID，换挂载路径后仍能找到背景。
    carbon = ctypes.CDLL("/System/Library/Frameworks/CoreServices.framework/CoreServices")
    carbon.FSNewAliasFromPath.argtypes = [
        ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32,
        ctypes.POINTER(ctypes.c_void_p), ctypes.POINTER(ctypes.c_ubyte),
    ]
    carbon.FSNewAliasFromPath.restype = ctypes.c_int32
    carbon.GetHandleSize.argtypes = [ctypes.c_void_p]
    carbon.GetHandleSize.restype = ctypes.c_long
    carbon.DisposeHandle.argtypes = [ctypes.c_void_p]
    carbon.DisposeHandle.restype = None
    handle = ctypes.c_void_p()
    status = carbon.FSNewAliasFromPath(None, os.fsencode(path), 0, ctypes.byref(handle), None)
    if status != 0:
        raise ValueError(f"无法创建背景 Alias：OSStatus {status}")
    try:
        pointer = ctypes.c_void_p.from_address(handle.value).value
        return ctypes.string_at(pointer, carbon.GetHandleSize(handle))
    finally:
        carbon.DisposeHandle(handle)


def record(name, code, kind, value):
    encoded = name.encode("utf-16-be")
    prefix = uint(len(encoded) // 2) + encoded + code + kind
    return prefix + (uint(len(value)) if kind == b"blob" else b"") + value


def write_layout(mount):
    window = {
        "WindowBounds": "{{200, 120}, {720, 468}}",
        "ShowToolbar": False, "ShowStatusBar": False, "ShowSidebar": False,
        "ContainerShowSidebar": False, "ShowPathbar": False, "ShowTabView": False,
    }
    icons = {
        "viewOptionsVersion": 1, "backgroundType": 2,
        "backgroundImageAlias": background_alias(mount / ".background/background.tiff"),
        "backgroundColorRed": 0.0, "backgroundColorGreen": 0.0, "backgroundColorBlue": 0.0,
        "iconSize": 96.0, "textSize": 13.0, "arrangeBy": "none", "gridSpacing": 100.0,
        "gridOffsetX": 0.0, "gridOffsetY": 0.0, "scrollPositionX": 0.0, "scrollPositionY": 0.0,
        "labelOnBottom": True, "showIconPreview": True, "showItemInfo": False,
    }
    # DS_Store 按文件名（不区分大小写）、记录代码排序；本安装包只需一个叶节点。
    entries = [
        record(".", b"bwsp", b"blob", plistlib.dumps(window, fmt=plistlib.FMT_BINARY)),
        record(".", b"icvl", b"type", b"icnv"),
        record(".", b"icvp", b"blob", plistlib.dumps(icons, fmt=plistlib.FMT_BINARY)),
        record(".", b"vSrn", b"long", uint(1)),
        record("Applications", b"Iloc", b"blob", struct.pack(">IIII", 523, 216, 0xFFFFFFFF, 0xFFFF0000)),
        record("wdrop.app", b"Iloc", b"blob", struct.pack(">IIII", 198, 216, 0xFFFFFFFF, 0xFFFF0000)),
    ]
    leaf = uint(0) + uint(len(entries)) + b"".join(entries)
    if len(leaf) > 4096:
        raise ValueError("安装布局超出单个节点容量")

    # Buddy 分配器地址相对文件的第 4 字节，地址低五位表示块大小的二进制指数。
    # 块 0：分配表；块 1：B-tree 描述；块 2：全部布局记录。
    addresses = [4096 | 11, 64 | 5, 8192 | 12]
    occupied = [(0, 32), (64, 96), (4096, 6144), (8192, 12288)]
    free = [[] for _ in range(32)]

    def collect_free(start, power):
        end = start + (1 << power)
        if not any(start < right and end > left for left, right in occupied):
            free[power].append(start)
        elif power > 5:
            collect_free(start, power - 1)
            collect_free(start + (1 << (power - 1)), power - 1)

    collect_free(0, 31)
    allocator = uint(len(addresses)) + uint(0)
    allocator += b"".join(uint(a) for a in addresses) + bytes((256 - len(addresses)) * 4)
    allocator += uint(1) + b"\x04DSDB" + uint(1)
    allocator += b"".join(uint(len(items)) + b"".join(uint(a) for a in items) for items in free)
    if len(allocator) > 2048:
        raise ValueError("安装布局分配表超出容量")

    data = bytearray(12292)
    header = struct.pack(">I4sIII16s", 1, b"Bud1", 4096, 2048, 4096, bytes(16))
    tree = struct.pack(">IIIII", 2, 0, len(entries), 1, 4096)
    for offset, content in ((0, header), (68, tree), (4100, allocator), (8196, leaf)):
        data[offset : offset + len(content)] = content
    (mount / ".DS_Store").write_bytes(data)


def read_records(path):
    """沿分配表读取活动节点，避免把文件里已失效的旧配置误判成当前配置。"""
    data = path.read_bytes()

    def number(offset):
        return struct.unpack_from(">I", data, offset)[0]

    if data[:8] != uint(1) + b"Bud1" or number(8) != number(16):
        raise ValueError("无效的 Finder 配置文件")
    allocator = number(8) + 4
    block_count = number(allocator)
    cursor = allocator + 8 + ((block_count + 255) & ~255) * 4
    toc_count = number(cursor)
    cursor += 4
    toc = {}
    for _ in range(toc_count):
        length = data[cursor]
        name = data[cursor + 1 : cursor + 1 + length]
        cursor += 1 + length
        toc[name] = number(cursor)
        cursor += 4

    def block(block_id):
        if block_id >= block_count:
            raise ValueError("Finder 配置引用了不存在的块")
        return (number(allocator + 8 + block_id * 4) & ~31) + 4

    tree = block(toc[b"DSDB"])
    leaf = block(number(tree))
    if number(leaf) != 0:
        raise ValueError("安装布局应使用单个叶节点")
    count = number(leaf + 4)
    if count != number(tree + 8):
        raise ValueError("Finder 配置记录数不一致")
    cursor = leaf + 8
    records = {}
    for _ in range(count):
        length = number(cursor) * 2
        cursor += 4
        name = data[cursor : cursor + length].decode("utf-16-be").casefold()
        cursor += length
        code, kind = data[cursor : cursor + 4], data[cursor + 4 : cursor + 8]
        cursor += 8
        if kind == b"blob":
            size = number(cursor)
            cursor += 4
        elif kind in (b"type", b"long"):
            size = 4
        elif kind == b"bool":
            size = 1
        else:
            raise ValueError(f"安装布局包含未支持的记录类型：{kind!r}")
        records[name, code] = data[cursor : cursor + size]
        cursor += size
    return records


def check_layout(mount):
    if not (mount / "wdrop.app/Contents/Info.plist").is_file():
        raise ValueError("映像中没有完整的 wdrop.app")
    applications = mount / "Applications"
    if not applications.is_symlink() or applications.readlink() != Path("/Applications"):
        raise ValueError("Applications 未指向 /Applications")
    if not (mount / ".background/background.tiff").is_file():
        raise ValueError("映像中没有安装背景图片")

    records = read_records(mount / ".DS_Store")
    icons = plistlib.loads(records[".", b"icvp"])
    expected = {"backgroundType": 2, "iconSize": 96, "textSize": 13, "arrangeBy": "none"}
    differences = {key: icons.get(key) for key, value in expected.items() if icons.get(key) != value}
    if differences:
        raise ValueError(f"Finder 布局不符合预期：{differences}")
    if not icons.get("backgroundImageAlias"):
        raise ValueError("Finder 配置没有背景图片的 Alias")
    if records.get((".", b"icvl")) != b"icnv":
        raise ValueError("Finder 默认视图不是图标视图")
    window = plistlib.loads(records[".", b"bwsp"])
    if window.get("WindowBounds") != "{{200, 120}, {720, 468}}":
        raise ValueError("Finder 安装窗口尺寸或位置不符合预期")
    for key in ("ShowToolbar", "ShowStatusBar", "ShowSidebar", "ShowPathbar"):
        if window.get(key, False):
            raise ValueError(f"Finder 窗口仍显示 {key}")
    for name, position in (("wdrop.app", (198, 216)), ("applications", (523, 216))):
        if struct.unpack_from(">II", records[name, b"Iloc"]) != position:
            raise ValueError(f"{name} 的图标位置不符合预期")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("write", "check"))
    parser.add_argument("mount", type=Path, help="已挂载的 wdrop DMG 根目录")
    args = parser.parse_args()
    try:
        if args.action == "write":
            write_layout(args.mount.resolve())
        check_layout(args.mount)
    except (OSError, ValueError, KeyError, IndexError, struct.error) as error:
        print(f"DMG 布局检查失败：{error}", file=sys.stderr)
        return 1
    print("DMG 布局检查通过：图片背景、96 pt 图标、13 pt 文件名。")
    return 0


if __name__ == "__main__":
    sys.exit(main())

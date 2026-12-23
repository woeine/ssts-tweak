#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
iOS 6.1 官方未签名 IPA 改造脚本（去 Pro/次数限制 + 免下载模型 + 插件稿直显）

用法（CI 上）：
  python3 patch61.py --base-ipa base.ipa --dylib libssts61.dylib \
      --model-dir models --insert-dylib ./insert_dylib_bin \
      --work work --out-orig out/ssts-6.1-doc-orig.ipa --out-clone out/ssts-6.1-doc-clone.ipa

本地测试（无 mac 签名工具）：
  python3 patch61.py ... --no-insert --no-codesign
"""
import argparse
import os
import plistlib
import shutil
import struct
import subprocess
import sys
import zipfile

MAIN_BASE = 0x100000000
STUB_FUNC = 0x100119F90          # TranscriptStore 缓存读取 (String,String,String)->EpisodeTranscript?
# __common 尾部空闲槽：dylib 运行时会写入 hook 地址
SLOT_VA = 0x10326BF00
MODEL_INIT_FUNC = 0x1000EFCC8    # SenseVoiceRunner init(modelPath, tokensPath, ...) 入口（诊断日志 hook）
SLOT2_VA = 0x10326BF08

# (va, 期望原值, 新值, 说明)
PATCHES = [
    (0x1000EFD30, 0x97FFBCC7, 0x52800020, "识别权限检查 bl 0x1000df04c -> mov w0,#1"),
    (0x10011E768, 0x36000528, 0xD503201F, "试用资格检查 tbz -> nop"),
    (0x10011E7E4, 0x0A330121, 0x52800001, "试用阶段强制 begin: bic w1,w9,w19 -> mov w1,#0"),
    (0x1000DFF90, 0x54000281, 0xD503201F, "许可校验比较 b.ne -> nop（恒走成功，不扣免费次数）"),
    # SenseVoiceModelManager 的“模型已安装”判定：两个大小比较后的 cset 恒置 1
    # （model.int8.onnx > 100MB 与 tokens.txt > 1000B 不满足时也视为已安装）
    (0x1000EA608, 0x1A9FD7FA, 0x5280003A, "模型安装检查 cset w26,gt -> mov w26,#1"),
    (0x1000EA7F4, 0x1A9FD7F7, 0x52800037, "模型安装检查 cset w23,gt -> mov w23,#1"),
    (0x1000EA664, 0x5280001A, 0x5280003A, "模型安装检查错误分支 w26=0 -> w26=1（文件缺失也视为已安装）"),
    (0x1000EA818, 0x52800017, 0x52800037, "模型安装检查错误分支 w23=0 -> w23=1（tokens 缺失也视为已安装）"),
    # 0x100005688 是 SenseVoice 识别器创建前的授权/线程门控 wrapper（threads==0 走 0x10000506c 校验
    # v3|ios 授权串；threads>=1 比对全局计数器）。直接跳到 0x1000056d8 创建识别器（此时 x19=config）。
    (0x1000056A4, 0xB4000243, 0x1400000D, "SenseVoice 授权门控 cbz x3 -> b create（跳过 v3 授权校验）"),
]

# 纯 UI 文案替换（去除 Pro 标识；新串须不超原串长度）
STRING_PATCHES = [
    (0x101D021A0, "随身听书 Pro 已激活", "全部功能已解锁", "Pro 标识: 已激活卡片标题"),
    (0x101D02320, "随身听书 Pro", "随身听书", "Pro 标识: 未激活卡片标题"),
    (0x101D01400, "高级音效 · Pro", "高级音效", "Pro 标识: 高级音效标题"),
    (0x101CFD9D0, "Pro 专属 · 场景预设与均衡器", "场景预设与均衡器", "Pro 标识: 高级音效副标题"),
]

ADRP_X16 = lambda delta_pages: (0x90000000 | ((delta_pages & 3) << 29) |
                                (((delta_pages >> 2) & 0x7FFFF) << 5) | 16) & 0xFFFFFFFF
LDR_X16_X16 = lambda off: (0xF9400000 | ((off >> 3) << 10) | (16 << 5) | 16) & 0xFFFFFFFF
BR_X16 = 0xD61F0200


def die(msg):
    print("[patch61] ERROR:", msg)
    sys.exit(1)


class MachO:
    def __init__(self, data):
        self.data = data
        magic, = struct.unpack_from("<I", data, 0)
        if magic != 0xFEEDFACF:
            die("not a 64-bit Mach-O: %#x" % magic)
        ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)
        off = 32
        self.segs = []
        self.sects = []
        for _ in range(ncmds):
            cmd, cmdsize = struct.unpack_from("<II", data, off)
            if cmd == 0x19:  # LC_SEGMENT_64
                name = data[off + 8: off + 24].split(b"\0")[0].decode()
                vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", data, off + 24)
                self.segs.append((name, vmaddr, vmsize, fileoff, filesize))
                nsects, = struct.unpack_from("<I", data, off + 64)
                so = off + 72
                for _ in range(nsects):
                    sn = data[so: so + 16].split(b"\0")[0].decode()
                    addr, size = struct.unpack_from("<QQ", data, so + 32)
                    foff, = struct.unpack_from("<I", data, so + 48)
                    self.sects.append((sn, addr, size, foff))
                    so += 80
            off += cmdsize

    def va2off(self, va):
        for (name, vmaddr, vmsize, fileoff, filesize) in self.segs:
            if vmaddr <= va < vmaddr + filesize:
                return fileoff + (va - vmaddr)
        return None

    def read_u32(self, va):
        o = self.va2off(va)
        if o is None:
            die("VA %#x not inside file-backed segment" % va)
        return struct.unpack_from("<I", self.data, o)[0]

    def write_u32(self, data, va, val):
        o = self.va2off(va)
        if o is None:
            die("VA %#x not inside file-backed segment" % va)
        struct.pack_into("<I", data, o, val & 0xFFFFFFFF)


def patch_binary(path, verify_only=False):
    with open(path, "rb") as f:
        data = bytearray(f.read())
    mo = MachO(bytes(data))

    delta_pages = ((SLOT_VA & ~0xFFF) - (STUB_FUNC & ~0xFFF)) >> 12
    prologue = [
        (STUB_FUNC + 0, 0x6DB923E9, ADRP_X16(delta_pages), "adrp x16, slot page"),
        (STUB_FUNC + 4, 0xA9016FFC, LDR_X16_X16(SLOT_VA & 0xFFF), "ldr x16, [x16, #slot]"),
        (STUB_FUNC + 8, 0xA90267FA, BR_X16, "br x16"),
    ]
    delta_pages2 = ((SLOT2_VA & ~0xFFF) - (MODEL_INIT_FUNC & ~0xFFF)) >> 12
    prologue2 = [
        (MODEL_INIT_FUNC + 0, 0xF81A0FFC, ADRP_X16(delta_pages2), "model hook: adrp x16, slot2 page"),
        (MODEL_INIT_FUNC + 4, 0xA9016BFB, LDR_X16_X16(SLOT2_VA & 0xFFF), "model hook: ldr x16, [x16, #slot2]"),
        (MODEL_INIT_FUNC + 8, 0xA90263F9, BR_X16, "model hook: br x16"),
    ]
    all_patches = list(PATCHES) + prologue + prologue2
    ok = True
    for (va, old, new, desc) in all_patches:
        cur = mo.read_u32(va)
        if cur != old:
            print("[patch61]   !! %#x expect %#010x got %#010x  %s" % (va, old, cur, desc))
            ok = False
    for (va, old, new, desc) in STRING_PATCHES:
        o = mo.va2off(va)
        cur = bytes(data[o:o + len(old.encode("utf-8")) + 1])
        if cur != old.encode("utf-8") + b"\0":
            print("[patch61]   !! %#x string mismatch %r  %s" % (va, cur, desc))
            ok = False
        if len(new.encode("utf-8")) + 1 > len(old.encode("utf-8")) + 1:
            die("string patch too long: " + desc)
    if not ok:
        die("binary patch expectations failed (base ipa mismatch?)")
    if verify_only:
        print("[patch61] verify ok (%d insn + %d strings)" % (len(all_patches), len(STRING_PATCHES)))
        return
    for (va, old, new, desc) in all_patches:
        mo.write_u32(data, va, new)
        print("[patch61] patch %#x: %#010x -> %#010x  (%s)" % (va, old, new, desc))
    for (va, old, new, desc) in STRING_PATCHES:
        o = mo.va2off(va)
        ob = old.encode("utf-8")
        nb = new.encode("utf-8")
        # Swift 常量字符串带显式长度，改短时不能补 NUL（会显示成 �），补空格
        data[o:o + len(ob) + 1] = nb + b" " * (len(ob) - len(nb)) + b"\0"
        print("[patch61] string %#x: %s -> %s  (%s)" % (va, old, new, desc))
    with open(path, "wb") as f:
        f.write(data)


def insert_weak_dylib(binary, dylib_path):
    """等价 insert_dylib --weak：往 Mach-O 头部的加载命令空隙追加 LC_LOAD_WEAK_DYLIB。"""
    buf = bytearray(open(binary, "rb").read())
    magic, = struct.unpack_from("<I", buf, 0)
    if magic != 0xFEEDFACF:
        die("insert_weak_dylib: not 64-bit mach-o")
    ncmds, sizeofcmds = struct.unpack_from("<II", buf, 16)
    hdr_end = 32 + sizeofcmds
    # 找到第一条 section 的文件偏移，确认加载命令区有空隙
    first_sect_off = None
    off = 32
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", buf, off)
        if cmd == 0x19:  # LC_SEGMENT_64
            nsects, = struct.unpack_from("<I", buf, off + 64)
            so = off + 72
            for _ in range(nsects):
                foff, = struct.unpack_from("<I", buf, so + 48)
                if foff and (first_sect_off is None or foff < first_sect_off):
                    first_sect_off = foff
                so += 80
        off += cmdsize
    raw = dylib_path.encode("utf-8") + b"\x00"
    cmdsize = (24 + len(raw) + 7) & ~7
    if first_sect_off is None or hdr_end + cmdsize > first_sect_off:
        die("insert_weak_dylib: no room in load commands area (end=%#x first_sect=%s)" % (hdr_end, first_sect_off))
    if any(buf[hdr_end:hdr_end + cmdsize]):
        die("insert_weak_dylib: padding not zeroed")
    struct.pack_into("<IIIIII", buf, hdr_end, 0x80000018, cmdsize, 24, 2, 0x00010000, 0x00010000)
    buf[hdr_end + 24:hdr_end + 24 + len(raw)] = raw
    struct.pack_into("<II", buf, 16, ncmds + 1, sizeofcmds + cmdsize)
    with open(binary, "wb") as f:
        f.write(buf)
    print("[patch61] inserted LC_LOAD_WEAK_DYLIB %s (cmdsize=%d, ncmds=%d->%d)" % (dylib_path, cmdsize, ncmds, ncmds + 1))


def extract_ipa(ipa, work):
    if os.path.isdir(work):
        shutil.rmtree(work)
    os.makedirs(work)
    with zipfile.ZipFile(ipa) as z:
        z.extractall(work)
    app = os.path.join(work, "Payload", "ssts.app")
    if not os.path.isdir(app):
        die("unexpected ipa layout: " + app)
    return app


def run(cmd, **kw):
    print("[patch61] $", " ".join(cmd))
    r = subprocess.run(cmd, **kw)
    if r.returncode != 0:
        die("command failed (%d): %s" % (r.returncode, " ".join(cmd)))
    return r


def pack_dir(src_root, out_ipa):
    os.makedirs(os.path.dirname(os.path.abspath(out_ipa)), exist_ok=True)
    if os.path.exists(out_ipa):
        os.remove(out_ipa)
    # 模型 240MB 用 store，其余 deflate
    with zipfile.ZipFile(out_ipa, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as z:
        for root, dirs, files in os.walk(src_root):
            dirs.sort()
            files.sort()
            for name in files:
                full = os.path.join(root, name)
                arc = os.path.relpath(full, src_root).replace("\\", "/")
                comp = zipfile.ZIP_STORED if "/ssts.app/Models/" in "/" + arc else zipfile.ZIP_DEFLATED
                zi = zipfile.ZipInfo.from_file(full, arc)
                zi.compress_type = comp
                with open(full, "rb") as f:
                    z.writestr(zi, f.read())


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-ipa", required=True)
    ap.add_argument("--dylib", required=True)
    ap.add_argument("--model-dir", required=True)
    ap.add_argument("--insert-dylib", default="")
    ap.add_argument("--work", required=True)
    ap.add_argument("--out-orig", required=True)
    ap.add_argument("--out-clone", required=True)
    ap.add_argument("--no-insert", action="store_true")
    ap.add_argument("--py-insert", action="store_true", help="用纯 Python 插入 LC_LOAD_WEAK_DYLIB（无需 insert_dylib 二进制）")
    ap.add_argument("--no-codesign", action="store_true")
    ap.add_argument("--just-patch", action="store_true", help="只验证/打补丁主二进制后退出(本地测试)")
    args = ap.parse_args()

    app = extract_ipa(args.base_ipa, args.work)
    binary = os.path.join(app, "ssts")
    print("[patch61] extracted:", app)

    if args.just_patch:
        patch_binary(binary)
        print("[patch61] just-patch done")
        return

    # 1) 注入 dylib
    fw = os.path.join(app, "Frameworks")
    os.makedirs(fw, exist_ok=True)
    shutil.copy2(args.dylib, os.path.join(fw, "libssts61.dylib"))
    if args.py_insert:
        insert_weak_dylib(binary, "@executable_path/Frameworks/libssts61.dylib")
    elif not args.no_insert:
        if not os.path.isfile(args.insert_dylib):
            die("insert_dylib not found: " + args.insert_dylib)
        run([args.insert_dylib, "--inplace", "--weak",
             "@executable_path/Frameworks/libssts61.dylib", binary])
    else:
        print("[patch61] skip insert_dylib")

    # 2) 主二进制补丁
    patch_binary(binary)

    # 3) 塞入识别模型（dylib 启动时拷到 Application Support）
    models_dst = os.path.join(app, "Models")
    os.makedirs(models_dst, exist_ok=True)
    for name, size in [("model.int8.onnx", 239233841), ("tokens.txt", 315894)]:
        src = os.path.join(args.model_dir, name)
        if not os.path.isfile(src) or os.path.getsize(src) != size:
            die("model file missing or size mismatch: %s (%s)" % (src, os.path.getsize(src) if os.path.isfile(src) else "missing"))
        shutil.copy2(src, os.path.join(models_dst, name))
    print("[patch61] model files copied into bundle")

    # 4) 共存版（改包名/显示名）
    wk = os.path.abspath(args.work)
    clone = wk + "_clone"
    if os.path.isdir(clone):
        shutil.rmtree(clone)
    shutil.copytree(wk, clone)
    capp = os.path.join(clone, "Payload", "ssts.app")
    pl = os.path.join(capp, "Info.plist")
    with open(pl, "rb") as f:
        d = plistlib.load(f)
    print("[patch61] clone before:", d.get("CFBundleIdentifier"), d.get("CFBundleDisplayName"))
    d["CFBundleIdentifier"] = "com.wang.ssts.doc"
    d["CFBundleDisplayName"] = "随身听书·文稿"
    d["CFBundleName"] = "sstsdoc"
    with open(pl, "wb") as f:
        plistlib.dump(d, f, fmt=plistlib.FMT_BINARY)

    # 5) ad-hoc 签名（仅 mac）
    if not args.no_codesign:
        for root in (wk, clone):
            a = os.path.join(root, "Payload", "ssts.app")
            run(["codesign", "-f", "-s", "-", os.path.join(a, "Frameworks", "libssts61.dylib")])
            run(["codesign", "-f", "-s", "-", a])

    # 6) 打包
    pack_dir(wk, args.out_orig)
    pack_dir(clone, args.out_clone)
    print("[patch61] done:")
    for p in (args.out_orig, args.out_clone):
        print("   ", p, os.path.getsize(p))


if __name__ == "__main__":
    main()

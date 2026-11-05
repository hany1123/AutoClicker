# -*- coding: utf-8 -*-
"""逆向原版 dylib v2：修正 indirect symbol 解析"""
import struct, sys, io, bisect
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding='utf-8', errors='replace')
from capstone import *

PATH = r"C:\Users\hany\OneDrive\桌面\老贝贝连点器v5.0真正式版.dylib"
data = open(PATH, 'rb').read()

ncmds = struct.unpack_from('<I', data, 16)[0]
off = 32
segs = {}
sections = []   # (segname, sectname, addr, size, offset, reserved1)
syms = []
indirectsymoff = nindirectsyms = 0
for _ in range(ncmds):
    cmd, size = struct.unpack_from('<II', data, off)
    if cmd == 0x19:
        name = data[off+8:off+24].split(b'\0')[0].decode()
        vmaddr, vmsize, fileoff, filesize = struct.unpack_from('<QQQQ', data, off+24)
        segs[name] = (vmaddr, vmsize, fileoff, filesize)
        nsects = struct.unpack_from('<I', data, off+64)[0]
        so = off + 72
        for i in range(nsects):
            sname = data[so:so+16].split(b'\0')[0].decode(errors='replace')
            sseg  = data[so+16:so+32].split(b'\0')[0].decode(errors='replace')
            addr, sz = struct.unpack_from('<QQ', data, so+32)
            offset = struct.unpack_from('<I', data, so+48)[0]
            flags = struct.unpack_from('<I', data, so+64)[0]
            reserved1 = struct.unpack_from('<I', data, so+68)[0]
            sections.append((sseg, sname, addr, sz, offset, reserved1))
            so += 80
    elif cmd == 0x2:
        symoff, nsyms, stroff, strsize = struct.unpack_from('<IIII', data, off+8)
        for i in range(nsyms):
            o = symoff + i * 16
            n_strx, n_type, n_sect, n_desc, n_value = struct.unpack_from('<IBBHQ', data, o)
            end = data.index(b'\0', stroff + n_strx)
            syms.append((data[stroff+n_strx:end].decode(errors='replace'), n_value, n_type))
    elif cmd == 0xb:
        indirectsymoff, nindirectsyms = struct.unpack_from('<II', data, off+56)

def isym(idx):
    if indirectsymoff and idx < nindirectsyms:
        return struct.unpack_from('<I', data, indirectsymoff + idx*4)[0]
    return 0xFFFFFFFF

# stub/la_symbol_ptr -> 符号名
stub_map = {}
for sseg, sname, addr, sz, offset, reserved1 in sections:
    if sname == '__stubs':
        n = sz // 12
        for i in range(n):
            si = isym(reserved1 + i)
            if si != 0xFFFFFFFF and si < len(syms):
                stub_map[addr + i*12] = syms[si][0].lstrip('_')
    elif sname == '__la_symbol_ptr':
        n = sz // 8
        for i in range(n):
            si = isym(reserved1 + i)
            if si != 0xFFFFFFFF and si < len(syms):
                stub_map[addr + i*8] = syms[si][0].lstrip('_')

print("stub 总数:", len(stub_map))
hid_stubs = {a: n for a, n in stub_map.items() if 'HID' in n or 'BackBoard' in n or 'BKSHID' in n}
print("HID/BKS 相关 stub:")
for a, n in sorted(hid_stubs.items()):
    print("  0x%x  %s" % (a, n))

# 函数符号
text = next(s for s in sections if s[1] == '__text')
funcs = sorted(set(v for n, v, t in syms if v and (t & 0x0e) == 0x0e and text[2] <= v < text[2]+text[3]))

def addr2off(addr):
    for sseg, sname, a, sz, offset, r1 in sections:
        if a <= addr < a + sz:
            return offset + (addr - a)
    for name, (vmaddr, vmsize, fileoff, filesize) in segs.items():
        if vmaddr <= addr < vmaddr + vmsize:
            f = fileoff + (addr - vmaddr)
            if f < len(data): return f
    return None

md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)
toff = addr2off(text[2])
code = data[toff:toff + text[3]]

calls = {}
cur = funcs[0] if funcs else text[2]
for ins in md.disasm(code, text[2]):
    i = bisect.bisect_left(funcs, ins.address)
    if i < len(funcs) and funcs[i] == ins.address:
        cur = ins.address
    if ins.mnemonic in ('bl', 'b'):
        try:
            t = int(ins.op_str.replace('#', ''), 16)
        except Exception:
            continue
        if t in stub_map:
            calls.setdefault(cur, set()).add(stub_map[t])

KEY = ('IOHIDEventCreate', 'IOHIDEventSystem', 'BKSHIDEventSet', 'EnqueueHID', 'sendEvent', 'AppendEvent', 'SetSenderID')
interesting = {}
for f, names in calls.items():
    hits = {n for n in names if any(k.lower() in n.lower() for k in KEY)}
    if hits: interesting[f] = (hits, names)

print("\n=== 调用触摸相关 API 的函数 ===")
for f in sorted(interesting):
    hits, _ = interesting[f]
    print("函数 0x%x -> %s" % (f, sorted(hits)))

def dump_func(start, max_ins=500):
    i = bisect.bisect_left(funcs, start)
    end = funcs[i+1] if i+1 < len(funcs) else text[2] + text[3]
    o = addr2off(start)
    out = []
    for ins in md.disasm(data[o:o + (end - start)], start):
        out.append("%08x  %-8s %s" % (ins.address, ins.mnemonic, ins.op_str))
        if len(out) >= max_ins: break
    return out

for f in sorted(interesting):
    hits, _ = interesting[f]
    if any('Create' in h or 'Dispatch' in h or 'Enqueue' in h for h in hits):
        print("\n========== 函数 0x%x ==========" % f)
        for line in dump_func(f):
            print(line)

# -*- coding: utf-8 -*-
"""逆向原版 dylib v3：stub(la_symbol_ptr) -> 符号名 + 触摸注入调用链"""
import sys, io, bisect
sys.stdout = io.TextIOWrapper(sys.stdout.buffer, encoding='utf-8', errors='replace')
import lief
from capstone import *

PATH = r"E:\workbuddy\2026-11-05-11-45-21\LBB5AutoClicker\analyze\orig.dylib"
binary = lief.MachO.parse(PATH).at(0)

text = binary.get_section('__text')
text_addr = text.virtual_address
text_data = bytes(text.content)

# la_symbol_ptr -> 符号名
la_map = {}
for s in binary.sections:
    if str(s.type) == 'TYPE.LAZY_SYMBOL_POINTERS':
        lo, hi = s.virtual_address, s.virtual_address + s.size
        for x in binary.bindings:
            if lo <= x.address < hi and x.symbol:
                la_map[x.address] = x.symbol.name.lstrip('_')

md = Cs(CS_ARCH_ARM64, CS_MODE_LITTLE_ENDIAN)

# 解析 __stubs：每条 16 字节 = nop; ldr x16, #la_addr; br x16
stub_map = {}
for s in binary.sections:
    if str(s.type) == 'TYPE.SYMBOL_STUBS':
        base, size = s.virtual_address, s.size
        raw = bytes(binary.get_content_from_virtual_address(base, size))
        for i in range(0, size, 16):
            ins_list = list(md.disasm(raw[i:i+16], base + i))
            if len(ins_list) < 3: continue
            ldr = next((x for x in ins_list if x.mnemonic == 'ldr' and x.op_str.startswith('#')), None)
            if not ldr: continue
            try:
                la_addr = int(ldr.op_str.lstrip('#'), 16)
            except Exception:
                continue
            if la_addr in la_map:
                stub_map[base + i] = la_map[la_addr]

print("la 指针:", len(la_map), " stub 映射:", len(stub_map))
hid = {a: n for a, n in sorted(stub_map.items()) if 'HID' in n or 'BackBoard' in n or 'BKSHID' in n}
print("HID/BackBoard stub:")
for a, n in hid.items():
    print("  0x%x  %s" % (a, n))

func_syms = sorted(set(s.value for s in binary.symbols
                       if s.value and text_addr <= s.value < text_addr + text.size))

calls = {}
cur = func_syms[0] if func_syms else text_addr
for ins in md.disasm(text_data, text_addr):
    i = bisect.bisect_left(func_syms, ins.address)
    if i < len(func_syms) and func_syms[i] == ins.address:
        cur = ins.address
    if ins.mnemonic in ('bl', 'b'):
        try:
            t = int(ins.op_str.replace('#', ''), 16)
        except Exception:
            continue
        if t in stub_map:
            calls.setdefault(cur, set()).add(stub_map[t])

KEY = ('IOHIDEventCreate', 'IOHIDEventSystem', 'BKSHIDEventSet', 'EnqueueHID',
       'sendEvent', 'AppendEvent', 'SetSenderID', 'UITouch', 'UIEvent', 'IOHIDDigitizer')
interesting = {}
for f, names in calls.items():
    hits = {n for n in names if any(k.lower() in n.lower() for k in KEY)}
    if hits: interesting[f] = (hits, names)

print("\n=== 调用触摸相关 API 的函数 ===")
for f in sorted(interesting):
    hits, _ = interesting[f]
    print("函数 0x%x -> %s" % (f, sorted(hits)))

def dump_func(start, max_ins=800):
    i = bisect.bisect_left(func_syms, start)
    end = func_syms[i+1] if i+1 < len(func_syms) else text_addr + text.size
    out = []
    for ins in md.disasm(text_data[start-text_addr: end-text_addr], start):
        out.append("%08x  %-8s %s" % (ins.address, ins.mnemonic, ins.op_str))
        if len(out) >= max_ins: break
    return out

for f in sorted(interesting):
    hits, _ = interesting[f]
    if any(('Create' in h) or ('Dispatch' in h) or ('Enqueue' in h) or ('SetDigitizer' in h) for h in hits):
        print("\n========== 函数 0x%x ==========" % f)
        for line in dump_func(f):
            print(line)

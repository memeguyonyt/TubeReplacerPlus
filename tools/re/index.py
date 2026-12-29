# full annotated disassembly of the arm64 slice, with function labels (ObjC methods, symbols, logos hooks)
import sys; sys.path.insert(0, '/home/claude/re')
from macho import Bin
import capstone, re
b = Bin(sys.argv[1]); out = open(sys.argv[2], 'w')
labels = dict((a, n) for a, n in b.syms.items())
for c in b.classes():
    for s, i, t in c['imethods']: labels[i] = '-[%s %s]' % (c['name'], s)
    for s, i, t in c['cmethods']: labels[i] = '+[%s %s]' % (c['name'], s)
va, sz, code = b.sec('__text')
# function starts from LC_FUNCTION_STARTS
try:
    for a in b.b.function_starts.functions:
        a = a + b.b.imagebase if a < b.b.imagebase else a
        if a not in labels: labels[a] = 'sub_%x' % a
except Exception as e: print('fs', e)
md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM); md.skipdata = True
regs = {}
for ins in md.disasm(code, va):
    a = ins.address
    if a in labels: out.write('\n==== %s @%x\n' % (labels[a], a)); regs = {}
    ops = ins.op_str; n = ''
    try:
        if ins.mnemonic == 'adrp':
            r, v = ops.split(', #'); regs[r] = int(v, 0)
        elif ins.mnemonic == 'add':
            m = re.match(r'(x\d+), (x\d+), #(0x[0-9a-f]+|\d+)$', ops)
            if m and m.group(2) in regs:
                v = regs[m.group(2)] + int(m.group(3), 0); regs[m.group(1)] = v; n = b.note(v) or ''
        elif ins.mnemonic.startswith('ldr'):
            m = re.match(r'(x\d+|w\d+), \[(x\d+), #(0x[0-9a-f]+|\d+)\]$', ops)
            if m and m.group(2) in regs: n = b.note(regs[m.group(2)] + int(m.group(3), 0)) or ''
            m2 = re.match(r'(x\d+|w\d+), #(0x[0-9a-f]+)$', ops)
            if m2: n = b.note(int(m2.group(2), 16)) or ''
        elif ins.mnemonic == 'adr':
            n = b.note(int(ops.split('#')[1], 16)) or ''
        elif ins.mnemonic in ('bl', 'b') and ops.startswith('#'):
            t = int(ops[1:], 0); n = labels.get(t) or b.stubname(t) or ''
    except Exception: pass
    out.write('%x: %s %s%s\n' % (a, ins.mnemonic, ops, ('  ; ' + n) if n else ''))

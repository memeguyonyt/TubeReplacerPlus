# arm64 Mach-O helper: classes/methods, function disassembly with selector / string / class notes
import sys, struct, lief, capstone, re
lief.logging.disable()
class Bin:
    def __init__(self, path, arch='arm64'):
        fat = lief.MachO.parse(path)
        self.b = None
        want = lief.MachO.Header.CPU_TYPE.ARM64 if arch == 'arm64' else lief.MachO.Header.CPU_TYPE.ARM
        for i in range(fat.size):
            x = fat.at(i)
            if x.header.cpu_type == want and (arch != 'armv7' or x.header.cpu_subtype == 9): self.b = x
        assert self.b, 'no ' + arch
        self.secs = [(s.virtual_address, s.size, bytes(s.content), s.name, s.segment_name) for s in self.b.sections]
        self.base = 0
        self.syms = {}
        for s in self.b.symbols:
            if s.value: self.syms[s.value] = s.name
        # chained fixups / rebases: lief resolves pointer values via relocations? read raw and strip high bits
        self.binds = {}
        try:
            for bi in self.b.bindings:
                if bi.symbol: self.binds[bi.address] = bi.symbol.name
        except Exception: pass
    def sec(self, name):
        for va, sz, c, n, sg in self.secs:
            if n == name: return va, sz, c
        return None
    def read(self, a, n):
        for va, sz, c, nm, sg in self.secs:
            if va <= a < va + sz and len(c) >= (a - va) + n: return c[a - va:a - va + n]
        return None
    def u64(self, a):
        d = self.read(a, 8)
        if d is None: return None
        v = struct.unpack('<Q', d)[0]
        # chained fixup rebase: low 36 bits target (arm64e not used); plain rebase leaves full value
        if v >> 48: v &= 0xfffffffff
        return v
    def u32(self, a):
        d = self.read(a, 4); return struct.unpack('<I', d)[0] if d else None
    def cstr(self, a):
        for va, sz, c, nm, sg in self.secs:
            if va <= a < va + sz:
                o = a - va; e = c.find(b'\0', o)
                if e < 0: return None
                s = c[o:e]
                try: return s.decode('utf-8')
                except: return None
        return None
    def secname(self, a):
        for va, sz, c, nm, sg in self.secs:
            if va <= a < va + sz: return nm
        return None
    def classes(self):
        out = []
        cl = self.sec('__objc_classlist')
        if not cl: return out
        va, sz, c = cl
        for i in range(0, sz, 8):
            ca = self.u64(va + i)
            out.append(self.cls(ca))
        return out
    def cls(self, ca):
        isa = self.u64(ca); sup = self.u64(ca + 8)
        ro = self.u64(ca + 32) & ~7
        name = self.cstr(self.u64(ro + 24))
        meths = self.methods(self.u64(ro + 32))
        meta = []
        if isa:
            mro = self.u64(isa + 32) & ~7
            meta = self.methods(self.u64(mro + 32))
        supn = self.binds.get(ca + 8) or (self.cstr(self.u64((self.u64(sup + 32) & ~7) + 24)) if sup else None)
        return {'name': name, 'addr': ca, 'super': supn, 'imethods': meths, 'cmethods': meta}
    def methods(self, ml):
        out = []
        if not ml: return out
        ent, cnt = struct.unpack('<II', self.read(ml, 8))
        es = ent & 0xfffc; rel = ent & 0x80000000
        for i in range(cnt):
            a = ml + 8 + i * es
            if rel:
                no, to, io = struct.unpack('<iii', self.read(a, 12))
                selref = a + no
                sel = self.cstr(self.u64(selref))
                imp = a + 8 + io
                types = self.cstr(a + 4 + to)
            else:
                sel = self.cstr(self.u64(a)); types = self.cstr(self.u64(a + 8)); imp = self.u64(a + 16)
            out.append((sel, imp, types))
        return out
    def note(self, v):
        s = self.secname(v)
        if s == '__objc_selrefs': return 'sel:' + str(self.cstr(self.u64(v)))
        if s in ('__cstring', '__objc_methname', '__objc_classname', '__const', '__oslogstring'):
            t = self.cstr(v)
            if t is not None and len(t) < 300: return repr(t)
        if s == '__cfstring':
            return '@' + repr(self.cstr(self.u64(v + 16)))
        if s == '__objc_classrefs':
            if v in self.binds: return 'class:' + self.binds[v]
            ca = self.u64(v)
            try: return 'class:' + self.cls(ca)['name']
            except Exception: return 'classref'
        if s in ('__got', '__la_symbol_ptr', '__auth_got'):
            return 'got:' + self.binds.get(v, hex(v))
        if v in self.syms: return self.syms[v]
        if s: return s + ':' + hex(v)
        return None
    def stubname(self, a):
        os_ = self.sec('__objc_stubs')
        if os_ and os_[0] <= a < os_[0] + os_[1]:
            md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
            ins = list(md.disasm(self.read(a, 8), a))
            try:
                pg = int(ins[0].op_str.split('#')[1], 0); off = int(ins[1].op_str.split('#')[1].rstrip(']!'), 0)
                return '[msg ' + str(self.cstr(self.u64(pg + off))) + ']'
            except Exception: return 'objc_stub'
        st = self.sec('__stubs')
        if st and st[0] <= a < st[0] + st[1]:
            # stub: adrp x16, ldr x16,[x16,#off]
            d = self.read(a, 8)
            md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
            ins = list(md.disasm(d, a))
            try:
                pg = int(ins[0].op_str.split('#')[1], 0)
                off = int(ins[1].op_str.split('#')[1].rstrip(']!'), 0)
                return self.binds.get(pg + off, 'stub@%x' % (pg + off))
            except Exception:
                return 'stub'

        return self.syms.get(a)
    def dis(self, start, end=None, maxn=4000):
        md = capstone.Cs(capstone.CS_ARCH_ARM64, capstone.CS_MODE_ARM)
        code = self.read(start, (end - start) if end else 4 * maxn)
        regs = {}
        lines = []
        for ins in md.disasm(code, start):
            n = ''
            ops = ins.op_str
            if ins.mnemonic == 'adrp':
                r, v = ops.split(', #'); regs[r] = int(v, 0)
            elif ins.mnemonic == 'add' and re.match(r'(x\d+), (x\d+), #(0x[0-9a-f]+|\d+)$', ops):
                m = re.match(r'(x\d+), (x\d+), #(0x[0-9a-f]+|\d+)$', ops)
                if m.group(2) in regs:
                    v = regs[m.group(2)] + int(m.group(3), 0); regs[m.group(1)] = v
                    n = self.note(v) or ''
            elif ins.mnemonic.startswith('ldr') and re.match(r'(x\d+|w\d+), \[(x\d+), #(0x[0-9a-f]+|\d+)\]$', ops):
                m = re.match(r'(x\d+|w\d+), \[(x\d+), #(0x[0-9a-f]+|\d+)\]$', ops)
                if m.group(2) in regs:
                    v = regs[m.group(2)] + int(m.group(3), 0)
                    n = self.note(v) or ''
            elif ins.mnemonic in ('bl', 'b') and ops.startswith('#'):
                t = int(ops[1:], 0); n = self.stubname(t) or self.syms.get(t) or ''
            elif ins.mnemonic.startswith('ldr') and re.match(r'(x\d+|w\d+), #(0x[0-9a-f]+)$', ops):
                n = self.note(int(ops.split('#')[1], 16)) or ''
            elif ins.mnemonic == 'adr':
                r, v = ops.split(', #'); n = self.note(int(v, 0)) or ''
            lines.append('%x: %-8s %s%s' % (ins.address, ins.mnemonic, ops, ('   ; ' + n) if n else ''))
            if end is None and ins.mnemonic == 'ret': break
        return lines
if __name__ == '__main__':
    b = Bin(sys.argv[1])
    cmd = sys.argv[2]
    if cmd == 'classes':
        for c in b.classes():
            print('@interface %s : %s' % (c['name'], c['super']))
            for s, i, t in c['cmethods']: print('  + %s  %x  %s' % (s, i, t))
            for s, i, t in c['imethods']: print('  - %s  %x  %s' % (s, i, t))
    elif cmd == 'dis':
        a = int(sys.argv[3], 16); e = int(sys.argv[4], 16) if len(sys.argv) > 4 else None
        print('\n'.join(b.dis(a, e)))

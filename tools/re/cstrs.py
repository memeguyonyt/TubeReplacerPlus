import sys; sys.path.insert(0,'/home/claude/re')
from macho import Bin
b=Bin(sys.argv[1], sys.argv[2] if len(sys.argv)>2 else 'arm64'); out=set()
for va,sz,c,n,sg in b.secs:
    if n in ('__cstring','__objc_methname','__objc_classname','__oslogstring','__ustring'):
        for s in c.split(b'\0'):
            try: t=s.decode('utf-8')
            except: continue
            if len(t)>=3: out.add(t.replace('\n','\\n'))
for t in sorted(out): print(t)

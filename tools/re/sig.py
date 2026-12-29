import sys, re, collections
def funcs(path):
    fs=collections.OrderedDict(); cur=None
    for l in open(path):
        if l.startswith('===='):
            cur=l.strip()[5:]; fs[cur]=[]
        elif cur and '; ' in l:
            n=l.split('; ',1)[1].strip()
            if n.startswith(("@'",'@"',"'",'"','sel:','class:')) and 'stub' not in n: fs[cur].append(n)
    return fs
a=funcs(sys.argv[1]); b=funcs(sys.argv[2])
def key(v): return frozenset(v)
bk=collections.Counter(key(v) for v in b.values() if v)
bstr=set(); [bstr.update(v) for v in b.values()]
out=[]
for f,v in a.items():
    if not v: continue
    if key(v) in bk: continue
    newstr=[s for s in set(v) if s not in bstr]
    if not newstr: continue
    out.append((f,len(v),sorted(newstr)))
for f,n,ns in out:
    print('%s  refs=%d new=%d :: %s'%(f,n,len(ns),' | '.join(ns)[:400]))

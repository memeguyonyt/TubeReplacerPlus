import sys
lo,hi=int(sys.argv[2],16),int(sys.argv[3],16)
cur=None; refs=[]; calls=[]
def flush():
    if cur: print(cur, '\n    ', ' | '.join(dict.fromkeys(refs))[:700], '\n     calls:', ' '.join(dict.fromkeys(calls))[:300])
for l in open(sys.argv[1]):
    if l.startswith('===='):
        flush()
        a=int(l.rsplit('@',1)[1],16)
        cur = l.strip()[5:] if lo<=a<hi else None; refs=[]; calls=[]
    elif cur and '; ' in l:
        n=l.split('; ',1)[1].strip()
        if n.startswith(("@'",'@"','sel:')) : refs.append(n[:120])
        elif n.startswith(('sub_','_TR','_TX','-[','+[')) and (' bl ' in l or ': bl' in l or ': b ' in l): calls.append(n)
flush()

#!/usr/bin/env python3
"""Lane cache bucket (set/way) usage per run, from the per-set tables cfsets_<tag>.txt the lane TB writes in each sim dir.

Usage: python3 cache_buckets.py <result dir>      (e.g. 20261204_1355_rob16)

One row per saturated Profile-2 run and per Profile-3 run (unloaded P2 runs skipped). Columns:
  sets        touched sets / sets in the cache
  lines/cap   distinct lines looked up in the window (sum of tags per set) / cache lines (sets x ways)
  peak/mean   lookups of the busiest set / mean lookups per set;  cv = std/mean of lookups per set
  tgmx        most distinct tags in one set;  sets>W = sets with more distinct tags than ways (overfull)
  waysU       mean distinct ways looked up per touched set;  way share % = lookups per way, cache-wide
  miss        lookup misses (includes the packet writer's invalidation lookups on uncached lines)
  %miss in sets>W   share of the misses that fall in overfull sets (capacity/conflict)
Works for direct-mapped runs too (no lk_w* columns: 1 way).
"""
import glob, re, statistics as st, sys
def load(run):
    rows=[]
    for f in sorted(glob.glob(f"{run}/sim/*/cfsets_*.txt")):
        tag=re.search(r"cfsets_(.*)\.txt",f).group(1); d=dict(re.findall(r"(\w+)=(\S+)",tag))
        sim=f.split("/")[-2]; prof="p3" if "_p3_" in sim else "p2"
        if prof=="p2" and "_unl" in sim: continue
        hdr=open(f).readline(); W=int(re.search(r"(\d+) ways",hdr).group(1)) if "ways" in hdr else 1
        S=[]
        for ln in open(f):
            if ln.startswith("#"): continue
            v=ln.split(); s,i,dd,pw,m=map(int,v[:5]); ways=list(map(int,v[5:5+W])) if W>1 else []
            nt=int(v[5+W] if W>1 else v[5]); S.append((i+dd+pw,m,ways,nt))
        nset=len(S); lk=[x[0] for x in S]; tot=sum(lk); tch=[x for x in S if x[0]]
        if not tot: continue
        mean=tot/nset; lines=sum(x[3] for x in S)
        wu=[sum(1 for w in x[2] if w) for x in tch] if W>1 else [1]*len(tch)
        over=sum(1 for x in tch if x[3]>W)   # sets whose working set exceeds the ways
        miss=sum(x[1] for x in S); miss_over=sum(x[1] for x in tch if x[3]>W)
        # per-way share of lookups across the whole cache
        wtot=[sum(x[2][w] for x in S) for w in range(W)] if W>1 else [tot]
        rows.append(dict(prof=prof,m=d["m"],L=int(d["L"]),sz=int(d["sz"]),lat=d["lat"],ec=d["EC"],W=W,nset=nset,touched=len(tch),
            lines=lines,cap=nset*W,peak=max(lk)/mean,cv=st.pstdev(lk)/mean,tagsmax=max(x[3] for x in S),over=over,
            wu=sum(wu)/len(wu),wshare="/".join(f"{100*w/tot:.0f}" for w in wtot),miss=miss,missover=(100*miss_over/miss if miss else 0),tot=tot))
    return rows
run=sys.argv[1]; R=load(run)
print(f"{'pr':3}{'m':>2}{'L':>5}{'sz':>6}{'lat':>4}{'EC':>3} {'sets':>9} {'lines/cap':>10} {'peak/mean':>9} {'cv':>5} {'tgmx':>4} {'sets>W':>6} {'waysU':>5} {'way share %':>13} {'miss':>6} {'%miss in sets>W':>15}")
for r in sorted(R,key=lambda r:(r['prof'],r['m'],r['L'],r['sz'],r['lat'],r['ec'])):
    print(f"{r['prof']:3}{r['m']:>2}{r['L']:>5}{r['sz']:>6}{r['lat']:>4}{r['ec']:>3} {r['touched']:>4}/{r['nset']:<4} {r['lines']:>4}/{r['cap']:<5} {r['peak']:>9.2f} {r['cv']:>5.2f} {r['tagsmax']:>4} {r['over']:>6} {r['wu']:>5.2f} {r['wshare']:>13} {r['miss']:>6} {r['missover']:>15.0f}")

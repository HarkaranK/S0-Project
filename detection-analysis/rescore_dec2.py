import os, sys
import pandas as pd, numpy as np
from scipy import stats
# usage: python3 rescore_dec2.py <Dataset folder with data/, labels/, raw/srum_output/>
D=os.path.join(sys.argv[1] if len(sys.argv)>1 else 'Dataset','')
OUT=os.path.dirname(os.path.abspath(__file__))
r=pd.read_csv(D+'data/arui_rows.csv',parse_dates=['ts'])
r=r[r.episode_id.notna()&~r.clock_ambiguous].copy()
a=pd.read_csv(D+'raw/srum_output/20261103051759_SrumECmd_AppTimelineProvider_Output.csv',parse_dates=['Timestamp','EndTime'])
seg=pd.read_csv(D+'labels/segments.csv',parse_dates=['start_utc','end_utc'])
pool=r[r.baseline_pool]; att=r[r.in_contamination_window & r.episode_usable]
lab=pd.concat([pool.assign(y=0),att.assign(y=1)])
B=lab.groupby('ts').agg(y=('y','max'),h=('hours_since_prev_flush','first'),ep=('episode_id','first')).reset_index()
B['t0']=B.ts-pd.to_timedelta(B.h,unit='h')
r['lc']=np.log10(r.cycles_total+1); pool=r[r.baseline_pool]
# --- A. SRUM per-process robust z, leave-one-batch-out (same as original, reproduced) + normalised variant
def maxz(t,norm=False):
    ref=pool[pool.ts!=t]; cur=r[r.ts==t]
    f=(lambda d:d.lc-np.log10(d.hours_since_prev_flush.clip(lower=0.25))) if norm else (lambda d:d.lc)
    ref=ref.assign(v=f(ref)); cur=cur.assign(v=f(cur))
    g=ref.groupby('proc_key').v.agg(['median','count',lambda s:(s-s.median()).abs().median()]); g.columns=['med','n','mad']
    z=cur.merge(g,left_on='proc_key',right_index=True); z=z[z.n>=5]
    z['z']=(z.v-z.med)/(1.4826*z.mad.clip(lower=0.15))
    return z.z.max(), (z.z>3).sum()
for norm in (False,True):
    res=[maxz(t,norm) for t in B.ts]; B['maxz_n%d'%norm]=[x[0] for x in res]; B['nz3_n%d'%norm]=[x[1] for x in res]
# --- B. App Timeline features per batch (only batches fully inside timeline coverage)
tmin=a.Timestamp.min()
def inseg(ts): return ((seg.start_utc<=ts)&(seg.end_utc>=ts)).any()
a['is_ps']=a.ExeInfo.str.lower().eq('powershell.exe'); a['in_s0']=a.Timestamp.apply(inseg)
feats=[]
for _,b in B.iterrows():
    x=a[(a.Timestamp>b.t0)&(a.Timestamp<=b.ts)]
    ps=x[x.is_ps]
    feats.append(dict(tl_rows=len(x),tl_ticks=x.Timestamp.nunique(),tl_nproc=x.ExeInfo.nunique(),
        tl_ps_n=len(ps),tl_ps_ticks=ps.Timestamp.nunique(),tl_ps_ms=ps.DurationMs.sum(),tl_ps_s0_n=int(ps.in_s0.sum()),
        tl_short_ps=int((ps.DurationMs<120000).sum())))
B=pd.concat([B,pd.DataFrame(feats)],axis=1)
B.to_csv(os.path.join(OUT,'batch_scores_dec2.csv'),index=False)
def auc(s,y):
    rk=pd.Series(s).rank().values;y=np.asarray(y);n1=y.sum();n0=len(y)-n1
    return (rk[y==1].sum()-n1*(n1+1)/2)/(n1*n0)
def cp(k,n,al=0.05):
    lo=0 if k==0 else stats.beta.ppf(al/2,k,n-k+1); hi=1 if k==n else stats.beta.ppf(1-al/2,k+1,n-k); return lo,hi
rng=np.random.default_rng(1)
def evaluate(d,cols,title):
    print('\n==',title,' n_attack=%d n_base=%d'%(d.y.sum(),(1-d.y).sum()))
    for c in cols:
        dd=d.dropna(subset=[c]); y=dd.y.values; s=dd[c].values
        A=auc(s,y)
        perm=[auc(s,rng.permutation(y)) for _ in range(5000)]; p=(np.sum(np.array(perm)>=A)+1)/5001
        thr=np.quantile(s[y==0],0.9); k=int((s[y==1]>thr).sum()); n=int(y.sum()); fp=int((s[y==0]>thr).sum()); n0=int((y==0).sum())
        lo,hi=cp(k,n)
        print(f'{c:14s} AUC={A:.2f} perm_p={p:.3f} | thr=p90(base)={thr:.3g} recall={k}/{n} ({k/n:.0%}, CP95 {lo:.0%}-{hi:.0%}) FP={fp}/{n0}')
cols0=['maxz_n0','nz3_n0','maxz_n1','nz3_n1']
evaluate(B,cols0,'SRUM per-process scoring, all batches')
W=B[B.t0>=tmin]
evaluate(W,cols0+['tl_rows','tl_ticks','tl_nproc','tl_ps_n','tl_ps_ticks','tl_ps_ms','tl_ps_s0_n','tl_short_ps'],'Within App Timeline coverage (Oct 27 10:12 onward)')
print(W[['ts','y','tl_ticks','tl_ps_n','tl_ps_ms','tl_short_ps','maxz_n0']].to_string())

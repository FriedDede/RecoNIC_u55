#!/usr/bin/env python3
"""plot_profile.py: parse the PROF lines of the profiling runs into one CSV and plot them.

usage: plot_profile.py OUTDIR      (OUTDIR = the run_profile.sh output directory; reads OUTDIR/logs/*.simulate.log + *.meta)
writes OUTDIR/profile.csv, summary.txt and PNG + SVG plots (light and *_dark variants):
  throughput_gbps, throughput_mpps   whole design and each subcomponent, sustained rate (solid) and busy-limited ceiling (dashed), vs packet size
  latency_e2e                        end-to-end latency avg / p99 (ns and cycles), unloaded (one packet in flight) and saturated
  latency_stages_ns / _cycles        stacked per-stage latency (avg) with the end-to-end p99 marked
  ce_cycles                          CE core cycles per packet by cause (Profile 2)
  p3_cycles, p3_refills              Profile 3: CE cycles per packet by cause, D$ refills by class/reason, per FLUSH_MODE and EC
Cycles are 4 ns (axis clock; the CE core clock is also 250 MHz in this flow).
"""
import glob
import math
import os
import re
import sys

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import pandas as pd  # noqa: E402

CYC_NS = 4.0
NUM = r"[-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?"

# ------------------------------------------------------------------ colors: one fixed hue per component (dataviz default palette, slot order)
COMP = ["design", "ce", "pw", "cache", "hbm", "pr", "tx", "router"]
COMP_LABEL = {"design": "whole design (RX in -> TX out)", "ce": "CE loop (VexRiscv)", "pw": "dm_control / packet writer",
              "cache": "lane cache (cache_filter)", "hbm": "HBM channel (hbm_mux master)", "pr": "packet_reader",
              "tx": "TX path", "router": "rx_router"}
THEMES = {
    "light": dict(surface="#ffffff", text="#191919", text2="#666666", grid="#e6e6e6",
                  col=dict(design="#257de0", ce="#f47230", pw="#00b894", cache="#f2a600", hbm="#ee7fac", pr="#008a17", tx="#6a4ce2", router="#ec4647")),
    "dark": dict(surface="#191919", text="#efefef", text2="#9c9c9c", grid="#333333",
                 col=dict(design="#338ced", ce="#e76624", pw="#00a888", cache="#d28e05", hbm="#e24d8b", pr="#0aac23", tx="#9887ef", router="#eb6263")),
}
LMARK = {64: "o", 128: "s", 256: "D"}
CLS_ORDER = [("ret", "retire (compute)", "design"), ("rdhaz", "load waits for older store B", "ce"), ("dunc", "uncached desc read", "pw"),
             ("dref", "D$ refill", "cache"), ("iref", "I$ refill", "hbm"), ("other", "flush walk / store / fence / other", "pr")]


def theme_rc(t):
    th = THEMES[t]
    plt.rcParams.update({"figure.facecolor": th["surface"], "axes.facecolor": th["surface"], "savefig.facecolor": th["surface"],
                         "axes.edgecolor": th["grid"], "axes.labelcolor": th["text"], "text.color": th["text"], "xtick.color": th["text2"],
                         "ytick.color": th["text2"], "grid.color": th["grid"], "axes.grid": True, "grid.linewidth": 0.6,
                         "axes.spines.top": False, "axes.spines.right": False, "font.size": 9, "legend.frameon": False,
                         "axes.titlesize": 10, "axes.titleweight": "bold"})
    return th


# ------------------------------------------------------------------ parsing
def kv(s):
    return {k: float(v) for k, v in re.findall(r"(\w+)=(" + NUM + r")", s)}


def parse_log(path):
    r = {}
    for line in open(path, errors="ignore"):
        line = line.lstrip("# ").rstrip("\n")
        if line.startswith("PROF cfg:"):
            for k, v in re.findall(r"(\w+)=(\S+)", line):
                r["cfg_" + k] = v
            continue
        m = re.match(r"PROF\[[^\]]*\] (\w+): (.*)", line)
        if not m:
            continue
        g, body = m.groups()
        body = re.sub(r"\([^()]*\)\s*$", "", body)  # trailing explanation
        if g == "cfchk":
            mm = re.match(r"owner=\s*(\w+) rw=(\w+) hit=(\S+) miss_clean=(\S+) miss_dirty=(\S+)", body)
            if mm:
                o, rw, h, mc, md = mm.groups()
                r[f"cfchk_{o}_{rw}_hit"], r[f"cfchk_{o}_{rw}_missc"], r[f"cfchk_{o}_{rw}_missd"] = float(h), float(mc), float(md)
        elif g == "prhist":
            vals = [float(x) for x in body.split()]
            tot = sum(vals) or 1.0
            r["pr_idle_frac"] = vals[0] / tot
            r["pr_inflight_avg"] = sum(i * v for i, v in enumerate(vals)) / tot
            r["pr_inflight_max"] = max([i for i, v in enumerate(vals) if v > 0] or [0])
            r["pr_hist"] = " ".join(str(int(v)) for v in vals)
        elif g == "dcidx":
            r["dcidx"] = body
        elif g.startswith("lat_") or g == "lat_e2e":
            d = kv(body)
            for k in ("n", "min", "avg", "p99", "max"):
                if k in d:
                    r[f"{g}_{k}"] = d[k]
        elif g == "cfocc":
            for k, v in kv(body.replace("r1", "r_check").replace("w1", "w_check")).items():
                r[f"cfocc_{k}"] = v
        else:
            for k, v in kv(body).items():
                r[f"{g}_{k}"] = v
    return r


def load(out):
    rows = []
    for meta in sorted(glob.glob(os.path.join(out, "logs", "*.meta"))):
        base = meta[:-5]
        d = dict(l.strip().split("=", 1) for l in open(meta) if "=" in l)
        lp = base + ".simulate.log"
        if not os.path.exists(lp):
            d["parse"] = "no simulate.log"
            rows.append(d)
            continue
        d.update(parse_log(lp))
        d["raw_log"] = lp
        rows.append(d)
    df = pd.DataFrame(rows)
    if df.empty:
        return df
    for c in df.columns:
        if c.startswith("cfg_") or c in ("seed", "L", "ec"):
            df[c] = pd.to_numeric(df[c], errors="ignore")
    return derive(df)


def col(df, c, default=float("nan")):
    return df[c] if c in df else pd.Series([default] * len(df), index=df.index)


def derive(df):
    df["profile"] = df["name"].str.extract(r"^p(\d)")[0].astype(float)
    df["size"] = col(df, "cfg_sz")
    df["mode"] = col(df, "cfg_mode")
    df["win"] = col(df, "cfg_win")
    df["kind"] = df["win"].map(lambda w: "unloaded" if w == 1 else "saturated")
    df["tx_gbps"] = col(df, "rate_tx_gbps")
    df["tx_mpps"] = col(df, "rate_tx_pps") / 1e6
    df["ce_mpps"] = col(df, "rate_ce_pps") / 1e6
    # utilisation (busy fraction of the window) of each component
    df["util_design"] = float("nan")
    df["util_ce"] = 1.0
    df["util_pw"] = pd.concat([col(df, "dmctl_alloc_busy"), 1 - col(df, "dmctl_s3_idle"), col(df, "dmctl_cmpl_busy")], axis=1).max(axis=1)
    df["util_cache"] = col(df, "cf_busy")
    df["util_hbm"] = pd.concat([col(df, f"hbm_{k}") for k in ("ar", "aw", "w", "r")], axis=1).max(axis=1)
    df["util_pr"] = 1 - col(df, "pr_idle_frac")
    df["util_tx"] = col(df, "rxtx_tx_beats")
    df["util_router"] = float("nan")
    for c in COMP:
        rate_m = df["tx_mpps"]
        u = df[f"util_{c}"].where(df[f"util_{c}"] > 1e-3)
        df[f"ceil_mpps_{c}"] = rate_m / u if c not in ("design", "router") else float("nan")
        df[f"ceil_gbps_{c}"] = df["tx_gbps"] / u if c not in ("design", "router") else float("nan")
    df.loc[df["util_ce"] == 1.0, "ceil_mpps_ce"] = df["ce_mpps"]
    df.loc[df["util_ce"] == 1.0, "ceil_gbps_ce"] = df["tx_gbps"]
    # latency in cycles
    for g in ("e2e", "off", "rx2pw", "pw2ce", "ce", "post2pr", "pr2tx"):
        for k in ("avg", "p99", "min", "max"):
            if f"lat_{g}_{k}" in df:
                df[f"lat_{g}_{k}_cyc"] = df[f"lat_{g}_{k}"] / CYC_NS
    # downstream limiter
    ds = df[["util_pw", "util_cache", "util_hbm", "util_pr", "util_tx"]]
    df["max_downstream_util"] = ds.max(axis=1)
    df["max_downstream_name"] = ds.idxmax(axis=1).str.replace("util_", "", regex=False)
    df["rx_blocked"] = col(df, "rxtx_rx_blk_fifo") + col(df, "rxtx_rx_blk_md")
    return df


# ------------------------------------------------------------------ plots
def save(fig, out, name, theme):
    sfx = "" if theme == "light" else "_dark"
    for ext in ("png", "svg"):
        fig.savefig(os.path.join(out, f"{name}{sfx}.{ext}"), dpi=140, bbox_inches="tight")
    plt.close(fig)


def p2main(df, mode=3):
    d = df[(df["profile"] == 2) & (df["kind"] == "saturated") & (df["mode"] == mode) & (df["cfg_hbm_lat"].astype(float) == df["cfg_hbm_lat"].astype(float).max())]
    d = d[~d["name"].str.contains("hbmdef|txbp|lat10")]
    return d


def fig_throughput(df, out, theme, metric):
    th = theme_rc(theme)
    unit = "Gb/s" if metric == "gbps" else "Mpps"
    d = p2main(df)
    if d.empty:
        return
    fig, axs = plt.subplots(2, 4, figsize=(15, 7), sharex=True)
    for ax, c in zip(axs.flat, COMP):
        color = th["col"][c]
        ax.set_title(COMP_LABEL[c], fontsize=9)
        if c == "router":
            ax.text(0.5, 0.85, "rx_router: not instantiated in the lane bench\n(dpa_rx_router is in dpa_wrapper)", ha="center", va="center", transform=ax.transAxes, color=th["text2"], fontsize=8)
            ax.set_axis_off()
            continue
        for L, g in d.groupby("L"):
            g = g.sort_values("size")
            rate = g["tx_gbps"] if metric == "gbps" else g["tx_mpps"]
            if c == "ce":
                rate = g["ce_mpps"] * g["size"] * 8 / 1000 if metric == "gbps" else g["ce_mpps"]
            ax.plot(g["size"], rate, color=color, marker=LMARK.get(int(L), "o"), lw=2, ms=6, label=f"sustained, L={int(L)}")
            ceil = g[f"ceil_{metric}_{c}"]
            if ceil.notna().any():
                ax.plot(g["size"], ceil, color=color, marker=LMARK.get(int(L), "o"), mfc="none", lw=1.5, ls="--", ms=6, label=f"ceiling (busy-limited), L={int(L)}")
        ax.set_xscale("log", base=2)
        ax.set_yscale("log")
        ax.set_xticks(sorted(d["size"].unique()))
        ax.get_xaxis().set_major_formatter(matplotlib.ticker.ScalarFormatter())
        ax.set_ylabel(unit)
        ax.set_xlabel("packet size (B)")
        ax.tick_params(labelbottom=True)
        fmt = matplotlib.ticker.FuncFormatter(lambda v, _: f"{v:g}")
        ax.yaxis.set_major_formatter(fmt)
        ax.yaxis.set_minor_formatter(matplotlib.ticker.NullFormatter())
    from matplotlib.lines import Line2D
    hs = [Line2D([], [], color=th['text2'], marker=LMARK[int(L)], lw=2, label=f'sustained, L={int(L)}') for L in sorted(d['L'].unique())]
    hs += [Line2D([], [], color=th['text2'], marker=LMARK[int(L)], mfc='none', ls='--', lw=1.5, label=f'ceiling = rate / busy, L={int(L)}') for L in sorted(d['L'].unique())]
    axs.flat[-1].legend(handles=hs, loc='center', fontsize=8)
    fig.suptitle(f"Profile 2 (loopback payload), saturated RX, {unit} per lane: sustained rate and busy-limited ceiling (= rate / busy fraction)", fontsize=11)
    fig.tight_layout()
    save(fig, out, f"throughput_{metric}", theme)


def fig_latency(df, out, theme):
    th = theme_rc(theme)
    d = df[(df["profile"] == 2) & (df["mode"] == 3) & ~df["name"].str.contains("hbmdef|txbp|lat10")]
    if d.empty:
        return
    fig, axs = plt.subplots(2, 2, figsize=(11, 7), sharex=True)
    for j, kind in enumerate(("unloaded", "saturated")):
        for i, unit in enumerate(("ns", "cycles")):
            ax = axs[i][j]
            for L, g in d[d["kind"] == kind].groupby("L"):
                g = g.sort_values("size")
                sfx = "" if unit == "ns" else "_cyc"
                ax.plot(g["size"], g[f"lat_e2e_avg{sfx}"], color=th["col"]["design"], marker=LMARK.get(int(L), "o"), lw=2, ms=6, label=f"avg, L={int(L)}")
                ax.plot(g["size"], g[f"lat_e2e_p99{sfx}"], color=th["col"]["design"], marker=LMARK.get(int(L), "o"), mfc="none", lw=1.5, ls="--", ms=6, label=f"p99, L={int(L)}")
            ax.set_xscale("log", base=2)
            ax.set_yscale("log")
            ax.set_xticks(sorted(d["size"].unique()))
            ax.get_xaxis().set_major_formatter(matplotlib.ticker.ScalarFormatter())
            ax.set_ylabel(unit)
            ax.set_title(f"{kind}: first beat accepted -> first TX beat ({unit})")
            ax.set_xlabel("packet size (B)")
            ax.legend(fontsize=7)
    fig.suptitle("End-to-end latency, loopback payload (unloaded = one packet in flight, saturated = RX ring backlog)", fontsize=11)
    fig.tight_layout()
    save(fig, out, "latency_e2e", theme)


STAGES = [("rx2pw", "RX accept -> PW writes VALID (dm_control)", "pw", None), ("pw2ce", "VALID -> CE polls it (ring poll lap)", "ce", "//"),
          ("ce", "CE handles (poll result -> TX post)", "ce", None), ("post2pr", "TX post -> PR fetches entry (packet_reader)", "pr", None),
          ("pr2tx", "PR fetch -> first TX beat (cache/HBM/TX)", "tx", None)]


def fig_stages(df, out, theme, unit):
    th = theme_rc(theme)
    d = df[(df["profile"] == 2) & (df["mode"] == 3) & ~df["name"].str.contains("hbmdef|txbp|lat10")]
    if d.empty:
        return
    Ls = sorted(d["L"].unique())
    fig, axs = plt.subplots(len(Ls), 2, figsize=(11, 3.6 * len(Ls)), squeeze=False)
    sfx = "" if unit == "ns" else "_cyc"
    for i, L in enumerate(Ls):
        for j, kind in enumerate(("unloaded", "saturated")):
            ax = axs[i][j]
            g = d[(d["L"] == L) & (d["kind"] == kind)].sort_values("size")
            xs = range(len(g))
            bottom = [0.0] * len(g)
            for key, lab, comp, hatch in STAGES:
                vals = [v if v == v else 0.0 for v in g[f"lat_{key}_avg{sfx}"]]
                ax.bar(xs, vals, bottom=bottom, color=th["col"][comp], hatch=hatch, edgecolor=th["surface"], linewidth=1.5, label=lab, width=0.6)
                bottom = [b + v for b, v in zip(bottom, vals)]
            ax.plot(xs, g[f"lat_e2e_p99{sfx}"], ls="none", marker="_", ms=22, mew=2, color=th["text"], label="end-to-end p99")
            ax.set_xticks(list(xs))
            ax.set_xticklabels([f"{int(s)} B" for s in g["size"]])
            ax.set_ylabel(f"avg latency ({unit})")
            ax.set_title(f"L={int(L)}: {kind}")
    fig.suptitle(f"Per-stage latency, stacked average ({unit}); the CE ring-poll lap dominates the unloaded latency", fontsize=11)
    h, l = axs[0][0].get_legend_handles_labels()
    fig.legend(h, l, loc="lower center", ncol=3, fontsize=7)
    fig.tight_layout(rect=(0, 0.06, 1, 1))
    save(fig, out, f"latency_stages_{unit}", theme)


def cls_vals(g):
    ret = g["ccls_ret"]
    other = g["ccls_flush"] + g["ccls_store"] + g["ccls_fence"] + g["ccls_other"]
    return {"ret": ret, "rdhaz": g["ccls_rdhaz"], "dunc": g["ccls_dunc"], "dref": g["ccls_dref"], "iref": g["ccls_iref"], "other": other}


def fig_ce_cycles(df, out, theme):
    th = theme_rc(theme)
    d = p2main(df)
    if d.empty:
        return
    Ls = sorted(d["L"].unique())
    fig, axs = plt.subplots(1, len(Ls), figsize=(5.5 * len(Ls), 4), squeeze=False)
    for i, L in enumerate(Ls):
        ax = axs[0][i]
        g = d[d["L"] == L].sort_values("size")
        v = cls_vals(g)
        bottom = [0.0] * len(g)
        xs = range(len(g))
        for k, lab, comp in CLS_ORDER:
            ax.bar(xs, v[k], bottom=bottom, color=th["col"][comp], edgecolor=th["surface"], linewidth=1.5, label=lab, width=0.6)
            bottom = [b + x for b, x in zip(bottom, v[k])]
        ax.set_xticks(list(xs))
        ax.set_xticklabels([f"{int(s)} B" for s in g["size"]])
        ax.set_ylabel("CE core cycles per packet")
        ax.set_title(f"L={int(L)} (saturated)")
        if i == 0:
            ax.legend(fontsize=7)
    fig.suptitle("Profile 2: where the CE spends its cycles (one class per core cycle)", fontsize=11)
    fig.tight_layout()
    save(fig, out, "ce_cycles", theme)


def fig_p3(df, out, theme):
    th = theme_rc(theme)
    d = df[(df["profile"] == 3) & ~df["name"].str.contains("dctrace|tags")].copy()
    if d.empty or "ccls_ret" not in d:
        return
    d = d.sort_values(["size", "fm", "ec"])
    labels = [f"{int(r['size'])}B FM{r['fm']} EC{int(r['ec'])}" for _, r in d.iterrows()]
    fig, ax = plt.subplots(figsize=(max(7, 0.6 * len(d) + 3), 5))
    v = {"ret": d["ccls_ret"], "flush": d["ccls_flush"], "rdhaz": d["ccls_rdhaz"], "dref": d["ccls_dref"], "dunc": d["ccls_dunc"], "iref": d["ccls_iref"],
         "other": d["ccls_store"] + d["ccls_fence"] + d["ccls_other"]}
    order = [("ret", "retire (compute)", "design"), ("flush", "D$ flush instruction stall", "pw"), ("rdhaz", "load waits for older store B", "ce"), ("dref", "D$ refill", "cache"),
             ("dunc", "uncached desc read", "pr"), ("iref", "I$ refill", "hbm"), ("other", "store / fence / flusher walk / other", "tx")]
    bottom = [0.0] * len(d)
    xs = range(len(d))
    for k, lab, comp in order:
        ax.bar(xs, list(v[k]), bottom=bottom, color=th["col"][comp], edgecolor=th["surface"], linewidth=1.5, label=lab, width=0.65)
        bottom = [b + x for b, x in zip(bottom, v[k])]
    ax.set_xticks(list(xs))
    ax.set_xticklabels(labels, rotation=60, ha="right")
    ax.set_ylabel("CE core cycles per packet")
    ax.set_title("Profile 3: CE cycles per packet by cause (coherence payload, L=64)")
    ax.legend(fontsize=7)
    fig.tight_layout()
    save(fig, out, "p3_cycles", theme)
    # D$ refills by reason
    d2 = d[d["ec"] == 1]
    if "dcwhy_stack_flushed" not in d2:
        return
    fig, ax = plt.subplots(figsize=(max(6, 0.7 * len(d2) + 3), 4.5))
    labels = [f"{int(r['size'])}B FM{r['fm']}" for _, r in d2.iterrows()]
    parts = [("stack_flushed", "stack: flushed (whole-D$ walk)", "ce"), ("stack_cold", "stack: cold/other", "cache"), ("glob_flushed", "globals: flushed", "pw"),
             ("glob_cold", "globals: cold/other", "hbm"), ("pkt_cold", "packet lines (cold: buffer reuse > D$)", "design"), ("pkt_flushed", "packet lines: flushed", "tx")]
    bottom = [0.0] * len(d2)
    xs = range(len(d2))
    for k, lab, comp in parts:
        vals = list(col(d2, f"dcwhy_{k}").fillna(0))
        ax.bar(xs, vals, bottom=bottom, color=th["col"][comp], edgecolor=th["surface"], linewidth=1.5, label=lab, width=0.6)
        bottom = [b + x for b, x in zip(bottom, vals)]
    ax.set_xticks(list(xs))
    ax.set_xticklabels(labels, rotation=45, ha="right")
    ax.set_ylabel("D$ refills per packet")
    ax.set_title("Profile 3a: D$ refills per packet by class and cause (EC=1)")
    ax.legend(fontsize=7)
    fig.tight_layout()
    save(fig, out, "p3_refills", theme)


# ------------------------------------------------------------------ summary
def summary(df, out):
    lines = []
    p2 = p2main(df).sort_values(["L", "size"])
    lines.append("Profile 2 (loopback, saturated RX, mode 11): per lane")
    lines.append(f"{'L':>4} {'size':>5} {'Gb/s':>7} {'Mpps':>7} {'CE cyc/pkt':>10} {'util pw':>8} {'cache':>6} {'hbm':>6} {'pr':>6} {'tx':>6} {'RX blocked':>10}  limiter")
    for _, r in p2.iterrows():
        cyc = r["ce_mpps"] and 250.0 / r["ce_mpps"] if r["ce_mpps"] else float("nan")
        lim = "CE loop" if r["max_downstream_util"] < 0.8 else r["max_downstream_name"]
        lines.append(f"{int(r['L']):>4} {int(r['size']):>5} {r['tx_gbps']:>7.3f} {r['tx_mpps']:>7.3f} {cyc:>10.0f} {r['util_pw']:>8.2f} {r['util_cache']:>6.2f} {r['util_hbm']:>6.3f} "
                     f"{r['util_pr']:>6.2f} {r['util_tx']:>6.3f} {r['rx_blocked']:>10.2f}  {lim} (max downstream {r['max_downstream_name']} {r['max_downstream_util']:.2f})")
    lines.append("")
    lines.append("End-to-end latency (ns, first beat accepted -> first TX beat): unloaded avg/p99 | saturated avg/p99")
    d = df[(df["profile"] == 2) & (df["mode"] == 3) & ~df["name"].str.contains("hbmdef|txbp|lat10")]
    for (L, sz), g in d.groupby(["L", "size"]):
        u = g[g["kind"] == "unloaded"]
        s = g[g["kind"] == "saturated"]
        f = lambda x, k: (f"{x[k].iloc[0]:.0f}" if len(x) and x[k].iloc[0] == x[k].iloc[0] else "n/a")  # noqa: E731
        lines.append(f"  L={int(L)} {int(sz):>5} B: {f(u, 'lat_e2e_avg')}/{f(u, 'lat_e2e_p99')} | {f(s, 'lat_e2e_avg')}/{f(s, 'lat_e2e_p99')}")
    p3 = df[(df["profile"] == 3) & ~df["name"].str.contains("dctrace|tags")]
    if len(p3) and "ccls_ret" in p3:
        lines.append("")
        lines.append("Profile 3: core cycles per packet (loop = sum of classes), refills/pkt, walks/pkt")
        for _, r in p3.sort_values(["size", "fm", "ec"]).iterrows():
            tot = sum(r.get(f"ccls_{k}", 0) for k in ("ret", "flush", "rdhaz", "dref", "dunc", "iref", "store", "fence", "other"))
            lines.append(f"  {int(r['size']):>5} B FM{r['fm']} EC{int(r['ec'])}: loop {tot:.0f} (ret {r['ccls_ret']:.0f} flush {r['ccls_flush']:.0f} rdhaz {r['ccls_rdhaz']:.0f} dref {r['ccls_dref']:.0f} "
                         f"dunc {r['ccls_dunc']:.0f} iref {r['ccls_iref']:.0f} store {r['ccls_store']:.0f} other {r['ccls_other']:.0f}) spurious walks {r.get('dcwhy_walk_spurious', float('nan')):.2f}")
    txt = "\n".join(lines)
    open(os.path.join(out, "summary.txt"), "w").write(txt + "\n")
    print(txt)


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "."
    df = load(out)
    if df.empty:
        print("no results in", out)
        return 1
    df.to_csv(os.path.join(out, "profile.csv"), index=False)
    for t in ("light", "dark"):
        fig_throughput(df, out, t, "gbps")
        fig_throughput(df, out, t, "mpps")
        fig_latency(df, out, t)
        fig_stages(df, out, t, "ns")
        fig_stages(df, out, t, "cycles")
        fig_ce_cycles(df, out, t)
        fig_p3(df, out, t)
    summary(df, out)
    print("written:", os.path.join(out, "profile.csv"), "and plots in", out)
    return 0


if __name__ == "__main__":
    sys.exit(main())

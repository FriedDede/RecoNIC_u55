#!/usr/bin/env python3
"""plot_profile.py: parse the PROF lines of the profiling runs into one CSV and plot them.

usage: plot_profile.py OUTDIR      (OUTDIR = the run_profile.sh output directory; reads OUTDIR/logs/*.simulate.log + *.meta)
writes OUTDIR/profile.csv, summary.txt and PNG + SVG plots (light and *_dark variants):
  throughput_gbps, throughput_mpps   whole design and each subcomponent, sustained rate (solid) and busy-limited ceiling (dashed), vs packet size
  latency_e2e                        end-to-end latency avg / p99 (ns and cycles), unloaded (one packet in flight) and saturated
  latency_stages_ns / _cycles        stacked per-stage latency (avg) with the end-to-end p99 marked
  ce_cycles, ce_cycles_m<mode>       CE core cycles per packet by cause (Profile 2), mode 3 unsuffixed, other modes _m<mode>
  p3_cycles, p3_refills              Profile 3: CE cycles per packet by cause, D$ refills by class/reason, per FLUSH_MODE and EC
  cache_v2                           lane cache (v2 pipelined cache_filter): lookups/pkt by outcome, ROB / fill / write-back credits in use, victims and fills per packet
Failed or partial runs (verdict not TEST PASSED, no simulate.log, no PROF lines) never stop the plots: runs with PROF data are plotted, the others are skipped;
all of them are listed in summary.txt (section "Run status").
Cycles are 4 ns (axis clock; the CE core clock is also 250 MHz in this flow).
"""
import glob
import math
import os
import re
import textwrap
import sys

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt  # noqa: E402
import pandas as pd  # noqa: E402

CYC_NS = 4.0
# Lane cache buffer sizes (cache_ss_pkg CACHE_N_ROB: requests between lookup and execution; CACHE_N_MSHR: misses in flight,
# fill and write-back credits). Set per run from <run dir>/cache_cfg.txt (written by run_profile.sh); runs older than that file
# used 64/32.
CACHE_N_ROB = 64
CACHE_N_MSHR = 32


def load_cache_cfg(out):
    """Set CACHE_N_ROB/CACHE_N_MSHR from <out>/cache_cfg.txt (key=value lines); keep the legacy 64/32 if absent."""
    global CACHE_N_ROB, CACHE_N_MSHR
    cfg = {}
    try:
        with open(os.path.join(out, "cache_cfg.txt")) as f:
            for ln in f:
                k, _, v = ln.strip().partition("=")
                if v:
                    cfg[k.strip()] = v.strip()
    except OSError:
        print("note: no cache_cfg.txt in", out, "- assuming CACHE_N_ROB=64 CACHE_N_MSHR=32 (runs before 2026-12-04)")
        return cfg
    CACHE_N_ROB = int(cfg.get("CACHE_N_ROB", CACHE_N_ROB))
    CACHE_N_MSHR = int(cfg.get("CACHE_N_MSHR", CACHE_N_MSHR))
    return cfg
NUM = r"[-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?"

# ------------------------------------------------------------------ colors: one fixed hue per component (dataviz default palette, slot order)
COMP = ["design", "ce", "pw", "cache", "hbm", "pr", "tx", "router"]
CORE_NAME = {"vex": "VexRiscv", "vex2": "VexiiRiscv dual issue"}
COMP_LABEL = {"design": "whole design (RX in -> TX out)", "ce": "CE loop (VexRiscv)", "pw": "dm_control / packet writer",
              "cache": "lane cache (cache_filter)", "hbm": "HBM channel (hbm_mux master)", "pr": "packet_reader",
              "tx": "TX path", "router": "rx_router"}
# plain-language meaning of the run parameters, used in every figure title
P2_DESC = ("Profile 2 = loopback firmware (descriptors_test): the CE posts every received packet back to TX unchanged and never reads its data; "
           "saturated = RX offered back to back (1 beat/cycle = 128 Gb/s), measured over CE posts 256..640 (384 packets, steady state)")
P3_DESC = ("Profile 3 = coherence firmware (coherence_test): the CE reads, modifies and rewrites every packet through its D\\$ and the lane cache; "
           "FM = D\\$ flush mode (FM1 whole D\\$ per packet, FM2 only the lines it reads), EC0/EC1 = lane cache off/on, L=64")
MODE_DESC = {0: "mode 0 (00): header and payload go to HBM, the lane cache is bypassed",
             1: "mode 1 (01): header through the lane cache, payload to HBM",
             3: "mode 3 (11): header and payload through the lane cache"}
L_DESC = "L = lane cache line size (B)"
MODE_NAME = {0: "no injection", 1: "hybrid", 3: "DDIO"}   # display names of the packet modes (cache matrix / miss-ratio figures)
# fixed y-axis limits, the same in every figure, mode and run folder (so plots compare at a glance); an axis is widened only if the
# data of a run goes beyond its limit (a warning is printed)
YLIM = {"gbps": (0.1, 300), "mpps": (0.1, 300),                       # throughput, log scale, all panels
        "cache_lookups": (0, 40), "cache_depth": (0, 8), "cache_perpkt": (0, 20),
        "lat_ns": (1e4, 2e6), "lat_cycles": (2.5e3, 5e5),             # end-to-end latency, log scale
        "stage_unloaded_ns": (0, 5000), "stage_saturated_ns": (0, 4e5),
        "stage_unloaded_cycles": (0, 1000), "stage_saturated_cycles": (0, 1.0e5),
        "ce_cycles": (0, 500), "p3_cycles": (0, 22000), "p3_refills": (0, 80)}


def lock_y(ax, key, values=()):
    """apply the fixed limit YLIM[key]; widen (and warn) only if the data does not fit"""
    lo, hi = YLIM[key]
    v = [float(x) for x in values if x == x]
    if v and max(v) > hi:
        print(f"WARNING: {key}: data max {max(v):.3g} above the fixed y limit {hi:g}, axis widened for this figure")
        hi = max(v) * 1.1
    ax.set_ylim(lo, hi)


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
            for k, v in kv(body).items():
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
        d.setdefault("name", os.path.basename(base))
        lp = base + ".simulate.log"
        if not os.path.exists(lp):
            d["parse"] = "no simulate.log"
            rows.append(d)
            continue
        try:
            d.update(parse_log(lp))
        except Exception as e:  # noqa: BLE001  a damaged log must not stop the plots
            d["parse"] = f"log unreadable: {e}"
        d["raw_log"] = lp
        rows.append(d)
    df = pd.DataFrame(rows)
    if df.empty:
        return df
    for c in df.columns:
        if c.startswith("cfg_") or c in ("seed", "L", "ec", "fm"):
            try:
                df[c] = pd.to_numeric(df[c])
            except (ValueError, TypeError):
                pass  # keep the text (e.g. cfg_fw)
    return derive(df)


def col(df, c, default=float("nan")):
    return df[c] if c in df else pd.Series([default] * len(df), index=df.index)


def num(df, c):
    """numeric column, NaN where missing"""
    return pd.to_numeric(col(df, c), errors="coerce")


def derive(df):
    df["profile"] = df["name"].str.extract(r"^p(\d)")[0].astype(float)
    # run status: ok = TEST PASSED and PROF data; fail = verdict not PASSED (its PROF data, if any, is still plotted and marked in summary.txt); nodata = no PROF data
    verdict = col(df, "verdict", "").fillna("")
    df["has_prof"] = col(df, "rate_tx_gbps").notna() | col(df, "ccls_ret").notna()
    df["status"] = [("ok" if v.startswith("TEST PASSED") else "FAILED") if h else "NO DATA" for v, h in zip(verdict, df["has_prof"])]
    df["size"] = num(df, "cfg_sz")
    df["mode"] = num(df, "cfg_mode")
    df["win"] = num(df, "cfg_win")
    df["kind"] = df["win"].map(lambda w: "unloaded" if w == 1 else "saturated")
    df["tx_gbps"] = col(df, "rate_tx_gbps")
    df["tx_mpps"] = col(df, "rate_tx_pps") / 1e6
    df["ce_mpps"] = col(df, "rate_ce_pps") / 1e6
    # utilisation (busy fraction of the window) of each component
    df["util_design"] = float("nan")
    df["util_ce"] = 1.0
    df["util_pw"] = pd.concat([col(df, "dmctl_alloc_busy"), 1 - col(df, "dmctl_s3_idle"), col(df, "dmctl_cmpl_busy")], axis=1).max(axis=1)
    # lane cache (v2, pipelined, one lookup per cycle): busy = the most loaded of its resources, as a fraction of the window:
    #   lookup rate (cf_busy: cycles with a lookup in S2), ROB credits in use / CACHE_N_ROB, fill credits (misses in flight) / CACHE_N_MSHR, write-back credits / CACHE_N_MSHR
    df["util_cache_lookup"] = col(df, "cf_busy")
    df["util_cache_rob"] = col(df, "cfdepth_rob") / CACHE_N_ROB
    df["util_cache_fill"] = col(df, "cfdepth_fills") / CACHE_N_MSHR
    df["util_cache_wb"] = col(df, "cfdepth_wb") / CACHE_N_MSHR
    df["util_cache"] = pd.concat([df[f"util_cache_{k}"] for k in ("lookup", "rob", "fill", "wb")], axis=1).max(axis=1)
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
    ds = df[["util_pw", "util_cache", "util_hbm", "util_pr", "util_tx"]].astype(float)
    df["max_downstream_util"] = ds.max(axis=1)
    df["max_downstream_name"] = [(r.idxmax()[5:] if r.notna().any() else "n/a") for _, r in ds.iterrows()]
    tot = lambda suffix: sum(col(df, f"cfchk_{o}_{rw}_{suffix}").fillna(0) for o in ("I", "D", "PW") for rw in ("rd", "wr"))  # noqa: E731
    df["cf_hit_pp"], df["cf_missc_pp"], df["cf_missd_pp"] = tot("hit"), tot("missc"), tot("missd")
    df["cf_lookups_pp"] = df["cf_hit_pp"] + df["cf_missc_pp"] + df["cf_missd_pp"]
    df["cf_hit_rate"] = df["cf_hit_pp"] / df["cf_lookups_pp"].where(df["cf_lookups_pp"] > 0)
    df["rx_blocked"] = col(df, "rxtx_rx_blk_fifo") + col(df, "rxtx_rx_blk_md")
    return df


# ------------------------------------------------------------------ plots
def save(fig, out, name, theme):
    sfx = "" if theme == "light" else "_dark"
    for ext in ("svg",):
        fig.savefig(os.path.join(out, f"{name}{sfx}.{ext}"), dpi=140, bbox_inches="tight")
    plt.close(fig)


def p2main(df, mode=3):
    lat = num(df, "cfg_hbm_lat")
    d = df[(df["profile"] == 2) & (df["kind"] == "saturated") & (df["mode"] == mode) & (lat == lat.max()) & df["size"].notna()]
    d = d[~d["name"].str.contains("hbmdef|txbp|lat10")]
    return d


def fig_throughput(df, out, theme, metric, mode=3):
    th = theme_rc(theme)
    unit = "Gb/s" if metric == "gbps" else "Mpps"
    d = p2main(df, mode)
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
        yv = []
        for L, g in d.groupby("L"):
            g = g.sort_values("size")
            rate = g["tx_gbps"] if metric == "gbps" else g["tx_mpps"]
            if c == "ce":
                rate = g["ce_mpps"] * g["size"] * 8 / 1000 if metric == "gbps" else g["ce_mpps"]
            ax.plot(g["size"], rate, color=color, marker=LMARK.get(int(L), "o"), lw=2, ms=6, label=f"sustained, L={int(L)}")
            yv += list(rate)
            ceil = g[f"ceil_{metric}_{c}"]
            yv += list(ceil)
            if ceil.notna().any():
                ax.plot(g["size"], ceil, color=color, marker=LMARK.get(int(L), "o"), mfc="none", lw=1.5, ls="--", ms=6, label=f"ceiling (busy-limited), L={int(L)}")
        ax.set_xscale("log", base=2)
        ax.set_yscale("log")
        lock_y(ax, metric, yv)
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
    fig.suptitle(f"Throughput per lane ({unit}) vs packet size, {MODE_DESC.get(mode, f'mode {mode}')}\n{P2_DESC}\n"
                 f"solid = measured rate through that block; dashed = ceiling = measured rate / busy fraction of the block (what it could do if it were the only limit); {L_DESC}",
                 fontsize=9)
    fig.tight_layout(rect=(0, 0, 1, 0.93))
    save(fig, out, f"throughput_{metric}_m{mode}", theme)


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
            sfx = "" if unit == "ns" else "_cyc"
            lock_y(ax, f"lat_{unit}", list(d[d["kind"] == kind][f"lat_e2e_p99{sfx}"]))
            ax.set_xticks(sorted(d["size"].unique()))
            ax.get_xaxis().set_major_formatter(matplotlib.ticker.ScalarFormatter())
            ax.set_ylabel(unit)
            ax.set_title(f"{kind}: first beat accepted -> first TX beat ({unit})")
            ax.set_xlabel("packet size (B)")
            ax.legend(fontsize=7)
    fig.suptitle(f"End-to-end latency per packet (first RX beat accepted -> first TX beat), {MODE_DESC[3]}\n{P2_DESC.split('; saturated')[0]}\n"
                 f"unloaded = one packet in flight; saturated = RX offered back to back (packets wait in the 256-entry RX ring); solid = average, dashed = 99th percentile; {L_DESC}",
                 fontsize=9)
    fig.tight_layout(rect=(0, 0, 1, 0.9))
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
            lock_y(ax, f"stage_{kind}_{unit}", list(bottom) + list(g[f"lat_e2e_p99{sfx}"]))
            ax.set_xticks(list(xs))
            ax.set_xticklabels([f"{int(s)} B" for s in g["size"]])
            ax.set_ylabel(f"avg latency ({unit})")
            ax.set_title(f"L={int(L)}: {kind}")
    fig.suptitle(f"Latency per packet split by stage, stacked averages ({unit}), {MODE_DESC[3]}\n{P2_DESC.split('; saturated')[0]}\n"
                 f"unloaded = one packet in flight, saturated = RX back to back; the bar = sum of the stage averages, the tick = end-to-end p99; {L_DESC}", fontsize=9)
    h, l = axs[0][0].get_legend_handles_labels()
    fig.legend(h, l, loc="lower center", ncol=3, fontsize=7)
    fig.tight_layout(rect=(0, 0.06, 1, 0.9))
    save(fig, out, f"latency_stages_{unit}", theme)


def cls_vals(g):
    ret = g["ccls_ret"]
    other = g["ccls_flush"] + g["ccls_store"] + g["ccls_fence"] + g["ccls_other"]
    return {"ret": ret, "rdhaz": g["ccls_rdhaz"], "dunc": g["ccls_dunc"], "dref": g["ccls_dref"], "iref": g["ccls_iref"], "other": other}


def fig_ce_cycles(df, out, theme, mode=3):
    th = theme_rc(theme)
    d = p2main(df, mode)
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
        lock_y(ax, "ce_cycles", bottom)
        ax.set_title(f"L={int(L)} (saturated)")
        if i == 0:
            ax.legend(fontsize=7)
    fig.suptitle(f"Where the CE spends its core cycles, per packet (each core cycle is counted in one class), {MODE_DESC.get(mode, f'mode {mode}')}\n{P2_DESC}; {L_DESC}", fontsize=9)
    fig.tight_layout(rect=(0, 0, 1, 0.88))
    save(fig, out, "ce_cycles" if mode == 3 else f"ce_cycles_m{mode}", theme)


def fig_p3(df, out, theme):
    th = theme_rc(theme)
    d = df[(df["profile"] == 3) & ~df["name"].str.contains("dctrace|tags")].copy()
    if d.empty or "ccls_ret" not in d:
        return
    d = d[d["size"].notna() & d["fm"].notna() & d["ec"].notna() & d["ccls_ret"].notna()]
    if d.empty:
        return
    d = d.sort_values(["size", "fm", "ec"])
    labels = [f"{int(r['size'])}B FM{int(r['fm'])} EC{int(r['ec'])}" + ("*" if r["status"] != "ok" else "") for _, r in d.iterrows()]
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
    lock_y(ax, "p3_cycles", bottom)
    ax.set_title("CE core cycles per packet by cause, x = packet size, flush mode, lane cache" + ("   (* = run FAILED its checks)" if (d["status"] != "ok").any() else ""), fontsize=10)
    fig.suptitle(P3_DESC.replace("; FM", ";\nFM"), fontsize=8)
    ax.legend(fontsize=7)
    fig.tight_layout()
    save(fig, out, "p3_cycles", theme)
    # D$ refills by reason
    d2 = d[d["ec"] == 1]
    if "dcwhy_stack_flushed" not in d2 or d2["dcwhy_stack_flushed"].notna().sum() == 0:
        return
    fig, ax = plt.subplots(figsize=(max(6, 0.7 * len(d2) + 3), 4.5))
    d2 = d2[d2["fm"].notna()]
    if d2.empty:
        return
    labels = [f"{int(r['size'])}B FM{int(r['fm'])}" + ("*" if r["status"] != "ok" else "") for _, r in d2.iterrows()]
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
    lock_y(ax, "p3_refills", bottom)
    ax.set_title("CE D\\$ refills per packet by data class and cause, lane cache on (EC1)", fontsize=10)
    fig.suptitle(P3_DESC.replace("; FM", ";\nFM"), fontsize=8)
    ax.legend(fontsize=7)
    fig.tight_layout()
    save(fig, out, "p3_refills", theme)


def fig_cache(df, out, theme, mode=3):
    """lane cache (v2): lookups per packet by outcome, credits in use (ROB / fills = misses in flight / write-backs), fills and victims per packet"""
    th = theme_rc(theme)
    d = p2main(df, mode)
    d = d[d["cfdepth_rob"].notna()] if "cfdepth_rob" in d else d.iloc[0:0]
    if d.empty:
        return
    Ls = sorted(d["L"].unique())
    fig, axs = plt.subplots(1, 3, figsize=(15, 4.3))
    # (1) lookups per packet by outcome, one bar group per (L, size)
    ax = axs[0]
    g = d.sort_values(["L", "size"])
    xs = list(range(len(g)))
    bottom = [0.0] * len(g)
    for k, lab, comp in (("cf_hit_pp", "hit", "pr"), ("cf_missc_pp", "miss, clean victim / empty way", "cache"), ("cf_missd_pp", "miss, dirty victim (write-back)", "ce")):
        vals = list(g[k].fillna(0))
        ax.bar(xs, vals, bottom=bottom, color=th["col"][comp], edgecolor=th["surface"], linewidth=1.5, label=lab, width=0.65)
        bottom = [b + v for b, v in zip(bottom, vals)]
    ax.set_xticks(xs)
    ax.set_xticklabels([f"L{int(r.L)}\n{int(r.size)} B" for r in g.itertuples()], fontsize=7)
    ax.set_ylabel("cache lookups per packet (all owners)")
    lock_y(ax, "cache_lookups", bottom)
    ax.set_title("Lookups per packet by outcome (S2 decision)")
    ax.legend(fontsize=7)
    # (2) credits in use: ROB (of 64) and misses in flight (fills of 32, write-backs of 32), average over the window
    ax = axs[1]
    for L in Ls:
        gg = d[d["L"] == L].sort_values("size")
        m = LMARK.get(int(L), "o")
        ax.plot(gg["size"], gg["cfdepth_rob"], color=th["col"]["cache"], marker=m, lw=2, ms=6, label=f"ROB depth (of {CACHE_N_ROB}), L={int(L)}")
        ax.plot(gg["size"], gg["cfdepth_fills"], color=th["col"]["hbm"], marker=m, lw=2, ms=6, label=f"fills in flight (of {CACHE_N_MSHR}), L={int(L)}")
        ax.plot(gg["size"], gg["cfdepth_wb"], color=th["col"]["tx"], marker=m, mfc="none", ls="--", lw=1.5, ms=6, label=f"write-backs in flight (of {CACHE_N_MSHR}), L={int(L)}")
    ax.set_xscale("log", base=2)
    ax.set_xticks(sorted(d["size"].unique()))
    ax.get_xaxis().set_major_formatter(matplotlib.ticker.ScalarFormatter())
    ax.set_xlabel("packet size (B)")
    ax.set_ylabel("average entries in use (window)")
    lock_y(ax, "cache_depth", list(d["cfdepth_rob"]) + list(d["cfdepth_fills"]) + list(d["cfdepth_wb"]))
    ax.set_title("Misses in flight and ROB depth")
    ax.legend(fontsize=6)
    # (3) fills and victims per packet
    ax = axs[2]
    for L in Ls:
        gg = d[d["L"] == L].sort_values("size")
        m = LMARK.get(int(L), "o")
        if "cffill_fill" in gg and gg["cffill_fill"].notna().any():   # runs made before the cffill probe only have the cfchk split
            ax.plot(gg["size"], gg["cffill_fill"], color=th["col"]["hbm"], marker=m, lw=2, ms=6, label=f"line fills / pkt, L={int(L)}")
            ax.plot(gg["size"], gg["cffill_victim"], color=th["col"]["tx"], marker=m, mfc="none", ls="--", lw=1.5, ms=6, label=f"dirty victims (write-backs) / pkt, L={int(L)}")
            ax.plot(gg["size"], gg["cffill_nofill"], color=th["col"]["pr"], marker=m, mfc="none", ls=":", lw=1.5, ms=6, label=f"misses without fill (full-line write) / pkt, L={int(L)}")
        else:
            ax.plot(gg["size"], gg["cf_missc_pp"] + gg["cf_missd_pp"], color=th["col"]["hbm"], marker=m, lw=2, ms=6, label=f"misses / pkt, L={int(L)}")
            ax.plot(gg["size"], gg["cf_missd_pp"], color=th["col"]["tx"], marker=m, mfc="none", ls="--", lw=1.5, ms=6, label=f"dirty victims / pkt, L={int(L)}")
    ax.set_xscale("log", base=2)
    ax.set_xticks(sorted(d["size"].unique()))
    ax.get_xaxis().set_major_formatter(matplotlib.ticker.ScalarFormatter())
    ax.set_xlabel("packet size (B)")
    ax.set_ylabel("per packet")
    lock_y(ax, "cache_perpkt", [y for ln in ax.get_lines() for y in ln.get_ydata()])
    ax.set_title("Fills and write-backs per packet")
    ax.legend(fontsize=6)
    fig.suptitle(f"Lane cache (EC1 = enabled), {MODE_DESC.get(mode, f'mode {mode}')}\n{P2_DESC}\n"
                 f"lookups = requests from all cache users (CE I\\$/D\\$, packet writer, packet reader); ROB = responses waiting in order; fills = line reads from HBM; "
                 f"write-backs = dirty lines written to HBM; {L_DESC}", fontsize=9)
    fig.tight_layout(rect=(0, 0, 1, 0.88))
    save(fig, out, f"cache_m{mode}", theme)


def fig_cache_matrix(df, out, theme, modes=(0, 1, 3)):
    """lane cache lookups per packet (hit / clean miss / dirty miss) vs packet size: rows = packet modes, columns = line size L"""
    th = theme_rc(theme)
    ds = {m: p2main(df, m) for m in modes}
    ds = {m: d[d["cf_hit_pp"].notna()] for m, d in ds.items() if "cf_hit_pp" in d}
    ds = {m: d for m, d in ds.items() if not d.empty}
    if not ds:
        return
    modes = sorted(ds)
    Ls = sorted({int(L) for d in ds.values() for L in d["L"].unique()})
    sizes = sorted({int(s) for d in ds.values() for s in d["size"].unique()})
    fig, axs = plt.subplots(len(modes), len(Ls), figsize=(5.2 * len(Ls), 3.3 * len(modes)), sharex=True, sharey=True, squeeze=False)
    series = (("cf_hit_pp", "hit", "pr", "o", "-"), ("cf_missc_pp", "miss, clean victim / empty way", "cache", "s", "-"),
              ("cf_missd_pp", "miss, dirty victim (write-back)", "ce", "D", "--"))   # dirty drawn last, hollow: in mode 3 it equals the clean misses
    allv = []
    for i, m in enumerate(modes):
        for j, L in enumerate(Ls):
            ax = axs[i][j]
            g = ds[m][ds[m]["L"] == L].sort_values("size")
            for k, lab, comp, mk, ls in series:
                ax.plot(g["size"], g[k], color=th["col"][comp], marker=mk, ls=ls, lw=2 if ls == "-" else 1.5, ms=5 if ls == "-" else 7,
                        mfc="none" if ls == "--" else th["col"][comp], label=lab)
                allv += list(g[k])
            ax.set_xscale("log", base=2)
            ax.set_xticks(sizes)
            ax.get_xaxis().set_major_formatter(matplotlib.ticker.ScalarFormatter())
            ax.xaxis.set_minor_locator(matplotlib.ticker.NullLocator())
            if i == 0:
                ax.set_title(f"L = {L} B")
            if i == len(modes) - 1:
                ax.set_xlabel("packet size (B)")
            if j == 0:
                ax.set_ylabel(f"{MODE_NAME.get(m, f'mode {m}')}\nlookups per packet")
    lock_y(axs[0][0], "cache_lookups", allv)
    axs[0][0].legend(fontsize=7, loc="upper left")
    fig.suptitle("Lane cache lookups per packet by outcome (EC1), rows = packet mode, columns = line size L\n"
                 + "\n".join(f"{MODE_NAME.get(m, m)} = {MODE_DESC[m]}" for m in modes if m in MODE_DESC) + "\n" + textwrap.fill(P2_DESC, 140), fontsize=8)
    fig.tight_layout(rect=(0, 0, 1, 0.935))
    save(fig, out, "cache_matrix", theme)


def fig_cache_missratio(df, out, theme, modes=(0, 1, 3)):
    """lane cache miss ratio (clean + dirty misses / lookups) vs packet size, all packet modes on one graph, one graph per line size L"""
    th = theme_rc(theme)
    mcol = {0: "design", 1: "pw", 3: "ce"}
    mmark = {0: "o", 1: "s", 3: "D"}
    ds = {}
    for m in modes:
        d = p2main(df, m)
        if "cf_hit_pp" in d and d["cf_hit_pp"].notna().any():
            ds[m] = d[d["cf_hit_pp"].notna()]
    if not ds:
        return
    Ls = sorted({int(L) for d in ds.values() for L in d["L"].unique()})
    sizes = sorted({int(x) for d in ds.values() for x in d["size"]})
    fig, axs = plt.subplots(1, len(Ls), figsize=(5.2 * len(Ls), 4.4), sharey=True, squeeze=False)
    for j, L in enumerate(Ls):
        ax = axs[0][j]
        for m, d in ds.items():
            g = d[d["L"] == L].sort_values("size")
            if g.empty:
                continue
            miss = g["cf_missc_pp"].fillna(0) + g["cf_missd_pp"].fillna(0)
            tot = g["cf_hit_pp"].fillna(0) + miss
            ax.plot(g["size"], 100 * miss / tot.where(tot > 0), color=th["col"][mcol.get(m, "tx")], marker=mmark.get(m, "o"),
                    lw=2, ms=6, label=MODE_NAME.get(m, f"mode {m}"))
        ax.set_xscale("log", base=2)
        ax.set_xticks(sizes)
        ax.get_xaxis().set_major_formatter(matplotlib.ticker.ScalarFormatter())
        ax.xaxis.set_minor_locator(matplotlib.ticker.NullLocator())
        ax.set_xlabel("packet size (B)")
        ax.set_title(f"L = {L} B")
        ax.set_ylim(0, 100)
    axs[0][0].set_ylabel("miss ratio (%) = misses / lookups")
    axs[0][0].legend(fontsize=8, loc="upper left")
    fig.suptitle("Lane cache miss ratio (EC1), all cache users, clean + dirty misses, one graph per line size L", fontsize=10, fontweight="bold")
    fig.text(0.5, -0.02, "\n".join(f"{MODE_NAME.get(m, m)} = {MODE_DESC[m]}" for m in modes if m in MODE_DESC) + "\n"
             + textwrap.fill(P2_DESC + "; " + L_DESC, 150), ha="center", va="top", fontsize=7, color=th["text2"])
    fig.tight_layout()
    save(fig, out, "cache_missratio", theme)


def p2_table(lines, p2, mode):
    """Profile 2 saturated table of one packet mode"""
    lines.append(f"Profile 2 (loopback firmware, saturated RX, {MODE_DESC.get(mode, f'mode {mode}')}): per lane. cache = busiest cache resource "
                 f"(lookup rate, ROB/{CACHE_N_ROB}, fills/{CACHE_N_MSHR}, write-backs/{CACHE_N_MSHR}); rob/fill/wb = average entries in use; CE cyc/pkt = window core cycles / CE posts")
    lines.append(f"{'L':>4} {'size':>5} {'Gb/s':>7} {'Mpps':>7} {'CE cyc/pkt':>10} {'util pw':>8} {'cache':>6} {'hbm':>6} {'pr':>6} {'tx':>6} {'RX blocked':>10} {'rob':>5} {'fill':>5} {'wb':>5} {'hit%':>5}  limiter")
    for _, r in p2.iterrows():
        cyc = 250.0 / r["ce_mpps"] if r["ce_mpps"] == r["ce_mpps"] and r["ce_mpps"] else float("nan")
        lim = "CE loop" if r["max_downstream_util"] < 0.8 else r["max_downstream_name"]
        hit = 100 * r["cf_hit_rate"]
        lines.append(f"{int(r['L']):>4} {int(r['size']):>5} {r['tx_gbps']:>7.3f} {r['tx_mpps']:>7.3f} {cyc:>10.0f} {r['util_pw']:>8.2f} {r['util_cache']:>6.2f} {r['util_hbm']:>6.3f} "
                     f"{r['util_pr']:>6.2f} {r['util_tx']:>6.3f} {r['rx_blocked']:>10.2f} {r.get('cfdepth_rob', float('nan')):>5.1f} {r.get('cfdepth_fills', float('nan')):>5.1f} "
                     f"{r.get('cfdepth_wb', float('nan')):>5.1f} {hit:>5.1f}  {lim} (max downstream {r['max_downstream_name']} {r['max_downstream_util']:.2f})")
    lines.append("")


# ------------------------------------------------------------------ summary
def summary(df, out):
    lines = []
    # ---- run status: every job of the directory, failures and partial runs first
    lines.append(f"Run status: {int((df['status'] == 'ok').sum())} ok, {int((df['status'] == 'FAILED').sum())} FAILED (PROF data present, plotted, marked *), "
                 f"{int((df['status'] == 'NO DATA').sum())} NO DATA (skipped)")
    for _, r in df[df["status"] != "ok"].sort_values("name").iterrows():
        v = r.get("verdict", "")
        why = ""
        if isinstance(r.get("parse"), str):
            why = f" [{r['parse']}]"
        lines.append(f"  {r['status']:>7}  {r['name']}: {v if isinstance(v, str) and v else 'no verdict (crashed / killed / not run)'}{why}")
    lines.append("")
    dp = df[df["has_prof"]]
    for mode in sorted(int(x) for x in dp[(dp["profile"] == 2)]["mode"].dropna().unique()):
        p2 = p2main(dp, mode).sort_values(["L", "size"])
        if p2.empty:
            continue
        p2_table(lines, p2, mode)
    lines.append("")
    lines.append("End-to-end latency (ns, first beat accepted -> first TX beat): unloaded avg/p99 | saturated avg/p99")
    d = dp[(dp["profile"] == 2) & (dp["mode"] == 3) & ~dp["name"].str.contains("hbmdef|txbp|lat10") & dp["size"].notna()]
    f = lambda x, k: (f"{x[k].iloc[0]:.0f}" if len(x) and k in x and x[k].iloc[0] == x[k].iloc[0] else "n/a")  # noqa: E731
    for (L, sz), g in d.groupby(["L", "size"]):
        u = g[g["kind"] == "unloaded"]
        sa = g[g["kind"] == "saturated"]
        lines.append(f"  L={int(L)} {int(sz):>5} B: {f(u, 'lat_e2e_avg')}/{f(u, 'lat_e2e_p99')} | {f(sa, 'lat_e2e_avg')}/{f(sa, 'lat_e2e_p99')}")
    p3 = dp[(dp["profile"] == 3) & ~dp["name"].str.contains("dctrace|tags") & dp["size"].notna() & dp["fm"].notna() & dp["ec"].notna()]
    if len(p3) and "ccls_ret" in p3:
        lines.append("")
        lines.append("Profile 3: core cycles per packet (loop = sum of classes), spurious walks/pkt; lane cache (EC=1): lookups/pkt hit% victims/pkt fills/pkt rob fills-in-flight; * = run FAILED")
        for _, r in p3.sort_values(["size", "fm", "ec"]).iterrows():
            tot = sum(r.get(f"ccls_{k}", 0) for k in ("ret", "flush", "rdhaz", "dref", "dunc", "iref", "store", "fence", "other"))
            cachetxt = ""
            if int(r["ec"]) == 1 and r.get("cf_lookups_pp") == r.get("cf_lookups_pp"):
                cachetxt = (f" | cache {r['cf_lookups_pp']:.1f} lk hit {100 * r['cf_hit_rate']:.0f}% vict {r['cf_missd_pp']:.2f} fill {r.get('cffill_fill', float('nan')):.2f} "
                            f"rob {r.get('cfdepth_rob', float('nan')):.1f} fl {r.get('cfdepth_fills', float('nan')):.1f}")
            lines.append(f"  {int(r['size']):>5} B FM{int(r['fm'])} EC{int(r['ec'])}{'*' if r['status'] != 'ok' else ' '}: loop {tot:.0f} (ret {r['ccls_ret']:.0f} flush {r['ccls_flush']:.0f} rdhaz {r['ccls_rdhaz']:.0f} dref {r['ccls_dref']:.0f} "
                         f"dunc {r['ccls_dunc']:.0f} iref {r['ccls_iref']:.0f} store {r['ccls_store']:.0f} other {r['ccls_other']:.0f}) spurious walks {r.get('dcwhy_walk_spurious', float('nan')):.2f}{cachetxt}")
    txt = "\n".join(lines)
    open(os.path.join(out, "summary.txt"), "w").write(txt + "\n")
    print(txt)


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "."
    load_cache_cfg(out)
    df = load(out)
    if df.empty:
        print("no results in", out)
        return 1
    df.to_csv(os.path.join(out, "profile.csv"), index=False)
    # CE core of the runs (meta "core=", PROF cfg "core="; runs before vex2 support have neither: VexRiscv)
    cores = set(col(df, "core", "").dropna()) | set(col(df, "cfg_core", "").dropna())
    cores = {c for c in cores if c} or {"vex"}
    COMP_LABEL["ce"] = "CE loop (" + " + ".join(CORE_NAME.get(c, c) for c in sorted(cores)) + ")"
    dp = df[df["has_prof"]].copy()   # plots: runs with PROF data only (failed-check runs are marked * where labels allow)
    for t in ("dark",):
        p2m = dp[(dp["profile"] == 2) & (dp["kind"] == "saturated")]["mode"].dropna().unique()
        for m in sorted(int(x) for x in p2m):
            fig_throughput(dp, out, t, "gbps", m)
            fig_throughput(dp, out, t, "mpps", m)
            fig_cache(dp, out, t, m)
            fig_ce_cycles(dp, out, t, m)
        fig_cache_matrix(dp, out, t, sorted(int(x) for x in p2m))
        fig_cache_missratio(dp, out, t, sorted(int(x) for x in p2m))
        fig_latency(dp, out, t)
        fig_stages(dp, out, t, "ns")
        fig_stages(dp, out, t, "cycles")
        fig_p3(dp, out, t)
    summary(df, out)
    print("written:", os.path.join(out, "profile.csv"), "and plots in", out)
    return 0


if __name__ == "__main__":
    sys.exit(main())

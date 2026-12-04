#!/usr/bin/env python3
# gen_cache_tb_filelist.py: RTL file list of cache_axi_wrapper (for tb_cache_subsystem.sv), absolute paths, dependency order.
# Reuses the resolver of gen_ce_filelist.py (so new cache_subsystem/*.sv files are picked up automatically).
# usage: gen_cache_tb_filelist.py <outdir> ; writes <outdir>/rtl.f and <outdir>/inc.f
import os, sys
sys.dont_write_bytecode = True
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, '..', '..'))     # hw/reconic/compute
import gen_ce_filelist as g
out = os.path.abspath(sys.argv[1]); os.makedirs(out, exist_ok=True)
root = os.path.normpath(os.path.join(here, '..', 'cache_axi_wrapper.sv'))
dummy = os.path.join(out, 'empty.sv'); open(dummy, 'w').close()
g.CE_TOP['vex'] = root          # the "compute engine" check is satisfied by the root itself
hdl, inc = g.collect('vex', dummy, dummy, [root])
hdl = [f for f in hdl if f != dummy]
open(os.path.join(out, 'rtl.f'), 'w').write(''.join(f + '\n' for f in hdl))
open(os.path.join(out, 'inc.f'), 'w').write(''.join('+incdir+' + d + '\n' for d in inc))
print('INFO: %d RTL files, %d include dirs' % (len(hdl), len(inc)))

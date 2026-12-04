# DPA firmware

- `../../platform/dpa_desc_map.h`: desc_mem layout, descriptor helpers (mirrors `dpa_pkg.sv`), shared with the bootroms in `sw/dpa/bootrom/<core>` (`-I../../platform`).
- `crt0.S`, `link.ld`, `main.c`: loopback payload (256 RX entries, 128 TX entries: RX/TX entries do not pair by index, see main.c), linked at 0x8001_0000 (hart 0 only).
- `make` builds `build/dpa_loopback.{elf,bin,hex}`. Load the image into HBM at `(LANE_ID<<31)|0x10000`, then write the mailbox: word0 = 0x80010000, word1 = 0xB0070001.
- Rules: tag word written last, firmware never modifies a VALID TX entry, buffers 64 B aligned.

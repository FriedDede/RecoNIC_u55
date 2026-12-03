// ReCoNIC DPA bootrom platform header (core independent).
// Lane desc_mem / mailbox map comes from dpa_desc_map.h.
#ifndef DPA_PLATFORM_H
#define DPA_PLATFORM_H

#include "dpa_desc_map.h"

// dram address space (payload at DRAM_BASE + DRAM_PAYLOAD_OFFSET, see payloads/)
#define DRAM_BASE           0x80000000
#define DRAM_PAYLOAD_OFFSET 0x10000
#define DRAM_SIZE           0x20000000 // 512MB per core

#endif

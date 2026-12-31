// The UI upload remains available for transformed pictures and cache misses.
// A canvas keeps only the identity of a decode, never borrowed plate storage.
#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct {
  uint64_t host, handle, serial;
  uint32_t w, h;
} BsSequenceLayer;

#pragma GCC visibility push(hidden)
void bs_sequence_bind(uint32_t slot, BsSequenceLayer layer);
bool bs_sequence_linear(BsSequenceLayer layer, float *out);
#pragma GCC visibility pop

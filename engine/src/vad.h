#pragma once

#include <cstddef>
#include <cstdint>
#include <vector>

namespace pcm2text {

struct VadConfig {
    int sample_rate = 16000;
    int frame_ms = 20;
    float rms_threshold = 0.01f;       // -40 dBFS
    int min_gap_ms = 200;              // fill active gaps up to this length
    int min_island_ms = 100;           // drop active islands shorter than this
    int hangover_ms = 100;             // extend active regions on both sides
    int64_t split_threshold_ms = 600000;  // split only when duration is above this
    int max_chunk_ms = 180000;         // target upper bound per chunk
    int split_window_ms = 2000;        // lowest-energy search window for long speech
};

struct AudioChunk {
    size_t start = 0;  // sample offset
    size_t count = 0;  // sample count
};

struct VadResult {
    bool applied = false;
    int64_t duration_ms = 0;
    std::vector<AudioChunk> chunks;
};

// Splits 16 kHz mono float PCM into speech chunks when duration is longer
// than split_threshold_ms. Silences between phrases are used as cut points;
// uninterrupted speech longer than max_chunk_ms is cut at the lowest-energy
// frame inside a small window before the limit. Inputs at or below the
// threshold are returned as a single full-length chunk with applied=false.
VadResult split_audio(const std::vector<float>& pcm, const VadConfig& cfg);

}  // namespace pcm2text

#include "vad.h"

#include <algorithm>
#include <cmath>

namespace pcm2text {
namespace {

struct Region {
    size_t start = 0;
    size_t end = 0;
};

}  // namespace

VadResult split_audio(const std::vector<float>& pcm, const VadConfig& cfg) {
    VadResult result;
    const size_t total = pcm.size();
    if (cfg.sample_rate <= 0 || cfg.frame_ms <= 0) {
        return result;
    }
    result.duration_ms = static_cast<int64_t>(
        static_cast<uint64_t>(total) * 1000u /
        static_cast<uint64_t>(cfg.sample_rate));
    if (total == 0) {
        return result;
    }
    if (result.duration_ms <= cfg.split_threshold_ms) {
        result.applied = false;
        result.chunks.push_back({0, total});
        return result;
    }
    result.applied = true;

    const size_t frame =
        static_cast<size_t>(cfg.sample_rate) * static_cast<size_t>(cfg.frame_ms) /
        1000u;
    if (frame == 0) {
        result.chunks.push_back({0, total});
        return result;
    }
    const size_t frame_count = (total + frame - 1) / frame;
    std::vector<double> rms(frame_count, 0.0);
    std::vector<bool> active(frame_count, false);
    for (size_t f = 0; f < frame_count; ++f) {
        const size_t begin = f * frame;
        const size_t len = std::min(frame, total - begin);
        double sum = 0.0;
        for (size_t i = 0; i < len; ++i) {
            const double v = static_cast<double>(pcm[begin + i]);
            sum += v * v;
        }
        rms[f] = len > 0 ? std::sqrt(sum / static_cast<double>(len)) : 0.0;
        active[f] = rms[f] >= static_cast<double>(cfg.rms_threshold);
    }

    const size_t ms_per_frame = static_cast<size_t>(cfg.frame_ms);

    // Fill short inactive gaps between active frames.
    const size_t min_gap_frames =
        static_cast<size_t>(std::max(0, cfg.min_gap_ms)) / ms_per_frame;
    size_t i = 0;
    while (i < frame_count) {
        if (active[i]) {
            ++i;
            continue;
        }
        const size_t gap_start = i;
        while (i < frame_count && !active[i]) ++i;
        const size_t gap_end = i;
        const bool has_left = gap_start > 0 && active[gap_start - 1];
        const bool has_right = gap_end < frame_count && active[gap_end];
        if (has_left && has_right && (gap_end - gap_start) <= min_gap_frames) {
            for (size_t k = gap_start; k < gap_end; ++k) active[k] = true;
        }
    }

    // Drop active islands shorter than the minimum duration.
    const size_t min_island_frames =
        static_cast<size_t>(std::max(0, cfg.min_island_ms)) / ms_per_frame;
    i = 0;
    while (i < frame_count) {
        if (!active[i]) {
            ++i;
            continue;
        }
        const size_t run_start = i;
        while (i < frame_count && active[i]) ++i;
        if (min_island_frames > 0 && (i - run_start) < min_island_frames) {
            for (size_t k = run_start; k < i; ++k) active[k] = false;
        }
    }

    // Extract active regions extended by the hangover, merging overlaps.
    const size_t hangover_frames =
        static_cast<size_t>(std::max(0, cfg.hangover_ms)) / ms_per_frame;
    std::vector<Region> regions;
    i = 0;
    while (i < frame_count) {
        if (!active[i]) {
            ++i;
            continue;
        }
        const size_t run_start = i;
        while (i < frame_count && active[i]) ++i;
        const size_t ext_start =
            run_start > hangover_frames ? run_start - hangover_frames : 0;
        const size_t ext_end = std::min(frame_count, i + hangover_frames);
        Region region;
        region.start = ext_start * frame;
        region.end = std::min(total, ext_end * frame);
        if (region.end <= region.start) continue;
        if (!regions.empty() && region.start <= regions.back().end) {
            regions.back().end = std::max(regions.back().end, region.end);
        } else {
            regions.push_back(region);
        }
    }
    if (regions.empty()) {
        return result;
    }

    const size_t max_samples =
        static_cast<size_t>(std::max(1, cfg.max_chunk_ms)) *
        static_cast<size_t>(cfg.sample_rate) / 1000u;
    const size_t split_window_samples =
        static_cast<size_t>(std::max(0, cfg.split_window_ms)) *
        static_cast<size_t>(cfg.sample_rate) / 1000u;

    // Split uninterrupted speech that exceeds the chunk limit at the
    // lowest-energy frame inside a window just before the limit.
    std::vector<Region> refined;
    refined.reserve(regions.size());
    for (const Region& region : regions) {
        Region current = region;
        while (current.end - current.start > max_samples) {
            const size_t target = current.start + max_samples;
            size_t window_start =
                target > split_window_samples ? target - split_window_samples : 0;
            if (window_start < current.start) window_start = current.start;
            const size_t first_frame = window_start / frame;
            size_t limit_frame = target / frame;
            if (limit_frame > frame_count) limit_frame = frame_count;
            bool found = false;
            size_t best_frame = 0;
            double best_rms = 0.0;
            for (size_t f = first_frame; f < limit_frame; ++f) {
                const size_t cut_sample = f * frame;
                if (cut_sample <= current.start || cut_sample >= current.end) {
                    continue;
                }
                if (cut_sample > target) break;
                if (!found || rms[f] < best_rms) {
                    best_rms = rms[f];
                    best_frame = f;
                    found = true;
                }
            }
            size_t cut = 0;
            if (found) cut = best_frame * frame;
            if (cut <= current.start || cut >= current.end ||
                cut - current.start > max_samples) {
                cut = target;
                if (cut >= current.end) cut = current.start + (current.end - current.start) / 2;
            }
            if (cut <= current.start) break;
            refined.push_back({current.start, cut});
            current.start = cut;
        }
        if (current.end > current.start) {
            refined.push_back(current);
        }
    }

    // Group regions into chunks no longer than max_samples, cutting at the
    // middle of each separating silence gap.
    size_t idx = 0;
    while (idx < refined.size()) {
        const size_t chunk_start = refined[idx].start;
        size_t j = idx;
        while (j + 1 < refined.size() &&
               refined[j + 1].end - chunk_start <= max_samples) {
            ++j;
        }
        size_t chunk_end = 0;
        if (j + 1 < refined.size()) {
            const size_t current_end = refined[j].end;
            size_t next_start = refined[j + 1].start;
            if (next_start < current_end) next_start = current_end;
            chunk_end = current_end + (next_start - current_end) / 2;
            const size_t cap = chunk_start + max_samples;
            if (chunk_end > cap) chunk_end = cap;
            if (chunk_end > next_start) chunk_end = next_start;
            if (chunk_end < current_end) chunk_end = current_end;
        } else {
            chunk_end = refined[j].end;
        }
        if (chunk_end > total) chunk_end = total;
        if (chunk_end > chunk_start) {
            result.chunks.push_back({chunk_start, chunk_end - chunk_start});
        }
        idx = j + 1;
    }
    return result;
}

}  // namespace pcm2text

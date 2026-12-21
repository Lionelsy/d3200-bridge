// Offline unit tests for the energy VAD segmentation module.
// Links only engine/src/vad.cpp; no network, model libraries or weights.
#include "vad.h"

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <string>
#include <vector>

namespace {

int g_failures = 0;

void check(bool condition, const std::string& label,
           const std::string& detail = std::string()) {
    if (!condition) {
        ++g_failures;
        std::printf("FAIL %s %s\n", label.c_str(), detail.c_str());
    }
}

std::string num(long long value) { return std::to_string(value); }

constexpr size_t kSampleRate = 16000;
constexpr size_t kCycleSamples = 56000;  // 2.0 s tone + 1.5 s silence
constexpr size_t kToneSamples = 32000;
constexpr float kSpeechAmp = 0.2f;

std::vector<float> periodic_audio(int seconds) {
    const size_t total = static_cast<size_t>(seconds) * kSampleRate;
    std::vector<float> pcm(total, 0.0f);
    for (size_t start = 0; start < total; start += kCycleSamples) {
        const size_t end = std::min(total, start + kToneSamples);
        for (size_t i = start; i < end; ++i) pcm[i] = kSpeechAmp;
    }
    return pcm;
}

std::vector<float> continuous_audio(int seconds) {
    return std::vector<float>(static_cast<size_t>(seconds) * kSampleRate,
                              kSpeechAmp);
}

std::vector<float> silent_audio(int seconds) {
    return std::vector<float>(static_cast<size_t>(seconds) * kSampleRate, 0.0f);
}

pcm2text::VadConfig default_config() {
    pcm2text::VadConfig cfg;
    cfg.sample_rate = 16000;
    cfg.split_threshold_ms = 600000;
    cfg.max_chunk_ms = 180000;
    return cfg;
}

bool valid_chunks(const pcm2text::VadResult& result, size_t total,
                  std::string& why) {
    if (result.chunks.empty()) {
        why = "no chunks";
        return false;
    }
    size_t previous_end = 0;
    for (size_t i = 0; i < result.chunks.size(); ++i) {
        const pcm2text::AudioChunk& chunk = result.chunks[i];
        if (chunk.count == 0) {
            why = "zero count at chunk " + num(static_cast<long long>(i));
            return false;
        }
        if (chunk.start >= total || chunk.start + chunk.count > total) {
            why = "out of range at chunk " + num(static_cast<long long>(i));
            return false;
        }
        if (i > 0 && chunk.start < previous_end) {
            why = "overlap at chunk " + num(static_cast<long long>(i));
            return false;
        }
        previous_end = chunk.start + chunk.count;
    }
    return true;
}

void test_short_and_threshold() {
    {
        std::vector<float> pcm = periodic_audio(6);
        const pcm2text::VadResult result =
            pcm2text::split_audio(pcm, default_config());
        check(!result.applied, "short_not_applied");
        check(result.duration_ms == 6000, "short_duration",
              num(result.duration_ms));
        check(result.chunks.size() == 1, "short_single_chunk",
              num(static_cast<long long>(result.chunks.size())));
        if (result.chunks.size() == 1) {
            check(result.chunks[0].start == 0 &&
                      result.chunks[0].count == pcm.size(),
                  "short_full_range");
        }
    }
    {
        // Exactly 10 minutes is not "more than 10 minutes".
        std::vector<float> pcm = periodic_audio(600);
        const pcm2text::VadResult result =
            pcm2text::split_audio(pcm, default_config());
        check(!result.applied, "ten_minutes_not_applied");
        check(result.duration_ms == 600000, "ten_minutes_duration",
              num(result.duration_ms));
        check(result.chunks.size() == 1, "ten_minutes_single_chunk",
              num(static_cast<long long>(result.chunks.size())));
        if (result.chunks.size() == 1) {
            check(result.chunks[0].start == 0 &&
                      result.chunks[0].count == pcm.size(),
                  "ten_minutes_full_range");
        }
    }
}

void test_periodic_split() {
    std::vector<float> pcm = periodic_audio(665);
    const size_t total = pcm.size();
    const pcm2text::VadResult result =
        pcm2text::split_audio(pcm, default_config());
    check(result.applied, "periodic_applied");
    check(result.duration_ms == 665000, "periodic_duration",
          num(result.duration_ms));
    check(result.chunks.size() >= 2, "periodic_multiple_chunks",
          num(static_cast<long long>(result.chunks.size())));
    std::string why;
    check(valid_chunks(result, total, why), "periodic_valid_chunks", why);
    if (!result.chunks.empty()) {
        check(result.chunks[0].start == 0, "periodic_first_starts_at_zero",
              num(static_cast<long long>(result.chunks[0].start)));
    }
    size_t covered = 0;
    for (size_t i = 0; i < result.chunks.size(); ++i) {
        const pcm2text::AudioChunk& chunk = result.chunks[i];
        covered += chunk.count;
        const size_t end = chunk.start + chunk.count;
        // Every chunk boundary must fall in the 1.5 s silence part of the
        // 2 s tone + 1.5 s silence cycle [32000, 56000).
        const size_t phase = end % kCycleSamples;
        check(phase >= kToneSamples && phase < kCycleSamples,
              "periodic_cut_in_silence",
              "chunk=" + num(static_cast<long long>(i)) +
                  " phase=" + num(static_cast<long long>(phase)) +
                  " end=" + num(static_cast<long long>(end)));
    }
    check(covered < total, "periodic_drops_silence",
          "covered=" + num(static_cast<long long>(covered)) +
              " total=" + num(static_cast<long long>(total)));
    check(covered > total / 2, "periodic_covers_speech",
          "covered=" + num(static_cast<long long>(covered)) +
              " total=" + num(static_cast<long long>(total)));
}

void test_continuous_split() {
    std::vector<float> pcm = continuous_audio(650);
    const size_t total = pcm.size();
    const pcm2text::VadResult result =
        pcm2text::split_audio(pcm, default_config());
    check(result.applied, "continuous_applied");
    check(result.duration_ms == 650000, "continuous_duration",
          num(result.duration_ms));
    check(result.chunks.size() >= 2, "continuous_multiple_chunks",
          num(static_cast<long long>(result.chunks.size())));
    std::string why;
    check(valid_chunks(result, total, why), "continuous_valid_chunks", why);
    size_t covered = 0;
    for (size_t i = 0; i < result.chunks.size(); ++i) {
        covered += result.chunks[i].count;
        if (i > 0) {
            const pcm2text::AudioChunk& previous = result.chunks[i - 1];
            const pcm2text::AudioChunk& current = result.chunks[i];
            check(previous.start + previous.count == current.start,
                  "continuous_contiguous",
                  num(static_cast<long long>(i)));
        }
    }
    check(covered == total, "continuous_keeps_all_samples",
          "covered=" + num(static_cast<long long>(covered)) +
              " total=" + num(static_cast<long long>(total)));
}

void test_custom_limit_split() {
    // Server-side model max_audio_ms clamps lower the VAD threshold and chunk
    // limit below the normal 10-minute / 180 s defaults.
    pcm2text::VadConfig cfg = default_config();
    cfg.split_threshold_ms = 27000;
    cfg.max_chunk_ms = 27000;
    std::vector<float> pcm = continuous_audio(45);
    const pcm2text::VadResult result = pcm2text::split_audio(pcm, cfg);
    check(result.applied, "custom_limit_applied");
    check(result.duration_ms == 45000, "custom_limit_duration",
          num(result.duration_ms));
    check(result.chunks.size() >= 2, "custom_limit_multiple_chunks",
          num(static_cast<long long>(result.chunks.size())));
    std::string why;
    check(valid_chunks(result, pcm.size(), why), "custom_limit_valid_chunks",
          why);
    const size_t max_samples = 27000 * kSampleRate / 1000;
    size_t covered = 0;
    for (size_t i = 0; i < result.chunks.size(); ++i) {
        const pcm2text::AudioChunk& chunk = result.chunks[i];
        covered += chunk.count;
        check(chunk.count <= max_samples, "custom_limit_chunk_size",
              "chunk=" + num(static_cast<long long>(i)) +
                  " count=" + num(static_cast<long long>(chunk.count)));
    }
    check(covered == pcm.size(), "custom_limit_keeps_all_samples",
          "covered=" + num(static_cast<long long>(covered)) +
              " total=" + num(static_cast<long long>(pcm.size())));
}

void test_all_silence() {
    std::vector<float> pcm = silent_audio(620);
    const pcm2text::VadResult result =
        pcm2text::split_audio(pcm, default_config());
    check(result.applied, "silence_applied");
    check(result.duration_ms == 620000, "silence_duration",
          num(result.duration_ms));
    check(result.chunks.empty(), "silence_empty_chunks",
          num(static_cast<long long>(result.chunks.size())));
}

}  // namespace

int main() {
    test_short_and_threshold();
    test_periodic_split();
    test_continuous_split();
    test_custom_limit_split();
    test_all_silence();
    if (g_failures != 0) {
        std::printf("%d VAD checks failed\n", g_failures);
        return 1;
    }
    std::printf("All VAD unit checks passed\n");
    return 0;
}

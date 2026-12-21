#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <vector>

namespace pcm2text {

// Parses a 16 kHz mono PCM16 RIFF/WAVE buffer into normalized float samples.
// Rejects any other format, channel count, sample rate, bit depth or container
// shape (fail-closed). Error messages are fixed strings safe for JSON output.
bool parse_wav_16k_mono_pcm16(const uint8_t* data, size_t size,
                              std::vector<float>& out, std::string& error);

}  // namespace pcm2text

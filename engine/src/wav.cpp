#include "wav.h"

#include <cstring>

namespace pcm2text {
namespace {

uint16_t read_u16(const uint8_t* p) {
    return static_cast<uint16_t>(static_cast<uint16_t>(p[0]) |
                                 (static_cast<uint16_t>(p[1]) << 8));
}

uint32_t read_u32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

bool tag_equals(const uint8_t* p, const char* tag) {
    return std::memcmp(p, tag, 4) == 0;
}

}  // namespace

bool parse_wav_16k_mono_pcm16(const uint8_t* data, size_t size,
                              std::vector<float>& out, std::string& error) {
    out.clear();
    if (data == nullptr || size < 12) {
        error = "WAV is too short";
        return false;
    }
    if (!tag_equals(data, "RIFF") || !tag_equals(data + 8, "WAVE")) {
        error = "expected RIFF/WAVE container";
        return false;
    }

    bool have_fmt = false;
    bool have_data = false;
    uint64_t data_offset = 0;
    uint64_t data_size = 0;

    uint64_t offset = 12;
    while (offset + 8 <= static_cast<uint64_t>(size)) {
        const uint8_t* header = data + offset;
        const uint32_t chunk_size = read_u32(header + 4);
        const uint64_t payload = offset + 8;
        if (payload + chunk_size > static_cast<uint64_t>(size)) {
            error = "truncated WAV chunk";
            return false;
        }
        if (tag_equals(header, "fmt ")) {
            if (chunk_size < 16) {
                error = "invalid WAV fmt chunk";
                return false;
            }
            const uint8_t* fmt = data + payload;
            const uint16_t audio_format = read_u16(fmt);
            const uint16_t channels = read_u16(fmt + 2);
            const uint32_t sample_rate = read_u32(fmt + 4);
            const uint16_t block_align = read_u16(fmt + 12);
            const uint16_t bits = read_u16(fmt + 14);
            if (audio_format != 1) {
                error = "expected PCM WAV (format 1)";
                return false;
            }
            if (channels != 1) {
                error = "expected mono WAV";
                return false;
            }
            if (sample_rate != 16000) {
                error = "expected 16 kHz WAV";
                return false;
            }
            if (bits != 16 || block_align != 2) {
                error = "expected 16-bit PCM WAV";
                return false;
            }
            have_fmt = true;
        } else if (tag_equals(header, "data")) {
            if (chunk_size == 0) {
                error = "empty WAV data";
                return false;
            }
            if ((chunk_size & 1u) != 0) {
                error = "invalid WAV data size";
                return false;
            }
            data_offset = payload;
            data_size = chunk_size;
            have_data = true;
        }
        uint64_t advance = 8 + static_cast<uint64_t>(chunk_size);
        if ((chunk_size & 1u) != 0) advance += 1;
        if (offset + advance > static_cast<uint64_t>(size)) {
            if ((chunk_size & 1u) != 0 &&
                offset + 8 + static_cast<uint64_t>(chunk_size) ==
                    static_cast<uint64_t>(size)) {
                offset = static_cast<uint64_t>(size);
                break;
            }
            error = "truncated WAV chunk";
            return false;
        }
        offset += advance;
    }

    if (!have_fmt) {
        error = "missing WAV fmt chunk";
        return false;
    }
    if (!have_data) {
        error = "missing WAV data chunk";
        return false;
    }
    const size_t count = static_cast<size_t>(data_size / 2);
    if (count == 0) {
        error = "empty WAV data";
        return false;
    }
    out.resize(count);
    const uint8_t* samples = data + data_offset;
    for (size_t i = 0; i < count; ++i) {
        const int16_t value = static_cast<int16_t>(read_u16(samples + i * 2));
        out[i] = static_cast<float>(value) / 32768.0f;
    }
    return true;
}

}  // namespace pcm2text

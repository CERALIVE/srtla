#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <unordered_map>
#include <utility>

namespace srtla::utils {

struct NakHashEntry {
    uint64_t timestamp_ms = 0;
    int repeat_count = 0;
};

class NakDeduplicator {
public:
    static uint64_t hash_nak_payload(const uint8_t *buffer, int length, int prefix_bytes = -1);
    template <typename Cache>
    static bool should_accept_nak(Cache &cache, typename Cache::key_type key, uint64_t current_time_ms) {
        auto it = cache.find(key);
        if (it != cache.end()) {
            return accept_repeat(it->second, current_time_ms);
        }
        // Bound full datagrams to 256 MTUs per group. Forgetting an old
        // report can only forward an extra repeat, never hide a new loss.
        if (cache.size() >= 256) {
            cache.erase(std::min_element(cache.begin(), cache.end(), [](const auto &a, const auto &b) {
                return a.second.timestamp_ms < b.second.timestamp_ms;
            }));
        }
        cache.emplace(std::move(key), NakHashEntry{current_time_ms, 0});
        return true;
    }

private:
    static bool accept_repeat(NakHashEntry &entry, uint64_t current_time_ms);
    static constexpr uint64_t FNV_OFFSET_BASIS = 1469598103934665603ull;
    static constexpr uint64_t FNV_PRIME = 1099511628211ull;
    static constexpr uint64_t SUPPRESS_MS = 100;
    static constexpr int MAX_REPEATS = 1;
};

} // namespace srtla::utils

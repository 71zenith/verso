#pragma once

#include "doc/doc_backend.hpp"

#include <cstddef>
#include <list>
#include <unordered_map>
#include <unordered_set>

namespace lr {

// Main-thread-only LRU of decoded tiles shared by MuPDF and CBZ backends.
// An epoch is bumped on clear() so results from jobs dispatched before a
// reload/CSS change can be discarded in their main-thread completion callback.
class TileCache {
public:
    explicit TileCache(size_t max_bytes) : max_bytes_(max_bytes) {}
    ~TileCache() { clear(); }

    TileCache(const TileCache &) = delete;
    TileCache &operator=(const TileCache &) = delete;

    void clear() {
        for (auto &entry : lru_) {
            if (entry.texture) {
                g_object_unref(entry.texture);
                entry.texture = nullptr;
            }
        }
        lru_.clear();
        map_.clear();
        ++epoch_;
        in_flight_.clear();
        failed_.clear();
        bytes_used_ = 0;
    }

    uint64_t epoch() const { return epoch_; }

    bool is_failed(const TileKey &key) const { return failed_.contains(key); }
    bool is_in_flight(const TileKey &key) const { return in_flight_.contains(key); }

    // Registers a request and returns the epoch its completion must match.
    uint64_t begin_request(const TileKey &key) {
        in_flight_.insert(key);
        return epoch_;
    }
    void finish_request(const TileKey &key) { in_flight_.erase(key); }
    void mark_failed(const TileKey &key) { failed_.insert(key); }

    // Returns an existing texture and promotes the entry to MRU, or nullptr.
    GdkTexture *lookup(const TileKey &key) {
        auto it = map_.find(key);
        if (it == map_.end()) return nullptr;
        lru_.splice(lru_.begin(), lru_, it->second);
        return it->second->texture;
    }

    // Inserts (or replaces) a decoded texture. Takes ownership of `texture`.
    void insert(const TileKey &key, GdkTexture *texture, size_t bytes) {
        if (auto old = map_.find(key); old != map_.end()) {
            bytes_used_ -= old->second->bytes;
            if (old->second->texture) g_object_unref(old->second->texture);
            lru_.erase(old->second);
            map_.erase(old);
        }
        lru_.push_front(Entry{key, texture, bytes});
        map_[key] = lru_.begin();
        bytes_used_ += bytes;
        evict_if_needed();
    }

private:
    struct Entry {
        TileKey key;
        GdkTexture *texture = nullptr;
        size_t bytes = 0;
    };

    void evict_if_needed() {
        while (bytes_used_ > max_bytes_ && !lru_.empty()) {
            auto &back = lru_.back();
            map_.erase(back.key);
            bytes_used_ -= back.bytes;
            if (back.texture) {
                g_object_unref(back.texture);
                back.texture = nullptr;
            }
            lru_.pop_back();
        }
    }

    size_t max_bytes_ = 0;
    std::list<Entry> lru_;
    std::unordered_map<TileKey, std::list<Entry>::iterator, TileKeyHash> map_;
    std::unordered_set<TileKey, TileKeyHash> in_flight_;
    std::unordered_set<TileKey, TileKeyHash> failed_;
    uint64_t epoch_ = 0;
    size_t bytes_used_ = 0;
};

} // namespace lr

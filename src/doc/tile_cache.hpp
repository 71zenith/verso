#pragma once

#include "doc/doc_backend.hpp"

#include <cstddef>
#include <functional>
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

    // Main-thread completion of a tile request. Consumes `gbytes` in all cases.
    // `current_gen` is the backend's layout generation; a mismatch discards a
    // result prepared for an older generation. A stale epoch means clear()
    // already ran, so the request bookkeeping was reset with it.
    void complete_request(const TileKey &key, GBytes *gbytes, int out_w, int out_h,
                          uint64_t epoch, uint64_t current_gen,
                          std::function<void()> on_ready) {
        if (epoch != epoch_) {
            if (gbytes) g_bytes_unref(gbytes);
            return;
        }
        finish_request(key);

        bool ok = gbytes && out_w > 0 && out_h > 0 && key.gen == current_gen;
        if (ok) {
            GdkTexture *tex = gdk_memory_texture_new(
                out_w, out_h, GDK_MEMORY_R8G8B8A8, gbytes, static_cast<gsize>(out_w) * 4);
            if (!tex) {
                ok = false;
            } else {
                insert(key, tex, static_cast<size_t>(out_w) * static_cast<size_t>(out_h) * 4);
            }
        }
        if (gbytes) g_bytes_unref(gbytes);

        if (!ok) {
            // No on_ready on failure: a redraw would re-request this tile immediately.
            mark_failed(key);
            return;
        }
        if (on_ready) on_ready();
    }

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

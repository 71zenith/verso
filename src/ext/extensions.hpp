#pragma once

#include "core/types.hpp"
#include "janet/vm.hpp"

#include <janet.h>

#include <unordered_map>

namespace lr {

// Main-thread-only registry for Janet callbacks referenced by background worker tasks via POD uint64_t IDs.
class MainCallbackStore {
public:
    static MainCallbackStore &instance() {
        static MainCallbackStore inst;
        return inst;
    }

    uint64_t store(Janet val) {
        if (janet_checktype(val, JANET_NIL)) return 0;
        uint64_t id = next_handle_id();
        map_.emplace(id, JanetRoot(val));
        return id;
    }

    JanetRoot get(uint64_t id) {
        if (id == 0) return {};
        auto it = map_.find(id);
        return it == map_.end() ? JanetRoot{} : it->second;
    }

    JanetRoot take(uint64_t id) {
        if (id == 0) return {};
        auto it = map_.find(id);
        if (it == map_.end()) return {};
        JanetRoot out = std::move(it->second);
        map_.erase(it);
        return out;
    }

    void erase(uint64_t id) {
        if (id != 0) map_.erase(id);
    }

    void clear() { map_.clear(); }

private:
    MainCallbackStore() = default;
    std::unordered_map<uint64_t, JanetRoot> map_;
};

void register_http_ext(JanetTable *env);
void register_http_batch_ext(JanetTable *env);
void register_json_ext(JanetTable *env);
void register_fs_watch_ext(JanetTable *env);
void register_fuzzy_ext(JanetTable *env);
void register_img_ext(JanetTable *env);
void register_zip_ext(JanetTable *env);
void register_crypto_ext(JanetTable *env);
void register_hash_ext(JanetTable *env);
void register_zip_write_ext(JanetTable *env);
void register_portal_ext(JanetTable *env);
void register_ocr_ext(JanetTable *env);
void register_discord_ext(JanetTable *env);
void register_audio_ext(JanetTable *env);
void shutdown_audio_ext();
void register_proc_ext(JanetTable *env);
void shutdown_proc_ext();

} // namespace lr

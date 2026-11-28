#include "ext/extensions.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"

#include "miniaudio.h"

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <numbers>
#include <string>
#include <vector>

namespace lr {

namespace {

enum class PlaybackStatus {
    Stopped = 0,
    Playing = 1,
    Paused = 2,
};

struct SoundEndCtx {
    uint64_t gen = 0;
    uint64_t cb_id = 0;
};

class AudioEngine {
public:
    static AudioEngine &instance() {
        static AudioEngine inst;
        return inst;
    }

    ~AudioEngine() { shutdown(); }

    bool load(const std::string &path, Janet on_end_val) {
        std::lock_guard lk(mu_);
        unload_sound_locked();
        if (!ensure_engine_locked()) return false;

        ma_result rc = ma_sound_init_from_file(
            &engine_, path.c_str(),
            MA_SOUND_FLAG_STREAM | MA_SOUND_FLAG_NO_SPATIALIZATION,
            nullptr, nullptr, &sound_);
        if (rc != MA_SUCCESS) {
            return false;
        }
        sound_loaded_ = true;
        path_ = path;

        ma_uint32 sr = 0;
        if (ma_sound_get_data_format(&sound_, nullptr, nullptr, &sr, nullptr, 0) != MA_SUCCESS || sr == 0) {
            sr = ma_engine_get_sample_rate(&engine_);
        }
        sample_rate_ = sr > 0 ? sr : 48000;

        ma_uint64 len = 0;
        if (ma_sound_get_length_in_pcm_frames(&sound_, &len) == MA_SUCCESS) {
            total_frames_ = len;
            duration_ms_ = static_cast<int64_t>(
                std::llround(static_cast<double>(len) * 1000.0 / static_cast<double>(sample_rate_)));
        } else {
            total_frames_ = 0;
            duration_ms_ = 0;
        }

        ma_sound_set_pitch(&sound_, static_cast<float>(speed_));

        uint64_t gen = load_gen_.load(std::memory_order_acquire);
        if (janet_checktype(on_end_val, JANET_FUNCTION)) {
            on_end_cb_id_ = MainCallbackStore::instance().store(on_end_val);
        }
        end_ctx_ = std::make_unique<SoundEndCtx>(SoundEndCtx{gen, on_end_cb_id_});
        ma_sound_set_end_callback(&sound_, &AudioEngine::on_end_trampoline, end_ctx_.get());

        status_.store(PlaybackStatus::Stopped, std::memory_order_release);
        return true;
    }

    bool play() {
        std::lock_guard lk(mu_);
        if (!sound_loaded_) return false;
        if (ma_sound_at_end(&sound_)) {
            ma_sound_seek_to_pcm_frame(&sound_, 0);
        }
        if (ma_sound_start(&sound_) != MA_SUCCESS) return false;
        status_.store(PlaybackStatus::Playing, std::memory_order_release);
        return true;
    }

    bool pause() {
        std::lock_guard lk(mu_);
        if (!sound_loaded_) return false;
        ma_sound_stop(&sound_);
        status_.store(PlaybackStatus::Paused, std::memory_order_release);
        return true;
    }

    bool stop() {
        std::lock_guard lk(mu_);
        if (!sound_loaded_) return false;
        ma_sound_stop(&sound_);
        ma_sound_seek_to_pcm_frame(&sound_, 0);
        status_.store(PlaybackStatus::Stopped, std::memory_order_release);
        return true;
    }

    bool seek_ms(int64_t ms) {
        std::lock_guard lk(mu_);
        if (!sound_loaded_ || sample_rate_ == 0) return false;
        int64_t clamped = std::clamp<int64_t>(ms, 0, duration_ms_);
        double f = (static_cast<double>(clamped) * static_cast<double>(sample_rate_)) / 1000.0;
        ma_uint64 frame = static_cast<ma_uint64>(std::llround(std::max(0.0, f)));
        if (total_frames_ > 0 && frame > total_frames_) frame = total_frames_;
        if (ma_sound_seek_to_pcm_frame(&sound_, frame) != MA_SUCCESS) return false;
        if (status_.load(std::memory_order_acquire) == PlaybackStatus::Stopped && clamped > 0) {
            status_.store(PlaybackStatus::Paused, std::memory_order_release);
        }
        return true;
    }

    int64_t position_ms() {
        std::lock_guard lk(mu_);
        if (!sound_loaded_ || sample_rate_ == 0) return 0;
        ma_uint64 cur = 0;
        if (ma_sound_get_cursor_in_pcm_frames(&sound_, &cur) != MA_SUCCESS) return 0;
        double ms = (static_cast<double>(cur) * 1000.0) / static_cast<double>(sample_rate_);
        int64_t val = static_cast<int64_t>(std::llround(ms));
        if (duration_ms_ > 0) val = std::clamp<int64_t>(val, 0, duration_ms_);
        else val = std::max<int64_t>(0, val);
        return val;
    }

    int64_t duration_ms() {
        std::lock_guard lk(mu_);
        return sound_loaded_ ? duration_ms_ : 0;
    }

    bool set_speed(double factor) {
        std::lock_guard lk(mu_);
        speed_ = std::clamp(factor, 0.5, 3.0);
        if (sound_loaded_) {
            ma_sound_set_pitch(&sound_, static_cast<float>(speed_));
        }
        return true;
    }

    Janet state_table() {
        std::lock_guard lk(mu_);
        int64_t pos = 0;
        if (sound_loaded_ && sample_rate_ > 0) {
            ma_uint64 cur = 0;
            if (ma_sound_get_cursor_in_pcm_frames(&sound_, &cur) == MA_SUCCESS) {
                double ms = (static_cast<double>(cur) * 1000.0) / static_cast<double>(sample_rate_);
                pos = static_cast<int64_t>(std::llround(ms));
                if (duration_ms_ > 0) pos = std::clamp<int64_t>(pos, 0, duration_ms_);
                else pos = std::max<int64_t>(0, pos);
            }
        }
        const char *st_kw = "stopped";
        switch (status_.load(std::memory_order_acquire)) {
        case PlaybackStatus::Playing: st_kw = "playing"; break;
        case PlaybackStatus::Paused: st_kw = "paused"; break;
        case PlaybackStatus::Stopped: st_kw = "stopped"; break;
        }
        JanetTable *t = janet_table(5);
        janet_table_put(t, janet_ckeywordv("status"), janet_ckeywordv(st_kw));
        janet_table_put(t, janet_ckeywordv("pos-ms"), janet_wrap_number(static_cast<double>(pos)));
        janet_table_put(t, janet_ckeywordv("duration-ms"),
                        janet_wrap_number(static_cast<double>(sound_loaded_ ? duration_ms_ : 0)));
        janet_table_put(t, janet_ckeywordv("speed"), janet_wrap_number(speed_));
        janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(path_));
        return janet_wrap_table(t);
    }

    bool is_ready() {
        std::lock_guard lk(mu_);
        return ensure_engine_locked();
    }

    bool play_sfx(const std::string &kind) {
        std::lock_guard lk(mu_);
        if (!ensure_engine_locked()) return false;
        if (kind != "tick" && kind != "boot") return false;
        unload_sfx_locked();

        constexpr ma_uint32 kSampleRate = 48000;
        constexpr float kTwoPi = 2.0f * std::numbers::pi_v<float>;
        if (kind == "tick") {
            const ma_uint64 frames = (kSampleRate * 8) / 1000; // 8ms
            sfx_pcm_.resize(static_cast<size_t>(frames));
            for (ma_uint64 i = 0; i < frames; ++i) {
                float t = static_cast<float>(i) / static_cast<float>(kSampleRate);
                float atk = std::min(1.0f, static_cast<float>(i) / 12.0f);
                float env = atk * std::exp(-t * 520.0f);
                sfx_pcm_[static_cast<size_t>(i)] = 0.06f * env * std::sin(kTwoPi * 2200.0f * t);
            }
        } else {
            const ma_uint64 frames = (kSampleRate * 80) / 1000; // 80ms
            sfx_pcm_.resize(static_cast<size_t>(frames));
            for (ma_uint64 i = 0; i < frames; ++i) {
                float t = static_cast<float>(i) / static_cast<float>(kSampleRate);
                float atk = std::min(1.0f, static_cast<float>(i) / 240.0f);
                float env = atk * std::exp(-t * 32.0f);
                float tone = 0.65f * std::sin(kTwoPi * 440.0f * t) +
                             0.35f * std::sin(kTwoPi * 880.0f * t);
                sfx_pcm_[static_cast<size_t>(i)] = 0.05f * env * tone;
            }
        }

        ma_audio_buffer_config cfg = ma_audio_buffer_config_init(
            ma_format_f32, 1, static_cast<ma_uint64>(sfx_pcm_.size()), sfx_pcm_.data(), nullptr);
        if (ma_audio_buffer_init(&cfg, &sfx_buf_) != MA_SUCCESS) {
            sfx_pcm_.clear();
            return false;
        }
        if (ma_sound_init_from_data_source(&engine_, &sfx_buf_, MA_SOUND_FLAG_NO_SPATIALIZATION,
                                           nullptr, &sfx_sound_) != MA_SUCCESS) {
            ma_audio_buffer_uninit(&sfx_buf_);
            sfx_pcm_.clear();
            return false;
        }
        sfx_loaded_ = true;
        if (ma_sound_start(&sfx_sound_) != MA_SUCCESS) {
            unload_sfx_locked();
            return false;
        }
        return true;
    }

    void shutdown() {
        std::lock_guard lk(mu_);
        unload_sfx_locked();
        unload_sound_locked();
        if (engine_init_) {
            ma_engine_uninit(&engine_);
            engine_init_ = false;
        }
        if (context_init_) {
            ma_context_uninit(&context_);
            context_init_ = false;
        }
    }

private:
    AudioEngine() = default;

    bool ensure_engine_locked() {
        if (engine_init_) return true;

        const char *force_null = std::getenv("VERSO_AUDIO_NULL");
        if (!force_null || std::string(force_null) != "1") {
            if (ma_engine_init(nullptr, &engine_) == MA_SUCCESS) {
                engine_init_ = true;
                return true;
            }
        }

        // Fall back to miniaudio null backend for headless CI / systems without an audio daemon
        ma_backend backends[1] = {ma_backend_null};
        if (ma_context_init(backends, 1, nullptr, &context_) != MA_SUCCESS) {
            return false;
        }
        context_init_ = true;
        ma_engine_config cfg = ma_engine_config_init();
        cfg.pContext = &context_;
        cfg.channels = 2;
        cfg.sampleRate = 48000;
        if (ma_engine_init(&cfg, &engine_) != MA_SUCCESS) {
            ma_context_uninit(&context_);
            context_init_ = false;
            return false;
        }
        engine_init_ = true;
        return true;
    }

    void unload_sfx_locked() {
        if (sfx_loaded_) {
            ma_sound_stop(&sfx_sound_);
            ma_sound_uninit(&sfx_sound_);
            ma_audio_buffer_uninit(&sfx_buf_);
            sfx_loaded_ = false;
        }
        sfx_pcm_.clear();
    }

    void unload_sound_locked() {
        load_gen_.fetch_add(1, std::memory_order_acq_rel);
        status_.store(PlaybackStatus::Stopped, std::memory_order_release);
        if (sound_loaded_) {
            ma_sound_stop(&sound_);
            ma_sound_uninit(&sound_);
            sound_loaded_ = false;
        }
        end_ctx_.reset();
        if (on_end_cb_id_ != 0) {
            MainCallbackStore::instance().erase(on_end_cb_id_);
            on_end_cb_id_ = 0;
        }
        path_.clear();
        sample_rate_ = 0;
        total_frames_ = 0;
        duration_ms_ = 0;
    }

    static void on_end_trampoline(void *user_data, ma_sound * /*sound*/) {
        auto *ctx = static_cast<SoundEndCtx *>(user_data);
        if (!ctx) return;
        uint64_t gen = ctx->gen;
        uint64_t cb_id = ctx->cb_id;
        auto &eng = AudioEngine::instance();
        if (eng.load_gen_.load(std::memory_order_acquire) != gen) return;
        eng.status_.store(PlaybackStatus::Stopped, std::memory_order_release);
        if (cb_id != 0) {
            WorkerPool::post_main([gen, cb_id]() {
                if (AudioEngine::instance().load_gen_.load(std::memory_order_acquire) != gen) return;
                JanetRoot cb = MainCallbackStore::instance().get(cb_id);
                if (JanetFunction *fn = cb.as_function()) {
                    JanetVm::instance().pcall(fn, 0, nullptr);
                }
            });
        }
    }

    std::mutex mu_;
    ma_context context_{};
    ma_engine engine_{};
    ma_sound sound_{};
    ma_audio_buffer sfx_buf_{};
    ma_sound sfx_sound_{};
    std::vector<float> sfx_pcm_;
    bool context_init_ = false;
    bool engine_init_ = false;
    bool sound_loaded_ = false;
    bool sfx_loaded_ = false;
    std::string path_;
    ma_uint32 sample_rate_ = 0;
    ma_uint64 total_frames_ = 0;
    int64_t duration_ms_ = 0;
    double speed_ = 1.0;
    uint64_t on_end_cb_id_ = 0;
    std::unique_ptr<SoundEndCtx> end_ctx_;
    std::atomic<uint64_t> load_gen_{0};
    std::atomic<PlaybackStatus> status_{PlaybackStatus::Stopped};
};

extern "C" Janet cfun_audio_load(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *path_c = janet_getcstring(argv, 0);
    Janet opts = argc >= 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::string path = path_c ? path_c : "";
        Janet on_end = jhelp::opt_field(opts, "on-end");
        return janet_wrap_boolean(AudioEngine::instance().load(path, on_end) ? 1 : 0);
    });
}

extern "C" Janet cfun_audio_play(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        return janet_wrap_boolean(AudioEngine::instance().play() ? 1 : 0);
    });
}

extern "C" Janet cfun_audio_pause(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        return janet_wrap_boolean(AudioEngine::instance().pause() ? 1 : 0);
    });
}

extern "C" Janet cfun_audio_stop(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        return janet_wrap_boolean(AudioEngine::instance().stop() ? 1 : 0);
    });
}

extern "C" Janet cfun_audio_seek_ms(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int64_t ms = static_cast<int64_t>(std::llround(janet_getnumber(argv, 0)));
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(AudioEngine::instance().seek_ms(ms) ? 1 : 0);
    });
}

extern "C" Janet cfun_audio_position_ms(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        return janet_wrap_number(static_cast<double>(AudioEngine::instance().position_ms()));
    });
}

extern "C" Janet cfun_audio_duration_ms(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        return janet_wrap_number(static_cast<double>(AudioEngine::instance().duration_ms()));
    });
}

extern "C" Janet cfun_audio_set_speed(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    double factor = janet_getnumber(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(AudioEngine::instance().set_speed(factor) ? 1 : 0);
    });
}

extern "C" Janet cfun_audio_state(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        return AudioEngine::instance().state_table();
    });
}

extern "C" Janet cfun_audio_play_sfx(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    std::string kind = jhelp::to_std_string(argv[0]);
    if (kind.empty()) return janet_wrap_boolean(0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(AudioEngine::instance().play_sfx(kind) ? 1 : 0);
    });
}

extern "C" Janet cfun_audio_available(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        return janet_wrap_boolean(AudioEngine::instance().is_ready() ? 1 : 0);
    });
}

const JanetReg audio_cfuns[] = {
    {"load", cfun_audio_load, "(audio/load path &opt {:on-end fn})"},
    {"play", cfun_audio_play, "(audio/play)"},
    {"pause", cfun_audio_pause, "(audio/pause)"},
    {"stop", cfun_audio_stop, "(audio/stop)"},
    {"seek-ms", cfun_audio_seek_ms, "(audio/seek-ms ms)"},
    {"position-ms", cfun_audio_position_ms, "(audio/position-ms)"},
    {"duration-ms", cfun_audio_duration_ms, "(audio/duration-ms)"},
    {"set-speed", cfun_audio_set_speed, "(audio/set-speed factor)"},
    {"state", cfun_audio_state, "(audio/state)"},
    {"available?", cfun_audio_available, "(audio/available?)"},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_audio_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "audio", audio_cfuns);
}

void shutdown_audio_ext() {
    AudioEngine::instance().shutdown();
}

} // namespace lr

#pragma once

#include <janet.h>

#include <atomic>
#include <cstdint>
#include <filesystem>
#include <functional>
#include <string>
#include <thread>

namespace lr {

/// RAII GC root keeping a Janet value (typically a callback closure) alive across C++ calls.
class JanetRoot {
public:
    JanetRoot() = default;
    explicit JanetRoot(Janet v) { reset(v); }
    ~JanetRoot() { reset(); }

    JanetRoot(const JanetRoot &other) {
        if (other.rooted_) {
            reset(other.val_);
        }
    }
    JanetRoot &operator=(const JanetRoot &other) {
        if (this != &other) {
            if (other.rooted_) {
                reset(other.val_);
            } else {
                reset();
            }
        }
        return *this;
    }

    JanetRoot(JanetRoot &&other) noexcept
        : val_(other.val_), rooted_(other.rooted_) {
        other.val_ = janet_wrap_nil();
        other.rooted_ = false;
    }
    JanetRoot &operator=(JanetRoot &&other) noexcept {
        if (this != &other) {
            reset();
            val_ = other.val_;
            rooted_ = other.rooted_;
            other.val_ = janet_wrap_nil();
            other.rooted_ = false;
        }
        return *this;
    }

    void reset() {
        if (rooted_) {
            janet_gcunroot(val_);
            rooted_ = false;
            val_ = janet_wrap_nil();
        }
    }

    void reset(Janet v) {
        if (rooted_) {
            janet_gcunroot(val_);
            rooted_ = false;
        }
        val_ = v;
        if (!janet_checktype(v, JANET_NIL)) {
            janet_gcroot(val_);
            rooted_ = true;
        }
    }

    Janet get() const { return val_; }
    bool is_function() const { return janet_checktype(val_, JANET_FUNCTION); }
    JanetFunction *as_function() const {
        return janet_checktype(val_, JANET_FUNCTION) ? janet_unwrap_function(val_) : nullptr;
    }

private:
    Janet val_ = janet_wrap_nil();
    bool rooted_ = false;
};

/// Main-thread singleton embedding the Janet VM, loading runtime modules, and
/// dispatching global hooks/commands cleanly under pcall isolation.
class JanetVm {
public:
    using ErrorSink = std::function<void(const std::string &)>;

    static JanetVm &instance();

    bool init();
    void shutdown();

    bool is_ready() const { return initialized_ && env_ != nullptr; }
    bool is_main_thread() const { return initialized_ && std::this_thread::get_id() == main_thread_id_; }
    uint64_t hook_dispatch_count() const { return hook_dispatch_count_.load(std::memory_order_relaxed); }

    JanetTable *env() const { return env_; }
    void set_error_sink(ErrorSink sink) { error_sink_ = std::move(sink); }
    void report_error(const std::string &err);

    bool pcall(JanetFunction *fn, int32_t argc, const Janet *argv, Janet *out = nullptr, std::string *err_out = nullptr);
    // Resolve a global binding (e.g. "hook/run") and call it. Returns false when the
    // binding is absent or not a function; used to collapse repeated hook-dispatch boilerplate.
    bool call_global(const char *name, int32_t argc, const Janet *argv,
                     Janet *out = nullptr, std::string *err_out = nullptr);
    // Single isolated hook dispatcher for C++ callers: main-thread & VM-ready guarded,
    // pcall-isolated, reports uncaught hook-runner errors once without :on-error recursion.
    bool call_hook_global(const char *name, int argc, const Janet *argv);
    bool eval_string(const std::string &code,
                     const std::string &source_name,
                     Janet *out = nullptr,
                     std::string *err_out = nullptr,
                     bool report = true);
    bool eval_file(const std::filesystem::path &path, Janet *out = nullptr, std::string *err_out = nullptr);
    bool load_runtime(const std::filesystem::path &runtime_dir, std::string *err_out = nullptr);

    std::string format_value(Janet v) const;
    std::string format_fiber_error(JanetFiber *fiber, Janet err);

private:
    JanetVm() = default;
    ~JanetVm() = default;

    bool initialized_ = false;
    JanetTable *env_ = nullptr;
    JanetRoot env_root_;
    JanetRoot format_error_fn_;
    ErrorSink error_sink_;
    std::thread::id main_thread_id_{};
    std::atomic<uint64_t> hook_dispatch_count_{0};
    bool in_hook_error_ = false;
};

} // namespace lr

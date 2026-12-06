#include "janet/vm.hpp"
#include "janet/helpers.hpp"

#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>
#include <vector>

namespace lr {

JanetVm &JanetVm::instance() {
    static JanetVm inst;
    return inst;
}

bool JanetVm::init() {
    if (initialized_) return true;
    if (janet_init() != 0) {
        std::fprintf(stderr, "verso: janet_init() failed\n");
        return false;
    }
    env_ = janet_core_env(nullptr);
    env_root_.reset(janet_wrap_table(env_));
    main_thread_id_ = std::this_thread::get_id();
    hook_dispatch_count_.store(0, std::memory_order_relaxed);
    in_hook_error_ = false;
    initialized_ = true;

    const char *helper_src =
        "(fn [fiber err] "
        "  (let [buf @\"\"] "
        "    (with-dyns [:err buf :err-color false] "
        "      (debug/stacktrace fiber err \"\")) "
        "    (string buf)))";
    Janet out = janet_wrap_nil();
    std::string err;
    if (eval_string(helper_src, "<vm-init>", &out, &err) && janet_checktype(out, JANET_FUNCTION)) {
        format_error_fn_.reset(out);
    }
    return true;
}

void JanetVm::shutdown() {
    if (!initialized_) return;
    error_sink_ = nullptr;
    in_hook_error_ = false;
    format_error_fn_.reset();
    env_root_.reset();
    env_ = nullptr;
    main_thread_id_ = {};
    janet_deinit();
    initialized_ = false;
}

void JanetVm::report_error(const std::string &err) {
    std::fprintf(stderr, "verso [janet error]: %s\n", err.c_str());
    if (error_sink_) {
        error_sink_(err);
    }
}

std::string JanetVm::format_value(Janet v) const {
    JanetBuffer *buf = janet_buffer(64);
    janet_pretty(buf, 8, 0, v);
    return std::string(reinterpret_cast<const char *>(buf->data), buf->count);
}

namespace {
struct GcLockGuard {
    int handle = 0;
    bool locked = true;
    GcLockGuard() : handle(janet_gclock()) {}
    void unlock() {
        if (locked) {
            janet_gcunlock(handle);
            locked = false;
        }
    }
    ~GcLockGuard() { unlock(); }
};
} // namespace

std::string JanetVm::format_fiber_error(JanetFiber *fiber, Janet err) {
    JanetRoot fiber_root(fiber ? janet_wrap_fiber(fiber) : janet_wrap_nil());
    JanetRoot err_root(err);
    if (JanetFunction *fmt_fn = format_error_fn_.as_function(); fmt_fn && fiber) {
        Janet argv[2] = {fiber_root.get(), err_root.get()};
        Janet out = janet_wrap_nil();
        JanetFiber *fmt_fiber = nullptr;
        {
            GcLockGuard gc_lock;
            fmt_fiber = janet_fiber(fmt_fn, 64, 2, argv);
        }
        if (fmt_fiber &&
            janet_continue(fmt_fiber, janet_wrap_nil(), &out) == JANET_SIGNAL_OK &&
            janet_checktype(out, JANET_STRING)) {
            JanetString s = janet_unwrap_string(out);
            return std::string(reinterpret_cast<const char *>(s), janet_string_length(s));
        }
    }
    JanetString s = janet_formatc("%v", err_root.get());
    return std::string(reinterpret_cast<const char *>(s), janet_string_length(s));
}

bool JanetVm::pcall(JanetFunction *fn, int32_t argc, const Janet *argv, Janet *out, std::string *err_out) {
    if (!initialized_ || !fn) {
        if (err_out) *err_out = "VM not initialized or nil function";
        return false;
    }
    Janet ret = janet_wrap_nil();
    JanetFiber *fiber = nullptr;
    {
        GcLockGuard gc_lock;
        fiber = janet_fiber(fn, 64, argc, argv);
    }
    JanetSignal sig = JANET_SIGNAL_ERROR;
    if (!fiber) {
        ret = janet_cstringv("arity mismatch");
    } else {
        sig = janet_continue(fiber, janet_wrap_nil(), &ret);
    }
    if (sig != JANET_SIGNAL_OK && sig != JANET_SIGNAL_EVENT) {
        JanetRoot fiber_root(fiber ? janet_wrap_fiber(fiber) : janet_wrap_nil());
        JanetRoot ret_root(ret);
        std::string msg = format_fiber_error(fiber, ret_root.get());
        if (msg.empty()) msg = format_value(ret_root.get());
        if (err_out) *err_out = msg;
        report_error(msg);
        return false;
    }
    if (out) *out = ret;
    return true;
}

bool JanetVm::call_global(const char *name, int32_t argc, const Janet *argv,
                          Janet *out, std::string *err_out) {
    if (!initialized_ || !env_ || !name) {
        if (err_out) *err_out = "VM not initialized or missing binding name";
        return false;
    }
    Janet binding = janet_wrap_nil();
    {
        GcLockGuard gc_lock;
        if (janet_resolve(env_, janet_csymbol(name), &binding) == JANET_BINDING_NONE ||
            !janet_checktype(binding, JANET_FUNCTION)) {
            if (err_out) *err_out = std::string("missing or non-function binding: ") + name;
            return false;
        }
    }
    return pcall(janet_unwrap_function(binding), argc, argv, out, err_out);
}

bool JanetVm::call_hook_global(const char *name, int argc, const Janet *argv) {
    if (!is_ready() || !is_main_thread() || !name || !*name || argc < 0) {
        return false;
    }
    if (argc > 0 && !argv) {
        return false;
    }
    const char *event_name = (name[0] == ':') ? (name + 1) : name;
    if (!*event_name) {
        return false;
    }

    GcLockGuard gc_lock;
    Janet binding = janet_wrap_nil();
    if (janet_resolve(env_, janet_csymbol("hook/run"), &binding) == JANET_BINDING_NONE ||
        !janet_checktype(binding, JANET_FUNCTION)) {
        return false;
    }

    hook_dispatch_count_.fetch_add(1, std::memory_order_relaxed);

    Janet stack_buf[16];
    std::vector<Janet> heap_buf;
    Janet *full = stack_buf;
    const int total = argc + 1;
    if (total > 16) {
        heap_buf.resize(static_cast<size_t>(total));
        full = heap_buf.data();
    }
    full[0] = janet_ckeywordv(event_name);
    for (int i = 0; i < argc; ++i) {
        full[i + 1] = argv[i];
    }

    const bool is_on_error = (std::strcmp(event_name, "on-error") == 0);
    auto emit_hook_failure = [&](const std::string &failure_msg) {
        std::fprintf(stderr, "verso [hook %s]: %s\n", event_name, failure_msg.c_str());
        if (is_on_error || in_hook_error_) {
            return;
        }
        struct HookErrGuard {
            bool &flag;
            explicit HookErrGuard(bool &f) : flag(f) { flag = true; }
            ~HookErrGuard() { flag = false; }
        } err_guard(in_hook_error_);
        if (error_sink_) {
            error_sink_(failure_msg);
        } else {
            JanetTable *et = janet_table(3);
            JanetRoot et_root(janet_wrap_table(et));
            Janet where_s = janet_cstringv(event_name);
            janet_table_put(et, janet_ckeywordv("where"), where_s);
            Janet msg_s = janet_stringv(
                reinterpret_cast<const uint8_t *>(failure_msg.data()),
                static_cast<int32_t>(failure_msg.size()));
            janet_table_put(et, janet_ckeywordv("source"), janet_ckeywordv("hook"));
            janet_table_put(et, janet_ckeywordv("error"), msg_s);
            Janet err_val = et_root.get();
            call_hook_global("on-error", 1, &err_val);
        }
    };

    try {
        Janet ret = janet_wrap_nil();
        JanetFiber *fiber = janet_fiber(janet_unwrap_function(binding),
                                        64, static_cast<int32_t>(total), full);
        gc_lock.unlock();
        JanetSignal sig = JANET_SIGNAL_ERROR;
        if (!fiber) {
            ret = janet_cstringv("arity mismatch");
        } else {
            sig = janet_continue(fiber, janet_wrap_nil(), &ret);
        }
        if (sig != JANET_SIGNAL_OK && sig != JANET_SIGNAL_EVENT) {
            JanetRoot fiber_root(fiber ? janet_wrap_fiber(fiber) : janet_wrap_nil());
            JanetRoot ret_root(ret);
            std::string failure_msg = format_fiber_error(fiber, ret_root.get());
            if (failure_msg.empty()) failure_msg = format_value(ret_root.get());
            emit_hook_failure(failure_msg);
            return false;
        }
        return true;
    } catch (const std::exception &e) {
        gc_lock.unlock();
        emit_hook_failure(e.what());
        return false;
    } catch (...) {
        gc_lock.unlock();
        emit_hook_failure("unknown C++ exception");
        return false;
    }
}

bool JanetVm::eval_string(const std::string &code, const std::string &source_name, Janet *out, std::string *err_out, bool report) {
    if (!initialized_ || !env_) {
        if (err_out) *err_out = "Janet VM not initialized";
        return false;
    }

    const uint8_t *where = janet_cstring(source_name.c_str());
    JanetRoot where_root(janet_wrap_string(where));

    JanetParser *parser = static_cast<JanetParser *>(
        janet_abstract(&janet_parser_type, sizeof(JanetParser)));
    janet_parser_init(parser);
    JanetRoot parser_root(janet_wrap_abstract(parser));

    Janet ret = janet_wrap_nil();
    size_t idx = 0;
    bool eof_sent = false;

    auto drain_parser = [&]() -> bool {
        while (janet_parser_has_more(parser)) {
            Janet form = janet_parser_produce(parser);
            JanetCompileResult cres = janet_compile(form, env_, where);
            if (cres.status != JANET_COMPILE_OK) {
                int32_t line = static_cast<int32_t>(parser->line);
                int32_t col = static_cast<int32_t>(parser->column);
                if (cres.error_mapping.line > 0 && cres.error_mapping.column > 0) {
                    line = cres.error_mapping.line;
                    col = cres.error_mapping.column;
                }
                std::string msg = source_name + ":" + std::to_string(line) + ":" +
                                  std::to_string(col) + ": compile error: " +
                                  reinterpret_cast<const char *>(cres.error);
                if (cres.macrofiber) {
                    msg += "\n" + format_fiber_error(cres.macrofiber, janet_wrap_string(cres.error));
                }
                if (err_out) *err_out = msg;
                if (report) report_error(msg);
                return false;
            }
            JanetFunction *fn = janet_thunk(cres.funcdef);
            JanetFiber *fiber = janet_fiber(fn, 64, 0, nullptr);
            if (!fiber) {
                if (err_out) *err_out = "failed to allocate fiber";
                return false;
            }
            fiber->env = env_;
            JanetSignal sig = janet_continue(fiber, janet_wrap_nil(), &ret);
            if (sig != JANET_SIGNAL_OK && sig != JANET_SIGNAL_EVENT) {
                std::string msg = format_fiber_error(fiber, ret);
                if (msg.empty()) msg = format_value(ret);
                if (err_out) *err_out = msg;
                if (report) report_error(msg);
                return false;
            }
        }
        return true;
    };

    while (true) {
        if (!drain_parser()) {
            return false;
        }
        if (idx < code.size()) {
            janet_parser_consume(parser, static_cast<uint8_t>(code[idx++]));
        } else if (!eof_sent) {
            janet_parser_eof(parser);
            eof_sent = true;
        } else {
            break;
        }

        auto st = janet_parser_status(parser);
        if (st == JANET_PARSE_ERROR) {
            std::string msg = source_name + ":" + std::to_string(parser->line) + ":" +
                              std::to_string(parser->column) + ": parse error: " +
                              janet_parser_error(parser);
            if (err_out) *err_out = msg;
            if (report) report_error(msg);
            return false;
        }
        if (st == JANET_PARSE_DEAD && !janet_parser_has_more(parser)) {
            break;
        }
    }

    if (!drain_parser()) {
        return false;
    }
    if (out) *out = ret;
    return true;
}

bool JanetVm::eval_file(const std::filesystem::path &path, Janet *out, std::string *err_out) {
    std::ifstream ifs(path, std::ios::binary);
    if (!ifs) {
        if (err_out) *err_out = "unable to open file: " + path.string();
        return false;
    }
    std::ostringstream oss;
    oss << ifs.rdbuf();
    return eval_string(oss.str(), path.string(), out, err_out);
}

bool JanetVm::load_runtime(const std::filesystem::path &runtime_dir, std::string *err_out) {
    if (!initialized_) {
        if (err_out) *err_out = "VM not initialized";
        return false;
    }
    std::string escaped = jhelp::escape_janet_string(runtime_dir.string());

    std::string setup =
        "(do "
        "  (def runtime-dir \"" + escaped + "\") "
        "  (array/insert module/paths 0 [(string runtime-dir \"/:all:.janet\") :source]) "
        "  (array/insert module/paths 1 [(string runtime-dir \"/:all:/init.janet\") :source]) "
        "  (array/insert module/paths 2 [(string runtime-dir \"/core/:all:.janet\") :source]) "
        "  (array/insert module/paths 3 [(string runtime-dir \"/ui/:all:.janet\") :source]) "
        "  (array/insert module/paths 4 [(string runtime-dir \"/workspace/:all:.janet\") :source]))";
    if (!eval_string(setup, "<runtime-paths>", nullptr, err_out)) {
        return false;
    }
    return eval_file(runtime_dir / "init.janet", nullptr, err_out);
}

} // namespace lr

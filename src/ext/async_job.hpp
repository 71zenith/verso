// Shared off-thread work -> main-thread Janet callback plumbing for extensions.
//
// The helper owns the whole lifecycle of a fire-and-forget async binding:
//   * callback(s) are rooted in MainCallbackStore on the main thread,
//   * a JobRegistry job is created unless Options::use_job == false (then
//     Ctx::job stays 0 and no job is created or completed),
//   * heavy work runs on a worker with only POD ids in its context,
//   * the result is marshalled back with post_main, where *all* Janet calls
//     (including taking the roots) happen,
//   * each callback is taken exactly once and the job is completed/failed.
//
// `work` and all callables passed here must be free of Janet values: the ids in
// Ctx are the only thing allowed to cross the thread boundary.

#pragma once

#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "ext/extensions.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"

#include <atomic>
#include <cstdint>
#include <exception>
#include <functional>
#include <memory>
#include <string>
#include <utility>

namespace lr {
namespace asyncjob {

// Worker-visible state. Only integer handles + atomic cancel token; safe to copy onto a worker.
struct Ctx {
    JobId job = 0;                  // 0 when the binding has no JobRegistry job
    uint64_t callback = 0;          // primary (done) callback
    uint64_t error_callback = 0;    // optional separate on-error callback
    uint64_t progress_callback = 0; // optional repeatedly-invoked callback
    std::shared_ptr<std::atomic<bool>> cancel;

    bool cancelled() const noexcept {
        return cancel && cancel->load(std::memory_order_acquire);
    }
};

// How the primary callback is invoked. Error shapes mirror the pre-existing
// bindings exactly; do not change them without changing the runtime callers.
enum class Emit : std::uint8_t {
    ValueAndError,    // cb(value, err-or-nil); failure cb(nil, err)
    BoolAndError,     // cb(true, nil);         failure cb(false, err)
    BoolOrNilAndError,// cb(true, nil);         failure cb(nil, err)
    Single,           // cb(value);             failure cb({:error err})
    ValueAndExtra,    // cb(value, extra);      failure cb(nil, err)
};

template <typename Result>
struct Options {
    Emit emit = Emit::ValueAndError;
    bool use_job = true;
    // Ordering of JobRegistry vs callbacks is observable through job hooks, so
    // it is configurable rather than normalized.
    bool job_first = true;
    bool job_first_on_error = true;
    // Secondary Janet value for Emit::ValueAndExtra (e.g. image metadata).
    std::function<Janet(const Result &)> to_extra;
    // Override the value passed to JobRegistry::complete (may differ from the
    // value passed to the callback).
    std::function<Janet(const Result &)> job_value;
    // Runs on the main thread just before the result is converted/dispatched.
    std::function<void(JobId, const Result &, const std::string &)> before_complete;
    // Runs on the main thread instead of callbacks if the job was cancelled.
    std::function<void(const Result &)> on_cancel_cleanup;
};

namespace detail {

// Emit a failure to the primary callback. The separate on-error callback, when
// present, is used instead (it always receives a single error string).
template <typename Result>
void emit_error(JanetFunction *fn, const std::string &err, const Options<Result> &opts) {
    if (!fn) return;
    switch (opts.emit) {
    // ValueAndExtra and BoolOrNilAndError share the failure shape with
    // ValueAndError; only the success shapes differ (see emit_success).
    case Emit::ValueAndError:
    case Emit::ValueAndExtra:
    case Emit::BoolOrNilAndError: {
        Janet args[2] = {janet_wrap_nil(), jhelp::make_str(err)};
        JanetVm::instance().pcall(fn, 2, args);
        break;
    }
    case Emit::BoolAndError: {
        Janet args[2] = {janet_wrap_boolean(0), jhelp::make_str(err)};
        JanetVm::instance().pcall(fn, 2, args);
        break;
    }
    case Emit::Single: {
        JanetTable *t = janet_table(1);
        janet_table_put(t, janet_ckeywordv("error"), jhelp::make_str(err));
        Janet arg = janet_wrap_table(t);
        JanetVm::instance().pcall(fn, 1, &arg);
        break;
    }
    }
}

template <typename Result>
void emit_success(JanetFunction *fn, const Result &res, Janet value, const Options<Result> &opts) {
    if (!fn) return;
    switch (opts.emit) {
    case Emit::ValueAndError:
    case Emit::BoolAndError:
    case Emit::BoolOrNilAndError: {
        Janet args[2] = {value, janet_wrap_nil()};
        JanetVm::instance().pcall(fn, 2, args);
        break;
    }
    case Emit::Single: {
        JanetVm::instance().pcall(fn, 1, &value);
        break;
    }
    case Emit::ValueAndExtra: {
        Janet extra = opts.to_extra ? opts.to_extra(res) : janet_wrap_nil();
        Janet args[2] = {value, extra};
        JanetVm::instance().pcall(fn, 2, args);
        break;
    }
    }
}

template <typename Result>
JobId launch(const std::string &job_name, bool dual,
             Janet callback, Janet error_callback, Janet progress_callback,
             std::function<Result(const Ctx &, std::string &)> work,
             std::function<Janet(const Result &, std::string &)> to_janet,
             Options<Result> opts) {
    Ctx ctx;
    ctx.callback = MainCallbackStore::instance().store(callback);
    ctx.error_callback = MainCallbackStore::instance().store(error_callback);
    ctx.progress_callback = MainCallbackStore::instance().store(progress_callback);
    const bool use_job = opts.use_job;
    if (use_job) {
        ctx.job = JobRegistry::instance().create_job(job_name);
        ctx.cancel = JobRegistry::instance().cancel_token(ctx.job);
    }
    if (!ctx.cancel) {
        ctx.cancel = std::make_shared<std::atomic<bool>>(false);
    }

    App::instance().worker_pool().post_background(
        [ctx, dual, work = std::move(work),
         to_janet = std::move(to_janet), opts = std::move(opts)]() mutable {
            std::string err;
            Result result{};
            if (!ctx.cancelled()) {
                try {
                    result = work(ctx, err);
                } catch (const std::exception &e) {
                    if (err.empty()) err = e.what();
                    result = Result{};
                } catch (...) {
                    if (err.empty()) err = "unknown async job error";
                    result = Result{};
                }
            }

            // Everything below runs on the main loop. Ids, result and err are
            // plain C++ values; no Janet root ever crosses threads.
            WorkerPool::post_main([ctx, dual, result = std::move(result), err = std::move(err),
                                   to_janet = std::move(to_janet), opts = std::move(opts)]() mutable {
                JanetRoot cb = MainCallbackStore::instance().take(ctx.callback);
                JanetRoot err_cb = MainCallbackStore::instance().take(ctx.error_callback);
                // A progress callback is invoked with get() while the job runs;
                // drop it here so exactly one owner remains until completion.
                if (ctx.progress_callback) MainCallbackStore::instance().erase(ctx.progress_callback);

                if (ctx.cancelled() || (ctx.job && JobRegistry::instance().is_cancelled(ctx.job))) {
                    if (opts.on_cancel_cleanup) opts.on_cancel_cleanup(result);
                    return;
                }

                if (opts.before_complete) opts.before_complete(ctx.job, result, err);

                Janet value = janet_wrap_nil();
                if (err.empty()) value = to_janet(result, err);

                if (!err.empty()) {
                    JanetFunction *err_fn = err_cb.as_function();
                    if (ctx.job && opts.job_first_on_error) JobRegistry::instance().fail(ctx.job, err);
                    if (dual) {
                        if (err_fn) {
                            Janet arg = jhelp::make_str(err);
                            JanetVm::instance().pcall(err_fn, 1, &arg);
                        }
                    } else {
                        emit_error(cb.as_function(), err, opts);
                    }
                    if (ctx.job && !opts.job_first_on_error) JobRegistry::instance().fail(ctx.job, err);
                    return;
                }

                if (ctx.job && opts.job_first) {
                    Janet jv = opts.job_value ? opts.job_value(result) : value;
                    JobRegistry::instance().complete(ctx.job, jv);
                }
                JanetFunction *fn = cb.as_function();
                if (dual) {
                    // Dual-callback bindings fire on-done with one value here;
                    // the consumed on-error root is not invoked on success.
                    if (fn) JanetVm::instance().pcall(fn, 1, &value);
                } else {
                    emit_success(fn, result, value, opts);
                }
                if (ctx.job && !opts.job_first) {
                    Janet jv = opts.job_value ? opts.job_value(result) : value;
                    JobRegistry::instance().complete(ctx.job, jv);
                }
            });
        });

    return use_job ? ctx.job : 0;
}

} // namespace detail

// Invoke a repeatedly-used progress callback from a worker without calling
// Janet off the main thread. The invocation is dropped after the job finishes
// because the helper erases the progress id on completion.
inline void post_progress(uint64_t id, std::function<void(JanetFunction *)> invoke) {
    if (!id) return;
    WorkerPool::post_main([id, invoke = std::move(invoke)]() {
        JanetRoot cb = MainCallbackStore::instance().get(id);
        if (JanetFunction *fn = cb.as_function()) invoke(fn);
    });
}

// Single-callback form. Returns the created JobId (0 when use_job == false).
template <typename Result>
JobId async_job(const std::string &job_name,
                Janet callback,
                std::function<Result(const Ctx &, std::string &)> work,
                std::function<Janet(const Result &, std::string &)> to_janet,
                Options<Result> opts = {}) {
    return detail::launch<Result>(job_name, false, callback, janet_wrap_nil(), janet_wrap_nil(),
                                  std::move(work), std::move(to_janet), std::move(opts));
}

// Dual-callback form: on-done receives the value, on-error receives the error
// string; on-progress may be called repeatedly from the worker via
// post_progress().
template <typename Result>
JobId async_job(const std::string &job_name,
                Janet callback, Janet error_callback, Janet progress_callback,
                std::function<Result(const Ctx &, std::string &)> work,
                std::function<Janet(const Result &, std::string &)> to_janet,
                Options<Result> opts = {}) {
    return detail::launch<Result>(job_name, true, callback, error_callback, progress_callback,
                                  std::move(work), std::move(to_janet), std::move(opts));
}

} // namespace asyncjob
} // namespace lr

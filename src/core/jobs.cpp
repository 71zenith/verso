#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <algorithm>
#include <chrono>

namespace lr {

JobRegistry &JobRegistry::instance() {
    static JobRegistry inst;
    return inst;
}

void JobRegistry::clear() {
    // Deliberately drops entries without firing on_done or job hooks: callers
    // invoke this only after the worker pool has been shut down and its pending
    // main callbacks cancelled, so notifying here would run Janet callbacks
    // during teardown. Signal tokens first in case any worker still holds one.
    for (auto &[id, entry] : jobs_) {
        (void)id;
        if (entry.cancel_token) {
            entry.cancel_token->store(true, std::memory_order_release);
        }
    }
    jobs_.clear();
    order_.clear();
}

JobId JobRegistry::create_job(const std::string &name, Janet on_progress, Janet on_done, Janet task_fn) {
    (void)name;
    JobId id = next_handle_id();
    JobEntry entry;
    entry.cancel_token = std::make_shared<std::atomic<bool>>(false);
    entry.on_progress.reset(on_progress);
    entry.on_done.reset(on_done);
    entry.task_fn.reset(task_fn);
    jobs_.emplace(id, std::move(entry));
    order_.push_back(id);

    if (order_.size() > 128) {
        for (auto it = order_.begin(); it != order_.end() && order_.size() > 128;) {
            auto found = jobs_.find(*it);
            if (found != jobs_.end() && found->second.status != JobStatus::Running) {
                jobs_.erase(found);
                it = order_.erase(it);
            } else {
                ++it;
            }
        }
    }
    return id;
}

std::shared_ptr<std::atomic<bool>> JobRegistry::cancel_token(JobId id) const {
    auto it = jobs_.find(id);
    if (it == jobs_.end()) return nullptr;
    return it->second.cancel_token;
}

bool JobRegistry::cancel(JobId id) {
    auto it = jobs_.find(id);
    if (it == jobs_.end()) return false;
    if (it->second.status != JobStatus::Running) return false;
    it->second.status = JobStatus::Cancelled;
    if (it->second.cancel_token) {
        it->second.cancel_token->store(true, std::memory_order_release);
    }
    it->second.on_progress.reset(janet_wrap_nil());
    it->second.on_done.reset(janet_wrap_nil());
    it->second.task_fn.reset(janet_wrap_nil());
    return true;
}

bool JobRegistry::is_cancelled(JobId id) const {
    auto it = jobs_.find(id);
    if (it == jobs_.end()) return true;
    return it->second.status == JobStatus::Cancelled ||
           (it->second.cancel_token && it->second.cancel_token->load(std::memory_order_acquire));
}

void JobRegistry::update_progress(JobId id, double progress) {
    auto it = jobs_.find(id);
    if (it == jobs_.end() || it->second.status != JobStatus::Running) return;
    double clamped = std::clamp(progress, 0.0, 1.0);
    auto now = std::chrono::steady_clock::now();
    if (clamped < 1.0 && it->second.last_progress_at != std::chrono::steady_clock::time_point{} &&
        (now - it->second.last_progress_at) < std::chrono::milliseconds(50)) {
        it->second.progress = clamped;
        return;
    }
    it->second.last_progress_at = now;
    it->second.progress = clamped;
    if (JanetFunction *cb = it->second.on_progress.as_function()) {
        Janet argv[1] = {janet_wrap_number(it->second.progress)};
        JanetVm::instance().pcall(cb, 1, argv);
    }
}

void JobRegistry::fire_hook(const char *hook_name, JobId id, Janet payload) {
    App::instance().fire_hook(hook_name, jhelp::make_id(id), payload);
}

void JobRegistry::complete(JobId id, Janet result) {
    auto it = jobs_.find(id);
    if (it == jobs_.end() || it->second.status != JobStatus::Running) return;
    it->second.progress = 1.0;
    it->second.status = JobStatus::Done;
    JanetRoot result_root(result);

    if (JanetFunction *cb = it->second.on_done.as_function()) {
        Janet argv[1] = {result_root.get()};
        JanetVm::instance().pcall(cb, 1, argv);
    }
    fire_hook("on-job-done", id, result_root.get());
}

void JobRegistry::fail(JobId id, const std::string &error_msg) {
    auto it = jobs_.find(id);
    if (it == jobs_.end() || it->second.status != JobStatus::Running) return;
    it->second.status = JobStatus::Error;
    Janet err_val = jhelp::make_str(error_msg);
    JanetRoot err_root(err_val);

    if (JanetFunction *cb = it->second.on_done.as_function()) {
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("error"), err_root.get());
        Janet argv[1] = {janet_wrap_table(t)};
        JanetVm::instance().pcall(cb, 1, argv);
    }
    fire_hook("on-job-error", id, err_root.get());
}

namespace {
extern "C" Janet cfun_job_progress_helper(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    JobId id = janet_getuinteger64(argv, 0);
    double p = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        JobRegistry::instance().update_progress(id, p);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_job_done_helper(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    JobId id = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        JobRegistry::instance().complete(id, argv[1]);
        return janet_wrap_nil();
    });
}
} // namespace

JobId JobRegistry::spawn_janet_job(const std::string &name, Janet task_fn, Janet on_progress, Janet on_done) {
    // Executes task_fn on the main loop via WorkerPool::post_main() (the Janet
    // VM is single-threaded), honoring cooperative cancellation between spawn
    // and execution and between async steps.
    JobId id = create_job(name, on_progress, on_done, task_fn);

    WorkerPool::post_main([id]() {
        auto &reg = JobRegistry::instance();
        auto it = reg.jobs_.find(id);
        if (it == reg.jobs_.end() || it->second.status != JobStatus::Running) return;
        if (reg.is_cancelled(id)) return;
        JanetFunction *fn = it->second.task_fn.as_function();
        if (!fn) {
            reg.fail(id, "sys/job/spawn: task-fn is not a function");
            return;
        }

        Janet out = janet_wrap_nil();
        std::string err;
        if (fn->def->max_arity == 0) {
            if (JanetVm::instance().pcall(fn, 0, nullptr, &out, &err)) reg.complete(id, out);
            else reg.fail(id, err);
        } else {
            std::string code =
                "(fn [job-id prog-c done-c] "
                "  [(fn [p] (prog-c job-id p)) "
                "   (fn [& opt] (done-c job-id (if (> (length opt) 0) (opt 0) nil)))])";
            Janet factory = janet_wrap_nil();
            if (!JanetVm::instance().eval_string(code, "<job-helper>", &factory, &err)) {
                reg.fail(id, err.empty() ? "sys/job/spawn: failed to create job helpers" : err);
                return;
            }
            Janet pair = janet_wrap_nil();
            if (janet_checktype(factory, JANET_FUNCTION)) {
                Janet fargs[3] = {
                    jhelp::make_id(id),
                    janet_wrap_cfunction(reinterpret_cast<void *>(cfun_job_progress_helper)),
                    janet_wrap_cfunction(reinterpret_cast<void *>(cfun_job_done_helper)),
                };
                if (JanetVm::instance().pcall(janet_unwrap_function(factory), 3, fargs, &pair, &err)) {
                    const Janet *items = nullptr;
                    int32_t len = 0;
                    if (janet_indexed_view(pair, &items, &len) && len == 2) {
                        if (!JanetVm::instance().pcall(fn, 2, items, &out, &err)) reg.fail(id, err);
                        return;
                    }
                }
            }
            reg.fail(id, err.empty() ? "failed to launch job" : err);
        }
    });

    return id;
}

} // namespace lr

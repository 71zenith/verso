#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"

#include <algorithm>

namespace lr {

JobRegistry &JobRegistry::instance() {
    static JobRegistry inst;
    return inst;
}

void JobRegistry::clear() {
    jobs_.clear();
    order_.clear();
}

JobId JobRegistry::create_job(const std::string &name, Janet on_progress, Janet on_done, Janet task_fn) {
    JobId id = next_handle_id();
    JobEntry entry;
    entry.id = id;
    entry.name = name;
    entry.progress = 0.0;
    entry.status = JobStatus::Running;
    entry.on_progress.reset(on_progress);
    entry.on_done.reset(on_done);
    entry.task_fn.reset(task_fn);
    jobs_.emplace(id, std::move(entry));
    order_.push_back(id);

    // Keep recent job history bounded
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

void JobRegistry::update_progress(JobId id, double progress) {
    auto it = jobs_.find(id);
    if (it == jobs_.end()) return;
    it->second.progress = std::clamp(progress, 0.0, 1.0);
    if (JanetFunction *cb = it->second.on_progress.as_function()) {
        Janet argv[1] = {janet_wrap_number(it->second.progress)};
        JanetVm::instance().pcall(cb, 1, argv);
    }
}

void JobRegistry::fire_hook(const char *hook_name, JobId id, Janet payload) {
    auto &vm = JanetVm::instance();
    Janet binding = janet_wrap_nil();
    if (!vm.env()) return;
    if (janet_resolve(vm.env(), janet_csymbol("hook/run"), &binding) != JANET_BINDING_NONE &&
        janet_checktype(binding, JANET_FUNCTION)) {
        Janet argv[3] = {janet_ckeywordv(hook_name), jhelp::make_id(id), payload};
        vm.pcall(janet_unwrap_function(binding), 3, argv);
    }
}

void JobRegistry::complete(JobId id, Janet result) {
    auto it = jobs_.find(id);
    if (it == jobs_.end()) return;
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
    if (it == jobs_.end()) return;
    it->second.status = JobStatus::Error;
    it->second.error = error_msg;
    Janet err_val = jhelp::make_str(error_msg);
    JanetRoot err_root(err_val);

    if (JanetFunction *cb = it->second.on_done.as_function()) {
        // Call with nil or error table if 1-arg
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
    JobRegistry::instance().update_progress(id, p);
    return janet_wrap_nil();
}

extern "C" Janet cfun_job_done_helper(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    JobId id = janet_getuinteger64(argv, 0);
    JobRegistry::instance().complete(id, argv[1]);
    return janet_wrap_nil();
}
} // namespace

JobId JobRegistry::spawn_janet_job(const std::string &name, Janet task_fn, Janet on_progress, Janet on_done) {
    JobId id = create_job(name, on_progress, on_done, task_fn);

    WorkerPool::post_main([id]() {
        auto &reg = JobRegistry::instance();
        auto it = reg.jobs_.find(id);
        if (it == reg.jobs_.end()) return;
        JanetFunction *fn = it->second.task_fn.as_function();
        if (!fn) {
            reg.fail(id, "sys/job-spawn: task-fn is not a function");
            return;
        }

        Janet out = janet_wrap_nil();
        std::string err;
        if (fn->def->max_arity == 0) {
            if (JanetVm::instance().pcall(fn, 0, nullptr, &out, &err)) {
                reg.complete(id, out);
            } else {
                reg.fail(id, err);
            }
        } else {
            // Pass (progress-fn done-fn) bound to this JobId via small Janet wrapper
            std::string code =
                "(fn [job-id prog-c done-c] "
                "  [(fn [p] (prog-c job-id p)) "
                "   (fn [& opt] (done-c job-id (if (> (length opt) 0) (opt 0) nil)))])";
            Janet factory = janet_wrap_nil();
            JanetVm::instance().eval_string(code, "<job-helper>", &factory, &err);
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
                        if (!JanetVm::instance().pcall(fn, 2, items, &out, &err)) {
                            reg.fail(id, err);
                        }
                        return;
                    }
                }
            }
            reg.fail(id, err.empty() ? "failed to launch job" : err);
        }
    });

    return id;
}

Janet JobRegistry::list_janet() {
    JanetArray *arr = janet_array(static_cast<int32_t>(order_.size()));
    for (JobId id : order_) {
        auto it = jobs_.find(id);
        if (it == jobs_.end()) continue;
        const auto &j = it->second;
        JanetTable *t = janet_table(5);
        janet_table_put(t, janet_ckeywordv("id"), jhelp::make_id(j.id));
        janet_table_put(t, janet_ckeywordv("name"), jhelp::make_str(j.name));
        janet_table_put(t, janet_ckeywordv("progress"), janet_wrap_number(j.progress));
        const char *st = "running";
        if (j.status == JobStatus::Done) st = "done";
        else if (j.status == JobStatus::Error) st = "error";
        janet_table_put(t, janet_ckeywordv("status"), janet_ckeywordv(st));
        if (!j.error.empty()) {
            janet_table_put(t, janet_ckeywordv("error"), jhelp::make_str(j.error));
        }
        janet_array_push(arr, janet_wrap_table(t));
    }
    return janet_wrap_array(arr);
}

} // namespace lr

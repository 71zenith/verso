#pragma once

#include "core/types.hpp"
#include "janet/vm.hpp"

#include <string>
#include <unordered_map>
#include <vector>

namespace lr {

enum class JobStatus {
    Running,
    Done,
    Error,
};

struct JobEntry {
    JobId id = 0;
    std::string name;
    double progress = 0.0;
    JobStatus status = JobStatus::Running;
    std::string error;
    JanetRoot on_progress;
    JanetRoot on_done;
    JanetRoot task_fn;
};

class JobRegistry {
public:
    static JobRegistry &instance();

    JobId create_job(const std::string &name,
                     Janet on_progress = janet_wrap_nil(),
                     Janet on_done = janet_wrap_nil(),
                     Janet task_fn = janet_wrap_nil());

    void update_progress(JobId id, double progress);
    void complete(JobId id, Janet result);
    void fail(JobId id, const std::string &error_msg);

    JobId spawn_janet_job(const std::string &name, Janet task_fn, Janet on_progress, Janet on_done);
    Janet list_janet();

    void clear();

private:
    JobRegistry() = default;
    void fire_hook(const char *hook_name, JobId id, Janet payload);

    std::unordered_map<JobId, JobEntry> jobs_;
    std::vector<JobId> order_;
};

} // namespace lr

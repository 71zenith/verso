#pragma once

#include <atomic>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <queue>
#include <thread>
#include <vector>

namespace lr {

class WorkerPool {
public:
    explicit WorkerPool(size_t num_threads = 0);
    ~WorkerPool();

    WorkerPool(const WorkerPool &) = delete;
    WorkerPool &operator=(const WorkerPool &) = delete;

    void post_background(std::function<void()> task);
    // Posts to the GLib main loop.  Follows the first live pool; with no live
    // pool (or after that pool's shutdown) the task is dropped.  Callers need
    // no pool instance, but at most one pool is expected to own the main loop.
    static void post_main(std::function<void()> ui_task);

    void shutdown();

private:
    void worker_loop(std::stop_token st);

    std::mutex mu_;
    std::condition_variable_any cv_;
    std::queue<std::function<void()>> queue_;
    std::vector<std::jthread> workers_;
    bool stopping_ = false;

    // Per-pool state consulted by the static post_main().  s_active_pool names
    // the one pool whose main-loop stop flag post_main() currently observes;
    // a second pool never resets or clears another pool's flag.
    std::atomic<bool> main_stopping_{false};
    static std::atomic<WorkerPool *> s_active_pool;
};

} // namespace lr

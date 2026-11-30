#pragma once

#include <atomic>
#include <condition_variable>
#include <functional>
#include <mutex>
#include <queue>
#include <stop_token>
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
    // Each scheduled source id is recorded on that pool so shutdown() can
    // cancel callbacks that have not fired yet (see cancel_pending_main()).
    static void post_main(std::function<void()> ui_task);

    // Cancel every main-loop callback previously scheduled by post_main() on
    // this pool.  Ids that have already fired are ignored.  Safe to call from
    // the main thread; shutdown() calls it before joining workers so no stale
    // callback can run after teardown.  While the pool is still accepting main
    // callbacks, later post_main() calls are unaffected.
    void cancel_pending_main();

    void shutdown();

private:
    void worker_loop(std::stop_token st);
    // GLib callbacks use plain int/void* signatures so <glib.h> stays out of
    // this header.  invoke_main_cb forgets its id before running the task, so
    // the pending set never accumulates stale ids.
    static int invoke_main_cb(void *user_data);
    static void destroy_main_cb(void *user_data);

    std::mutex mu_;
    std::condition_variable_any cv_;
    std::queue<std::function<void()>> queue_;
    std::vector<std::jthread> workers_;
    bool stopping_ = false;
    // Guarded by mu_: source ids of post_main() callbacks that have not fired.
    std::vector<unsigned int> pending_main_sources_;

    // Per-pool state consulted by the static post_main().  s_active_pool names
    // the one pool whose main-loop stop flag post_main() currently observes;
    // a second pool never resets or clears another pool's flag.
    std::atomic<bool> main_stopping_{false};
    static std::atomic<WorkerPool *> s_active_pool;
};

} // namespace lr

#include "core/worker_pool.hpp"

#include <glib.h>

#include <algorithm>
#include <atomic>
#include <utility>

namespace lr {

std::atomic<WorkerPool *> WorkerPool::s_active_pool{nullptr};

WorkerPool::WorkerPool(size_t num_threads) {
    main_stopping_.store(false, std::memory_order_release);
    // post_main() is static and has no pool argument: it follows the first
    // live pool.  Never replace an already-registered pool, and never touch
    // another pool's stop flag (a second construction must not resurrect a
    // pool that has already shut down).
    WorkerPool *expected = nullptr;
    (void)s_active_pool.compare_exchange_strong(expected, this,
                                                std::memory_order_acq_rel,
                                                std::memory_order_acquire);
    if (num_threads == 0) {
        unsigned hw = std::thread::hardware_concurrency();
        num_threads = std::clamp<size_t>(hw > 0 ? hw / 2 : 2, 2, 8);
    }
    workers_.reserve(num_threads);
    for (size_t i = 0; i < num_threads; ++i) {
        workers_.emplace_back([this](std::stop_token st) { worker_loop(st); });
    }
}

WorkerPool::~WorkerPool() {
    shutdown();
}

void WorkerPool::shutdown() {
    {
        std::lock_guard lk(mu_);
        if (stopping_) return;
        stopping_ = true;
    }
    // Only this pool stops accepting main-loop callbacks.  If it is the pool
    // post_main() follows, detach it so later posts are dropped rather than
    // scheduled on a dead application loop.  Another live pool is unaffected.
    main_stopping_.store(true, std::memory_order_release);
    WorkerPool *self = this;
    (void)s_active_pool.compare_exchange_strong(self, nullptr,
                                                std::memory_order_acq_rel,
                                                std::memory_order_acquire);
    for (auto &w : workers_) {
        w.request_stop();
    }
    cv_.notify_all();
    workers_.clear();
}

void WorkerPool::post_background(std::function<void()> task) {
    {
        std::lock_guard lk(mu_);
        if (stopping_) return;
        queue_.push(std::move(task));
    }
    cv_.notify_one();
}

void WorkerPool::worker_loop(std::stop_token st) {
    while (true) {
        std::function<void()> task;
        {
            std::unique_lock lk(mu_);
            cv_.wait(lk, st, [this] { return stopping_ || !queue_.empty(); });
            if (stopping_ && queue_.empty()) {
                return;
            }
            if (queue_.empty()) {
                if (st.stop_requested()) return;
                continue;
            }
            task = std::move(queue_.front());
            queue_.pop();
        }
        if (task) {
            task();
        }
    }
}

namespace {
struct MainCallback {
    std::function<void()> fn;
};

gboolean invoke_on_main(gpointer user_data) {
    auto *cb = static_cast<MainCallback *>(user_data);
    if (cb && cb->fn) {
        cb->fn();
    }
    return G_SOURCE_REMOVE;
}

void destroy_main_cb(gpointer user_data) {
    delete static_cast<MainCallback *>(user_data);
}
} // namespace

void WorkerPool::post_main(std::function<void()> ui_task) {
    WorkerPool *pool = s_active_pool.load(std::memory_order_acquire);
    // Deterministic: drop when no pool is live, or once the followed pool has
    // shut down.  A shut-down pool that was never active cannot block others.
    if (!pool || pool->main_stopping_.load(std::memory_order_acquire)) return;
    auto *cb = new MainCallback{std::move(ui_task)};
    g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, invoke_on_main, cb, destroy_main_cb);
}

} // namespace lr

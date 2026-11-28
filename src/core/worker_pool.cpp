#include "core/worker_pool.hpp"

#include <glib.h>

#include <algorithm>
#include <atomic>
#include <utility>

namespace lr {

namespace {
// Static post_main uses a process-wide stop flag to avoid scheduling on a dead loop.
std::atomic<bool> s_main_stopping{false};
} // namespace

WorkerPool::WorkerPool(size_t num_threads) {
    s_main_stopping.store(false, std::memory_order_release);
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
        s_main_stopping.store(true, std::memory_order_release);
    }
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
    if (s_main_stopping.load(std::memory_order_acquire)) return;
    auto *cb = new MainCallback{std::move(ui_task)};
    g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, invoke_on_main, cb, destroy_main_cb);
}

} // namespace lr

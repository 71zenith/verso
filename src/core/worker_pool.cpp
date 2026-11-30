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
    // Cancel callbacks queued before shutdown: once the main loop has stopped
    // they would never fire, and firing them during teardown would touch
    // already-released objects.  Work finishing while we join sees
    // main_stopping_ == true and is dropped cleanly at schedule time instead;
    // when shutdown was not requested post_main() keeps its normal behaviour.
    cancel_pending_main();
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
    WorkerPool *owner = nullptr;
    unsigned int source_id = 0;
};
} // namespace

int WorkerPool::invoke_main_cb(void *user_data) {
    auto *cb = static_cast<MainCallback *>(user_data);
    if (!cb) return G_SOURCE_REMOVE;
    // Forget the id under the pool lock before running the task;
    // cancel_pending_main() takes the same lock to snapshot pending ids, so a
    // firing callback never leaves a stale id that could cancel a later source.
    if (cb->owner && cb->source_id) {
        std::lock_guard lk(cb->owner->mu_);
        auto &pending = cb->owner->pending_main_sources_;
        pending.erase(std::remove(pending.begin(), pending.end(), cb->source_id), pending.end());
    }
    if (cb->fn) cb->fn();
    return G_SOURCE_REMOVE;
}

void WorkerPool::destroy_main_cb(void *user_data) {
    delete static_cast<MainCallback *>(user_data);
}

void WorkerPool::post_main(std::function<void()> ui_task) {
    WorkerPool *pool = s_active_pool.load(std::memory_order_acquire);
    // Deterministic: drop when no pool is live, or once the followed pool has
    // shut down.  A shut-down pool that was never active cannot block others.
    if (!pool || pool->main_stopping_.load(std::memory_order_acquire)) return;
    auto *cb = new MainCallback{std::move(ui_task), pool, 0};
    {
        std::lock_guard lk(pool->mu_);
        // shutdown() may have flipped the stop flag between the load above and
        // here; re-check while holding the lock that guards the pending list.
        if (pool->main_stopping_.load(std::memory_order_acquire)) {
            delete cb;
            return;
        }
        guint id = g_idle_add_full(G_PRIORITY_DEFAULT_IDLE, invoke_main_cb, cb, destroy_main_cb);
        cb->source_id = id;
        pool->pending_main_sources_.push_back(id);
    }
}

void WorkerPool::cancel_pending_main() {
    std::vector<unsigned int> ids;
    {
        std::lock_guard lk(mu_);
        ids.swap(pending_main_sources_);
    }
    // Remove sources after releasing mu_: a callback already being dispatched
    // needs the lock to forget its own id, and shutdown() has already stopped
    // new posts from arriving, so nothing can be added to the swapped-out list.
    for (unsigned int id : ids) {
        g_source_remove(static_cast<guint>(id));
    }
}

} // namespace lr

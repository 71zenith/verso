#pragma once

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
    static void post_main(std::function<void()> ui_task);

    void shutdown();

private:
    void worker_loop(std::stop_token st);

    std::mutex mu_;
    std::condition_variable_any cv_;
    std::queue<std::function<void()>> queue_;
    std::vector<std::jthread> workers_;
    bool stopping_ = false;
};

} // namespace lr

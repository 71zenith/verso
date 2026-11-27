#include "ext/extensions.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"

#include <atomic>
#include <cerrno>
#include <csignal>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <poll.h>
#include <stdexcept>
#include <string>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace lr {

namespace {

struct ProcState {
    uint64_t id = 0;
    std::atomic<pid_t> pid{-1};
    std::atomic<bool> killed{false};
};

class ProcManager {
public:
    static ProcManager &instance() {
        static ProcManager inst;
        return inst;
    }

    uint64_t spawn_lines(std::vector<std::string> argv_strs,
                         std::string cwd,
                         uint64_t on_line_id,
                         uint64_t on_done_id) {
        uint64_t id = next_handle_id();
        auto st = std::make_shared<ProcState>();
        st->id = id;
        {
            std::lock_guard lk(mu_);
            procs_.emplace(id, st);
        }

        App::instance().worker_pool().post_background(
            [this, st, argv_strs = std::move(argv_strs), cwd = std::move(cwd),
             on_line_id, on_done_id]() mutable {
                int out_pipe[2] = {-1, -1};
                int err_pipe[2] = {-1, -1};
                if (pipe2(out_pipe, O_CLOEXEC) != 0 || pipe2(err_pipe, O_CLOEXEC) != 0) {
                    if (out_pipe[0] >= 0) close(out_pipe[0]);
                    if (out_pipe[1] >= 0) close(out_pipe[1]);
                    if (err_pipe[0] >= 0) close(err_pipe[0]);
                    if (err_pipe[1] >= 0) close(err_pipe[1]);
                    erase_proc(st->id);
                    finish_callbacks(on_line_id, on_done_id, -1, "proc/spawn-lines: pipe2 failed");
                    return;
                }

                pid_t child = fork();
                if (child < 0) {
                    close(out_pipe[0]);
                    close(out_pipe[1]);
                    close(err_pipe[0]);
                    close(err_pipe[1]);
                    erase_proc(st->id);
                    finish_callbacks(on_line_id, on_done_id, -1, "proc/spawn-lines: fork failed");
                    return;
                }

                if (child == 0) {
                    dup2(out_pipe[1], STDOUT_FILENO);
                    dup2(err_pipe[1], STDERR_FILENO);
                    close(out_pipe[0]);
                    close(out_pipe[1]);
                    close(err_pipe[0]);
                    close(err_pipe[1]);

                    int devnull = open("/dev/null", O_RDONLY);
                    if (devnull >= 0) {
                        dup2(devnull, STDIN_FILENO);
                        close(devnull);
                    }
                    if (!cwd.empty()) {
                        if (chdir(cwd.c_str()) != 0) {
                            _exit(127);
                        }
                    }

                    std::vector<char *> cargv;
                    cargv.reserve(argv_strs.size() + 1);
                    for (auto &s : argv_strs) cargv.push_back(s.data());
                    cargv.push_back(nullptr);
                    execvp(cargv[0], cargv.data());
                    _exit(127);
                }

                close(out_pipe[1]);
                close(err_pipe[1]);
                st->pid.store(child, std::memory_order_release);
                if (st->killed.load(std::memory_order_acquire)) {
                    kill(child, SIGTERM);
                }

                fcntl(out_pipe[0], F_SETFL, O_NONBLOCK);
                fcntl(err_pipe[0], F_SETFL, O_NONBLOCK);

                bool out_open = true;
                bool err_open = true;
                std::string stdout_buf;
                std::string stderr_buf;
                constexpr size_t kMaxStderr = 256 * 1024;
                char chunk[4096];

                auto emit_line = [&](std::string line) {
                    if (!line.empty() && line.back() == '\r') line.pop_back();
                    if (on_line_id == 0) return;
                    WorkerPool::post_main([on_line_id, line = std::move(line)]() {
                        JanetRoot cb = MainCallbackStore::instance().get(on_line_id);
                        if (JanetFunction *fn = cb.as_function()) {
                            Janet arg = jhelp::make_str(line);
                            JanetVm::instance().pcall(fn, 1, &arg);
                        }
                    });
                };

                while (out_open || err_open) {
                    struct pollfd pfds[2];
                    int nfds = 0;
                    int out_idx = -1, err_idx = -1;
                    if (out_open) {
                        out_idx = nfds;
                        pfds[nfds++] = {out_pipe[0], POLLIN, 0};
                    }
                    if (err_open) {
                        err_idx = nfds;
                        pfds[nfds++] = {err_pipe[0], POLLIN, 0};
                    }

                    int prc = poll(pfds, static_cast<nfds_t>(nfds), 200);
                    if (prc < 0 && errno == EINTR) continue;

                    if (out_open && out_idx >= 0 && (pfds[out_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
                        for (;;) {
                            ssize_t n = read(out_pipe[0], chunk, sizeof(chunk));
                            if (n > 0) {
                                stdout_buf.append(chunk, static_cast<size_t>(n));
                                size_t pos = 0;
                                while (true) {
                                    size_t nl = stdout_buf.find('\n', pos);
                                    if (nl == std::string::npos) {
                                        if (pos > 0) stdout_buf.erase(0, pos);
                                        break;
                                    }
                                    emit_line(stdout_buf.substr(pos, nl - pos));
                                    pos = nl + 1;
                                }
                            } else if (n == 0) {
                                out_open = false;
                                break;
                            } else {
                                if (errno == EINTR) continue;
                                if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                                out_open = false;
                                break;
                            }
                        }
                    }

                    if (err_open && err_idx >= 0 && (pfds[err_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
                        for (;;) {
                            ssize_t n = read(err_pipe[0], chunk, sizeof(chunk));
                            if (n > 0) {
                                if (stderr_buf.size() < kMaxStderr) {
                                    size_t take = std::min(static_cast<size_t>(n), kMaxStderr - stderr_buf.size());
                                    stderr_buf.append(chunk, take);
                                }
                            } else if (n == 0) {
                                err_open = false;
                                break;
                            } else {
                                if (errno == EINTR) continue;
                                if (errno == EAGAIN || errno == EWOULDBLOCK) break;
                                err_open = false;
                                break;
                            }
                        }
                    }
                }

                if (!stdout_buf.empty()) {
                    emit_line(std::move(stdout_buf));
                }

                close(out_pipe[0]);
                close(err_pipe[0]);

                int status = 0;
                while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
                }
                int exit_code = -1;
                if (WIFEXITED(status)) {
                    exit_code = WEXITSTATUS(status);
                } else if (WIFSIGNALED(status)) {
                    exit_code = 128 + WTERMSIG(status);
                }

                erase_proc(st->id);
                finish_callbacks(on_line_id, on_done_id, exit_code, std::move(stderr_buf));
            });

        return id;
    }

    bool kill_proc(uint64_t id) {
        std::shared_ptr<ProcState> st;
        {
            std::lock_guard lk(mu_);
            auto it = procs_.find(id);
            if (it == procs_.end()) return false;
            st = it->second;
        }
        st->killed.store(true, std::memory_order_release);
        pid_t p = st->pid.load(std::memory_order_acquire);
        if (p > 0) {
            return kill(p, SIGTERM) == 0;
        }
        return true;
    }

    void shutdown() {
        std::vector<std::shared_ptr<ProcState>> active;
        {
            std::lock_guard lk(mu_);
            active.reserve(procs_.size());
            for (const auto &[_, st] : procs_) active.push_back(st);
        }
        for (const auto &st : active) {
            st->killed.store(true, std::memory_order_release);
            pid_t p = st->pid.load(std::memory_order_acquire);
            if (p > 0) kill(p, SIGTERM);
        }
    }

private:
    ProcManager() = default;

    void erase_proc(uint64_t id) {
        std::lock_guard lk(mu_);
        procs_.erase(id);
    }

    static void finish_callbacks(uint64_t on_line_id, uint64_t on_done_id, int exit_code, std::string err_str) {
        WorkerPool::post_main([on_line_id, on_done_id, exit_code, err_str = std::move(err_str)]() {
            if (on_line_id != 0) MainCallbackStore::instance().erase(on_line_id);
            if (on_done_id != 0) {
                JanetRoot done_cb = MainCallbackStore::instance().take(on_done_id);
                if (JanetFunction *fn = done_cb.as_function()) {
                    Janet args[2] = {
                        janet_wrap_number(static_cast<double>(exit_code)),
                        jhelp::make_str(err_str),
                    };
                    JanetVm::instance().pcall(fn, 2, args);
                }
            }
        });
    }

    std::mutex mu_;
    std::unordered_map<uint64_t, std::shared_ptr<ProcState>> procs_;
};

extern "C" Janet cfun_proc_spawn_lines(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const Janet *items = nullptr;
    int32_t len = 0;
    if (!janet_indexed_view(argv[0], &items, &len) || len <= 0) {
        janet_panic("proc/spawn-lines: argv must be a non-empty array or tuple");
    }
    Janet opts = argc >= 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::vector<std::string> cmd_argv;
        cmd_argv.reserve(static_cast<size_t>(len));
        for (int32_t i = 0; i < len; ++i) {
            std::string s = jhelp::to_std_string(items[i]);
            if (s.empty()) throw std::runtime_error("proc/spawn-lines: empty argv element");
            cmd_argv.push_back(std::move(s));
        }

        std::string cwd = jhelp::opt_string_field(opts, "cwd").value_or("");
        Janet on_line = jhelp::opt_field(opts, "on-line");
        Janet on_done = jhelp::opt_field(opts, "on-done");
        uint64_t on_line_id = janet_checktype(on_line, JANET_FUNCTION)
                                  ? MainCallbackStore::instance().store(on_line)
                                  : 0;
        uint64_t on_done_id = janet_checktype(on_done, JANET_FUNCTION)
                                  ? MainCallbackStore::instance().store(on_done)
                                  : 0;

        uint64_t id = ProcManager::instance().spawn_lines(std::move(cmd_argv), std::move(cwd), on_line_id, on_done_id);
        return jhelp::make_id(id);
    });
}

extern "C" Janet cfun_proc_kill(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    uint64_t id = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(ProcManager::instance().kill_proc(id) ? 1 : 0);
    });
}

const JanetReg proc_cfuns[] = {
    {"spawn-lines", cfun_proc_spawn_lines, "(proc/spawn-lines argv &opt {:on-line fn :on-done fn :cwd str})"},
    {"kill", cfun_proc_kill, "(proc/kill proc-id)"},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_proc_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "proc", proc_cfuns);
}

void shutdown_proc_ext() {
    ProcManager::instance().shutdown();
}

} // namespace lr

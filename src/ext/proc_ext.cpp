#include "ext/extensions.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"

#include <atomic>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdlib>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <poll.h>
#include <stdexcept>
#include <string>
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <thread>
#include <unistd.h>
#include <unordered_map>
#include <vector>

extern char **environ;

namespace lr {

namespace {

struct ProcState {
    uint64_t id = 0;
    std::atomic<pid_t> pid{-1};
    std::atomic<bool> killed{false};
    std::atomic<bool> force_kill{false}; // escalate SIGTERM -> SIGKILL at shutdown
    std::atomic<bool> reaped{false};     // set by the background reader after waitpid()
};

// Resolve PATH in the parent so the child only needs async-signal-safe calls.
std::string resolve_exec_path(const std::string &program) {
    if (program.find('/') != std::string::npos) return program;
    const char *path_env = std::getenv("PATH");
    if (!path_env) return program;
    std::string path = path_env;
    size_t start = 0;
    while (start <= path.size()) {
        size_t end = path.find(':', start);
        std::string dir = path.substr(start, end == std::string::npos ? std::string::npos : end - start);
        if (dir.empty()) dir = ".";
        std::string candidate = (!dir.empty() && dir.back() == '/') ? dir + program : dir + "/" + program;
        struct stat st{};
        if (access(candidate.c_str(), X_OK) == 0 && stat(candidate.c_str(), &st) == 0 &&
            S_ISREG(st.st_mode)) {
            return candidate;
        }
        if (end == std::string::npos) break;
        start = end + 1;
    }
    return program; // execve() in the child will fail, as execvp() would
}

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
                // Do all allocation/PATH resolution before fork(); the child is signal-safe only.
                std::vector<char *> cargv;
                cargv.reserve(argv_strs.size() + 1);
                for (auto &s : argv_strs) cargv.push_back(s.data());
                cargv.push_back(nullptr);
                std::string exec_path = resolve_exec_path(argv_strs[0]);

                int out_pipe[2] = {-1, -1};
                int err_pipe[2] = {-1, -1};
                if (pipe2(out_pipe, O_CLOEXEC) != 0 || pipe2(err_pipe, O_CLOEXEC) != 0) {
                    if (out_pipe[0] >= 0) close(out_pipe[0]);
                    if (out_pipe[1] >= 0) close(out_pipe[1]);
                    if (err_pipe[0] >= 0) close(err_pipe[0]);
                    if (err_pipe[1] >= 0) close(err_pipe[1]);
                    erase_proc(st->id);
                    finish_callbacks(on_line_id, on_done_id, -1, "proc/lines/spawn: pipe2 failed");
                    return;
                }

                pid_t child = fork();
                if (child < 0) {
                    close(out_pipe[0]);
                    close(out_pipe[1]);
                    close(err_pipe[0]);
                    close(err_pipe[1]);
                    erase_proc(st->id);
                    finish_callbacks(on_line_id, on_done_id, -1, "proc/lines/spawn: fork failed");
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
                    if (!cwd.empty() && chdir(cwd.c_str()) != 0) {
                        _exit(127);
                    }

                    execve(exec_path.c_str(), cargv.data(), environ);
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
                bool stdout_truncated = false;
                bool child_reaped = false;
                int status = 0;
                std::string stdout_buf;
                std::string stderr_buf;
                constexpr size_t kMaxStderr = 256 * 1024;
                constexpr size_t kMaxStdout = 1024 * 1024;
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

                auto append_stdout = [&](size_t count) {
                    if (stdout_buf.size() + count <= kMaxStdout) {
                        stdout_buf.append(chunk, count);
                    } else {
                        stdout_truncated = true;
                        if (stdout_buf.size() < kMaxStdout) {
                            stdout_buf.append(chunk, kMaxStdout - stdout_buf.size());
                        }
                    }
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
                };

                auto append_stderr = [&](size_t count) {
                    if (stderr_buf.size() >= kMaxStderr) return;
                    size_t take = std::min(count, kMaxStderr - stderr_buf.size());
                    stderr_buf.append(chunk, take);
                };

                // Final non-blocking drain once the direct child has been reaped:
                // a forked daemon may keep the pipe write ends open forever.
                auto drain_remaining = [&](int fd, bool is_stdout) {
                    for (;;) {
                        ssize_t n = read(fd, chunk, sizeof(chunk));
                        if (n > 0) {
                            if (is_stdout) append_stdout(static_cast<size_t>(n));
                            else append_stderr(static_cast<size_t>(n));
                            continue;
                        }
                        if (n == 0) break;
                        if (errno == EINTR) continue;
                        break; // EAGAIN/EWOULDBLOCK or error
                    }
                };

                while (out_open || err_open) {
                    // shutdown() escalates to SIGKILL if SIGTERM did not stop the child.
                    if (st->force_kill.load(std::memory_order_acquire)) {
                        kill(child, SIGKILL);
                    }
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
                                append_stdout(static_cast<size_t>(n));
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
                                append_stderr(static_cast<size_t>(n));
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

                    // Reap without blocking. Once the direct child is gone, stop
                    // waiting for EOF: a daemon that inherited the pipes would
                    // otherwise block this worker forever and deadlock shutdown().
                    pid_t wr = waitpid(child, &status, WNOHANG);
                    if (wr == child) {
                        child_reaped = true;
                        break;
                    }
                    if (wr < 0 && errno != EINTR) {
                        child_reaped = true; // e.g. ECHILD; avoid spinning/hanging
                        break;
                    }
                }

                if (child_reaped) {
                    drain_remaining(out_pipe[0], true);
                    drain_remaining(err_pipe[0], false);
                }

                if (!stdout_buf.empty()) {
                    emit_line(std::move(stdout_buf));
                }

                close(out_pipe[0]);
                close(err_pipe[0]);

                if (!child_reaped) {
                    while (waitpid(child, &status, 0) < 0 && errno == EINTR) {
                    }
                }
                st->reaped.store(true, std::memory_order_release);
                int exit_code = -1;
                if (WIFEXITED(status)) {
                    exit_code = WEXITSTATUS(status);
                } else if (WIFSIGNALED(status)) {
                    exit_code = 128 + WTERMSIG(status);
                }

                if (stdout_truncated) {
                    if (!stderr_buf.empty()) stderr_buf += '\n';
                    stderr_buf += "(stdout truncated at 1 MiB)";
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
        // The pid is not published yet; the worker will deliver SIGTERM as soon
        // as it is. No signal was sent now, so do not claim success.
        return false;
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

        // Wait for all children to be reaped before pool_.shutdown(); escalate after grace.
        using clock = std::chrono::steady_clock;
        auto deadline = clock::now() + std::chrono::milliseconds(1000);
        bool escalated = false;
        while (true) {
            bool all_reaped = true;
            for (const auto &st : active) {
                if (!st->reaped.load(std::memory_order_acquire)) {
                    all_reaped = false;
                    break;
                }
            }
            if (all_reaped) break;
            auto now = clock::now();
            if (!escalated && now >= deadline) {
                escalated = true;
                for (const auto &st : active) {
                    st->force_kill.store(true, std::memory_order_release);
                    pid_t p = st->pid.load(std::memory_order_acquire);
                    if (p > 0) kill(p, SIGKILL);
                }
                deadline = now + std::chrono::milliseconds(1000);
            } else if (escalated && now >= deadline) {
                break; // best effort: do not block shutdown forever
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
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
        janet_panic("proc/lines/spawn: argv must be a non-empty array or tuple");
    }
    Janet opts = argc >= 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::vector<std::string> cmd_argv;
        cmd_argv.reserve(static_cast<size_t>(len));
        for (int32_t i = 0; i < len; ++i) {
            std::string s = jhelp::to_std_string(items[i]);
            if (s.empty()) throw std::runtime_error("proc/lines/spawn: empty argv element");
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
    {"lines/spawn", cfun_proc_spawn_lines, "(proc/lines/spawn argv &opt {:on-line fn :on-done fn :cwd str})"},
    {"process/kill", cfun_proc_kill, "(proc/process/kill proc-id)"},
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

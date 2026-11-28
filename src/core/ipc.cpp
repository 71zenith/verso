#include "core/ipc.hpp"
#include "janet/vm.hpp"

#include <glib-unix.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include <cerrno>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <thread>

namespace lr {

std::filesystem::path default_socket_path() {
    if (const char *rt = std::getenv("XDG_RUNTIME_DIR"); rt && *rt) {
        return std::filesystem::path(rt) / "verso.sock";
    }
    return std::filesystem::path("/tmp") / ("verso-" + std::to_string(getuid()) + ".sock");
}

std::string escape_janet_string(const std::string &s) {
    std::string out;
    out.reserve(s.size() + 8);
    for (unsigned char c : s) {
        switch (c) {
        case '\\': out += "\\\\"; break;
        case '"': out += "\\\""; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default: out.push_back(static_cast<char>(c)); break;
        }
    }
    return out;
}

namespace {

int connect_unix(const std::filesystem::path &sock_path) {
    int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return -1;

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::string s = sock_path.string();
    if (s.size() >= sizeof(addr.sun_path)) {
        ::close(fd);
        errno = ENAMETOOLONG;
        return -1;
    }
    std::memcpy(addr.sun_path, s.c_str(), s.size() + 1);
    if (::connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) < 0) {
        int saved = errno;
        ::close(fd);
        errno = saved;
        return -1;
    }
    return fd;
}

bool write_all(int fd, const char *data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = ::write(fd, data + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
                continue;
            }
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

struct ClientConn {
    int fd = -1;
    guint source_id = 0;
    std::string buf;
};

void close_conn(ClientConn *conn) {
    if (!conn) return;
    if (conn->source_id != 0) {
        g_source_remove(conn->source_id);
        conn->source_id = 0;
    }
    if (conn->fd >= 0) {
        ::close(conn->fd);
        conn->fd = -1;
    }
    delete conn;
}

void process_request(ClientConn *conn) {
    std::string expr = conn->buf;
    while (!expr.empty() && expr.back() == '\0') {
        expr.pop_back();
    }
    std::string reply;
    if (expr.empty()) {
        reply = "nil\n";
    } else {
        Janet out = janet_wrap_nil();
        std::string err;
        if (JanetVm::instance().eval_string(expr, "<ipc>", &out, &err)) {
            reply = JanetVm::instance().format_value(out) + "\n";
        } else {
            reply = "ERROR: " + err + "\n";
        }
    }
    write_all(conn->fd, reply.data(), reply.size());
    close_conn(conn);
}

gboolean on_client_readable(gint fd, GIOCondition cond, gpointer user_data) {
    auto *conn = static_cast<ClientConn *>(user_data);
    if (cond & (G_IO_ERR | G_IO_NVAL)) {
        conn->source_id = 0;
        close_conn(conn);
        return G_SOURCE_REMOVE;
    }

    char tmp[4096];
    while (true) {
        ssize_t n = ::read(fd, tmp, sizeof(tmp));
        if (n > 0) {
            conn->buf.append(tmp, static_cast<size_t>(n));
            if (conn->buf.find('\0') != std::string::npos) {
                conn->source_id = 0;
                process_request(conn);
                return G_SOURCE_REMOVE;
            }
        } else if (n == 0) {
            conn->source_id = 0;
            process_request(conn);
            return G_SOURCE_REMOVE;
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) {
                break;
            }
            if (errno == EINTR) continue;
            conn->source_id = 0;
            close_conn(conn);
            return G_SOURCE_REMOVE;
        }
    }
    if (cond & G_IO_HUP) {
        conn->source_id = 0;
        process_request(conn);
        return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
}

} // namespace

IpcServer::~IpcServer() {
    stop();
}

bool IpcServer::start(const std::filesystem::path &sock_path, std::string &err_out) {
    stop();
    owns_socket_ = false;
    sock_path_ = sock_path;

    if (sock_path_.has_parent_path()) {
        std::error_code ec;
        std::filesystem::create_directories(sock_path_.parent_path(), ec);
    }

    // Probe existing socket path: if active daemon answers, refuse; if ECONNREFUSED, unlink stale socket.
    struct stat st{};
    if (::lstat(sock_path_.c_str(), &st) == 0) {
        if (!S_ISSOCK(st.st_mode)) {
            err_out = "socket path exists and is not a socket: " + sock_path_.string();
            return false;
        }
        int probe = connect_unix(sock_path_);
        if (probe >= 0) {
            ::close(probe);
            err_out = "daemon already listening on " + sock_path_.string();
            return false;
        }
        if (errno == ECONNREFUSED || errno == ENOENT) {
            ::unlink(sock_path_.c_str());
        } else {
            err_out = "failed probing existing socket: " + std::string(std::strerror(errno));
            return false;
        }
    }

    listen_fd_ = ::socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (listen_fd_ < 0) {
        err_out = "socket() failed: " + std::string(std::strerror(errno));
        return false;
    }

    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    std::string s = sock_path_.string();
    if (s.size() >= sizeof(addr.sun_path)) {
        err_out = "socket path too long: " + s;
        ::close(listen_fd_);
        listen_fd_ = -1;
        return false;
    }
    std::memcpy(addr.sun_path, s.c_str(), s.size() + 1);

    if (::bind(listen_fd_, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) < 0) {
        err_out = "bind() failed: " + std::string(std::strerror(errno));
        ::close(listen_fd_);
        listen_fd_ = -1;
        return false;
    }

    if (::listen(listen_fd_, 32) < 0) {
        err_out = "listen() failed: " + std::string(std::strerror(errno));
        ::close(listen_fd_);
        listen_fd_ = -1;
        return false;
    }

    source_id_ = g_unix_fd_add(listen_fd_, G_IO_IN, on_accept_ready, this);
    owns_socket_ = true;
    return true;
}

void IpcServer::stop() {
    if (source_id_ != 0) {
        g_source_remove(source_id_);
        source_id_ = 0;
    }
    if (listen_fd_ >= 0) {
        ::close(listen_fd_);
        listen_fd_ = -1;
    }
    // Only remove the socket if this process actually bound it. A client that
    // failed to bind because a live daemon owns the path must never unlink it.
    if (owns_socket_ && !sock_path_.empty()) {
        struct stat st{};
        if (::lstat(sock_path_.c_str(), &st) == 0 && S_ISSOCK(st.st_mode)) {
            ::unlink(sock_path_.c_str());
        }
        owns_socket_ = false;
    }
    sock_path_.clear();
}

gboolean IpcServer::on_accept_ready(gint /*fd*/, GIOCondition /*cond*/, gpointer user_data) {
    static_cast<IpcServer *>(user_data)->handle_accept();
    return G_SOURCE_CONTINUE;
}

void IpcServer::handle_accept() {
    while (listen_fd_ >= 0) {
        int client_fd = ::accept4(listen_fd_, nullptr, nullptr, SOCK_NONBLOCK | SOCK_CLOEXEC);
        if (client_fd < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            break;
        }
        auto *conn = new ClientConn();
        conn->fd = client_fd;
        conn->source_id = g_unix_fd_add(client_fd,
                                        static_cast<GIOCondition>(G_IO_IN | G_IO_HUP | G_IO_ERR),
                                        on_client_readable,
                                        conn);
    }
}

namespace {

int connect_unix(const std::filesystem::path &sock_path);

// Fork `--daemon --socket <sock_path> [extra_args...]`, wait for readiness, and reap immediately if it exits early.
int spawn_and_wait_daemon(const std::filesystem::path &sock_path,
                          const std::filesystem::path &self_exe,
                          const std::vector<std::string> &daemon_args,
                          int max_polls,
                          int poll_ms,
                          int *out_connected_fd = nullptr) {
    pid_t pid = ::fork();
    if (pid < 0) {
        std::fprintf(stderr, "verso: fork() failed while starting daemon: %s\n", std::strerror(errno));
        return 1;
    }
    if (pid == 0) {
        ::setsid();
        // Detach from the spawning client's stdio. Without this, a backgrounded
        // daemon keeps stdout/stderr pipes open forever and `$(verso -e ...)` hangs.
        int devnull = ::open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            ::dup2(devnull, STDIN_FILENO);
            ::dup2(devnull, STDOUT_FILENO);
            ::dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) ::close(devnull);
        }
        std::string exe = self_exe.empty() ? "verso" : self_exe.string();
        std::string sock_str = sock_path.string();
        std::vector<const char *> argv;
        argv.push_back(exe.c_str());
        argv.push_back("--daemon-child");
        argv.push_back("--socket");
        argv.push_back(sock_str.c_str());
        for (const auto &a : daemon_args) {
            argv.push_back(a.c_str());
        }
        argv.push_back(nullptr);
        ::execvp(exe.c_str(), const_cast<char *const *>(argv.data()));
        _exit(127);
    }

    for (int i = 0; i < max_polls; ++i) {
        int status = 0;
        pid_t w = ::waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            int code = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
            std::fprintf(stderr, "verso: daemon exited prematurely during startup (code %d)\n", code);
            return code != 0 ? code : 1;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(poll_ms));
        int fd = connect_unix(sock_path);
        if (fd >= 0) {
            if (out_connected_fd) {
                *out_connected_fd = fd;
            } else {
                ::close(fd);
            }
            return 0;
        }
    }

    int status = 0;
    if (::waitpid(pid, &status, WNOHANG) == pid) {
        int code = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
        std::fprintf(stderr, "verso: daemon exited prematurely during startup (code %d)\n", code);
        return code != 0 ? code : 1;
    }
    std::fprintf(stderr, "verso: timed out waiting for daemon at %s\n", sock_path.c_str());
    return 1;
}

bool send_quit_and_wait(const std::filesystem::path &sock_path) {
    int fd = connect_unix(sock_path);
    if (fd < 0) return true;
    const std::string quit_payload = "(daemon/quit)";
    write_all(fd, quit_payload.data(), quit_payload.size());
    ::shutdown(fd, SHUT_WR);
    char drain[256];
    while (::read(fd, drain, sizeof(drain)) > 0) {
    }
    ::close(fd);

    for (int i = 0; i < 120; ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(25));
        int probe = connect_unix(sock_path);
        if (probe < 0) {
            if (errno == ENOENT || errno == ECONNREFUSED) {
                return true;
            }
        } else {
            ::close(probe);
        }
    }
    return false;
}

} // namespace

int IpcClient::run_client(const std::filesystem::path &sock_path,
                          const std::filesystem::path &self_exe,
                          bool allow_spawn,
                          const std::string &eval_expr,
                          const std::vector<std::string> &files,
                          const std::vector<std::string> &daemon_args,
                          const std::vector<std::string> &load_files) {
    int fd = connect_unix(sock_path);
    if (fd < 0 && allow_spawn && (errno == ENOENT || errno == ECONNREFUSED)) {
        int spawn_rc = spawn_and_wait_daemon(sock_path, self_exe, daemon_args, 150, 20, &fd);
        if (spawn_rc != 0) {
            return spawn_rc;
        }
    }

    if (fd < 0) {
        std::fprintf(stderr, "verso: failed to connect to daemon at %s: %s\n",
                     sock_path.c_str(), std::strerror(errno));
        return 1;
    }

    const char *act_tok_env = std::getenv("XDG_ACTIVATION_TOKEN");
    std::string act_tok = act_tok_env ? act_tok_env : "";
    std::string tok_lit = "\"" + escape_janet_string(act_tok) + "\"";

    std::string load_prefix;
    for (const auto &lf : load_files) {
        std::error_code ec;
        auto abs = std::filesystem::weakly_canonical(lf, ec);
        std::string p = ec ? lf : abs.string();
        load_prefix += "(dofile \"" + escape_janet_string(p) + "\") ";
    }

    std::string payload;
    if (!eval_expr.empty()) {
        if (!act_tok.empty()) {
            payload = "(do (ipc/set-activation-token " + tok_lit + ") " + load_prefix + eval_expr + ")";
        } else if (!load_prefix.empty()) {
            payload = "(do " + load_prefix + eval_expr + ")";
        } else {
            payload = eval_expr;
        }
    } else if (!files.empty()) {
        std::string open_call = "(ipc/open-files @[";
        for (size_t i = 0; i < files.size(); ++i) {
            std::error_code ec;
            auto abs = std::filesystem::weakly_canonical(files[i], ec);
            std::string p = ec ? files[i] : abs.string();
            if (i > 0) open_call.push_back(' ');
            open_call += "\"" + escape_janet_string(p) + "\"";
        }
        open_call += "] " + tok_lit + ")";
        payload = load_prefix.empty() ? open_call : ("(do " + load_prefix + open_call + ")");
    } else if (!load_prefix.empty()) {
        payload = "(do " + load_prefix + "(ipc/open-default " + tok_lit + "))";
    } else {
        payload = "(ipc/open-default " + tok_lit + ")";
    }

    if (!write_all(fd, payload.data(), payload.size())) {
        std::fprintf(stderr, "verso: write failed\n");
        ::close(fd);
        return 1;
    }
    ::shutdown(fd, SHUT_WR);

    std::string reply;
    char buf[4096];
    while (true) {
        ssize_t n = ::read(fd, buf, sizeof(buf));
        if (n > 0) {
            reply.append(buf, static_cast<size_t>(n));
        } else if (n == 0) {
            break;
        } else {
            if (errno == EINTR) continue;
            break;
        }
    }
    ::close(fd);

    if (reply.rfind("ERROR:", 0) == 0) {
        std::fwrite(reply.data(), 1, reply.size(), stderr);
        return 1;
    }
    std::fwrite(reply.data(), 1, reply.size(), stdout);
    return 0;
}

int IpcClient::restart_daemon(const std::filesystem::path &sock_path,
                              const std::filesystem::path &self_exe,
                              const std::vector<std::string> &daemon_args) {
    if (!send_quit_and_wait(sock_path)) {
        std::fprintf(stderr, "verso: timed out waiting for old daemon at %s to stop\n",
                     sock_path.c_str());
        return 1;
    }
    return spawn_and_wait_daemon(sock_path, self_exe, daemon_args, 160, 25);
}

int IpcClient::start_daemon_bg(const std::filesystem::path &sock_path,
                               const std::filesystem::path &self_exe,
                               const std::vector<std::string> &daemon_args) {
    int probe = connect_unix(sock_path);
    if (probe >= 0) {
        ::close(probe);
        std::printf("verso: daemon already running at %s\n", sock_path.c_str());
        return 0;
    }
    return spawn_and_wait_daemon(sock_path, self_exe, daemon_args, 160, 25);
}

int IpcClient::stop_daemon(const std::filesystem::path &sock_path) {
    int probe = connect_unix(sock_path);
    if (probe < 0) {
        std::fprintf(stderr, "verso: no running daemon at %s\n", sock_path.c_str());
        return 1;
    }
    ::close(probe);
    if (!send_quit_and_wait(sock_path)) {
        std::fprintf(stderr, "verso: timed out waiting for daemon at %s to stop\n", sock_path.c_str());
        return 1;
    }
    std::printf("verso: daemon stopped\n");
    return 0;
}

int IpcClient::check_status(const std::filesystem::path &sock_path) {
    int fd = connect_unix(sock_path);
    if (fd < 0) {
        std::printf("verso: daemon not running (%s)\n", sock_path.c_str());
        return 1;
    }
    const std::string ping = ":ok";
    bool ok = write_all(fd, ping.data(), ping.size());
    ::shutdown(fd, SHUT_WR);
    char drain[64];
    while (ok && ::read(fd, drain, sizeof(drain)) > 0) {
    }
    ::close(fd);
    std::printf("verso: daemon running at %s\n", sock_path.c_str());
    return 0;
}

} // namespace lr

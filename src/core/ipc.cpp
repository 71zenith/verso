#include "core/ipc.hpp"
#include "janet/helpers.hpp"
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
#include <thread>

namespace lr {

std::filesystem::path default_socket_path() {
    if (const char *rt = std::getenv("XDG_RUNTIME_DIR"); rt && *rt) {
        return std::filesystem::path(rt) / "verso.sock";
    }
    return std::filesystem::path("/tmp") / ("verso-" + std::to_string(getuid()) + ".sock");
}

struct IpcClientConn {
    int fd = -1;
    guint read_source_id = 0;
    guint write_source_id = 0;
    IpcServer *server = nullptr;
    std::string buf;   // inbound request, bounded
    std::string out;   // outbound reply, written through a G_IO_OUT watch
    size_t out_sent = 0;
};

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

// Blocking client sockets: retry EINTR only; EAGAIN would be a bug.
bool write_all(int fd, const char *data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = ::write(fd, data + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

constexpr size_t kMaxRequestBytes = 1024 * 1024;

// Returns 1=flushed, 0=would block, -1=error; never sleeps in the main loop.
int flush_outbound(IpcClientConn *conn) {
    while (conn->out_sent < conn->out.size()) {
        ssize_t n = ::write(conn->fd,
                            conn->out.data() + conn->out_sent,
                            conn->out.size() - conn->out_sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK) return 0;
            return -1;
        }
        if (n == 0) return -1;
        conn->out_sent += static_cast<size_t>(n);
    }
    return 1;
}

} // namespace

void IpcServer::close_client(IpcClientConn *conn) {
    if (!conn) return;
    std::erase(clients_, conn);
    if (conn->read_source_id != 0) {
        g_source_remove(conn->read_source_id);
        conn->read_source_id = 0;
    }
    if (conn->write_source_id != 0) {
        g_source_remove(conn->write_source_id);
        conn->write_source_id = 0;
    }
    if (conn->fd >= 0) {
        ::close(conn->fd);
        conn->fd = -1;
    }
    delete conn;
}

void IpcServer::queue_reply(IpcClientConn *conn, std::string reply) {
    conn->out = std::move(reply);
    conn->out_sent = 0;
    int rc = flush_outbound(conn);
    if (rc != 0) {
        close_client(conn); // fully written or hard error
        return;
    }
    // Would-block: wait for a G_IO_OUT watch instead of spinning.
    conn->write_source_id = g_unix_fd_add(conn->fd, G_IO_OUT, on_client_writable, conn);
    if (conn->write_source_id == 0) close_client(conn);
}

void IpcServer::process_request(IpcClientConn *conn) {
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
    queue_reply(conn, std::move(reply));
}

gboolean IpcServer::on_client_writable(gint /*fd*/, GIOCondition cond, gpointer user_data) {
    auto *conn = static_cast<IpcClientConn *>(user_data);
    auto *self = conn ? conn->server : nullptr;
    if (!self) return G_SOURCE_REMOVE;
    if (cond & (G_IO_ERR | G_IO_NVAL | G_IO_HUP)) {
        conn->write_source_id = 0;
        self->close_client(conn);
        return G_SOURCE_REMOVE;
    }
    int rc = flush_outbound(conn);
    if (rc == 0) return G_SOURCE_CONTINUE;
    conn->write_source_id = 0;
    self->close_client(conn);
    return G_SOURCE_REMOVE;
}

gboolean IpcServer::on_client_readable(gint fd, GIOCondition cond, gpointer user_data) {
    auto *conn = static_cast<IpcClientConn *>(user_data);
    auto *self = conn ? conn->server : nullptr;
    if (!self) return G_SOURCE_REMOVE;
    if (cond & (G_IO_ERR | G_IO_NVAL)) {
        conn->read_source_id = 0;
        self->close_client(conn);
        return G_SOURCE_REMOVE;
    }

    char tmp[4096];
    while (true) {
        ssize_t n = ::read(fd, tmp, sizeof(tmp));
        if (n > 0) {
            if (conn->buf.size() + static_cast<size_t>(n) > kMaxRequestBytes) {
                conn->read_source_id = 0;
                self->close_client(conn);
                return G_SOURCE_REMOVE;
            }
            conn->buf.append(tmp, static_cast<size_t>(n));
            if (conn->buf.find('\0') != std::string::npos) {
                conn->read_source_id = 0;
                self->process_request(conn);
                return G_SOURCE_REMOVE;
            }
        } else if (n == 0) {
            conn->read_source_id = 0;
            self->process_request(conn);
            return G_SOURCE_REMOVE;
        } else {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            if (errno == EINTR) continue;
            conn->read_source_id = 0;
            self->close_client(conn);
            return G_SOURCE_REMOVE;
        }
    }
    if (cond & G_IO_HUP) {
        conn->read_source_id = 0;
        self->process_request(conn);
        return G_SOURCE_REMOVE;
    }
    return G_SOURCE_CONTINUE;
}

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
    // The path is ours as soon as bind() succeeds; every later failure must
    // unlink it, not leave a stale socket behind.
    owns_socket_ = true;

    if (::listen(listen_fd_, 32) < 0) {
        err_out = "listen() failed: " + std::string(std::strerror(errno));
        ::close(listen_fd_);
        listen_fd_ = -1;
        stop();
        return false;
    }

    guint src = g_unix_fd_add(listen_fd_, G_IO_IN, on_accept_ready, this);
    if (src == 0) {
        err_out = "failed to watch listening socket";
        ::close(listen_fd_);
        listen_fd_ = -1;
        stop();
        return false;
    }
    source_id_ = src;
    return true;
}

void IpcServer::stop() {
    if (source_id_ != 0) {
        g_source_remove(source_id_);
        source_id_ = 0;
    }
    // Close all clients (even mid-reply) or their fds, sources and objects leak.
    while (!clients_.empty()) close_client(clients_.back());
    if (listen_fd_ >= 0) {
        ::close(listen_fd_);
        listen_fd_ = -1;
    }
    // Unlink only a socket we bound; never unlink a live daemon's path.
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
        auto *conn = new IpcClientConn();
        conn->fd = client_fd;
        conn->server = this;
        conn->read_source_id = g_unix_fd_add(client_fd,
                                             static_cast<GIOCondition>(G_IO_IN | G_IO_HUP | G_IO_ERR),
                                             on_client_readable,
                                             conn);
        if (conn->read_source_id == 0) {
            close_client(conn);
            continue;
        }
        clients_.push_back(conn);
    }
}

namespace {

constexpr size_t kMaxStartupLogBytes = size_t{64} * 1024;

// mkstemp() creates the file with 0600 permissions. Prefer XDG_RUNTIME_DIR,
// falling back to /tmp if it is missing or not writable.
int create_startup_log(std::string &path_out) {
    const char *rt = std::getenv("XDG_RUNTIME_DIR");
    const char *dirs[2] = {rt && *rt ? rt : nullptr, "/tmp"};
    for (const char *dir : dirs) {
        if (!dir) continue;
        std::string tmpl = std::string(dir) + "/verso-daemon-XXXXXX";
        std::vector<char> buf(tmpl.begin(), tmpl.end());
        buf.push_back('\0');
        int fd = ::mkstemp(buf.data());
        if (fd >= 0) {
            path_out = buf.data();
            return fd;
        }
    }
    return -1;
}

// Best-effort stderr write: tolerate EINTR and partial writes, never spin.
void write_stderr(const char *data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = ::write(STDERR_FILENO, data + sent, len - sent);
        if (n > 0) {
            sent += static_cast<size_t>(n);
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

// Reads at most the final kMaxStartupLogBytes bytes of the log. O_NONBLOCK and
// the fixed size cap keep this bounded even if the file changes or is not regular.
std::string read_startup_log_tail(const std::string &path) {
    int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return {};
    struct stat st{};
    if (::fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_size <= 0) {
        ::close(fd);
        return {};
    }
    const off_t max_bytes = static_cast<off_t>(kMaxStartupLogBytes);
    off_t skip = st.st_size > max_bytes ? st.st_size - max_bytes : 0;
    if (skip > 0 && ::lseek(fd, skip, SEEK_SET) < 0) {
        ::close(fd);
        return {};
    }
    std::string out;
    char buf[4096];
    while (out.size() < kMaxStartupLogBytes) {
        size_t want = kMaxStartupLogBytes - out.size();
        if (want > sizeof(buf)) want = sizeof(buf);
        ssize_t n = ::read(fd, buf, want);
        if (n > 0) {
            out.append(buf, static_cast<size_t>(n));
        } else if (n == 0) {
            break;
        } else if (errno != EINTR) {
            break;
        }
    }
    ::close(fd);
    return out;
}

// Surfaces whatever the daemon wrote before failing, then cleans up the log.
void report_and_clear_startup_log(const std::string &path) {
    if (path.empty()) return;
    std::string tail = read_startup_log_tail(path);
    if (!tail.empty()) {
        const char header[] = "verso: daemon startup log:\n";
        write_stderr(header, sizeof(header) - 1);
        write_stderr(tail.data(), tail.size());
        if (tail.back() != '\n') write_stderr("\n", 1);
    }
    ::unlink(path.c_str());
}

// Spawn detached daemon, wait for its socket, and reap early exits.
int spawn_and_wait_daemon(const std::filesystem::path &sock_path,
                          const std::filesystem::path &self_exe,
                          const std::vector<std::string> &daemon_args,
                          int max_polls,
                          int poll_ms,
                          int *out_connected_fd = nullptr) {
    std::string log_path;
    int log_fd = create_startup_log(log_path);
    if (log_fd < 0) {
        std::fprintf(stderr, "verso: warning: cannot create daemon startup log: %s\n",
                     std::strerror(errno));
    }

    pid_t pid = ::fork();
    if (pid < 0) {
        std::fprintf(stderr, "verso: fork() failed while starting daemon: %s\n", std::strerror(errno));
        if (log_fd > STDERR_FILENO) ::close(log_fd);
        if (!log_path.empty()) ::unlink(log_path.c_str());
        return 1;
    }
    if (pid == 0) {
        ::setsid();
        // Detach stdio or $(verso -e ...) hangs waiting for inherited pipes.
        // Stderr goes to the log so startup failures are visible to the caller.
        bool log_attached = false;
        if (log_fd >= 0) log_attached = ::dup2(log_fd, STDERR_FILENO) >= 0;
        int devnull = ::open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            ::dup2(devnull, STDIN_FILENO);
            ::dup2(devnull, STDOUT_FILENO);
            if (!log_attached) ::dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) ::close(devnull);
        }
        if (log_fd > STDERR_FILENO) ::close(log_fd);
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
        int exec_errno = errno;
        std::string msg = "verso: failed to exec daemon '" + exe + "': " +
                          std::strerror(exec_errno) + "\n";
        write_stderr(msg.data(), msg.size());
        _exit(127);
    }

    if (log_fd > STDERR_FILENO) ::close(log_fd);

    for (int i = 0; i < max_polls; ++i) {
        int status = 0;
        pid_t w = ::waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            int code = WIFEXITED(status) ? WEXITSTATUS(status) : 1;
            std::fprintf(stderr, "verso: daemon exited prematurely during startup (code %d)\n", code);
            report_and_clear_startup_log(log_path);
            return code != 0 ? code : 1;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(poll_ms));
        int fd = connect_unix(sock_path);
        if (fd >= 0) {
            if (!log_path.empty()) ::unlink(log_path.c_str());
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
        report_and_clear_startup_log(log_path);
        return code != 0 ? code : 1;
    }
    std::fprintf(stderr, "verso: timed out waiting for daemon at %s\n", sock_path.c_str());
    report_and_clear_startup_log(log_path);
    return 1;
}

bool send_quit_and_wait(const std::filesystem::path &sock_path) {
    int fd = connect_unix(sock_path);
    if (fd < 0) return true;
    const std::string quit_payload = "(ipc/daemon/quit)";
    if (!write_all(fd, quit_payload.data(), quit_payload.size())) {
        std::fprintf(stderr, "verso: failed to send quit request to daemon\n");
    }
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
                          bool client_only,
                          const std::string &eval_expr,
                          const std::vector<std::string> &files,
                          const std::vector<std::string> &daemon_args) {
    int fd = connect_unix(sock_path);
    if (fd < 0 && !client_only && (errno == ENOENT || errno == ECONNREFUSED)) {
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
    std::string tok_lit = "\"" + jhelp::escape_janet_string(act_tok) + "\"";

    std::string payload;
    if (!eval_expr.empty()) {
        if (!act_tok.empty()) {
            payload = "(do (ipc/set-activation-token " + tok_lit + ") " + eval_expr + ")";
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
            open_call += "\"" + jhelp::escape_janet_string(p) + "\"";
        }
        open_call += "] " + tok_lit + ")";
        payload = open_call;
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
    constexpr size_t kMaxReplyBytes = size_t{64} * 1024 * 1024;
    char buf[4096];
    while (true) {
        ssize_t n = ::read(fd, buf, sizeof(buf));
        if (n > 0) {
            if (reply.size() + static_cast<size_t>(n) > kMaxReplyBytes) { ::close(fd); return 1; }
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
    int write_errno = ok ? 0 : errno;
    ::shutdown(fd, SHUT_WR);
    char drain[64];
    while (ok && ::read(fd, drain, sizeof(drain)) > 0) {
    }
    ::close(fd);
    if (!ok) {
        std::fprintf(stderr, "verso: failed to write status request to daemon at %s: %s\n",
                     sock_path.c_str(), std::strerror(write_errno ? write_errno : EIO));
        return 1;
    }
    std::printf("verso: daemon running at %s\n", sock_path.c_str());
    return 0;
}

} // namespace lr

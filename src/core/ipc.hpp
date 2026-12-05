#pragma once

#include <glib.h>

#include <filesystem>
#include <string>
#include <vector>

namespace lr {

struct IpcClientConn;

std::filesystem::path default_socket_path();

/// Unix domain socket IPC server running inside the main daemon loop.
class IpcServer {
public:
    IpcServer() = default;
    ~IpcServer();

    IpcServer(const IpcServer &) = delete;
    IpcServer &operator=(const IpcServer &) = delete;

    // Binds socket, unlinking stale ones; fails if a live daemon owns the path.
    bool start(const std::filesystem::path &sock_path, std::string &err_out);
    void stop();

private:
    static gboolean on_accept_ready(gint fd, GIOCondition cond, gpointer user_data);
    static gboolean on_client_readable(gint fd, GIOCondition cond, gpointer user_data);
    static gboolean on_client_writable(gint fd, GIOCondition cond, gpointer user_data);
    void handle_accept();
    void process_request(IpcClientConn *conn);
    void queue_reply(IpcClientConn *conn, std::string reply);
    void close_client(IpcClientConn *conn);

    std::filesystem::path sock_path_;
    int listen_fd_ = -1;
    guint source_id_ = 0;
    bool owns_socket_ = false;
    std::vector<IpcClientConn *> clients_;
};

/// One-shot Unix socket client helpers used by `--eval`, `--restart`, `--stop`, and file-open CLI invocations.
class IpcClient {
public:
    static int run_client(const std::filesystem::path &sock_path,
                          const std::filesystem::path &self_exe,
                          bool client_only,
                          const std::string &eval_expr,
                          const std::vector<std::string> &files,
                          const std::vector<std::string> &daemon_args = {});
    static int restart_daemon(const std::filesystem::path &sock_path,
                              const std::filesystem::path &self_exe,
                              const std::vector<std::string> &daemon_args = {});
    static int start_daemon_bg(const std::filesystem::path &sock_path,
                               const std::filesystem::path &self_exe,
                               const std::vector<std::string> &daemon_args = {});
    static int stop_daemon(const std::filesystem::path &sock_path);
    static int check_status(const std::filesystem::path &sock_path);
};

} // namespace lr

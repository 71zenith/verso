#pragma once

#include <glib.h>

#include <filesystem>
#include <string>
#include <vector>

namespace lr {

std::filesystem::path default_socket_path();
std::string escape_janet_string(const std::string &s);

class IpcServer {
public:
    IpcServer() = default;
    ~IpcServer();

    IpcServer(const IpcServer &) = delete;
    IpcServer &operator=(const IpcServer &) = delete;

    // Binds unix socket (recovering stale socket on ECONNREFUSED).
    // Returns false if another live daemon already owns the socket or bind fails.
    bool start(const std::filesystem::path &sock_path, std::string &err_out);
    void stop();

    const std::filesystem::path &socket_path() const { return sock_path_; }

private:
    static gboolean on_accept_ready(gint fd, GIOCondition cond, gpointer user_data);
    void handle_accept();

    std::filesystem::path sock_path_;
    int listen_fd_ = -1;
    guint source_id_ = 0;
    bool owns_socket_ = false;
};

class IpcClient {
public:
    static int run_client(const std::filesystem::path &sock_path,
                          const std::filesystem::path &self_exe,
                          bool allow_spawn,
                          const std::string &eval_expr,
                          const std::vector<std::string> &files,
                          const std::vector<std::string> &daemon_args = {},
                          const std::vector<std::string> &load_files = {});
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

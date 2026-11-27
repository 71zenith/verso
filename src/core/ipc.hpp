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
};

class IpcClient {
public:
    static int run_client(const std::filesystem::path &sock_path,
                          const std::filesystem::path &self_exe,
                          bool allow_spawn,
                          const std::string &eval_expr,
                          const std::vector<std::string> &files);
};

} // namespace lr

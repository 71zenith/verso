#include "core/ipc.hpp"
#include "ui/app.hpp"

#include <unistd.h>

#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <string>
#include <vector>

namespace {

std::filesystem::path self_executable(const char *argv0) {
    std::error_code ec;
    auto exe = std::filesystem::read_symlink("/proc/self/exe", ec);
    if (!ec && !exe.empty()) return exe;
    return argv0 ? std::filesystem::path(argv0) : std::filesystem::path("verso");
}

std::filesystem::path resolve_runtime_dir(const std::filesystem::path &self_exe) {
    if (const char *env_rt = std::getenv("VERSO_RUNTIME_DIR"); env_rt && *env_rt) {
        std::filesystem::path p(env_rt);
        if (std::filesystem::exists(p / "init.janet")) return p;
    }
    if (!self_exe.empty()) {
        auto exe_dir = self_exe.parent_path();
        if (std::filesystem::exists(exe_dir / "runtime" / "init.janet")) {
            return exe_dir / "runtime";
        }
        if (std::filesystem::exists(exe_dir / ".." / "runtime" / "init.janet")) {
            return std::filesystem::weakly_canonical(exe_dir / ".." / "runtime");
        }
        if (std::filesystem::exists(exe_dir / ".." / "share" / "verso" / "runtime" / "init.janet")) {
            return std::filesystem::weakly_canonical(exe_dir / ".." / "share" / "verso" / "runtime");
        }
    }
#ifdef VERSO_SOURCE_RUNTIME_DIR
    if (std::filesystem::exists(std::filesystem::path(VERSO_SOURCE_RUNTIME_DIR) / "init.janet")) {
        return std::filesystem::path(VERSO_SOURCE_RUNTIME_DIR);
    }
#endif
#ifdef VERSO_INSTALL_RUNTIME_DIR
    if (std::filesystem::exists(std::filesystem::path(VERSO_INSTALL_RUNTIME_DIR) / "init.janet")) {
        return std::filesystem::path(VERSO_INSTALL_RUNTIME_DIR);
    }
#endif
    return {};
}

void print_usage() {
    std::printf(
        "Usage: verso [OPTIONS] [FILES...]\n"
        "  --daemon            Run background GTK 4 + Janet daemon\n"
        "  --socket <path>     Unix domain socket path\n"
        "  -e <expr>           Evaluate S-expression in running daemon\n"
        "  --no-spawn          Fail instead of spawning daemon when unreachable\n"
        "  --version           Print version and exit\n"
        "  -h, --help          Show this help\n");
}

} // namespace

int main(int argc, char **argv) {
    bool daemon_mode = false;
    bool allow_spawn = true;
    std::filesystem::path sock_path = lr::default_socket_path();
    std::string eval_expr;
    std::vector<std::string> files;

    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--daemon") {
            daemon_mode = true;
        } else if (arg == "--no-spawn") {
            allow_spawn = false;
        } else if (arg == "--socket" && i + 1 < argc) {
            sock_path = argv[++i];
        } else if (arg == "-e" && i + 1 < argc) {
            eval_expr = argv[++i];
        } else if (arg == "--version") {
            std::printf("verso %s\n", VERSO_VERSION);
            return 0;
        } else if (arg == "-h" || arg == "--help") {
            print_usage();
            return 0;
        } else {
            files.push_back(arg);
        }
    }

    auto self_exe = self_executable(argc > 0 ? argv[0] : nullptr);
    if (daemon_mode) {
        auto rt_dir = resolve_runtime_dir(self_exe);
        return lr::App::instance().run_daemon(sock_path, rt_dir);
    }

    return lr::IpcClient::run_client(sock_path, self_exe, allow_spawn, eval_expr, files);
}

#include "core/ipc.hpp"
#include "ui/app.hpp"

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
        "  --daemon                Start the IPC server in the background\n"
        "  --restart               Stop running daemon (if any) and start a fresh one\n"
        "  --stop                  Stop the running daemon gracefully\n"
        "  --status                Check whether daemon is running on --socket\n"
        "  --init-file <path>      Load alternate init.janet config file\n"
        "  -q, --no-init           Start without creating or loading user init.janet\n"
        "  --debug-init            Print Janet stack trace if init.janet fails\n"
        "  --check-config          Validate config policy, print report, and exit\n"
        "  --dump-api [section]    Dump live API/schema (commands, options, hooks, modes, components, vars, functions, keymaps)\n"
        "  --json                  Emit JSON report with --check-config or --dump-api\n"
        "  -e, --eval <expr>       Evaluate Janet S-expression\n"
        "  --socket <path>         Unix domain socket path\n"
        "  --client                Fail instead of spawning daemon when unreachable\n"
        "  --version               Print version and exit\n"
        "  -h, --help              Show this help\n");
}

} // namespace

int main(int argc, char **argv) {
    bool daemon_mode = false;
    bool daemon_start = false;
    bool restart_mode = false;
    bool stop_mode = false;
    bool status_mode = false;
    bool dump_api_mode = false;
    std::string dump_api_section = "all";
    bool client_only = false;
    std::filesystem::path sock_path = lr::default_socket_path();
    lr::AppLaunchOpts opts;
    // -e and positional files are client-side only: they go out in the IPC payload.
    std::string eval_expr;
    std::vector<std::string> files;

    auto is_dump_section = [](const std::string &s) {
        return s == "all" || s == "commands" || s == "options" || s == "hooks" ||
               s == "modes" || s == "components" || s == "vars" ||
               s == "functions" || s == "keymaps";
    };

    for (int i = 1; i < argc; ++i) {
        std::string arg = argv[i];
        if (arg == "--daemon") {
            daemon_start = true;
        } else if (arg == "--daemon-child") {
            daemon_mode = true;
        } else if (arg == "--restart") {
            restart_mode = true;
        } else if (i == 1 && arg == "restart" && !std::filesystem::exists(arg)) {
            restart_mode = true;
        } else if (arg == "--stop") {
            stop_mode = true;
        } else if (i == 1 && arg == "stop" && !std::filesystem::exists(arg)) {
            stop_mode = true;
        } else if (arg == "--status") {
            status_mode = true;
        } else if (i == 1 && arg == "status" && !std::filesystem::exists(arg)) {
            status_mode = true;
        } else if (arg == "--dump-api") {
            dump_api_mode = true;
            if (i + 1 < argc && is_dump_section(argv[i + 1])) {
                dump_api_section = argv[++i];
            }
        } else if ((arg == "--init-file" || arg == "--config") && i + 1 < argc) {
            opts.init_file = argv[++i];
        } else if (arg == "-q" || arg == "--no-init") {
            opts.no_init = true;
        } else if (arg == "--debug-init") {
            opts.debug_init = true;
        } else if (arg == "--check-config") {
            opts.check_config = true;
        } else if (arg == "--json") {
            opts.check_json = true;
        } else if (arg == "--client") {
            client_only = true;
        } else if (arg == "--socket" && i + 1 < argc) {
            sock_path = argv[++i];
        } else if ((arg == "-e" || arg == "--eval") && i + 1 < argc) {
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
    auto rt_dir = resolve_runtime_dir(self_exe);

    std::vector<std::string> daemon_args;
    if (!opts.init_file.empty()) {
        daemon_args.push_back("--init-file");
        daemon_args.push_back(opts.init_file.string());
    }
    if (opts.no_init) daemon_args.push_back("--no-init");
    if (opts.debug_init) daemon_args.push_back("--debug-init");
    if (opts.check_config) daemon_args.push_back("--check-config");
    if (opts.check_json) daemon_args.push_back("--json");

    // Control-only flags are handled before the daemon launch decision.
    if (dump_api_mode) {
        return lr::App::instance().run_dump_api(rt_dir, dump_api_section, opts.check_json, opts);
    }
    if (status_mode) {
        return lr::IpcClient::check_status(sock_path);
    }
    if (stop_mode) {
        return lr::IpcClient::stop_daemon(sock_path);
    }
    if (opts.check_config) {
        return lr::App::instance().run_daemon(sock_path, rt_dir, opts);
    }
    if (daemon_start || restart_mode) {
        if (client_only) {
            std::fprintf(stderr, "verso: --client cannot be combined with --daemon/--restart\n");
            return 2;
        }
        int rc = daemon_start ? lr::IpcClient::start_daemon_bg(sock_path, self_exe, daemon_args)
                              : lr::IpcClient::restart_daemon(sock_path, self_exe, daemon_args);
        if (rc != 0) return rc;
        if (daemon_start || (eval_expr.empty() && files.empty())) {
            if (restart_mode) std::printf("verso: server restarted\n");
            return 0;
        }
    }
    if (daemon_mode) {
        return lr::App::instance().run_daemon(sock_path, rt_dir, opts);
    }

    return lr::IpcClient::run_client(sock_path, self_exe, client_only, eval_expr, files,
                                     daemon_args);
}

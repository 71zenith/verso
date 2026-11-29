#include "ext/extensions.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <yyjson.h>

#include <errno.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/un.h>
#include <unistd.h>

#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

namespace lr {

namespace {

constexpr uint32_t kRpcOpHandshake = 0;
constexpr uint32_t kRpcOpFrame = 1;
constexpr uint32_t kRpcOpClose = 2;

class DiscordIpcClient {
public:
    static DiscordIpcClient &instance() {
        static DiscordIpcClient inst;
        return inst;
    }

    ~DiscordIpcClient() { disconnect(); }

    bool connect_sync(const std::string &client_id, const std::string &explicit_sock, std::string &err_out) {
        std::lock_guard<std::mutex> lk(mu_);
        close_fd_locked(false);

        client_id_ = client_id;
        last_error_.clear();

        std::vector<std::string> candidates = discover_sockets(explicit_sock);
        if (candidates.empty()) {
            err_out = "No Discord IPC socket found";
            last_error_ = err_out;
            return false;
        }

        int new_fd = -1;
        std::string chosen;
        for (const auto &path : candidates) {
            int fd = try_connect_unix(path, err_out);
            if (fd >= 0) {
                new_fd = fd;
                chosen = path;
                break;
            }
        }
        if (new_fd < 0) {
            if (err_out.empty()) err_out = "Failed to connect to Discord IPC socket";
            last_error_ = err_out;
            return false;
        }

        yyjson_mut_doc *doc = yyjson_mut_doc_new(nullptr);
        yyjson_mut_val *root = yyjson_mut_obj(doc);
        yyjson_mut_doc_set_root(doc, root);
        yyjson_mut_obj_add_int(doc, root, "v", 1);
        yyjson_mut_obj_add_str(doc, root, "client_id", client_id.c_str());

        size_t jlen = 0;
        char *jstr = yyjson_mut_write(doc, 0, &jlen);
        yyjson_mut_doc_free(doc);
        if (!jstr) {
            ::close(new_fd);
            err_out = "Failed to encode Discord RPC handshake";
            last_error_ = err_out;
            return false;
        }

        bool wrote = write_packet_fd(new_fd, kRpcOpHandshake, jstr, jlen, err_out);
        std::free(jstr);
        if (!wrote) {
            ::close(new_fd);
            last_error_ = err_out;
            return false;
        }

        uint32_t resp_op = 0;
        std::string resp_body;
        if (!read_packet_fd(new_fd, resp_op, resp_body, err_out)) {
            ::close(new_fd);
            last_error_ = err_out;
            return false;
        }
        if (resp_op == kRpcOpClose) {
            ::close(new_fd);
            err_out = resp_body.empty() ? "Discord rejected handshake" : resp_body;
            last_error_ = err_out;
            return false;
        }

        fd_ = new_fd;
        connected_ = true;
        sock_path_ = chosen;
        last_error_.clear();
        return true;
    }

    bool send_set_activity_sync(bool clear,
                                const std::string &details,
                                const std::string &state,
                                int64_t start_ts,
                                const std::string &large_img,
                                const std::string &large_text,
                                const std::string &small_img,
                                const std::string &small_text,
                                std::string &err_out) {
        std::lock_guard<std::mutex> lk(mu_);
        if (!connected_ || fd_ < 0) {
            err_out = "Discord IPC is not connected";
            last_error_ = err_out;
            return false;
        }

        drain_incoming_locked();
        if (!connected_ || fd_ < 0) {
            err_out = last_error_.empty() ? "Discord IPC closed connection" : last_error_;
            return false;
        }

        uint64_t n = ++nonce_;
        std::string nonce_str = "verso-" + std::to_string(n);

        yyjson_mut_doc *doc = yyjson_mut_doc_new(nullptr);
        yyjson_mut_val *root = yyjson_mut_obj(doc);
        yyjson_mut_doc_set_root(doc, root);
        yyjson_mut_obj_add_str(doc, root, "cmd", "SET_ACTIVITY");
        yyjson_mut_obj_add_strcpy(doc, root, "nonce", nonce_str.c_str());

        yyjson_mut_val *args = yyjson_mut_obj(doc);
        yyjson_mut_obj_add_int(doc, args, "pid", static_cast<int64_t>(::getpid()));

        if (!clear) {
            yyjson_mut_val *act = yyjson_mut_obj(doc);
            if (!details.empty()) yyjson_mut_obj_add_strcpy(doc, act, "details", details.c_str());
            if (!state.empty()) yyjson_mut_obj_add_strcpy(doc, act, "state", state.c_str());
            if (start_ts > 0) {
                yyjson_mut_val *ts = yyjson_mut_obj(doc);
                yyjson_mut_obj_add_int(doc, ts, "start", start_ts);
                yyjson_mut_obj_add_val(doc, act, "timestamps", ts);
            }
            if (!large_img.empty() || !large_text.empty() || !small_img.empty() || !small_text.empty()) {
                yyjson_mut_val *assets = yyjson_mut_obj(doc);
                if (!large_img.empty()) yyjson_mut_obj_add_strcpy(doc, assets, "large_image", large_img.c_str());
                if (!large_text.empty()) yyjson_mut_obj_add_strcpy(doc, assets, "large_text", large_text.c_str());
                if (!small_img.empty()) yyjson_mut_obj_add_strcpy(doc, assets, "small_image", small_img.c_str());
                if (!small_text.empty()) yyjson_mut_obj_add_strcpy(doc, assets, "small_text", small_text.c_str());
                yyjson_mut_obj_add_val(doc, act, "assets", assets);
            }
            yyjson_mut_obj_add_val(doc, args, "activity", act);
        }
        yyjson_mut_obj_add_val(doc, root, "args", args);

        size_t jlen = 0;
        char *jstr = yyjson_mut_write(doc, 0, &jlen);
        yyjson_mut_doc_free(doc);
        if (!jstr) {
            err_out = "Failed to encode Discord SET_ACTIVITY payload";
            last_error_ = err_out;
            return false;
        }

        bool ok = write_packet_fd(fd_, kRpcOpFrame, jstr, jlen, err_out);
        std::free(jstr);
        if (!ok) {
            close_fd_locked(false);
            last_error_ = err_out;
            return false;
        }

        // Read immediate reply if available within brief poll window without blocking UI.
        pollfd pfd{fd_, POLLIN, 0};
        if (::poll(&pfd, 1, 50) > 0 && (pfd.revents & POLLIN)) {
            uint32_t op = 0;
            std::string body;
            if (!read_packet_fd(fd_, op, body, err_out)) {
                close_fd_locked(false);
                last_error_ = err_out;
                return false;
            }
            if (op == kRpcOpClose) {
                close_fd_locked(false);
                err_out = body.empty() ? "Discord closed RPC channel" : body;
                last_error_ = err_out;
                return false;
            }
        }

        last_error_.clear();
        return true;
    }

    void disconnect() {
        std::lock_guard<std::mutex> lk(mu_);
        close_fd_locked(true);
    }

    struct Status {
        bool connected = false;
        std::string client_id;
        std::string sock_path;
        std::string last_error;
    };

    Status status() const {
        std::lock_guard<std::mutex> lk(mu_);
        return Status{connected_, client_id_, sock_path_, last_error_};
    }

private:
    DiscordIpcClient() = default;

    static std::vector<std::string> discover_sockets(const std::string &explicit_sock) {
        std::vector<std::string> out;
        auto push_if_sock = [&](const std::string &p) {
            struct stat st{};
            if (::stat(p.c_str(), &st) == 0 && S_ISSOCK(st.st_mode)) {
                out.push_back(p);
            }
        };
        if (!explicit_sock.empty()) {
            push_if_sock(explicit_sock);
            return out;
        }
        std::vector<std::string> prefixes;
        if (const char *rt = std::getenv("XDG_RUNTIME_DIR"); rt && *rt) {
            std::string base = rt;
            prefixes.push_back(base + "/");
            prefixes.push_back(base + "/app/com.discordapp.Discord/");
            prefixes.push_back(base + "/snap.discord/");
        }
        prefixes.emplace_back("/tmp/");
        for (const auto &pfx : prefixes) {
            for (int i = 0; i < 10; ++i) {
                push_if_sock(pfx + "discord-ipc-" + std::to_string(i));
            }
        }
        return out;
    }

    static int try_connect_unix(const std::string &path, std::string &err_out) {
        if (path.size() >= sizeof(sockaddr_un::sun_path)) {
            err_out = "Socket path too long: " + path;
            return -1;
        }
        int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (fd < 0) {
            err_out = std::strerror(errno);
            return -1;
        }
        timeval tv{0, 500000};
        ::setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        ::setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

        sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);
        if (::connect(fd, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0) {
            err_out = std::strerror(errno);
            ::close(fd);
            return -1;
        }
        return fd;
    }

    static bool write_all_fd(int fd, const void *data, size_t len, std::string &err_out) {
        const auto *p = static_cast<const uint8_t *>(data);
        size_t off = 0;
        while (off < len) {
            ssize_t n = ::send(fd, p + off, len - off, MSG_NOSIGNAL);
            if (n < 0) {
                if (errno == EINTR) continue;
                err_out = std::strerror(errno);
                return false;
            }
            off += static_cast<size_t>(n);
        }
        return true;
    }

    static bool read_all_fd(int fd, void *data, size_t len, std::string &err_out) {
        auto *p = static_cast<uint8_t *>(data);
        size_t off = 0;
        while (off < len) {
            ssize_t n = ::recv(fd, p + off, len - off, 0);
            if (n < 0) {
                if (errno == EINTR) continue;
                err_out = std::strerror(errno);
                return false;
            }
            if (n == 0) {
                err_out = "Discord IPC EOF";
                return false;
            }
            off += static_cast<size_t>(n);
        }
        return true;
    }

    static bool write_packet_fd(int fd, uint32_t opcode, const char *payload, size_t len, std::string &err_out) {
        uint8_t hdr[8];
        hdr[0] = static_cast<uint8_t>(opcode & 0xFF);
        hdr[1] = static_cast<uint8_t>((opcode >> 8) & 0xFF);
        hdr[2] = static_cast<uint8_t>((opcode >> 16) & 0xFF);
        hdr[3] = static_cast<uint8_t>((opcode >> 24) & 0xFF);
        uint32_t l32 = static_cast<uint32_t>(len);
        hdr[4] = static_cast<uint8_t>(l32 & 0xFF);
        hdr[5] = static_cast<uint8_t>((l32 >> 8) & 0xFF);
        hdr[6] = static_cast<uint8_t>((l32 >> 16) & 0xFF);
        hdr[7] = static_cast<uint8_t>((l32 >> 24) & 0xFF);
        if (!write_all_fd(fd, hdr, sizeof(hdr), err_out)) return false;
        if (len > 0 && !write_all_fd(fd, payload, len, err_out)) return false;
        return true;
    }

    static bool read_packet_fd(int fd, uint32_t &out_op, std::string &out_body, std::string &err_out) {
        uint8_t hdr[8]{};
        if (!read_all_fd(fd, hdr, sizeof(hdr), err_out)) return false;
        out_op = static_cast<uint32_t>(hdr[0]) |
                 (static_cast<uint32_t>(hdr[1]) << 8) |
                 (static_cast<uint32_t>(hdr[2]) << 16) |
                 (static_cast<uint32_t>(hdr[3]) << 24);
        uint32_t len = static_cast<uint32_t>(hdr[4]) |
                       (static_cast<uint32_t>(hdr[5]) << 8) |
                       (static_cast<uint32_t>(hdr[6]) << 16) |
                       (static_cast<uint32_t>(hdr[7]) << 24);
        if (len > 1024 * 1024) {
            err_out = "Discord IPC frame too large";
            return false;
        }
        out_body.resize(len);
        if (len > 0 && !read_all_fd(fd, out_body.data(), len, err_out)) return false;
        return true;
    }

    void drain_incoming_locked() {
        while (fd_ >= 0) {
            pollfd pfd{fd_, POLLIN, 0};
            int pr = ::poll(&pfd, 1, 0);
            if (pr <= 0) break;
            if (pfd.revents & (POLLERR | POLLHUP)) {
                last_error_ = "Discord IPC disconnected";
                close_fd_locked(false);
                break;
            }
            if (pfd.revents & POLLIN) {
                uint32_t op = 0;
                std::string body, err;
                if (!read_packet_fd(fd_, op, body, err)) {
                    last_error_ = err;
                    close_fd_locked(false);
                    break;
                }
                if (op == kRpcOpClose) {
                    last_error_ = body.empty() ? "Discord closed RPC channel" : body;
                    close_fd_locked(false);
                    break;
                }
            } else {
                break;
            }
        }
    }

    void close_fd_locked(bool send_close_frame) {
        if (fd_ >= 0) {
            if (send_close_frame) {
                std::string ignored;
                static constexpr const char kEmptyJson[] = "{}";
                write_packet_fd(fd_, kRpcOpClose, kEmptyJson, sizeof(kEmptyJson) - 1, ignored);
            }
            ::close(fd_);
            fd_ = -1;
        }
        connected_ = false;
        sock_path_.clear();
    }

    mutable std::mutex mu_;
    int fd_ = -1;
    bool connected_ = false;
    std::string client_id_;
    std::string sock_path_;
    std::string last_error_;
    uint64_t nonce_ = 0; // only touched under mu_
};

void post_bool_cb(uint64_t cb_id, bool ok, const std::string &err) {
    if (cb_id == 0) return;
    WorkerPool::post_main([cb_id, ok, err]() {
        JanetRoot cb = MainCallbackStore::instance().take(cb_id);
        if (JanetFunction *fn = cb.as_function()) {
            Janet args[2] = {
                janet_wrap_boolean(ok ? 1 : 0),
                err.empty() ? janet_wrap_nil() : jhelp::make_str(err),
            };
            JanetVm::instance().pcall(fn, 2, args);
        }
    });
}

extern "C" Janet cfun_discord_connect(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 3);
    const char *cid_c = janet_getcstring(argv, 0);
    std::string explicit_sock;
    Janet cb_val = janet_wrap_nil();
    if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
        if (janet_checktype(argv[1], JANET_FUNCTION)) {
            cb_val = argv[1];
        } else {
            explicit_sock = jhelp::to_std_string(argv[1]);
        }
    }
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        cb_val = janet_wrap_function(janet_getfunction(argv, 2));
    }

    return jhelp::safe_cfun([&]() -> Janet {
        std::string client_id = cid_c ? cid_c : "";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        App::instance().worker_pool().post_background([client_id, explicit_sock, cb_id]() {
            std::string err;
            bool ok = DiscordIpcClient::instance().connect_sync(client_id, explicit_sock, err);
            post_bool_cb(cb_id, ok, err);
        });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_discord_set_activity(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    Janet opts = argv[0];
    Janet cb_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 1))
                       : janet_wrap_nil();
    if (!janet_checktype(opts, JANET_TABLE) && !janet_checktype(opts, JANET_STRUCT)) {
        janet_panic("discord/activity/set expects an options table or struct");
    }

    return jhelp::safe_cfun([&]() -> Janet {
        std::string details = jhelp::opt_string_field(opts, "details").value_or("");
        std::string state = jhelp::opt_string_field(opts, "state").value_or("");
        int64_t start_ts = static_cast<int64_t>(jhelp::bounded_number(
            jhelp::opt_number_field(opts, "start-ts").value_or(0.0),
            0.0, 4.0e18, 0.0));
        std::string large_img = jhelp::opt_string_field(opts, "large-image").value_or("");
        std::string large_text = jhelp::opt_string_field(opts, "large-text").value_or("");
        std::string small_img = jhelp::opt_string_field(opts, "small-image").value_or("");
        std::string small_text = jhelp::opt_string_field(opts, "small-text").value_or("");

        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        App::instance().worker_pool().post_background([details, state, start_ts, large_img, large_text, small_img, small_text, cb_id]() {
            std::string err;
            bool ok = DiscordIpcClient::instance().send_set_activity_sync(
                false, details, state, start_ts, large_img, large_text, small_img, small_text, err);
            post_bool_cb(cb_id, ok, err);
        });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_discord_clear_activity(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    Janet cb_val = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 0))
                       : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        App::instance().worker_pool().post_background([cb_id]() {
            std::string err;
            bool ok = DiscordIpcClient::instance().send_set_activity_sync(
                true, "", "", 0, "", "", "", "", err);
            post_bool_cb(cb_id, ok, err);
        });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_discord_disconnect(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        DiscordIpcClient::instance().disconnect();
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_discord_status(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto st = DiscordIpcClient::instance().status();
        JanetTable *t = janet_table(4);
        janet_table_put(t, janet_ckeywordv("connected"), janet_wrap_boolean(st.connected ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("client-id"), jhelp::make_str(st.client_id));
        janet_table_put(t, janet_ckeywordv("socket"), jhelp::make_str(st.sock_path));
        janet_table_put(t, janet_ckeywordv("last-error"), jhelp::make_str(st.last_error));
        return janet_wrap_table(t);
    });
}

const JanetReg discord_cfuns[] = {
    {"session/connect", cfun_discord_connect, "(discord/session/connect client-id &opt sock-path callback)\nConnect asynchronously to local Discord RPC Unix socket."},
    {"activity/set", cfun_discord_set_activity, "(discord/activity/set opts &opt callback)\nSend SET_ACTIVITY Rich Presence update asynchronously."},
    {"activity/clear", cfun_discord_clear_activity, "(discord/activity/clear &opt callback)\nClear current Discord Rich Presence activity."},
    {"session/disconnect", cfun_discord_disconnect, "(discord/session/disconnect)\nClose the Discord RPC IPC socket."},
    {"session/status", cfun_discord_status, "(discord/session/status)\nReturn {:connected :client-id :socket :last-error}."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_discord_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "discord", discord_cfuns);
}

} // namespace lr

// HTTP via curl-impersonate: fingerprint-only by default; link as a shared lib so its BoringSSL coexists with system OpenSSL.

#include "ext/extensions.hpp"
#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <curl/curl.h>

#include <fcntl.h>
#include <unistd.h>

#include <algorithm>
#include <cctype>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <random>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

namespace lr {
namespace {

// Profiles map to the linked curl-impersonate targets; extend here, not in Janet.
struct Profile {
    const char *name;
    const char *curl_impersonate_target;
};

static const Profile kProfiles[] = {
    {"chrome", "chrome124"},   // default: a recent Chrome target present in all builds
    {"chrome124", "chrome124"},
    {"chrome120", "chrome120"},
    {"firefox", "firefox"},
    {"firefox133", "firefox133"},
    {"safari", "safari17_0"},
};

static const char *resolve_profile(const std::string &name) {
    for (const auto &p : kProfiles) {
        if (name == p.name) return p.curl_impersonate_target;
    }
    return nullptr;
}

// Mix entropy into .part paths: job ids alone are predictable.
static std::string random_hex() {
    std::random_device rd;
    unsigned long long bits = (static_cast<unsigned long long>(rd()) << 32) |
                              static_cast<unsigned long long>(rd());
    char buf[17];
    std::snprintf(buf, sizeof(buf), "%016llx", bits);
    return buf;
}

// Store callback ids for async completion; main-thread-only Janet state.
struct AsyncCtx {
    uint64_t on_done_id = 0;
    uint64_t on_error_id = 0;
    uint64_t on_chunk_id = 0;
    uint64_t job_id = 0;
    std::string url;
    std::string method = "GET";
    std::vector<std::string> headers;
    std::string body;
    std::string output_path;
    long timeout_ms = 30000;
    bool default_headers = false;
};

static size_t header_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    auto *headers = static_cast<std::unordered_map<std::string, std::string> *>(userdata);
    size_t n = size * nmemb;
    std::string line(ptr, n);
    auto colon = line.find(':');
    if (colon != std::string::npos) {
        std::string name = line.substr(0, colon);
        std::string value = line.substr(colon + 1);
        while (!value.empty() && (value.front() == ' ' || value.front() == '\t')) value.erase(value.begin());
        while (!value.empty() && (value.back() == '\r' || value.back() == '\n')) value.pop_back();
        std::transform(name.begin(), name.end(), name.begin(),
                       [](unsigned char c) { return static_cast<char>(std::tolower(c)); });
        (*headers)[name] = value;
    }
    return n;
}

// Report even early failures on the main loop; Janet + JobRegistry are main-thread-only.
static void fail_on_main(uint64_t job_id, uint64_t done_cb_id, uint64_t err_cb_id,
                         uint64_t chunk_cb_id, std::string err) {
    WorkerPool::post_main([job_id, done_cb_id, err_cb_id, chunk_cb_id, err = std::move(err)]() {
        auto &store = MainCallbackStore::instance();
        store.erase(chunk_cb_id);
        store.take(done_cb_id);
        JobRegistry::instance().fail(job_id, err);
        JanetRoot cb = store.take(err_cb_id);
        if (JanetFunction *fn = cb.as_function()) {
            Janet arg = jhelp::make_str(err);
            JanetVm::instance().pcall(fn, 1, &arg);
        }
    });
}

struct WriteCtx {
    CURL *curl = nullptr;          // used to query the current response code
    std::string *body = nullptr;   // non-null for in-memory responses
    FILE *file = nullptr;          // non-null for :output-path downloads
    int64_t bytes_written = 0;
    bool write_failed = false;
    uint64_t on_chunk_id = 0;
};

static size_t write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    auto *wc = static_cast<WriteCtx *>(userdata);
    size_t n = size * nmemb;
    long resp_code = 0;
    if (wc->curl) curl_easy_getinfo(wc->curl, CURLINFO_RESPONSE_CODE, &resp_code);
    const bool redirect = resp_code >= 300 && resp_code < 400;

    if (wc->file) {
        // Never write redirect bodies into the download file.
        if (redirect) return n;
        if (std::fwrite(ptr, 1, n, wc->file) != n) {
            wc->write_failed = true;
            return 0;
        }
        wc->bytes_written += static_cast<int64_t>(n);
    } else if (wc->body) {
        // Bound in-memory responses; downloads go straight to a file instead.
        constexpr size_t kMaxBodyBytes = 64u * 1024u * 1024u;
        if (wc->body->size() + n > kMaxBodyBytes) return 0;
        wc->body->append(ptr, n);
        wc->bytes_written += static_cast<int64_t>(n);
    }

    // on-chunk fires per chunk for both modes, but never during a 3xx redirect.
    if (wc->on_chunk_id && n > 0 && !redirect) {
        uint64_t cid = wc->on_chunk_id;
        std::string chunk(ptr, n);
        WorkerPool::post_main([cid, chunk = std::move(chunk)]() {
            JanetRoot cb = MainCallbackStore::instance().get(cid);
            if (JanetFunction *fn = cb.as_function()) {
                Janet arg = jhelp::make_str(chunk);
                JanetVm::instance().pcall(fn, 1, &arg);
            }
        });
    }
    return n;
}

extern "C" Janet cfun_http_impersonate_request(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Janet opts = argv[0];
    if (!janet_checktype(opts, JANET_TABLE) && !janet_checktype(opts, JANET_STRUCT)) {
        janet_panic("http/request/send: expected an options table or struct");
    }
    return jhelp::safe_cfun([&]() -> Janet {
        auto url_opt = jhelp::opt_string_field(opts, "url");
        if (!url_opt || url_opt->empty()) throw std::runtime_error("http/request/send: :url required");

        auto profile_opt = jhelp::opt_string_field(opts, "profile");
        std::string profile_name = profile_opt ? *profile_opt : "chrome";
        const char *target = resolve_profile(profile_name);
        if (!target) throw std::runtime_error("http/request/send: unknown profile " + profile_name);

        AsyncCtx ctx;
        ctx.url = *url_opt;
        if (auto dh = jhelp::opt_bool_field(opts, "default-headers")) ctx.default_headers = *dh;
        if (auto m = jhelp::opt_string_field(opts, "method")) {
            ctx.method = *m;
            std::transform(ctx.method.begin(), ctx.method.end(), ctx.method.begin(),
                           [](unsigned char c) { return static_cast<char>(std::toupper(c)); });
        }
        if (auto b = jhelp::opt_string_field(opts, "body")) ctx.body = *b;
        if (auto op = jhelp::opt_string_field(opts, "output-path")) ctx.output_path = *op;
        if (auto tm = jhelp::opt_number_field(opts, "timeout-ms")) {
            if (!std::isfinite(*tm)) {
                throw std::runtime_error("http/request/send: :timeout-ms must be finite");
            }
            // Clamp before double->long: overflow could yield a negative timeout (= no timeout) and hang.
            constexpr double kMinTimeoutMs = 100.0;
            constexpr double kMaxTimeoutMs = 7.0 * 24 * 60 * 60 * 1000; // one week
            double ms = std::clamp(*tm, kMinTimeoutMs, kMaxTimeoutMs);
            ctx.timeout_ms = static_cast<long>(ms);
        } else if (!ctx.output_path.empty()) {
            ctx.timeout_ms = 300000;
        }

        Janet hv = jhelp::opt_field(opts, "headers");
        if (janet_checktype(hv, JANET_TABLE) || janet_checktype(hv, JANET_STRUCT)) {
            const JanetKV *kvs = nullptr;
            int32_t cap = 0, len = 0;
            janet_dictionary_view(hv, &kvs, &len, &cap);
            for (int32_t i = 0; i < cap; ++i) {
                if (janet_checktype(kvs[i].key, JANET_NIL)) continue;
                std::string k = jhelp::to_std_string(kvs[i].key);
                std::string v = jhelp::to_std_string(kvs[i].value);
                if (!k.empty()) ctx.headers.push_back(k + ": " + v);
            }
        }

        auto &store = MainCallbackStore::instance();
        ctx.on_done_id = store.store(jhelp::opt_field(opts, "on-done"));
        ctx.on_error_id = store.store(jhelp::opt_field(opts, "on-error"));
        ctx.on_chunk_id = store.store(jhelp::opt_field(opts, "on-chunk"));
        ctx.job_id = JobRegistry::instance().create_job("http: " + ctx.url);

        App::instance().worker_pool().post_background([ctx = std::move(ctx), target]() mutable {
            CURL *curl = curl_easy_init();
            if (!curl) {
                fail_on_main(ctx.job_id, ctx.on_done_id, ctx.on_error_id, ctx.on_chunk_id,
                             "curl_easy_init failed");
                return;
            }

            // Fingerprint-only by default; :default-headers opts into browser headers.
            CURLcode rc = curl_easy_impersonate(curl, target, ctx.default_headers ? 1 : 0);
            if (rc != CURLE_OK) {
                std::string err = std::string("impersonation setup failed: ") + curl_easy_strerror(rc);
                curl_easy_cleanup(curl);
                fail_on_main(ctx.job_id, ctx.on_done_id, ctx.on_error_id, ctx.on_chunk_id, err);
                return;
            }

            // CURLOPT_ACCEPT_ENCODING="" enables transparent decoding so handlers never see raw gzip/br/zstd.
            curl_easy_setopt(curl, CURLOPT_ACCEPT_ENCODING, "");
            curl_easy_setopt(curl, CURLOPT_URL, ctx.url.c_str());
            curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 1L);
            // Never let a script or a redirect reach file://, ftp://, etc.
            curl_easy_setopt(curl, CURLOPT_PROTOCOLS_STR, "http,https");
            curl_easy_setopt(curl, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
            curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, ctx.timeout_ms);
            curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);

            struct curl_slist *headers = nullptr;
            for (const auto &h : ctx.headers) headers = curl_slist_append(headers, h.c_str());
            if (headers) curl_easy_setopt(curl, CURLOPT_HTTPHEADER, headers);

            WriteCtx write_ctx;
            write_ctx.curl = curl;
            write_ctx.on_chunk_id = ctx.on_chunk_id;
            std::string body;
            std::unordered_map<std::string, std::string> resp_headers;
            curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, header_cb);
            curl_easy_setopt(curl, CURLOPT_HEADERDATA, &resp_headers);
            curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, write_cb);
            curl_easy_setopt(curl, CURLOPT_WRITEDATA, &write_ctx);

            FILE *out_file = nullptr;
            std::string part_path;
            if (!ctx.output_path.empty()) {
                std::error_code ec;
                auto parent = std::filesystem::path(ctx.output_path).parent_path();
                if (!parent.empty()) std::filesystem::create_directories(parent, ec);
                // Unique O_EXCL|O_NOFOLLOW temp file: job ids are predictable and fopen follows symlinks.
                part_path = ctx.output_path + ".part." + std::to_string(ctx.job_id) + "." + random_hex();
                int fd = ::open(part_path.c_str(),
                                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
                if (fd < 0) {
                    if (headers) curl_slist_free_all(headers);
                    curl_easy_cleanup(curl);
                    fail_on_main(ctx.job_id, ctx.on_done_id, ctx.on_error_id, ctx.on_chunk_id,
                                 "cannot open " + part_path);
                    return;
                }
                out_file = ::fdopen(fd, "wb");
                if (!out_file) {
                    ::close(fd);
                    std::filesystem::remove(part_path, ec);
                    if (headers) curl_slist_free_all(headers);
                    curl_easy_cleanup(curl);
                    fail_on_main(ctx.job_id, ctx.on_done_id, ctx.on_error_id, ctx.on_chunk_id,
                                 "cannot open " + part_path);
                    return;
                }
                write_ctx.file = out_file;
            } else {
                write_ctx.body = &body;
            }

            if (ctx.method != "GET" && ctx.method != "HEAD") {
                if (ctx.method == "POST") {
                    curl_easy_setopt(curl, CURLOPT_POST, 1L);
                } else {
                    curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, ctx.method.c_str());
                }
                if (!ctx.body.empty()) {
                    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, ctx.body.c_str());
                    curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE_LARGE,
                                     static_cast<curl_off_t>(ctx.body.size()));
                }
            }

            rc = curl_easy_perform(curl);
            long status = 0;
            curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);

            std::string err;
            if (rc != CURLE_OK) {
                err = curl_easy_strerror(rc);
            } else if (write_ctx.write_failed) {
                err = "Disk write failed for " + ctx.output_path;
            } else if (!ctx.output_path.empty() && (status < 200 || status >= 300)) {
                err = "HTTP " + std::to_string(status);
            }

            std::string final_path;
            int64_t bytes = 0;
            if (!ctx.output_path.empty()) {
                std::fclose(out_file);
                out_file = nullptr;
                std::error_code rm_ec;
                if (err.empty()) {
                    // Keep the old file if the replacement cannot be published.
                    if (std::rename(part_path.c_str(), ctx.output_path.c_str()) != 0) {
                        err = "Failed to rename downloaded file to " + ctx.output_path;
                        std::filesystem::remove(part_path, rm_ec);
                    } else {
                        final_path = ctx.output_path;
                        bytes = write_ctx.bytes_written;
                    }
                } else {
                    std::filesystem::remove(part_path, rm_ec);
                }
            }

            if (headers) curl_slist_free_all(headers);
            curl_easy_cleanup(curl);

            // Janet calls and JobRegistry mutations must run on the main loop.
            WorkerPool::post_main([job_id = ctx.job_id,
                                   on_chunk_id = ctx.on_chunk_id,
                                   on_done_id = ctx.on_done_id,
                                   on_error_id = ctx.on_error_id,
                                   err = std::move(err),
                                   status,
                                   final_path = std::move(final_path),
                                   bytes,
                                   body = std::move(body),
                                   resp_headers = std::move(resp_headers),
                                   is_download = !ctx.output_path.empty()]() {
                auto &store = MainCallbackStore::instance();
                store.erase(on_chunk_id);
                JanetRoot done_cb = store.take(on_done_id);
                JanetRoot err_cb = store.take(on_error_id);

                if (!err.empty()) {
                    JobRegistry::instance().fail(job_id, err);
                    if (JanetFunction *fn = err_cb.as_function()) {
                        Janet arg = jhelp::make_str(err);
                        JanetVm::instance().pcall(fn, 1, &arg);
                    }
                    return;
                }

                JanetTable *resp = janet_table(4);
                janet_table_put(resp, janet_ckeywordv("status"), janet_wrap_number(status));
                JanetTable *hdr_tbl = janet_table(static_cast<int32_t>(resp_headers.size()));
                for (const auto &[k, v] : resp_headers) {
                    janet_table_put(hdr_tbl, jhelp::make_str(k), jhelp::make_str(v));
                }
                janet_table_put(resp, janet_ckeywordv("headers"), janet_wrap_table(hdr_tbl));
                if (is_download) {
                    janet_table_put(resp, janet_ckeywordv("path"), jhelp::make_str(final_path));
                    janet_table_put(resp, janet_ckeywordv("bytes"), janet_wrap_number((double)bytes));
                } else {
                    janet_table_put(resp, janet_ckeywordv("body"), jhelp::make_str(body));
                }
                Janet result = janet_wrap_table(resp);
                if (JanetFunction *fn = done_cb.as_function()) {
                    JanetVm::instance().pcall(fn, 1, &result);
                }
                JobRegistry::instance().complete(job_id, result);
            });
        });

        return jhelp::make_id(ctx.job_id);
    });
}

const JanetReg http_impersonate_cfuns[] = {
    {"request/send", cfun_http_impersonate_request,     "(http/request/send opts)\nAsync HTTP request using a curl-impersonate browser TLS/HTTP fingerprint.\n"
     "Opts: :url (required), :profile (default \"chrome\"), :method, :body,\n"
     ":output-path, :timeout-ms (100..604800000, default 30000 / 300000 for\n"
     "downloads), :headers (table), :default-headers (bool, default false),\n"
     ":on-chunk(str), :on-done(resp), :on-error(err).\n"
     "By default only the fingerprint is applied: no browser Accept/User-Agent/\n"
     "Accept-Encoding headers are injected. :default-headers true opts into the\n"
     "browser default header set. Compressed responses are decoded transparently.\n"
     "resp: {:status :headers :body} or {:status :path :bytes} for downloads."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_http_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "http", http_impersonate_cfuns);
}

} // namespace lr

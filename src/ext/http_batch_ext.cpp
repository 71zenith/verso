// Bounded-parallel HTTP batches via curl_multi; per-request retries, results in input order.

#include "ext/extensions.hpp"
#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <curl/curl.h>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <random>
#include <fcntl.h>
#include <unistd.h>
#include <cstdlib>
#include <filesystem>
#include <memory>
#include <stdexcept>
#include <string>
#include <system_error>
#include <thread>
#include <unordered_map>
#include <utility>
#include <vector>

namespace lr {
namespace {

struct BatchRequest {
    std::string url;
    std::string output_path;
    std::string method = "GET";
    std::string body;
    std::vector<std::string> headers;
    long timeout_ms = 30000;
};

struct BatchResult {
    bool ok = false;
    long status = 0;
    std::string error;
    std::string body;
    std::string path;
    int64_t bytes = 0;
    std::unordered_map<std::string, std::string> headers;
};

struct BatchItem {
    BatchRequest req;
    BatchResult result;
    int attempts = 0;
    CURL *easy = nullptr;
    curl_slist *header_list = nullptr;
    FILE *out_file = nullptr;
    std::string body_buf;
    std::string part_path;
};

static std::string batch_random_hex() {
    std::random_device rd;
    unsigned long long bits = (static_cast<unsigned long long>(rd()) << 32) |
                              static_cast<unsigned long long>(rd());
    char buf[17];
    std::snprintf(buf, sizeof(buf), "%016llx", bits);
    return buf;
}

static constexpr int kDefaultParallel = 4;
static constexpr int kDefaultRetries = 3;
static constexpr long kDefaultRetryDelayMs = 250;

static size_t batch_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    auto *s = static_cast<std::string *>(userdata);
    size_t n = size * nmemb;
    constexpr size_t kMaxBodyBytes = size_t{64} * 1024 * 1024;
    if (s->size() + n > kMaxBodyBytes) return 0;
    s->append(ptr, n);
    return n;
}

static size_t batch_header_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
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

static void free_item_handles(BatchItem &it, CURLM *multi) {
    if (it.easy) {
        if (multi) curl_multi_remove_handle(multi, it.easy);
        curl_easy_cleanup(it.easy);
        it.easy = nullptr;
    }
    if (it.header_list) {
        curl_slist_free_all(it.header_list);
        it.header_list = nullptr;
    }
    if (it.out_file) {
        std::fclose(it.out_file);
        it.out_file = nullptr;
    }
}

static void cleanup_part(BatchItem &it) {
    if (it.part_path.empty()) return;
    std::error_code ec;
    std::filesystem::remove(it.part_path, ec);
    it.part_path.clear();
}

static bool prepare_easy(BatchItem &it, CURLM *multi, uint64_t job_id) {
    it.easy = curl_easy_init();
    if (!it.easy) return false;

    // Do not ask for compressed responses: some CDNs reject browser-like
    // Accept-Encoding. Callers supply only the headers they want via :headers.
    curl_easy_setopt(it.easy, CURLOPT_URL, it.req.url.c_str());
    curl_easy_setopt(it.easy, CURLOPT_FOLLOWLOCATION, 1L);
    curl_easy_setopt(it.easy, CURLOPT_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(it.easy, CURLOPT_REDIR_PROTOCOLS_STR, "http,https");
    curl_easy_setopt(it.easy, CURLOPT_TIMEOUT_MS, it.req.timeout_ms);
    curl_easy_setopt(it.easy, CURLOPT_NOSIGNAL, 1L);

    for (const auto &h : it.req.headers) {
        it.header_list = curl_slist_append(it.header_list, h.c_str());
    }
    if (it.header_list) curl_easy_setopt(it.easy, CURLOPT_HTTPHEADER, it.header_list);

    curl_easy_setopt(it.easy, CURLOPT_HEADERFUNCTION, batch_header_cb);
    curl_easy_setopt(it.easy, CURLOPT_HEADERDATA, &it.result.headers);

    it.body_buf.clear();
    it.result.headers.clear();
    if (!it.req.output_path.empty()) {
        std::error_code ec;
        auto parent = std::filesystem::path(it.req.output_path).parent_path();
        if (!parent.empty()) std::filesystem::create_directories(parent, ec);
        it.part_path = it.req.output_path + ".part." + std::to_string(job_id) + "." + batch_random_hex();
        int fd = ::open(it.part_path.c_str(), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd < 0) {
            curl_easy_cleanup(it.easy);
            it.easy = nullptr;
            return false;
        }
        it.out_file = ::fdopen(fd, "wb");
        if (!it.out_file) { ::close(fd); ::unlink(it.part_path.c_str());
            curl_easy_cleanup(it.easy); it.easy = nullptr; return false; }
        curl_easy_setopt(it.easy, CURLOPT_WRITEDATA, it.out_file);
    } else {
        curl_easy_setopt(it.easy, CURLOPT_WRITEFUNCTION, batch_write_cb);
        curl_easy_setopt(it.easy, CURLOPT_WRITEDATA, &it.body_buf);
    }

    if (it.req.method != "GET" && it.req.method != "HEAD") {
        if (it.req.method == "POST") curl_easy_setopt(it.easy, CURLOPT_POST, 1L);
        else curl_easy_setopt(it.easy, CURLOPT_CUSTOMREQUEST, it.req.method.c_str());
        if (!it.req.body.empty()) {
            curl_easy_setopt(it.easy, CURLOPT_POSTFIELDS, it.req.body.c_str());
            curl_easy_setopt(it.easy, CURLOPT_POSTFIELDSIZE_LARGE,
                             static_cast<curl_off_t>(it.req.body.size()));
        }
    }

    CURLMcode mc = curl_multi_add_handle(multi, it.easy);
    if (mc != CURLM_OK) {
        free_item_handles(it, nullptr);
        cleanup_part(it);
        return false;
    }
    return true;
}

static void finalize_attempt(BatchItem &it, CURLcode code) {
    long status = 0;
    if (it.easy) curl_easy_getinfo(it.easy, CURLINFO_RESPONSE_CODE, &status);
    it.result.status = status;
    if (it.out_file) {
        std::fclose(it.out_file);
        it.out_file = nullptr;
    }
    if (code != CURLE_OK) {
        it.result.error = curl_easy_strerror(code);
    } else if (!it.req.output_path.empty() && (status < 200 || status >= 300)) {
        it.result.error = "HTTP " + std::to_string(status);
    }
    it.result.ok = it.result.error.empty();
    it.result.body = std::move(it.body_buf);
}

static void publish_download(BatchItem &it) {
    if (!it.result.ok) {
        cleanup_part(it);
        return;
    }
    std::error_code ec;
    if (std::rename(it.part_path.c_str(), it.req.output_path.c_str()) != 0) {
        it.result.error = "failed to publish download";
        it.result.ok = false;
        cleanup_part(it);
        return;
    }
    it.part_path.clear();
    it.result.path = it.req.output_path;
    it.result.bytes = static_cast<int64_t>(
        std::filesystem::file_size(it.req.output_path, ec));
    if (ec) it.result.bytes = 0;
}


extern "C" Janet cfun_http_batch_request(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const Janet *check_items = nullptr;
    int32_t check_count = 0;
    if (!janet_indexed_view(argv[0], &check_items, &check_count)) {
        janet_panic("http/request-batch: requests must be an array or tuple");
    }
    Janet opts = argc >= 2 ? argv[1] : janet_wrap_nil();
    Janet cb_val = jhelp::opt_field(opts, "on-done");
    Janet err_val = jhelp::opt_field(opts, "on-error");

    return jhelp::safe_cfun([&]() -> Janet {
        const Janet *raw = nullptr;
        int32_t count = 0;
        janet_indexed_view(argv[0], &raw, &count);
        if (count <= 0) throw std::runtime_error("http/request-batch: no requests");

        int parallel = kDefaultParallel;
        int retries = kDefaultRetries;
        long retry_delay = kDefaultRetryDelayMs;
        long start_delay = 0;
        if (auto v = jhelp::opt_number_field(opts, "parallel")) parallel = (int)jhelp::bounded_number(*v, 1, 64, kDefaultParallel);
        if (auto v = jhelp::opt_number_field(opts, "retries")) retries = (int)jhelp::bounded_number(*v, 0, 20, kDefaultRetries);
        if (auto v = jhelp::opt_number_field(opts, "retry-delay-ms")) retry_delay = (long)jhelp::bounded_number(*v, 0, 60000, kDefaultRetryDelayMs);
        if (auto v = jhelp::opt_number_field(opts, "start-delay-ms")) start_delay = (long)jhelp::bounded_number(*v, 0, 60000, 0);

        std::vector<BatchItem> items((size_t)count);
        for (int32_t i = 0; i < count; ++i) {
            Janet spec = raw[i];
            if (!janet_checktype(spec, JANET_TABLE) && !janet_checktype(spec, JANET_STRUCT)) {
                throw std::runtime_error("http/request-batch: each request must be a table");
            }
            auto url = jhelp::opt_string_field(spec, "url");
            if (!url || url->empty()) {
                throw std::runtime_error("http/request-batch: request :url required");
            }
            BatchItem &it = items[(size_t)i];
            it.req.url = *url;
            if (auto op = jhelp::opt_string_field(spec, "output-path")) it.req.output_path = *op;
            if (auto m = jhelp::opt_string_field(spec, "method")) {
                it.req.method = *m;
                std::transform(it.req.method.begin(), it.req.method.end(), it.req.method.begin(),
                               [](unsigned char c) { return static_cast<char>(std::toupper(c)); });
            }
            if (auto b = jhelp::opt_string_field(spec, "body")) it.req.body = *b;
            if (auto tm = jhelp::opt_number_field(spec, "timeout-ms")) {
                it.req.timeout_ms = (long)jhelp::bounded_number(*tm, 100, 604800000, 300000);
            } else if (!it.req.output_path.empty()) {
                it.req.timeout_ms = 300000;
            }
            Janet hv = jhelp::opt_field(spec, "headers");
            if (janet_checktype(hv, JANET_TABLE) || janet_checktype(hv, JANET_STRUCT)) {
                const JanetKV *kvs = nullptr;
                int32_t cap = 0, len = 0;
                janet_dictionary_view(hv, &kvs, &len, &cap);
                for (int32_t k = 0; k < cap; ++k) {
                    if (janet_checktype(kvs[k].key, JANET_NIL)) continue;
                    std::string name = jhelp::sanitize_header_part(jhelp::to_std_string(kvs[k].key));
                    std::string value = jhelp::sanitize_header_part(jhelp::to_std_string(kvs[k].value));
                    if (!name.empty()) {
                        std::string &h = it.req.headers.emplace_back(name);
                        h += ": ";
                        h += value;
                    }
                }
            }
        }

        auto &store = MainCallbackStore::instance();
        uint64_t done_id = store.store(cb_val);
        uint64_t err_id = store.store(err_val);
        uint64_t progress_id = store.store(jhelp::opt_field(opts, "on-progress"));
        uint64_t job_id = JobRegistry::instance().create_job("http-batch");

        App::instance().worker_pool().post_background(
            [items = std::move(items), parallel, retries, retry_delay, start_delay,
             done_id, err_id, progress_id, job_id]() mutable {
                CURLM *multi = curl_multi_init();
                if (!multi) {
                    WorkerPool::post_main([err_id, done_id, progress_id, job_id]() mutable {
                        JanetRoot cb = MainCallbackStore::instance().take(err_id);
                        MainCallbackStore::instance().take(done_id);
                        MainCallbackStore::instance().take(progress_id);
                        if (JanetFunction *fn = cb.as_function()) {
                            Janet arg = jhelp::make_str("curl_multi_init failed");
                            JanetVm::instance().pcall(fn, 1, &arg);
                        }
                        JobRegistry::instance().fail(job_id, "curl_multi_init failed");
                    });
                    return;
                }

                const size_t n = items.size();
                std::unordered_map<CURL *, size_t> by_easy;
                size_t next = 0;
                size_t completed = 0;
                int in_flight = 0;
                bool fatal = false;

                auto start_item = [&](size_t idx) {
                    if (start_delay > 0) {
                        std::this_thread::sleep_for(std::chrono::milliseconds(start_delay));
                    }
                    BatchItem &it = items[idx];
                    it.result.headers.clear();
                    if (!prepare_easy(it, multi, job_id)) {
                        it.result.error = "failed to initialize request";
                        it.result.ok = false;
                        ++completed;
                        return;
                    }
                    by_easy[it.easy] = idx;
                    ++in_flight;
                };

                while (completed < n && !fatal) {
                    while (in_flight < parallel && next < n) start_item(next++);

                    int still = 0;
                    CURLMcode mc = curl_multi_perform(multi, &still);
                    if (mc != CURLM_OK) { fatal = true; break; }

                    int queued = 0;
                    CURLMsg *msg = nullptr;
                    std::vector<size_t> finished;
                    std::vector<size_t> retrying;
                    while ((msg = curl_multi_info_read(multi, &queued)) != nullptr) {
                        if (msg->msg != CURLMSG_DONE) continue;
                        auto found = by_easy.find(msg->easy_handle);
                        if (found == by_easy.end()) continue;
                        size_t idx = found->second;
                        by_easy.erase(found);
                        BatchItem &it = items[idx];
                        --in_flight;
                        // Snapshot state while the easy handle is still alive.
                        finalize_attempt(it, msg->data.result);
                        finished.push_back(idx);
                        if (!it.result.ok && it.attempts < retries) {
                            ++it.attempts;
                            retrying.push_back(idx);
                        } else {
                            if (it.result.ok && !it.req.output_path.empty()) publish_download(it);
                            ++completed;
                            if (progress_id) {
                                WorkerPool::post_main([progress_id, done = completed, total = n]() {
                                    JanetRoot cb = MainCallbackStore::instance().get(progress_id);
                                    if (JanetFunction *fn = cb.as_function()) {
                                        Janet args[2] = {
                                            janet_wrap_number((double)done),
                                            janet_wrap_number((double)total)
                                        };
                                        JanetVm::instance().pcall(fn, 2, args);
                                    }
                                });
                            }
                        }
                    }
                    // Never add/remove handles while walking libcurl's message queue.
                    for (size_t idx : finished) free_item_handles(items[idx], multi);
                    for (size_t idx : retrying) {
                        BatchItem &it = items[idx];
                        cleanup_part(it);
                        it.result.error.clear();
                        it.result.headers.clear();
                        if (retry_delay > 0) {
                            std::this_thread::sleep_for(std::chrono::milliseconds(retry_delay));
                        }
                        start_item(idx);
                    }
                    if (completed >= n) break;
                    curl_multi_poll(multi, nullptr, 0, still ? 50 : 10, nullptr);
                }

                if (fatal) {
                    for (auto &it : items) {
                        if (!it.result.ok) continue;
                        it.result.ok = false;
                        it.result.error = "batch transfer aborted";
                    }
                }
                for (auto &it : items) {
                    free_item_handles(it, multi);
                    if (!it.result.ok) cleanup_part(it);
                }
                curl_multi_cleanup(multi);

                // Build Janet values on the main thread only.
                WorkerPool::post_main([results = std::move(items), done_id, err_id,
                                       progress_id, job_id, fatal]() mutable {
                    auto &s = MainCallbackStore::instance();
                    s.take(progress_id);
                    JanetRoot done_cb = s.take(done_id);
                    JanetRoot err_cb = s.take(err_id);
                    if (fatal) {
                        if (JanetFunction *fn = err_cb.as_function()) {
                            Janet arg = jhelp::make_str("http batch aborted");
                            JanetVm::instance().pcall(fn, 1, &arg);
                        }
                        JobRegistry::instance().fail(job_id, "http batch aborted");
                        return;
                    }
                    JanetArray *out = janet_array((int32_t)results.size());
                    for (auto &it : results) {
                        if (!it.result.ok) {
                            JanetTable *t = janet_table(1);
                            janet_table_put(t, janet_ckeywordv("error"),
                                            jhelp::make_str(it.result.error));
                            janet_array_push(out, janet_wrap_table(t));
                            continue;
                        }
                        JanetTable *t = janet_table(4);
                        janet_table_put(t, janet_ckeywordv("status"),
                                        janet_wrap_number(it.result.status));
                        JanetTable *hdr = janet_table((int32_t)it.result.headers.size());
                        for (const auto &kv : it.result.headers) {
                            janet_table_put(hdr, jhelp::make_str(kv.first),
                                            jhelp::make_str(kv.second));
                        }
                        janet_table_put(t, janet_ckeywordv("headers"), janet_wrap_table(hdr));
                        if (!it.req.output_path.empty()) {
                            janet_table_put(t, janet_ckeywordv("path"),
                                            jhelp::make_str(it.result.path));
                            janet_table_put(t, janet_ckeywordv("bytes"),
                                            janet_wrap_number((double)it.result.bytes));
                        } else {
                            janet_table_put(t, janet_ckeywordv("body"),
                                            jhelp::make_str(it.result.body));
                        }
                        janet_array_push(out, janet_wrap_table(t));
                    }
                    Janet result = janet_wrap_array(out);
                    if (JanetFunction *fn = done_cb.as_function()) {
                        JanetVm::instance().pcall(fn, 1, &result);
                    }
                    JobRegistry::instance().complete(job_id, result);
                });
            });

        return jhelp::make_id(job_id);
    });
}

const JanetReg http_batch_cfuns[] = {
    {"request-batch", cfun_http_batch_request,
     "(http/request-batch requests &opt opts)\n"
     "Bounded-parallel HTTP transfers via curl_multi with independent per-request retries.\n"
     "requests: array of {:url :output-path? :method? :body? :headers? :timeout-ms?}.\n"
     "opts: {:parallel N :retries N :retry-delay-ms N :start-delay-ms N :on-progress (fn [done total]) :on-done (fn [results]) :on-error (fn [err])}.\n"
     "Uses system libcurl; no browser fingerprint or Accept-Encoding is injected.\n"
     "results is aligned with requests; each is {:status :headers :body|:path|:bytes} or {:error str}."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_http_batch_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "http", http_batch_cfuns);
}

} // namespace lr

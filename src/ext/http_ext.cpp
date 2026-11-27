#include "ext/extensions.hpp"
#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"

#include <curl/curl.h>

#include <algorithm>
#include <cctype>
#include <string>
#include <utility>
#include <vector>

namespace lr {

namespace {

struct HttpRequestSpec {
    std::string method = "GET";
    std::string url;
    std::vector<std::string> headers;
    std::string body;
    long timeout_ms = 30000;
    uint64_t on_chunk_id = 0;
    uint64_t on_done_id = 0;
    uint64_t on_error_id = 0;
    JobId job_id = 0;
};

struct CurlWriteCtx {
    std::string *body = nullptr;
    uint64_t on_chunk_id = 0;
};

size_t curl_write_cb(char *ptr, size_t size, size_t nmemb, void *userdata) {
    size_t total = size * nmemb;
    auto *ctx = static_cast<CurlWriteCtx *>(userdata);
    if (ctx->body) {
        ctx->body->append(ptr, total);
    }
    if (ctx->on_chunk_id != 0 && total > 0) {
        std::string chunk(ptr, total);
        uint64_t cid = ctx->on_chunk_id;
        WorkerPool::post_main([cid, chunk = std::move(chunk)]() {
            JanetRoot cb = MainCallbackStore::instance().get(cid);
            if (JanetFunction *fn = cb.as_function()) {
                Janet arg = jhelp::make_str(chunk);
                JanetVm::instance().pcall(fn, 1, &arg);
            }
        });
    }
    return total;
}

size_t curl_header_cb(char *buffer, size_t size, size_t nitems, void *userdata) {
    size_t total = size * nitems;
    auto *hdrs = static_cast<std::vector<std::pair<std::string, std::string>> *>(userdata);
    std::string line(buffer, total);
    while (!line.empty() && (line.back() == '\r' || line.back() == '\n')) {
        line.pop_back();
    }
    auto colon = line.find(':');
    if (colon != std::string::npos) {
        std::string k = line.substr(0, colon);
        std::string v = line.substr(colon + 1);
        auto ltrim = v.find_first_not_of(" \t");
        if (ltrim != std::string::npos) v = v.substr(ltrim);
        else v.clear();
        for (char &c : k) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
        hdrs->emplace_back(std::move(k), std::move(v));
    }
    return total;
}

extern "C" Janet cfun_http_request(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Janet opts = argv[0];
    if (!janet_checktype(opts, JANET_TABLE) && !janet_checktype(opts, JANET_STRUCT)) {
        janet_panic("http/request expects an options table or struct");
    }

    return jhelp::safe_cfun([&]() -> Janet {
        auto url_opt = jhelp::opt_string_field(opts, "url");
        if (!url_opt || url_opt->empty()) {
            throw std::runtime_error("http/request requires :url");
        }

        HttpRequestSpec spec;
        spec.url = *url_opt;
        if (auto m = jhelp::opt_string_field(opts, "method")) {
            spec.method = *m;
            for (char &c : spec.method) c = static_cast<char>(std::toupper(static_cast<unsigned char>(c)));
        }
        if (auto b = jhelp::opt_string_field(opts, "body")) {
            spec.body = *b;
        }
        if (auto tm = jhelp::opt_number_field(opts, "timeout-ms")) {
            spec.timeout_ms = static_cast<long>(std::max(100.0, *tm));
        }

        Janet hdrs_val = jhelp::opt_field(opts, "headers");
        if (janet_checktype(hdrs_val, JANET_TABLE) || janet_checktype(hdrs_val, JANET_STRUCT)) {
            const JanetKV *kvs = nullptr;
            int32_t cap = 0, len = 0;
            janet_dictionary_view(hdrs_val, &kvs, &len, &cap);
            for (int32_t i = 0; i < cap; ++i) {
                if (janet_checktype(kvs[i].key, JANET_NIL)) continue;
                std::string k = jhelp::to_std_string(kvs[i].key);
                std::string v = jhelp::to_std_string(kvs[i].value);
                if (!k.empty()) {
                    spec.headers.push_back(k + ": " + v);
                }
            }
        }

        auto &cbs = MainCallbackStore::instance();
        spec.on_chunk_id = cbs.store(jhelp::opt_field(opts, "on-chunk"));
        spec.on_done_id = cbs.store(jhelp::opt_field(opts, "on-done"));
        spec.on_error_id = cbs.store(jhelp::opt_field(opts, "on-error"));

        spec.job_id = JobRegistry::instance().create_job("http: " + spec.url);

        App::instance().worker_pool().post_background([spec = std::move(spec)]() mutable {
            CURL *curl = curl_easy_init();
            long status_code = 0;
            std::string resp_body;
            std::vector<std::pair<std::string, std::string>> resp_headers;
            std::string err_msg;

            if (!curl) {
                err_msg = "curl_easy_init failed";
            } else {
                CurlWriteCtx wctx{&resp_body, spec.on_chunk_id};
                curl_easy_setopt(curl, CURLOPT_URL, spec.url.c_str());
                curl_easy_setopt(curl, CURLOPT_FOLLOWLOCATION, 1L);
                curl_easy_setopt(curl, CURLOPT_TIMEOUT_MS, spec.timeout_ms);
                curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L);
                curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, curl_write_cb);
                curl_easy_setopt(curl, CURLOPT_WRITEDATA, &wctx);
                curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, curl_header_cb);
                curl_easy_setopt(curl, CURLOPT_HEADERDATA, &resp_headers);

                if (spec.method == "POST") {
                    curl_easy_setopt(curl, CURLOPT_POST, 1L);
                } else if (spec.method != "GET") {
                    curl_easy_setopt(curl, CURLOPT_CUSTOMREQUEST, spec.method.c_str());
                }

                if (!spec.body.empty()) {
                    curl_easy_setopt(curl, CURLOPT_POSTFIELDS, spec.body.data());
                    curl_easy_setopt(curl, CURLOPT_POSTFIELDSIZE, static_cast<long>(spec.body.size()));
                }

                struct curl_slist *hdr_list = nullptr;
                for (const auto &h : spec.headers) {
                    hdr_list = curl_slist_append(hdr_list, h.c_str());
                }
                if (hdr_list) {
                    curl_easy_setopt(curl, CURLOPT_HTTPHEADER, hdr_list);
                }

                CURLcode rc = curl_easy_perform(curl);
                if (rc != CURLE_OK) {
                    err_msg = curl_easy_strerror(rc);
                } else {
                    curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status_code);
                }

                if (hdr_list) curl_slist_free_all(hdr_list);
                curl_easy_cleanup(curl);
            }

            WorkerPool::post_main([job_id = spec.job_id,
                                   on_chunk_id = spec.on_chunk_id,
                                   on_done_id = spec.on_done_id,
                                   on_error_id = spec.on_error_id,
                                   status_code,
                                   resp_body = std::move(resp_body),
                                   resp_headers = std::move(resp_headers),
                                   err_msg = std::move(err_msg)]() {
                auto &store = MainCallbackStore::instance();
                store.erase(on_chunk_id);
                JanetRoot done_cb = store.take(on_done_id);
                JanetRoot err_cb = store.take(on_error_id);

                if (!err_msg.empty()) {
                    JobRegistry::instance().fail(job_id, err_msg);
                    if (JanetFunction *fn = err_cb.as_function()) {
                        Janet arg = jhelp::make_str(err_msg);
                        JanetVm::instance().pcall(fn, 1, &arg);
                    }
                    return;
                }

                JanetTable *hdr_tbl = janet_table(static_cast<int32_t>(resp_headers.size()));
                for (const auto &[k, v] : resp_headers) {
                    janet_table_put(hdr_tbl, jhelp::make_str(k), jhelp::make_str(v));
                }
                JanetTable *res = janet_table(3);
                janet_table_put(res, janet_ckeywordv("status"), janet_wrap_number(static_cast<double>(status_code)));
                janet_table_put(res, janet_ckeywordv("headers"), janet_wrap_table(hdr_tbl));
                janet_table_put(res, janet_ckeywordv("body"), jhelp::make_str(resp_body));

                Janet res_val = janet_wrap_table(res);
                JobRegistry::instance().complete(job_id, res_val);
                if (JanetFunction *fn = done_cb.as_function()) {
                    JanetVm::instance().pcall(fn, 1, &res_val);
                }
            });
        });

        return jhelp::make_id(spec.job_id);
    });
}

const JanetReg http_cfuns[] = {
    {"request", cfun_http_request, "(http/request opts)\nExecute an asynchronous HTTP request on the worker pool."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_http_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "http", http_cfuns);
}

} // namespace lr

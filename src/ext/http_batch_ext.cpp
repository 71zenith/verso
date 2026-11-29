// http/request-batch — thin cfun over the shared libcurl implementation in
// http_common.hpp. Argument validation is the only binding-specific logic;
// per-request parsing, curl_multi scheduling, retries and result marshalling
// are shared with http/request/send.

#include "ext/http_common.hpp"

namespace lr {
namespace {

extern "C" Janet cfun_http_batch_request(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const Janet *check_items = nullptr;
    int32_t check_count = 0;
    if (!janet_indexed_view(argv[0], &check_items, &check_count)) {
        janet_panic("http/request-batch: requests must be an array or tuple");
    }
    return jhelp::safe_cfun([&]() -> Janet {
        return jhelp::make_id(http_common::launch_batch(argv[0], argc >= 2 ? argv[1] : janet_wrap_nil()));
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

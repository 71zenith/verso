// http/request/send — thin cfun over the shared libcurl implementation in
// http_common.hpp. All request parsing, curl work and response marshalling is
// shared with http/request-batch; only the argument shape differs here.

#include "ext/http_common.hpp"

namespace lr {
namespace {

extern "C" Janet cfun_http_request(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Janet opts = argv[0];
    if (!janet_checktype(opts, JANET_TABLE) && !janet_checktype(opts, JANET_STRUCT)) {
        janet_panic("http/request/send: expected an options table or struct");
    }
    return jhelp::safe_cfun([&]() -> Janet {
        return jhelp::make_id(http_common::launch_single(opts));
    });
}

const JanetReg http_cfuns[] = {
    {"request/send", cfun_http_request,
     "(http/request/send opts)\nAsync HTTP request using system libcurl.\n"
     "Opts: :url (required), :method, :body, :output-path, :timeout-ms\n"
     "(100..604800000, default 30000 / 300000 for downloads), :headers (table),\n"
     ":on-chunk(str), :on-done(resp), :on-error(err).\n"
     "Compressed responses are decoded transparently.\n"
     "resp: {:status :headers :body} or {:status :path :bytes} for downloads."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_http_ext(JanetTable *env) {
    janet_cfuns_prefix(env, "http", http_cfuns);
}

} // namespace lr

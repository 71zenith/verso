#include "core/database.hpp"
#include "core/jobs.hpp"
#include "core/worker_pool.hpp"
#include "doc/cbz_doc.hpp"
#include "doc/doc_backend.hpp"
#include "doc/mupdf_doc.hpp"
#include "ext/extensions.hpp"
#include "janet/bindings.hpp"
#include "janet/helpers.hpp"
#include "janet/vm.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"

#include <arpa/inet.h>
#include <glib.h>
#include <netinet/in.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <unistd.h>

#include <atomic>
#include <cassert>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <iostream>
#include <memory>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace {

// Throw instead of std::exit so RAII guards run and main() can perform the
// same shutdown sequence on failure as on success.
#define CHECK(cond)                                                                         \
    do {                                                                                    \
        if (!(cond)) {                                                                      \
            std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond);            \
            throw std::runtime_error("test check failed at " __FILE__);                     \
        }                                                                                   \
    } while (0)

void pump_until(const std::function<bool()> &pred, int timeout_ms = 6000) {
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeout_ms);
    while (!pred()) {
        if (std::chrono::steady_clock::now() > deadline) {
            std::fprintf(stderr, "FAIL: timed out waiting for async condition\n");
            throw std::runtime_error("test timed out waiting for async condition");
        }
        g_main_context_iteration(nullptr, FALSE);
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
}

// Wait for a Janet variable to be set from an async callback, then let the
// caller verify its contents. Used by every var -> callback -> pump -> eval test.
void wait_for_var(lr::JanetVm &vm, const std::string &var, std::string &err, int timeout_ms = 6000) {
    pump_until([&]() {
        Janet v = janet_wrap_nil();
        vm.eval_string(var, "<wait>", &v, &err);
        return !janet_checktype(v, JANET_NIL);
    }, timeout_ms);
}

void eval_ok(lr::JanetVm &vm, const std::string &code, const char *tag, std::string &err) {
    Janet out = janet_wrap_nil();
    CHECK(vm.eval_string(code, tag, &out, &err));
    CHECK(janet_truthy(out));
}

// Janet assertion fixtures shared with the IPC e2e suite. The file contents
// are spliced into a (do ...) form at the exact position of the original
// assertions, so evaluation order and every assertion are preserved.
std::string janet_fixture(const char *name) {
    auto path = std::filesystem::path(VERSO_SOURCE_RUNTIME_DIR).parent_path() / "tests" / "fixtures" / name;
    std::ifstream ifs(path);
    CHECK(ifs.is_open());
    return std::string((std::istreambuf_iterator<char>(ifs)), std::istreambuf_iterator<char>());
}

// Wait for a callback-set var, then assert the value it produced.
auto wait_then_eval = [](lr::JanetVm &vm, std::string &err, const std::string &var,
                         const std::string &verify, const char *verify_tag,
                         int timeout_ms = 6000) {
    wait_for_var(vm, var, err, timeout_ms);
    eval_ok(vm, verify, verify_tag, err);
};

// Every async Janet callback test follows the same shape: set up a var, fire
// the async call, pump until the callback sets the var, then assert its value.
auto async_janet_check = [](lr::JanetVm &vm, std::string &err,
                            const std::string &setup, const char *setup_tag,
                            const std::string &var,
                            const std::string &verify, const char *verify_tag,
                            int timeout_ms = 6000) {
    eval_ok(vm, setup, setup_tag, err);
    wait_then_eval(vm, err, var, verify, verify_tag, timeout_ms);
};

// One loopback HTTP mock shared by the async and streaming tests. The serving
// thread polls with an atomic stop flag so an early test failure cannot leave a
// joinable thread blocked in accept() during stack unwinding.
class LoopbackHttpServer {
public:
    LoopbackHttpServer(std::string body, std::string content_type, int max_clients = 1)
        : body_(std::move(body)), content_type_(std::move(content_type)), max_clients_(max_clients) {
        fd_ = ::socket(AF_INET, SOCK_STREAM, 0);
        CHECK(fd_ >= 0);
        int opt = 1;
        ::setsockopt(fd_, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        CHECK(::bind(fd_, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
        socklen_t alen = sizeof(addr);
        CHECK(::getsockname(fd_, reinterpret_cast<sockaddr *>(&addr), &alen) == 0);
        port_ = ntohs(addr.sin_port);
        CHECK(::listen(fd_, 4) == 0);
        thread_ = std::thread([this] { serve(); });
    }
    ~LoopbackHttpServer() {
        stop_.store(true, std::memory_order_release);
        if (thread_.joinable()) thread_.join();
        if (fd_ >= 0) ::close(fd_);
    }
    int port() const { return port_; }

private:
    void serve() {
        while (!stop_.load(std::memory_order_acquire) && served_ < max_clients_) {
            pollfd pfd{fd_, POLLIN, 0};
            if (::poll(&pfd, 1, 50) <= 0) continue;
            int cli = ::accept(fd_, nullptr, nullptr);
            if (cli < 0) break;
            char buf[1024];
            ssize_t ignored = ::read(cli, buf, sizeof(buf));
            (void)ignored;
            std::string hdr =
                "HTTP/1.1 200 OK\r\n"
                "Content-Type: " + content_type_ + "\r\n"
                "Content-Length: " + std::to_string(body_.size()) + "\r\n"
                "Connection: close\r\n\r\n";
            auto send_all = [cli](const char *p, size_t n) {
                size_t off = 0;
                while (off < n) {
                    ssize_t w = ::write(cli, p + off, n - off);
                    if (w <= 0) break;
                    off += static_cast<size_t>(w);
                }
            };
            send_all(hdr.data(), hdr.size());
            send_all(body_.data(), body_.size());
            ::close(cli);
            ++served_;
        }
    }

    std::string body_, content_type_;
    int max_clients_, fd_ = -1, port_ = 0, served_ = 0;
    std::atomic<bool> stop_{false};
    std::thread thread_;
};

// Restore an environment variable even if a CHECK throws mid-test.
class ScopedEnv {
public:
    explicit ScopedEnv(const char *name) : name_(name) {
        const char *v = std::getenv(name);
        old_ = v ? std::string(v) : "";
        had_ = v != nullptr;
    }
    ~ScopedEnv() {
        if (had_) ::setenv(name_.c_str(), old_.c_str(), 1);
        else ::unsetenv(name_.c_str());
    }
private:
    std::string name_, old_;
    bool had_ = false;
};

// Detaches on unwinding so a failed assertion cannot terminate via a joinable
// thread destructor; explicit join() is used on the success path.
class ScopedThread {
public:
    explicit ScopedThread(std::thread th) : thread_(std::move(th)) {}
    ~ScopedThread() { if (thread_.joinable()) thread_.detach(); }
    void join() { if (thread_.joinable()) thread_.join(); }
private:
    std::thread thread_;
};

void shutdown_all() {
    lr::shutdown_proc_ext();
    lr::App::instance().worker_pool().shutdown();
    lr::shutdown_audio_ext();
    lr::MainCallbackStore::instance().clear();
    lr::JobRegistry::instance().clear();
    lr::Database::instance().close();
    lr::JanetVm::instance().shutdown();
}

void test_janet_vm_gc_and_pcall() {
    auto &vm = lr::JanetVm::instance();
    CHECK(vm.init());
    lr::register_janet_bindings(vm.env());

    Janet fn_val = janet_wrap_nil();
    std::string err;
    CHECK(vm.eval_string("(fn [x] (+ x 41))", "<gc-test>", &fn_val, &err));
    CHECK(janet_checktype(fn_val, JANET_FUNCTION));

    lr::JanetRoot rooted(fn_val);
    for (int i = 0; i < 50; ++i) {
        janet_collect();
    }
    Janet arg = janet_wrap_number(1);
    Janet out = janet_wrap_nil();
    CHECK(vm.pcall(rooted.as_function(), 1, &arg, &out, &err));
    CHECK(janet_checktype(out, JANET_NUMBER));
    CHECK(janet_unwrap_number(out) == 42.0);

    std::string err_captured;
    vm.set_error_sink([&](const std::string &e) { err_captured = e; });
    Janet bad_out = janet_wrap_nil();
    bool ok = vm.eval_string("(error \"intentional test boom\")", "<err-test>", &bad_out, &err);
    CHECK(!ok);
    CHECK(err.find("intentional test boom") != std::string::npos);
    CHECK(err_captured.find("intentional test boom") != std::string::npos);
    vm.set_error_sink(nullptr);

    std::cout << "[PASS] Janet VM, JanetRoot GC survival, and janet_pcall error capture\n";
}

void test_orderless_json_crypto() {
    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;

    // orderless/filter/apply out-of-order + !negation
    CHECK(vm.eval_string(
        "(let [items @[{:title \"dark toggle mode\" :sub \"gpu\"} "
        "              {:title \"toggle light theme\" :sub \"css\"} "
        "              {:title \"toggle dark sepia\" :sub \"gpu\"}] "
        "      res (orderless/filter/apply \"toggle dark !sepia\" items {:key :title})] "
        "  (assert (= (length res) 1)) "
        "  (((res 0) :item) :title))",
        "<orderless-test>", &out, &err));
    CHECK(lr::jhelp::to_std_string(out) == "dark toggle mode");

    // json/value/encode + json/value/decode
    CHECK(vm.eval_string(
        "(let [s (json/value/encode {:name \"verso\" :n 42 :arr @[1 true nil]}) "
        "      d (json/value/decode s)] "
        "  (assert (= (d :name) \"verso\")) "
        "  (assert (= (d :n) 42)) "
        "  (assert (= (length (d :arr)) 3)) "
        "  true)",
        "<json-test>", &out, &err));
    CHECK(janet_truthy(out));

    // crypto/hash/xxhash & crypto/hash/sha256
    CHECK(vm.eval_string(
        "(do "
        "  (assert (= (length (crypto/hash/xxhash \"abc\")) 16)) "
        "  (assert (= (crypto/hash/sha256 \"abc\") "
        "             \"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad\")) "
        "  true)",
        "<crypto-test>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] orderless/*, json/*, crypto/*\n";
}

void test_sqlite_wal_fts5(const std::filesystem::path &tmp_dir) {
    auto &db = lr::Database::instance();
    CHECK(db.open(tmp_dir / "test.db"));

    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;
    CHECK(vm.eval_string(
        "(do "
        "  (def jm (((db/sql/query \"PRAGMA journal_mode;\") 0) :journal_mode)) "
        "  (assert (= (string/ascii-lower jm) \"wal\")) "
        "  (db/sql/exec \"CREATE VIRTUAL TABLE IF NOT EXISTS books_fts USING fts5(title, body);\") "
        "  (db/sql/exec \"INSERT INTO books_fts(title, body) VALUES(?1, ?2);\" "
        "               @[\"SICP\" \"Structure and Interpretation of Computer Programs\"]) "
        "  (def hits (db/sql/query \"SELECT title FROM books_fts WHERE books_fts MATCH ?1;\" @[\"Interpretation\"])) "
        "  (assert (= (length hits) 1)) "
        "  (assert (= ((hits 0) :title) \"SICP\")) "
        "  true)",
        "<sqlite-test>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] SQLite WAL + FTS5\n";
}

void test_mupdf_pdf_epub_and_render_region(const std::filesystem::path &tmp_dir) {
    std::string pdf_path = std::string(VERSO_FIXTURES_DIR) + "/sample.pdf";
    std::string epub_path = std::string(VERSO_FIXTURES_DIR) + "/sample.epub";

    std::string err;
    auto pdf = lr::MuPdfDocState::open(pdf_path, err);
    CHECK(pdf != nullptr);
    CHECK(pdf->page_count() == 3);
    CHECK(!pdf->is_reflowable());
    CHECK(pdf->page_label(1) == "i");
    CHECK(pdf->page_label(2) == "1");

    auto toc = pdf->toc();
    CHECK(toc.size() == 2);
    CHECK(toc[0].page == 1);
    CHECK(toc[1].page == 2);

    auto links = pdf->links(1);
    CHECK(links.size() == 3);
    bool saw_ext = false, saw_int = false;
    for (const auto &l : links) {
        if (l.external && l.uri == "https://example.com/sicp") saw_ext = true;
        if (!l.external && l.dest_page == 2) saw_int = true;
    }
    CHECK(saw_ext && saw_int);

    auto st = pdf->stext_range(1, 0, 200);
    CHECK(st.total_chars > 20);
    CHECK(st.text.find("Structure") != std::string::npos);
    CHECK(!st.quads.empty());

    auto ch0 = pdf->stext_char_info(1, 0);
    CHECK(ch0.valid);
    CHECK(ch0.line_end > ch0.line_start);

    // Word geometry extraction + hyphenated line-break merging
    auto words_p1 = pdf->stext_words(1);
    CHECK(!words_p1.empty());
    bool saw_alice = false;
    for (const auto &w : words_p1) {
        CHECK(!w.bboxes.empty());
        if (w.text == "Alice") saw_alice = true;
    }
    CHECK(saw_alice);

    auto words_p3 = pdf->stext_words(3);
    bool saw_hyphenated = false;
    for (const auto &w : words_p3) {
        if (w.text == "hyphenated") {
            CHECK(w.bboxes.size() == 2);
            saw_hyphenated = true;
        }
    }
    CHECK(saw_hyphenated);

    // Search smart-case vs case-sensitive vs regex
    std::atomic<bool> search_done{false};
    std::vector<lr::SearchHit> search_hits;
    lr::SearchOptions sopt_smart;
    sopt_smart.case_mode = lr::SearchCaseMode::SmartCase;
    pdf->search_async("lambdas", sopt_smart, lr::App::instance().worker_pool(), [&](std::vector<lr::SearchHit> hits) {
        search_hits = std::move(hits);
        search_done = true;
    });
    pump_until([&] { return search_done.load(std::memory_order_acquire); });
    CHECK(!search_hits.empty());
    CHECK(search_hits[0].page == 2);

    search_done = false;
    search_hits.clear();
    lr::SearchOptions sopt_sens;
    sopt_sens.case_mode = lr::SearchCaseMode::Sensitive;
    pdf->search_async("lambdas", sopt_sens, lr::App::instance().worker_pool(), [&](std::vector<lr::SearchHit> hits) {
        search_hits = std::move(hits);
        search_done = true;
    });
    pump_until([&] { return search_done.load(std::memory_order_acquire); });
    CHECK(search_hits.empty());

    // Render region async
    std::atomic<bool> reg_done{false};
    int reg_w = 0, reg_h = 0;
    pdf->render_region_async(2, {50.0f, 50.0f, 350.0f, 180.0f}, 1.5f, lr::App::instance().worker_pool(),
        [&](GBytes *bytes, int w, int h, std::string) {
            if (bytes) {
                reg_w = w;
                reg_h = h;
                g_bytes_unref(bytes);
            }
            reg_done = true;
        });
    pump_until([&] { return reg_done.load(std::memory_order_acquire); });
    CHECK(reg_w > 100 && reg_h > 50);

    // Cover extraction async
    std::atomic<bool> cov_done{false}, cov_ok{false};
    std::string cov_out = (tmp_dir / "cover_test.png").string();
    lr::MuPdfDocState::extract_cover_async(pdf_path, cov_out, 200, lr::App::instance().worker_pool(),
        [&](bool ok, std::string) {
            cov_ok = ok;
            cov_done = true;
        });
    pump_until([&] { return cov_done.load(std::memory_order_acquire); });
    CHECK(cov_ok.load(std::memory_order_acquire));
    CHECK(std::filesystem::exists(cov_out));

    // EPUB + CSS reflow
    auto epub = lr::MuPdfDocState::open(epub_path, err);
    CHECK(epub != nullptr);
    CHECK(epub->is_reflowable());
    int initial_pages = epub->page_count();
    CHECK(initial_pages >= 1);

    std::atomic<bool> reflow_done{false};
    std::atomic<bool> reflow_ok{false};
    epub->set_epub_css_async(
        "body { font-size: 26pt; line-height: 2.0; }", 500.0f, 700.0f, 18.0f, true,
        lr::App::instance().worker_pool(),
        [&](bool ok, std::string) {
            reflow_ok = ok;
            reflow_done = true;
        });
    pump_until([&] { return reflow_done.load(std::memory_order_acquire); });
    CHECK(reflow_ok.load(std::memory_order_acquire));
    CHECK(epub->page_count() >= initial_pages);

    std::cout << "[PASS] MuPDF PDF (labels, TOC, links, stext, search, render-region, cover) + EPUB CSS reflow\n";
}

void test_cbz_encrypted_and_reload(const std::filesystem::path &tmp_dir) {
    // 1. CBZ natural numeric sorting, junk skip, dimensions & cover extract
    std::string cbz_path = std::string(VERSO_FIXTURES_DIR) + "/sample.cbz";
    std::string err;
    auto cbz = lr::open_document_backend(cbz_path, err);
    CHECK(cbz != nullptr);
    CHECK(cbz->kind() == lr::DocKind::Comic);
    CHECK(cbz->page_count() == 3);
    CHECK(static_cast<int>(cbz->page_rect(1).x1) == 200);
    CHECK(static_cast<int>(cbz->page_rect(2).x1) == 220);
    CHECK(static_cast<int>(cbz->page_rect(3).x1) == 240);

    std::atomic<bool> cbz_cov_done{false}, cbz_cov_ok{false};
    std::string cbz_cov = (tmp_dir / "cbz_cover.png").string();
    lr::extract_document_cover_async(cbz_path, cbz_cov, 220, lr::App::instance().worker_pool(),
        [&](bool ok, std::string) {
            cbz_cov_ok = ok;
            cbz_cov_done = true;
        });
    pump_until([&] { return cbz_cov_done.load(std::memory_order_acquire); });
    CHECK(cbz_cov_ok.load(std::memory_order_acquire));
    CHECK(std::filesystem::exists(cbz_cov));

    // 2. Password-protected PDF unlock flow
    std::string enc_path = std::string(VERSO_FIXTURES_DIR) + "/encrypted.pdf";
    auto enc = lr::MuPdfDocState::open(enc_path, err);
    CHECK(enc != nullptr);
    CHECK(enc->needs_password());
    CHECK(!enc->authenticate("wrong-pass"));
    CHECK(enc->needs_password());
    CHECK(enc->authenticate("verso123"));
    CHECK(!enc->needs_password());
    CHECK(enc->page_count() == 3);

    // 3. Atomic async reload_async preserves doc if file becomes invalid, then swaps when valid
    auto rel_path = tmp_dir / "reload_unit.pdf";
    std::filesystem::copy_file(std::string(VERSO_FIXTURES_DIR) + "/sample.pdf", rel_path,
                               std::filesystem::copy_options::overwrite_existing);
    auto rdoc = lr::open_document_backend(rel_path.string(), err);
    CHECK(rdoc != nullptr);
    CHECK(rdoc->page_count() == 3);

    {
        std::ofstream ofs(rel_path, std::ios::trunc);
        ofs << "corrupt half-written pdf";
    }
    std::atomic<bool> rel_done{false}, rel_ok{true};
    rdoc->reload_async(lr::App::instance().worker_pool(), [&](bool ok, std::string) {
        rel_ok = ok;
        rel_done = true;
    });
    pump_until([&] { return rel_done.load(std::memory_order_acquire); });
    CHECK(!rel_ok.load(std::memory_order_acquire));
    CHECK(rdoc->page_count() == 3);

    std::filesystem::copy_file(std::string(VERSO_FIXTURES_DIR) + "/sample.pdf", rel_path,
                               std::filesystem::copy_options::overwrite_existing);
    rel_done = false;
    rel_ok = false;
    rdoc->reload_async(lr::App::instance().worker_pool(), [&](bool ok, std::string) {
        rel_ok = ok;
        rel_done = true;
    });
    pump_until([&] { return rel_done.load(std::memory_order_acquire); });
    CHECK(rel_ok.load(std::memory_order_acquire));
    CHECK(rdoc->page_count() == 3);

    std::cout << "[PASS] CbzBackend natural sort/cover, password PDF auth, and safe atomic async reload\n";
}

// Portal/file/spec and ocr/image/run cfuns were removed: portal coverage lives
// in test_portal_dbus.py, OCR via ocr/page/run in test_ipc_e2e.sh, and Calibre
// ingestion in test_verso_janet_runtime() below.

void test_async_http_and_fs_watch(const std::filesystem::path &tmp_dir) {
    LoopbackHttpServer http_srv("{\"hello\":\"world\"}", "application/json");

    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;
    async_janet_check(vm, err,
        "(var http-res nil)\n"
        "(http/request/send {:method :get :url \"http://127.0.0.1:" +
            std::to_string(http_srv.port()) + "/test\" :on-done (fn [r] (set http-res r))})\n"
        "true",
        "<http-setup>", "http-res",
        "(do (assert (= (http-res :status) 200)) "
        "    (assert (= ((json/value/decode (http-res :body)) :hello) \"world\")) "
        "    true)",
        "<http-verify>");

    // fs/watch/set
    auto watched = tmp_dir / "watched.txt";
    {
        std::ofstream ofs(watched);
        ofs << "v1\n";
    }
    CHECK(vm.eval_string(
        "(var watch-ev nil)\n"
        "(def wid (fs/watch/set \"" +
            watched.string() + "\" (fn [_p ev] (set watch-ev ev))))\n"
        "true",
        "<watch-setup>", &out, &err));

    std::this_thread::sleep_for(std::chrono::milliseconds(50));
    {
        std::ofstream ofs(watched);
        ofs << "v2 changed\n";
    }

    // Cancel is an IPC side effect; its return value was never asserted, so
    // wrap it in (do ... true) to keep the original CHECK(eval_string) shape.
    wait_then_eval(vm, err, "watch-ev", "(do (fs/watch/cancel wid) true)",
                   "<watch-cleanup>");

    std::cout << "[PASS] async http/request/send, fs/watch/set\n";
}

void test_verso_janet_runtime(const std::filesystem::path &tmp_dir) {
    auto &vm = lr::JanetVm::instance();
    std::string err;
    CHECK(vm.load_runtime(VERSO_SOURCE_RUNTIME_DIR, &err));

    Janet out = janet_wrap_nil();

    // Command surface: exact counts are brittle as unbound commands are
    // retired; assert a substantial registry and verify specific names below.
    CHECK(vm.eval_string(
        "(assert (>= (length (keys commands/registry)) 120)) "
        "true",
        "<command-count>", &out, &err));
    CHECK(janet_truthy(out));

    // v0.4 module move: dialogue is a plugin, footnote is core.
    CHECK(vm.eval_string(
        "(do "
        "  (def rt \"" + std::string(VERSO_SOURCE_RUNTIME_DIR) + "\") "
        "  (assert (= :file ((os/stat (string rt \"/plugins/dialogue.janet\")) :mode))) "
        "  (assert (= :file ((os/stat (string rt \"/footnote.janet\")) :mode))) "
        "  (assert (nil? (os/stat (string rt \"/dialogue.janet\")))) "
        "  (assert (nil? (os/stat (string rt \"/plugins/footnote.janet\")))) "
        "  true)",
        "<module-paths>", &out, &err));
    CHECK(janet_truthy(out));

    CHECK(vm.eval_string(
        "(do "
        "  # 1. Verify exhaustive init.janet auto-export happened in isolated XDG_CONFIG_HOME\n"
        "  (def ipath (config/user-init-path)) "
        "  (assert (= :file ((os/stat ipath) :mode))) "
        "  (def itxt (slurp ipath)) "
        "  (each sec [\":theme/palette/base00\" \":ui/typography/font-sans\" \":ui/typography/font-mono\" \":ui/startup/dashboard-username\" \":ui/navigation/scroll-step\" "
        "             \":epub/font-path\" \":comic/disable-recolor\" \":search/wrap\" \":session/auto-restore\" \":yomitan/dict-dir\"] "
        "    (assert (string/find sec itxt))) "
        "  # 2. Verify Base16 :dark default, Sans+Mono+0px CSS & internal theme helpers\n"
        + janet_fixture("v04_theme_css.janet") +
        "  # theme/toggle/rotate were unbound commands and are now gone entirely.\n"
        "  (assert (nil? (get commands/registry \"theme/toggle\"))) "
        "  (assert (nil? (get commands/registry \"theme/rotate\"))) "
        "  # 3. Verify EPUB @font-face CSS generation\n"
        "  (set-opt :epub/font-path \"/tmp/CustomFont.ttf\") "
        "  (def ecss (config/build-epub-css)) "
        "  (assert (string/find \"@font-face\" ecss)) "
        "  (assert (string/find \"verso-epub-custom\" ecss)) "
        "  # 4. Verify REPL completion\n"
        "  (def comps (repl/complete \"doc/navig\")) "
        "  (assert (not (nil? (find |(= ($ :sym) \"doc/navigation/goto\") comps)))) "
        "  # 5. Verify unified *Log*\n"
        "  (log/clear) "
        "  (ui/notification/send :info \"Unified log line 1\") "
        "  (def ltxt (log/get-text)) "
        "  (assert (string/find \"[INFO] Unified log line 1\" ltxt)) "
        "  # 6. Verify KOReader analytics dwell filter (<5s ignored, >120s capped)\n"
        "  (assert (nil? (analytics/record-dwell \"hashA\" 1 3 \"TestBook\" 10 1700000000))) "
        "  (assert (= (analytics/record-dwell \"hashA\" 2 45 \"TestBook\" 10 1700000010) 45)) "
        "  (assert (= (analytics/record-dwell \"hashA\" 3 600 \"TestBook\" 10 1700000100) 120)) "
        "  (assert (not (empty? (analytics/book-eta \"hashA\" 2 10)))) "
        "  # 7. Yomitan dictionary import/lookup is covered in the streaming test below\n"
        "  #    (pure-Janet yomitan/import-zip was removed).\n"
        "  # 8. Verify dialogue span scanner & hooks & count prefixes\n"
        "  (def sp (dialogue/find-spans @[\"A\" \" \" \"“\" \"H\" \"i\" \"”\" \"!\"] (get-opt :dialogue/quote-pairs))) "
        "  (assert (= (length sp) 1)) "
        "  (assert (= (sp 0) [2 5])) "
        "  (var cmd-hits 0) "
        "  (defcmd test/inc \"Inc\" [] (++ cmd-hits)) "
        "  (bind-global \"X\" \"test/inc\") "
        "  (dispatch-key 0 \"1\") "
        "  (dispatch-key 0 \"2\") "
        "  (dispatch-key 0 \"X\") "
        "  (assert (= cmd-hits 12)) "
        "  # 9. Verify v0.3 defaults (monochrome base, compact spacing)\n"
        "  (assert (= (get-opt :ui/chrome/meta-style) :compact)) "
        "  (assert (= (get-opt :ui/chrome/overlay-width) 620)) "
        "  # 10. Verify completion frecency ranking boosts frequently used items\n"
        "  (def fitems @[{:id \"alpha\" :title \"item alpha\"} {:id \"beta\" :title \"item beta\"} {:id \"gamma\" :title \"item gamma\"}]) "
        "  (completion/record-usage \"unit-test\" \"gamma\") "
        "  (completion/record-usage \"unit-test\" \"gamma\") "
        "  (def ranked-empty (completion/rank-items \"unit-test\" \"\" fitems 10)) "
        "  (assert (= ((ranked-empty 0) :id) \"gamma\")) "
        "  (def ranked-q (completion/rank-items \"unit-test\" \"item\" fitems 10)) "
        "  (assert (= ((ranked-q 0) :id) \"gamma\")) "
        "  # 11. Verify key-hints labels stay minimal (<= 18 chars, no verbose descriptions)\n"
        "  (defn check-wk [tbl] "
        "    (eachp [k v] tbl "
        "      (when (string? k) "
        "        (def lbl (modes/short-label v)) "
        "        (assert (<= (length lbl) 18) (string \"Label too long: \" lbl)) "
        "        (assert (nil? (string/find \" — \" lbl)) (string \"Verbose desc in label: \" lbl)) "
        "        (when (or (table? v) (struct? v)) (check-wk v))))) "
        "  (check-wk leader-map) "
        "  # 12. Verify v0.3 fixes: unquoted fonts, colorized zoomable *Log*, env/rotating Welcome, K/J/g-k/Discord bindings, quiet search\n"
        "  (set-opt :ui/typography/font-sans \"Helix Mono\") "
        "  (set-opt :ui/typography/font-mono \"Helix Mono\") "
        "  (def fcss (config/build-theme-css)) "
        "  (assert (not (nil? (string/find \"\\\"Helix Mono\\\", sans-serif\" fcss)))) "
        "  (assert (not (nil? (string/find \"\\\"Helix Mono\\\", monospace\" fcss)))) "
        "  (assert (not (nil? (string/find \"--font-mono\" fcss)))) "
        "  (assert (nil? (string/find \".lr-\" fcss))) "
        "  (log/clear) "
        "  (log/append :ok \"colorized ok line\") "
        "  (log/append :error \"colorized error line\") "
        "  (def ltxt (log/get-text)) "
        "  (assert (not (nil? (string/find \"[OK]\" ltxt)))) "
        "  (assert (not (nil? (string/find \"colorized error line\" ltxt)))) "
        "  (def lbid (log/buffer-id)) "
        "  (assert (mode/active? lbid :log-mode)) "
        "  (assert (nil? (get (get-in modes/registry [:log-mode :keymap]) \"+\"))) "
        "  (set-opt :ui/startup/dashboard-username \"\") "
        "  (set-opt :ui/startup/dashboard-accent-color \"\") "
        "  (os/setenv \"USER\" \"env_reader_42\") "
        "  (assert (= (welcome/resolve-username) \"env_reader_42\")) "
        "  (var prev-slot nil) "
        "  (for _ 0 8 "
        "    (welcome/pick-next-accent) "
        "    (when prev-slot (assert (not= welcome/last-accent-slot prev-slot))) "
        "    (set prev-slot welcome/last-accent-slot)) "
        "  (assert (= (get-in modes/registry [:pdf-mode :keymap \"K\"]) \"doc/prev-page\")) "
        "  (assert (= (get-in modes/registry [:pdf-mode :keymap \"J\"]) \"doc/next-page\")) "
        "  (assert (= (get-in modes/registry [:pdf-mode :keymap \"g\" \"k\"]) \"smart/peek-or-lookup\")) "
        "  (assert (= (get-in leader-map [\"t\" \"D\"]) \"discord/toggle\")) "
        "  (assert (= (get-in leader-map [\"s\" \"p\"]) \"footnote/peek-at-point\")) "
        "  (assert (function? commands/open-path)) "
        "  (assert (function? commands/file-browser)) "
        "  (def sdoc (doc/lifecycle/open \"" + std::string(VERSO_FIXTURES_DIR) + "/sample.pdf\")) "
        "  (log/clear) "
        "  (put completion/search-state sdoc @{:query \"Sample\" :hits @[@{:page 1 :bbox [10 10 80 24] :snippet \"Sample\"} @{:page 2 :bbox [10 10 80 24] :snippet \"Sample\"}] :idx 0}) "
        "  (assert (= ((completion/search-status-for-buf sdoc) :current) 1)) "
        "  (assert (= ((completion/search-status-for-buf sdoc) :total) 2)) "
        "  (completion/jump-to-search-hit sdoc 1) "
        "  (assert (= ((completion/search-status-for-buf sdoc) :current) 2)) "
        "  (assert (nil? (string/find \"Match [\" (log/get-text)))) "
        "  (completion/clear-search-quiet sdoc) "
        "  (assert (nil? (completion/search-status-for-buf sdoc))) "
        "  (assert (= (get-opt :library/path) \"~/docs/books/kindle\")) "
        "  (assert (cfunction? doc/magnifier/set)) "
        "  (assert (cfunction? doc/magnifier/active?)) "
        "  (assert (cfunction? doc/magnifier/opts-set)) "
        "  # calibre/group-by-series & format-book-title were removed; raw metadata\n"
        "  # ingestion is still asserted immediately below.\n"
        "  # 14. v0.4 log/repl refinements\n"
        "  (var cal-res nil) "
        "  (calibre/load-library \"" + std::string(VERSO_FIXTURES_DIR) + "/Calibre_Mock\" (fn [books err] (set cal-res [books err]))) "
        "  (assert (nil? (cal-res 1))) "
        "  (assert (= (length (cal-res 0)) 1)) "
        "  (def cb ((cal-res 0) 0)) "
        "  (assert (= (cb :title) \"Mock Calibre SICP\")) "
        "  (assert (= (cb :series) \"MIT Classics\")) "
        "  (assert (= (cb :format) \"pdf\")) "
        "  (assert (not (empty? (cb :thumb-path)))) "
        "  (assert (nil? (get (get-in modes/registry [:log-mode :keymap]) \"c\"))) "
        "  (assert (= (get-opt :repl/welcome-message) \"REPL ready.\")) "
        "  # 15. v0.4 command-surface trim, key policy & jargon-free names\n"
        + janet_fixture("v04_command_surface.janet") +
        "  # Key policy lives in Janet hooks; C++ only normalizes keys.\n"
        "  (assert (function? input/handle)) "
        "  (assert (function? input/overlay-handler)) "
        "  (assert (get modes/registry :insert-mode)) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"/\"]))) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"n\"]))) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"N\"]))) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"ESC\"]))) "
        "  (assert (function? (get-in modes/registry [:log-mode :keymap \"C-g\"]))) "
        "  (assert (table? leader-map)) "
        "  (assert (function? command-prompt)) "
        "  true)",
        "<verso-runtime-test>", &out, &err));
    if (!janet_truthy(out)) {
        std::fprintf(stderr, "Janet runtime test failed: %s\n", err.c_str());
    }
    CHECK(janet_truthy(out));
    CHECK(std::filesystem::exists(tmp_dir / "cfg" / "verso" / "init.janet"));

    // Verify parse_page_layer_ops parses [:label ...] hint badges with colors & border
    CHECK(vm.eval_string(
        "@[[:label 1 12.0 34.0 \"ab\" \"#121212\" 10.5 \"#00afaf\" \"#ffffff\"]]",
        "<label-ops>", &out, &err));
    auto parsed_ops = lr::parse_page_layer_ops(out);
    CHECK(parsed_ops.size() == 1);
    CHECK(parsed_ops[0].kind == lr::PageLayerOp::Kind::Text);
    CHECK(parsed_ops[0].page == 1);
    CHECK(parsed_ops[0].text == "ab");
    CHECK(parsed_ops[0].has_bg == true);

    std::cout << "[PASS] verso Janet runtime (v0.4 command trim, module paths, key hooks, jargon-free names, frecency, CSS, Yomitan, analytics, modes)\n";
}

void test_streaming_http_and_yomitan_auto_download(const std::filesystem::path &tmp_dir) {
    // Read yomitan_sample.zip bytes so loopback HTTP server streams it twice
    std::string yom_zip_path = std::string(VERSO_FIXTURES_DIR) + "/yomitan_sample.zip";
    std::ifstream ifs(yom_zip_path, std::ios::binary);
    CHECK(ifs.is_open());
    std::string zip_bytes((std::istreambuf_iterator<char>(ifs)), std::istreambuf_iterator<char>());
    CHECK(!zip_bytes.empty());

    LoopbackHttpServer http_srv(zip_bytes, "application/zip", 2);
    ScopedEnv no_auto_download("VERSO_NO_AUTO_DOWNLOAD");

    auto &vm = lr::JanetVm::instance();
    std::string err;
    std::string stream_dest = (tmp_dir / "streamed_dict.zip").string();
    std::string url_direct = "http://127.0.0.1:" + std::to_string(http_srv.port()) + "/stream.zip";
    std::string url_auto = "http://127.0.0.1:" + std::to_string(http_srv.port()) + "/auto_yomitan.zip";

    // 1. Test http/request/send :output-path + yomitan/dict/import
    async_janet_check(vm, err,
        "(var stream-res nil)\n"
        "(http/request/send {:method :get :url \"" + url_direct + "\" :output-path \"" + stream_dest + "\" "
        "  :on-done (fn [r] (yomitan/dict/import (r :path) (fn [imp ierr] (set stream-res [r imp ierr]))))})\n"
        "true",
        "<stream-http>", "stream-res",
        "(do "
        "  (def [r imp ierr] stream-res) "
        "  (assert (nil? ierr)) "
        "  (assert (= (r :status) 200)) "
        "  (assert (= (r :path) \"" + stream_dest + "\")) "
        "  (assert (> (r :bytes) 100)) "
        "  (assert (= (imp :terms) 5)) "
        "  (assert (= (imp :meta) 1)) "
        "  true)",
        "<stream-verify>", 8000);
    CHECK(std::filesystem::exists(stream_dest));

    // 2. Test yomitan/ensure-default-dicts forced download + second-run skip
    std::string yom_dir = (tmp_dir / "data" / "verso" / "yomitan").string();
    async_janet_check(vm, err,
        "(var auto-res nil)\n"
        "(set-opt :yomitan/dict-dir \"" + yom_dir + "\")\n"
        "(set-opt :yomitan/default-dicts @[{:id \"mock-auto\" :name \"Mock Dict\" :filename \"mock_auto.zip\" :url \"" + url_auto + "\"}])\n"
        "(yomitan/ensure-default-dicts true (fn [res] (set auto-res res)))\n"
        "true",
        "<auto-dl>", "auto-res",
        "(do "
        "  (assert (= (length auto-res) 1)) "
        "  (assert (= ((auto-res 0) :terms) 5)) "
        "  (assert (> (length (yomitan/lookup \"食べて\")) 0)) "
        "  (assert (> (length (yomitan/lookup \"computer\")) 0)) "
        "  (os/setenv \"VERSO_NO_AUTO_DOWNLOAD\" nil) "
        "  (set-opt :yomitan/auto-download true) "
        "  (def second (yomitan/ensure-default-dicts false)) "
        "  (assert (= (length second) 0)) "
        "  true)",
        "<auto-verify>", 8000);

    std::cout << "[PASS] streaming http :output-path, off-thread yomitan/dict/import, and ensure-default-dicts\n";
}

void test_discord_rpc_mock(const std::filesystem::path &tmp_dir) {
    std::string sock_path = (tmp_dir / "discord-ipc-mock").string();
    ::unlink(sock_path.c_str());

    int srv = ::socket(AF_UNIX, SOCK_STREAM, 0);
    CHECK(srv >= 0);
    sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    CHECK(sock_path.size() < sizeof(addr.sun_path));
    std::strncpy(addr.sun_path, sock_path.c_str(), sizeof(addr.sun_path) - 1);
    CHECK(::bind(srv, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0);
    CHECK(::listen(srv, 4) == 0);

    // Heap-owned so a detached server thread never references dead stack frame.
    struct DiscordCapture { std::string handshake, set, clear; };
    auto cap = std::make_shared<DiscordCapture>();
    ScopedThread srv_thr(std::thread([cap, srv]() {
        int cli = ::accept(srv, nullptr, nullptr);
        if (cli < 0) return;

        auto read_frame = [&](uint32_t &op, std::string &body) -> bool {
            uint32_t hdr[2] = {0, 0};
            ssize_t r = ::recv(cli, hdr, sizeof(hdr), MSG_WAITALL);
            if (r != static_cast<ssize_t>(sizeof(hdr))) return false;
            op = hdr[0];
            uint32_t len = hdr[1];
            body.assign(len, '\0');
            if (len > 0) {
                ssize_t rb = ::recv(cli, body.data(), len, MSG_WAITALL);
                if (rb != static_cast<ssize_t>(len)) return false;
            }
            return true;
        };
        auto send_frame = [&](uint32_t op, const std::string &body) {
            uint32_t hdr[2] = {op, static_cast<uint32_t>(body.size())};
            (void)::send(cli, hdr, sizeof(hdr), MSG_NOSIGNAL);
            if (!body.empty()) (void)::send(cli, body.data(), body.size(), MSG_NOSIGNAL);
        };

        uint32_t op = 0;
        if (read_frame(op, cap->handshake) && op == 0) {
            send_frame(1, R"({"cmd":"DISPATCH","evt":"READY","data":{"v":1}})");
        }
        if (read_frame(op, cap->set) && op == 1) {
            send_frame(1, R"({"cmd":"SET_ACTIVITY","data":{},"evt":null})");
        }
        if (read_frame(op, cap->clear) && op == 1) {
            send_frame(1, R"({"cmd":"SET_ACTIVITY","data":null,"evt":null})");
        }
        ::close(cli);
        ::close(srv);
    }));

    auto &vm = lr::JanetVm::instance();
    std::string err;

    async_janet_check(vm, err,
        "(var drpc-conn nil)\n"
        "(discord/session/connect \"123456789\" \"" + sock_path + "\" (fn [ok e] (set drpc-conn [ok e])))\n"
        "true",
        "<drpc-conn>", "drpc-conn",
        "(do (assert (drpc-conn 0)) (assert ((discord/session/status) :connected)) true)",
        "<drpc-conn-chk>", 5000);

    async_janet_check(vm, err,
        "(var drpc-act nil)\n"
        "(discord/activity/set {:details \"Reading SICP\" :state \"Chapter 1 · Page 4 / 10\" :large-image \"verso\"} (fn [ok e] (set drpc-act [ok e])))\n"
        "true",
        "<drpc-act>", "drpc-act",
        "(assert (drpc-act 0)) true",
        "<drpc-act-chk>", 5000);

    async_janet_check(vm, err,
        "(var drpc-clr nil)\n"
        "(discord/activity/clear (fn [ok e] (set drpc-clr [ok e])))\n"
        "true",
        "<drpc-clr>", "drpc-clr",
        "(do (assert (drpc-clr 0)) (discord/session/disconnect) (assert (not ((discord/session/status) :connected))) true)",
        "<drpc-clr-chk>", 5000);

    srv_thr.join();
    ::unlink(sock_path.c_str());

    CHECK(cap->handshake.find("123456789") != std::string::npos);
    CHECK(cap->set.find("SET_ACTIVITY") != std::string::npos);
    CHECK(cap->set.find("Reading SICP") != std::string::npos);
    CHECK(cap->clear.find("SET_ACTIVITY") != std::string::npos);
    CHECK(cap->clear.find("\"activity\"") == std::string::npos);

    std::cout << "[PASS] Discord RPC IPC mock handshake, SET_ACTIVITY, clear, disconnect\n";
}

void test_audio_proc_and_tts() {
    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;
    std::string wav_path = std::string(VERSO_FIXTURES_DIR) + "/silent_1s.wav";

    // 1. Test miniaudio engine via audio/* cfuns
    CHECK(vm.eval_string(
        "(var audio-ended false)\n"
        "(assert (audio/playback/load \"" + wav_path + "\" {:on-end (fn [] (set audio-ended true))}))\n"
        "(assert (>= (audio/playback/duration) 990))\n"
        "(assert (<= (audio/playback/duration) 1010))\n"
        "(assert (audio/seek 500))\n"
        "(def pm (audio/playback/position))\n"
        "(assert (and (>= pm 490) (<= pm 510)))\n"
        "(assert (audio/speed/set 1.5))\n"
        "(def st1 (audio/playback/state))\n"
        "(assert (= (st1 :speed) 1.5))\n"
        "(assert (audio/speed/set 5.0))\n"
        "(assert (= ((audio/playback/state) :speed) 3.0))\n"
        "(assert (audio/speed/set 0.1))\n"
        "(assert (= ((audio/playback/state) :speed) 0.5))\n"
        "(assert (audio/speed/set 1.0))\n"
        "(assert (audio/playback/play))\n"
        "(assert (= ((audio/playback/state) :status) :playing))\n"
        "(assert (audio/playback/pause))\n"
        "(assert (= ((audio/playback/state) :status) :paused))\n"
        "(assert (audio/playback/stop))\n"
        "(assert (= ((audio/playback/state) :status) :stopped))\n"
        "(assert (= (audio/playback/position) 0))\n"
        "true",
        "<audio-test>", &out, &err));
    CHECK(janet_truthy(out));

    // 2. Test proc/lines/spawn JSONL streaming + exit code
    async_janet_check(vm, err,
        "(var proc-lines @[])\n"
        "(var proc-done nil)\n"
        "(def pid (proc/lines/spawn [\"/bin/sh\" \"-c\" \"printf '{\\\"type\\\":\\\"progress\\\",\\\"fraction\\\":0.5}\\n{\\\"type\\\":\\\"done\\\"}\\n'\"]\n"
        "  {:on-line (fn [l] (array/push proc-lines l))\n"
        "   :on-done (fn [rc se] (set proc-done [rc se]))}))\n"
        "(assert (number? pid))\n"
        "true",
        "<proc-spawn>", "proc-done",
        "(do\n"
        "  (assert (= (proc-done 0) 0))\n"
        "  (assert (= (length proc-lines) 2))\n"
        "  (assert (= ((json/value/decode (proc-lines 0)) :fraction) 0.5))\n"
        "  (assert (= ((json/value/decode (proc-lines 1)) :type) \"done\"))\n"
        "  true)",
        "<proc-verify>", 5000);

    // 3. Test TTS schema, options, word binary search & SPC a short labels
    CHECK(vm.eval_string(
        "(do\n"
        "  (assert (= (get-opt :tts/engine) :pocket))\n"
        "  (assert (= (get-opt :tts/attribution-mode) :llm))\n"
        "  (assert (= (get-opt :tts/narrator-voice) \"alba\"))\n"
        "  (assert (= (get-opt :tts/default-speed) 1.0))\n"
        "  (def tbls (map |($ :name) (db/sql/query \"SELECT name FROM sqlite_master WHERE type='table' AND name LIKE 'tts_%';\")))\n"
        "  (assert (not (nil? (find |(= $ \"tts_cast\") tbls))))\n"
        "  (assert (not (nil? (find |(= $ \"tts_chapters\") tbls))))\n"
        "  (assert (not (nil? (find |(= $ \"tts_words\") tbls))))\n"
        "  (def sample-words @[{:seq 0 :start_ms 0 :end_ms 200 :speaker \"Narrator\" :page 1 :bboxes [[0 0 10 10]]}\n"
        "                      {:seq 1 :start_ms 250 :end_ms 500 :speaker \"Alice\" :page 1 :bboxes [[12 0 30 10]]}])\n"
        "  (assert (= ((tts/find-word-at-ms sample-words 100) :seq) 0))\n"
        "  (assert (nil? (tts/find-word-at-ms sample-words 220)))\n"
        "  (assert (= ((tts/find-word-at-ms sample-words 300) :speaker) \"Alice\"))\n"
        "  (def audio-map (get leader-map \"a\"))\n"
        "  (assert (table? audio-map))\n"
        "  (eachp [k v] audio-map\n"
        "    (when (string? k)\n"
        "      (assert (<= (length (modes/short-label v)) 18))))\n"
        "  true)",
        "<tts-meta>", &out, &err));
    CHECK(janet_truthy(out));

    std::cout << "[PASS] miniaudio engine (load/seek/speed/state), proc/lines/spawn JSONL & TTS runtime\n";
}

// Janet resolves `def` globals (including registered cfuns) at compile time and
// inlines their values. The five defcmds under test are compiled by vm.load_runtime(),
// so the frame/portal/overlay primitives they call must be swapped out for mocks
// BEFORE the runtime is loaded. The mocks are inert only while test/mock-active is
// false: in that state they delegate to the ORIGINAL cfuns captured below, so
// every other test keeps its real frame/pane/overlay/portal behavior.
void install_defcmd_mocks() {
    auto &vm = lr::JanetVm::instance();
    Janet out = janet_wrap_nil();
    std::string err;
    // Each form must be top-level: def/var inside a (do ...) compile as locals,
    // not globals, and would not be visible to the runtime modules below.
    CHECK(vm.eval_string(
        "(var test/mock-active false)\n"
        "(var test/bid nil)\n"
        "(var test/dh nil)\n"
        "(var test/fake-fid 1)\n"
        "(var test/fake-pid 1)\n"
        "(var test/overlay-select nil)\n"
        "(var test/overlay-opts nil)\n"
        "(var test/portal-path nil)\n"
        "(var test/popover-opts nil)\n"
        // Capture the real cfuns before overwriting the env bindings.
        "(def mock-env (curenv))\n"
        "(def test/real-frame-current (get (get mock-env 'frame/window/current) :value))\n"
        "(def test/real-focus-pane (get (get mock-env 'frame/focus/pane) :value))\n"
        "(def test/real-pane-buffer (get (get mock-env 'pane/buffer/get) :value))\n"
        "(def test/real-overlay-open (get (get mock-env 'overlay/session/open) :value))\n"
        "(def test/real-portal-open (get (get mock-env 'portal/file/open) :value))\n"
        "(def test/real-popover-show (get (get mock-env 'ui/popover/show) :value))\n"
        // While inactive, fall back to the captured real cfun instead of
        // returning nil: earlier tests must still see real frames/overlays.
        "(defn test/mock-frame-current [] "
        "  (if test/mock-active test/fake-fid (test/real-frame-current))) "
        "(defn test/mock-focus-pane [fid] "
        "  (if test/mock-active test/fake-pid (test/real-focus-pane fid))) "
        "(defn test/mock-pane-buffer [pid] "
        "  (if test/mock-active test/bid (test/real-pane-buffer pid))) "
        // Remember the opts so command tests can assert :mode / :items even
        // though the headless mock cannot render an actual overlay.
        "(defn test/mock-overlay-open [opts] "
        "  (if test/mock-active "
        "    (do (set test/overlay-opts opts) "
        "        (when-let [f (get opts :on-select)] (f test/overlay-select)) true) "
        "    (test/real-overlay-open opts))) "
        "(defn test/mock-portal-open [opts cb] "
        "  (if test/mock-active "
        "    (do (cb @[test/portal-path]) true) "
        "    (test/real-portal-open opts cb))) "
        // Yomitan's render-yomitan-popover calls ui/popover/show; record the
        // opts so lookup wrappers can be asserted without a live GTK frame.
        "(defn test/mock-popover-show [buf-id bbox opts] "
        "  (if test/mock-active "
        "    (do (set test/popover-opts opts) true) "
        "    (test/real-popover-show buf-id bbox opts)))\n"
        "(put mock-env 'frame/window/current @{:value test/mock-frame-current})\n"
        "(put mock-env 'frame/focus/pane @{:value test/mock-focus-pane})\n"
        "(put mock-env 'pane/buffer/get @{:value test/mock-pane-buffer})\n"
        "(put mock-env 'overlay/session/open @{:value test/mock-overlay-open})\n"
        "(put mock-env 'portal/file/open @{:value test/mock-portal-open})\n"
        "(put mock-env 'ui/popover/show @{:value test/mock-popover-show})\n"
        "true",
        "<install-defcmd-mocks>", &out, &err));
    CHECK(janet_truthy(out));
}

// The seek commands move by a fixed +/-10 s, so the fixture's 1 s WAV cannot
// show a cursor change. Generate a long silent PCM WAV instead; miniaudio runs
// on the null backend in tests, so no audio device is involved.
void write_silence_wav(const std::string &path, int seconds) {
    constexpr uint32_t rate = 16000;
    const uint32_t data_bytes = rate * static_cast<uint32_t>(seconds) * 2;
    std::ofstream ofs(path, std::ios::binary | std::ios::trunc);
    CHECK(ofs.is_open());
    auto put16 = [&](uint16_t v) {
        ofs.put(static_cast<char>(v & 0xff));
        ofs.put(static_cast<char>((v >> 8) & 0xff));
    };
    auto put32 = [&](uint32_t v) {
        for (int i = 0; i < 4; ++i) ofs.put(static_cast<char>((v >> (8 * i)) & 0xff));
    };
    ofs.write("RIFF", 4);
    put32(36 + data_bytes);
    ofs.write("WAVE", 4);
    ofs.write("fmt ", 4);
    put32(16);
    put16(1); // PCM
    put16(1); // mono
    put32(rate);
    put32(rate * 2);
    put16(2);
    put16(16);
    ofs.write("data", 4);
    put32(data_bytes);
    std::vector<char> silence(data_bytes, 0);
    ofs.write(silence.data(), static_cast<std::streamsize>(silence.size()));
    ofs.close();
    CHECK(std::filesystem::file_size(path) == 44 + data_bytes);
}

// Permanent behavioral coverage for the five defcmds that previously appeared
// only in the IPC e2e skip list: tts/bake-book, tts/clear, tts/export,
// tts/recast and yomitan/import-file. Everything is driven through
// (commands/run "<name>") with Janet-visible assertions on the real SQLite
// tables / exported files, exactly as the requirement enumerates.
void test_defcmd_behavior(const std::filesystem::path &tmp_dir) {
    auto &vm = lr::JanetVm::instance();
    std::string err;
    Janet out = janet_wrap_nil();

    const std::string fixture_dir = VERSO_FIXTURES_DIR;
    const std::string pdf = fixture_dir + "/sample.pdf";
    const std::string zip = fixture_dir + "/yomitan_sample.zip";
    const std::string baker = (tmp_dir / "mock_baker.py").string();
    const std::string audio_dir = (tmp_dir / "tts_audio").string();
    const std::string export_dir = (tmp_dir / "tts_export").string();
    const std::string cast_json = (tmp_dir / "recast_cast.json").string();
    const std::string hash_map = (tmp_dir / "tts_hash_map.json").string();
    const std::string recast_argv = (tmp_dir / "recast_argv.json").string();
    const std::string subcmd_argv = (tmp_dir / "tts_subcmd_argv.jsonl").string();
    const std::string long_wav = (tmp_dir / "tts_long_silence.wav").string();
    const std::string second_pdf = fixture_dir + "/ocr_sample.pdf";

    // Record the env vars before overriding so a mid-test CHECK throw restores
    // the originals. The child Python baker inherits them.
    ScopedEnv fixtures_env("VERSO_FIXTURES_DIR");
    ScopedEnv export_env("VERSO_TTS_EXPORT_DIR");
    ScopedEnv cast_env("VERSO_TTS_CAST_JSON");
    ScopedEnv hash_map_env("VERSO_TTS_HASH_MAP");
    ScopedEnv recast_argv_env("VERSO_TTS_RECAST_ARGV");
    ScopedEnv subcmd_argv_env("VERSO_TTS_ARGV_LOG");
    ::setenv("VERSO_FIXTURES_DIR", fixture_dir.c_str(), 1);
    ::setenv("VERSO_TTS_EXPORT_DIR", export_dir.c_str(), 1);
    ::setenv("VERSO_TTS_CAST_JSON", cast_json.c_str(), 1);
    ::setenv("VERSO_TTS_HASH_MAP", hash_map.c_str(), 1);
    ::setenv("VERSO_TTS_RECAST_ARGV", recast_argv.c_str(), 1);
    ::setenv("VERSO_TTS_ARGV_LOG", subcmd_argv.c_str(), 1);

    // util/doc-hash is the product's identity hash (xxh3 of
    // resolved-path\0size\0mtime, the same function storage/doc-hash uses).
    // Import it into the root env so the mock's path->hash map is generated by
    // that exact function rather than a reimplementation.
    eval_ok(vm, "(import util :prefix \"\")", "<import-util>", err);

    // One mock baker covers manifest-mode baking plus the four CLI subcommands
    // used by the defcmds (clear / export / recast). It is the same shape as the
    // mock baker in test_ipc_e2e.sh, adapted for the headless unit-test VM.
    {
        std::ofstream ofs(baker);
        CHECK(ofs.is_open());
        ofs << R"PY(#!/usr/bin/env python3
import json, os, shutil, sqlite3, sys
from pathlib import Path

args = sys.argv[1:]
fixtures = os.environ.get("VERSO_FIXTURES_DIR", "")
db = None
if "--database" in args:
    db = args[args.index("--database") + 1]

def emit(obj):
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()

if "--manifest" in args:
    manifest = Path(args[args.index("--manifest") + 1])
    out_dir = Path(args[args.index("--output-dir") + 1])
    out_dir.mkdir(parents=True, exist_ok=True)
    m = json.loads(manifest.read_text(encoding="utf-8"))
    ch = int(m["chapter_idx"])
    audio = out_dir / ("ch_%d.wav" % ch)
    shutil.copyfile(os.path.join(fixtures, "silent_1s.wav"), str(audio))
    words = []
    for i, w in enumerate(m["words"][:5]):
        words.append({
            "start_ms": i * 180,
            "end_ms": (i + 1) * 180,
            "page": w["page"],
            "word_idx": w["idx"],
            "speaker": "Alice" if i > 0 else "Narrator",
            "bboxes": w["bboxes"],
        })
    aligned = {
        "doc_hash": m["doc_hash"],
        "chapter_idx": ch,
        "audio_path": str(audio),
        "duration_ms": 1000,
        "engine": m["config"]["engine"],
        "cast": [
            {"speaker": "Narrator", "aliases": [], "voice_id": "alba", "speed": 1.0, "color_hex": "#5fafff", "locked": False},
            {"speaker": "Alice", "aliases": ["Ali"], "voice_id": "fantine", "speed": 1.0, "color_hex": "#00afaf", "locked": False},
        ],
        "words": words,
    }
    ap = out_dir / ("ch_%d.aligned.json" % ch)
    ap.write_text(json.dumps(aligned), encoding="utf-8")
    emit({"type": "done", "audio_path": str(audio), "aligned_path": str(ap),
          "duration_ms": 1000, "cast": aligned["cast"]})
    sys.exit(0)

cmd = args[0] if args else ""

# Append every CLI invocation so command tests can assert the exact argv the
# defcmd constructed (not just a marker echoed by this mock).
jsonl_log = os.environ.get("VERSO_TTS_ARGV_LOG", "")
if jsonl_log:
    with open(jsonl_log, "a", encoding="utf-8") as f:
        f.write(json.dumps(args) + "\n")

# tts/run-baker-sub logs each raw stdout line as "[TTS] <line>". Emit a
# distinctive plain-text marker for the log-only subcommands.
if cmd in ("inspect", "status", "library", "doctor", "voices"):
    sys.stdout.write("MOCK_SUBCMD_MARKER " + cmd + "\n")
    sys.stdout.flush()
    sys.exit(0)

if cmd == "clear":
    if db:
        # Scope the delete to the document named in argv. The hash lookup uses
        # the product's own util/doc-hash (written to VERSO_TTS_HASH_MAP by the
        # test), so a regression that wipes EVERY book would leave seeded rows
        # of a second document intact and fail the test.
        path = args[1] if len(args) > 1 else ""
        hm_path = os.environ.get("VERSO_TTS_HASH_MAP", "")
        doc_hash = ""
        if hm_path and os.path.isfile(hm_path):
            try:
                doc_hash = json.loads(Path(hm_path).read_text(encoding="utf-8")).get(path, "")
            except Exception:
                doc_hash = ""
        if not doc_hash:
            emit({"type": "error", "msg": "no doc hash mapped for path: " + path})
            sys.exit(1)
        con = sqlite3.connect(db)
        con.execute("DELETE FROM tts_chapters WHERE doc_hash = ?", (doc_hash,))
        con.execute("DELETE FROM tts_words WHERE doc_hash = ?", (doc_hash,))
        con.commit()
        con.close()
    emit({"type": "done", "cleared": True})
    sys.exit(0)

if cmd == "export":
    dest = Path(args[2])
    dest.mkdir(parents=True, exist_ok=True)
    out = dest / "00 - Baked Chapter.flac"
    shutil.copyfile(os.path.join(fixtures, "silent_1s.wav"), str(out))
    emit({"type": "done", "file": str(out)})
    sys.exit(0)

if cmd == "recast":
    # Record the exact argv the command sent us so the test can assert the
    # document path, --chapters index, --voice and --database were propagated
    # (rather than trusting a cast derived from the same row the test seeded).
    argv_log = os.environ.get("VERSO_TTS_RECAST_ARGV", "")
    if argv_log:
        Path(argv_log).write_text(json.dumps(args), encoding="utf-8")
    voice = args[args.index("--voice") + 1] if "--voice" in args else ""
    hm_path = os.environ.get("VERSO_TTS_HASH_MAP", "")
    doc_hash = ""
    if hm_path and os.path.isfile(hm_path):
        try:
            path = args[1] if len(args) > 1 else ""
            doc_hash = json.loads(Path(hm_path).read_text(encoding="utf-8")).get(path, "")
        except Exception:
            doc_hash = ""
    cast_rows = []
    if db:
        try:
            con = sqlite3.connect(db)
            if doc_hash:
                cast_rows = [{"speaker": r[0], "voice_id": r[1]}
                             for r in con.execute("SELECT speaker, voice_id FROM tts_cast WHERE doc_hash = ?", (doc_hash,))]
            else:
                cast_rows = [{"speaker": r[0], "voice_id": r[1]}
                             for r in con.execute("SELECT speaker, voice_id FROM tts_cast")]
            con.close()
        except Exception:
            pass
    payload = {"voice": voice, "cast": cast_rows}
    Path(os.environ["VERSO_TTS_CAST_JSON"]).write_text(json.dumps(payload), encoding="utf-8")
    emit({"type": "done", "cast": payload})
    sys.exit(0)

emit({"type": "done"})
)PY";
    }
    CHECK(::chmod(baker.c_str(), 0755) == 0);

    const std::string db_path = lr::Database::instance().current_path().string();

    // Activate the mocks and open a real document buffer that tts/current-chapter-idx,
    // tts/doc-file-path and tts/chapter-ranges all read through cur-buf.
    eval_ok(vm,
        "(do "
        "  (set test/mock-active true) "
        "  (set test/bid (doc/lifecycle/open \"" + pdf + "\")) "
        "  (set test/dh (storage/doc-hash test/bid)) "
        "  (set-opt :tts/baker-cmd \"" + baker + "\") "
        "  (set-opt :tts/audio-dir \"" + audio_dir + "\") "
        "  (set-opt :tts/db-path \"" + db_path + "\") "
        "  true)",
        "<defcmd-setup>", err);

    // tts/state :bake-proc-id is cleared by proc/lines/spawn's :on-done; waiting
    // for it prevents a later command from being skipped as "already running".
    auto wait_baker_idle = [&]() {
        pump_until([&]() {
            Janet o = janet_wrap_nil();
            std::string e;
            bool ok = vm.eval_string("(nil? (tts/state :bake-proc-id))", "<baker-idle>", &o, &e, false);
            return ok && janet_truthy(o);
        }, 15000);
    };
    auto chapters_for_hash = [&](int expected) {
        pump_until([&]() {
            Janet o = janet_wrap_nil();
            std::string e;
            bool ok = vm.eval_string(
                "(= (length (db/sql/query \"SELECT chapter_idx FROM tts_chapters WHERE doc_hash=?1;\" @[test/dh])) "
                + std::to_string(expected) + ")",
                "<chapter-poll>", &o, &e, false);
            return ok && janet_truthy(o);
        }, 15000);
    };

    // 1. tts/bake-book: run via commands/run, poll, assert chapters > 0 and
    //    that every baked chapter row carries a non-empty audio_path.
    wait_baker_idle();
    eval_ok(vm, "(commands/run \"tts/bake-book\")", "<bake-book>", err);
    pump_until([&]() {
        Janet o = janet_wrap_nil();
        std::string e;
        bool ok = vm.eval_string(
            "(> (length (db/sql/query \"SELECT chapter_idx FROM tts_chapters WHERE doc_hash=?1;\" @[test/dh])) 0)",
            "<bake-poll>", &o, &e, false);
        return ok && janet_truthy(o);
    }, 15000);
    eval_ok(vm,
        "(do "
        "  (assert (> (((db/sql/query \"SELECT count(*) AS cnt FROM tts_chapters WHERE doc_hash=?1;\" @[test/dh]) 0) :cnt) 0)) "
        "  (def rows (db/sql/query \"SELECT chapter_idx, audio_path FROM tts_chapters WHERE doc_hash=?1 ORDER BY chapter_idx;\" @[test/dh])) "
        "  (assert (> (length rows) 0)) "
        "  (each r rows (assert (not (empty? (or (r :audio_path) \"\"))))) "
        "  true)",
        "<bake-book-verify>", err);

    // 3. tts/export: select the temp export dir through the mocked overlay,
    //    then assert a non-empty exported file was produced by the baker.
    wait_baker_idle();
    eval_ok(vm,
        "(do (set test/overlay-select \"" + export_dir + "\") "
        "    (commands/run \"tts/export\") true)",
        "<export>", err);
    pump_until([&]() {
        if (!std::filesystem::exists(export_dir)) return false;
        std::error_code ec;
        for (const auto &e : std::filesystem::directory_iterator(export_dir, ec)) {
            if (e.is_regular_file() && e.file_size() > 0) return true;
        }
        return false;
    }, 15000);
    {
        bool saw_file = false;
        std::error_code ec;
        for (const auto &e : std::filesystem::directory_iterator(export_dir, ec)) {
            if (e.is_regular_file()) {
                CHECK(e.file_size() > 0);
                saw_file = true;
            }
        }
        CHECK(saw_file);
    }

    // Seed a SECOND document's rows before tts/clear. Its path->hash mapping
    // is produced by the product's own util/doc-hash (the same function
    // storage/doc-hash uses for test/dh), so the mock can resolve the argv path
    // to a doc_hash and scope its DELETE to the current book only.
    eval_ok(vm,
        "(do "
        "  (def other-hash (util/doc-hash \"" + second_pdf + "\")) "
        "  (spit \"" + hash_map + "\" "
        "    (json/value/encode @{(get (doc/state/info test/bid) :path) test/dh "
        "                         \"" + second_pdf + "\" other-hash})) "
        "  (db/sql/exec \"INSERT OR REPLACE INTO tts_chapters "
        "     (doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine, updated_at) "
        "     VALUES (?1, 99, 'Other Book', 1, 1, '/tmp/other.wav', 1000, 'pocket', 0);\" @[other-hash]) "
        "  (db/sql/exec \"INSERT OR REPLACE INTO tts_words "
        "     (doc_hash, chapter_idx, seq, start_ms, end_ms, page, word_idx, speaker, bboxes_json) "
        "     VALUES (?1, 99, 0, 0, 200, 1, 0, 'Narrator', '[]');\" @[other-hash]) "
        "  (db/sql/exec \"INSERT OR REPLACE INTO tts_cast "
        "     (doc_hash, speaker, aliases_json, voice_id, speed, color_hex, locked) "
        "     VALUES (?1, 'OtherSpeaker', '[]', 'other-doc-voice', 1.0, '#0000ff', 0);\" @[other-hash]) "
        "  true)",
        "<clear-scope-setup>", err);

    // 2. tts/clear: after the bake above confirmed chapters > 0, select "yes"
    //    through the mocked confirmation overlay and assert chapters == 0.
    wait_baker_idle();
    eval_ok(vm,
        "(do (assert (> (length (db/sql/query \"SELECT chapter_idx FROM tts_chapters WHERE doc_hash=?1;\" @[test/dh])) 0)) "
        "    (set test/overlay-select \"yes\") "
        "    (commands/run \"tts/clear\") true)",
        "<clear>", err);
    chapters_for_hash(0);
    eval_ok(vm,
        "(do "
        "  (assert (= (((db/sql/query \"SELECT count(*) AS cnt FROM tts_chapters WHERE doc_hash=?1;\" @[test/dh]) 0) :cnt) 0)) "
        "  true)",
        "<clear-verify>", err);
    // The current book was cleared, but the second document must be untouched.
    eval_ok(vm,
        "(do "
        "  (def other-hash (util/doc-hash \"" + second_pdf + "\")) "
        "  (assert (= (((db/sql/query \"SELECT count(*) AS cnt FROM tts_chapters WHERE doc_hash=?1;\" @[other-hash]) 0) :cnt) 1)) "
        "  (assert (= (((db/sql/query \"SELECT count(*) AS cnt FROM tts_words WHERE doc_hash=?1;\" @[other-hash]) 0) :cnt) 1)) "
        "  true)",
        "<clear-scope-verify>", err);

    // 4. tts/recast: seed TWO speakers with distinct voices in tts_cast, point
    //    the narrator option at one of them, run the command, and assert both
    //    voices appear in cast.json. Crucially, assert the exact argv the mock
    //    received, so a cast merely echoed from the seeded DB row can't satisfy
    //    the test without the command propagating path/--chapters/--voice/--database.
    wait_baker_idle();
    eval_ok(vm,
        "(do "
        "  (db/sql/exec \"INSERT OR REPLACE INTO tts_cast (doc_hash, speaker, aliases_json, voice_id, speed, color_hex, locked) "
        "                 VALUES (?1, 'SeededSpeaker', '[]', 'seeded-voice-recast', 1.0, '#ff0000', 1);\" @[test/dh]) "
        "  (db/sql/exec \"INSERT OR REPLACE INTO tts_cast (doc_hash, speaker, aliases_json, voice_id, speed, color_hex, locked) "
        "                 VALUES (?1, 'SecondSpeaker', '[]', 'second-voice-recast', 1.0, '#00ff00', 1);\" @[test/dh]) "
        "  (set-opt :tts/narrator-voice \"seeded-voice-recast\") "
        "  (commands/run \"tts/recast\") "
        "  true)",
        "<recast>", err);
    pump_until([&]() { return std::filesystem::exists(cast_json); }, 15000);
    // The mock logs its argv before writing cast.json; verify the command sent
    // the real document path and flags (no tautological DB-derived assertion).
    CHECK(std::filesystem::exists(recast_argv));
    eval_ok(vm,
        "(do "
        "  (def argvj (json/value/decode (slurp \"" + recast_argv + "\"))) "
        "  (assert (= (argvj 0) \"recast\")) "
        "  (assert (= (argvj 1) (get (doc/state/info test/bid) :path))) "
        "  (var chapters-val nil) "
        "  (var voice-val nil) "
        "  (var db-val nil) "
        "  (for i 0 (- (length argvj) 1) "
        "    (cond (= (argvj i) \"--chapters\") (set chapters-val (argvj (+ i 1))) "
        "          (= (argvj i) \"--voice\") (set voice-val (argvj (+ i 1))) "
        "          (= (argvj i) \"--database\") (set db-val (argvj (+ i 1))))) "
        "  (assert chapters-val) "
        "  (assert (number? (scan-number chapters-val))) "
        "  (assert (= voice-val \"seeded-voice-recast\")) "
        "  (assert (= db-val \"" + db_path + "\")) "
        "  true)",
        "<recast-argv-verify>", err);
    eval_ok(vm,
        "(do "
        "  (def cast-txt (slurp \"" + cast_json + "\")) "
        "  (def castj (json/value/decode cast-txt)) "
        "  (assert (= (get castj :voice) \"seeded-voice-recast\")) "
        "  (assert (not (nil? (string/find \"seeded-voice-recast\" cast-txt)))) "
        "  (assert (some |(= (get $ :voice_id) \"seeded-voice-recast\") (get castj :cast))) "
        "  (assert (some |(= (get $ :voice_id) \"second-voice-recast\") (get castj :cast))) "
        "  (assert (not (some |(= (get $ :voice_id) \"other-doc-voice\") (get castj :cast)))) "
        "  (def seeded (db/sql/query \"SELECT voice_id FROM tts_cast WHERE doc_hash=?1 AND speaker='SeededSpeaker';\" @[test/dh])) "
        "  (assert (= ((seeded 0) :voice_id) \"seeded-voice-recast\")) "
        "  true)",
        "<recast-verify>", err);

    // 5. yomitan/import-file: clear the dictionary tables first so the count is
    //    meaningful, mock the native portal picker with the fixture zip, run the
    //    command, and assert yomitan_terms is repopulated (same table as the
    //    existing streaming/Yomitan test).
    eval_ok(vm,
        "(do "
        "  (db/sql/exec \"DELETE FROM yomitan_terms;\") "
        "  (db/sql/exec \"DELETE FROM yomitan_meta;\") "
        "  (db/sql/exec \"DELETE FROM yomitan_dicts;\") "
        "  (yomitan/invalidate-cache) "
        "  (set test/portal-path \"" + zip + "\") "
        "  (commands/run \"yomitan/import-file\") "
        "  true)",
        "<yomitan-import>", err);
    pump_until([&]() {
        Janet o = janet_wrap_nil();
        std::string e;
        bool ok = vm.eval_string(
            "(> (((db/sql/query \"SELECT count(*) AS cnt FROM yomitan_terms;\") 0) :cnt) 0)",
            "<yomitan-poll>", &o, &e, false);
        return ok && janet_truthy(o);
    }, 15000);
    eval_ok(vm,
        "(do "
        "  (assert (> (((db/sql/query \"SELECT count(*) AS cnt FROM yomitan_terms;\") 0) :cnt) 0)) "
        "  (assert (> (length (yomitan/lookup \"食べて\")) 0)) "
        "  true)",
        "<yomitan-import-verify>", err);

    // --- Remaining Yomitan command wrappers --------------------------------
    // These defcmds are thin wrappers over ensure-default-dicts, the overlay
    // picker, the downloader and yomitan/lookup. Drive each through
    // (commands/run ...) with a loopback ZIP server plus the headless overlay /
    // portal / popover mocks already installed, and assert the real side
    // effects (downloaded file, SQLite rows, overlay opts, popover text).

    std::ifstream zifs(zip, std::ios::binary);
    CHECK(zifs.is_open());
    const std::string zip_bytes((std::istreambuf_iterator<char>(zifs)),
                                std::istreambuf_iterator<char>());
    CHECK(!zip_bytes.empty());

    // yomitan/download-defaults :111 — force ensure-default-dicts with one
    // mock spec; the loopback server stands in for the real dictionary host.
    {
        LoopbackHttpServer srv(zip_bytes, "application/zip", 1);
        const std::string url =
            "http://127.0.0.1:" + std::to_string(srv.port()) + "/defaults.zip";
        const std::string dl_dir = (tmp_dir / "yomitan_defaults").string();
        const std::string zpath = dl_dir + "/defaults_mock.zip";

        eval_ok(vm,
            "(do "
            "  (db/sql/exec \"DELETE FROM yomitan_terms;\") "
            "  (db/sql/exec \"DELETE FROM yomitan_meta;\") "
            "  (db/sql/exec \"DELETE FROM yomitan_dicts;\") "
            "  (db/sql/exec \"DELETE FROM yomitan_auto_state;\") "
            "  (yomitan/invalidate-cache) "
            "  (set-opt :yomitan/dict-dir \"" + dl_dir + "\") "
            "  (set-opt :yomitan/default-dicts @[{:id \"cmd-defaults\" :name \"Cmd Defaults\" "
            "      :filename \"defaults_mock.zip\" :url \"" + url + "\"}]) "
            "  (commands/run \"yomitan/download-defaults\") "
            "  true)",
            "<download-defaults>", err);

        pump_until([&]() {
            std::error_code ec;
            return std::filesystem::exists(zpath, ec) &&
                   std::filesystem::file_size(zpath, ec) >= zip_bytes.size();
        }, 15000);
        pump_until([&]() {
            Janet o = janet_wrap_nil();
            std::string e;
            bool ok = vm.eval_string(
                "(and (> (((db/sql/query \"SELECT count(*) AS c FROM yomitan_terms;\") 0) :c) 0) "
                "     (= (((db/sql/query \"SELECT count(*) AS c FROM yomitan_auto_state WHERE dict_id='cmd-defaults';\") 0) :c) 1))",
                "<download-defaults-poll>", &o, &e, false);
            return ok && janet_truthy(o);
        }, 15000);
        eval_ok(vm,
            "(do "
            "  (def rows (db/sql/query \"SELECT url, zip_path FROM yomitan_auto_state WHERE dict_id='cmd-defaults';\")) "
            "  (assert (= (length rows) 1)) "
            "  (assert (= ((rows 0) :url) \"" + url + "\")) "
            "  (assert (= ((rows 0) :zip_path) \"" + zpath + "\")) "
            "  (assert (> (((db/sql/query \"SELECT count(*) AS c FROM yomitan_terms;\") 0) :c) 0)) "
            "  (assert (> (length (yomitan/lookup \"猫\")) 0)) "
            "  true)",
            "<download-defaults-verify>", err);
    }

    // yomitan/download-prompt :234 — the mock overlay feeds the loopback URL
    // to the command's :on-select, which must download + import the ZIP.
    {
        LoopbackHttpServer srv(zip_bytes, "application/zip", 1);
        const std::string url =
            "http://127.0.0.1:" + std::to_string(srv.port()) + "/prompt.zip";
        const std::string dl_dir = (tmp_dir / "yomitan_prompt").string();
        const std::string zpath = dl_dir + "/downloaded-yomitan.zip";

        eval_ok(vm,
            "(do "
            "  (db/sql/exec \"DELETE FROM yomitan_terms;\") "
            "  (db/sql/exec \"DELETE FROM yomitan_meta;\") "
            "  (db/sql/exec \"DELETE FROM yomitan_dicts;\") "
            "  (yomitan/invalidate-cache) "
            "  (set-opt :yomitan/dict-dir \"" + dl_dir + "\") "
            "  (set test/overlay-select \"" + url + "\") "
            "  (set test/overlay-opts nil) "
            "  (commands/run \"yomitan/download-prompt\") "
            "  (assert (= (get test/overlay-opts :mode) :picker)) "
            "  (assert (= (get test/overlay-opts :preset) :wide)) "
            "  (assert (= (get test/overlay-opts :placeholder) \"Yomitan ZIP URL\")) "
            "  (assert (function? (get test/overlay-opts :on-select))) "
            "  true)",
            "<download-prompt>", err);

        pump_until([&]() {
            std::error_code ec;
            return std::filesystem::exists(zpath, ec) &&
                   std::filesystem::file_size(zpath, ec) >= zip_bytes.size();
        }, 15000);
        pump_until([&]() {
            Janet o = janet_wrap_nil();
            std::string e;
            bool ok = vm.eval_string(
                "(> (((db/sql/query \"SELECT count(*) AS c FROM yomitan_terms;\") 0) :c) 0)",
                "<download-prompt-poll>", &o, &e, false);
            return ok && janet_truthy(o);
        }, 15000);
        eval_ok(vm,
            "(do "
            "  (assert (> (length (yomitan/lookup \"猫\")) 0)) "
            "  true)",
            "<download-prompt-verify>", err);
    }

    // yomitan/lookup-prompt :238 — assert the compact picker opens and that
    // selecting a query string drives yomitan/lookup (fresh cache key + popover
    // text). "ねこ" is the reading of the fixture's 猫 term, so it matches via
    // the Japanese reading index rather than a plain expression lookup.
    eval_ok(vm,
        "(do "
        "  (yomitan/invalidate-cache) "
        "  (set test/overlay-select \"ねこ\") "
        "  (set test/overlay-opts nil) "
        "  (set test/popover-opts nil) "
        "  (commands/run \"yomitan/lookup-prompt\") "
        "  (assert (= (get test/overlay-opts :mode) :picker)) "
        "  (assert (= (get test/overlay-opts :preset) :compact)) "
        "  (assert (= (get test/overlay-opts :placeholder) \"Lookup Word\")) "
        "  (assert (function? (get test/overlay-opts :on-select))) "
        "  (assert (some |(string/has-prefix? \"ねこ|\" $) (keys yomitan/lookup-cache))) "
        "  (assert (string/find \"猫\" (get test/popover-opts :text))) "
        "  (assert (string/find \"cat\" (get test/popover-opts :text))) "
        "  true)",
        "<lookup-prompt>", err);

    // yomitan/lookup-at-point :834 — a hovered Japanese word on a real document
    // buffer must trigger a lookup popover. Clear caret/mouse selections so the
    // hover branch of point-word-and-bbox is the one exercised, and keep the
    // overlay opts nil to prove it did not fall back to yomitan/lookup-prompt.
    eval_ok(vm,
        "(do "
        "  (selection/clear :caret test/bid) "
        "  (selection/clear :mouse test/bid) "
        "  (set yomitan/last-hover @{:buf-id test/bid :word \"ねこ\" :bbox [10 10 60 24]}) "
        "  (yomitan/invalidate-cache) "
        "  (set test/overlay-select nil) "
        "  (set test/overlay-opts nil) "
        "  (set test/popover-opts nil) "
        "  (commands/run \"yomitan/lookup-at-point\") "
        "  (assert (nil? test/overlay-opts)) "
        "  (assert (not (nil? (get test/popover-opts :text)))) "
        "  (assert (string/find \"猫\" (get test/popover-opts :text))) "
        "  (assert (string/find \"ねこ\" (get test/popover-opts :text))) "
        "  (assert (some |(string/has-prefix? \"ねこ|\" $) (keys yomitan/lookup-cache))) "
        "  true)",
        "<lookup-at-point>", err);

    // --- Smoke-only TTS commands: assert concrete effects -------------------
    // Everything below reuses the mock baker / overlay / async pump above. The
    // commands run through commands/run just like the five covered already.

    // tts/toggle-bar :318 — both state flags flip, and flip back.
    eval_ok(vm,
        "(do "
        "  (put tts/state :bar-visible true) "
        "  (put tts/state :bar-user-hidden false) "
        "  (commands/run \"tts/toggle-bar\") "
        "  (assert (not (true? (tts/state :bar-visible)))) "
        "  (assert (true? (tts/state :bar-user-hidden))) "
        "  (commands/run \"tts/toggle-bar\") "
        "  (assert (true? (tts/state :bar-visible))) "
        "  (assert (not (true? (tts/state :bar-user-hidden)))) "
        "  true)",
        "<toggle-bar>", err);

    // tts/speed-up / tts/speed-down :301-303 — state and audio speed change by
    // the documented +/-0.25x step (clamped to 0.5..3.0).
    eval_ok(vm,
        "(do "
        "  (put tts/state :speed 1.0) "
        "  (put tts/state :user-speed nil) "
        "  (commands/run \"tts/speed-up\") "
        "  (assert (< (math/abs (- (tts/state :speed) 1.25)) 0.001)) "
        "  (assert (< (math/abs (- (tts/state :user-speed) 1.25)) 0.001)) "
        "  (assert (< (math/abs (- ((audio/playback/state) :speed) 1.25)) 0.001)) "
        "  (commands/run \"tts/speed-down\") "
        "  (assert (< (math/abs (- (tts/state :speed) 1.0)) 0.001)) "
        "  (assert (< (math/abs (- (tts/state :user-speed) 1.0)) 0.001)) "
        "  true)",
        "<speed-up-down>", err);

    // tts/seek-forward / tts/seek-back :296-297 — the fixed +/-10 s delta must
    // move the real miniaudio cursor. The 1 s fixture cannot show this, so use
    // a generated 30 s silent WAV (null backend, no live audio device).
    write_silence_wav(long_wav, 30);
    eval_ok(vm,
        "(do "
        "  (assert (audio/playback/load \"" + long_wav + "\")) "
        "  (assert (>= (audio/playback/duration) 29000)) "
        "  (audio/seek 0) "
        "  (put tts/state :status :playing) "
        "  (put tts/state :duration-ms (audio/playback/duration)) "
        "  (put tts/state :buf-id nil) "
        "  (put tts/state :words @[]) "
        "  (put tts/state :last-seq 7) "
        "  true)",
        "<seek-setup>", err);
    eval_ok(vm, "(do (commands/run \"tts/seek-forward\") true)", "<seek-forward>", err);
    eval_ok(vm,
        "(do "
        "  (def p (audio/playback/position)) "
        "  (assert (>= p 9800)) "
        "  (assert (<= p 10200)) "
        "  (assert (= (tts/state :last-seq) -1)) "
        "  true)",
        "<seek-forward-verify>", err);
    eval_ok(vm, "(do (commands/run \"tts/seek-back\") true)", "<seek-back>", err);
    eval_ok(vm,
        "(do "
        "  (def p (audio/playback/position)) "
        "  (assert (>= p 0)) "
        "  (assert (<= p 200)) "
        "  true)",
        "<seek-back-verify>", err);

    // tts/prev-chapter :309 — seed two baked chapters for the current book and
    // start from idx 2 with the cursor near 0, so the command takes the
    // "previous baked chapter" branch (not the >3 s "restart" branch).
    eval_ok(vm,
        "(do "
        "  (db/sql/exec \"DELETE FROM tts_chapters WHERE doc_hash=?1;\" @[test/dh]) "
        "  (db/sql/exec \"INSERT INTO tts_chapters "
        "     (doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine, updated_at) "
        "     VALUES (?1, 1, 'Prev Chapter', 1, 1, ?2, 30000, 'pocket', 0);\" @[test/dh \"" + long_wav + "\"]) "
        "  (db/sql/exec \"INSERT INTO tts_chapters "
        "     (doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine, updated_at) "
        "     VALUES (?1, 2, 'Current Chapter', 1, 1, ?2, 30000, 'pocket', 0);\" @[test/dh \"" + long_wav + "\"]) "
        "  (audio/seek 0) "
        "  (put tts/state :doc-hash test/dh) "
        "  (put tts/state :buf-id test/bid) "
        "  (put tts/state :chapter-idx 2) "
        "  (put tts/state :status :playing) "
        "  (put tts/state :bar-visible false) "
        "  (put tts/state :bar-user-hidden false) "
        "  true)",
        "<prev-chapter-setup>", err);
    eval_ok(vm, "(do (commands/run \"tts/prev-chapter\") true)", "<prev-chapter>", err);
    eval_ok(vm,
        "(do "
        "  (assert (= (tts/state :chapter-idx) 1)) "
        "  (assert (= (tts/state :chapter-title) \"Prev Chapter\")) "
        "  (assert (= (tts/state :audio-path) \"" + long_wav + "\")) "
        "  (assert (= (tts/state :doc-hash) test/dh)) "
        "  true)",
        "<prev-chapter-verify>", err);
    eval_ok(vm, "(do (commands/run \"tts/stop\") true)", "<tts-stop>", err);

    // tts/cast-editor :447 — a document with cast rows must open a picker whose
    // items carry the cast entries. Keep :on-select inert (nil selection) so
    // the timer-based secondary overlay cannot overwrite test/overlay-opts.
    eval_ok(vm,
        "(do "
        "  (set test/overlay-select nil) "
        "  (set test/overlay-opts nil) "
        "  (commands/run \"tts/cast-editor\") "
        "  (assert (= (get test/overlay-opts :mode) :picker)) "
        "  (assert (> (length (get test/overlay-opts :items)) 0)) "
        "  (assert (= (length (get test/overlay-opts :items)) (length (tts/load-cast test/dh)))) "
        "  (each it (get test/overlay-opts :items) (assert (not (nil? (get it :cast))))) "
        "  true)",
        "<cast-editor>", err);

    // tts/chapter-picker :460 — one picker item per baked chapter row.
    eval_ok(vm,
        "(do "
        "  (set test/overlay-select nil) "
        "  (set test/overlay-opts nil) "
        "  (commands/run \"tts/chapter-picker\") "
        "  (assert (= (get test/overlay-opts :mode) :picker)) "
        "  (assert (= (length (get test/overlay-opts :items)) 2)) "
        "  (assert (some |(= (get $ :id) \"1\") (get test/overlay-opts :items))) "
        "  (assert (some |(= (get $ :id) \"2\") (get test/overlay-opts :items))) "
        "  true)",
        "<chapter-picker>", err);

    // tts/voices :529 — picker with the full voice pool; selecting a voice
    // must drive the baker's "voices --preview-voice" subcommand.
    wait_baker_idle();
    eval_ok(vm,
        "(do "
        "  (set test/overlay-select nil) "
        "  (set test/overlay-opts nil) "
        "  (commands/run \"tts/voices\") "
        "  (assert (= (get test/overlay-opts :mode) :picker)) "
        "  (assert (= (get test/overlay-opts :placeholder) \"Voice to preview\")) "
        "  (assert (= (length (get test/overlay-opts :items)) "
        "             (length (get (or (get-opt :tts/voice-pools) tts/voice-pools) :pocket)))) "
        "  (log/clear) "
        "  (spit \"" + subcmd_argv + "\" \"\") "
        "  ((get test/overlay-opts :on-select) \"alba\") "
        "  true)",
        "<voices>", err);
    pump_until([&]() {
        Janet o = janet_wrap_nil();
        std::string e;
        bool ok = vm.eval_string(
            "(some |(string/find \"MOCK_SUBCMD_MARKER voices\" $) log/entries)",
            "<voices-marker>", &o, &e, false);
        return ok && janet_truthy(o);
    }, 15000);
    eval_ok(vm,
        "(do "
        "  (def a (json/value/decode (slurp \"" + subcmd_argv + "\"))) "
        "  (assert (= (a 0) \"voices\")) "
        "  (assert (= (a 1) \"--preview-voice\")) "
        "  (assert (= (a 2) \"alba\")) "
        "  true)",
        "<voices-argv-verify>", err);
    wait_baker_idle();

    // tts/inspect :520, tts/status :537, tts/library :540, tts/doctor :542 —
    // log-only commands: assert the baker marker reaches *Logs* (log/entries)
    // and that each command constructed the expected argv.
    auto run_log_subcmd = [&](const std::string &cmd, const std::string &argv_assert, const char *tag) {
        wait_baker_idle();
        eval_ok(vm,
            "(do (log/clear) "
            "  (spit \"" + subcmd_argv + "\" \"\") "
            "  (commands/run \"tts/" + cmd + "\") true)", tag, err);
        pump_until([&]() {
            Janet o = janet_wrap_nil();
            std::string e;
            bool ok = vm.eval_string(
                "(some |(string/find \"MOCK_SUBCMD_MARKER " + cmd + "\" $) log/entries)",
                "<subcmd-marker>", &o, &e, false);
            return ok && janet_truthy(o);
        }, 15000);
        eval_ok(vm,
            "(do (def a (json/value/decode (slurp \"" + subcmd_argv + "\"))) "
            + argv_assert + " true)", (tag + std::string("-argv")).c_str(), err);
        wait_baker_idle();
    };
    run_log_subcmd("inspect",
        "(assert (= (a 0) \"inspect\")) "
        "(assert (= (a 1) (get (doc/state/info test/bid) :path))) "
        "(assert (= (a 2) \"--chapter\")) "
        "(assert (number? (scan-number (a 3)))) "
        "(assert (= (a 4) \"--limit\")) "
        "(assert (= (a 5) \"40\")) ",
        "<inspect>");
    run_log_subcmd("status",
        "(assert (= (a 0) \"status\")) "
        "(assert (= (a 1) (get (doc/state/info test/bid) :path))) "
        "(assert (= (a 2) \"--database\")) "
        "(assert (= (a 3) \"" + db_path + "\")) ",
        "<status>");
    run_log_subcmd("library",
        "(assert (= (a 0) \"library\")) "
        "(assert (= (a 1) \"--database\")) "
        "(assert (= (a 2) \"" + db_path + "\")) ",
        "<library>");
    run_log_subcmd("doctor",
        "(assert (= (a 0) \"doctor\")) "
        "(assert (some |(= $ \"--llm-endpoint\") a)) "
        "(assert (some |(= $ \"--database\") a)) ",
        "<doctor>");

    // Leave the VM in its original state for shutdown hooks.
    eval_ok(vm, "(do (set test/mock-active false) true)", "<defcmd-teardown>", err);

    std::cout << "[PASS] defcmd behavior: tts/bake-book, tts/clear, tts/export, tts/recast, "
                 "yomitan/import-file, yomitan/download-defaults, yomitan/download-prompt, "
                 "yomitan/lookup-prompt, yomitan/lookup-at-point, tts/prev-chapter, "
                 "tts/toggle-bar, tts/cast-editor, tts/chapter-picker, tts/inspect, "
                 "tts/status, tts/library, tts/doctor, tts/voices, tts/seek-back/forward, "
                 "tts/speed-up/down\n";
}

} // namespace

int main() {
    setenv("VERSO_TEST_MODE", "1", 1);
    // Unique per process: a stale shared /tmp/verso-unit-tests used to corrupt
    // parallel runs and leak fixtures from previous invocations.
    auto tmp_dir = std::filesystem::temp_directory_path() /
        ("verso-unit-tests-" + std::to_string(::getpid()) + "-" +
         std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    std::filesystem::remove_all(tmp_dir);
    std::filesystem::create_directories(tmp_dir / "cfg");
    std::filesystem::create_directories(tmp_dir / "cache");
    std::filesystem::create_directories(tmp_dir / "data");
    setenv("VERSO_DB_PATH", (tmp_dir / "unit.db").c_str(), 1);
    setenv("XDG_CONFIG_HOME", (tmp_dir / "cfg").c_str(), 1);
    setenv("XDG_CACHE_HOME", (tmp_dir / "cache").c_str(), 1);
    setenv("XDG_DATA_HOME", (tmp_dir / "data").c_str(), 1);
    setenv("VERSO_NO_AUTO_DOWNLOAD", "1", 1);
    setenv("VERSO_AUDIO_NULL", "1", 1);

    int rc = 0;
    try {
        test_janet_vm_gc_and_pcall();
        install_defcmd_mocks(); // must precede load_runtime so plugins compile against the mocks
        test_orderless_json_crypto();
        test_sqlite_wal_fts5(tmp_dir);
        test_mupdf_pdf_epub_and_render_region(tmp_dir);
        test_cbz_encrypted_and_reload(tmp_dir);
        test_async_http_and_fs_watch(tmp_dir);
        test_verso_janet_runtime(tmp_dir);
        test_streaming_http_and_yomitan_auto_download(tmp_dir);
        test_discord_rpc_mock(tmp_dir);
        test_audio_proc_and_tts();
        test_defcmd_behavior(tmp_dir);
    } catch (const std::exception &e) {
        std::fprintf(stderr, "FAIL: %s\n", e.what());
        rc = 1;
    }

    // Always run teardown, including on failure, so RAII and cleanup are honest.
    shutdown_all();
    std::filesystem::remove_all(tmp_dir);
    if (rc == 0) std::cout << "ALL VERSO CORE TESTS PASSED\n";
    return rc;
}

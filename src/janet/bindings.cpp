#include "janet/bindings.hpp"
#include "core/database.hpp"
#include "core/dir_scan.hpp"
#include "core/jobs.hpp"
#include "core/limits.hpp"
#include "doc/doc_view.hpp"
#include "doc/mupdf_doc.hpp"
#include "ext/extensions.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"
#include "ui/buffer_view.hpp"
#include "ui/canvas_view.hpp"
#include "ui/editor.hpp"
#include "ui/frame.hpp"
#include "ui/list_view.hpp"
#include "ui/node.hpp"
#include "ui/input_codec.hpp"
#include "ui/virtual_view.hpp"

#include <algorithm>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <thread>
#include <vector>

namespace lr::jhelp {

Frame *frame_arg(int32_t argc, Janet *argv, int32_t idx) {
    return (argc == idx + 1 && !janet_checktype(argv[idx], JANET_NIL))
               ? App::instance().get_frame(janet_getuinteger64(argv, idx)) : App::instance().current_frame();
}

Frame *frame_arg_leading(int32_t argc, Janet *argv, int32_t idx) {
    return argc > idx + 1 ? App::instance().get_frame(janet_getuinteger64(argv, idx))
                          : App::instance().current_frame();
}

} // namespace lr::jhelp

namespace lr {

namespace {

BufferView *active_view_for_buffer(BufId bid) {
    return BufferViewRegistry::instance().active_view_for_buffer(bid);
}

Janet toc_to_janet(const std::vector<TocNode> &nodes) {
    JanetArray *arr = janet_array(static_cast<int32_t>(nodes.size())); for (const auto &n : nodes) {
        JanetTable *t = janet_table(3); janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(n.title));
        janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(static_cast<double>(n.page)));
        janet_table_put(t, janet_ckeywordv("children"), toc_to_janet(n.children));
        janet_array_push(arr, janet_wrap_table(t));
    }
    return janet_wrap_array(arr);
}

Janet stext_hit_to_janet(const StextHit &hit) { if (!hit.valid) return janet_wrap_nil();
    Janet wb[4] = { janet_wrap_number(hit.word_bbox.x0),
        janet_wrap_number(hit.word_bbox.y0), janet_wrap_number(hit.word_bbox.x1), janet_wrap_number(hit.word_bbox.y1),
    };
    Janet cb[4] = { janet_wrap_number(hit.char_bbox.x0),
        janet_wrap_number(hit.char_bbox.y0), janet_wrap_number(hit.char_bbox.x1), janet_wrap_number(hit.char_bbox.y1),
    };
    JanetTable *t = janet_table(8); janet_table_put(t, janet_ckeywordv("char-idx"), janet_wrap_number(hit.char_idx));
    janet_table_put(t, janet_ckeywordv("word"), jhelp::make_str(hit.word));
    janet_table_put(t, janet_ckeywordv("word-bbox"), janet_wrap_tuple(janet_tuple_n(wb, 4)));
    janet_table_put(t, janet_ckeywordv("char-bbox"), janet_wrap_tuple(janet_tuple_n(cb, 4)));
    janet_table_put(t, janet_ckeywordv("word-start"), janet_wrap_number(hit.word_start));
    janet_table_put(t, janet_ckeywordv("word-end"), janet_wrap_number(hit.word_end));
    janet_table_put(t, janet_ckeywordv("line-start"), janet_wrap_number(hit.line_start));
    janet_table_put(t, janet_ckeywordv("line-end"), janet_wrap_number(hit.line_end)); return janet_wrap_table(t);
}

// ---------- frame/* ----------

extern "C" Janet cfun_frame_new(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    Janet opts = argc >= 1 ? argv[0] : janet_wrap_nil(); return jhelp::safe_cfun([&]() -> Janet {
        std::string title = jhelp::opt_string_field(opts, "title").value_or("");
        int w = (int)jhelp::bounded_number(jhelp::opt_number_field(opts, "width").value_or(1360.0), 320, 7680, 1360);
        int h = (int)jhelp::bounded_number(jhelp::opt_number_field(opts, "height").value_or(860.0), 240, 4320, 860);
        BufId bid = 0; if (auto b = jhelp::opt_number_field(opts, "buf")) {
            bid = (BufId)jhelp::bounded_number(*b, 0, (double)std::numeric_limits<BufId>::max(), 0);
        }
        FrameId fid = App::instance().create_frame(title, w, h, bid);
        if (fid == 0) throw std::runtime_error("frame/window/new failed");
        return jhelp::make_id(fid);
    });
}

extern "C" Janet cfun_frame_close(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().close_frame(fid) ? 1 : 0);
    });
}

extern "C" Janet cfun_frame_current(int32_t argc, Janet *argv) { janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = App::instance().current_frame();
        return f ? jhelp::make_id(f->id()) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_frame_focus(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid); if (!f) return janet_wrap_false();
        App::instance().set_current_frame(fid); f->present_with_token(App::instance().activation_token());
        App::instance().set_activation_token(""); return janet_wrap_true();
    });
}

extern "C" Janet cfun_frame_set_title(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0); const char *title = janet_getcstring(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { if (Frame *f = App::instance().get_frame(fid)) {
            f->set_title(title ? title : "");
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_frame_panes(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid); if (!f) return janet_wrap_array(janet_array(0));
        std::vector<PaneId> pids; UiNodeRegistry::instance().collect_frame_panes(fid, pids);
        return jhelp::make_id_array(pids);
    });
}

extern "C" Janet cfun_frame_active_pane(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid); return f ? jhelp::make_id(f->focused_pane()) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_frame_list(int32_t argc, Janet *argv) { janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet { auto fids = App::instance().frame_ids();
        return jhelp::make_id_array(fids);
    });
}

extern "C" Janet cfun_frame_set_fullscreen(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    FrameId fid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid); if (!f) return janet_wrap_false();
        bool next = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? (janet_truthy(argv[1]) != 0) : !f->is_fullscreen();
        f->set_fullscreen(next); return janet_wrap_boolean(next ? 1 : 0);
    });
}

extern "C" Janet cfun_frame_chrome_state(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid); if (!f) return janet_wrap_nil();
        JanetTable *t = janet_table(8);
        janet_table_put(t, janet_ckeywordv("topbar"), janet_wrap_boolean(f->is_topbar_visible() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("modeline"), janet_wrap_boolean(f->is_modeline_visible() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("sidebar"), janet_wrap_boolean(f->is_sidebar_open() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("fullscreen"), janet_wrap_boolean(f->is_fullscreen() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("audio-bar"), janet_wrap_boolean(f->is_audio_bar_visible() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("audio-bar-height"), janet_wrap_number(f->audio_bar_height()));
        return janet_wrap_table(t);
    });
}

const char *buf_type_kw(BufType t);

extern "C" Janet cfun_frame_serialize(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid); if (!f) return janet_wrap_nil();
        Janet out = janet_wrap_nil();
        if (!call_vm_global("ui/panes/serialize", &out, jhelp::make_id(fid))) return janet_wrap_nil();
        return out;
    });
}

// ---------- pane/* ----------

extern "C" Janet cfun_pane_split(int32_t argc, Janet *argv) { janet_arity(argc, 2, 4);
    PaneId pid = janet_getuinteger64(argv, 0);
    const char *dir = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    BufId buf_id = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) ? janet_getuinteger64(argv, 2) : 0;
    double ratio = (argc >= 4 && !janet_checktype(argv[3], JANET_NIL)) ? janet_getnumber(argv, 3) : 0.5;
    return jhelp::safe_cfun([&]() -> Janet {
        Janet out = janet_wrap_nil();
        if (!call_vm_global("ui/panes/split!", &out,
                            jhelp::make_id(pid),
                            janet_ckeywordv(dir ? dir : "horizontal"),
                            buf_id != 0 ? jhelp::make_id(buf_id) : janet_wrap_nil(),
                            janet_wrap_number(ratio))) {
            return janet_wrap_nil();
        }
        return out;
    });
}

extern "C" Janet cfun_pane_close(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    PaneId pid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Janet out = janet_wrap_false();
        if (!call_vm_global("ui/panes/close!", &out, jhelp::make_id(pid))) return janet_wrap_false();
        return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_close_others(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    PaneId pid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Janet out = janet_wrap_false();
        if (!call_vm_global("ui/panes/close-others!", &out, jhelp::make_id(pid))) return janet_wrap_false();
        return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_balance(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    FrameId fid = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL)) ? janet_getuinteger64(argv, 0) : 0;
    return jhelp::safe_cfun([&]() -> Janet { FrameId target = fid != 0 ? fid : App::instance().current_frame_id();
        call_vm_global("ui/panes/balance!", nullptr, jhelp::make_id(target));
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_pane_focus_dir(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    const char *dir = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    return jhelp::safe_cfun([&]() -> Janet { FrameId fid = App::instance().current_frame_id();
        Janet out = janet_wrap_false();
        if (!call_vm_global("ui/panes/focus-dir!", &out, jhelp::make_id(fid), janet_ckeywordv(dir ? dir : "right"))) {
            return janet_wrap_false();
        }
        return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_swap_dir(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    const char *dir = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    return jhelp::safe_cfun([&]() -> Janet { FrameId fid = App::instance().current_frame_id();
        Janet out = janet_wrap_false();
        if (!call_vm_global("ui/panes/swap-dir!", &out, jhelp::make_id(fid), janet_ckeywordv(dir ? dir : "right"))) {
            return janet_wrap_false();
        }
        return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_undo(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    FrameId fid = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL)) ? janet_getuinteger64(argv, 0) : 0;
    return jhelp::safe_cfun([&]() -> Janet { FrameId target = fid != 0 ? fid : App::instance().current_frame_id();
        Janet out = janet_wrap_false();
        if (!call_vm_global("ui/panes/undo!", &out, jhelp::make_id(target))) return janet_wrap_false();
        return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_redo(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    FrameId fid = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL)) ? janet_getuinteger64(argv, 0) : 0;
    return jhelp::safe_cfun([&]() -> Janet { FrameId target = fid != 0 ? fid : App::instance().current_frame_id();
        Janet out = janet_wrap_false();
        if (!call_vm_global("ui/panes/redo!", &out, jhelp::make_id(target))) return janet_wrap_false();
        return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_resize(int32_t argc, Janet *argv) { janet_arity(argc, 2, 3);
    PaneId pid = janet_checktype(argv[0], JANET_NIL)
        ? (App::instance().current_frame() ? App::instance().current_frame()->focused_pane() : 0)
        : janet_getuinteger64(argv, 0); const char *dir = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    int delta = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) ? janet_getinteger(argv, 2) : 40;
    return jhelp::safe_cfun([&]() -> Janet {
        Janet out = janet_wrap_false();
        if (!call_vm_global("ui/panes/resize!", &out,
                            pid != 0 ? jhelp::make_id(pid) : janet_wrap_nil(),
                            janet_ckeywordv(dir ? dir : "right"),
                            janet_wrap_integer(delta))) {
            return janet_wrap_false();
        }
        return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_set_buf(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    PaneId pid = janet_getuinteger64(argv, 0); BufId bid = janet_getuinteger64(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (!UiNodeRegistry::instance().find_by_pane(pid) || !App::instance().get_buffer(bid)) {
            return janet_wrap_false();
        }
        Janet out = janet_wrap_false();
        if (!call_vm_global("ui/panes/set-buffer!", &out,
                            jhelp::make_id(pid), jhelp::make_id(bid), janet_wrap_true())) {
            return janet_wrap_false();
        }
        return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_get_buf(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    PaneId pid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        const BufferView *bv = BufferViewRegistry::instance().find_for_pane(pid);
        return (bv && bv->buf_id != 0) ? jhelp::make_id(bv->buf_id) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_pane_focus(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    PaneId pid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().focus_pane_by_id(pid) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_current(int32_t argc, Janet *argv) { janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = App::instance().current_frame();
        return f ? jhelp::make_id(f->focused_pane()) : janet_wrap_nil();
    });
}

// ---------- buf/* ----------

const char *buf_type_kw(BufType t) { switch (t) {
    case BufType::Document: return "document"; case BufType::Canvas: return "canvas";
    case BufType::List: return "list"; case BufType::Grid: return "grid";
    case BufType::Text: return "text"; case BufType::Repl: return "repl";
    }
    return "text";
}

extern "C" Janet cfun_buf_create(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    const char *kind = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    Janet opts = argc >= 2 ? argv[1] : janet_wrap_nil(); return jhelp::safe_cfun([&]() -> Janet {
        std::string k = kind ? kind : ""; BufType bt = BufType::Text; if (k == "document") bt = BufType::Document;
        else if (k == "canvas") bt = BufType::Canvas;
        else if (k == "list") bt = BufType::List;
        else if (k == "grid") bt = BufType::Grid;
        else if (k == "text") bt = BufType::Text;
        else if (k == "repl") bt = BufType::Repl;
        else throw std::runtime_error("buf/lifecycle/create unknown buffer type: :" + k);

        std::string title = jhelp::opt_string_field(opts, "title").value_or("");
        bool is_internal = jhelp::opt_bool_field(opts, "internal").value_or(false);
        BufId bid = App::instance().create_buffer(bt, title, is_internal);
        if (auto buf = App::instance().get_buffer(bid)) { if (bt == BufType::Text) {
                if (auto content = jhelp::opt_string_field(opts, "content")) {
                    gtk_text_buffer_set_text(buf->text_buffer, content->c_str(), static_cast<gint>(content->size()));
                }
            }
        }
        return jhelp::make_id(bid);
    });
}

extern "C" Janet cfun_buf_destroy(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    std::string reason = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? jhelp::to_std_string(argv[1]) : "user";
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().destroy_buffer(bid, reason.empty() ? "user" : reason.c_str()) ? 1 : 0);
    });
}

extern "C" Janet cfun_buf_list(int32_t argc, Janet *argv) { janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet { auto ids = App::instance().list_buffers();
        return jhelp::make_id_array(ids);
    });
}

extern "C" Janet cfun_buf_is_internal(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); return janet_wrap_boolean((buf && buf->internal) ? 1 : 0);
    });
}

extern "C" Janet cfun_buf_type(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        return buf ? janet_ckeywordv(buf_type_kw(buf->type)) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_buf_current(int32_t argc, Janet *argv) { janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet { Frame *f = App::instance().current_frame(); if (!f) return janet_wrap_nil();
        const BufferView *bv = BufferViewRegistry::instance().find_for_pane(f->focused_pane());
        return (bv && bv->buf_id != 0) ? jhelp::make_id(bv->buf_id) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_buf_info(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf) return janet_wrap_nil();
        JanetTable *t = janet_table(3); janet_table_put(t, janet_ckeywordv("id"), jhelp::make_id(bid));
        janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(buf->title));
        janet_table_put(t, janet_ckeywordv("type"), janet_ckeywordv(buf_type_kw(buf->type)));
        janet_table_put(t, janet_ckeywordv("internal"), janet_wrap_boolean(buf->internal));
        janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(buf->doc ? buf->doc->path() : buf->canonical_path));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_buf_title(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *new_title = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? janet_getcstring(argv, 1) : nullptr;
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        if (new_title) buf->title = new_title;
        return jhelp::make_str(buf->title);
    });
}

// ---------- text/* ----------

extern "C" Janet cfun_text_set_content(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); JanetByteView bv = janet_getbytes(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_false();
        gtk_text_buffer_set_text(buf->text_buffer, reinterpret_cast<const char *>(bv.bytes), bv.len);
        return janet_wrap_true();
    });
}

namespace {

bool find_text_pane(BufId bid, GtkScrolledWindow **out_sw, GtkTextView **out_tv) {
    auto inspect_view = [&](const BufferView *bv) -> bool {
        if (!bv || !bv->widget || !GTK_IS_SCROLLED_WINDOW(bv->widget)) return false;
        GtkWidget *child = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(bv->widget));
        if (!child || !GTK_IS_TEXT_VIEW(child)) return false;
        if (out_sw) *out_sw = GTK_SCROLLED_WINDOW(bv->widget);
        if (out_tv) *out_tv = GTK_TEXT_VIEW(child);
        return true;
    };
    if (inspect_view(active_view_for_buffer(bid))) return true;
    for (BufferView *bv : BufferViewRegistry::instance().views_for_buffer(bid)) {
        if (inspect_view(bv)) return true;
    }
    return false;
}

GtkTextTag *ensure_search_tag(GtkTextBuffer *tb, const char *name, const char *bg, const char *fg) {
    GtkTextTagTable *tt = gtk_text_buffer_get_tag_table(tb);
    if (GtkTextTag *tag = gtk_text_tag_table_lookup(tt, name)) return tag;
    return gtk_text_buffer_create_tag(tb, name, "background", bg, "foreground", fg, nullptr);
}

void clear_text_search_tags(GtkTextBuffer *tb) { GtkTextTagTable *tt = gtk_text_buffer_get_tag_table(tb);
    GtkTextIter s, e; gtk_text_buffer_get_start_iter(tb, &s);
    gtk_text_buffer_get_end_iter(tb, &e); if (GtkTextTag *t1 = gtk_text_tag_table_lookup(tt, "lr-text-match")) {
        gtk_text_buffer_remove_tag(tb, t1, &s, &e);
    }
    if (GtkTextTag *t2 = gtk_text_tag_table_lookup(tt, "lr-text-match-active")) {
        gtk_text_buffer_remove_tag(tb, t2, &s, &e);
    }
}

void text_append_impl(const std::shared_ptr<BufferModel> &buf, const char *data, size_t len, bool is_markup) {
    std::vector<GtkTextView *> pinned_views;
    for (BufferView *bv : BufferViewRegistry::instance().views_for_buffer(buf->id)) {
        if (!bv || !bv->widget || !GTK_IS_SCROLLED_WINDOW(bv->widget)) continue;
        GtkScrolledWindow *sw = GTK_SCROLLED_WINDOW(bv->widget);
        GtkWidget *child = gtk_scrolled_window_get_child(sw); if (!child || !GTK_IS_TEXT_VIEW(child)) continue;
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw); bool at_bottom = true;
        if (vadj) { double upper = gtk_adjustment_get_upper(vadj);
            double page = gtk_adjustment_get_page_size(vadj); double val = gtk_adjustment_get_value(vadj);
            double max_val = std::max(0.0, upper - page); at_bottom = (upper <= page + 4.0) || (val >= max_val - 24.0);
        }
        if (at_bottom) pinned_views.push_back(GTK_TEXT_VIEW(child));
    }

    GtkTextIter end; gtk_text_buffer_get_end_iter(buf->text_buffer, &end);
    if (is_markup) { std::string markup(data, len);
        gtk_text_buffer_insert_markup(buf->text_buffer, &end, markup.c_str(), static_cast<gint>(markup.size()));
    } else { gtk_text_buffer_insert(buf->text_buffer, &end, data, static_cast<gint>(len));
    }

    gtk_text_buffer_get_end_iter(buf->text_buffer, &end);
    GtkTextMark *mark = gtk_text_buffer_get_mark(buf->text_buffer, "lr-text-end"); if (mark) {
        gtk_text_buffer_move_mark(buf->text_buffer, mark, &end);
    } else { mark = gtk_text_buffer_create_mark(buf->text_buffer, "lr-text-end", &end, FALSE);
    }
    for (GtkTextView *tv : pinned_views) { gtk_text_view_scroll_to_mark(tv, mark, 0.0, FALSE, 0.0, 1.0);
    }
}

void adjust_scroll_axis(GtkAdjustment *adj, double delta) { if (!adj) return;
    double lower = gtk_adjustment_get_lower(adj); double upper = gtk_adjustment_get_upper(adj);
    double page = gtk_adjustment_get_page_size(adj); double max_val = std::max(lower, upper - page);
    double next = std::clamp(gtk_adjustment_get_value(adj) + delta, lower, max_val);
    gtk_adjustment_set_value(adj, next);
}

} // namespace

extern "C" Janet cfun_text_append_markup(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); JanetByteView bv = janet_getbytes(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_false();
        text_append_impl(buf, reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len), true);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_scroll(int32_t argc, Janet *argv) { janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0); double dx = janet_getnumber(argv, 1);
    double dy = janet_getnumber(argv, 2); return jhelp::safe_cfun([&]() -> Janet {
        GtkScrolledWindow *sw = nullptr; if (!find_text_pane(bid, &sw, nullptr)) return janet_wrap_false();
        adjust_scroll_axis(gtk_scrolled_window_get_hadjustment(sw), dx);
        adjust_scroll_axis(gtk_scrolled_window_get_vadjustment(sw), dy); return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_scroll_to(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); Janet target = argv[1];
    return jhelp::safe_cfun([&]() -> Janet { GtkScrolledWindow *sw = nullptr;
        if (!find_text_pane(bid, &sw, nullptr)) return janet_wrap_false();
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw); if (!vadj) return janet_wrap_false();
        double lower = gtk_adjustment_get_lower(vadj); double upper = gtk_adjustment_get_upper(vadj);
        double page = gtk_adjustment_get_page_size(vadj); double max_val = std::max(lower, upper - page);
        double val = lower; if (janet_checktype(target, JANET_KEYWORD)) {
            std::string kw(reinterpret_cast<const char *>(janet_unwrap_keyword(target)));
            if (kw == "bottom") val = max_val;
            else val = lower;
        } else { val = std::clamp(janet_getnumber(argv, 1), lower, max_val);
        }
        gtk_adjustment_set_value(vadj, val); return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_viewport_size(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        GtkScrolledWindow *sw = nullptr; if (!find_text_pane(bid, &sw, nullptr)) return janet_wrap_nil();
        double w = static_cast<double>(gtk_widget_get_width(GTK_WIDGET(sw)));
        double h = static_cast<double>(gtk_widget_get_height(GTK_WIDGET(sw)));
        if (GtkAdjustment *hadj = gtk_scrolled_window_get_hadjustment(sw)) {
            if (double pw = gtk_adjustment_get_page_size(hadj); pw > 0.0) w = pw;
        }
        if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw)) {
            if (double ph = gtk_adjustment_get_page_size(vadj); ph > 0.0) h = ph;
        }
        JanetTable *t = janet_table(2); janet_table_put(t, janet_ckeywordv("width"), janet_wrap_number(w));
        janet_table_put(t, janet_ckeywordv("height"), janet_wrap_number(h)); return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_text_search(int32_t argc, Janet *argv) { janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0); const char *query = janet_getcstring(argv, 1);
    int req_idx = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) ? janet_getinteger(argv, 2) : 0;
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_nil();
        GtkTextBuffer *tb = buf->text_buffer; clear_text_search_tags(tb);
        std::string q = query ? query : ""; JanetArray *arr = janet_array(8);
        if (!q.empty()) { GtkTextTag *mtag = ensure_search_tag(tb, "lr-text-match", "#3a3222", "#e6e6e6");
            GtkTextTag *atag = ensure_search_tag(tb, "lr-text-match-active", "#ffaf00", "#121212");
            struct MatchSpan { int start; int end; int line; }; std::vector<MatchSpan> spans;
            GtkTextIter it, ms, me; gtk_text_buffer_get_start_iter(tb, &it);
            while (gtk_text_iter_forward_search(&it, q.c_str(), GTK_TEXT_SEARCH_CASE_INSENSITIVE, &ms, &me, nullptr)) {
                int so = gtk_text_iter_get_offset(&ms); int eo = gtk_text_iter_get_offset(&me);
                int ln = gtk_text_iter_get_line(&ms); gtk_text_buffer_apply_tag(tb, mtag, &ms, &me);
                spans.push_back({so, eo, ln}); it = me; if (eo <= so && !gtk_text_iter_forward_char(&it)) break;
            }
            int active = -1; if (!spans.empty()) {
                int n = static_cast<int>(spans.size()); active = ((req_idx % n) + n) % n; GtkTextIter as, ae;
                gtk_text_buffer_get_iter_at_offset(tb, &as, spans[static_cast<size_t>(active)].start);
                gtk_text_buffer_get_iter_at_offset(tb, &ae, spans[static_cast<size_t>(active)].end);
                gtk_text_buffer_apply_tag(tb, atag, &as, &ae); GtkTextView *tv = nullptr;
                if (find_text_pane(bid, nullptr, &tv) && tv) {
                    gtk_text_view_scroll_to_iter(tv, &as, 0.15, FALSE, 0.0, 0.35);
                }
            }
            for (const auto &sp : spans) { JanetTable *mt = janet_table(3);
                janet_table_put(mt, janet_ckeywordv("line"), janet_wrap_integer(sp.line));
                janet_table_put(mt, janet_ckeywordv("start"), janet_wrap_integer(sp.start));
                janet_table_put(mt, janet_ckeywordv("end"), janet_wrap_integer(sp.end));
                janet_array_push(arr, janet_wrap_table(mt));
            }
            JanetTable *res = janet_table(3);
            janet_table_put(res, janet_ckeywordv("count"), janet_wrap_integer(static_cast<int32_t>(spans.size())));
            janet_table_put(res, janet_ckeywordv("active"), janet_wrap_integer(active));
            janet_table_put(res, janet_ckeywordv("matches"), janet_wrap_array(arr)); return janet_wrap_table(res);
        }
        JanetTable *res = janet_table(3); janet_table_put(res, janet_ckeywordv("count"), janet_wrap_integer(0));
        janet_table_put(res, janet_ckeywordv("active"), janet_wrap_integer(-1));
        janet_table_put(res, janet_ckeywordv("matches"), janet_wrap_array(arr)); return janet_wrap_table(res);
    });
}

extern "C" Janet cfun_text_clear_search(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf || !buf->text_buffer) return janet_wrap_false();
        clear_text_search_tags(buf->text_buffer); return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_get_content(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf || !buf->text_buffer) return janet_wrap_nil();
        GtkTextIter start, end; gtk_text_buffer_get_start_iter(buf->text_buffer, &start);
        gtk_text_buffer_get_end_iter(buf->text_buffer, &end);
        char *txt = gtk_text_buffer_get_text(buf->text_buffer, &start, &end, TRUE); std::string s = txt ? txt : "";
        if (txt) g_free(txt);
        return jhelp::make_str(s);
    });
}

// ---------- doc/* ----------

extern "C" Janet cfun_doc_open(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        std::string err; BufId bid = App::instance().open_document_buffer(path ? path : "", err);
        if (bid == 0) { throw std::runtime_error("doc/lifecycle/open: " + err);
        }
        if (auto buf = App::instance().get_buffer(bid); buf && buf->doc && buf->doc->needs_password()) {
            JanetTable *t = janet_table(2);
            janet_table_put(t, janet_ckeywordv("status"), janet_ckeywordv("needs-password"));
            janet_table_put(t, janet_ckeywordv("buf"), jhelp::make_id(bid)); return janet_wrap_table(t);
        }
        return jhelp::make_id(bid);
    });
}

extern "C" Janet cfun_doc_unlock(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); const char *pw_c = janet_getcstring(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();
        bool ok = buf->doc->authenticate(pw_c ? pw_c : ""); if (ok) { App::instance().notify_doc_unlocked(bid);
        }
        return janet_wrap_boolean(ok ? 1 : 0);
    });
}

extern "C" Janet cfun_doc_info(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf || !buf->doc) return janet_wrap_nil();

        int cur_page = buf->default_page; double cur_zoom = buf->default_zoom;
        double cur_y = 0.0; int vw = 1000, vh = 760;
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            cur_page = lr_doc_view_current_page(LR_DOC_VIEW(bv->widget));
            cur_zoom = lr_doc_view_zoom(LR_DOC_VIEW(bv->widget));
            cur_y = lr_doc_view_scroll_y(LR_DOC_VIEW(bv->widget));
            lr_doc_view_viewport_size(LR_DOC_VIEW(bv->widget), &vw, &vh);
        }

        const char *recolor_kw = "none"; if (buf->doc_recolor == DocRecolorMode::Dark) recolor_kw = "dark";
        else if (buf->doc_recolor == DocRecolorMode::Sepia) recolor_kw = "sepia";

        const char *kind_kw = "pdf"; if (buf->doc->kind() == DocKind::Epub) kind_kw = "epub";
        else if (buf->doc->kind() == DocKind::Comic) kind_kw = "comic";

        std::string plabel = buf->doc->page_label(cur_page);

        JanetTable *t = janet_table(13); janet_table_put(t, janet_ckeywordv("kind"), janet_ckeywordv(kind_kw));
        janet_table_put(t, janet_ckeywordv("needs-password"), janet_wrap_boolean(buf->doc->needs_password() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("pages"), janet_wrap_number(buf->doc->page_count()));
        janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(cur_page));
        janet_table_put(t, janet_ckeywordv("page-label"), jhelp::make_str(plabel));
        janet_table_put(t, janet_ckeywordv("zoom"), janet_wrap_number(cur_zoom));
        janet_table_put(t, janet_ckeywordv("y-offset"), janet_wrap_number(cur_y));
        janet_table_put(t, janet_ckeywordv("viewport-w"), janet_wrap_number(vw));
        janet_table_put(t, janet_ckeywordv("viewport-h"), janet_wrap_number(vh));
        janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(buf->doc->title()));
        janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(buf->doc->path()));
        janet_table_put(t, janet_ckeywordv("reflowable"), janet_wrap_boolean(buf->doc->is_reflowable() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("recolor"), janet_ckeywordv(recolor_kw)); return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_doc_page_size(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf || !buf->doc) return janet_wrap_nil();
        int page = buf->default_page;
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            page = lr_doc_view_current_page(LR_DOC_VIEW(bv->widget));
        }
        if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) { page = janet_getinteger(argv, 1);
        }
        RectF r = buf->doc->page_rect(page); JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_number(r.x1 - r.x0));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_number(r.y1 - r.y0)); return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_doc_goto(int32_t argc, Janet *argv) { janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0); int page = janet_getinteger(argv, 1);
    double y_off = argc >= 3 ? janet_getnumber(argv, 2) : 0.0; return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf || !buf->doc) return janet_wrap_nil();
        buf->default_page = std::clamp(page, 1, std::max(1, buf->doc->page_count()));
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            lr_doc_view_goto(LR_DOC_VIEW(bv->widget), page, y_off);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_scroll(int32_t argc, Janet *argv) { janet_arity(argc, 3, 4);
    BufId bid = janet_getuinteger64(argv, 0); double dx = janet_getnumber(argv, 1);
    double dy = janet_getnumber(argv, 2); Janet opts = argc >= 4 ? argv[3] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        bool smooth = jhelp::opt_bool_field(opts, "smooth").value_or(App::instance().smooth_scroll());
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            lr_doc_view_scroll(LR_DOC_VIEW(bv->widget), dx, dy, smooth);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_set_zoom(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); double factor = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        if (!std::isfinite(factor)) { throw std::runtime_error("doc/zoom/set: factor must be finite");
        }
        double prev_zoom = buf->default_zoom;
        buf->default_zoom = std::clamp(factor, App::instance().zoom_min(), App::instance().zoom_max());
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            lr_doc_view_set_zoom(LR_DOC_VIEW(bv->widget), buf->default_zoom);
        } else if (std::abs(buf->default_zoom - prev_zoom) > 1e-6) {
            App::instance().fire_hook("on-zoom", jhelp::make_id(bid), buf->default_zoom);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_fit(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *mode_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    return jhelp::safe_cfun([&]() -> Janet { std::string m = mode_kw ? mode_kw : "fit-width";
        FitMode fm = FitMode::FitWidth; if (m == "original") fm = FitMode::Original;
        else if (m == "fit-width") fm = FitMode::FitWidth;
        else if (m == "fit-height") fm = FitMode::FitHeight;
        else if (m == "best-fit") fm = FitMode::BestFit;
        else if (m == "fit-content") fm = FitMode::FitContent;
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            lr_doc_view_fit(LR_DOC_VIEW(bv->widget), fm);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_set_recolor(int32_t argc, Janet *argv) { janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *mode_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet opts = argc >= 3 ? argv[2] : janet_wrap_nil(); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf) return janet_wrap_nil();
        std::string m = mode_kw ? mode_kw : ""; if (m == "dark") {
            buf->doc_recolor = DocRecolorMode::Dark; buf->recolor_bg = {0.0706f, 0.0706f, 0.0706f, 1.0f};
            buf->recolor_fg = {0.9176f, 0.9176f, 0.9176f, 1.0f};
        } else if (m == "sepia") { buf->doc_recolor = DocRecolorMode::Sepia;
            buf->recolor_bg = {0.9569f, 0.9255f, 0.8471f, 1.0f}; buf->recolor_fg = {0.2314f, 0.1843f, 0.1373f, 1.0f};
        } else { buf->doc_recolor = DocRecolorMode::None;
        }
        if (auto bg = jhelp::opt_string_field(opts, "bg")) parse_hex_color(*bg, buf->recolor_bg);
        if (auto fg = jhelp::opt_string_field(opts, "fg")) parse_hex_color(*fg, buf->recolor_fg);
        if (auto ct = jhelp::opt_number_field(opts, "contrast")) buf->recolor_contrast = static_cast<float>(*ct);
        App::instance().redraw_buffer_panes(bid); return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_set_view_opts(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    Janet opts = argv[0]; return jhelp::safe_cfun([&]() -> Janet {
        // No policy clamping here: limits are Janet's (runtime/config.janet).
        // App::set_view_opts only keeps the range finite, positive and ordered.
        double zmin = jhelp::opt_number_field(opts, "zoom-min").value_or(App::instance().zoom_min());
        double zmax = jhelp::opt_number_field(opts, "zoom-max").value_or(App::instance().zoom_max());
        double zstep = jhelp::opt_number_field(opts, "zoom-step").value_or(App::instance().zoom_step());
        bool wzc = jhelp::opt_bool_field(opts, "wheel-zoom-on-cursor").value_or(App::instance().wheel_zoom_on_cursor());
        bool smooth = jhelp::opt_bool_field(opts, "smooth-scroll").value_or(App::instance().smooth_scroll());
        App::instance().set_view_opts(zmin, zmax, wzc, smooth, zstep); return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_set_epub_layout(int32_t argc, Janet *argv) { janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0); Janet opts = argv[1];
    Janet cb_val = jhelp::opt_callback(argc, argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf || !buf->doc) return janet_wrap_false();
        float lw = static_cast<float>(jhelp::opt_number_field(opts, "width").value_or(595.0));
        float lh = static_cast<float>(jhelp::opt_number_field(opts, "height").value_or(842.0));
        float lem = static_cast<float>(jhelp::opt_number_field(opts, "font-size").value_or(14.0));
        bool use_doc_css = !jhelp::opt_bool_field(opts, "ignore-publisher-css").value_or(false);
        std::string css = jhelp::opt_string_field(opts, "css").value_or("");

        uint64_t cb_id = MainCallbackStore::instance().store(cb_val); buf->doc->set_epub_css_async(
            css, lw, lh, lem, use_doc_css, App::instance().worker_pool(), [bid, cb_id](bool ok, std::string err) {
                App::instance().redraw_buffer_panes(bid); JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *fn = cb.as_function()) { Janet args[2] = {janet_wrap_boolean(ok ? 1 : 0),
                                     err.empty() ? janet_wrap_nil() : jhelp::make_str(err)};
                    JanetVm::instance().pcall(fn, 2, args);
                }
            }); return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_render_region(int32_t argc, Janet *argv) { janet_fixarity(argc, 5);
    BufId bid = janet_getuinteger64(argv, 0); int page = janet_getinteger(argv, 1);
    Janet bbox_val = argv[2]; double scale = janet_getnumber(argv, 3);
    JanetFunction *fn = janet_getfunction(argv, 4); Janet cb_val = janet_wrap_function(fn);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();
        const Janet *coords = nullptr; int32_t clen = 0;
        if (!janet_indexed_view(bbox_val, &coords, &clen) || clen < 4) {
            throw std::runtime_error("doc/region/render expects [x0 y0 x1 y1] bbox");
        }
        RectF bbox{ static_cast<float>(jhelp::checked_bbox_coord(coords, 0, "doc/region/render")),
            static_cast<float>(jhelp::checked_bbox_coord(coords, 1, "doc/region/render")),
            static_cast<float>(jhelp::checked_bbox_coord(coords, 2, "doc/region/render")),
            static_cast<float>(jhelp::checked_bbox_coord(coords, 3, "doc/region/render")),
        };
        DocRecolorMode rec_mode = buf->doc_recolor; RgbaColor rec_bg = buf->recolor_bg;
        RgbaColor rec_fg = buf->recolor_fg; float rec_contrast = buf->recolor_contrast;

        uint64_t cb_id = MainCallbackStore::instance().store(cb_val); buf->doc->render_region_async(
            page, bbox, static_cast<float>(scale), App::instance().worker_pool(),
            [cb_id, rec_mode, rec_bg, rec_fg, rec_contrast](GBytes *bytes, int w, int h, std::string err) {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id); if (!bytes) {
                    if (JanetFunction *f = cb.as_function()) { Janet args[2] = {janet_wrap_nil(), jhelp::make_str(err)};
                        JanetVm::instance().pcall(f, 2, args);
                    }
                    return;
                }
                GdkTexture *tex = nullptr; if (rec_mode != DocRecolorMode::None) { gsize nbytes = 0;
                    const uint8_t *src = static_cast<const uint8_t *>(g_bytes_get_data(bytes, &nbytes));
                    std::vector<uint8_t> recolored(nbytes); std::memcpy(recolored.data(), src, nbytes);
                    DocRecolorParams params = compute_doc_recolor_params(
                        rec_bg.r, rec_bg.g, rec_bg.b, rec_fg.r, rec_fg.g, rec_fg.b, rec_contrast);
                    apply_doc_recolor_rgba(recolored.data(), nbytes, params); g_bytes_unref(bytes);
                    GBytes *rec_bytes = g_bytes_new(recolored.data(), recolored.size()); tex = gdk_memory_texture_new(
                        w, h, GDK_MEMORY_R8G8B8A8, rec_bytes, static_cast<gsize>(w) * 4); g_bytes_unref(rec_bytes);
                } else { tex = gdk_memory_texture_new(
                        w, h, GDK_MEMORY_R8G8B8A8, bytes, static_cast<gsize>(w) * 4); g_bytes_unref(bytes);
                }
                TexId tid = App::instance().register_texture(tex); JanetTable *meta = janet_table(2);
                janet_table_put(meta, janet_ckeywordv("w"), janet_wrap_number(w));
                janet_table_put(meta, janet_ckeywordv("h"), janet_wrap_number(h));
                if (JanetFunction *f = cb.as_function()) {
                    Janet args[2] = {jhelp::make_id(tid), janet_wrap_table(meta)};
                    JanetVm::instance().pcall(f, 2, args);
                }
            }); return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_extract_cover(int32_t argc, Janet *argv) { janet_arity(argc, 3, 4);
    const char *src_c = janet_getcstring(argv, 0); const char *out_c = janet_getcstring(argv, 1);
    int target_h = argc >= 4 ? janet_getinteger(argv, 2) : 240;
    JanetFunction *fn = janet_getfunction(argv, argc >= 4 ? 3 : 2); Janet cb_val = janet_wrap_function(fn);
    return jhelp::safe_cfun([&]() -> Janet { std::string src = src_c ? src_c : "";
        std::string out_p = out_c ? out_c : "";
        JobId jid = JobRegistry::instance().create_job("cover: " + out_p);
        auto cancel = JobRegistry::instance().cancel_token(jid);
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        extract_document_cover_async(src, out_p, target_h, App::instance().worker_pool(),
            [jid, cancel, cb_id](bool ok, std::string out_path) {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if ((cancel && cancel->load(std::memory_order_acquire)) ||
                    JobRegistry::instance().is_cancelled(jid)) {
                    return;
                }
                if (ok) JobRegistry::instance().complete(jid, jhelp::make_str(out_path));
                else JobRegistry::instance().fail(jid, "cover extraction failed: " + out_path);
                if (JanetFunction *f = cb.as_function()) {
                    Janet args[2] = {janet_wrap_boolean(ok ? 1 : 0), jhelp::make_str(out_path)};
                    JanetVm::instance().pcall(f, 2, args);
                }
            }, cancel);
        return jhelp::make_id(jid);
    });
}

extern "C" Janet cfun_doc_toc(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf || !buf->doc) return janet_wrap_array(janet_array(0));
        return toc_to_janet(buf->doc->toc());
    });
}

extern "C" Janet cfun_doc_search(int32_t argc, Janet *argv) { janet_arity(argc, 3, 4);
    BufId bid = janet_getuinteger64(argv, 0); JanetByteView q_bv = janet_getbytes(argv, 1);
    Janet opts = janet_wrap_nil(); Janet cb_val = janet_wrap_nil();
    if (argc == 3) { cb_val = janet_wrap_function(janet_getfunction(argv, 2));
    } else { opts = argv[2]; cb_val = janet_wrap_function(janet_getfunction(argv, 3));
    }
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();

        SearchOptions sopts; if (auto cm = jhelp::opt_string_field(opts, "case-mode")) {
            if (*cm == "insensitive") sopts.case_mode = SearchCaseMode::Insensitive;
            else if (*cm == "sensitive") sopts.case_mode = SearchCaseMode::Sensitive;
            else sopts.case_mode = SearchCaseMode::SmartCase;
        }
        if (auto rx = jhelp::opt_bool_field(opts, "regex")) { sopts.regex = *rx;
        }
        if (auto mr = jhelp::opt_number_field(opts, "max-results")) {
            sopts.max_results = static_cast<size_t>(
                jhelp::bounded_number(*mr, 1.0, static_cast<double>(limits::kSearchMaxResults),
                                      static_cast<double>(limits::search_max_results())));
        }

        std::string query(reinterpret_cast<const char *>(q_bv.bytes), static_cast<size_t>(q_bv.len));
        JobId jid = JobRegistry::instance().create_job("search: " + query);
        auto cancel = JobRegistry::instance().cancel_token(jid);
        sopts.cancel = cancel;
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        buf->doc->search_async(
            query, sopts, App::instance().worker_pool(), [jid, cancel, cb_id](std::vector<SearchHit> hits) {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if ((cancel && cancel->load(std::memory_order_acquire)) ||
                    JobRegistry::instance().is_cancelled(jid)) {
                    return;
                }
                JanetArray *arr = janet_array(static_cast<int32_t>(hits.size())); for (const auto &h : hits) {
                    Janet bbox[4] = { janet_wrap_number(h.bbox.x0),
                        janet_wrap_number(h.bbox.y0), janet_wrap_number(h.bbox.x1), janet_wrap_number(h.bbox.y1),
                    };
                    JanetTable *row = janet_table(3);
                    janet_table_put(row, janet_ckeywordv("page"), janet_wrap_number(h.page));
                    janet_table_put(row, janet_ckeywordv("bbox"), janet_wrap_tuple(janet_tuple_n(bbox, 4)));
                    janet_table_put(row, janet_ckeywordv("snippet"), jhelp::make_str(h.snippet));
                    janet_array_push(arr, janet_wrap_table(row));
                }
                Janet jarg = janet_wrap_array(arr);
                JobRegistry::instance().complete(jid, jarg);
                if (JanetFunction *f = cb.as_function()) {
                    JanetVm::instance().pcall(f, 1, &jarg);
                }
            }); return jhelp::make_id(jid);
    });
}

extern "C" Janet cfun_doc_stext_range(int32_t argc, Janet *argv) { janet_fixarity(argc, 4);
    BufId bid = janet_getuinteger64(argv, 0); int page = janet_getinteger(argv, 1);
    int start_idx = janet_getinteger(argv, 2); int end_idx = janet_getinteger(argv, 3);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_nil();
        auto r = buf->doc->stext_range(page, start_idx, end_idx);
        JanetArray *quads = janet_array(static_cast<int32_t>(r.quads.size())); for (const auto &q : r.quads) {
            Janet coords[4] = { janet_wrap_number(q.x0), janet_wrap_number(q.y0), janet_wrap_number(q.x1),
                janet_wrap_number(q.y1),
            };
            janet_array_push(quads, janet_wrap_tuple(janet_tuple_n(coords, 4)));
        }
        JanetTable *out = janet_table(3); janet_table_put(out, janet_ckeywordv("text"), jhelp::make_str(r.text));
        janet_table_put(out, janet_ckeywordv("quads"), janet_wrap_array(quads));
        janet_table_put(out, janet_ckeywordv("total"), janet_wrap_number(r.total_chars)); return janet_wrap_table(out);
    });
}

extern "C" Janet cfun_doc_stext_hit(int32_t argc, Janet *argv) { janet_fixarity(argc, 4);
    BufId bid = janet_getuinteger64(argv, 0); int page = janet_getinteger(argv, 1);
    float px = static_cast<float>(janet_getnumber(argv, 2)); float py = static_cast<float>(janet_getnumber(argv, 3));
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_nil();
        return stext_hit_to_janet(buf->doc->stext_hit_test(page, px, py));
    });
}

extern "C" Janet cfun_doc_stext_char(int32_t argc, Janet *argv) { janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0); int page = janet_getinteger(argv, 1);
    int char_idx = janet_getinteger(argv, 2); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf || !buf->doc) return janet_wrap_nil();
        return stext_hit_to_janet(buf->doc->stext_char_info(page, char_idx));
    });
}

extern "C" Janet cfun_doc_stext_words(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); int page = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_array(janet_array(0));
        auto words = buf->doc->stext_words(page); JanetArray *arr = janet_array(static_cast<int32_t>(words.size()));
        for (const auto &w : words) { JanetArray *bboxes = janet_array(static_cast<int32_t>(w.bboxes.size()));
            for (const auto &b : w.bboxes) { Janet coords[4] = { janet_wrap_number(b.x0), janet_wrap_number(b.y0),
                    janet_wrap_number(b.x1), janet_wrap_number(b.y1),
                };
                janet_array_push(bboxes, janet_wrap_tuple(janet_tuple_n(coords, 4)));
            }
            JanetTable *row = janet_table(6); janet_table_put(row, janet_ckeywordv("idx"), janet_wrap_number(w.idx));
            janet_table_put(row, janet_ckeywordv("page"), janet_wrap_number(w.page));
            janet_table_put(row, janet_ckeywordv("block"), janet_wrap_number(w.block));
            janet_table_put(row, janet_ckeywordv("line"), janet_wrap_number(w.line));
            janet_table_put(row, janet_ckeywordv("text"), jhelp::make_str(w.text));
            janet_table_put(row, janet_ckeywordv("bboxes"), janet_wrap_array(bboxes));
            janet_array_push(arr, janet_wrap_table(row));
        }
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_doc_links(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); int page = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_array(janet_array(0));
        auto links = buf->doc->links(page); JanetArray *arr = janet_array(static_cast<int32_t>(links.size()));
        for (const auto &l : links) { Janet bbox[4] = { janet_wrap_number(l.x0), janet_wrap_number(l.y0),
                janet_wrap_number(l.x1), janet_wrap_number(l.y1),
            };
            JanetTable *t = janet_table(6);
            janet_table_put(t, janet_ckeywordv("bbox"), janet_wrap_tuple(janet_tuple_n(bbox, 4)));
            janet_table_put(t, janet_ckeywordv("target"), jhelp::make_str(l.uri));
            janet_table_put(t, janet_ckeywordv("external"), janet_wrap_boolean(l.external ? 1 : 0));
            if (l.dest_page > 0) { janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(l.dest_page));
                janet_table_put(t, janet_ckeywordv("dest-x"), janet_wrap_number(l.dest_x));
                janet_table_put(t, janet_ckeywordv("dest-y"), janet_wrap_number(l.dest_y));
            }
            janet_array_push(arr, janet_wrap_table(t));
        }
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_doc_reload(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    BufId bid = janet_getuinteger64(argv, 0); Janet cb_val = jhelp::opt_callback(argc, argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();

        if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
            uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
            std::string doc_path = buf->canonical_path;
            buf->doc->reload_async(App::instance().worker_pool(), [bid, cb_id, doc_path](bool ok, std::string err) {
                std::string resolved_path = doc_path;
                if (auto b = App::instance().get_buffer(bid)) {
                    resolved_path = b->canonical_path;
                    if (ok) {
                        for (BufferView *bv : BufferViewRegistry::instance().views_for_buffer(bid)) {
                            if (bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
                                lr_doc_view_on_reloaded(LR_DOC_VIEW(bv->widget));
                            }
                        }
                    }
                }
                if (ok) {
                    App::instance().redraw_buffer_panes(bid);
                    App::instance().fire_hook("on-doc-load", jhelp::make_id(bid), resolved_path);
                } else {
                    App::instance().log_to_janet("error", "doc reload failed (" + resolved_path + "): " + err);
                    App::instance().fire_hook("on-doc-load-error", jhelp::make_id(bid), resolved_path, err);
                }
                JanetRoot cb = MainCallbackStore::instance().take(cb_id); if (JanetFunction *fn = cb.as_function()) {
                    Janet args[2] = {janet_wrap_boolean(ok ? 1 : 0),
                                     err.empty() ? janet_wrap_nil() : jhelp::make_str(err)};
                    JanetVm::instance().pcall(fn, 2, args);
                }
            }); return janet_wrap_true();
        }

        std::string err; if (!buf->doc->reload(err)) {
            App::instance().log_to_janet("error", "doc reload failed (" + buf->canonical_path + "): " + err);
            App::instance().fire_hook("on-doc-load-error", jhelp::make_id(bid), buf->canonical_path, err);
            throw std::runtime_error("doc/lifecycle/reload: " + err);
        }
        for (BufferView *bv : BufferViewRegistry::instance().views_for_buffer(bid)) {
            if (bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
                lr_doc_view_on_reloaded(LR_DOC_VIEW(bv->widget));
            }
        }
        App::instance().redraw_buffer_panes(bid);
        App::instance().fire_hook("on-doc-load", jhelp::make_id(bid), buf->canonical_path);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_set_magnifier(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); bool active = janet_truthy(argv[1]);
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_false();
        for (BufferView *bv : BufferViewRegistry::instance().views_for_buffer(bid)) {
            if (bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
                lr_doc_view_set_magnifier(LR_DOC_VIEW(bv->widget), active);
            }
        }
        App::instance().redraw_buffer_panes(bid); return janet_wrap_boolean(active ? 1 : 0);
    });
}

extern "C" Janet cfun_doc_magnifier_active(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            return janet_wrap_boolean(lr_doc_view_magnifier_active(LR_DOC_VIEW(bv->widget)) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_doc_set_magnifier_opts(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    Janet opts = argv[0]; return jhelp::safe_cfun([&]() -> Janet {
        double radius = jhelp::opt_number_field(opts, "radius").value_or(App::instance().mag_radius());
        double zoom = jhelp::opt_number_field(opts, "zoom").value_or(App::instance().mag_zoom());
        RgbaColor col = App::instance().mag_border_color(); RgbaColor *col_ptr = nullptr;
        if (auto cstr = jhelp::opt_string_field(opts, "border-color")) {
            if (parse_hex_color(*cstr, col)) col_ptr = &col;
        }
        float bw = static_cast<float>(
            jhelp::opt_number_field(opts, "border-width").value_or(static_cast<double>(App::instance().mag_border_width())));
        App::instance().set_magnifier_opts(radius, zoom, col_ptr, bw);
        for (BufId bid : App::instance().list_buffers()) {
            if (auto b = App::instance().get_buffer(bid); b && b->type == BufType::Document) {
                App::instance().redraw_buffer_panes(bid);
            }
        }
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_selection_color_set(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    Janet arg = argv[0]; bool is_opts = janet_checktype(arg, JANET_TABLE) || janet_checktype(arg, JANET_STRUCT);
    return jhelp::safe_cfun([&]() -> Janet { RgbaColor col = App::instance().selection_color();
        if (is_opts) { if (auto hex = jhelp::opt_string_field(arg, "color")) {
                parse_hex_color(*hex, col); // #RRGGBB or #RRGGBBAA; invalid values are ignored
            }
            if (auto a = jhelp::opt_number_field(arg, "alpha")) { col.a = static_cast<float>(*a);
            }
        } else { parse_hex_color(jhelp::to_std_string(arg), col);
        }
        App::instance().set_selection_color(col); for (BufId bid : App::instance().list_buffers()) {
            if (auto b = App::instance().get_buffer(bid); b && b->type == BufType::Document) {
                App::instance().redraw_buffer_panes(bid);
            }
        }
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_hover_delay_set(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    double ms = janet_getnumber(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        App::instance().set_hover_delay_ms((int)jhelp::bounded_number(ms, 0, 60000, 250)); return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_ocr_opts_set(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    Janet opts = argv[0]; return jhelp::safe_cfun([&]() -> Janet {
        if (auto d = jhelp::opt_number_field(opts, "min-drag")) { App::instance().set_ocr_min_drag(*d);
        }
        if (auto hex = jhelp::opt_string_field(opts, "fill-color")) { RgbaColor col{};
            if (parse_hex_color(*hex, col)) App::instance().set_ocr_fill_color(col);
        }
        if (auto hex = jhelp::opt_string_field(opts, "border-color")) { RgbaColor col{};
            if (parse_hex_color(*hex, col)) App::instance().set_ocr_border_color(col);
        }
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_select_region(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); Janet cb = argv[1]; return jhelp::safe_cfun([&]() -> Janet {
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            lr_doc_view_start_region_select(LR_DOC_VIEW(bv->widget), cb); return janet_wrap_true();
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_doc_cancel_region_select(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf) return janet_wrap_false();
        bool any = false;
        for (BufferView *bv : BufferViewRegistry::instance().views_for_buffer(bid)) {
            if (bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
                if (lr_doc_view_region_select_active(LR_DOC_VIEW(bv->widget))) any = true;
                lr_doc_view_cancel_region_select(LR_DOC_VIEW(bv->widget));
            }
        }
        return janet_wrap_boolean(any ? 1 : 0);
    });
}

// ---------- canvas/* ----------

extern "C" Janet cfun_canvas_draw(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); Janet ops = argv[1];
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        buf->canvas_ops = parse_canvas_ops(ops); App::instance().redraw_buffer_panes(bid); return janet_wrap_nil();
    });
}

extern "C" Janet cfun_canvas_size(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_number(buf ? buf->canvas_w : 0));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_number(buf ? buf->canvas_h : 0));
        return janet_wrap_table(t);
    });
}

// (canvas/pointer &opt frame-id) -> {:x :y :inside}
// Main-thread only. Reads the motion-controller state of the focused canvas
// view of the selected frame (current frame when frame-id is omitted).
extern "C" Janet cfun_canvas_pointer(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    FrameId fid = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL))
        ? static_cast<FrameId>(janet_getuinteger64(argv, 0)) : 0; return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = fid ? App::instance().get_frame(fid) : App::instance().current_frame();
        LispReadCanvasView *view = nullptr; if (f) {
            if (BufferView *bv = BufferViewRegistry::instance().find_for_pane(f->focused_pane())) {
                if (bv->widget && LR_IS_CANVAS_VIEW(bv->widget)) { view = LR_CANVAS_VIEW(bv->widget); }
            }
        }
        CanvasPointerState state = view ? lr_canvas_view_pointer(view) : CanvasPointerState{};
        JanetTable *t = janet_table(3); janet_table_put(t, janet_ckeywordv("x"), janet_wrap_number(state.x));
        janet_table_put(t, janet_ckeywordv("y"), janet_wrap_number(state.y));
        janet_table_put(t, janet_ckeywordv("inside"), janet_wrap_boolean(state.inside ? 1 : 0));
        return janet_wrap_table(t);
    });
}

// ---------- list/* ----------

extern "C" Janet cfun_list_set_items(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); Janet items_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->list_store) return janet_wrap_nil();

        const Janet *items = nullptr; int32_t len = 0; if (!janet_indexed_view(items_val, &items, &len)) {
            throw std::runtime_error("list/items/set expects array or tuple");
        }

        std::vector<gpointer> gitems; gitems.reserve(static_cast<size_t>(len));
        for (int32_t i = 0; i < len; ++i) { Janet v = items[i];
            std::string id, section, title, sub, meta, thumb; double progress = 0.0;
            if (janet_checktype(v, JANET_TABLE) || janet_checktype(v, JANET_STRUCT)) {
                if (auto s = jhelp::opt_string_field(v, "id")) id = *s;
                else if (auto n = jhelp::opt_number_field(v, "id")) id = std::to_string((int64_t)jhelp::bounded_number(*n, 0, (double)std::numeric_limits<int64_t>::max(), 0));
                if (auto s = jhelp::opt_string_field(v, "section")) section = *s;
                if (auto s = jhelp::opt_string_field(v, "title")) title = *s;
                if (auto s = jhelp::opt_string_field(v, "sub")) sub = *s;
                else if (auto a = jhelp::opt_string_field(v, "author")) sub = *a;
                if (auto s = jhelp::opt_string_field(v, "meta")) meta = *s;
                if (auto s = jhelp::opt_string_field(v, "thumb-path")) thumb = *s;
                if (auto p = jhelp::opt_number_field(v, "progress")) progress = *p;
            } else { title = jhelp::to_std_string(v);
            }
            gitems.push_back(lr_list_item_new(id, title, sub, meta, thumb, progress, v, section));
        }

        guint old_n = g_list_model_get_n_items(G_LIST_MODEL(buf->list_store));
        g_list_store_splice(buf->list_store, 0, old_n, gitems.data(), static_cast<guint>(gitems.size()));
        for (gpointer p : gitems) g_object_unref(p);
        if (buf->list_sectioned) { App::instance().redraw_buffer_panes(bid);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_set_layout(int32_t argc, Janet *argv) { janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *kind = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet opts = argc >= 3 ? argv[2] : janet_wrap_nil(); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf) return janet_wrap_nil();
        std::string k = kind ? kind : ""; if (k == "sectioned-grid") {
            buf->type = BufType::Grid; buf->list_sectioned = true;
        } else if (k == "sectioned-list") { buf->type = BufType::List; buf->list_sectioned = true;
        } else if (k == "grid") { buf->type = BufType::Grid; buf->list_sectioned = false;
        } else { buf->type = BufType::List; buf->list_sectioned = false;
        }
        if (auto c = jhelp::opt_number_field(opts, "cols")) buf->grid_cols = std::max(1, (int)jhelp::bounded_number(*c, 1, 64, 4));
        if (auto th = jhelp::opt_number_field(opts, "thumb-h")) buf->thumb_h = std::max(32, (int)jhelp::bounded_number(*th, 32, 4096, 220));
        App::instance().redraw_buffer_panes(bid); return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_on_activate(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); Janet cb = argv[1]; return jhelp::safe_cfun([&]() -> Janet {
        if (auto buf = App::instance().get_buffer(bid)) buf->list_on_activate.reset(cb);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_on_select(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); Janet cb = argv[1]; return jhelp::safe_cfun([&]() -> Janet {
        if (auto buf = App::instance().get_buffer(bid)) buf->list_on_select.reset(cb);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_move_selection_2d(int32_t argc, Janet *argv) { janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0); int dx = janet_getinteger(argv, 1);
    int dy = janet_getinteger(argv, 2); return jhelp::safe_cfun([&]() -> Janet {
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_LIST_VIEW(bv->widget)) {
            lr_list_view_move_selection_2d(LR_LIST_VIEW(bv->widget), dx, dy);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_activate_selected(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_LIST_VIEW(bv->widget)) {
            lr_list_view_activate_selected(LR_LIST_VIEW(bv->widget));
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_select_index(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); int idx = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_LIST_VIEW(bv->widget)) {
            lr_list_view_select_index(LR_LIST_VIEW(bv->widget), idx);
        }
        return janet_wrap_nil();
    });
}

// (list/selection/current &opt buf-id) -> integer | nil
// Synchronous read of the focused GtkListView/GridView/FlowBox selection.
extern "C" Janet cfun_list_selection_current(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    BufId bid = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL)) ? static_cast<BufId>(janet_getuinteger64(argv, 0))
        : 0; return jhelp::safe_cfun([&]() -> Janet { BufferView *bv = nullptr; if (bid) {
            bv = active_view_for_buffer(bid);
        } else if (Frame *f = App::instance().current_frame()) {
            bv = BufferViewRegistry::instance().find_for_pane(f->focused_pane());
        }
        if (!bv || !bv->widget || !LR_IS_LIST_VIEW(bv->widget)) { return janet_wrap_nil();
        }
        int idx = lr_list_view_current_selection(LR_LIST_VIEW(bv->widget));
        return idx < 0 ? janet_wrap_nil() : janet_wrap_number(idx);
    });
}

extern "C" Janet cfun_list_scroll_page(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); double pages = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_LIST_VIEW(bv->widget)) {
            lr_list_view_scroll_page(LR_LIST_VIEW(bv->widget), pages);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_jump_section(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0); int delta = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_LIST_VIEW(bv->widget)) {
            lr_list_view_jump_section(LR_LIST_VIEW(bv->widget), delta);
        }
        return janet_wrap_nil();
    });
}

// ---------- overlay/* ----------

namespace {

int clamp_placement_int(Janet v, int lo, int hi, int fallback) {
    if (!janet_checktype(v, JANET_NUMBER)) return fallback;
    return static_cast<int>(std::llround(jhelp::bounded_number(janet_unwrap_number(v), lo, hi, fallback)));
}

int parse_opt_size_field(Janet tbl, const char *k1, const char *k2) {
    Janet v = jhelp::opt_field(tbl, k1);
    if (janet_checktype(v, JANET_NIL) && k2) v = jhelp::opt_field(tbl, k2);
    if (janet_checktype(v, JANET_NIL)) return -1;
    if (janet_checktype(v, JANET_KEYWORD) || janet_checktype(v, JANET_STRING)) {
        if (jhelp::to_std_string(v) == "auto") return -1;
    }
    if (janet_checktype(v, JANET_NUMBER)) {
        return clamp_placement_int(v, 0, 16384, -1);
    }
    return -1;
}

UiEdge parse_placement_edge(std::string_view s) {
    if (s == "top") return UiEdge::Top;
    if (s == "bottom") return UiEdge::Bottom;
    if (s == "left") return UiEdge::Left;
    if (s == "right") return UiEdge::Right;
    if (s == "center") return UiEdge::Center;
    throw std::runtime_error("unknown placement :edge");
}

UiAlign parse_placement_align(std::string_view s) {
    if (s == "start") return UiAlign::Start;
    if (s == "center") return UiAlign::Center;
    if (s == "end") return UiAlign::End;
    throw std::runtime_error("unknown placement :align");
}

UiAnchorKind parse_placement_anchor_kw(std::string_view s) {
    if (s == "top") return UiAnchorKind::Top;
    if (s == "bottom") return UiAnchorKind::Bottom;
    if (s == "left") return UiAnchorKind::Left;
    if (s == "right") return UiAnchorKind::Right;
    if (s == "center") return UiAnchorKind::Center;
    if (s == "top-left") return UiAnchorKind::TopLeft;
    if (s == "top-right") return UiAnchorKind::TopRight;
    if (s == "bottom-left") return UiAnchorKind::BottomLeft;
    if (s == "bottom-right") return UiAnchorKind::BottomRight;
    if (s == "cursor") return UiAnchorKind::Cursor;
    if (s == "point") return UiAnchorKind::Point;
    throw std::runtime_error("unknown placement :anchor");
}

UiPlacement parse_ui_placement(Janet v) {
    UiPlacement p;
    if (!janet_checktype(v, JANET_TABLE) && !janet_checktype(v, JANET_STRUCT)) {
        return p;
    }

    Janet anc = jhelp::opt_field(v, "anchor");
    if (janet_checktype(anc, JANET_KEYWORD) || janet_checktype(anc, JANET_STRING)) {
        p.anchor = parse_placement_anchor_kw(jhelp::to_std_string(anc));
    } else if (janet_checktype(anc, JANET_TABLE) || janet_checktype(anc, JANET_STRUCT)) {
        p.anchor = UiAnchorKind::Node;
        if (auto nid = jhelp::opt_number_field(anc, "node")) {
            p.anchor_node = static_cast<NodeId>(jhelp::bounded_number(*nid, 0.0, 1e15, 0.0));
        }
        if (auto ed = jhelp::opt_string_field(anc, "edge")) {
            p.edge = parse_placement_edge(*ed);
            p.has_edge = true;
        }
        if (auto al = jhelp::opt_string_field(anc, "align")) {
            p.align = parse_placement_align(*al);
        }
    } else if (!janet_checktype(anc, JANET_NIL)) {
        throw std::runtime_error("invalid placement :anchor");
    }

    if (auto ed = jhelp::opt_string_field(v, "edge")) {
        p.edge = parse_placement_edge(*ed);
        p.has_edge = true;
    }
    if (auto al = jhelp::opt_string_field(v, "align")) {
        p.align = parse_placement_align(*al);
    }

    const Janet *arr = nullptr;
    int32_t len = 0;
    Janet off = jhelp::opt_field(v, "offset");
    if (janet_indexed_view(off, &arr, &len)) {
        if (len >= 1) p.offset_x = clamp_placement_int(arr[0], -16384, 16384, 0);
        if (len >= 2) p.offset_y = clamp_placement_int(arr[1], -16384, 16384, 0);
    }

    if (auto xv = jhelp::opt_number_field(v, "x")) {
        p.has_x = true;
        p.x = static_cast<int>(std::llround(jhelp::bounded_number(*xv, -16384, 16384, 0)));
    }
    if (auto yv = jhelp::opt_number_field(v, "y")) {
        p.has_y = true;
        p.y = static_cast<int>(std::llround(jhelp::bounded_number(*yv, -16384, 16384, 0)));
    }

    p.width = parse_opt_size_field(v, "width", "w");
    p.height = parse_opt_size_field(v, "height", "h");
    p.min_width = parse_opt_size_field(v, "min-width", nullptr);
    p.max_width = parse_opt_size_field(v, "max-width", nullptr);
    p.min_height = parse_opt_size_field(v, "min-height", nullptr);
    p.max_height = parse_opt_size_field(v, "max-height", nullptr);
    if (auto ew = jhelp::opt_number_field(v, "extra-width")) {
        p.extra_width = static_cast<int>(std::llround(jhelp::bounded_number(*ew, -4096, 4096, 0)));
    }

    Janet mv = jhelp::opt_field(v, "margin");
    if (janet_checktype(mv, JANET_NUMBER)) {
        int m = clamp_placement_int(mv, 0, 4096, 0);
        p.margin_top = p.margin_right = p.margin_bottom = p.margin_left = m;
    } else if (janet_indexed_view(mv, &arr, &len)) {
        if (len == 2) {
            int mx = clamp_placement_int(arr[0], 0, 4096, 0);
            int my = clamp_placement_int(arr[1], 0, 4096, 0);
            p.margin_left = p.margin_right = mx;
            p.margin_top = p.margin_bottom = my;
        } else if (len >= 4) {
            p.margin_top = clamp_placement_int(arr[0], 0, 4096, 0);
            p.margin_right = clamp_placement_int(arr[1], 0, 4096, 0);
            p.margin_bottom = clamp_placement_int(arr[2], 0, 4096, 0);
            p.margin_left = clamp_placement_int(arr[3], 0, 4096, 0);
        }
    }

    if (auto fx = jhelp::opt_number_field(v, "fallback-x")) {
        p.has_fallback = true;
        p.fallback_x = static_cast<int>(std::llround(jhelp::bounded_number(*fx, -16384, 16384, 0)));
    }
    if (auto fy = jhelp::opt_number_field(v, "fallback-y-from-bottom")) {
        p.has_fallback = true;
        p.fallback_y_from_bottom = static_cast<int>(std::llround(jhelp::bounded_number(*fy, -16384, 16384, 0)));
    }
    if (auto fl = jhelp::opt_bool_field(v, "flip")) p.flip = *fl;
    if (auto zv = jhelp::opt_number_field(v, "z")) {
        p.z = static_cast<int>(std::llround(jhelp::bounded_number(*zv, -100000, 100000, 0)));
    }
    Janet pe = jhelp::opt_field(v, "pointer-events");
    if (janet_checktype(pe, JANET_KEYWORD) || janet_checktype(pe, JANET_STRING)) {
        p.pointer_events = (jhelp::to_std_string(pe) != "none");
    } else if (janet_checktype(pe, JANET_BOOLEAN)) {
        p.pointer_events = (janet_truthy(pe) != 0);
    }
    if (auto mo = jhelp::opt_bool_field(v, "modal")) p.modal = *mo;
    return p;
}

UiPropValue janet_to_ui_prop(Janet v) {
    switch (janet_type(v)) {
    case JANET_NIL: return std::monostate{};
    case JANET_BOOLEAN: return janet_truthy(v) != 0;
    case JANET_NUMBER: return janet_unwrap_number(v);
    case JANET_KEYWORD: return UiKeyword{jhelp::to_std_string(v)};
    case JANET_STRING:
    case JANET_SYMBOL:
    case JANET_BUFFER: return jhelp::to_std_string(v);
    default: throw std::runtime_error("ui/node: unsupported prop value type");
    }
}

Janet ui_prop_to_janet(const UiPropValue &v) {
    if (std::holds_alternative<std::monostate>(v)) return janet_wrap_nil();
    if (const auto *b = std::get_if<bool>(&v)) return janet_wrap_boolean(*b ? 1 : 0);
    if (const auto *d = std::get_if<double>(&v)) return janet_wrap_number(*d);
    if (const auto *s = std::get_if<std::string>(&v)) return jhelp::make_str(*s);
    if (const auto *kw = std::get_if<UiKeyword>(&v)) {
        return janet_keywordv(reinterpret_cast<const uint8_t *>(kw->name.data()),
                              static_cast<int32_t>(kw->name.size()));
    }
    return janet_wrap_nil();
}

std::vector<UiCanvasOp> parse_canvas_ops(Janet v) {
    std::vector<UiCanvasOp> ops;
    const Janet *arr = nullptr;
    int32_t len = 0;
    if (!janet_indexed_view(v, &arr, &len) || len <= 0) return ops;
    const int32_t capped = std::min<int32_t>(len, 4096);
    ops.reserve(static_cast<size_t>(capped));

    auto finite_num = [](Janet x, double &out) -> bool {
        if (!janet_checktype(x, JANET_NUMBER)) return false;
        double d = janet_unwrap_number(x);
        if (!std::isfinite(d)) return false;
        out = d;
        return true;
    };
    auto parse_col = [](Janet x, RgbaColor &col) {
        if (janet_checktype(x, JANET_STRING) || janet_checktype(x, JANET_KEYWORD) ||
            janet_checktype(x, JANET_SYMBOL)) {
            RgbaColor parsed{};
            if (parse_hex_color(jhelp::to_std_string(x), parsed)) {
                col = parsed;
            }
        }
    };

    for (int32_t i = 0; i < capped; ++i) {
        const Janet *row = nullptr;
        int32_t rlen = 0;
        if (!janet_indexed_view(arr[i], &row, &rlen) || rlen < 1) continue;
        std::string kind = jhelp::to_std_string(row[0]);
        UiCanvasOp op;
        if (kind == "clear") {
            op.kind = UiCanvasOp::Kind::Clear;
            if (rlen >= 2) parse_col(row[1], op.color);
            ops.push_back(op);
        } else if (kind == "rect" || kind == "rect-rel") {
            if (rlen < 5) continue;
            double x = 0.0, y = 0.0, w = 0.0, h = 0.0;
            if (!finite_num(row[1], x) || !finite_num(row[2], y) ||
                !finite_num(row[3], w) || !finite_num(row[4], h)) {
                continue;
            }
            op.kind = (kind == "rect-rel") ? UiCanvasOp::Kind::RectRel : UiCanvasOp::Kind::Rect;
            op.x = x;
            op.y = y;
            op.w = std::max(0.0, w);
            op.h = std::max(0.0, h);
            if (rlen >= 6) parse_col(row[5], op.color);
            ops.push_back(op);
        } else if (kind == "line" || kind == "line-rel") {
            if (rlen < 5) continue;
            double x0 = 0.0, y0 = 0.0, x1 = 0.0, y1 = 0.0;
            if (!finite_num(row[1], x0) || !finite_num(row[2], y0) ||
                !finite_num(row[3], x1) || !finite_num(row[4], y1)) {
                continue;
            }
            double lw = 1.0;
            if (rlen >= 6) finite_num(row[5], lw);
            op.kind = (kind == "line-rel") ? UiCanvasOp::Kind::LineRel : UiCanvasOp::Kind::Line;
            op.x = x0;
            op.y = y0;
            op.w = x1;
            op.h = y1;
            op.line_width = std::clamp(lw, 0.5, 1024.0);
            if (rlen >= 7) parse_col(row[6], op.color);
            ops.push_back(op);
        }
    }
    return ops;
}

bool is_migrated_overlay_mode(const std::string &mode) {
    return mode == "picker" || mode == "key-hints" || mode == "prompt" || mode == "password" ||
           mode == "command";
}

bool call_janet_overlay(const char *fn_name, int argc, Janet *argv, Janet *out) {
    if (!JanetVm::instance().is_ready()) return false;
    App::ScopedCallContext call_ctx(fn_name);
    return JanetVm::instance().call_global(fn_name, argc, argv, out);
}

} // namespace

extern "C" Janet cfun_overlay_open(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Janet opts = argv[0];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        FrameId fid = f->id();
        JanetRoot opts_root(opts);
        std::string mode_str = jhelp::opt_string_field(opts_root.get(), "mode").value_or("picker");
        if (is_migrated_overlay_mode(mode_str)) {
            if (f->overlay().is_open()) {
                f->overlay().close(false);
            }
            Janet args[2] = {jhelp::make_id(fid), opts_root.get()};
            Janet out = janet_wrap_nil();
            if (call_janet_overlay("ui/overlay/open!", 2, args, &out)) {
                return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
            }
            return janet_wrap_false();
        }
        Janet close_args[2] = {jhelp::make_id(fid), janet_wrap_false()};
        call_janet_overlay("ui/overlay/close!", 2, close_args, nullptr);
        f = App::instance().get_frame(fid);
        if (!f || f->is_closing()) return janet_wrap_false();

        f->overlay().open(fid, opts_root.get());
        Janet placement_val = jhelp::opt_field(opts_root.get(), "placement");
        if (janet_checktype(placement_val, JANET_NIL)) {
            Janet args[2] = {opts_root.get(), janet_wrap_number(static_cast<double>(f->overlay().default_width()))};
            Janet out = janet_wrap_nil();
            if (JanetVm::instance().call_global("ui/overlay/placement", 2, args, &out)) {
                placement_val = out;
            }
        }
        UiPlacement placement = parse_ui_placement(placement_val);
        f = App::instance().get_frame(fid);
        if (!f || f->is_closing()) return janet_wrap_false();
        if (NodeId ov_node = f->named_node("overlay")) {
            f->open_float(ov_node, placement);
        }
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_overlay_close(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_nil();
        FrameId fid = f->id();
        Janet args[2] = {jhelp::make_id(fid), janet_wrap_true()};
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/close!", 2, args, &out) && janet_truthy(out)) {
            return janet_wrap_nil();
        }
        f = App::instance().get_frame(fid);
        if (f && !f->is_closing() && f->overlay().is_open()) {
            f->overlay().close(true);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_is_open(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        if (f->overlay().is_open()) return janet_wrap_true();
        Janet arg = jhelp::make_id(f->id());
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/open?", 1, &arg, &out)) {
            return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_overlay_set_items(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    Janet items = argv[0];
    std::string counter = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? janet_getcstring(argv, 1) : "";
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_nil();
        JanetRoot items_root(items);
        if (f->overlay().is_open()) {
            f->overlay().set_items(items_root.get(), counter);
            return janet_wrap_nil();
        }
        Janet args[3] = {
            jhelp::make_id(f->id()),
            items_root.get(),
            counter.empty() ? janet_wrap_nil() : jhelp::make_str(counter),
        };
        call_janet_overlay("ui/overlay/set-items!", 3, args, nullptr);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_cycle_meta(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_nil();
        if (f->overlay().is_open()) {
            f->overlay().cycle_meta();
            return janet_wrap_nil();
        }
        Janet arg = jhelp::make_id(f->id());
        call_janet_overlay("ui/overlay/cycle-meta!", 1, &arg, nullptr);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_set_meta_style(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    return jhelp::safe_cfun([&]() -> Janet {
        std::string s = kw ? kw : "full";
        MetaMode mm = MetaMode::Full;
        if (s == "compact") mm = MetaMode::Compact;
        else if (s == "hidden") mm = MetaMode::Hidden;
        for (FrameId fid : App::instance().frame_ids()) {
            if (Frame *f = App::instance().get_frame(fid)) {
                f->overlay().set_meta_mode(mm);
            }
        }
        Janet arg = janet_ckeywordv(s.c_str());
        call_janet_overlay("ui/overlay/set-meta-style!", 1, &arg, nullptr);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_set_width(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int px = janet_getinteger(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        for (FrameId fid : App::instance().frame_ids()) {
            if (Frame *f = App::instance().get_frame(fid)) {
                f->overlay().set_default_width(px);
            }
        }
        Janet arg = janet_wrap_integer(px);
        call_janet_overlay("ui/overlay/set-default-width!", 1, &arg, nullptr);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_draw_page_layer(int32_t argc, Janet *argv) { janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *layer_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1)); Janet ops_val = argv[2];
    return jhelp::safe_cfun([&]() -> Janet { auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        std::string lname = layer_kw ? layer_kw : ""; auto ops = parse_page_layer_ops(ops_val);
        if (ops.empty()) { buf->page_layers.erase(lname);
        } else { buf->page_layers[lname] = std::move(ops);
        }
        App::instance().redraw_buffer_panes(bid); return janet_wrap_nil();
    });
}

// ---------- ui/* ----------

extern "C" Janet cfun_ui_set_headerline(int32_t argc, Janet *argv) { janet_fixarity(argc, 3);
    FrameId fid = janet_getuinteger64(argv, 0); const char *title = janet_getcstring(argv, 1);
    const char *chapter = janet_getcstring(argv, 2); return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) { f->set_headerline(title ? title : "", chapter ? chapter : "");
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_progress(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0); double frac = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet { if (Frame *f = App::instance().get_frame(fid)) { f->set_progress(frac);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_progress_ticks(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0); Janet ticks_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = App::instance().get_frame(fid); if (!f) return janet_wrap_nil();
        std::vector<double> ticks; const Janet *items = nullptr;
        int32_t len = 0; if (janet_indexed_view(ticks_val, &items, &len)) {
            ticks.reserve(static_cast<size_t>(len)); for (int32_t i = 0; i < len; ++i) {
                if (janet_checktype(items[i], JANET_NUMBER)) { ticks.push_back(janet_unwrap_number(items[i]));
                }
            }
        }
        f->set_progress_ticks(ticks); return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_modeline(int32_t argc, Janet *argv) { janet_arity(argc, 4, 5);
    FrameId fid = janet_getuinteger64(argv, 0); const char *l = janet_getcstring(argv, 1);
    const char *c = janet_getcstring(argv, 2); const char *r = janet_getcstring(argv, 3);
    bool is_markup = (argc >= 5 && janet_truthy(argv[4])); return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) { f->set_modeline(l ? l : "", c ? c : "", r ? r : "", is_markup);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_progress_colors(int32_t argc, Janet *argv) { janet_fixarity(argc, 4);
    FrameId fid = janet_getuinteger64(argv, 0); const char *trk = janet_getcstring(argv, 1);
    const char *fil = janet_getcstring(argv, 2); const char *tck = janet_getcstring(argv, 3);
    return jhelp::safe_cfun([&]() -> Janet { if (Frame *f = App::instance().get_frame(fid)) {
            RgbaColor c_trk{}, c_fil{}, c_tck{}; parse_hex_color(trk ? trk : "#3a3a3a", c_trk);
            parse_hex_color(fil ? fil : "#5fafff", c_fil); parse_hex_color(tck ? tck : "#00afaf", c_tck);
            f->set_progress_colors(c_trk, c_fil, c_tck);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_progress_ticks_visible(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0); bool vis = janet_truthy(argv[1]) != 0;
    return jhelp::safe_cfun([&]() -> Janet { if (Frame *f = App::instance().get_frame(fid)) {
            f->set_progress_ticks_visible(vis);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_sidebar_width(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0); int w = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f || f->is_closing()) return janet_wrap_nil();
        int clamped = std::clamp(w, 180, 640);
        if (JanetVm::instance().is_ready()) {
            Janet call_argv[2] = {jhelp::make_id(fid), janet_wrap_integer(clamped)};
            App::ScopedCallContext call_ctx("ui/sidebar/set-width!");
            JanetVm::instance().call_global("ui/sidebar/set-width!", 2, call_argv, nullptr);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_toggle_modeline(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    int explicit_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? (janet_truthy(argv[1]) ? 1 : 0) : -1;
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        bool next = explicit_val >= 0 ? (explicit_val == 1) : !f->is_modeline_visible(); f->set_modeline_visible(next);
        return janet_wrap_boolean(next ? 1 : 0);
    });
}

extern "C" Janet cfun_ui_set_sidebar(int32_t argc, Janet *argv) { janet_arity(argc, 2, 4);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *mode = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet data = argc >= 3 ? argv[2] : janet_wrap_nil();
    int active_idx = (argc >= 4 && !janet_checktype(argv[3], JANET_NIL)) ? janet_getinteger(argv, 3) : -1;
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f || f->is_closing()) return janet_wrap_nil();
        JanetRoot data_root(data);
        if (JanetVm::instance().is_ready()) {
            const char *m = mode ? mode : "none";
            Janet call_argv[4] = {
                jhelp::make_id(fid),
                janet_ckeywordv(m),
                data_root.get(),
                janet_wrap_integer(active_idx),
            };
            App::ScopedCallContext call_ctx("ui/sidebar/apply!");
            JanetVm::instance().call_global("ui/sidebar/apply!", 4, call_argv, nullptr);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_toggle_topbar(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    int explicit_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? (janet_truthy(argv[1]) ? 1 : 0) : -1;
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        bool next = explicit_val >= 0 ? (explicit_val == 1) : !f->is_topbar_visible(); f->set_topbar_visible(next);
        return janet_wrap_boolean(next ? 1 : 0);
    });
}

extern "C" Janet cfun_ui_set_audio_bar(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0); Janet opts = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f || f->is_closing()) return janet_wrap_nil();
        AudioBarState st = f->audio_bar_state();
        if (auto v = jhelp::opt_bool_field(opts, "visible")) st.visible = *v;
        if (auto p = jhelp::opt_bool_field(opts, "playing")) st.playing = *p;
        if (auto pos = jhelp::opt_number_field(opts, "pos-ms")) {
            st.pos_ms = static_cast<int64_t>(jhelp::bounded_number(*pos, 0, 1e12, 0));
        }
        if (auto dur = jhelp::opt_number_field(opts, "duration-ms")) {
            st.duration_ms = static_cast<int64_t>(jhelp::bounded_number(*dur, 0, 1e12, 0));
        }
        if (auto sp = jhelp::opt_number_field(opts, "speed")) {
            st.speed = jhelp::bounded_number(*sp, 0.5, 3.0, st.speed);
        }
        if (auto spk = jhelp::opt_string_field(opts, "speaker")) st.speaker = *spk;
        if (auto col = jhelp::opt_string_field(opts, "speaker-color")) st.speaker_color = *col;
        if (auto t = jhelp::opt_string_field(opts, "title")) st.title = *t;
        f->set_audio_bar_state(st);

        if (JanetVm::instance().is_ready()) {
            JanetTable *tbl = janet_table(8);
            JanetRoot tbl_root(janet_wrap_table(tbl));
            janet_table_put(tbl, janet_ckeywordv("visible"), janet_wrap_boolean(st.visible ? 1 : 0));
            janet_table_put(tbl, janet_ckeywordv("playing"), janet_wrap_boolean(st.playing ? 1 : 0));
            janet_table_put(tbl, janet_ckeywordv("pos-ms"), janet_wrap_number(static_cast<double>(st.pos_ms)));
            janet_table_put(tbl, janet_ckeywordv("duration-ms"), janet_wrap_number(static_cast<double>(st.duration_ms)));
            janet_table_put(tbl, janet_ckeywordv("speed"), janet_wrap_number(st.speed));
            janet_table_put(tbl, janet_ckeywordv("speaker"), jhelp::make_str(st.speaker));
            janet_table_put(tbl, janet_ckeywordv("speaker-color"), jhelp::make_str(st.speaker_color));
            janet_table_put(tbl, janet_ckeywordv("title"), jhelp::make_str(st.title));
            Janet call_argv[2] = {jhelp::make_id(fid), tbl_root.get()};
            App::ScopedCallContext call_ctx("ui/audio-bar/apply!");
            JanetVm::instance().call_global("ui/audio-bar/apply!", 2, call_argv, nullptr);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_on_audio_bar_action(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0); Janet cb_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f || f->is_closing()) return janet_wrap_nil();
        if (JanetVm::instance().is_ready()) {
            Janet fn_arg = janet_checktype(cb_val, JANET_FUNCTION) ? cb_val : janet_wrap_nil();
            JanetRoot fn_root(fn_arg);
            Janet call_argv[2] = {jhelp::make_id(fid), fn_root.get()};
            App::ScopedCallContext call_ctx("ui/audio-bar/set-action-cb!");
            JanetVm::instance().call_global("ui/audio-bar/set-action-cb!", 2, call_argv, nullptr);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_notify_logged(int32_t argc, Janet *argv) { janet_arity(argc, 2, 3);
    const char *level = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    const char *msg = janet_getcstring(argv, 1); Janet opts = argc >= 3 ? argv[2] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        int timeout_ms = (int)jhelp::bounded_number(jhelp::opt_number_field(opts, "timeout-ms").value_or(3000.0), 0, 600000, 3000);
        App::instance().log_to_janet(level ? level : "info", msg ? msg : "");
        bool shown = App::instance().show_toast(level ? level : "info", msg ? msg : "", timeout_ms);
        return janet_wrap_boolean(shown ? 1 : 0);
    });
}

extern "C" Janet cfun_ui_load_css(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    JanetByteView css = janet_getbytes(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        std::string s(reinterpret_cast<const char *>(css.bytes), static_cast<size_t>(css.len));
        App::instance().load_css(s); return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_popover_show(int32_t argc, Janet *argv) { janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0); Janet bbox_val = argv[1];
    Janet opts = argv[2]; return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame(); if (!f) return janet_wrap_false();

        double ax = 28.0, ay = 48.0, aw = 0.0, ah = 20.0; const Janet *coords = nullptr;
        int32_t clen = 0; if (janet_indexed_view(bbox_val, &coords, &clen) && clen >= 4) {
            RectF doc_r{ static_cast<float>(jhelp::checked_bbox_coord(coords, 0, "ui/popover/show")),
                static_cast<float>(jhelp::checked_bbox_coord(coords, 1, "ui/popover/show")),
                static_cast<float>(jhelp::checked_bbox_coord(coords, 2, "ui/popover/show")),
                static_cast<float>(jhelp::checked_bbox_coord(coords, 3, "ui/popover/show")),
            };
            int page = (int)jhelp::bounded_number(jhelp::opt_number_field(opts, "page").value_or(0.0), 0, 1000000, 0);
            if (auto buf = App::instance().get_buffer(bid); page <= 0 && buf) { page = buf->default_page;
            }
            if (BufferView *bv = active_view_for_buffer(bid); bv && bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
                graphene_rect_t wr{};
                if (lr_doc_view_page_rect_to_widget(LR_DOC_VIEW(bv->widget), std::max(1, page), doc_r, &wr)) {
                    graphene_rect_t mapped{};
                    if (gtk_widget_compute_bounds(bv->widget, GTK_WIDGET(f->root_overlay()), &mapped)) {
                        ax = mapped.origin.x + wr.origin.x; ay = mapped.origin.y + wr.origin.y;
                        aw = wr.size.width; ah = wr.size.height;
                    }
                }
            }
        }
        if (auto oaw = jhelp::opt_number_field(opts, "anchor-w")) aw = *oaw;
        if (auto oah = jhelp::opt_number_field(opts, "anchor-h")) ah = *oah;

        std::string text = jhelp::opt_string_field(opts, "text").value_or("");
        TexId tex_id = (TexId)jhelp::bounded_number(jhelp::opt_number_field(opts, "tex-id").value_or(0.0), 0, (double)std::numeric_limits<TexId>::max(), 0);
        int max_w = static_cast<int>( jhelp::opt_number_field(opts, "max-width")
                .value_or(jhelp::opt_number_field(opts, "max-w").value_or(640.0)));
        bool is_markup = jhelp::opt_bool_field(opts, "markup").value_or(false);
        bool center = jhelp::opt_bool_field(opts, "center").value_or(false);

        // Layout values are Janet-owned; see PopoverLayoutOpts for defaults.
        PopoverLayoutOpts layout;
        if (auto v = jhelp::opt_number_field(opts, "min-card-width")) layout.min_card_w = static_cast<int>(*v);
        if (auto v = jhelp::opt_number_field(opts, "min-card-height")) layout.min_card_h = static_cast<int>(*v);
        if (auto v = jhelp::opt_number_field(opts, "width-limit-min")) layout.width_limit_min = static_cast<int>(*v);
        if (auto v = jhelp::opt_number_field(opts, "width-limit-max")) layout.width_limit_max = static_cast<int>(*v);

        f->popover().show(ax, ay, aw, ah, text, tex_id, max_w, is_markup, center, layout); return janet_wrap_true();
    });
}

extern "C" Janet cfun_ui_popover_hide(int32_t argc, Janet *argv) { janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet { if (Frame *f = App::instance().current_frame()) { f->popover().hide();
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_popover_visible(int32_t argc, Janet *argv) { janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet { Frame *f = App::instance().current_frame();
        return janet_wrap_boolean(f && f->popover().is_visible() ? 1 : 0);
    });
}

extern "C" Janet cfun_ui_popover_scroll(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    double dy = janet_getnumber(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().current_frame()) { f->popover().scroll_by(dy); return janet_wrap_true();
        }
        return janet_wrap_false();
    });
}

// ---------- input/* ----------

extern "C" Janet cfun_input_mode(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { if (argc == 1 && !janet_checktype(argv[0], JANET_NIL)) {
            std::string mode = jhelp::to_std_string(argv[0]); App::instance().set_capture_mode(mode != "passthrough");
        }
        return janet_ckeywordv(App::instance().is_capture_mode() ? "capture" : "passthrough");
    });
}

extern "C" Janet cfun_input_clipboard_set(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    JanetByteView bv = janet_getbytes(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        std::string s(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len));
        App::instance().clipboard_set(s); return janet_wrap_nil();
    });
}

extern "C" Janet cfun_input_clipboard_get(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    Janet cb = jhelp::opt_callback(argc, argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (!janet_checktype(cb, JANET_NIL)) { App::instance().clipboard_get_async(cb); return janet_wrap_nil();
        }
        return jhelp::make_str(App::instance().clipboard_get_sync());
    });
}

// ---------- sys/* ----------

extern "C" Janet cfun_sys_db_exec(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    JanetByteView sql_bv = janet_getbytes(argv, 0); Janet params = argc >= 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::string sql(reinterpret_cast<const char *>(sql_bv.bytes), static_cast<size_t>(sql_bv.len)); std::string err;
        int64_t changes = 0, last_id = 0; if (!Database::instance().exec(sql, params, &changes, &last_id, err)) {
            throw std::runtime_error("db/sql/exec: " + err);
        }
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("changes"), janet_wrap_number(static_cast<double>(changes)));
        janet_table_put(t, janet_ckeywordv("last-id"), janet_wrap_number(static_cast<double>(last_id)));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_sys_db_query(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    JanetByteView sql_bv = janet_getbytes(argv, 0); Janet params = argc >= 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::string sql(reinterpret_cast<const char *>(sql_bv.bytes), static_cast<size_t>(sql_bv.len)); std::string err;
        Janet rows = janet_wrap_nil(); if (!Database::instance().query(sql, params, &rows, err)) {
            throw std::runtime_error("db/sql/query: " + err);
        }
        return rows;
    });
}

extern "C" Janet cfun_sys_job_spawn(int32_t argc, Janet *argv) { janet_arity(argc, 2, 4);
    const char *name = janet_getcstring(argv, 0); JanetFunction *task_fn = janet_getfunction(argv, 1);
    Janet on_prog = argc >= 3 ? argv[2] : janet_wrap_nil(); Janet on_done = argc >= 4 ? argv[3] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet { JobId jid = JobRegistry::instance().spawn_janet_job(
            name ? name : "job", janet_wrap_function(task_fn), on_prog, on_done); return jhelp::make_id(jid);
    });
}

extern "C" Janet cfun_sys_job_cancel(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JobId jid = janet_checktype(argv[0], JANET_NIL) ? 0 : janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (jid == 0) return janet_wrap_false();
        return janet_wrap_boolean(JobRegistry::instance().cancel(jid) ? 1 : 0);
    });
}

extern "C" Janet cfun_sys_job_cancelled_p(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JobId jid = janet_checktype(argv[0], JANET_NIL) ? 0 : janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (jid == 0) return janet_wrap_false();
        return janet_wrap_boolean(JobRegistry::instance().is_cancelled(jid) ? 1 : 0);
    });
}

Janet current_limits_table() {
    JanetTable *t = janet_table(8);
    janet_table_put(t, janet_ckeywordv("json-max-depth"), janet_wrap_number(limits::kJsonMaxDepth));
    janet_table_put(t, janet_ckeywordv("json-max-bytes"), janet_wrap_number(static_cast<double>(limits::json_max_bytes())));
    janet_table_put(t, janet_ckeywordv("http-max-bytes"), janet_wrap_number(static_cast<double>(limits::http_max_bytes())));
    janet_table_put(t, janet_ckeywordv("http-max-redirects"), janet_wrap_number(limits::kHttpMaxRedirects));
    janet_table_put(t, janet_ckeywordv("http-connect-timeout-ms"), janet_wrap_number(limits::kHttpConnectTimeoutMs));
    janet_table_put(t, janet_ckeywordv("http-total-timeout-ms"), janet_wrap_number(limits::kHttpTotalTimeoutMs));
    janet_table_put(t, janet_ckeywordv("search-max-results"), janet_wrap_number(static_cast<double>(limits::search_max_results())));
    return janet_wrap_table(t);
}

extern "C" Janet cfun_sys_limits_get(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet { return current_limits_table(); });
}

extern "C" Janet cfun_sys_limits_set(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Janet opts = argv[0];
    return jhelp::safe_cfun([&]() -> Janet {
        if (auto jmb = jhelp::opt_number_field(opts, "json-max-bytes")) {
            double c = jhelp::bounded_number(*jmb, 64.0, static_cast<double>(limits::kJsonMaxBytes),
                                             static_cast<double>(limits::kJsonMaxBytes));
            limits::set_json_max_bytes(static_cast<uint64_t>(c));
        }
        if (auto hmb = jhelp::opt_number_field(opts, "http-max-bytes")) {
            double c = jhelp::bounded_number(*hmb, 64.0, static_cast<double>(limits::kHttpMaxBytes),
                                             static_cast<double>(limits::kHttpMaxBytes));
            limits::set_http_max_bytes(static_cast<uint64_t>(c));
        }
        if (auto smr = jhelp::opt_number_field(opts, "search-max-results")) {
            double c = jhelp::bounded_number(*smr, 1.0, static_cast<double>(limits::kSearchMaxResults),
                                             static_cast<double>(limits::kSearchMaxResults));
            limits::set_search_max_results(static_cast<size_t>(c));
        }
        return current_limits_table();
    });
}

extern "C" Janet cfun_sys_timer(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    int ms = janet_getinteger(argv, 0); JanetFunction *fn = janet_getfunction(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        return jhelp::make_id(App::instance().add_timer(ms, janet_wrap_function(fn)));
    });
}

extern "C" Janet cfun_sys_timer_cancel(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    TimerId tid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().cancel_timer(tid) ? 1 : 0);
    });
}

extern "C" Janet cfun_sys_cli_opts(int32_t argc, Janet * /*argv*/) { janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet { const auto &o = App::instance().cli_opts(); JanetTable *t = janet_table(5);
        janet_table_put(t, janet_ckeywordv("init-file"), jhelp::make_str(o.init_file.string()));
        janet_table_put(t, janet_ckeywordv("no-init"), janet_wrap_boolean(o.no_init ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("debug-init"), janet_wrap_boolean(o.debug_init ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("check-config"), janet_wrap_boolean(o.check_config ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("json"), janet_wrap_boolean(o.check_json ? 1 : 0));
        return janet_wrap_table(t);
    });
}

namespace {
std::thread::id g_main_thread_id;

JanetSymbol parse_binding_symbol(Janet arg, const char *fn_name, std::string &out_name) {
    if (janet_checktype(arg, JANET_STRING)) {
        out_name = jhelp::to_std_string(arg);
    } else if (janet_checktype(arg, JANET_SYMBOL)) {
        out_name = jhelp::to_std_string(arg);
    } else {
        janet_panicf("%s expects string or symbol binding name", fn_name);
    }
    if (out_name.empty()) {
        janet_panicf("%s: empty binding name", fn_name);
    }
    return janet_csymbol(out_name.c_str());
}
} // namespace

extern "C" Janet cfun_sys_main_thread_p(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return janet_wrap_boolean(std::this_thread::get_id() == g_main_thread_id ? 1 : 0);
}

extern "C" Janet cfun_sys_binding_get(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (std::this_thread::get_id() != g_main_thread_id) {
        janet_panic("sys/binding/get must be called on the main thread");
    }
    std::string name;
    JanetSymbol sym = parse_binding_symbol(argv[0], "sys/binding/get", name);
    JanetTable *env = JanetVm::instance().env();
    if (!env) return janet_wrap_nil();
    Janet out = janet_wrap_nil();
    if (janet_resolve(env, sym, &out) == JANET_BINDING_NONE) {
        return janet_wrap_nil();
    }
    return out;
}

extern "C" Janet cfun_sys_binding_set(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    if (std::this_thread::get_id() != g_main_thread_id) {
        janet_panic("sys/binding/set must be called on the main thread");
    }
    std::string name;
    JanetSymbol sym = parse_binding_symbol(argv[0], "sys/binding/set", name);
    bool allow_new = false;
    if (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) {
        allow_new = jhelp::opt_bool_field(argv[2], "allow-new").value_or(false);
    }
    JanetTable *env = JanetVm::instance().env();
    if (!env) janet_panic("sys/binding/set: Janet VM not initialized");

    Janet existing = janet_wrap_nil();
    JanetBindingType btype = janet_resolve(env, sym, &existing);
    if (btype == JANET_BINDING_NONE && !allow_new) {
        janet_panicf("sys/binding/set: '%s' is not bound (pass {:allow-new true} to define)", name.c_str());
    }

    Janet entry = janet_table_get(env, janet_wrap_symbol(sym));
    if (janet_checktype(entry, JANET_TABLE)) {
        JanetTable *et = janet_unwrap_table(entry);
        Janet ref = janet_table_get(et, janet_ckeywordv("ref"));
        if (janet_checktype(ref, JANET_ARRAY) && janet_unwrap_array(ref)->count > 0) {
            janet_unwrap_array(ref)->data[0] = argv[1];
        } else {
            janet_table_put(et, janet_ckeywordv("value"), argv[1]);
        }
    } else {
        janet_def(env, name.c_str(), argv[1], nullptr);
    }
    return argv[1];
}

extern "C" Janet cfun_sys_dir_scan(int32_t argc, Janet *argv) { janet_fixarity(argc, 2);
    const char *path_c = janet_getcstring(argv, 0); Janet cb_val = janet_wrap_function(janet_getfunction(argv, 1));
    return jhelp::safe_cfun([&]() -> Janet { std::string path = path_c ? path_c : "";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        JobId jid = JobRegistry::instance().create_job("dir scan: " + path);

        App::instance().worker_pool().post_background([path, cb_id, jid]() { std::string err;
            std::vector<DirEntryMeta> entries = scan_directory(path, err);
            WorkerPool::post_main([entries = std::move(entries), err = std::move(err), cb_id, jid]() {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                JanetRoot entries_root(dir_entries_to_janet(entries));
                JanetRoot err_root(err.empty() ? janet_wrap_nil() : jhelp::make_str(err));
                if (err.empty()) {
                    JobRegistry::instance().update_progress(jid, 1.0);
                    JobRegistry::instance().complete(jid, janet_wrap_number(static_cast<double>(entries.size())));
                } else { JobRegistry::instance().fail(jid, err);
                }
                if (JanetFunction *fn = cb.as_function()) { Janet args[2] = {entries_root.get(), err_root.get()};
                    JanetVm::instance().pcall(fn, 2, args);
                }
            });
        });

        return jhelp::make_id(jid);
    });
}

// ---------- daemon/* ----------

extern "C" Janet cfun_daemon_quit(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    int exit_code = 0;
    bool has_code = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL));
    if (has_code) {
        exit_code = janet_getinteger(argv, 0);
    }
    return jhelp::safe_cfun([&]() -> Janet {
        if (has_code) App::instance().set_exit_code(exit_code);
        WorkerPool::post_main([]() { App::instance().quit(); });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_daemon_set_activation_token(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    const char *tok = janet_getcstring(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        App::instance().set_activation_token(tok ? tok : ""); return janet_wrap_nil();
    });
}

// ---------- test / simulation / visual audit helpers ----------

extern "C" Janet cfun_frame_screenshot(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg_leading(argc, argv, 0);
        const char *path_c = janet_getcstring(argv, argc - 1);
        if (!f || !path_c) return janet_wrap_false();
        return janet_wrap_boolean(f->save_screenshot(path_c) ? 1 : 0);
    });
}

extern "C" Janet cfun_test_frame_resize(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 3 && !janet_checktype(argv[0], JANET_NIL))
                       ? App::instance().get_frame(janet_getuinteger64(argv, 0))
                       : App::instance().current_frame();
        if (!f || !f->gtk_window()) return janet_wrap_false();
        int w = std::max(100, janet_getinteger(argv, argc - 2));
        int h = std::max(100, janet_getinteger(argv, argc - 1));
        gtk_window_set_default_size(f->gtk_window(), w, h);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_test_events_drain(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    static bool draining = false;
    if (draining) return janet_wrap_false();
    draining = true;
    struct DrainReset {
        bool &flag;
        explicit DrainReset(bool &f) : flag(f) {}
        ~DrainReset() { flag = false; }
    } reset(draining);
    int count = 0;
    while (count < 64 && g_main_context_pending(nullptr)) {
        g_main_context_iteration(nullptr, FALSE);
        ++count;
    }
    return janet_wrap_integer(count);
}

extern "C" Janet cfun_doc_screen_point(int32_t argc, Janet *argv) { janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0); int page = janet_getinteger(argv, 1);
    Janet bbox_val = argv[2]; return jhelp::safe_cfun([&]() -> Janet {
        BufferView *bv = active_view_for_buffer(bid); if (!bv || !bv->widget || !LR_IS_DOC_VIEW(bv->widget)) {
            return janet_wrap_nil();
        }
        RectF box{}; const Janet *coords = nullptr;
        int32_t clen = 0; if (janet_indexed_view(bbox_val, &coords, &clen) && clen >= 4) {
            box.x0 = static_cast<float>(jhelp::checked_bbox_coord(coords, 0, "doc/region/screen-point"));
            box.y0 = static_cast<float>(jhelp::checked_bbox_coord(coords, 1, "doc/region/screen-point"));
            box.x1 = static_cast<float>(jhelp::checked_bbox_coord(coords, 2, "doc/region/screen-point"));
            box.y1 = static_cast<float>(jhelp::checked_bbox_coord(coords, 3, "doc/region/screen-point"));
        } else if (janet_checktype(bbox_val, JANET_TABLE) || janet_checktype(bbox_val, JANET_STRUCT)) {
            box.x0 = static_cast<float>(jhelp::opt_number_field(bbox_val, "x0").value_or(0.0));
            box.y0 = static_cast<float>(jhelp::opt_number_field(bbox_val, "y0").value_or(0.0));
            box.x1 = static_cast<float>(jhelp::opt_number_field(bbox_val, "x1").value_or(0.0));
            box.y1 = static_cast<float>(jhelp::opt_number_field(bbox_val, "y1").value_or(0.0));
        } else { return janet_wrap_nil();
        }
        graphene_rect_t out{}; if (!lr_doc_view_page_rect_to_widget(LR_DOC_VIEW(bv->widget), page, box, &out)) {
            return janet_wrap_nil();
        }
        JanetTable *t = janet_table(4);
        janet_table_put(t, janet_ckeywordv("x"), janet_wrap_number(static_cast<double>(out.origin.x)));
        janet_table_put(t, janet_ckeywordv("y"), janet_wrap_number(static_cast<double>(out.origin.y)));
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_number(static_cast<double>(out.size.width)));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_number(static_cast<double>(out.size.height)));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_doc_visible_pages(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        BufferView *bv = active_view_for_buffer(bid); if (!bv || !bv->widget || !LR_IS_DOC_VIEW(bv->widget)) {
            return janet_wrap_array(janet_array(0));
        }
        auto pages = lr_doc_view_visible_pages(LR_DOC_VIEW(bv->widget));
        JanetArray *arr = janet_array(static_cast<int32_t>(pages.size())); for (int p : pages) {
            janet_array_push(arr, janet_wrap_number(static_cast<double>(p)));
        }
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_doc_caret_anchor(int32_t argc, Janet *argv) { janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        BufferView *bv = active_view_for_buffer(bid); if (!bv || !bv->widget || !LR_IS_DOC_VIEW(bv->widget)) {
            return janet_wrap_nil();
        }
        int page = 1; int char_idx = 0;
        if (!lr_doc_view_caret_anchor(LR_DOC_VIEW(bv->widget), &page, &char_idx)) { return janet_wrap_nil();
        }
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(static_cast<double>(page)));
        janet_table_put(t, janet_ckeywordv("char-idx"), janet_wrap_number(static_cast<double>(char_idx)));
        return janet_wrap_table(t);
    });
}

Janet make_overlay_state_table(const OverlayPanel &ov) { const char *mode_kw = overlay_mode_name(ov.mode());
    JanetTable *t = janet_table(9);
    janet_table_put(t, janet_ckeywordv("open"), janet_wrap_boolean(ov.is_open() ? 1 : 0));
    janet_table_put(t, janet_ckeywordv("mode"), janet_ckeywordv(mode_kw));
    janet_table_put(t, janet_ckeywordv("query"), jhelp::make_str(ov.current_query()));
    janet_table_put(t, janet_ckeywordv("placeholder"), jhelp::make_str(ov.placeholder()));
    janet_table_put(t, janet_ckeywordv("prompt-visible"), janet_wrap_boolean(ov.prompt_visible() ? 1 : 0));
    janet_table_put(t, janet_ckeywordv("counter-visible"), janet_wrap_boolean(ov.counter_visible() ? 1 : 0));
    janet_table_put(t, janet_ckeywordv("selected-idx"), janet_wrap_number(static_cast<double>(ov.selected_index())));
    janet_table_put(t, janet_ckeywordv("selected-title"), jhelp::make_str(ov.selected_title()));
    janet_table_put(t, janet_ckeywordv("count"), janet_wrap_number(static_cast<double>(ov.item_count())));
    return janet_wrap_table(t);
}

extern "C" Janet cfun_overlay_state(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) {
            JanetTable *t = janet_table(2);
            janet_table_put(t, janet_ckeywordv("open"), janet_wrap_false());
            janet_table_put(t, janet_ckeywordv("mode"), janet_ckeywordv("none"));
            return janet_wrap_table(t);
        }
        if (f->overlay().is_open()) {
            return make_overlay_state_table(f->overlay());
        }
        FrameId fid = f->id();
        Janet arg = jhelp::make_id(fid);
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/state", 1, &arg, &out) &&
            janet_checktype(out, JANET_TABLE)) {
            return out;
        }
        f = App::instance().get_frame(fid);
        if (!f) {
            JanetTable *t = janet_table(2);
            janet_table_put(t, janet_ckeywordv("open"), janet_wrap_false());
            janet_table_put(t, janet_ckeywordv("mode"), janet_ckeywordv("none"));
            return janet_wrap_table(t);
        }
        return make_overlay_state_table(f->overlay());
    });
}

extern "C" Janet cfun_overlay_activate(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        if (f->overlay().is_open()) {
            f->overlay().activate_selected();
            return janet_wrap_true();
        }
        Janet arg = jhelp::make_id(f->id());
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/activate!", 1, &arg, &out)) {
            return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_sim_key(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg_leading(argc, argv, 0);
        const char *k = janet_getcstring(argv, argc - 1);
        if (!f || !k) return janet_wrap_false();
        return janet_wrap_boolean(f->simulate_key_str(k) ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_repl_text(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg_leading(argc, argv, 0);
        const char *txt = janet_getcstring(argv, argc - 1);
        if (!f || !txt) return janet_wrap_false();
        return janet_wrap_boolean(f->simulate_repl_text(txt) ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_repl_eval(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg_leading(argc, argv, 0);
        const char *code = janet_getcstring(argv, argc - 1);
        if (!f || !code) return janet_wrap_false();
        return janet_wrap_boolean(f->simulate_repl_eval(code) ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_completion_hover(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg_leading(argc, argv, 0);
        int idx = janet_getinteger(argv, argc - 1);
        if (!f) return janet_wrap_false();
        return janet_wrap_boolean(f->simulate_completion_hover(idx) ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_completion_state(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_nil();
        JanetTable *tbl = janet_table(4);
        janet_table_put(tbl, janet_ckeywordv("visible"), janet_wrap_boolean(f->is_completion_visible() ? 1 : 0));
        janet_table_put(tbl, janet_ckeywordv("doc-visible"), janet_wrap_boolean(f->is_completion_doc_visible() ? 1 : 0));
        janet_table_put(tbl, janet_ckeywordv("count"), janet_wrap_integer(f->completion_count()));
        janet_table_put(tbl, janet_ckeywordv("selected-idx"), janet_wrap_integer(f->completion_selected()));
        return janet_wrap_table(tbl);
    });
}

extern "C" Janet cfun_sim_pointer(int32_t argc, Janet *argv) { janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0); double x = janet_getnumber(argv, 1);
    double y = janet_getnumber(argv, 2); return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid); if (!buf) return janet_wrap_false();
        bool hit = false;
        for (BufferView *bv : BufferViewRegistry::instance().views_for_buffer(bid)) {
            if (bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
                lr_doc_view_set_pointer(LR_DOC_VIEW(bv->widget), x, y); hit = true;
            }
        }
        return janet_wrap_boolean(hit ? 1 : 0);
    });
}

extern "C" Janet cfun_hook_dispatch_count(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return janet_wrap_number(static_cast<double>(JanetVm::instance().hook_dispatch_count()));
}

extern "C" Janet cfun_test_hook_pre_init_ignored(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return janet_wrap_boolean(App::instance().pre_init_hook_ignored() ? 1 : 0);
}

extern "C" Janet cfun_test_hook_fire(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, -1);
    std::string name = jhelp::to_std_string(argv[0]);
    if (name.empty()) janet_panic("test/hook/fire: hook name required");
    return jhelp::safe_cfun([&]() -> Janet {
        App::ScopedCallContext call_ctx(name.c_str());
        bool ok = JanetVm::instance().call_hook_global(
            name.c_str(), argc - 1, argc > 1 ? (argv + 1) : nullptr);
        return janet_wrap_boolean(ok ? 1 : 0);
    });
}

const JanetReg hook_cfuns[] = {
    {"dispatch-count", cfun_hook_dispatch_count, "(hook/dispatch-count)\nReturn total number of C++ hook dispatches since VM init."},
    {nullptr, nullptr, nullptr},
};

const JanetReg frame_cfuns[] = {
    {"window/new", cfun_frame_new, "(frame/window/new &opt {:title str :width int :height int :buf buf-id})\nCreate and present a new application window frame, returning its FrameId."},
    {"window/close", cfun_frame_close, "(frame/window/close frame-id)\nClose window frame FRAME-ID."},
    {"window/current", cfun_frame_current, "(frame/window/current)\nReturn the currently active FrameId, or nil."},
    {"window/focus", cfun_frame_focus, "(frame/window/focus frame-id)\nRaise and focus window frame FRAME-ID."},
    {"title/set", cfun_frame_set_title, "(frame/title/set frame-id title)\nSet window title on FRAME-ID."},
    {"layout/panes", cfun_frame_panes, "(frame/layout/panes frame-id)\nReturn array of PaneIds belonging to FRAME-ID."},
    {"focus/pane", cfun_frame_active_pane, "(frame/focus/pane frame-id)\nReturn the currently focused PaneId inside FRAME-ID."},
    {"window/list", cfun_frame_list, "(frame/window/list)\nReturn array of all open FrameIds."},
    {"fullscreen/set", cfun_frame_set_fullscreen, "(frame/fullscreen/set frame-id &opt bool)\nSet or toggle fullscreen state on FRAME-ID."},
    {"chrome/state", cfun_frame_chrome_state, "(frame/chrome/state frame-id)\nInspect chrome visibility, progress bar, modeline, and sidebar state on FRAME-ID."},
    {"layout/serialize", cfun_frame_serialize, "(frame/layout/serialize frame-id)\nSerialize FRAME-ID geometry and pane tree into a session table."}, {nullptr, nullptr, nullptr},
};

const JanetReg frame_test_cfuns[] = {
    {"frame/screenshot", cfun_frame_screenshot, "(test/frame/screenshot frame-id path) or (test/frame/screenshot path)\nRender FRAME-ID to PNG at PATH (test mode only)."},
    {"frame/resize", cfun_test_frame_resize, "(test/frame/resize [frame-id] width height)\nResize frame window to WIDTH x HEIGHT (test mode only)."},
    {"events/drain", cfun_test_events_drain, "(test/events/drain)\nPump pending GLib main context events until idle (test mode only)."},
    {"hook/pre-init-ignored?", cfun_test_hook_pre_init_ignored, "(test/hook/pre-init-ignored?)\nReturn whether pre-init hook noise is ignored cleanly (test mode only)."},
    {"hook/fire", cfun_test_hook_fire, "(test/hook/fire hook-name & args)\nSynchronously fire HOOK-NAME from C++ with ARGS (test mode only)."},
    {nullptr, nullptr, nullptr},
};

const JanetReg pane_cfuns[] = {
    {"layout/split", cfun_pane_split, "(pane/layout/split pane-id :horizontal|:vertical &opt buf-id first-ratio)\nSplit PANE-ID along axis, returning the newly created PaneId."},
    {"layout/close", cfun_pane_close, "(pane/layout/close pane-id)\nClose PANE-ID from its parent frame split tree."},
    {"layout/close-others", cfun_pane_close_others, "(pane/layout/close-others pane-id)\nClose all panes in the frame except PANE-ID."},
    {"layout/balance", cfun_pane_balance, "(pane/layout/balance &opt frame-id)\nReset split ratios in FRAME-ID so panes share space evenly."},
    {"focus/dir", cfun_pane_focus_dir, "(pane/focus/dir :left|:right|:up|:down)\nMove pane focus to the nearest neighbor in direction DIR."},
    {"swap/dir", cfun_pane_swap_dir, "(pane/swap/dir :left|:right|:up|:down)\nSwap buffer contents with neighboring pane in direction DIR."},
    {"layout/undo", cfun_pane_undo, "(pane/layout/undo &opt frame-id)\nRestore the previous pane layout snapshot in FRAME-ID."},
    {"layout/redo", cfun_pane_redo, "(pane/layout/redo &opt frame-id)\nRedo an undone pane layout change in FRAME-ID."},
    {"layout/resize", cfun_pane_resize, "(pane/layout/resize pane-id :left|:right|:up|:down|:wider|:narrower|:taller|:shorter &opt delta-px)\nResize PANE-ID split boundary in the requested direction by DELTA-PX."},
    {"buffer/set", cfun_pane_set_buf, "(pane/buffer/set pane-id buf-id)\nDisplay buffer BUF-ID inside PANE-ID."},
    {"buffer/get", cfun_pane_get_buf, "(pane/buffer/get pane-id)\nReturn the BufId currently displayed in PANE-ID."},
    {"focus/id", cfun_pane_focus, "(pane/focus/id pane-id)\nFocus PANE-ID and its owning frame."},
    {"focus/current", cfun_pane_current, "(pane/focus/current)\nReturn the currently focused PaneId."}, {nullptr, nullptr, nullptr},
};

const JanetReg buf_cfuns[] = {
    {"lifecycle/create", cfun_buf_create, "(buf/lifecycle/create :document|:canvas|:list|:grid|:text|:repl &opt opts)\nAllocate a buffer of the given type and return its BufId."},
    {"lifecycle/destroy", cfun_buf_destroy, "(buf/lifecycle/destroy buf-id &opt reason)\nDestroy buffer BUF-ID unless vetoed by closing hooks."},
    {"lifecycle/list", cfun_buf_list, "(buf/lifecycle/list)\nReturn array of all live BufIds."},
    {"state/internal?", cfun_buf_is_internal, "(buf/state/internal? buf-id)\nReturn true if BUF-ID is marked internal (e.g. *Logs*, *Help*, *REPL*)."},
    {"state/type", cfun_buf_type, "(buf/state/type buf-id)\nReturn buffer kind keyword (:document, :canvas, :list, :grid, :text, :repl)."},
    {"focus/current", cfun_buf_current, "(buf/focus/current)\nReturn the BufId displayed in the focused pane, or nil."},
    {"state/info", cfun_buf_info, "(buf/state/info buf-id)\nReturn table of buffer id, type, title, internal flag, and attached panes."},
    {"state/title", cfun_buf_title, "(buf/state/title buf-id &opt new-title)\nGet or set display title string on buffer BUF-ID."}, {nullptr, nullptr, nullptr},
};

const JanetReg text_cfuns[] = { {"content/set", cfun_text_set_content, "(text/content/set buf-id str)\nReplace plain text contents of :text buffer BUF-ID."},
    {"content/markup-append", cfun_text_append_markup, "(text/content/markup-append buf-id pango-markup)\nAppend styled Pango markup to :text buffer BUF-ID."},
    {"content/get", cfun_text_get_content, "(text/content/get buf-id)\nReturn full plain-text contents of :text buffer BUF-ID."},
    {"scroll/by", cfun_text_scroll, "(text/scroll/by buf-id dx dy)\nScroll :text buffer BUF-ID by pixel deltas DX, DY."},
    {"scroll/to", cfun_text_scroll_to, "(text/scroll/to buf-id :top|:bottom|y)\nScroll :text buffer BUF-ID to :top, :bottom, or pixel offset Y."},
    {"view/size", cfun_text_viewport_size, "(text/view/size buf-id)\nReturn {:w :h} pixel viewport dimensions for :text buffer BUF-ID."},
    {"search/run", cfun_text_search, "(text/search/run buf-id query &opt active-idx)\nSearch plain text in :text buffer BUF-ID and highlight matches."},
    {"search/clear", cfun_text_clear_search, "(text/search/clear buf-id)\nClear active search highlights in :text buffer BUF-ID."}, {nullptr, nullptr, nullptr},
};

const JanetReg doc_cfuns[] = { {"lifecycle/open", cfun_doc_open, "(doc/lifecycle/open path)\nOpen document PATH (PDF, EPUB, CBZ, ZIP) asynchronously and return its BufId."},
    {"security/unlock", cfun_doc_unlock, "(doc/security/unlock buf-id password)\nUnlock an encrypted PDF document buffer with PASSWORD."},
    {"state/info", cfun_doc_info, "(doc/state/info buf-id)\nReturn table of page count, current page, zoom, recolor mode, and metadata for BUF-ID."},
    {"page/size", cfun_doc_page_size, "(doc/page/size buf-id &opt page)\nReturn {:w :h} page dimensions in points for PAGE (or current page)."},
    {"navigation/goto", cfun_doc_goto, "(doc/navigation/goto buf-id page &opt y-offset)\nJump document buffer BUF-ID to 1-based PAGE and optional Y-OFFSET."},
    {"navigation/scroll", cfun_doc_scroll, "(doc/navigation/scroll buf-id dx dy &opt {:smooth true})\nScroll document viewport by DX, DY pixels."},
    {"zoom/set", cfun_doc_set_zoom, "(doc/zoom/set buf-id factor)\nSet document zoom scale factor on BUF-ID."},
    {"view/opts-set", cfun_doc_set_view_opts, "(doc/view/opts-set {:zoom-min :zoom-max :wheel-zoom-on-cursor :smooth-scroll})\nApply global document viewport limits and scrolling options."},
    {"view/fit", cfun_doc_fit, "(doc/view/fit buf-id :fit-width|:best-fit|:fit-height|:fit-content|:original)\nApply page fit mode to document buffer BUF-ID."},
    {"recolor/set", cfun_doc_set_recolor, "(doc/recolor/set buf-id :none|:dark|:sepia &opt {:bg hex :fg hex :contrast f})\nConfigure page recoloring shader mode and palette on BUF-ID."},
    {"epub/layout-set", cfun_doc_set_epub_layout, "(doc/epub/layout-set buf-id opts &opt callback)\nRelayout reflowable EPUB buffer BUF-ID with stylesheet/font/page-size OPTS."},
    {"region/render", cfun_doc_render_region, "(doc/region/render buf-id page bbox scale callback)\nRender cropped rectangle BBOX of PAGE asynchronously and invoke CALLBACK."},
    {"cover/extract", cfun_doc_extract_cover, "(doc/cover/extract src-path out-png-path &opt target-h callback)\nExtract cover thumbnail PNG from document SRC-PATH asynchronously."},
    {"content/toc", cfun_doc_toc, "(doc/content/toc buf-id)\nReturn hierarchical table of contents entries {:title :page :depth} for BUF-ID."},
    {"search/run", cfun_doc_search, "(doc/search/run buf-id query &opt opts callback)\nRun full-text search for QUERY in document BUF-ID."},
    {"stext/range", cfun_doc_stext_range, "(doc/stext/range buf-id page start-idx end-idx)\nReturn text and quad boxes between character indices START-IDX and END-IDX on PAGE."},
    {"stext/hit", cfun_doc_stext_hit, "(doc/stext/hit buf-id page x y)\nHit-test character/word index at page coordinates (X, Y) on PAGE."},
    {"stext/char", cfun_doc_stext_char, "(doc/stext/char buf-id page char-idx)\nReturn character glyph and bbox at CHAR-IDX on PAGE."},
    {"stext/words", cfun_doc_stext_words, "(doc/stext/words buf-id page)\nReturn word tokens with page bounding boxes on PAGE."},
    {"content/links", cfun_doc_links, "(doc/content/links buf-id page)\nReturn hyperlinks and internal destinations on PAGE."},
    {"region/screen-point", cfun_doc_screen_point, "(doc/region/screen-point buf-id page bbox)\nMap page-space BBOX on PAGE into widget-local screen coordinates."},
    {"page/visible", cfun_doc_visible_pages, "(doc/page/visible buf-id)\nReturn currently visible page numbers in document buffer BUF-ID."},
    {"state/caret-anchor", cfun_doc_caret_anchor, "(doc/state/caret-anchor buf-id)\nReturn default page/character anchor under viewport center for caret mode."},
    {"magnifier/set", cfun_doc_set_magnifier, "(doc/magnifier/set buf-id active-bool)\nEnable or disable circular magnifier lens overlay on BUF-ID."},
    {"magnifier/active?", cfun_doc_magnifier_active, "(doc/magnifier/active? buf-id)\nReturn true if the circular magnifier lens is active on BUF-ID."},
    {"magnifier/opts-set", cfun_doc_set_magnifier_opts, "(doc/magnifier/opts-set {:radius N :zoom N :border-color hex :border-width N})\nConfigure circular magnifier lens radius, zoom, and border appearance."},
    {"selection/color-set", cfun_doc_selection_color_set, "(doc/selection/color-set hex-or-{:color :alpha})\nSet highlight color and opacity for document text selections."},
    {"hover/delay-set", cfun_doc_hover_delay_set, "(doc/hover/delay-set ms)\nSet pointer dwell delay in milliseconds before :on-word-hover fires."},
    {"ocr/opts-set", cfun_doc_ocr_opts_set, "(doc/ocr/opts-set {:min-drag px :fill-color hex :border-color hex})\nConfigure region-selection drag threshold and rubberband styling for OCR."},
    {"lifecycle/reload", cfun_doc_reload, "(doc/lifecycle/reload buf-id &opt callback)\nReload document BUF-ID from disk asynchronously while preserving view position."},
    {"region/select", cfun_doc_select_region, "(doc/region/select buf-id callback)\nEnter interactive drag-region selection mode on BUF-ID; CALLBACK receives result."},
    {"region/cancel", cfun_doc_cancel_region_select, "(doc/region/cancel buf-id)\nCancel an active interactive drag-region selection on BUF-ID."}, {nullptr, nullptr, nullptr},
};

const JanetReg canvas_cfuns[] = { {"render/draw", cfun_canvas_draw, "(canvas/render/draw buf-id draw-ops)\nSubmit vector/text/image drawing ops vector to :canvas buffer BUF-ID."},
    {"view/size", cfun_canvas_size, "(canvas/view/size buf-id)\nReturn {:w :h} pixel viewport size of :canvas buffer BUF-ID."},
    {"pointer", cfun_canvas_pointer, "(canvas/pointer &opt frame-id)\nReturn current pointer {:x :y :inside} over the active pane widget."}, {nullptr, nullptr, nullptr},
};

const JanetReg list_cfuns[] = { {"items/set", cfun_list_set_items, "(list/items/set buf-id items-array)\nReplace items displayed in :list or :grid buffer BUF-ID."},
    {"layout/set", cfun_list_set_layout, "(list/layout/set buf-id :list|:grid|:sectioned-grid|:sectioned-list &opt {:cols 4 :thumb-h 200})\nSwitch item layout mode and card sizing options on :list/:grid buffer BUF-ID."},
    {"activation/set", cfun_list_on_activate, "(list/activation/set buf-id callback)\nRegister activation callback (item) invoked on Return/double-click in BUF-ID."},
    {"on-select/set", cfun_list_on_select, "(list/on-select/set buf-id callback)\nRegister selection-change callback (item) for BUF-ID."},
    {"selection/move", cfun_list_move_selection_2d, "(list/selection/move buf-id dx dy)\nMove grid/list selection cursor by `(dx, dy)` steps in BUF-ID."},
    {"activation/trigger", cfun_list_activate_selected, "(list/activation/trigger buf-id)\nInvoke the activation callback for the currently selected item in BUF-ID."},
    {"selection/index", cfun_list_select_index, "(list/selection/index buf-id index)\nMove selection to 0-based INDEX in BUF-ID."},
    {"selection/current", cfun_list_selection_current, "(list/selection/current &opt buf-id)\nReturn {:index :item} for the currently selected row/card in BUF-ID."},
    {"navigation/page", cfun_list_scroll_page, "(list/navigation/page buf-id pages)\nScroll list/grid buffer BUF-ID by PAGES viewport heights (fractional ok)."},
    {"navigation/section", cfun_list_jump_section, "(list/navigation/section buf-id delta)\nJump forward/backward by DELTA section headers in sectioned list/grid BUF-ID."},
    {nullptr, nullptr, nullptr},
};

extern "C" Janet cfun_overlay_list_scroll(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    double dy = janet_getnumber(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        if (f->overlay().is_open()) {
            f->overlay().scroll_list_by(dy);
            return janet_wrap_true();
        }
        Janet args[2] = {jhelp::make_id(f->id()), janet_wrap_number(dy)};
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/scroll-list!", 2, args, &out)) {
            return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_overlay_selection_move(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int delta = (int)jhelp::bounded_number(janet_getnumber(argv, 0), -100000, 100000, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        if (f->overlay().is_open()) {
            f->overlay().move_selection(delta);
            return janet_wrap_true();
        }
        Janet args[2] = {jhelp::make_id(f->id()), janet_wrap_integer(delta)};
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/move-selection!", 2, args, &out)) {
            return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_overlay_entry_text_set(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetByteView bv = janet_getbytes(argv, 0);
    std::string text(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len));
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        if (f->overlay().is_open()) {
            // Narrow UI primitive: the caller (history.janet) owns the navigation
            // policy and decides what text to show.
            f->overlay().set_query_silent(text);
            return janet_wrap_true();
        }
        Janet args[2] = {jhelp::make_id(f->id()), jhelp::make_str(text)};
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/entry-text-set!", 2, args, &out)) {
            return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_overlay_entry_text(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_nil();
        if (f->overlay().is_open()) {
            return jhelp::make_str(f->overlay().entry_text());
        }
        Janet arg = jhelp::make_id(f->id());
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/entry-text", 1, &arg, &out)) {
            return out;
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_activate_raw(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_false();
        if (f->overlay().is_open()) {
            f->overlay().activate_raw();
            return janet_wrap_true();
        }
        Janet arg = jhelp::make_id(f->id());
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/activate-raw!", 1, &arg, &out)) {
            return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_overlay_completion_accept(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f || !f->overlay().is_open()) return janet_wrap_false();
        return janet_wrap_boolean(f->overlay().accept_eval_completion() ? 1 : 0);
    });
}

extern "C" Janet cfun_overlay_completion_refresh(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        if (f->overlay().is_open()) {
            f->overlay().refresh_completions();
            return janet_wrap_true();
        }
        Janet arg = jhelp::make_id(f->id());
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/refresh!", 1, &arg, &out)) {
            return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_overlay_input_focus(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        if (f->overlay().is_open()) {
            f->overlay().focus_entry();
            return janet_wrap_true();
        }
        Janet arg = jhelp::make_id(f->id());
        Janet out = janet_wrap_nil();
        if (call_janet_overlay("ui/overlay/focus-input!", 1, &arg, &out)) {
            return janet_wrap_boolean(janet_truthy(out) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

const JanetReg overlay_cfuns[] = { {"list/scroll", cfun_overlay_list_scroll, "(overlay/list/scroll dy)\nScroll the overlay result list vertically by DY pixels."},
    {"selection/move", cfun_overlay_selection_move, "(overlay/selection/move delta)\nMove active selection in the overlay result list by DELTA rows."},
    {"selection/activate", cfun_overlay_activate, "(overlay/selection/activate)\nActivate the currently selected item in the overlay list."},
    {"activate-raw", cfun_overlay_activate_raw, "(overlay/activate-raw &opt frame-id)\nSubmit raw entry text when activating prompt/password/search overlays."},
    {"entry/text-set", cfun_overlay_entry_text_set, "(overlay/entry/text-set text)\nSet the overlay entry text programmatically without firing history hooks."},
    {"entry/text", cfun_overlay_entry_text, "(overlay/entry/text &opt frame-id)\nReturn current text inside the active overlay entry box, or nil."},
    {"completion/accept", cfun_overlay_completion_accept, "(overlay/completion/accept)\nInsert selected eval-mode completion symbol into the overlay entry."},
    {"completion/refresh", cfun_overlay_completion_refresh, "(overlay/completion/refresh)\nRe-evaluate completion candidates for the current overlay entry token."},
    {"input/focus", cfun_overlay_input_focus, "(overlay/input/focus)\nFocus the active overlay query GtkEntry."},
    {"session/open", cfun_overlay_open, "(overlay/session/open opts)\nOpen modal floating overlay panel (:command, :picker, :search, :which-key, :prompt, :eval)."},
    {"session/close", cfun_overlay_close, "(overlay/session/close)\nClose active overlay panel on the current frame."},
    {"state/open?", cfun_overlay_is_open, "(overlay/state/open?)\nReturn true if an overlay session is open on the current frame."},
    {"items/set", cfun_overlay_set_items, "(overlay/items/set items &opt counter-str)\nUpdate result items and optional counter badge displayed in the overlay."},
    {"meta/cycle", cfun_overlay_cycle_meta, "(overlay/meta/cycle)\nCycle overlay metadata display mode (:full -> :compact -> :hidden)."},
    {"meta/style-set", cfun_overlay_set_meta_style, "(overlay/meta/style-set :full|:compact|:hidden)\nSet overlay item metadata layout style."},
    {"width/set", cfun_overlay_set_width, "(overlay/width/set px)\nSet nominal overlay panel width in pixels."},
    {"layer/draw", cfun_overlay_draw_page_layer, "(overlay/layer/draw buf-id layer draw-ops)\nDraw per-page document decoration layer primitives (highlights, hints, search rects)."},
    {"state/get", cfun_overlay_state, "(overlay/state/get)\nReturn current overlay mode, placement, item count, and entry text."}, {nullptr, nullptr, nullptr},
};

const JanetReg ui_cfuns[] = {
    {"headerline/set", cfun_ui_set_headerline, "(ui/headerline/set frame-id book-title chapter-name)\nSet header bar document title and chapter subtitle on FRAME-ID."},
    {"progress/set", cfun_ui_set_progress, "(ui/progress/set frame-id fraction)\nSet reading progress bar fill fraction [0..1] on FRAME-ID."},
    {"progress/ticks-set", cfun_ui_set_progress_ticks, "(ui/progress/ticks-set frame-id fractions-arr)\nRender chapter tick marks at fractional positions [0..1] along the progress bar."},
    {"progress/ticks-toggle", cfun_ui_set_progress_ticks_visible, "(ui/progress/ticks-toggle frame-id visible-bool)\nShow or hide progress bar chapter tick marks on FRAME-ID."},
    {"progress/colors-set", cfun_ui_set_progress_colors, "(ui/progress/colors-set frame-id track-hex fill-hex tick-hex)\nSet progress bar track, fill, and tick hex colors on FRAME-ID."},
    {"modeline/set", cfun_ui_set_modeline, "(ui/modeline/set frame-id left-str center-str right-str &opt markup?)\nUpdate left/center/right modeline label text or Pango markup on FRAME-ID."},
    {"modeline/toggle", cfun_ui_toggle_modeline, "(ui/modeline/toggle frame-id &opt show)\nShow, hide, or toggle modeline bar visibility on FRAME-ID."},
    {"sidebar/set", cfun_ui_set_sidebar, "(ui/sidebar/set frame-id :toc|:search|:none &opt data active-idx)\nPopulate and show/hide the left TOC/search sidebar on FRAME-ID."},
    {"sidebar/width-set", cfun_ui_set_sidebar_width, "(ui/sidebar/width-set frame-id px)\nSet sidebar width in pixels on FRAME-ID."},
    {"topbar/toggle", cfun_ui_toggle_topbar, "(ui/topbar/toggle frame-id &opt show)\nShow, hide, or toggle top header chrome on FRAME-ID."},
    {"notification/send", cfun_ui_notify_logged, "(ui/notification/send :info|:warn|:error msg &opt {:timeout-ms 3000})\nLog and show a floating toast notification."},
    {"css/load", cfun_ui_load_css, "(ui/css/load css-string)\nApply compiled GTK4 theme stylesheet string globally."},
    {"popover/show", cfun_ui_popover_show, "(ui/popover/show buf-id anchor-bbox opts)\nShow anchored rich Pango definition/footnote popover over BBOX in BUF-ID."},
    {"popover/hide", cfun_ui_popover_hide, "(ui/popover/hide)\nHide any visible anchored popover."},
    {"popover/visible?", cfun_ui_popover_visible, "(ui/popover/visible?)\nReturn true if an anchored popover is currently visible."},
    {"popover/scroll", cfun_ui_popover_scroll, "(ui/popover/scroll dy)\nScroll visible anchored popover content vertically by DY pixels."},
    {"audio-bar/set", cfun_ui_set_audio_bar, "(ui/audio-bar/set frame-id opts)\nUpdate floating TTS audio control bar state and visibility on FRAME-ID."},
    {"audio-bar/on-action", cfun_ui_on_audio_bar_action, "(ui/audio-bar/on-action frame-id callback)\nRegister audio bar button click callback on FRAME-ID."},
    {nullptr, nullptr, nullptr},
};

const JanetReg input_cfuns[] = { {"mode", cfun_input_mode, "(input/mode &opt :capture|:passthrough)\nGet or set host key-routing mode (:capture vs :passthrough)."},
    {"clipboard/set", cfun_input_clipboard_set, "(input/clipboard/set text)\nWrite UTF-8 TEXT to the system clipboard."},
    {"clipboard/get", cfun_input_clipboard_get, "(input/clipboard/get &opt callback)\nRead text from the system clipboard asynchronously via CALLBACK."}, {nullptr, nullptr, nullptr},
};

const JanetReg db_cfuns[] = { {"sql/exec", cfun_sys_db_exec, "(db/sql/exec sql &opt params)\nExecute SQLite statement SQL with optional parameter array PARAMS."},
    {"sql/query", cfun_sys_db_query, "(db/sql/query sql &opt params)\nExecute SQLite SELECT query SQL and return array of row tables."}, {nullptr, nullptr, nullptr},
};

const JanetReg sys_cfuns[] = {
    {"job/spawn", cfun_sys_job_spawn, "(sys/job/spawn name task-fn &opt on-progress on-done)\nTrack an async background job lifecycle and invoke completion callbacks."},
    {"job/cancel", cfun_sys_job_cancel, "(sys/job/cancel job-id)\nCooperatively cancel background or spawned job JOB-ID and suppress its callbacks."},
    {"job/cancelled?", cfun_sys_job_cancelled_p, "(sys/job/cancelled? job-id)\nReturn true if job JOB-ID has been cancelled or evicted."},
    {"limits/get", cfun_sys_limits_get, "(sys/limits/get)\nReturn table of active runtime resource ceilings and limits."},
    {"limits/set", cfun_sys_limits_set, "(sys/limits/set opts)\nUpdate runtime resource limits (:json-max-bytes, :http-max-bytes, :search-max-results) clamped to hard ceilings."},
    {"dir/scan", cfun_sys_dir_scan, "(sys/dir/scan path callback)\nScan directory PATH on a worker thread and deliver file entries to CALLBACK."},
    {"timer/set", cfun_sys_timer, "(sys/timer/set ms callback)\nSchedule one-shot main-loop timer firing after MS milliseconds; returns TimerId."},
    {"timer/cancel", cfun_sys_timer_cancel, "(sys/timer/cancel timer-id)\nCancel an active timer by TimerId."},
    {"cli/opts", cfun_sys_cli_opts, "(sys/cli/opts)\nReturn parsed CLI launch options (:headless, :init-file, :socket, etc.)."},
    {"main-thread?", cfun_sys_main_thread_p, "(sys/main-thread?)\nReturn true if called on the GTK/Janet main thread."},
    {"binding/get", cfun_sys_binding_get, "(sys/binding/get name)\nRead a global symbol binding value from the Janet root VM table."},
    {"binding/set", cfun_sys_binding_set, "(sys/binding/set name val &opt {:allow-new false})\nSet a global symbol binding in the Janet root VM table."},
    {nullptr, nullptr, nullptr},
};

const JanetReg daemon_cfuns[] = { {"daemon/quit", cfun_daemon_quit, "(ipc/daemon/quit &opt exit-code)\nQuit the verso daemon cleanly with optional process exit status."},
    {"activation/token-set", cfun_daemon_set_activation_token, "(ipc/activation/token-set token)\nPass Wayland xdg-activation token before focusing or creating a frame."},
    {nullptr, nullptr, nullptr},
};

extern "C" Janet cfun_repl_clear_history(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_false();
        f->clear_repl_transcript(); return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_print_markup(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg_leading(argc, argv, 0);
        JanetByteView bv = janet_getbytes(argv, argc - 1);
        if (!f) return janet_wrap_false();
        f->append_repl_markup(std::string(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len)));
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_print_raw(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg_leading(argc, argv, 0);
        JanetByteView bv = janet_getbytes(argv, argc - 1);
        if (!f) return janet_wrap_false();
        f->append_repl_raw(std::string(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len)));
        return janet_wrap_true();
    });
}

std::shared_ptr<BufferModel> repl_buffer_for_id(int32_t argc, Janet *argv, int id_idx) {
    if (argc > id_idx && !janet_checktype(argv[id_idx], JANET_NIL)) { uint64_t id = janet_getuinteger64(argv, id_idx);
        if (Frame *f = App::instance().get_frame(id)) return f->focused_repl_buffer();
        auto buf = App::instance().get_buffer(id); return (buf && buf->type == BufType::Repl) ? buf : nullptr;
    }
    if (Frame *f = App::instance().current_frame()) return f->focused_repl_buffer();
    return nullptr;
}

// UI-only primitive: replace the live REPL entry text. History lookup and
// cursor movement live in history.janet; C++ only renders the chosen value.
extern "C" Janet cfun_repl_entry_text_set(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    JanetByteView bv = janet_getbytes(argv, 0);
    std::string text(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len));
    return jhelp::safe_cfun([&]() -> Janet { auto buf = repl_buffer_for_id(argc, argv, 1);
        if (!buf) return janet_wrap_false();
        buf->editor.set_text(text); return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_set_height(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Frame *only = nullptr; int px = 0; if (argc == 1) {
            px = janet_getinteger(argv, 0);
        } else { if (!janet_checktype(argv[0], JANET_NIL)) {
                only = App::instance().get_frame(janet_getuinteger64(argv, 0)); if (!only) return janet_wrap_false();
            }
            px = janet_getinteger(argv, 1);
        }
        px = std::max(80, px);
        std::vector<FrameId> fids = only ? std::vector<FrameId>{only->id()} : App::instance().frame_ids();
        bool any = false; for (FrameId fid : fids) { Frame *f = App::instance().get_frame(fid); if (!f) continue;
            std::vector<PaneId> pids; UiNodeRegistry::instance().collect_frame_panes(fid, pids);
            for (PaneId pid : pids) {
                UiNode *pn = UiNodeRegistry::instance().find_by_pane(pid);
                BufferView *bv = pn ? BufferViewRegistry::instance().get(pn->view_id) : nullptr;
                if (!pn || !bv) continue;
                auto buf = App::instance().get_buffer(bv->buf_id); if (!buf || buf->type != BufType::Repl) continue;
                GtkWidget *w = pn->widget; if (!w) continue;
                int delta = px - gtk_widget_get_height(w); if (std::abs(delta) < 8) continue;
                Janet out = janet_wrap_false();
                if (call_vm_global("ui/panes/resize!", &out,
                                   jhelp::make_id(pid),
                                   janet_ckeywordv(delta > 0 ? "taller" : "shorter"),
                                   janet_wrap_integer(std::abs(delta))) &&
                    janet_truthy(out)) {
                    any = true;
                }
            }
        }
        return janet_wrap_boolean(any ? 1 : 0);
    });
}

extern "C" Janet cfun_repl_focus_input(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        return janet_wrap_boolean(f && f->focus_repl_input() ? 1 : 0);
    });
}

extern "C" Janet cfun_repl_cursor_move(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    int delta = static_cast<int>(jhelp::bounded_number(janet_getnumber(argv, 0), -10000, 10000, 0));
    Frame *f = jhelp::frame_arg(argc, argv, 1);
    if (!f) return janet_wrap_false();
    f->repl_cursor_move(delta); return janet_wrap_true();
}

extern "C" Janet cfun_repl_cursor_state(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    Frame *f = jhelp::frame_arg(argc, argv, 0);
    if (!f) return janet_wrap_nil();
    JanetTable *t = janet_table(3);
    janet_table_put(t, janet_ckeywordv("pos"), janet_wrap_integer(f->repl_cursor_pos()));
    janet_table_put(t, janet_ckeywordv("len"), janet_wrap_integer(f->repl_cursor_len()));
    janet_table_put(t, janet_ckeywordv("text"), jhelp::make_str(f->repl_entry_text())); return janet_wrap_table(t);
}

extern "C" Janet cfun_repl_scroll(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    double dy = janet_getnumber(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = jhelp::frame_arg(argc, argv, 1);
        if (!f) return janet_wrap_false();
        f->scroll_repl_by(dy); return janet_wrap_true();
    });
}

// Kept as a registered cfun because modes.janet compiles against this symbol
// before repl.janet is imported. It contains no history storage: the real
// navigation lives in history.janet behind `repl/history/move-impl`.
extern "C" Janet cfun_repl_history_move(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet { Janet out = janet_wrap_nil();
        App::ScopedCallContext call_ctx("repl/history/move-impl");
        if (!JanetVm::instance().call_global("repl/history/move-impl", argc, argv, &out)) return janet_wrap_false();
        return out;
    });
}

extern "C" Janet cfun_repl_history_text(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        return f ? jhelp::make_str(f->repl_transcript_text()) : jhelp::make_str("");
    });
}

extern "C" Janet cfun_repl_input_exit(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_false();
        f->repl_exit_input(); return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_display_clear(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_false();
        f->clear_repl_display(); return janet_wrap_true();
    });
}

extern "C" Janet cfun_completion_visible(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        return janet_wrap_boolean(f && f->is_completion_visible() ? 1 : 0);
    });
}

extern "C" Janet cfun_completion_doc_visible(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        return janet_wrap_boolean(f && f->is_completion_doc_visible() ? 1 : 0);
    });
}

extern "C" Janet cfun_completion_move(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    int delta = (int)jhelp::bounded_number(janet_getnumber(argv, 0), -100000, 100000, 0);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 1);
        if (!f) return janet_wrap_false();
        f->completion_move(delta); return janet_wrap_true();
    });
}

extern "C" Janet cfun_completion_accept(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_false();
        f->completion_accept(); return janet_wrap_true();
    });
}

extern "C" Janet cfun_completion_hide(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_false();
        f->completion_hide(); return janet_wrap_true();
    });
}

extern "C" Janet cfun_completion_show(int32_t argc, Janet *argv) { janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet { Frame *f = jhelp::frame_arg(argc, argv, 0);
        if (!f) return janet_wrap_false();
        f->completion_show(); return janet_wrap_true();
    });
}

extern "C" Janet cfun_completion_doc_scroll(int32_t argc, Janet *argv) { janet_arity(argc, 1, 2);
    double dy = janet_getnumber(argv, 0); return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = jhelp::frame_arg(argc, argv, 1);
        if (!f) return janet_wrap_false();
        f->completion_doc_scroll(dy); return janet_wrap_true();
    });
}

const JanetReg completion_cfuns[] = { {"visible?", cfun_completion_visible, "(completion/visible? &opt frame-id)\nReturn true if the inline REPL/eval completion popup is visible."},
    {"doc-visible?", cfun_completion_doc_visible, "(completion/doc-visible? &opt frame-id)\nReturn true if the secondary completion docstring popup is visible."},
    {"move", cfun_completion_move, "(completion/move delta &opt frame-id)\nMove the active selection inside the completion popup by DELTA rows."},
    {"accept", cfun_completion_accept, "(completion/accept &opt frame-id)\nInsert the selected symbol from the completion popup into the REPL entry."},
    {"hide", cfun_completion_hide, "(completion/hide &opt frame-id)\nHide the inline completion and doc popups."},
    {"show", cfun_completion_show, "(completion/show &opt frame-id)\nRefresh and display the inline completion popup for the current token."},
    {"doc-scroll", cfun_completion_doc_scroll, "(completion/doc-scroll dy &opt frame-id)\nScroll the completion documentation popup by DY pixels."}, {nullptr, nullptr, nullptr},
};

const JanetReg repl_cfuns[] = { {"input/exit", cfun_repl_input_exit, "(repl/input/exit &opt frame-id)\nLeave the REPL input widget and return focus to the active pane."},
    {"display/clear", cfun_repl_display_clear, "(repl/display/clear &opt frame-id)\nClear visible REPL transcript output on FRAME-ID."},
    {"history/move", cfun_repl_history_move, "(repl/history/move delta &opt frame-id)\nStep REPL input history forward/backward by DELTA entries."},
    {"entry/text-set", cfun_repl_entry_text_set, "(repl/entry/text-set text &opt frame-or-buffer-id)\nReplace text inside the REPL input entry."},
    {"history/scroll", cfun_repl_scroll, "(repl/history/scroll dy &opt frame-id)\nScroll the REPL transcript view vertically by DY pixels."},
    {"history/text", cfun_repl_history_text, "(repl/history/text &opt frame-id)\nReturn visible plain-text contents of the REPL transcript."},
    {"input/focus", cfun_repl_focus_input, "(repl/input/focus &opt frame-id)\nFocus the interactive REPL entry widget on FRAME-ID."},
    {"cursor/move", cfun_repl_cursor_move, "(repl/cursor/move delta &opt frame-id)\nMove the REPL entry cursor left/right by DELTA characters."},
    {"cursor/state", cfun_repl_cursor_state, "(repl/cursor/state &opt frame-id)\nReturn {:pos :len :text} for the REPL entry on FRAME-ID."},
    {"history/clear", cfun_repl_clear_history, "(repl/history/clear &opt frame-id)\nClear REPL transcript view contents on FRAME-ID."},
    {"output/markup-append", cfun_repl_print_markup, "(repl/output/markup-append &opt frame-id markup-str)\nAppend styled Pango markup to the REPL output transcript."},
    {"output/append", cfun_repl_print_raw, "(repl/output/append &opt frame-id str)\nAppend plain text to the REPL output transcript."},
    {"display/height-set", cfun_repl_set_height, "(repl/display/height-set &opt frame-id px)\nSet REPL panel height in pixels on FRAME-ID."},
    {nullptr, nullptr, nullptr},
};

extern "C" Janet cfun_test_ui_emit(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    NodeId nid = janet_getuinteger64(argv, 0);
    std::string ev_name = jhelp::to_std_string(argv[1]);
    Janet payload = argc >= 3 ? argv[2] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        auto bit = ui_event_bit_from_name(ev_name);
        if (!bit) {
            throw std::runtime_error("test/ui/emit: unsupported event type :" + ev_name);
        }
        auto &reg = UiNodeRegistry::instance();
        UiNode *n = reg.get(nid);
        if (!n) return janet_wrap_false();

        UiEvent ev;
        ev.bit = *bit;
        ev.target = nid;
        ev.frame_id = n->frame_id;
        if (*bit == UI_EV_CLICK) {
            ev.button = 1;
            ev.n_press = 1;
        } else if (*bit == UI_EV_DOUBLE_CLICK) {
            ev.button = 1;
            ev.n_press = 2;
        } else if (*bit == UI_EV_CONTEXT_MENU) {
            ev.button = 3;
            ev.n_press = 1;
        }
        if (janet_checktype(payload, JANET_TABLE) || janet_checktype(payload, JANET_STRUCT)) {
            const JanetKV *kvs = nullptr;
            int32_t len = 0, cap = 0;
            janet_dictionary_view(payload, &kvs, &len, &cap);
            for (int32_t i = 0; i < cap; ++i) {
                if (janet_checktype(kvs[i].key, JANET_NIL)) continue;
                std::string k = jhelp::to_std_string(kvs[i].key);
                Janet v = kvs[i].value;
                if (k == "x" && janet_checktype(v, JANET_NUMBER)) ev.x = janet_unwrap_number(v);
                else if (k == "y" && janet_checktype(v, JANET_NUMBER)) ev.y = janet_unwrap_number(v);
                else if (k == "root-x" && janet_checktype(v, JANET_NUMBER)) ev.root_x = janet_unwrap_number(v);
                else if (k == "root-y" && janet_checktype(v, JANET_NUMBER)) ev.root_y = janet_unwrap_number(v);
                else if (k == "dx" && janet_checktype(v, JANET_NUMBER)) ev.dx = janet_unwrap_number(v);
                else if (k == "dy" && janet_checktype(v, JANET_NUMBER)) ev.dy = janet_unwrap_number(v);
                else if (k == "w" && janet_checktype(v, JANET_NUMBER)) ev.w = janet_unwrap_number(v);
                else if (k == "h" && janet_checktype(v, JANET_NUMBER)) ev.h = janet_unwrap_number(v);
                else if (k == "button" && janet_checktype(v, JANET_NUMBER)) ev.button = static_cast<int>(janet_unwrap_number(v));
                else if (k == "n-press" && janet_checktype(v, JANET_NUMBER)) ev.n_press = static_cast<int>(janet_unwrap_number(v));
                else if (k == "item" && janet_checktype(v, JANET_NUMBER)) ev.item_id = static_cast<NodeId>(janet_unwrap_number(v));
                else if (k == "frame" && janet_checktype(v, JANET_NUMBER)) ev.frame_id = static_cast<FrameId>(janet_unwrap_number(v));
                else if (k == "phase") ev.phase = jhelp::to_std_string(v);
                else if (k == "text") ev.text = jhelp::to_std_string(v);
            }
        }
        reg.emit_event(ev);
        return janet_wrap_true();
    });
}

const JanetReg sim_cfuns[] = {
    {"input/key", cfun_sim_key, "(test/input/key frame-id key-str) or (test/input/key key-str)\nSimulate a normalized keypress into the frame key router (test mode only)."},
    {"repl/text", cfun_sim_repl_text, "(test/repl/text frame-id text) or (test/repl/text text)\nSet the REPL entry text in tests (test mode only)."},
    {"repl/eval", cfun_sim_repl_eval, "(test/repl/eval frame-id code) or (test/repl/eval code)\nSimulate typing and submitting CODE in the REPL widget (test mode only)."},
    {"input/pointer", cfun_sim_pointer, "(test/input/pointer buf-id x y)\nSimulate pointer movement at (X, Y) in buffer BUF-ID (test mode only)."},
    {"completion/hover", cfun_sim_completion_hover, "(test/completion/hover frame-id idx) or (test/completion/hover idx)\nHover item IDX in the completion popup (test mode only)."},
    {"completion/state", cfun_sim_completion_state, "(test/completion/state &opt frame-id)\nInspect open completion popup state and items (test mode only)."},
    {"ui/emit", cfun_test_ui_emit, "(test/ui/emit node event-type &opt payload)\nSynthesize a native UI node event for event-routing tests (test mode only)."},
    {nullptr, nullptr, nullptr},
};

extern "C" Janet cfun_native_ui_node_create(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 4);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *kind_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet props_val = argc >= 3 ? argv[2] : janet_wrap_nil();
    std::string owner = (argc >= 4 && !janet_checktype(argv[3], JANET_NIL))
                            ? jhelp::to_std_string(argv[3])
                            : std::string{};
    return jhelp::safe_cfun([&]() -> Janet {
        auto kind = ui_node_kind_from_name(kind_kw ? kind_kw : "");
        if (!kind) throw std::runtime_error("native/ui/node/create: unknown node kind");
        std::unordered_map<std::string, UiPropValue> props_map;
        bool has_draw = false;
        Janet draw_val = janet_wrap_nil();
        if (janet_checktype(props_val, JANET_TABLE) || janet_checktype(props_val, JANET_STRUCT)) {
            const JanetKV *kvs = nullptr;
            int32_t len = 0, cap = 0;
            janet_dictionary_view(props_val, &kvs, &len, &cap);
            for (int32_t i = 0; i < cap; ++i) {
                if (janet_checktype(kvs[i].key, JANET_NIL)) continue;
                std::string k = jhelp::to_std_string(kvs[i].key);
                if (k == "draw") {
                    has_draw = true;
                    draw_val = kvs[i].value;
                } else if (!k.empty()) {
                    props_map.emplace(std::move(k), janet_to_ui_prop(kvs[i].value));
                }
            }
        }
        NodeId nid = UiNodeRegistry::instance().create(fid, *kind, props_map, owner);
        if (has_draw) {
            UiNodeRegistry::instance().set_canvas_ops(nid, parse_canvas_ops(draw_val));
        }
        return jhelp::make_id(nid);
    });
}

extern "C" Janet cfun_native_ui_node_destroy(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_false();
    NodeId nid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(UiNodeRegistry::instance().destroy(nid, false) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_node_alive(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_false();
    NodeId nid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(UiNodeRegistry::instance().alive(nid) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_node_append(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId pid = janet_getuinteger64(argv, 0);
    NodeId cid = janet_getuinteger64(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(UiNodeRegistry::instance().append(pid, cid) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_node_insert(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    NodeId pid = janet_getuinteger64(argv, 0);
    NodeId cid = janet_getuinteger64(argv, 1);
    int idx = janet_getinteger(argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(UiNodeRegistry::instance().insert(pid, cid, idx) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_node_remove(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    NodeId cid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(UiNodeRegistry::instance().remove(cid) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_node_set(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId nid = janet_getuinteger64(argv, 0);
    Janet props_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        auto &reg = UiNodeRegistry::instance();
        if (!reg.alive(nid)) return janet_wrap_false();
        if (!janet_checktype(props_val, JANET_TABLE) && !janet_checktype(props_val, JANET_STRUCT)) {
            return janet_wrap_false();
        }
        const JanetKV *kvs = nullptr;
        int32_t len = 0, cap = 0;
        janet_dictionary_view(props_val, &kvs, &len, &cap);
        for (int32_t i = 0; i < cap; ++i) {
            if (janet_checktype(kvs[i].key, JANET_NIL)) continue;
            std::string k = jhelp::to_std_string(kvs[i].key);
            if (k == "draw") {
                reg.set_canvas_ops(nid, parse_canvas_ops(kvs[i].value));
            } else if (!k.empty()) {
                reg.set_prop(nid, k, janet_to_ui_prop(kvs[i].value));
            }
        }
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_node_get(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId nid = janet_getuinteger64(argv, 0);
    std::string key = jhelp::to_std_string(argv[1]);
    return jhelp::safe_cfun([&]() -> Janet {
        auto val = UiNodeRegistry::instance().get_prop(nid, key);
        return val ? ui_prop_to_janet(*val) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_native_ui_node_rect(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    NodeId nid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto r = UiNodeRegistry::instance().rect(nid);
        if (!r) return janet_wrap_nil();
        JanetTable *t = janet_table(4);
        janet_table_put(t, janet_ckeywordv("x"), janet_wrap_integer(r->x));
        janet_table_put(t, janet_ckeywordv("y"), janet_wrap_integer(r->y));
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_integer(r->w));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_integer(r->h));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_native_ui_node_place(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId nid = janet_getuinteger64(argv, 0);
    Janet pl_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        UiNode *n = UiNodeRegistry::instance().get(nid);
        if (!n) throw std::runtime_error("native/ui/node/place: node is not alive");
        Frame *f = App::instance().get_frame(n->frame_id);
        if (!f) return janet_wrap_false();
        UiPlacement p = parse_ui_placement(pl_val);
        return janet_wrap_boolean(f->place_node(nid, p) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_region_set(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *reg_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet nodes_val = argv[2];
    return jhelp::safe_cfun([&]() -> Janet {
        auto r = ui_region_from_name(reg_kw ? reg_kw : "");
        if (!r) throw std::runtime_error("native/ui/region/set: unknown region");
        const Janet *items = nullptr;
        int32_t len = 0;
        if (!janet_indexed_view(nodes_val, &items, &len)) {
            throw std::runtime_error("native/ui/region/set: nodes must be indexed");
        }
        std::vector<NodeId> ids;
        ids.reserve(static_cast<size_t>(len));
        for (int32_t i = 0; i < len; ++i) {
            if (!janet_checktype(items[i], JANET_NUMBER)) {
                throw std::runtime_error("native/ui/region/set: node id must be a number");
            }
            ids.push_back(static_cast<NodeId>(jhelp::bounded_number(janet_unwrap_number(items[i]), 0.0, 1e15, 0.0)));
        }
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        return janet_wrap_boolean(f->region_set(*r, ids) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_region_get(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *reg_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    return jhelp::safe_cfun([&]() -> Janet {
        auto r = ui_region_from_name(reg_kw ? reg_kw : "");
        if (!r) throw std::runtime_error("native/ui/region/get: unknown region");
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_array(janet_array(0));
        return jhelp::make_id_array(f->region_get(*r));
    });
}

extern "C" Janet cfun_native_ui_float_open(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    FrameId fid = janet_getuinteger64(argv, 0);
    NodeId nid = janet_getuinteger64(argv, 1);
    Janet pl_val = argv[2];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        UiPlacement p = parse_ui_placement(pl_val);
        return janet_wrap_boolean(f->open_float(nid, p) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_float_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_false();
    NodeId nid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        UiNode *n = UiNodeRegistry::instance().get(nid);
        if (!n) return janet_wrap_false();
        Frame *f = App::instance().get_frame(n->frame_id);
        if (!f) return janet_wrap_false();
        return janet_wrap_boolean(f->close_float(nid) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_frame_node(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    std::string name = jhelp::to_std_string(argv[1]);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_nil();
        return jhelp::make_id(f->named_node(name));
    });
}

extern "C" Janet cfun_native_ui_frame_set_node(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    FrameId fid = janet_getuinteger64(argv, 0);
    std::string name = jhelp::to_std_string(argv[1]);
    NodeId nid = janet_checktype(argv[2], JANET_NIL) ? 0 : janet_getuinteger64(argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        f->set_named_node(name, nid);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_node_focus(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_false();
    NodeId nid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        UiNode *n = UiNodeRegistry::instance().get(nid);
        if (!n) return janet_wrap_false();
        Frame *f = App::instance().get_frame(n->frame_id);
        return janet_wrap_boolean(f && f->focus_node(nid) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_frame_focused_node(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        NodeId nid = f ? f->focused_node_id() : 0;
        return nid != 0 ? jhelp::make_id(nid) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_native_ui_frame_modal_node(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        NodeId nid = f ? f->active_modal_node() : 0;
        return nid != 0 ? jhelp::make_id(nid) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_native_ui_node_parent(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_nil();
    NodeId nid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        NodeId pid = UiNodeRegistry::instance().parent_of(nid);
        return pid != 0 ? jhelp::make_id(pid) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_native_ui_node_children(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_array(janet_array(0));
    NodeId nid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        const UiNode *n = UiNodeRegistry::instance().get(nid);
        return n ? jhelp::make_id_array(n->children) : janet_wrap_array(janet_array(0));
    });
}

extern "C" Janet cfun_native_ui_pane_focus_from_entry(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    PaneId pid = janet_getuinteger64(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        f->set_focused_pane_from_entry(pid);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_id_next(int32_t argc, Janet *argv) {
    (void)argv;
    janet_fixarity(argc, 0);
    return jhelp::make_id(next_handle_id());
}

extern "C" Janet cfun_native_ui_pane_node(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_nil();
    PaneId pid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        NodeId nid = UiNodeRegistry::instance().node_id_for_pane(pid);
        return nid != 0 ? jhelp::make_id(nid) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_native_ui_pane_clear_last_focused(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_false();
    PaneId pid = janet_getuinteger64(argv, 0);
    App::instance().clear_last_focused_pane(pid);
    return janet_wrap_true();
}

extern "C" Janet cfun_native_ui_frame_size(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_nil();
        auto [w, h] = f->window_size();
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_integer(w));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_integer(h));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_native_ui_frame_set_focused_pane(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    PaneId pid = janet_getuinteger64(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f || f->is_closing()) return janet_wrap_false();
        f->set_focused_pane(pid);
        return janet_wrap_boolean(f->focused_pane() == pid ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_frame_redraw_panes(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 3);
    FrameId fid = janet_getuinteger64(argv, 0);
    bool async = argc >= 2 && janet_truthy(argv[1]) != 0;
    bool hdr = argc >= 3 && janet_truthy(argv[2]) != 0;
    return jhelp::safe_cfun([&]() -> Janet {
        if (!App::instance().get_frame(fid)) return janet_wrap_false();
        if (async) {
            WorkerPool::post_main([fid, hdr]() {
                App::instance().redraw_frame_panes(fid);
                if (hdr) App::instance().call_hook_safe("on-header-refresh", {});
            });
        } else {
            App::instance().redraw_frame_panes(fid);
            if (hdr) App::instance().call_hook_safe("on-header-refresh", {});
        }
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_buffer_view_create(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    FrameId fid = janet_getuinteger64(argv, 0);
    BufId bid = janet_checktype(argv[1], JANET_NIL) ? 0 : janet_getuinteger64(argv, 1);
    PaneId pid = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) ? janet_getuinteger64(argv, 2) : 0;
    return jhelp::safe_cfun([&]() -> Janet {
        ViewId vid = BufferViewRegistry::instance().create(fid, bid, pid);
        return jhelp::make_id(vid);
    });
}

extern "C" Janet cfun_native_ui_buffer_view_destroy(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_false();
    ViewId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(BufferViewRegistry::instance().destroy(vid) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_buffer_view_alive(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_false();
    ViewId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(BufferViewRegistry::instance().alive(vid) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_buffer_view_buffer(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_nil();
    ViewId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        const BufferView *bv = BufferViewRegistry::instance().get(vid);
        return (bv && bv->buf_id != 0) ? jhelp::make_id(bv->buf_id) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_native_ui_buffer_view_pane(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_nil();
    ViewId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        const BufferView *bv = BufferViewRegistry::instance().get(vid);
        return (bv && bv->pane_id != 0) ? jhelp::make_id(bv->pane_id) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_native_ui_buffer_view_set_pane(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    ViewId vid = janet_getuinteger64(argv, 0);
    PaneId pid = janet_checktype(argv[1], JANET_NIL) ? 0 : janet_getuinteger64(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(BufferViewRegistry::instance().set_pane_context(vid, pid) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_buffer_view_node(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_nil();
    ViewId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        const BufferView *bv = BufferViewRegistry::instance().get(vid);
        return (bv && bv->host_node != 0) ? jhelp::make_id(bv->host_node) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_native_ui_buffer_view_doc_state(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_nil();
    ViewId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        const BufferView *bv = BufferViewRegistry::instance().get(vid);
        if (!bv) return janet_wrap_nil();
        auto buf = bv->buf_id != 0 ? App::instance().get_buffer(bv->buf_id) : nullptr;
        if (!buf || buf->type != BufType::Document || !buf->doc || buf->doc->needs_password()) {
            return janet_wrap_nil();
        }
        int cur_page = buf->default_page;
        double cur_zoom = buf->default_zoom;
        double cur_y = 0.0;
        if (bv->widget && LR_IS_DOC_VIEW(bv->widget)) {
            cur_page = lr_doc_view_current_page(LR_DOC_VIEW(bv->widget));
            cur_zoom = lr_doc_view_zoom(LR_DOC_VIEW(bv->widget));
            cur_y = lr_doc_view_scroll_y(LR_DOC_VIEW(bv->widget));
        }
        const char *rc = "none";
        if (buf->doc_recolor == DocRecolorMode::Dark) rc = "dark";
        else if (buf->doc_recolor == DocRecolorMode::Sepia) rc = "sepia";

        JanetTable *t = janet_table(5);
        janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(buf->canonical_path));
        janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(cur_page));
        janet_table_put(t, janet_ckeywordv("zoom"), janet_wrap_number(cur_zoom));
        janet_table_put(t, janet_ckeywordv("y-offset"), janet_wrap_number(cur_y));
        janet_table_put(t, janet_ckeywordv("recolor"), jhelp::make_str(rc));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_native_ui_node_watch(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    if (janet_checktype(argv[0], JANET_NIL)) return janet_wrap_false();
    NodeId nid = janet_getuinteger64(argv, 0);
    Janet list_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        uint32_t mask = 0;
        if (!janet_checktype(list_val, JANET_NIL)) {
            const Janet *items = nullptr;
            int32_t len = 0;
            if (!janet_indexed_view(list_val, &items, &len)) {
                throw std::runtime_error("native/ui/node/watch: event list must be an array or tuple");
            }
            for (int32_t i = 0; i < len; ++i) {
                std::string name = jhelp::to_std_string(items[i]);
                auto bit = ui_event_bit_from_name(name);
                if (!bit) {
                    throw std::runtime_error("native/ui/node/watch: unsupported event type :" + name);
                }
                mask |= static_cast<uint32_t>(*bit);
            }
        }
        return janet_wrap_boolean(UiNodeRegistry::instance().set_event_watch(nid, mask) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_view_create(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 5);
    FrameId fid = janet_getuinteger64(argv, 0);
    std::string present = jhelp::to_std_string(argv[1]);
    uint64_t source_id = janet_getuinteger64(argv, 2);
    Janet opts = argc >= 4 ? argv[3] : janet_wrap_nil();
    std::string owner = (argc >= 5 && !janet_checktype(argv[4], JANET_NIL))
                            ? jhelp::to_std_string(argv[4])
                            : std::string{};
    return jhelp::safe_cfun([&]() -> Janet {
        UiViewPresent pk = UiViewPresent::List;
        if (present == "list") pk = UiViewPresent::List;
        else if (present == "grid") pk = UiViewPresent::Grid;
        else throw std::runtime_error("native/ui/view/create: unsupported presentation :" + present);
        int max_h = -1;
        if (auto mh = jhelp::opt_number_field(opts, "max-height")) {
            max_h = static_cast<int>(std::llround(jhelp::bounded_number(*mh, -1, 4096, -1)));
        }
        int cols = 4;
        if (auto c = jhelp::opt_number_field(opts, "columns")) {
            cols = static_cast<int>(std::llround(jhelp::bounded_number(*c, 1, 16, 4)));
        }
        int thumb_h = 140;
        if (auto th = jhelp::opt_number_field(opts, "thumb-height")) {
            thumb_h = static_cast<int>(std::llround(jhelp::bounded_number(*th, 24, 480, 140)));
        }
        bool single_click = jhelp::opt_bool_field(opts, "single-click-activate").value_or(false);
        std::string css_cls = jhelp::opt_string_field(opts, "css-class").value_or("");
        NodeId nid = UiViewRegistry::instance().create_view(
            fid, pk, source_id, owner, max_h, single_click, css_cls, cols, thumb_h);
        if (VirtualView *v = UiViewRegistry::instance().get(nid)) {
            if (auto mm = jhelp::opt_string_field(opts, "meta-mode")) {
                if (*mm == "compact") v->set_meta_display(UiListMetaDisplay::Compact);
                else if (*mm == "hidden") v->set_meta_display(UiListMetaDisplay::Hidden);
                else v->set_meta_display(UiListMetaDisplay::Full);
            }
            if (auto foc = jhelp::opt_bool_field(opts, "focusable")) v->set_focusable(*foc);
            if (auto pnh = jhelp::opt_bool_field(opts, "propagate-natural-height")) {
                v->set_propagate_natural_height(*pnh);
            }
        }
        return jhelp::make_id(nid);
    });
}

extern "C" Janet cfun_native_ui_view_set_source(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId vid = janet_getuinteger64(argv, 0);
    uint64_t sid = janet_checktype(argv[1], JANET_NIL) ? 0 : janet_getuinteger64(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        v->set_source(sid);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_view_set_opts(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId vid = janet_getuinteger64(argv, 0);
    Janet opts = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        if (auto p = jhelp::opt_string_field(opts, "present")) {
            if (*p == "list") v->set_present(UiViewPresent::List);
            else if (*p == "grid") v->set_present(UiViewPresent::Grid);
            else throw std::runtime_error("native/ui/view/set-opts!: unsupported presentation :" + *p);
        }
        if (auto cols = jhelp::opt_number_field(opts, "columns")) {
            v->set_columns(static_cast<int>(std::llround(jhelp::bounded_number(*cols, 1, 16, 4))));
        }
        if (auto th = jhelp::opt_number_field(opts, "thumb-height")) {
            v->set_thumb_height(static_cast<int>(std::llround(jhelp::bounded_number(*th, 24, 480, 140))));
        }
        if (auto mm = jhelp::opt_string_field(opts, "meta-mode")) {
            if (*mm == "compact") v->set_meta_display(UiListMetaDisplay::Compact);
            else if (*mm == "hidden") v->set_meta_display(UiListMetaDisplay::Hidden);
            else v->set_meta_display(UiListMetaDisplay::Full);
        }
        if (auto mh = jhelp::opt_number_field(opts, "max-height")) {
            v->set_max_content_height(static_cast<int>(std::llround(jhelp::bounded_number(*mh, -1, 4096, -1))));
        }
        if (auto sc = jhelp::opt_bool_field(opts, "single-click-activate")) v->set_single_click_activate(*sc);
        if (auto foc = jhelp::opt_bool_field(opts, "focusable")) v->set_focusable(*foc);
        if (auto pnh = jhelp::opt_bool_field(opts, "propagate-natural-height")) {
            v->set_propagate_natural_height(*pnh);
        }
        if (auto cls = jhelp::opt_string_field(opts, "css-class")) v->set_list_css_class(*cls);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_view_refresh(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    NodeId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        v->refresh();
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_view_select(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    NodeId vid = janet_getuinteger64(argv, 0);
    int idx = janet_getinteger(argv, 1);
    bool emit = argc < 3 || janet_truthy(argv[2]) != 0;
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        return janet_wrap_boolean(v->select_index(idx, emit) ? 1 : 0);
    });
}

extern "C" Janet cfun_native_ui_view_move(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId vid = janet_getuinteger64(argv, 0);
    int delta = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        v->move_selection(delta);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_view_move_2d(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    NodeId vid = janet_getuinteger64(argv, 0);
    int dx = janet_getinteger(argv, 1);
    int dy = janet_getinteger(argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        v->move_selection_2d(dx, dy);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_view_activate(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    NodeId vid = janet_getuinteger64(argv, 0);
    int idx = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? janet_getinteger(argv, 1) : -1;
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        if (idx >= 0) v->activate_index(idx);
        else v->activate_selected();
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_view_scroll_to(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId vid = janet_getuinteger64(argv, 0);
    int idx = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        v->scroll_to_index(idx);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_view_scroll_by(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    NodeId vid = janet_getuinteger64(argv, 0);
    double dy = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_false();
        v->scroll_by(dy);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_native_ui_view_selection(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    NodeId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_nil();
        int idx = v->selected_index();
        if (idx < 0) return janet_wrap_nil();
        auto item = v->selected_item();
        JanetTable *t = janet_table(4);
        janet_table_put(t, janet_ckeywordv("index"), janet_wrap_integer(idx));
        janet_table_put(t, janet_ckeywordv("item"), item ? item->raw.get() : janet_wrap_nil());
        janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(item ? item->title : ""));
        janet_table_put(t, janet_ckeywordv("group-header"),
                        janet_wrap_boolean((item && item->group_header) ? 1 : 0));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_native_ui_view_stats(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    NodeId vid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        VirtualView *v = UiViewRegistry::instance().get(vid);
        if (!v) return janet_wrap_nil();
        UiListViewStats st = v->stats();
        int sel_ord = 0;
        int total_sel = 0;
        v->selectable_counts(&sel_ord, &total_sel);
        JanetTable *t = janet_table(10);
        janet_table_put(t, janet_ckeywordv("present"),
                        janet_ckeywordv(st.present == UiViewPresent::Grid ? "grid" : "list"));
        janet_table_put(t, janet_ckeywordv("columns"), janet_wrap_integer(st.columns));
        janet_table_put(t, janet_ckeywordv("count"), janet_wrap_integer(st.total_count));
        janet_table_put(t, janet_ckeywordv("selected-ordinal"), janet_wrap_integer(sel_ord));
        janet_table_put(t, janet_ckeywordv("selectable-count"), janet_wrap_integer(total_sel));
        janet_table_put(t, janet_ckeywordv("window-start"), janet_wrap_integer(st.window_start));
        janet_table_put(t, janet_ckeywordv("window-end"), janet_wrap_integer(st.window_end));
        janet_table_put(t, janet_ckeywordv("window-cap"), janet_wrap_integer(st.window_cap));
        janet_table_put(t, janet_ckeywordv("window-requests"), janet_wrap_integer(st.window_requests));
        janet_table_put(t, janet_ckeywordv("last-request-size"), janet_wrap_integer(st.last_request_size));
        return janet_wrap_table(t);
    });
}

const JanetReg native_ui_cfuns[] = {
    {"node/create", cfun_native_ui_node_create, "(native/ui/node/create fid kind &opt props owner)\nCreate a retained GTK-backed UI node in frame FID and return its NodeId."},
    {"node/destroy!", cfun_native_ui_node_destroy, "(native/ui/node/destroy! node)\nRecursively detach and destroy UI node NODE and its subtree."},
    {"node/alive?", cfun_native_ui_node_alive, "(native/ui/node/alive? node)\nReturn true if NODEId refers to a live node handle."},
    {"node/append!", cfun_native_ui_node_append, "(native/ui/node/append! parent child)\nAppend CHILD node to container node PARENT."},
    {"node/insert!", cfun_native_ui_node_insert, "(native/ui/node/insert! parent child index)\nInsert CHILD node into container PARENT at 0-based INDEX."},
    {"node/remove!", cfun_native_ui_node_remove, "(native/ui/node/remove! child)\nDetach CHILD node from its parent without destroying it."},
    {"node/set!", cfun_native_ui_node_set, "(native/ui/node/set! node props)\nApply property table/struct PROPS (style, text, layout, tooltip) to NODE."},
    {"node/get", cfun_native_ui_node_get, "(native/ui/node/get node key)\nRead cached property value KEY from NODE."},
    {"node/rect", cfun_native_ui_node_rect, "(native/ui/node/rect node)\nReturn last allocated `{:x :y :w :h}` rectangle in frame coordinates for NODE."},
    {"node/place", cfun_native_ui_node_place, "(native/ui/node/place node placement)\nUpdate float placement geometry/anchor/z/modal table on floating NODE."},
    {"node/parent", cfun_native_ui_node_parent, "(native/ui/node/parent node)\nReturn parent NodeId of NODE, or nil if root/unattached."},
    {"node/children", cfun_native_ui_node_children, "(native/ui/node/children node)\nReturn array of direct child NodeIds of container NODE in visual order."},
    {"node/watch", cfun_native_ui_node_watch, "(native/ui/node/watch node event-types)\nSubscribe NODE to native GTK events (:click, :hover, :change, :activate, :focus-in, etc.)."},
    {"node/focus!", cfun_native_ui_node_focus, "(native/ui/node/focus! node)\nGrab GTK input focus on NODE."},
    {"pane/focus-from-entry", cfun_native_ui_pane_focus_from_entry, "(native/ui/pane/focus-from-entry fid pid)\nFocus pane PID on frame FID without stealing GTK focus from its active input entry."},
    {"id/next", cfun_native_ui_id_next, "(native/ui/id/next)\nAllocate a unique monotonic handle id."},
    {"pane/node", cfun_native_ui_pane_node, "(native/ui/pane/node pid)\nReturn the :native NodeId hosting pane PID, or nil."},
    {"pane/clear-last-focused", cfun_native_ui_pane_clear_last_focused, "(native/ui/pane/clear-last-focused pid)\nClear C++ last-focused pane cache when it matches PID."},
    {"frame/size", cfun_native_ui_frame_size, "(native/ui/frame/size fid)\nReturn `{:w :h}` window dimensions for frame FID."},
    {"frame/set-focused-pane", cfun_native_ui_frame_set_focused_pane, "(native/ui/frame/set-focused-pane fid pid)\nSet focused pane PID on frame FID, updating focus ring and capture mode."},
    {"frame/redraw-panes", cfun_native_ui_frame_redraw_panes, "(native/ui/frame/redraw-panes fid &opt async? header-refresh?)\nRedraw all pane views on frame FID (optionally queued on main loop and refreshing header)."},
    {"buffer-view/create", cfun_native_ui_buffer_view_create, "(native/ui/buffer-view/create fid buf-id &opt pane-id)\nCreate a decoupled native BufferView for BUF-ID with optional PANE-ID context."},
    {"buffer-view/destroy!", cfun_native_ui_buffer_view_destroy, "(native/ui/buffer-view/destroy! vid)\nDestroy native BufferView VID and release its widget reference."},
    {"buffer-view/alive?", cfun_native_ui_buffer_view_alive, "(native/ui/buffer-view/alive? vid)\nReturn true if BufferView VID is alive."},
    {"buffer-view/buffer", cfun_native_ui_buffer_view_buffer, "(native/ui/buffer-view/buffer vid)\nReturn the BufId bound to BufferView VID, or nil if empty."},
    {"buffer-view/pane", cfun_native_ui_buffer_view_pane, "(native/ui/buffer-view/pane vid)\nReturn the optional PaneId context of BufferView VID, or nil."},
    {"buffer-view/set-pane!", cfun_native_ui_buffer_view_set_pane, "(native/ui/buffer-view/set-pane! vid pid)\nUpdate the optional PaneId context of BufferView VID."},
    {"buffer-view/node", cfun_native_ui_buffer_view_node, "(native/ui/buffer-view/node vid)\nReturn the host :native NodeId currently displaying BufferView VID, or nil."},
    {"buffer-view/doc-state", cfun_native_ui_buffer_view_doc_state, "(native/ui/buffer-view/doc-state vid)\nReturn live document viewport state `{:path :page :zoom :y-offset :recolor}` for BufferView VID, or nil."},
    {"region/set", cfun_native_ui_region_set, "(native/ui/region/set fid region nodes)\nSet ordered child nodes mounted in frame FID region (:top, :bottom, :left, :right, :center, :float)."},
    {"region/get", cfun_native_ui_region_get, "(native/ui/region/get fid region)\nReturn array of NodeIds currently mounted in frame FID region."},
    {"float/open", cfun_native_ui_float_open, "(native/ui/float/open fid node placement)\nMount NODE as a floating overlay on FID using PLACEMENT geometry."},
    {"float/close", cfun_native_ui_float_close, "(native/ui/float/close node)\nUnmount floating NODE from its frame overlay without destroying it."},
    {"frame/node", cfun_native_ui_frame_node, "(native/ui/frame/node fid name)\nLook up named builtin/registered node (e.g. :modeline, :overlay-panel, :root) on FID."},
    {"frame/set-node!", cfun_native_ui_frame_set_node, "(native/ui/frame/set-node! fid name node-id)\nRegister NODE-ID under named slot NAME on frame FID."},
    {"frame/focused-node", cfun_native_ui_frame_focused_node, "(native/ui/frame/focused-node fid)\nReturn NodeId owning current GTK focus inside FID, or nil."},
    {"frame/modal-node", cfun_native_ui_frame_modal_node, "(native/ui/frame/modal-node fid)\nReturn topmost active modal floating NodeId on FID, or nil."},
    {"view/create", cfun_native_ui_view_create, "(native/ui/view/create fid present source-id &opt opts owner)\nCreate a virtualized native list/grid view bound to SOURCE-ID under FID."},
    {"view/set-source!", cfun_native_ui_view_set_source, "(native/ui/view/set-source! view source-id)\nBind virtual view VIEW to a different data source id."},
    {"view/set-opts!", cfun_native_ui_view_set_opts, "(native/ui/view/set-opts! view opts)\nUpdate presentation options (:cols, :thumb-h, :layout) on virtual view VIEW."},
    {"view/refresh", cfun_native_ui_view_refresh, "(native/ui/view/refresh view)\nPull updated items/sections from the bound data source into virtual view VIEW."},
    {"view/select!", cfun_native_ui_view_select, "(native/ui/view/select! view idx &opt emit?)\nMove virtual view VIEW selection to item index IDX."},
    {"view/move!", cfun_native_ui_view_move, "(native/ui/view/move! view delta)\nMove virtual view VIEW selection linearly by DELTA rows/items."},
    {"view/move-2d!", cfun_native_ui_view_move_2d, "(native/ui/view/move-2d! view dx dy)\nMove virtual view VIEW selection in 2D grid coordinates by `(dx, dy)`."},
    {"view/activate!", cfun_native_ui_view_activate, "(native/ui/view/activate! view &opt idx)\nActivate currently selected (or IDX) item in virtual view VIEW."},
    {"view/scroll-to", cfun_native_ui_view_scroll_to, "(native/ui/view/scroll-to view idx)\nScroll virtual view VIEW so item IDX is visible."},
    {"view/scroll-by", cfun_native_ui_view_scroll_by, "(native/ui/view/scroll-by view dy)\nScroll virtual view VIEW vertically by DY pixels."},
    {"view/selection", cfun_native_ui_view_selection, "(native/ui/view/selection view)\nReturn `{:index :item :count}` for current selection in virtual view VIEW."},
    {"view/stats", cfun_native_ui_view_stats, "(native/ui/view/stats view)\nReturn virtualization metrics (rendered widgets, pool size, visible range) for VIEW."},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_janet_bindings(JanetTable *env) {
    g_main_thread_id = std::this_thread::get_id();
    janet_cfuns_prefix(env, "frame", frame_cfuns);
    janet_cfuns_prefix(env, "pane", pane_cfuns); janet_cfuns_prefix(env, "buf", buf_cfuns);
    janet_cfuns_prefix(env, "text", text_cfuns); janet_cfuns_prefix(env, "doc", doc_cfuns);
    janet_cfuns_prefix(env, "canvas", canvas_cfuns); janet_cfuns_prefix(env, "list", list_cfuns);
    janet_cfuns_prefix(env, "overlay", overlay_cfuns); janet_cfuns_prefix(env, "ui", ui_cfuns);
    janet_cfuns_prefix(env, "native/ui", native_ui_cfuns);
    janet_cfuns_prefix(env, "completion", completion_cfuns); janet_cfuns_prefix(env, "editor", editor_cfuns);
    janet_cfuns_prefix(env, "input", input_cfuns); janet_cfuns_prefix(env, "sys", sys_cfuns);
    janet_cfuns_prefix(env, "db", db_cfuns); janet_cfuns_prefix(env, "ipc", daemon_cfuns);
    janet_cfuns_prefix(env, "hook", hook_cfuns);
    if (std::getenv("VERSO_TEST_MODE")) { janet_cfuns_prefix(env, "test", frame_test_cfuns);
        janet_cfuns_prefix(env, "test", sim_cfuns);
    }
    janet_cfuns_prefix(env, "repl", repl_cfuns);

    register_http_ext(env); register_http_batch_ext(env); register_json_ext(env); register_fs_watch_ext(env);
    register_fuzzy_ext(env); register_img_ext(env); register_zip_ext(env); register_zip_write_ext(env);
    register_crypto_ext(env); register_hash_ext(env); register_portal_ext(env); register_ocr_ext(env);
    register_discord_ext(env); register_audio_ext(env); register_proc_ext(env);
}

} // namespace lr

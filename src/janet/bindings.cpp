#include "janet/bindings.hpp"
#include "core/database.hpp"
#include "core/jobs.hpp"
#include "doc/doc_view.hpp"
#include "doc/mupdf_doc.hpp"
#include "ext/extensions.hpp"
#include "janet/helpers.hpp"
#include "ui/app.hpp"
#include "ui/buffer.hpp"
#include "ui/frame.hpp"
#include "ui/list_view.hpp"

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <stdexcept>
#include <string>
#include <vector>

namespace lr {

namespace {

PaneNode *active_pane_for_buffer(BufId bid) {
    auto &app = App::instance();
    if (Frame *f = app.current_frame()) {
        if (PaneNode *p = f->panes().find_pane(f->focused_pane())) {
            if (p->buf_id == bid) return p;
        }
    }
    if (auto buf = app.get_buffer(bid)) {
        for (PaneId pid : buf->attached_panes) {
            if (PaneNode *p = app.find_pane(pid)) return p;
        }
    }
    return nullptr;
}

Janet toc_to_janet(const std::vector<TocNode> &nodes) {
    JanetArray *arr = janet_array(static_cast<int32_t>(nodes.size()));
    for (const auto &n : nodes) {
        JanetTable *t = janet_table(3);
        janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(n.title));
        janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(static_cast<double>(n.page)));
        janet_table_put(t, janet_ckeywordv("children"), toc_to_janet(n.children));
        janet_array_push(arr, janet_wrap_table(t));
    }
    return janet_wrap_array(arr);
}

Janet stext_hit_to_janet(const StextHit &hit) {
    if (!hit.valid) return janet_wrap_nil();
    Janet wb[4] = {
        janet_wrap_number(hit.word_bbox.x0),
        janet_wrap_number(hit.word_bbox.y0),
        janet_wrap_number(hit.word_bbox.x1),
        janet_wrap_number(hit.word_bbox.y1),
    };
    Janet cb[4] = {
        janet_wrap_number(hit.char_bbox.x0),
        janet_wrap_number(hit.char_bbox.y0),
        janet_wrap_number(hit.char_bbox.x1),
        janet_wrap_number(hit.char_bbox.y1),
    };
    JanetTable *t = janet_table(8);
    janet_table_put(t, janet_ckeywordv("char-idx"), janet_wrap_number(hit.char_idx));
    janet_table_put(t, janet_ckeywordv("word"), jhelp::make_str(hit.word));
    janet_table_put(t, janet_ckeywordv("word-bbox"), janet_wrap_tuple(janet_tuple_n(wb, 4)));
    janet_table_put(t, janet_ckeywordv("char-bbox"), janet_wrap_tuple(janet_tuple_n(cb, 4)));
    janet_table_put(t, janet_ckeywordv("word-start"), janet_wrap_number(hit.word_start));
    janet_table_put(t, janet_ckeywordv("word-end"), janet_wrap_number(hit.word_end));
    janet_table_put(t, janet_ckeywordv("line-start"), janet_wrap_number(hit.line_start));
    janet_table_put(t, janet_ckeywordv("line-end"), janet_wrap_number(hit.line_end));
    return janet_wrap_table(t);
}

// ---------- frame/* ----------

extern "C" Janet cfun_frame_new(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    Janet opts = argc >= 1 ? argv[0] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::string title = jhelp::opt_string_field(opts, "title").value_or("");
        int w = static_cast<int>(jhelp::opt_number_field(opts, "width").value_or(1360.0));
        int h = static_cast<int>(jhelp::opt_number_field(opts, "height").value_or(860.0));
        BufId bid = 0;
        if (auto b = jhelp::opt_number_field(opts, "buf")) {
            bid = static_cast<BufId>(*b);
        }
        FrameId fid = App::instance().create_frame(title, w, h, bid);
        if (fid == 0) throw std::runtime_error("frame/new failed");
        return jhelp::make_id(fid);
    });
}

extern "C" Janet cfun_frame_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().close_frame(fid) ? 1 : 0);
    });
}

extern "C" Janet cfun_frame_current(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        return f ? jhelp::make_id(f->id()) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_frame_focus(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        App::instance().set_current_frame(fid);
        f->present_with_token(App::instance().activation_token());
        App::instance().set_activation_token("");
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_frame_set_title(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *title = janet_getcstring(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) {
            f->set_title(title ? title : "");
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_frame_panes(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_array(janet_array(0));
        std::vector<PaneId> pids;
        f->panes().collect_panes(pids);
        JanetArray *arr = janet_array(static_cast<int32_t>(pids.size()));
        for (PaneId pid : pids) janet_array_push(arr, jhelp::make_id(pid));
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_frame_active_pane(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        return f ? jhelp::make_id(f->focused_pane()) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_frame_repl_height(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        return janet_wrap_number(f ? f->repl_height() : 0);
    });
}

extern "C" Janet cfun_frame_list(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto fids = App::instance().frame_ids();
        JanetArray *arr = janet_array(static_cast<int32_t>(fids.size()));
        for (FrameId fid : fids) janet_array_push(arr, jhelp::make_id(fid));
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_frame_set_fullscreen(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        bool next = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? (janet_truthy(argv[1]) != 0) : !f->is_fullscreen();
        f->set_fullscreen(next);
        return janet_wrap_boolean(next ? 1 : 0);
    });
}

extern "C" Janet cfun_frame_is_fullscreen(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        return janet_wrap_boolean(f && f->is_fullscreen() ? 1 : 0);
    });
}

extern "C" Janet cfun_frame_chrome_state(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_nil();
        JanetTable *t = janet_table(8);
        janet_table_put(t, janet_ckeywordv("topbar"), janet_wrap_boolean(f->is_topbar_visible() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("modeline"), janet_wrap_boolean(f->is_modeline_visible() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("sidebar"), janet_wrap_boolean(f->is_sidebar_open() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("repl"), janet_wrap_boolean(f->is_repl_open() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("fullscreen"), janet_wrap_boolean(f->is_fullscreen() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("audio-bar"), janet_wrap_boolean(f->is_audio_bar_visible() ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("audio-bar-height"), janet_wrap_number(f->audio_bar_height()));
        return janet_wrap_table(t);
    });
}

Janet serialize_pane_node(const PaneNode *n) {
    if (!n) return janet_wrap_nil();
    if (n->is_leaf) {
        JanetTable *t = janet_table(8);
        janet_table_put(t, janet_ckeywordv("leaf"), janet_wrap_true());
        janet_table_put(t, janet_ckeywordv("pane-id"), jhelp::make_id(n->pane_id));
        if (auto buf = App::instance().get_buffer(n->buf_id)) {
            const char *bt = "text";
            switch (buf->type) {
            case BufType::Document: bt = "document"; break;
            case BufType::Canvas: bt = "canvas"; break;
            case BufType::List: bt = "list"; break;
            case BufType::Grid: bt = "grid"; break;
            case BufType::Text: bt = "text"; break;
            case BufType::Repl: bt = "repl"; break;
            }
            janet_table_put(t, janet_ckeywordv("buf-type"), janet_ckeywordv(bt));
            janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(buf->title));
            if (buf->type == BufType::Document && buf->doc && !buf->doc->needs_password()) {
                janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(buf->canonical_path));
                int cur_page = buf->default_page;
                double cur_zoom = buf->default_zoom;
                double cur_y = 0.0;
                if (n->view_widget && LR_IS_DOC_VIEW(n->view_widget)) {
                    cur_page = lr_doc_view_current_page(LR_DOC_VIEW(n->view_widget));
                    cur_zoom = lr_doc_view_zoom(LR_DOC_VIEW(n->view_widget));
                    cur_y = lr_doc_view_scroll_y(LR_DOC_VIEW(n->view_widget));
                }
                janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(cur_page));
                janet_table_put(t, janet_ckeywordv("zoom"), janet_wrap_number(cur_zoom));
                janet_table_put(t, janet_ckeywordv("y-offset"), janet_wrap_number(cur_y));
                const char *rc = "none";
                if (buf->doc_recolor == DocRecolorMode::Dark) rc = "dark";
                else if (buf->doc_recolor == DocRecolorMode::Sepia) rc = "sepia";
                janet_table_put(t, janet_ckeywordv("recolor"), jhelp::make_str(rc));
            }
        }
        return janet_wrap_table(t);
    }

    JanetTable *t = janet_table(4);
    janet_table_put(t, janet_ckeywordv("leaf"), janet_wrap_false());
    janet_table_put(t, janet_ckeywordv("orient"),
                    jhelp::make_str(n->orientation == GTK_ORIENTATION_VERTICAL ? "horizontal" : "vertical"));
    int pos = n->paned && GTK_IS_PANED(n->paned) ? gtk_paned_get_position(GTK_PANED(n->paned)) : 0;
    janet_table_put(t, janet_ckeywordv("pos"), janet_wrap_number(pos));
    janet_table_put(t, janet_ckeywordv("first"), serialize_pane_node(n->first.get()));
    janet_table_put(t, janet_ckeywordv("second"), serialize_pane_node(n->second.get()));
    return janet_wrap_table(t);
}

extern "C" Janet cfun_frame_serialize(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    FrameId fid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_nil();
        int w = 1360, h = 860;
        if (GtkWindow *win = f->gtk_window()) {
            w = gtk_widget_get_width(GTK_WIDGET(win));
            h = gtk_widget_get_height(GTK_WIDGET(win));
            if (w <= 0) w = 1360;
            if (h <= 0) h = 860;
        }
        JanetTable *out = janet_table(5);
        janet_table_put(out, janet_ckeywordv("frame-id"), jhelp::make_id(fid));
        janet_table_put(out, janet_ckeywordv("width"), janet_wrap_number(w));
        janet_table_put(out, janet_ckeywordv("height"), janet_wrap_number(h));
        janet_table_put(out, janet_ckeywordv("focused-pane"), jhelp::make_id(f->focused_pane()));
        janet_table_put(out, janet_ckeywordv("tree"), serialize_pane_node(f->panes().root()));
        return janet_wrap_table(out);
    });
}

// ---------- pane/* ----------

extern "C" Janet cfun_pane_split(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    PaneId pid = janet_getuinteger64(argv, 0);
    const char *dir = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    BufId buf_id = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) ? janet_getuinteger64(argv, 2) : 0;
    return jhelp::safe_cfun([&]() -> Janet {
        bool horiz = std::string(dir ? dir : "") == "horizontal";
        PaneId np = App::instance().split_pane(pid, horiz, buf_id);
        return np ? jhelp::make_id(np) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_pane_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    PaneId pid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().close_pane(pid) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_close_others(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    PaneId pid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().close_other_panes(pid) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_balance(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    FrameId fid = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL)) ? janet_getuinteger64(argv, 0) : 0;
    return jhelp::safe_cfun([&]() -> Janet {
        FrameId target = fid != 0 ? fid : App::instance().current_frame_id();
        App::instance().balance_panes(target);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_pane_focus_dir(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *dir = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    return jhelp::safe_cfun([&]() -> Janet {
        FrameId fid = App::instance().current_frame_id();
        return janet_wrap_boolean(App::instance().focus_pane_dir(fid, dir ? dir : "right") ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_swap_dir(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *dir = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    return jhelp::safe_cfun([&]() -> Janet {
        FrameId fid = App::instance().current_frame_id();
        return janet_wrap_boolean(App::instance().swap_pane_dir(fid, dir ? dir : "right") ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_undo(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    FrameId fid = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL)) ? janet_getuinteger64(argv, 0) : 0;
    return jhelp::safe_cfun([&]() -> Janet {
        FrameId target = fid != 0 ? fid : App::instance().current_frame_id();
        return janet_wrap_boolean(App::instance().undo_pane_layout(target) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_redo(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    FrameId fid = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL)) ? janet_getuinteger64(argv, 0) : 0;
    return jhelp::safe_cfun([&]() -> Janet {
        FrameId target = fid != 0 ? fid : App::instance().current_frame_id();
        return janet_wrap_boolean(App::instance().redo_pane_layout(target) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_resize(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    PaneId pid = janet_checktype(argv[0], JANET_NIL)
        ? (App::instance().current_frame() ? App::instance().current_frame()->focused_pane() : 0)
        : janet_getuinteger64(argv, 0);
    const char *dir = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    int delta = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) ? janet_getinteger(argv, 2) : 40;
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().resize_pane_dir(pid, dir ? dir : "right", delta) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_set_ratio(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    PaneId pid = janet_checktype(argv[0], JANET_NIL)
        ? (App::instance().current_frame() ? App::instance().current_frame()->focused_pane() : 0)
        : janet_getuinteger64(argv, 0);
    double ratio = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().set_pane_ratio(pid, ratio) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_set_buf(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    PaneId pid = janet_getuinteger64(argv, 0);
    BufId bid = janet_getuinteger64(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().set_pane_buf(pid, bid) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_get_buf(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    PaneId pid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        PaneNode *pn = App::instance().find_pane(pid);
        return pn ? jhelp::make_id(pn->buf_id) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_pane_focus(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    PaneId pid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().focus_pane_by_id(pid) ? 1 : 0);
    });
}

extern "C" Janet cfun_pane_current(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        return f ? jhelp::make_id(f->focused_pane()) : janet_wrap_nil();
    });
}

// ---------- buf/* ----------

const char *buf_type_kw(BufType t) {
    switch (t) {
    case BufType::Document: return "document";
    case BufType::Canvas: return "canvas";
    case BufType::List: return "list";
    case BufType::Grid: return "grid";
    case BufType::Text: return "text";
    case BufType::Repl: return "repl";
    }
    return "text";
}

extern "C" Janet cfun_buf_create(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    const char *kind = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    Janet opts = argc >= 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::string k = kind ? kind : "";
        BufType bt = BufType::Text;
        if (k == "document") bt = BufType::Document;
        else if (k == "canvas") bt = BufType::Canvas;
        else if (k == "list") bt = BufType::List;
        else if (k == "grid") bt = BufType::Grid;
        else if (k == "text") bt = BufType::Text;
        else if (k == "repl") bt = BufType::Repl;
        else throw std::runtime_error("buf/create unknown buffer type: :" + k);

        std::string title = jhelp::opt_string_field(opts, "title").value_or("");
        bool is_internal = jhelp::opt_bool_field(opts, "internal").value_or(false);
        if (!is_internal && title.size() >= 2 && title.front() == '*' && title.back() == '*') {
            is_internal = true;
        }
        BufId bid = App::instance().create_buffer(bt, title, is_internal);
        if (auto buf = App::instance().get_buffer(bid)) {
            if (bt == BufType::Text) {
                if (auto content = jhelp::opt_string_field(opts, "content")) {
                    gtk_text_buffer_set_text(buf->text_buffer, content->c_str(), static_cast<gint>(content->size()));
                }
            }
        }
        return jhelp::make_id(bid);
    });
}

extern "C" Janet cfun_buf_destroy(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().destroy_buffer(bid) ? 1 : 0);
    });
}

extern "C" Janet cfun_buf_list(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto ids = App::instance().list_buffers();
        JanetArray *arr = janet_array(static_cast<int32_t>(ids.size()));
        for (BufId id : ids) janet_array_push(arr, jhelp::make_id(id));
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_buf_is_internal(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        return janet_wrap_boolean((buf && buf->internal) ? 1 : 0);
    });
}

extern "C" Janet cfun_buf_type(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        return buf ? janet_ckeywordv(buf_type_kw(buf->type)) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_buf_current(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_nil();
        PaneNode *pn = App::instance().find_pane(f->focused_pane());
        return pn ? jhelp::make_id(pn->buf_id) : janet_wrap_nil();
    });
}

extern "C" Janet cfun_buf_info(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        JanetTable *t = janet_table(3);
        janet_table_put(t, janet_ckeywordv("id"), jhelp::make_id(bid));
        janet_table_put(t, janet_ckeywordv("title"), jhelp::make_str(buf->title));
        janet_table_put(t, janet_ckeywordv("type"), janet_ckeywordv(buf_type_kw(buf->type)));
        janet_table_put(t, janet_ckeywordv("internal"), janet_wrap_boolean(buf->internal));
        janet_table_put(t, janet_ckeywordv("path"), jhelp::make_str(buf->doc ? buf->doc->path() : buf->canonical_path));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_buf_title(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *new_title = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? janet_getcstring(argv, 1) : nullptr;
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        if (new_title) buf->title = new_title;
        return jhelp::make_str(buf->title);
    });
}

extern "C" Janet cfun_buf_set_keymap(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet km = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        if (auto buf = App::instance().get_buffer(bid)) {
            buf->keymap.reset(km);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_buf_get_keymap(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        return buf ? buf->keymap.get() : janet_wrap_nil();
    });
}

// ---------- text/* ----------

extern "C" Janet cfun_text_set_content(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    JanetByteView bv = janet_getbytes(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_false();
        gtk_text_buffer_set_text(buf->text_buffer, reinterpret_cast<const char *>(bv.bytes), bv.len);
        return janet_wrap_true();
    });
}

namespace {

bool find_text_pane(BufId bid, GtkScrolledWindow **out_sw, GtkTextView **out_tv) {
    auto inspect_pane = [&](PaneNode *pn) -> bool {
        if (!pn || !pn->view_widget || !GTK_IS_SCROLLED_WINDOW(pn->view_widget)) return false;
        GtkWidget *child = gtk_scrolled_window_get_child(GTK_SCROLLED_WINDOW(pn->view_widget));
        if (!child || !GTK_IS_TEXT_VIEW(child)) return false;
        if (out_sw) *out_sw = GTK_SCROLLED_WINDOW(pn->view_widget);
        if (out_tv) *out_tv = GTK_TEXT_VIEW(child);
        return true;
    };
    if (PaneNode *pn = active_pane_for_buffer(bid); inspect_pane(pn)) {
        return true;
    }
    if (auto buf = App::instance().get_buffer(bid)) {
        for (PaneId pid : buf->attached_panes) {
            if (inspect_pane(App::instance().find_pane(pid))) {
                return true;
            }
        }
    }
    return false;
}

GtkTextTag *ensure_search_tag(GtkTextBuffer *tb, const char *name, const char *bg, const char *fg) {
    GtkTextTagTable *tt = gtk_text_buffer_get_tag_table(tb);
    if (GtkTextTag *tag = gtk_text_tag_table_lookup(tt, name)) return tag;
    return gtk_text_buffer_create_tag(tb, name, "background", bg, "foreground", fg, nullptr);
}

void clear_text_search_tags(GtkTextBuffer *tb) {
    GtkTextTagTable *tt = gtk_text_buffer_get_tag_table(tb);
    GtkTextIter s, e;
    gtk_text_buffer_get_start_iter(tb, &s);
    gtk_text_buffer_get_end_iter(tb, &e);
    if (GtkTextTag *t1 = gtk_text_tag_table_lookup(tt, "lr-text-match")) {
        gtk_text_buffer_remove_tag(tb, t1, &s, &e);
    }
    if (GtkTextTag *t2 = gtk_text_tag_table_lookup(tt, "lr-text-match-active")) {
        gtk_text_buffer_remove_tag(tb, t2, &s, &e);
    }
}

void text_append_impl(const std::shared_ptr<BufferModel> &buf, const char *data, size_t len, bool is_markup) {
    std::vector<GtkTextView *> pinned_views;
    for (PaneId pid : buf->attached_panes) {
        PaneNode *pn = App::instance().find_pane(pid);
        if (!pn || !pn->view_widget || !GTK_IS_SCROLLED_WINDOW(pn->view_widget)) continue;
        GtkScrolledWindow *sw = GTK_SCROLLED_WINDOW(pn->view_widget);
        GtkWidget *child = gtk_scrolled_window_get_child(sw);
        if (!child || !GTK_IS_TEXT_VIEW(child)) continue;
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw);
        bool at_bottom = true;
        if (vadj) {
            double upper = gtk_adjustment_get_upper(vadj);
            double page = gtk_adjustment_get_page_size(vadj);
            double val = gtk_adjustment_get_value(vadj);
            double max_val = std::max(0.0, upper - page);
            at_bottom = (upper <= page + 4.0) || (val >= max_val - 24.0);
        }
        if (at_bottom) pinned_views.push_back(GTK_TEXT_VIEW(child));
    }

    GtkTextIter end;
    gtk_text_buffer_get_end_iter(buf->text_buffer, &end);
    if (is_markup) {
        std::string markup(data, len);
        gtk_text_buffer_insert_markup(buf->text_buffer, &end, markup.c_str(), static_cast<gint>(markup.size()));
    } else {
        gtk_text_buffer_insert(buf->text_buffer, &end, data, static_cast<gint>(len));
    }

    gtk_text_buffer_get_end_iter(buf->text_buffer, &end);
    GtkTextMark *mark = gtk_text_buffer_get_mark(buf->text_buffer, "lr-text-end");
    if (mark) {
        gtk_text_buffer_move_mark(buf->text_buffer, mark, &end);
    } else {
        mark = gtk_text_buffer_create_mark(buf->text_buffer, "lr-text-end", &end, FALSE);
    }
    for (GtkTextView *tv : pinned_views) {
        gtk_text_view_scroll_to_mark(tv, mark, 0.0, FALSE, 0.0, 1.0);
    }
}

void adjust_scroll_axis(GtkAdjustment *adj, double delta) {
    if (!adj) return;
    double lower = gtk_adjustment_get_lower(adj);
    double upper = gtk_adjustment_get_upper(adj);
    double page = gtk_adjustment_get_page_size(adj);
    double max_val = std::max(lower, upper - page);
    double next = std::clamp(gtk_adjustment_get_value(adj) + delta, lower, max_val);
    gtk_adjustment_set_value(adj, next);
}

} // namespace

extern "C" Janet cfun_text_append(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    JanetByteView bv = janet_getbytes(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_false();
        text_append_impl(buf, reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len), false);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_append_markup(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    JanetByteView bv = janet_getbytes(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_false();
        text_append_impl(buf, reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len), true);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_scroll(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    double dx = janet_getnumber(argv, 1);
    double dy = janet_getnumber(argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        GtkScrolledWindow *sw = nullptr;
        if (!find_text_pane(bid, &sw, nullptr)) return janet_wrap_false();
        adjust_scroll_axis(gtk_scrolled_window_get_hadjustment(sw), dx);
        adjust_scroll_axis(gtk_scrolled_window_get_vadjustment(sw), dy);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_scroll_to(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet target = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        GtkScrolledWindow *sw = nullptr;
        if (!find_text_pane(bid, &sw, nullptr)) return janet_wrap_false();
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw);
        if (!vadj) return janet_wrap_false();
        double lower = gtk_adjustment_get_lower(vadj);
        double upper = gtk_adjustment_get_upper(vadj);
        double page = gtk_adjustment_get_page_size(vadj);
        double max_val = std::max(lower, upper - page);
        double val = lower;
        if (janet_checktype(target, JANET_KEYWORD)) {
            std::string kw(reinterpret_cast<const char *>(janet_unwrap_keyword(target)));
            if (kw == "bottom") val = max_val;
            else val = lower;
        } else {
            val = std::clamp(janet_getnumber(argv, 1), lower, max_val);
        }
        gtk_adjustment_set_value(vadj, val);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_viewport_size(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        GtkScrolledWindow *sw = nullptr;
        if (!find_text_pane(bid, &sw, nullptr)) return janet_wrap_nil();
        double w = static_cast<double>(gtk_widget_get_width(GTK_WIDGET(sw)));
        double h = static_cast<double>(gtk_widget_get_height(GTK_WIDGET(sw)));
        if (GtkAdjustment *hadj = gtk_scrolled_window_get_hadjustment(sw)) {
            if (double pw = gtk_adjustment_get_page_size(hadj); pw > 0.0) w = pw;
        }
        if (GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw)) {
            if (double ph = gtk_adjustment_get_page_size(vadj); ph > 0.0) h = ph;
        }
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("width"), janet_wrap_number(w));
        janet_table_put(t, janet_ckeywordv("height"), janet_wrap_number(h));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_text_scroll_state(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        GtkScrolledWindow *sw = nullptr;
        if (!find_text_pane(bid, &sw, nullptr)) return janet_wrap_nil();
        GtkAdjustment *hadj = gtk_scrolled_window_get_hadjustment(sw);
        GtkAdjustment *vadj = gtk_scrolled_window_get_vadjustment(sw);
        double x = hadj ? gtk_adjustment_get_value(hadj) : 0.0;
        double pw = hadj ? gtk_adjustment_get_page_size(hadj) : 0.0;
        double uw = hadj ? gtk_adjustment_get_upper(hadj) : 0.0;
        double mx = hadj ? std::max(0.0, uw - pw) : 0.0;
        double y = vadj ? gtk_adjustment_get_value(vadj) : 0.0;
        double ph = vadj ? gtk_adjustment_get_page_size(vadj) : 0.0;
        double uh = vadj ? gtk_adjustment_get_upper(vadj) : 0.0;
        double my = vadj ? std::max(0.0, uh - ph) : 0.0;
        JanetTable *t = janet_table(8);
        janet_table_put(t, janet_ckeywordv("x"), janet_wrap_number(x));
        janet_table_put(t, janet_ckeywordv("y"), janet_wrap_number(y));
        janet_table_put(t, janet_ckeywordv("max-x"), janet_wrap_number(mx));
        janet_table_put(t, janet_ckeywordv("max-y"), janet_wrap_number(my));
        janet_table_put(t, janet_ckeywordv("page-w"), janet_wrap_number(pw));
        janet_table_put(t, janet_ckeywordv("page-h"), janet_wrap_number(ph));
        janet_table_put(t, janet_ckeywordv("upper-w"), janet_wrap_number(uw));
        janet_table_put(t, janet_ckeywordv("upper-h"), janet_wrap_number(uh));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_text_search(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *query = janet_getcstring(argv, 1);
    int req_idx = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL)) ? janet_getinteger(argv, 2) : 0;
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_nil();
        GtkTextBuffer *tb = buf->text_buffer;
        clear_text_search_tags(tb);
        std::string q = query ? query : "";
        JanetArray *arr = janet_array(8);
        if (!q.empty()) {
            GtkTextTag *mtag = ensure_search_tag(tb, "lr-text-match", "#3a3222", "#e6e6e6");
            GtkTextTag *atag = ensure_search_tag(tb, "lr-text-match-active", "#ffaf00", "#121212");
            struct MatchSpan { int start; int end; int line; };
            std::vector<MatchSpan> spans;
            GtkTextIter it, ms, me;
            gtk_text_buffer_get_start_iter(tb, &it);
            while (gtk_text_iter_forward_search(&it, q.c_str(), GTK_TEXT_SEARCH_CASE_INSENSITIVE, &ms, &me, nullptr)) {
                int so = gtk_text_iter_get_offset(&ms);
                int eo = gtk_text_iter_get_offset(&me);
                int ln = gtk_text_iter_get_line(&ms);
                gtk_text_buffer_apply_tag(tb, mtag, &ms, &me);
                spans.push_back({so, eo, ln});
                it = me;
                if (eo <= so && !gtk_text_iter_forward_char(&it)) break;
            }
            int active = -1;
            if (!spans.empty()) {
                int n = static_cast<int>(spans.size());
                active = ((req_idx % n) + n) % n;
                GtkTextIter as, ae;
                gtk_text_buffer_get_iter_at_offset(tb, &as, spans[static_cast<size_t>(active)].start);
                gtk_text_buffer_get_iter_at_offset(tb, &ae, spans[static_cast<size_t>(active)].end);
                gtk_text_buffer_apply_tag(tb, atag, &as, &ae);
                GtkTextView *tv = nullptr;
                if (find_text_pane(bid, nullptr, &tv) && tv) {
                    gtk_text_view_scroll_to_iter(tv, &as, 0.15, FALSE, 0.0, 0.35);
                }
            }
            for (const auto &sp : spans) {
                JanetTable *mt = janet_table(3);
                janet_table_put(mt, janet_ckeywordv("line"), janet_wrap_integer(sp.line));
                janet_table_put(mt, janet_ckeywordv("start"), janet_wrap_integer(sp.start));
                janet_table_put(mt, janet_ckeywordv("end"), janet_wrap_integer(sp.end));
                janet_array_push(arr, janet_wrap_table(mt));
            }
            JanetTable *res = janet_table(3);
            janet_table_put(res, janet_ckeywordv("count"), janet_wrap_integer(static_cast<int32_t>(spans.size())));
            janet_table_put(res, janet_ckeywordv("active"), janet_wrap_integer(active));
            janet_table_put(res, janet_ckeywordv("matches"), janet_wrap_array(arr));
            return janet_wrap_table(res);
        }
        JanetTable *res = janet_table(3);
        janet_table_put(res, janet_ckeywordv("count"), janet_wrap_integer(0));
        janet_table_put(res, janet_ckeywordv("active"), janet_wrap_integer(-1));
        janet_table_put(res, janet_ckeywordv("matches"), janet_wrap_array(arr));
        return janet_wrap_table(res);
    });
}

extern "C" Janet cfun_text_clear_search(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_false();
        clear_text_search_tags(buf->text_buffer);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_text_get_content(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->text_buffer) return janet_wrap_nil();
        GtkTextIter start, end;
        gtk_text_buffer_get_start_iter(buf->text_buffer, &start);
        gtk_text_buffer_get_end_iter(buf->text_buffer, &end);
        char *txt = gtk_text_buffer_get_text(buf->text_buffer, &start, &end, TRUE);
        std::string s = txt ? txt : "";
        if (txt) g_free(txt);
        return jhelp::make_str(s);
    });
}

// ---------- doc/* ----------

extern "C" Janet cfun_doc_open(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *path = janet_getcstring(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        std::string err;
        BufId bid = App::instance().open_document_buffer(path ? path : "", err);
        if (bid == 0) {
            throw std::runtime_error("doc/open: " + err);
        }
        if (auto buf = App::instance().get_buffer(bid); buf && buf->doc && buf->doc->needs_password()) {
            JanetTable *t = janet_table(2);
            janet_table_put(t, janet_ckeywordv("status"), janet_ckeywordv("needs-password"));
            janet_table_put(t, janet_ckeywordv("buf"), jhelp::make_id(bid));
            return janet_wrap_table(t);
        }
        return jhelp::make_id(bid);
    });
}

extern "C" Janet cfun_doc_unlock(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *pw_c = janet_getcstring(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();
        bool ok = buf->doc->authenticate(pw_c ? pw_c : "");
        if (ok) {
            App::instance().notify_doc_unlocked(bid);
        }
        return janet_wrap_boolean(ok ? 1 : 0);
    });
}

extern "C" Janet cfun_doc_info(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_nil();

        int cur_page = buf->default_page;
        double cur_zoom = buf->default_zoom;
        double cur_y = 0.0;
        int vw = 1000, vh = 760;
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            cur_page = lr_doc_view_current_page(LR_DOC_VIEW(pn->view_widget));
            cur_zoom = lr_doc_view_zoom(LR_DOC_VIEW(pn->view_widget));
            cur_y = lr_doc_view_scroll_y(LR_DOC_VIEW(pn->view_widget));
            lr_doc_view_viewport_size(LR_DOC_VIEW(pn->view_widget), &vw, &vh);
        }

        const char *recolor_kw = "none";
        if (buf->doc_recolor == DocRecolorMode::Dark) recolor_kw = "dark";
        else if (buf->doc_recolor == DocRecolorMode::Sepia) recolor_kw = "sepia";

        const char *kind_kw = "pdf";
        if (buf->doc->kind() == DocKind::Epub) kind_kw = "epub";
        else if (buf->doc->kind() == DocKind::Comic) kind_kw = "comic";

        std::string plabel = buf->doc->page_label(cur_page);

        JanetTable *t = janet_table(13);
        janet_table_put(t, janet_ckeywordv("kind"), janet_ckeywordv(kind_kw));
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
        janet_table_put(t, janet_ckeywordv("recolor"), janet_ckeywordv(recolor_kw));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_doc_page_size(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_nil();
        int page = buf->default_page;
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            page = lr_doc_view_current_page(LR_DOC_VIEW(pn->view_widget));
        }
        if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
            page = janet_getinteger(argv, 1);
        }
        RectF r = buf->doc->page_rect(page);
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_number(r.x1 - r.x0));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_number(r.y1 - r.y0));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_doc_goto(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    double y_off = argc >= 3 ? janet_getnumber(argv, 2) : 0.0;
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_nil();
        buf->default_page = std::clamp(page, 1, std::max(1, buf->doc->page_count()));
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            lr_doc_view_goto(LR_DOC_VIEW(pn->view_widget), page, y_off);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_scroll(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 4);
    BufId bid = janet_getuinteger64(argv, 0);
    double dx = janet_getnumber(argv, 1);
    double dy = janet_getnumber(argv, 2);
    Janet opts = argc >= 4 ? argv[3] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        bool smooth = jhelp::opt_bool_field(opts, "smooth").value_or(App::instance().smooth_scroll());
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            lr_doc_view_scroll(LR_DOC_VIEW(pn->view_widget), dx, dy, smooth);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_set_zoom(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    double factor = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        buf->default_zoom = std::clamp(factor, 0.25, 5.0);
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            lr_doc_view_set_zoom(LR_DOC_VIEW(pn->view_widget), buf->default_zoom);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_fit(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *mode_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    return jhelp::safe_cfun([&]() -> Janet {
        std::string m = mode_kw ? mode_kw : "fit-width";
        FitMode fm = FitMode::FitWidth;
        if (m == "original") fm = FitMode::Original;
        else if (m == "fit-width") fm = FitMode::FitWidth;
        else if (m == "fit-height") fm = FitMode::FitHeight;
        else if (m == "best-fit") fm = FitMode::BestFit;
        else if (m == "fit-content") fm = FitMode::FitContent;
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            lr_doc_view_fit(LR_DOC_VIEW(pn->view_widget), fm);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_set_recolor(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *mode_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet opts = argc >= 3 ? argv[2] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        std::string m = mode_kw ? mode_kw : "";
        if (m == "dark") {
            buf->doc_recolor = DocRecolorMode::Dark;
            buf->recolor_bg = {0.0706f, 0.0706f, 0.0706f, 1.0f};
            buf->recolor_fg = {0.9176f, 0.9176f, 0.9176f, 1.0f};
        } else if (m == "sepia") {
            buf->doc_recolor = DocRecolorMode::Sepia;
            buf->recolor_bg = {0.9569f, 0.9255f, 0.8471f, 1.0f};
            buf->recolor_fg = {0.2314f, 0.1843f, 0.1373f, 1.0f};
        } else {
            buf->doc_recolor = DocRecolorMode::None;
        }
        if (auto bg = jhelp::opt_string_field(opts, "bg")) parse_hex_color(*bg, buf->recolor_bg);
        if (auto fg = jhelp::opt_string_field(opts, "fg")) parse_hex_color(*fg, buf->recolor_fg);
        if (auto ct = jhelp::opt_number_field(opts, "contrast")) buf->recolor_contrast = static_cast<float>(*ct);
        App::instance().redraw_buffer_panes(bid);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_doc_set_view_opts(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Janet opts = argv[0];
    return jhelp::safe_cfun([&]() -> Janet {
        double zmin = jhelp::opt_number_field(opts, "zoom-min").value_or(App::instance().zoom_min());
        double zmax = jhelp::opt_number_field(opts, "zoom-max").value_or(App::instance().zoom_max());
        bool wzc = jhelp::opt_bool_field(opts, "wheel-zoom-on-cursor").value_or(App::instance().wheel_zoom_on_cursor());
        bool smooth = jhelp::opt_bool_field(opts, "smooth-scroll").value_or(App::instance().smooth_scroll());
        bool auto_res = jhelp::opt_bool_field(opts, "auto-resize-on-window").value_or(App::instance().auto_resize());
        App::instance().set_view_opts(zmin, zmax, wzc, smooth, auto_res);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_set_epub_css(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 4);
    BufId bid = janet_getuinteger64(argv, 0);
    JanetByteView css_bv = janet_getbytes(argv, 1);
    Janet arg2 = argc >= 3 ? argv[2] : janet_wrap_nil();
    Janet arg3 = argc >= 4 ? argv[3] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();

        std::string css(reinterpret_cast<const char *>(css_bv.bytes), static_cast<size_t>(css_bv.len));
        float lw = 595.0f, lh = 842.0f, lem = 14.0f;
        bool use_doc_css = true;
        Janet cb_val = janet_wrap_nil();
        if (janet_checktype(arg2, JANET_FUNCTION)) {
            cb_val = arg2;
        } else if (janet_checktype(arg2, JANET_TABLE) || janet_checktype(arg2, JANET_STRUCT)) {
            if (auto v = jhelp::opt_number_field(arg2, "width")) lw = static_cast<float>(*v);
            if (auto v = jhelp::opt_number_field(arg2, "height")) lh = static_cast<float>(*v);
            if (auto v = jhelp::opt_number_field(arg2, "em")) lem = static_cast<float>(*v);
            if (auto u = jhelp::opt_bool_field(arg2, "use-doc-css")) use_doc_css = *u;
            if (janet_checktype(arg3, JANET_FUNCTION)) cb_val = arg3;
        }

        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        buf->doc->set_epub_css_async(
            css, lw, lh, lem, use_doc_css, App::instance().worker_pool(),
            [bid, cb_id](bool ok, std::string err) {
                App::instance().redraw_buffer_panes(bid);
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *fn = cb.as_function()) {
                    Janet args[2] = {janet_wrap_boolean(ok ? 1 : 0),
                                     err.empty() ? janet_wrap_nil() : jhelp::make_str(err)};
                    JanetVm::instance().pcall(fn, 2, args);
                }
            });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_set_epub_layout(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet opts = argv[1];
    Janet cb_val = (argc >= 3 && !janet_checktype(argv[2], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 2))
                       : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();
        float lw = static_cast<float>(jhelp::opt_number_field(opts, "width").value_or(595.0));
        float lh = static_cast<float>(jhelp::opt_number_field(opts, "height").value_or(842.0));
        float lem = static_cast<float>(jhelp::opt_number_field(opts, "font-size").value_or(14.0));
        bool use_doc_css = !jhelp::opt_bool_field(opts, "ignore-publisher-css").value_or(false);
        std::string css = jhelp::opt_string_field(opts, "css").value_or("");

        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        buf->doc->set_epub_css_async(
            css, lw, lh, lem, use_doc_css, App::instance().worker_pool(),
            [bid, cb_id](bool ok, std::string err) {
                App::instance().redraw_buffer_panes(bid);
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *fn = cb.as_function()) {
                    Janet args[2] = {janet_wrap_boolean(ok ? 1 : 0),
                                     err.empty() ? janet_wrap_nil() : jhelp::make_str(err)};
                    JanetVm::instance().pcall(fn, 2, args);
                }
            });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_render_region(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 5);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    Janet bbox_val = argv[2];
    double scale = janet_getnumber(argv, 3);
    JanetFunction *fn = janet_getfunction(argv, 4);
    Janet cb_val = janet_wrap_function(fn);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();
        const Janet *coords = nullptr;
        int32_t clen = 0;
        if (!janet_indexed_view(bbox_val, &coords, &clen) || clen < 4) {
            throw std::runtime_error("doc/render-region expects [x0 y0 x1 y1] bbox");
        }
        RectF bbox{
            static_cast<float>(janet_unwrap_number(coords[0])),
            static_cast<float>(janet_unwrap_number(coords[1])),
            static_cast<float>(janet_unwrap_number(coords[2])),
            static_cast<float>(janet_unwrap_number(coords[3])),
        };
        DocRecolorMode rec_mode = buf->doc_recolor;
        RgbaColor rec_bg = buf->recolor_bg;
        RgbaColor rec_fg = buf->recolor_fg;
        float rec_contrast = buf->recolor_contrast;

        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        buf->doc->render_region_async(
            page, bbox, static_cast<float>(scale), App::instance().worker_pool(),
            [cb_id, rec_mode, rec_bg, rec_fg, rec_contrast](GBytes *bytes, int w, int h, std::string err) {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (!bytes) {
                    if (JanetFunction *f = cb.as_function()) {
                        Janet args[2] = {janet_wrap_nil(), jhelp::make_str(err)};
                        JanetVm::instance().pcall(f, 2, args);
                    }
                    return;
                }
                GdkTexture *tex = nullptr;
                if (rec_mode != DocRecolorMode::None) {
                    gsize nbytes = 0;
                    const uint8_t *src = static_cast<const uint8_t *>(g_bytes_get_data(bytes, &nbytes));
                    std::vector<uint8_t> recolored(nbytes);
                    std::memcpy(recolored.data(), src, nbytes);
                    float c = std::clamp(rec_contrast, 0.5f, 1.5f);
                    float eff_fg_r = std::clamp(rec_bg.r - (rec_bg.r - rec_fg.r) * c, 0.0f, 1.0f);
                    float eff_fg_g = std::clamp(rec_bg.g - (rec_bg.g - rec_fg.g) * c, 0.0f, 1.0f);
                    float eff_fg_b = std::clamp(rec_bg.b - (rec_bg.b - rec_fg.b) * c, 0.0f, 1.0f);
                    float dr = rec_bg.r - eff_fg_r;
                    float dg = rec_bg.g - eff_fg_g;
                    float db = rec_bg.b - eff_fg_b;
                    for (gsize i = 0; i + 3 < nbytes; i += 4) {
                        float r = static_cast<float>(recolored[i + 0]) / 255.0f;
                        float g = static_cast<float>(recolored[i + 1]) / 255.0f;
                        float b = static_cast<float>(recolored[i + 2]) / 255.0f;
                        recolored[i + 0] = static_cast<uint8_t>(std::clamp(eff_fg_r + dr * r, 0.0f, 1.0f) * 255.0f);
                        recolored[i + 1] = static_cast<uint8_t>(std::clamp(eff_fg_g + dg * g, 0.0f, 1.0f) * 255.0f);
                        recolored[i + 2] = static_cast<uint8_t>(std::clamp(eff_fg_b + db * b, 0.0f, 1.0f) * 255.0f);
                    }
                    g_bytes_unref(bytes);
                    GBytes *rec_bytes = g_bytes_new(recolored.data(), recolored.size());
                    tex = gdk_memory_texture_new(
                        w, h, GDK_MEMORY_R8G8B8A8, rec_bytes, static_cast<gsize>(w) * 4);
                    g_bytes_unref(rec_bytes);
                } else {
                    tex = gdk_memory_texture_new(
                        w, h, GDK_MEMORY_R8G8B8A8, bytes, static_cast<gsize>(w) * 4);
                    g_bytes_unref(bytes);
                }
                TexId tid = App::instance().register_texture(tex);
                JanetTable *meta = janet_table(2);
                janet_table_put(meta, janet_ckeywordv("w"), janet_wrap_number(w));
                janet_table_put(meta, janet_ckeywordv("h"), janet_wrap_number(h));
                if (JanetFunction *f = cb.as_function()) {
                    Janet args[2] = {jhelp::make_id(tid), janet_wrap_table(meta)};
                    JanetVm::instance().pcall(f, 2, args);
                }
            });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_extract_cover(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 4);
    const char *src_c = janet_getcstring(argv, 0);
    const char *out_c = janet_getcstring(argv, 1);
    int target_h = argc >= 4 ? janet_getinteger(argv, 2) : 240;
    JanetFunction *fn = janet_getfunction(argv, argc >= 4 ? 3 : 2);
    Janet cb_val = janet_wrap_function(fn);
    return jhelp::safe_cfun([&]() -> Janet {
        std::string src = src_c ? src_c : "";
        std::string out_p = out_c ? out_c : "";
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        extract_document_cover_async(
            src, out_p, target_h, App::instance().worker_pool(),
            [cb_id](bool ok, std::string out_path) {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *f = cb.as_function()) {
                    Janet args[2] = {janet_wrap_boolean(ok ? 1 : 0), jhelp::make_str(out_path)};
                    JanetVm::instance().pcall(f, 2, args);
                }
            });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_toc(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_array(janet_array(0));
        return toc_to_janet(buf->doc->toc());
    });
}

extern "C" Janet cfun_doc_search(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 4);
    BufId bid = janet_getuinteger64(argv, 0);
    JanetByteView q_bv = janet_getbytes(argv, 1);
    Janet opts = janet_wrap_nil();
    Janet cb_val = janet_wrap_nil();
    if (argc == 3) {
        cb_val = janet_wrap_function(janet_getfunction(argv, 2));
    } else {
        opts = argv[2];
        cb_val = janet_wrap_function(janet_getfunction(argv, 3));
    }
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();

        SearchOptions sopts;
        if (auto cm = jhelp::opt_string_field(opts, "case-mode")) {
            if (*cm == "insensitive") sopts.case_mode = SearchCaseMode::Insensitive;
            else if (*cm == "sensitive") sopts.case_mode = SearchCaseMode::Sensitive;
            else sopts.case_mode = SearchCaseMode::SmartCase;
        }
        if (auto rx = jhelp::opt_bool_field(opts, "regex")) {
            sopts.regex = *rx;
        }

        std::string query(reinterpret_cast<const char *>(q_bv.bytes), static_cast<size_t>(q_bv.len));
        uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
        buf->doc->search_async(
            query, sopts, App::instance().worker_pool(),
            [cb_id](std::vector<SearchHit> hits) {
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                JanetArray *arr = janet_array(static_cast<int32_t>(hits.size()));
                for (const auto &h : hits) {
                    Janet bbox[4] = {
                        janet_wrap_number(h.bbox.x0),
                        janet_wrap_number(h.bbox.y0),
                        janet_wrap_number(h.bbox.x1),
                        janet_wrap_number(h.bbox.y1),
                    };
                    JanetTable *row = janet_table(3);
                    janet_table_put(row, janet_ckeywordv("page"), janet_wrap_number(h.page));
                    janet_table_put(row, janet_ckeywordv("bbox"), janet_wrap_tuple(janet_tuple_n(bbox, 4)));
                    janet_table_put(row, janet_ckeywordv("snippet"), jhelp::make_str(h.snippet));
                    janet_array_push(arr, janet_wrap_table(row));
                }
                if (JanetFunction *f = cb.as_function()) {
                    Janet arg = janet_wrap_array(arr);
                    JanetVm::instance().pcall(f, 1, &arg);
                }
            });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_stext_range(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 4);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    int start_idx = janet_getinteger(argv, 2);
    int end_idx = janet_getinteger(argv, 3);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_nil();
        auto r = buf->doc->stext_range(page, start_idx, end_idx);
        JanetArray *quads = janet_array(static_cast<int32_t>(r.quads.size()));
        for (const auto &q : r.quads) {
            Janet coords[4] = {
                janet_wrap_number(q.x0),
                janet_wrap_number(q.y0),
                janet_wrap_number(q.x1),
                janet_wrap_number(q.y1),
            };
            janet_array_push(quads, janet_wrap_tuple(janet_tuple_n(coords, 4)));
        }
        JanetTable *out = janet_table(3);
        janet_table_put(out, janet_ckeywordv("text"), jhelp::make_str(r.text));
        janet_table_put(out, janet_ckeywordv("quads"), janet_wrap_array(quads));
        janet_table_put(out, janet_ckeywordv("total"), janet_wrap_number(r.total_chars));
        return janet_wrap_table(out);
    });
}

extern "C" Janet cfun_doc_stext_hit(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 4);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    float px = static_cast<float>(janet_getnumber(argv, 2));
    float py = static_cast<float>(janet_getnumber(argv, 3));
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_nil();
        return stext_hit_to_janet(buf->doc->stext_hit_test(page, px, py));
    });
}

extern "C" Janet cfun_doc_stext_char(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    int char_idx = janet_getinteger(argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_nil();
        return stext_hit_to_janet(buf->doc->stext_char_info(page, char_idx));
    });
}

extern "C" Janet cfun_doc_stext_words(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_array(janet_array(0));
        auto words = buf->doc->stext_words(page);
        JanetArray *arr = janet_array(static_cast<int32_t>(words.size()));
        for (const auto &w : words) {
            JanetArray *bboxes = janet_array(static_cast<int32_t>(w.bboxes.size()));
            for (const auto &b : w.bboxes) {
                Janet coords[4] = {
                    janet_wrap_number(b.x0),
                    janet_wrap_number(b.y0),
                    janet_wrap_number(b.x1),
                    janet_wrap_number(b.y1),
                };
                janet_array_push(bboxes, janet_wrap_tuple(janet_tuple_n(coords, 4)));
            }
            JanetTable *row = janet_table(6);
            janet_table_put(row, janet_ckeywordv("idx"), janet_wrap_number(w.idx));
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

extern "C" Janet cfun_doc_links(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_array(janet_array(0));
        auto links = buf->doc->links(page);
        JanetArray *arr = janet_array(static_cast<int32_t>(links.size()));
        for (const auto &l : links) {
            Janet bbox[4] = {
                janet_wrap_number(l.x0),
                janet_wrap_number(l.y0),
                janet_wrap_number(l.x1),
                janet_wrap_number(l.y1),
            };
            JanetTable *t = janet_table(6);
            janet_table_put(t, janet_ckeywordv("bbox"), janet_wrap_tuple(janet_tuple_n(bbox, 4)));
            janet_table_put(t, janet_ckeywordv("target"), jhelp::make_str(l.uri));
            janet_table_put(t, janet_ckeywordv("external"), janet_wrap_boolean(l.external ? 1 : 0));
            if (l.dest_page > 0) {
                janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(l.dest_page));
                janet_table_put(t, janet_ckeywordv("dest-x"), janet_wrap_number(l.dest_x));
                janet_table_put(t, janet_ckeywordv("dest-y"), janet_wrap_number(l.dest_y));
            }
            janet_array_push(arr, janet_wrap_table(t));
        }
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_doc_reload(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet cb_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL))
                       ? janet_wrap_function(janet_getfunction(argv, 1))
                       : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->doc) return janet_wrap_false();

        if (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) {
            uint64_t cb_id = MainCallbackStore::instance().store(cb_val);
            buf->doc->reload_async(App::instance().worker_pool(), [bid, cb_id](bool ok, std::string err) {
                if (ok) {
                    if (auto b = App::instance().get_buffer(bid)) {
                        for (PaneId pid : b->attached_panes) {
                            if (PaneNode *pn = App::instance().find_pane(pid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
                                lr_doc_view_on_reloaded(LR_DOC_VIEW(pn->view_widget));
                            }
                        }
                    }
                    App::instance().redraw_buffer_panes(bid);
                }
                JanetRoot cb = MainCallbackStore::instance().take(cb_id);
                if (JanetFunction *fn = cb.as_function()) {
                    Janet args[2] = {janet_wrap_boolean(ok ? 1 : 0),
                                     err.empty() ? janet_wrap_nil() : jhelp::make_str(err)};
                    JanetVm::instance().pcall(fn, 2, args);
                }
            });
            return janet_wrap_true();
        }

        std::string err;
        if (!buf->doc->reload(err)) {
            throw std::runtime_error("doc/reload: " + err);
        }
        for (PaneId pid : buf->attached_panes) {
            if (PaneNode *pn = App::instance().find_pane(pid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
                lr_doc_view_on_reloaded(LR_DOC_VIEW(pn->view_widget));
            }
        }
        App::instance().redraw_buffer_panes(bid);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_doc_set_magnifier(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    bool active = janet_truthy(argv[1]);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_false();
        for (PaneId pid : buf->attached_panes) {
            if (PaneNode *pn = App::instance().find_pane(pid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
                lr_doc_view_set_magnifier(LR_DOC_VIEW(pn->view_widget), active);
            }
        }
        App::instance().redraw_buffer_panes(bid);
        return janet_wrap_boolean(active ? 1 : 0);
    });
}

extern "C" Janet cfun_doc_magnifier_active(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            return janet_wrap_boolean(lr_doc_view_magnifier_active(LR_DOC_VIEW(pn->view_widget)) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_doc_set_magnifier_opts(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Janet opts = argv[0];
    return jhelp::safe_cfun([&]() -> Janet {
        double radius = jhelp::opt_number_field(opts, "radius").value_or(App::instance().mag_radius());
        double zoom = jhelp::opt_number_field(opts, "zoom").value_or(App::instance().mag_zoom());
        RgbaColor col = App::instance().mag_border_color();
        RgbaColor *col_ptr = nullptr;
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

extern "C" Janet cfun_doc_select_region(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet cb = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            lr_doc_view_start_region_select(LR_DOC_VIEW(pn->view_widget), cb);
            return janet_wrap_true();
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_doc_cancel_region_select(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_false();
        bool any = false;
        for (PaneId pid : buf->attached_panes) {
            if (PaneNode *pn = App::instance().find_pane(pid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
                if (lr_doc_view_region_select_active(LR_DOC_VIEW(pn->view_widget))) any = true;
                lr_doc_view_cancel_region_select(LR_DOC_VIEW(pn->view_widget));
            }
        }
        return janet_wrap_boolean(any ? 1 : 0);
    });
}

extern "C" Janet cfun_doc_region_select_active(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            return janet_wrap_boolean(lr_doc_view_region_select_active(LR_DOC_VIEW(pn->view_widget)) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

// ---------- canvas/* ----------

extern "C" Janet cfun_canvas_draw(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet ops = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        buf->canvas_ops = parse_canvas_ops(ops);
        App::instance().redraw_buffer_panes(bid);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_canvas_on_click(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet cb = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        if (auto buf = App::instance().get_buffer(bid)) {
            buf->canvas_on_click.reset(cb);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_canvas_on_hover(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet cb = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        if (auto buf = App::instance().get_buffer(bid)) {
            buf->canvas_on_hover.reset(cb);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_canvas_size(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("w"), janet_wrap_number(buf ? buf->canvas_w : 0));
        janet_table_put(t, janet_ckeywordv("h"), janet_wrap_number(buf ? buf->canvas_h : 0));
        return janet_wrap_table(t);
    });
}

// ---------- list/* ----------

extern "C" Janet cfun_list_set_items(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet items_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf || !buf->list_store) return janet_wrap_nil();

        const Janet *items = nullptr;
        int32_t len = 0;
        if (!janet_indexed_view(items_val, &items, &len)) {
            throw std::runtime_error("list/set-items expects array or tuple");
        }

        std::vector<gpointer> gitems;
        gitems.reserve(static_cast<size_t>(len));
        for (int32_t i = 0; i < len; ++i) {
            Janet v = items[i];
            std::string id, section, title, sub, meta, thumb;
            double progress = 0.0;
            if (janet_checktype(v, JANET_TABLE) || janet_checktype(v, JANET_STRUCT)) {
                if (auto s = jhelp::opt_string_field(v, "id")) id = *s;
                else if (auto n = jhelp::opt_number_field(v, "id")) id = std::to_string(static_cast<int64_t>(*n));
                if (auto s = jhelp::opt_string_field(v, "section")) section = *s;
                if (auto s = jhelp::opt_string_field(v, "title")) title = *s;
                if (auto s = jhelp::opt_string_field(v, "sub")) sub = *s;
                else if (auto a = jhelp::opt_string_field(v, "author")) sub = *a;
                if (auto s = jhelp::opt_string_field(v, "meta")) meta = *s;
                if (auto s = jhelp::opt_string_field(v, "thumb-path")) thumb = *s;
                if (auto p = jhelp::opt_number_field(v, "progress")) progress = *p;
            } else {
                title = jhelp::to_std_string(v);
            }
            gitems.push_back(lr_list_item_new(id, title, sub, meta, thumb, progress, v, section));
        }

        guint old_n = g_list_model_get_n_items(G_LIST_MODEL(buf->list_store));
        g_list_store_splice(buf->list_store, 0, old_n, gitems.data(), static_cast<guint>(gitems.size()));
        for (gpointer p : gitems) g_object_unref(p);
        if (buf->list_sectioned) {
            App::instance().redraw_buffer_panes(bid);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_set_layout(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *kind = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet opts = argc >= 3 ? argv[2] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        std::string k = kind ? kind : "";
        if (k == "sectioned-grid") {
            buf->type = BufType::Grid;
            buf->list_sectioned = true;
        } else if (k == "sectioned-list") {
            buf->type = BufType::List;
            buf->list_sectioned = true;
        } else if (k == "grid") {
            buf->type = BufType::Grid;
            buf->list_sectioned = false;
        } else {
            buf->type = BufType::List;
            buf->list_sectioned = false;
        }
        if (auto c = jhelp::opt_number_field(opts, "cols")) buf->grid_cols = std::max(1, static_cast<int>(*c));
        if (auto th = jhelp::opt_number_field(opts, "thumb-h")) buf->thumb_h = std::max(32, static_cast<int>(*th));
        App::instance().redraw_buffer_panes(bid);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_on_activate(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet cb = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        if (auto buf = App::instance().get_buffer(bid)) buf->list_on_activate.reset(cb);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_on_select(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet cb = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        if (auto buf = App::instance().get_buffer(bid)) buf->list_on_select.reset(cb);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_move_selection(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    int delta = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_LIST_VIEW(pn->view_widget)) {
            lr_list_view_move_selection(LR_LIST_VIEW(pn->view_widget), delta);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_move_selection_2d(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    int dx = janet_getinteger(argv, 1);
    int dy = janet_getinteger(argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_LIST_VIEW(pn->view_widget)) {
            lr_list_view_move_selection_2d(LR_LIST_VIEW(pn->view_widget), dx, dy);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_activate_selected(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_LIST_VIEW(pn->view_widget)) {
            lr_list_view_activate_selected(LR_LIST_VIEW(pn->view_widget));
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_select_index(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    int idx = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_LIST_VIEW(pn->view_widget)) {
            lr_list_view_select_index(LR_LIST_VIEW(pn->view_widget), idx);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_scroll_page(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    double pages = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_LIST_VIEW(pn->view_widget)) {
            lr_list_view_scroll_page(LR_LIST_VIEW(pn->view_widget), pages);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_list_jump_section(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    BufId bid = janet_getuinteger64(argv, 0);
    int delta = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_LIST_VIEW(pn->view_widget)) {
            lr_list_view_jump_section(LR_LIST_VIEW(pn->view_widget), delta);
        }
        return janet_wrap_nil();
    });
}

// ---------- overlay/* ----------

extern "C" Janet cfun_overlay_open(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    Janet opts = argv[0];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        f->overlay().open(f->id(), opts);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_overlay_close(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().current_frame()) {
            f->overlay().close(true);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_is_open(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        return janet_wrap_boolean((f && f->overlay().is_open()) ? 1 : 0);
    });
}

extern "C" Janet cfun_overlay_set_items(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    Janet items = argv[0];
    const char *counter = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? janet_getcstring(argv, 1) : "";
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().current_frame()) {
            f->overlay().set_items(items, counter ? counter : "");
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_cycle_marginalia(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().current_frame()) {
            f->overlay().cycle_marginalia();
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_set_marginalia_style(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    return jhelp::safe_cfun([&]() -> Janet {
        std::string s = kw ? kw : "full";
        MarginaliaMode mm = MarginaliaMode::Full;
        if (s == "compact") mm = MarginaliaMode::Compact;
        else if (s == "hidden") mm = MarginaliaMode::Hidden;
        for (FrameId fid : App::instance().frame_ids()) {
            if (Frame *f = App::instance().get_frame(fid)) {
                f->overlay().set_marginalia_mode(mm);
            }
        }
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
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_overlay_draw_page_layer(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    const char *layer_kw = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet ops_val = argv[2];
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_nil();
        std::string lname = layer_kw ? layer_kw : "";
        auto ops = parse_page_layer_ops(ops_val);
        if (ops.empty()) {
            buf->page_layers.erase(lname);
        } else {
            buf->page_layers[lname] = std::move(ops);
        }
        App::instance().redraw_buffer_panes(bid);
        return janet_wrap_nil();
    });
}

// ---------- ui/* ----------

extern "C" Janet cfun_ui_set_headerline(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *title = janet_getcstring(argv, 1);
    const char *chapter = janet_getcstring(argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) {
            f->set_headerline(title ? title : "", chapter ? chapter : "");
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_progress(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    double frac = janet_getnumber(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) {
            f->set_progress(frac);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_progress_ticks(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    Janet ticks_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_nil();
        std::vector<double> ticks;
        const Janet *items = nullptr;
        int32_t len = 0;
        if (janet_indexed_view(ticks_val, &items, &len)) {
            ticks.reserve(static_cast<size_t>(len));
            for (int32_t i = 0; i < len; ++i) {
                if (janet_checktype(items[i], JANET_NUMBER)) {
                    ticks.push_back(janet_unwrap_number(items[i]));
                }
            }
        }
        f->set_progress_ticks(ticks);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_modeline(int32_t argc, Janet *argv) {
    janet_arity(argc, 4, 5);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *l = janet_getcstring(argv, 1);
    const char *c = janet_getcstring(argv, 2);
    const char *r = janet_getcstring(argv, 3);
    bool is_markup = (argc >= 5 && janet_truthy(argv[4]));
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) {
            f->set_modeline(l ? l : "", c ? c : "", r ? r : "", is_markup);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_progress_colors(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 4);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *trk = janet_getcstring(argv, 1);
    const char *fil = janet_getcstring(argv, 2);
    const char *tck = janet_getcstring(argv, 3);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) {
            RgbaColor c_trk{}, c_fil{}, c_tck{};
            parse_hex_color(trk ? trk : "#3a3a3a", c_trk);
            parse_hex_color(fil ? fil : "#5fafff", c_fil);
            parse_hex_color(tck ? tck : "#00afaf", c_tck);
            f->set_progress_colors(c_trk, c_fil, c_tck);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_progress_ticks_visible(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    bool vis = janet_truthy(argv[1]) != 0;
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) {
            f->set_progress_ticks_visible(vis);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_set_sidebar_width(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    int w = janet_getinteger(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) {
            f->set_sidebar_width(w);
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_toggle_modeline(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    int explicit_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? (janet_truthy(argv[1]) ? 1 : 0) : -1;
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        bool next = explicit_val >= 0 ? (explicit_val == 1) : !f->is_modeline_visible();
        f->set_modeline_visible(next);
        return janet_wrap_boolean(next ? 1 : 0);
    });
}

extern "C" Janet cfun_ui_set_sidebar(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 4);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *mode = reinterpret_cast<const char *>(janet_getkeyword(argv, 1));
    Janet data = argc >= 3 ? argv[2] : janet_wrap_nil();
    int active_idx = (argc >= 4 && !janet_checktype(argv[3], JANET_NIL)) ? janet_getinteger(argv, 3) : -1;
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_nil();
        std::string m = mode ? mode : "none";
        std::vector<SidebarItem> flat;

        auto flatten_toc = [&](auto &self, Janet arr_val, int depth) -> void {
            const Janet *items = nullptr;
            int32_t len = 0;
            if (!janet_indexed_view(arr_val, &items, &len)) return;
            for (int32_t i = 0; i < len; ++i) {
                Janet row = items[i];
                SidebarItem si;
                si.title = jhelp::opt_string_field(row, "title").value_or(
                    jhelp::opt_string_field(row, "snippet").value_or(""));
                si.page = static_cast<int>(jhelp::opt_number_field(row, "page").value_or(1.0));
                si.depth = depth;
                if (auto meta = jhelp::opt_string_field(row, "meta")) si.meta = *meta;
                flat.push_back(std::move(si));
                Janet children = jhelp::opt_field(row, "children");
                if (!janet_checktype(children, JANET_NIL)) {
                    self(self, children, depth + 1);
                }
            }
        };

        if (m != "none" && !janet_checktype(data, JANET_NIL)) {
            flatten_toc(flatten_toc, data, 0);
        }
        f->set_sidebar(m, flat, active_idx);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_toggle_topbar(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    int explicit_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? (janet_truthy(argv[1]) ? 1 : 0) : -1;
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        bool next = explicit_val >= 0 ? (explicit_val == 1) : !f->is_topbar_visible();
        f->set_topbar_visible(next);
        return janet_wrap_boolean(next ? 1 : 0);
    });
}

extern "C" Janet cfun_ui_toggle_repl(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    int explicit_val = (argc >= 2 && !janet_checktype(argv[1], JANET_NIL)) ? (janet_truthy(argv[1]) ? 1 : 0) : -1;
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_false();
        bool next = explicit_val >= 0 ? (explicit_val == 1) : !f->is_repl_open();
        f->toggle_repl(next);
        return janet_wrap_boolean(next ? 1 : 0);
    });
}

extern "C" Janet cfun_ui_set_audio_bar(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    Janet opts = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_nil();
        AudioBarState st = f->audio_bar_state();
        if (auto v = jhelp::opt_bool_field(opts, "visible")) st.visible = *v;
        if (auto p = jhelp::opt_bool_field(opts, "playing")) st.playing = *p;
        if (auto pos = jhelp::opt_number_field(opts, "pos-ms")) {
            st.pos_ms = std::max<int64_t>(0, static_cast<int64_t>(std::llround(*pos)));
        }
        if (auto dur = jhelp::opt_number_field(opts, "duration-ms")) {
            st.duration_ms = std::max<int64_t>(0, static_cast<int64_t>(std::llround(*dur)));
        }
        if (auto sp = jhelp::opt_number_field(opts, "speed")) {
            st.speed = std::clamp(*sp, 0.5, 3.0);
        }
        if (auto spk = jhelp::opt_string_field(opts, "speaker")) st.speaker = *spk;
        if (auto col = jhelp::opt_string_field(opts, "speaker-color")) st.speaker_color = *col;
        if (auto t = jhelp::opt_string_field(opts, "title")) st.title = *t;
        f->set_audio_bar(st);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_on_audio_bar_action(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    Janet cb_val = argv[1];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().get_frame(fid);
        if (!f) return janet_wrap_nil();
        uint64_t cb_id = janet_checktype(cb_val, JANET_FUNCTION)
                             ? MainCallbackStore::instance().store(cb_val)
                             : 0;
        f->set_audio_bar_action_cb(cb_id);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_repl_print(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    FrameId fid = janet_getuinteger64(argv, 0);
    const char *txt = janet_getcstring(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().get_frame(fid)) {
            f->append_repl_line(txt ? txt : "");
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_notify(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 3);
    const char *level = reinterpret_cast<const char *>(janet_getkeyword(argv, 0));
    const char *msg = janet_getcstring(argv, 1);
    Janet opts = argc >= 3 ? argv[2] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        int timeout_ms = static_cast<int>(jhelp::opt_number_field(opts, "timeout-ms").value_or(3000.0));
        App::instance().notify(level ? level : "info", msg ? msg : "", timeout_ms);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_load_css(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetByteView css = janet_getbytes(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        std::string s(reinterpret_cast<const char *>(css.bytes), static_cast<size_t>(css.len));
        App::instance().load_css(s);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_popover_show(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    Janet bbox_val = argv[1];
    Janet opts = argv[2];
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();

        double ax = 28.0, ay = 48.0, aw = 0.0, ah = 20.0;
        const Janet *coords = nullptr;
        int32_t clen = 0;
        if (janet_indexed_view(bbox_val, &coords, &clen) && clen >= 4) {
            RectF doc_r{
                static_cast<float>(janet_unwrap_number(coords[0])),
                static_cast<float>(janet_unwrap_number(coords[1])),
                static_cast<float>(janet_unwrap_number(coords[2])),
                static_cast<float>(janet_unwrap_number(coords[3])),
            };
            int page = static_cast<int>(jhelp::opt_number_field(opts, "page").value_or(0.0));
            if (auto buf = App::instance().get_buffer(bid); page <= 0 && buf) {
                page = buf->default_page;
            }
            if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
                graphene_rect_t wr{};
                if (lr_doc_view_page_rect_to_widget(LR_DOC_VIEW(pn->view_widget), std::max(1, page), doc_r, &wr)) {
                    graphene_rect_t mapped{};
                    if (gtk_widget_compute_bounds(pn->view_widget, GTK_WIDGET(f->root_overlay()), &mapped)) {
                        ax = mapped.origin.x + wr.origin.x;
                        ay = mapped.origin.y + wr.origin.y;
                        aw = wr.size.width;
                        ah = wr.size.height;
                    }
                }
            }
        }
        if (auto oaw = jhelp::opt_number_field(opts, "anchor-w")) aw = *oaw;
        if (auto oah = jhelp::opt_number_field(opts, "anchor-h")) ah = *oah;

        std::string text = jhelp::opt_string_field(opts, "text").value_or("");
        TexId tex_id = static_cast<TexId>(jhelp::opt_number_field(opts, "tex-id").value_or(0.0));
        int max_w = static_cast<int>(
            jhelp::opt_number_field(opts, "max-width")
                .value_or(jhelp::opt_number_field(opts, "max-w").value_or(640.0)));
        bool is_markup = jhelp::opt_bool_field(opts, "markup").value_or(false);
        bool center = jhelp::opt_bool_field(opts, "center").value_or(false);

        f->popover().show(ax, ay, aw, ah, text, tex_id, max_w, is_markup, center);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_ui_popover_hide(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().current_frame()) {
            f->popover().hide();
        }
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_ui_popover_scroll(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    double dy = janet_getnumber(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        if (Frame *f = App::instance().current_frame()) {
            f->popover().scroll_by(dy);
            return janet_wrap_true();
        }
        return janet_wrap_false();
    });
}

// ---------- input/* ----------

extern "C" Janet cfun_input_mode(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        if (argc == 1 && !janet_checktype(argv[0], JANET_NIL)) {
            std::string mode = jhelp::to_std_string(argv[0]);
            App::instance().set_capture_mode(mode != "passthrough");
        }
        return janet_ckeywordv(App::instance().is_capture_mode() ? "capture" : "passthrough");
    });
}

extern "C" Janet cfun_input_clipboard_set(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    JanetByteView bv = janet_getbytes(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        std::string s(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len));
        App::instance().clipboard_set(s);
        return janet_wrap_nil();
    });
}

extern "C" Janet cfun_input_clipboard_get(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    Janet cb = (argc >= 1 && !janet_checktype(argv[0], JANET_NIL))
                   ? janet_wrap_function(janet_getfunction(argv, 0))
                   : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        if (!janet_checktype(cb, JANET_NIL)) {
            App::instance().clipboard_get_async(cb);
            return janet_wrap_nil();
        }
        return jhelp::make_str(App::instance().clipboard_get_sync());
    });
}

// ---------- sys/* ----------

extern "C" Janet cfun_sys_db_exec(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    JanetByteView sql_bv = janet_getbytes(argv, 0);
    Janet params = argc >= 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::string sql(reinterpret_cast<const char *>(sql_bv.bytes), static_cast<size_t>(sql_bv.len));
        std::string err;
        int64_t changes = 0, last_id = 0;
        if (!Database::instance().exec(sql, params, &changes, &last_id, err)) {
            throw std::runtime_error("db/exec: " + err);
        }
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("changes"), janet_wrap_number(static_cast<double>(changes)));
        janet_table_put(t, janet_ckeywordv("last-id"), janet_wrap_number(static_cast<double>(last_id)));
        return janet_wrap_table(t);
    });
}

extern "C" Janet cfun_sys_db_query(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    JanetByteView sql_bv = janet_getbytes(argv, 0);
    Janet params = argc >= 2 ? argv[1] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        std::string sql(reinterpret_cast<const char *>(sql_bv.bytes), static_cast<size_t>(sql_bv.len));
        std::string err;
        Janet rows = janet_wrap_nil();
        if (!Database::instance().query(sql, params, &rows, err)) {
            throw std::runtime_error("db/query: " + err);
        }
        return rows;
    });
}

extern "C" Janet cfun_sys_job_spawn(int32_t argc, Janet *argv) {
    janet_arity(argc, 2, 4);
    const char *name = janet_getcstring(argv, 0);
    JanetFunction *task_fn = janet_getfunction(argv, 1);
    Janet on_prog = argc >= 3 ? argv[2] : janet_wrap_nil();
    Janet on_done = argc >= 4 ? argv[3] : janet_wrap_nil();
    return jhelp::safe_cfun([&]() -> Janet {
        JobId jid = JobRegistry::instance().spawn_janet_job(
            name ? name : "job",
            janet_wrap_function(task_fn),
            on_prog,
            on_done);
        return jhelp::make_id(jid);
    });
}

extern "C" Janet cfun_sys_job_list(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return JobRegistry::instance().list_janet();
    });
}

extern "C" Janet cfun_sys_timer(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 2);
    int ms = janet_getinteger(argv, 0);
    JanetFunction *fn = janet_getfunction(argv, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        return jhelp::make_id(App::instance().add_timer(ms, janet_wrap_function(fn)));
    });
}

extern "C" Janet cfun_sys_timer_cancel(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    TimerId tid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        return janet_wrap_boolean(App::instance().cancel_timer(tid) ? 1 : 0);
    });
}

extern "C" Janet cfun_sys_cli_opts(int32_t argc, Janet * /*argv*/) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([]() -> Janet {
        const auto &o = App::instance().cli_opts();
        JanetTable *t = janet_table(5);
        janet_table_put(t, janet_ckeywordv("debug-init"), janet_wrap_boolean(o.debug_init ? 1 : 0));
        janet_table_put(t, janet_ckeywordv("init-file"), jhelp::make_str(o.init_file.string()));
        return janet_wrap_table(t);
    });
}

// ---------- daemon/* ----------

extern "C" Janet cfun_daemon_quit(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        WorkerPool::post_main([]() { App::instance().quit(); });
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_daemon_set_activation_token(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *tok = janet_getcstring(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        App::instance().set_activation_token(tok ? tok : "");
        return janet_wrap_nil();
    });
}

// ---------- test / simulation / visual audit helpers ----------

extern "C" Janet cfun_frame_screenshot(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = nullptr;
        const char *path_c = nullptr;
        if (argc == 1) {
            f = App::instance().current_frame();
            path_c = janet_getcstring(argv, 0);
        } else {
            FrameId fid = janet_getuinteger64(argv, 0);
            f = App::instance().get_frame(fid);
            path_c = janet_getcstring(argv, 1);
        }
        if (!f || !path_c) return janet_wrap_false();
        return janet_wrap_boolean(f->save_screenshot(path_c) ? 1 : 0);
    });
}

extern "C" Janet cfun_doc_screen_point(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    int page = janet_getinteger(argv, 1);
    Janet bbox_val = argv[2];
    return jhelp::safe_cfun([&]() -> Janet {
        PaneNode *pn = active_pane_for_buffer(bid);
        if (!pn || !pn->view_widget || !LR_IS_DOC_VIEW(pn->view_widget)) {
            return janet_wrap_nil();
        }
        RectF box{};
        const Janet *coords = nullptr;
        int32_t clen = 0;
        if (janet_indexed_view(bbox_val, &coords, &clen) && clen >= 4) {
            box.x0 = static_cast<float>(janet_unwrap_number(coords[0]));
            box.y0 = static_cast<float>(janet_unwrap_number(coords[1]));
            box.x1 = static_cast<float>(janet_unwrap_number(coords[2]));
            box.y1 = static_cast<float>(janet_unwrap_number(coords[3]));
        } else if (janet_checktype(bbox_val, JANET_TABLE) || janet_checktype(bbox_val, JANET_STRUCT)) {
            box.x0 = static_cast<float>(jhelp::opt_number_field(bbox_val, "x0").value_or(0.0));
            box.y0 = static_cast<float>(jhelp::opt_number_field(bbox_val, "y0").value_or(0.0));
            box.x1 = static_cast<float>(jhelp::opt_number_field(bbox_val, "x1").value_or(0.0));
            box.y1 = static_cast<float>(jhelp::opt_number_field(bbox_val, "y1").value_or(0.0));
        } else {
            return janet_wrap_nil();
        }
        graphene_rect_t out{};
        if (!lr_doc_view_page_rect_to_widget(LR_DOC_VIEW(pn->view_widget), page, box, &out)) {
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

extern "C" Janet cfun_doc_visible_pages(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        PaneNode *pn = active_pane_for_buffer(bid);
        if (!pn || !pn->view_widget || !LR_IS_DOC_VIEW(pn->view_widget)) {
            return janet_wrap_array(janet_array(0));
        }
        auto pages = lr_doc_view_visible_pages(LR_DOC_VIEW(pn->view_widget));
        JanetArray *arr = janet_array(static_cast<int32_t>(pages.size()));
        for (int p : pages) {
            janet_array_push(arr, janet_wrap_number(static_cast<double>(p)));
        }
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_doc_caret_anchor(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    BufId bid = janet_getuinteger64(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        PaneNode *pn = active_pane_for_buffer(bid);
        if (!pn || !pn->view_widget || !LR_IS_DOC_VIEW(pn->view_widget)) {
            return janet_wrap_nil();
        }
        int page = 1;
        int char_idx = 0;
        if (!lr_doc_view_caret_anchor(LR_DOC_VIEW(pn->view_widget), &page, &char_idx)) {
            return janet_wrap_nil();
        }
        JanetTable *t = janet_table(2);
        janet_table_put(t, janet_ckeywordv("page"), janet_wrap_number(static_cast<double>(page)));
        janet_table_put(t, janet_ckeywordv("char-idx"), janet_wrap_number(static_cast<double>(char_idx)));
        return janet_wrap_table(t);
    });
}

Janet make_overlay_state_table(const OverlayPanel &ov) {
    const char *mode_kw = "none";
    switch (ov.mode()) {
    case OverlayMode::Picker: mode_kw = "picker"; break;
    case OverlayMode::Search: mode_kw = "search"; break;
    case OverlayMode::WhichKey: mode_kw = "which-key"; break;
    case OverlayMode::Password: mode_kw = "password"; break;
    case OverlayMode::None: default: mode_kw = "none"; break;
    }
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
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) {
            JanetTable *t = janet_table(2);
            janet_table_put(t, janet_ckeywordv("open"), janet_wrap_false());
            janet_table_put(t, janet_ckeywordv("mode"), janet_ckeywordv("none"));
            return janet_wrap_table(t);
        }
        return make_overlay_state_table(f->overlay());
    });
}

extern "C" Janet cfun_overlay_set_query(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    const char *q = janet_getcstring(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        f->overlay().set_query(q ? q : "");
        return make_overlay_state_table(f->overlay());
    });
}

extern "C" Janet cfun_overlay_move(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 1);
    int delta = janet_getinteger(argv, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f) return janet_wrap_false();
        f->overlay().move_selection(delta);
        return make_overlay_state_table(f->overlay());
    });
}

extern "C" Janet cfun_overlay_activate(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 0);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = App::instance().current_frame();
        if (!f || !f->overlay().is_open()) return janet_wrap_false();
        f->overlay().activate_selected();
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_sim_key(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = nullptr;
        const char *k = nullptr;
        if (argc == 1) {
            f = App::instance().current_frame();
            k = janet_getcstring(argv, 0);
        } else {
            FrameId fid = janet_getuinteger64(argv, 0);
            f = App::instance().get_frame(fid);
            k = janet_getcstring(argv, 1);
        }
        if (!f || !k) return janet_wrap_false();
        return janet_wrap_boolean(f->simulate_key_str(k) ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_click(int32_t argc, Janet *argv) {
    janet_arity(argc, 3, 5);
    BufId bid = janet_getuinteger64(argv, 0);
    double x = janet_getnumber(argv, 1);
    double y = janet_getnumber(argv, 2);
    int button = (argc >= 4 && !janet_checktype(argv[3], JANET_NIL)) ? janet_getinteger(argv, 3) : 1;
    int n_press = (argc >= 5 && !janet_checktype(argv[4], JANET_NIL)) ? janet_getinteger(argv, 4) : 1;
    return jhelp::safe_cfun([&]() -> Janet {
        PaneNode *pn = active_pane_for_buffer(bid);
        if (!pn || !pn->view_widget) return janet_wrap_false();
        if (button == 3) {
            if (Frame *f = App::instance().current_frame(); f && f->handle_cancel_action()) {
                return janet_wrap_true();
            }
        }
        if (LR_IS_DOC_VIEW(pn->view_widget)) {
            lr_doc_view_simulate_click(LR_DOC_VIEW(pn->view_widget), x, y, button, n_press);
            return janet_wrap_true();
        }
        return janet_wrap_false();
    });
}

extern "C" Janet cfun_sim_zoom_at(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 4);
    BufId bid = janet_getuinteger64(argv, 0);
    double zoom = janet_getnumber(argv, 1);
    double ax = janet_getnumber(argv, 2);
    double ay = janet_getnumber(argv, 3);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        PaneNode *pn = active_pane_for_buffer(bid);
        if (!buf || !pn || !pn->view_widget || !LR_IS_DOC_VIEW(pn->view_widget)) return janet_wrap_false();
        double zmin = std::max(0.1, App::instance().zoom_min());
        double zmax = std::max(1.0, App::instance().zoom_max());
        buf->default_zoom = std::clamp(zoom, zmin, zmax);
        lr_doc_view_set_zoom_anchored(LR_DOC_VIEW(pn->view_widget), buf->default_zoom, ax, ay);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_sim_repl_text(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = nullptr;
        const char *txt = nullptr;
        if (argc == 1) {
            f = App::instance().current_frame();
            txt = janet_getcstring(argv, 0);
        } else {
            FrameId fid = janet_getuinteger64(argv, 0);
            f = App::instance().get_frame(fid);
            txt = janet_getcstring(argv, 1);
        }
        if (!f || !txt) return janet_wrap_false();
        return janet_wrap_boolean(f->simulate_repl_text(txt) ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_repl_eval(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = nullptr;
        const char *code = nullptr;
        if (argc == 1) {
            f = App::instance().current_frame();
            code = janet_getcstring(argv, 0);
        } else {
            FrameId fid = janet_getuinteger64(argv, 0);
            f = App::instance().get_frame(fid);
            code = janet_getcstring(argv, 1);
        }
        if (!f || !code) return janet_wrap_false();
        return janet_wrap_boolean(f->simulate_repl_eval(code) ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_repl_state(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        if (!f) return janet_wrap_nil();
        for (int i = 0; i < 32 && g_main_context_pending(nullptr); ++i) {
            g_main_context_iteration(nullptr, FALSE);
        }
        JanetTable *tbl = janet_table(4);
        janet_table_put(tbl, janet_ckeywordv("open"), janet_wrap_boolean(f->is_repl_open() ? 1 : 0));
        janet_table_put(tbl, janet_ckeywordv("history"), jhelp::make_str(f->repl_history_text()));
        janet_table_put(tbl, janet_ckeywordv("scroll-y"), janet_wrap_number(f->repl_scroll_value()));
        janet_table_put(tbl, janet_ckeywordv("corfu-scroll-y"), janet_wrap_number(f->corfu_scroll_value()));
        janet_table_put(tbl, janet_ckeywordv("corfu-doc-scroll-y"), janet_wrap_number(f->corfu_doc_scroll_value()));
        janet_table_put(tbl, janet_ckeywordv("cmd-history-count"), janet_wrap_integer(static_cast<int32_t>(f->repl_cmd_history().size())));
        return janet_wrap_table(tbl);
    });
}

extern "C" Janet cfun_sim_overlay_state(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        if (!f) return janet_wrap_nil();
        const auto &ov = f->overlay();
        const char *m = "none";
        switch (ov.mode()) {
        case OverlayMode::Picker: m = "picker"; break;
        case OverlayMode::Search: m = "search"; break;
        case OverlayMode::WhichKey: m = "which-key"; break;
        case OverlayMode::Password: m = "password"; break;
        case OverlayMode::Eval: m = "eval"; break;
        case OverlayMode::None: default: m = "none"; break;
        }
        JanetTable *tbl = janet_table(6);
        janet_table_put(tbl, janet_ckeywordv("open"), janet_wrap_boolean(ov.is_open() ? 1 : 0));
        janet_table_put(tbl, janet_ckeywordv("mode"), janet_ckeywordv(m));
        janet_table_put(tbl, janet_ckeywordv("query"), jhelp::make_str(ov.current_query()));
        janet_table_put(tbl, janet_ckeywordv("selected"), janet_wrap_integer(ov.selected_index()));
        janet_table_put(tbl, janet_ckeywordv("count"), janet_wrap_integer(ov.item_count()));
        janet_table_put(tbl, janet_ckeywordv("scroll-y"), janet_wrap_number(ov.list_scroll_value()));
        return janet_wrap_table(tbl);
    });
}

extern "C" Janet cfun_sim_corfu_hover(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = nullptr;
        int idx = -1;
        if (argc == 1) {
            f = App::instance().current_frame();
            idx = janet_getinteger(argv, 0);
        } else {
            FrameId fid = janet_getuinteger64(argv, 0);
            f = App::instance().get_frame(fid);
            idx = janet_getinteger(argv, 1);
        }
        if (!f) return janet_wrap_false();
        return janet_wrap_boolean(f->simulate_corfu_hover(idx) ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_corfu_state(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        if (!f) return janet_wrap_nil();
        JanetTable *tbl = janet_table(4);
        janet_table_put(tbl, janet_ckeywordv("visible"), janet_wrap_boolean(f->is_corfu_visible() ? 1 : 0));
        janet_table_put(tbl, janet_ckeywordv("doc-visible"), janet_wrap_boolean(f->is_corfu_doc_visible() ? 1 : 0));
        janet_table_put(tbl, janet_ckeywordv("count"), janet_wrap_integer(f->corfu_count()));
        janet_table_put(tbl, janet_ckeywordv("repl-open"), janet_wrap_boolean(f->is_repl_open() ? 1 : 0));
        return janet_wrap_table(tbl);
    });
}

extern "C" Janet cfun_sim_pointer(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 3);
    BufId bid = janet_getuinteger64(argv, 0);
    double x = janet_getnumber(argv, 1);
    double y = janet_getnumber(argv, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        auto buf = App::instance().get_buffer(bid);
        if (!buf) return janet_wrap_false();
        bool hit = false;
        for (PaneId pid : buf->attached_panes) {
            if (PaneNode *pn = App::instance().find_pane(pid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
                lr_doc_view_set_pointer(LR_DOC_VIEW(pn->view_widget), x, y);
                hit = true;
            }
        }
        return janet_wrap_boolean(hit ? 1 : 0);
    });
}

extern "C" Janet cfun_sim_popover_state(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        if (!f) return janet_wrap_nil();
        for (int i = 0; i < 16 && g_main_context_pending(nullptr); ++i) {
            g_main_context_iteration(nullptr, FALSE);
        }
        int x = 0, y = 0, w = 0, h = 0;
        f->popover().current_rect(x, y, w, h);
        JanetTable *tbl = janet_table(8);
        janet_table_put(tbl, janet_ckeywordv("visible"), janet_wrap_boolean(f->popover().is_visible() ? 1 : 0));
        janet_table_put(tbl, janet_ckeywordv("x"), janet_wrap_integer(x));
        janet_table_put(tbl, janet_ckeywordv("y"), janet_wrap_integer(y));
        janet_table_put(tbl, janet_ckeywordv("w"), janet_wrap_integer(w));
        janet_table_put(tbl, janet_ckeywordv("h"), janet_wrap_integer(h));
        janet_table_put(tbl, janet_ckeywordv("scroll-y"), janet_wrap_number(f->popover().scroll_value()));
        janet_table_put(tbl, janet_ckeywordv("selectable"), janet_wrap_boolean(f->popover().is_selectable() ? 1 : 0));
        janet_table_put(tbl, janet_ckeywordv("max-width"), janet_wrap_integer(f->popover().max_width()));
        return janet_wrap_table(tbl);
    });
}

extern "C" Janet cfun_sim_drag_region(int32_t argc, Janet *argv) {
    janet_fixarity(argc, 5);
    BufId bid = janet_getuinteger64(argv, 0);
    double x0 = janet_getnumber(argv, 1);
    double y0 = janet_getnumber(argv, 2);
    double x1 = janet_getnumber(argv, 3);
    double y1 = janet_getnumber(argv, 4);
    return jhelp::safe_cfun([&]() -> Janet {
        if (PaneNode *pn = active_pane_for_buffer(bid); pn && pn->view_widget && LR_IS_DOC_VIEW(pn->view_widget)) {
            return janet_wrap_boolean(lr_doc_view_simulate_region_drag(LR_DOC_VIEW(pn->view_widget), x0, y0, x1, y1) ? 1 : 0);
        }
        return janet_wrap_false();
    });
}

const JanetReg frame_cfuns[] = {
    {"new", cfun_frame_new, "(frame/new &opt {:title str :width int :height int :buf buf-id})"},
    {"close", cfun_frame_close, "(frame/close frame-id)"},
    {"current", cfun_frame_current, "(frame/current)"},
    {"focus", cfun_frame_focus, "(frame/focus frame-id)"},
    {"set-title", cfun_frame_set_title, "(frame/set-title frame-id title)"},
    {"panes", cfun_frame_panes, "(frame/panes frame-id)"},
    {"active-pane", cfun_frame_active_pane, "(frame/active-pane frame-id)"},
    {"repl-height", cfun_frame_repl_height, "(frame/repl-height frame-id)"},
    {"list", cfun_frame_list, "(frame/list)"},
    {"set-fullscreen", cfun_frame_set_fullscreen, "(frame/set-fullscreen frame-id &opt bool)"},
    {"is-fullscreen", cfun_frame_is_fullscreen, "(frame/is-fullscreen frame-id)"},
    {"chrome-state", cfun_frame_chrome_state, "(frame/chrome-state frame-id)"},
    {"serialize", cfun_frame_serialize, "(frame/serialize frame-id)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg frame_test_cfuns[] = {
    {"screenshot", cfun_frame_screenshot, "(frame/screenshot frame-id path) or (frame/screenshot path)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg pane_cfuns[] = {
    {"split", cfun_pane_split, "(pane/split pane-id :horizontal|:vertical &opt buf-id)"},
    {"close", cfun_pane_close, "(pane/close pane-id)"},
    {"close-others", cfun_pane_close_others, "(pane/close-others pane-id)"},
    {"balance", cfun_pane_balance, "(pane/balance &opt frame-id)"},
    {"focus-dir", cfun_pane_focus_dir, "(pane/focus-dir :left|:right|:up|:down)"},
    {"swap-dir", cfun_pane_swap_dir, "(pane/swap-dir :left|:right|:up|:down)"},
    {"undo", cfun_pane_undo, "(pane/undo &opt frame-id)"},
    {"redo", cfun_pane_redo, "(pane/redo &opt frame-id)"},
    {"resize", cfun_pane_resize, "(pane/resize pane-id :left|:right|:up|:down|:wider|:narrower|:taller|:shorter &opt delta-px)"},
    {"set-ratio", cfun_pane_set_ratio, "(pane/set-ratio pane-id ratio)"},
    {"set-buf", cfun_pane_set_buf, "(pane/set-buf pane-id buf-id)"},
    {"get-buf", cfun_pane_get_buf, "(pane/get-buf pane-id)"},
    {"focus", cfun_pane_focus, "(pane/focus pane-id)"},
    {"current", cfun_pane_current, "(pane/current)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg buf_cfuns[] = {
    {"create", cfun_buf_create, "(buf/create :document|:canvas|:list|:grid|:text|:repl &opt opts)"},
    {"destroy", cfun_buf_destroy, "(buf/destroy buf-id)"},
    {"list", cfun_buf_list, "(buf/list)"},
    {"internal?", cfun_buf_is_internal, "(buf/internal? buf-id)"},
    {"type", cfun_buf_type, "(buf/type buf-id)"},
    {"current", cfun_buf_current, "(buf/current)"},
    {"info", cfun_buf_info, "(buf/info buf-id)"},
    {"title", cfun_buf_title, "(buf/title buf-id &opt new-title)"},
    {"set-keymap", cfun_buf_set_keymap, "(buf/set-keymap buf-id keymap-table)"},
    {"get-keymap", cfun_buf_get_keymap, "(buf/get-keymap buf-id)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg text_cfuns[] = {
    {"set-content", cfun_text_set_content, "(text/set-content buf-id str)"},
    {"append-markup", cfun_text_append_markup, "(text/append-markup buf-id pango-markup)"},
    {"get-content", cfun_text_get_content, "(text/get-content buf-id)"},
    {"scroll", cfun_text_scroll, "(text/scroll buf-id dx dy)"},
    {"scroll-to", cfun_text_scroll_to, "(text/scroll-to buf-id :top|:bottom|y)"},
    {"viewport-size", cfun_text_viewport_size, "(text/viewport-size buf-id)"},
    {"search", cfun_text_search, "(text/search buf-id query &opt active-idx)"},
    {"clear-search", cfun_text_clear_search, "(text/clear-search buf-id)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg doc_cfuns[] = {
    {"open", cfun_doc_open, "(doc/open path)"},
    {"unlock", cfun_doc_unlock, "(doc/unlock buf-id password)"},
    {"info", cfun_doc_info, "(doc/info buf-id)"},
    {"page-size", cfun_doc_page_size, "(doc/page-size buf-id &opt page)"},
    {"goto", cfun_doc_goto, "(doc/goto buf-id page &opt y-offset)"},
    {"scroll", cfun_doc_scroll, "(doc/scroll buf-id dx dy &opt {:smooth true})"},
    {"set-zoom", cfun_doc_set_zoom, "(doc/set-zoom buf-id factor)"},
    {"set-view-opts", cfun_doc_set_view_opts, "(doc/set-view-opts {:zoom-min :zoom-max :wheel-zoom-on-cursor :smooth-scroll :auto-resize-on-window})"},
    {"fit", cfun_doc_fit, "(doc/fit buf-id :fit-width|:best-fit|:fit-height|:fit-content|:original)"},
    {"set-recolor", cfun_doc_set_recolor, "(doc/set-recolor buf-id :none|:dark|:sepia &opt {:bg hex :fg hex :contrast f})"},
    {"set-epub-layout", cfun_doc_set_epub_layout, "(doc/set-epub-layout buf-id opts &opt callback)"},
    {"render-region", cfun_doc_render_region, "(doc/render-region buf-id page bbox scale callback)"},
    {"extract-cover", cfun_doc_extract_cover, "(doc/extract-cover src-path out-png-path &opt target-h callback)"},
    {"toc", cfun_doc_toc, "(doc/toc buf-id)"},
    {"search", cfun_doc_search, "(doc/search buf-id query &opt opts callback)"},
    {"stext-range", cfun_doc_stext_range, "(doc/stext-range buf-id page start-idx end-idx)"},
    {"stext-hit", cfun_doc_stext_hit, "(doc/stext-hit buf-id page x y)"},
    {"stext-char", cfun_doc_stext_char, "(doc/stext-char buf-id page char-idx)"},
    {"stext-words", cfun_doc_stext_words, "(doc/stext-words buf-id page)"},
    {"links", cfun_doc_links, "(doc/links buf-id page)"},
    {"screen-point", cfun_doc_screen_point, "(doc/screen-point buf-id page bbox)"},
    {"visible-pages", cfun_doc_visible_pages, "(doc/visible-pages buf-id)"},
    {"caret-anchor", cfun_doc_caret_anchor, "(doc/caret-anchor buf-id)"},
    {"set-magnifier", cfun_doc_set_magnifier, "(doc/set-magnifier buf-id active-bool)"},
    {"magnifier-active?", cfun_doc_magnifier_active, "(doc/magnifier-active? buf-id)"},
    {"set-magnifier-opts", cfun_doc_set_magnifier_opts, "(doc/set-magnifier-opts {:radius N :zoom N :border-color hex :border-width N})"},
    {"reload", cfun_doc_reload, "(doc/reload buf-id &opt callback)"},
    {"select-region", cfun_doc_select_region, "(doc/select-region buf-id callback)"},
    {"cancel-region-select", cfun_doc_cancel_region_select, "(doc/cancel-region-select buf-id)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg canvas_cfuns[] = {
    {"draw", cfun_canvas_draw, "(canvas/draw buf-id draw-ops)"},
    {"on-click", cfun_canvas_on_click, "(canvas/on-click buf-id callback)"},
    {"on-hover", cfun_canvas_on_hover, "(canvas/on-hover buf-id callback)"},
    {"size", cfun_canvas_size, "(canvas/size buf-id)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg list_cfuns[] = {
    {"set-items", cfun_list_set_items, "(list/set-items buf-id items-array)"},
    {"set-layout", cfun_list_set_layout, "(list/set-layout buf-id :list|:grid|:sectioned-grid|:sectioned-list &opt {:cols 4 :thumb-h 200})"},
    {"on-activate", cfun_list_on_activate, "(list/on-activate buf-id callback)"},
    {"move-selection", cfun_list_move_selection_2d, "(list/move-selection buf-id dx dy)"},
    {"activate-selected", cfun_list_activate_selected, "(list/activate-selected buf-id)"},
    {"select-index", cfun_list_select_index, "(list/select-index buf-id index)"},
    {"scroll-page", cfun_list_scroll_page, "(list/scroll-page buf-id pages)"},
    {"jump-section", cfun_list_jump_section, "(list/jump-section buf-id delta)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg overlay_cfuns[] = {
    {"open", cfun_overlay_open, "(overlay/open opts)"},
    {"close", cfun_overlay_close, "(overlay/close)"},
    {"is-open", cfun_overlay_is_open, "(overlay/is-open)"},
    {"set-items", cfun_overlay_set_items, "(overlay/set-items items &opt counter-str)"},
    {"cycle-marginalia", cfun_overlay_cycle_marginalia, "(overlay/cycle-marginalia)"},
    {"set-marginalia-style", cfun_overlay_set_marginalia_style, "(overlay/set-marginalia-style :full|:compact|:hidden)"},
    {"set-width", cfun_overlay_set_width, "(overlay/set-width px)"},
    {"draw-page-layer", cfun_overlay_draw_page_layer, "(overlay/draw-page-layer buf-id layer draw-ops)"},
    {"state", cfun_overlay_state, "(overlay/state)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg ui_cfuns[] = {
    {"set-headerline", cfun_ui_set_headerline, "(ui/set-headerline frame-id book-title chapter-name)"},
    {"set-progress", cfun_ui_set_progress, "(ui/set-progress frame-id fraction)"},
    {"set-progress-ticks", cfun_ui_set_progress_ticks, "(ui/set-progress-ticks frame-id fractions-arr)"},
    {"set-progress-ticks-visible", cfun_ui_set_progress_ticks_visible, "(ui/set-progress-ticks-visible frame-id visible-bool)"},
    {"set-progress-colors", cfun_ui_set_progress_colors, "(ui/set-progress-colors frame-id track-hex fill-hex tick-hex)"},
    {"set-modeline", cfun_ui_set_modeline, "(ui/set-modeline frame-id left-str center-str right-str &opt markup?)"},
    {"toggle-modeline", cfun_ui_toggle_modeline, "(ui/toggle-modeline frame-id &opt show)"},
    {"set-sidebar", cfun_ui_set_sidebar, "(ui/set-sidebar frame-id :toc|:search|:none &opt data active-idx)"},
    {"set-sidebar-width", cfun_ui_set_sidebar_width, "(ui/set-sidebar-width frame-id px)"},
    {"toggle-topbar", cfun_ui_toggle_topbar, "(ui/toggle-topbar frame-id &opt show)"},
    {"toggle-repl", cfun_ui_toggle_repl, "(ui/toggle-repl frame-id &opt show)"},
    {"notify", cfun_ui_notify, "(ui/notify :info|:warn|:error msg &opt {:timeout-ms 3000})"},
    {"load-css", cfun_ui_load_css, "(ui/load-css css-string)"},
    {"popover-show", cfun_ui_popover_show, "(ui/popover-show buf-id anchor-bbox opts)"},
    {"popover-hide", cfun_ui_popover_hide, "(ui/popover-hide)"},
    {"popover-scroll", cfun_ui_popover_scroll, "(ui/popover-scroll dy)"},
    {"set-audio-bar", cfun_ui_set_audio_bar, "(ui/set-audio-bar frame-id opts)"},
    {"on-audio-bar-action", cfun_ui_on_audio_bar_action, "(ui/on-audio-bar-action frame-id callback)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg input_cfuns[] = {
    {"mode", cfun_input_mode, "(input/mode &opt :capture|:passthrough)"},
    {"clipboard-set", cfun_input_clipboard_set, "(input/clipboard-set text)"},
    {"clipboard-get", cfun_input_clipboard_get, "(input/clipboard-get &opt callback)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg db_cfuns[] = {
    {"exec", cfun_sys_db_exec, "(db/exec sql &opt params)"},
    {"query", cfun_sys_db_query, "(db/query sql &opt params)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg sys_cfuns[] = {
    {"job-spawn", cfun_sys_job_spawn, "(sys/job-spawn name task-fn &opt on-progress on-done)"},
    {"timer", cfun_sys_timer, "(sys/timer ms callback)"},
    {"timer-cancel", cfun_sys_timer_cancel, "(sys/timer-cancel timer-id)"},
    {"cli-opts", cfun_sys_cli_opts, "(sys/cli-opts)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg daemon_cfuns[] = {
    {"quit", cfun_daemon_quit, "(daemon/quit)"},
    {"set-activation-token", cfun_daemon_set_activation_token, "(daemon/set-activation-token token)"},
    {nullptr, nullptr, nullptr},
};

extern "C" Janet cfun_repl_clear_history(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        if (!f) return janet_wrap_false();
        f->clear_repl_history();
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_clear_display(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        if (!f) return janet_wrap_false();
        f->clear_repl_display();
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_print_markup(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = nullptr;
        JanetByteView bv{};
        if (argc == 1) {
            f = App::instance().current_frame();
            bv = janet_getbytes(argv, 0);
        } else {
            f = App::instance().get_frame(janet_getuinteger64(argv, 0));
            bv = janet_getbytes(argv, 1);
        }
        if (!f) return janet_wrap_false();
        f->append_repl_markup(std::string(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len)));
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_print_raw(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = nullptr;
        JanetByteView bv{};
        if (argc == 1) {
            f = App::instance().current_frame();
            bv = janet_getbytes(argv, 0);
        } else {
            f = App::instance().get_frame(janet_getuinteger64(argv, 0));
            bv = janet_getbytes(argv, 1);
        }
        if (!f) return janet_wrap_false();
        f->append_repl_raw(std::string(reinterpret_cast<const char *>(bv.bytes), static_cast<size_t>(bv.len)));
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_cmd_history(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        if (!f) return janet_wrap_array(janet_array(0));
        const auto &hist = f->repl_cmd_history();
        JanetArray *arr = janet_array(static_cast<int32_t>(hist.size()));
        for (const auto &item : hist) {
            janet_array_push(arr, jhelp::make_str(item));
        }
        return janet_wrap_array(arr);
    });
}

extern "C" Janet cfun_repl_set_cmd_history(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *only_frame = nullptr;
        Janet list_val = janet_wrap_nil();
        if (argc == 1) {
            list_val = argv[0];
        } else {
            if (!janet_checktype(argv[0], JANET_NIL)) {
                only_frame = App::instance().get_frame(janet_getuinteger64(argv, 0));
                if (!only_frame) return janet_wrap_false();
            }
            list_val = argv[1];
        }
        std::vector<std::string> hist;
        const Janet *items = nullptr;
        int32_t len = 0;
        if (janet_indexed_view(list_val, &items, &len)) {
            hist.reserve(static_cast<size_t>(len));
            for (int32_t i = 0; i < len; ++i) {
                std::string s = jhelp::to_std_string(items[i]);
                if (!s.empty()) hist.push_back(std::move(s));
            }
        }
        if (only_frame) {
            only_frame->set_repl_cmd_history(hist);
        } else {
            for (FrameId fid : App::instance().frame_ids()) {
                if (Frame *f = App::instance().get_frame(fid)) {
                    f->set_repl_cmd_history(hist);
                }
            }
        }
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_set_height(int32_t argc, Janet *argv) {
    janet_arity(argc, 1, 2);
    return jhelp::safe_cfun([&]() -> Janet {
        if (argc == 1) {
            int px = janet_getinteger(argv, 0);
            for (FrameId fid : App::instance().frame_ids()) {
                if (Frame *f = App::instance().get_frame(fid)) {
                    f->set_repl_height(px);
                }
            }
            return janet_wrap_true();
        }
        if (janet_checktype(argv[0], JANET_NIL)) {
            int px = janet_getinteger(argv, 1);
            for (FrameId fid : App::instance().frame_ids()) {
                if (Frame *f = App::instance().get_frame(fid)) {
                    f->set_repl_height(px);
                }
            }
            return janet_wrap_true();
        }
        Frame *f = App::instance().get_frame(janet_getuinteger64(argv, 0));
        int px = janet_getinteger(argv, 1);
        if (!f) return janet_wrap_false();
        f->set_repl_height(px);
        return janet_wrap_true();
    });
}

extern "C" Janet cfun_repl_focus_input(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        return janet_wrap_boolean(f && f->focus_repl_input() ? 1 : 0);
    });
}

extern "C" Janet cfun_repl_history_text(int32_t argc, Janet *argv) {
    janet_arity(argc, 0, 1);
    return jhelp::safe_cfun([&]() -> Janet {
        Frame *f = (argc == 1 && !janet_checktype(argv[0], JANET_NIL))
            ? App::instance().get_frame(janet_getuinteger64(argv, 0))
            : App::instance().current_frame();
        return f ? jhelp::make_str(f->repl_history_text()) : jhelp::make_str("");
    });
}

const JanetReg repl_cfuns[] = {
    {"history-text", cfun_repl_history_text, "(repl/history-text &opt frame-id)"},
    {"focus-input", cfun_repl_focus_input, "(repl/focus-input &opt frame-id)"},
    {"clear-history", cfun_repl_clear_history, "(repl/clear-history &opt frame-id)"},
    {"append-markup", cfun_repl_print_markup, "(repl/append-markup &opt frame-id markup-str)"},
    {"append", cfun_repl_print_raw, "(repl/append &opt frame-id str)"},
    {"set-cmd-history", cfun_repl_set_cmd_history, "(repl/set-cmd-history &opt frame-id items)"},
    {"set-height", cfun_repl_set_height, "(repl/set-height &opt frame-id px)"},
    {nullptr, nullptr, nullptr},
};

const JanetReg sim_cfuns[] = {
    {"key", cfun_sim_key, "(sim/key frame-id key-str) or (sim/key key-str)"},
    {"click", cfun_sim_click, "(sim/click buf-id x y &opt button n-press)"},
    {"zoom-at", cfun_sim_zoom_at, "(sim/zoom-at buf-id zoom anchor-x anchor-y)"},
    {"repl-text", cfun_sim_repl_text, "(sim/repl-text frame-id text) or (sim/repl-text text)"},
    {"repl-eval", cfun_sim_repl_eval, "(sim/repl-eval frame-id code) or (sim/repl-eval code)"},
    {"repl-state", cfun_sim_repl_state, "(sim/repl-state &opt frame-id)"},
    {"overlay-state", cfun_sim_overlay_state, "(sim/overlay-state &opt frame-id)"},
    {"popover-state", cfun_sim_popover_state, "(sim/popover-state &opt frame-id)"},
    {"pointer", cfun_sim_pointer, "(sim/pointer buf-id x y)"},
    {"drag-region", cfun_sim_drag_region, "(sim/drag-region buf-id x0 y0 x1 y1)"},
    {"corfu-hover", cfun_sim_corfu_hover, "(sim/corfu-hover frame-id idx) or (sim/corfu-hover idx)"},
    {"corfu-state", cfun_sim_corfu_state, "(sim/corfu-state &opt frame-id)"},
    {nullptr, nullptr, nullptr},
};

} // namespace

void register_janet_bindings(JanetTable *env) {
    janet_cfuns_prefix(env, "frame", frame_cfuns);
    janet_cfuns_prefix(env, "pane", pane_cfuns);
    janet_cfuns_prefix(env, "buf", buf_cfuns);
    janet_cfuns_prefix(env, "text", text_cfuns);
    janet_cfuns_prefix(env, "doc", doc_cfuns);
    janet_cfuns_prefix(env, "canvas", canvas_cfuns);
    janet_cfuns_prefix(env, "list", list_cfuns);
    janet_cfuns_prefix(env, "overlay", overlay_cfuns);
    janet_cfuns_prefix(env, "ui", ui_cfuns);
    janet_cfuns_prefix(env, "input", input_cfuns);
    janet_cfuns_prefix(env, "sys", sys_cfuns);
    janet_cfuns_prefix(env, "db", db_cfuns);
    janet_cfuns_prefix(env, "daemon", daemon_cfuns);
    if (std::getenv("VERSO_TEST_MODE")) {
        janet_cfuns_prefix(env, "frame", frame_test_cfuns);
        janet_cfuns_prefix(env, "sim", sim_cfuns);
    }
    janet_cfuns_prefix(env, "repl", repl_cfuns);

    register_http_ext(env);
    register_json_ext(env);
    register_fs_watch_ext(env);
    register_fuzzy_ext(env);
    register_img_ext(env);
    register_zip_ext(env);
    register_crypto_ext(env);
    register_portal_ext(env);
    register_ocr_ext(env);
    register_discord_ext(env);
    register_audio_ext(env);
    register_proc_ext(env);
}

} // namespace lr

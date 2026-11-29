#include "ui/repl_view.hpp"

#include "ui/app.hpp"
#include "ui/buffer.hpp"
#include "ui/editor.hpp"
#include "ui/frame.hpp"

namespace lr {

struct ReplViewImpl {
    LispReadReplView *widget = nullptr;
    BufId buf_id = 0;
    PaneId pane_id = 0;
    GtkWidget *box = nullptr;
    GtkWidget *scroll = nullptr;
    GtkWidget *text_view = nullptr;
    GtkWidget *entry = nullptr;
    GtkWidget *prompt = nullptr;
};

} // namespace lr

struct _LispReadReplView {
    GtkWidget parent_instance;
    lr::ReplViewImpl *impl;
};

G_DEFINE_FINAL_TYPE(LispReadReplView, lr_repl_view, GTK_TYPE_WIDGET)

namespace lr {

namespace {

void on_entry_changed(GtkEditable *editable, gpointer user_data) {
    auto *impl = static_cast<ReplViewImpl *>(user_data);
    if (!impl) return;
    auto buf = App::instance().get_buffer(impl->buf_id);
    Frame *frame = nullptr;
    App::instance().find_pane(impl->pane_id, &frame);
    if (!buf || !frame || frame->is_closing()) return;
    buf->editor.sync_from_entry(GTK_ENTRY(editable));
    frame->repl_entry_changed(impl->buf_id);
}

void on_entry_activate(GtkEntry *entry, gpointer user_data) {
    auto *impl = static_cast<ReplViewImpl *>(user_data);
    if (!impl) return;
    Frame *frame = nullptr;
    App::instance().find_pane(impl->pane_id, &frame);
    if (!frame || frame->is_closing()) return;
    frame->repl_entry_activate(entry, impl->buf_id);
}

void on_entry_destroy(GtkWidget *widget, gpointer user_data) {
    auto *impl = static_cast<ReplViewImpl *>(user_data);
    if (!impl || !GTK_IS_ENTRY(widget)) return;
    if (auto buf = App::instance().get_buffer(impl->buf_id)) {
        buf->editor.detach_entry(GTK_ENTRY(widget));
    }
    if (impl->entry == widget) impl->entry = nullptr;
}

void on_entry_focus_enter(GtkEventControllerFocus * /*fc*/, gpointer user_data) {
    auto *impl = static_cast<ReplViewImpl *>(user_data);
    if (!impl) return;
    Frame *frame = nullptr;
    App::instance().find_pane(impl->pane_id, &frame);
    if (frame) frame->set_focused_pane_from_entry(impl->pane_id);
    // The entry is an input surface only; Janet owns the mode policy.
    App::instance().set_capture_mode(false);
}

void on_history_click(GtkGestureClick * /*gesture*/, int /*n*/, double /*x*/,
                      double /*y*/, gpointer user_data) {
    auto *impl = static_cast<ReplViewImpl *>(user_data);
    if (impl) App::instance().focus_pane_by_id(impl->pane_id);
}

} // namespace

} // namespace lr

static void lr_repl_view_snapshot(GtkWidget *widget, GtkSnapshot *snapshot) {
    if (GtkWidget *child = gtk_widget_get_first_child(widget)) {
        gtk_widget_snapshot_child(widget, child, snapshot);
    }
}

static void lr_repl_view_size_allocate(GtkWidget *widget, int width, int height,
                                       int baseline) {
    GtkAllocation alloc{0, 0, width, height};
    if (GtkWidget *child = gtk_widget_get_first_child(widget)) {
        gtk_widget_size_allocate(child, &alloc, baseline);
    }
}

static void lr_repl_view_dispose(GObject *obj) {
    GtkWidget *widget = GTK_WIDGET(obj);
    while (GtkWidget *child = gtk_widget_get_first_child(widget)) {
        gtk_widget_unparent(child);
    }
    G_OBJECT_CLASS(lr_repl_view_parent_class)->dispose(obj);
}

static void lr_repl_view_finalize(GObject *obj) {
    auto *self = LR_REPL_VIEW(obj);
    delete self->impl;
    self->impl = nullptr;
    G_OBJECT_CLASS(lr_repl_view_parent_class)->finalize(obj);
}

static void lr_repl_view_class_init(LispReadReplViewClass *klass) {
    GObjectClass *obj_class = G_OBJECT_CLASS(klass);
    obj_class->dispose = lr_repl_view_dispose;
    obj_class->finalize = lr_repl_view_finalize;
    GtkWidgetClass *wclass = GTK_WIDGET_CLASS(klass);
    wclass->snapshot = lr_repl_view_snapshot;
    wclass->size_allocate = lr_repl_view_size_allocate;
}

static void lr_repl_view_init(LispReadReplView *self) {
    self->impl = new lr::ReplViewImpl();
    self->impl->widget = self;
    GtkWidget *w = GTK_WIDGET(self);
    gtk_widget_set_hexpand(w, TRUE);
    gtk_widget_set_vexpand(w, TRUE);
    gtk_widget_add_css_class(w, "lr-repl-pane");
}

namespace lr {

namespace {

void build_view(LispReadReplView *view) {
    ReplViewImpl *impl = view->impl;
    auto buf = App::instance().get_buffer(impl->buf_id);

    impl->box = gtk_box_new(GTK_ORIENTATION_VERTICAL, 0);
    gtk_widget_set_hexpand(impl->box, TRUE);
    gtk_widget_set_vexpand(impl->box, TRUE);
    gtk_widget_set_parent(impl->box, GTK_WIDGET(view));

    impl->scroll = gtk_scrolled_window_new();
    gtk_widget_set_hexpand(impl->scroll, TRUE);
    gtk_widget_set_vexpand(impl->scroll, TRUE);
    gtk_scrolled_window_set_policy(GTK_SCROLLED_WINDOW(impl->scroll),
                                   GTK_POLICY_NEVER, GTK_POLICY_AUTOMATIC);
    gtk_scrolled_window_set_kinetic_scrolling(GTK_SCROLLED_WINDOW(impl->scroll), TRUE);

    GtkTextBuffer *output = buf ? repl_output_for_buffer(impl->buf_id) : nullptr;
    impl->text_view = output ? gtk_text_view_new_with_buffer(output)
                             : gtk_text_view_new();
    gtk_text_view_set_editable(GTK_TEXT_VIEW(impl->text_view), FALSE);
    gtk_text_view_set_cursor_visible(GTK_TEXT_VIEW(impl->text_view), FALSE);
    gtk_text_view_set_wrap_mode(GTK_TEXT_VIEW(impl->text_view), GTK_WRAP_WORD_CHAR);
    gtk_widget_set_focusable(impl->text_view, TRUE);
    gtk_widget_add_css_class(impl->text_view, "lr-repl-history");
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(impl->scroll), impl->text_view);
    gtk_box_append(GTK_BOX(impl->box), impl->scroll);

    GtkGesture *history_click = gtk_gesture_click_new();
    g_signal_connect(history_click, "pressed", G_CALLBACK(on_history_click), impl);
    gtk_widget_add_controller(impl->text_view, GTK_EVENT_CONTROLLER(history_click));

    GtkWidget *prompt_bar = gtk_box_new(GTK_ORIENTATION_HORIZONTAL, 4);
    gtk_widget_add_css_class(prompt_bar, "lr-repl-prompt-bar");
    impl->prompt = gtk_label_new(">");
    gtk_widget_add_css_class(impl->prompt, "lr-repl-prompt-label");
    impl->entry = gtk_entry_new();
    gtk_widget_set_hexpand(impl->entry, TRUE);
    gtk_widget_add_css_class(impl->entry, "lr-repl-entry");
    gtk_box_append(GTK_BOX(prompt_bar), impl->prompt);
    gtk_box_append(GTK_BOX(prompt_bar), impl->entry);
    gtk_box_append(GTK_BOX(impl->box), prompt_bar);

    // Keep the legacy data keys available to any code that inspects the view.
    g_object_set_data(G_OBJECT(view), "lr-repl-entry", impl->entry);
    g_object_set_data(G_OBJECT(view), "lr-repl-scroll", impl->scroll);
    g_object_set_data(G_OBJECT(view), "lr-repl-view", impl->text_view);

    g_signal_connect(impl->entry, "changed", G_CALLBACK(on_entry_changed), impl);
    g_signal_connect(impl->entry, "activate", G_CALLBACK(on_entry_activate), impl);
    g_signal_connect(impl->entry, "destroy", G_CALLBACK(on_entry_destroy), impl);

    auto *focus_ctrl = gtk_event_controller_focus_new();
    g_signal_connect(focus_ctrl, "enter", G_CALLBACK(on_entry_focus_enter), impl);
    gtk_widget_add_controller(impl->entry, GTK_EVENT_CONTROLLER(focus_ctrl));

    if (buf) {
        buf->editor.attach_entry(GTK_ENTRY(impl->entry));
        buf->editor.sync_views();
    }
}

} // namespace

GtkWidget *lr_repl_view_new(BufId buf_id, PaneId pane_id) {
    auto *view = LR_REPL_VIEW(g_object_new(LR_TYPE_REPL_VIEW, nullptr));
    view->impl->buf_id = buf_id;
    view->impl->pane_id = pane_id;
    build_view(view);
    return GTK_WIDGET(view);
}

GtkWidget *lr_repl_view_entry(GtkWidget *view) {
    if (!view || !LR_IS_REPL_VIEW(view)) return nullptr;
    return LR_REPL_VIEW(view)->impl->entry;
}

GtkWidget *lr_repl_view_scroll(GtkWidget *view) {
    if (!view || !LR_IS_REPL_VIEW(view)) return nullptr;
    return LR_REPL_VIEW(view)->impl->scroll;
}

GtkWidget *lr_repl_view_text_view(GtkWidget *view) {
    if (!view || !LR_IS_REPL_VIEW(view)) return nullptr;
    return LR_REPL_VIEW(view)->impl->text_view;
}

} // namespace lr

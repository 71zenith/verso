#pragma once

#include "core/types.hpp"
#include "ui/buffer.hpp"

#include <gtk/gtk.h>

#include <unordered_map>
#include <vector>

namespace lr {

/// First-class retained buffer view (document, canvas, list/grid, text, or REPL container)
/// decoupled from PaneId ownership. Can live in a pane's :native node or standalone (e.g. float).
struct BufferView {
    ViewId id = 0;
    FrameId frame_id = 0;
    BufId buf_id = 0;
    BufType view_type = BufType::Text;
    bool is_empty = false;
    GtkWidget *widget = nullptr;
    NodeId host_node = 0;
    NodeId container_node = 0; // Built-in native container node for :repl / :list / :grid component buffers
    PaneId pane_id = 0;        // Optional pane context (0 when standalone)
    bool alive = false;
};

/// Main-thread singleton owning BufferView handles and decoupling view lifecycles from panes.
class BufferViewRegistry {
public:
    static BufferViewRegistry &instance();

    ViewId create(FrameId fid, BufId buf_id, PaneId pane_id = 0);
    bool destroy(ViewId id);
    void destroy_frame_views(FrameId fid);
    void destroy_all();

    bool alive(ViewId id) const;
    BufferView *get(ViewId id);
    const BufferView *get(ViewId id) const;

    BufferView *find_for_pane(PaneId pid);
    const BufferView *find_for_pane(PaneId pid) const;
    std::vector<BufferView *> views_for_buffer(BufId bid);
    BufferView *active_view_for_buffer(BufId bid);

    bool set_pane_context(ViewId id, PaneId new_pane_id);
    bool attach_to_node(ViewId vid, NodeId host_nid);
    void detach_from_node(NodeId host_nid);

    void redraw_view(ViewId vid);
    void redraw_frame_views(FrameId fid);
    void mount_pending_component(BufferView &v);

private:
    BufferViewRegistry() = default;
    ~BufferViewRegistry() = default;

    std::unordered_map<ViewId, BufferView> views_;
    std::unordered_map<GtkWidget *, ViewId> widget_to_id_;
};

} // namespace lr

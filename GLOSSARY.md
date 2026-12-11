# Verso

Keyboard-driven document reader and workspace for navigating, annotating, and scripting documents.

## Language

**Frame**:
A top-level application window hosting layout regions, **Panes**, **Chrome**, and **Floats**.
_Avoid_: Window, view host, shell

**Pane**:
A leaf viewport slot inside a **Frame** that displays one buffer and can split horizontally or vertically.
_Avoid_: Split, tab, tile, subwindow

**Chrome**:
Persistent non-document bars and panels surrounding a **Frame**'s **Panes**, including the header, modeline, sidebar, audio bar, and toasts.
_Avoid_: Widgets, UI bars, frame shell

**Float**:
A positioned surface anchored above a **Frame**'s **Panes**, either modal or non-modal.
_Avoid_: Popup, overlay widget, layer

**Overlay**:
An interactive floating session hosted as a **Float** for picking items, searching, evaluating expressions, prompting for input, or displaying key hints.
_Avoid_: Command palette, minibuffer, modal dialog, overlay panel

**Page Layer**:
A named set of visual annotations rendered directly over a document page, such as search highlights or OCR regions.
_Avoid_: Page overlay, highlight layer, annotation canvas

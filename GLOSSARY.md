# Verso

Keyboard-driven document reader and workspace for navigating, annotating, and scripting documents.

## Language

**Float**:
A positioned surface anchored above a frame's panes, either modal or non-modal.
_Avoid_: Popup, overlay widget, layer

**Overlay**:
An interactive floating session hosted as a **Float** for picking items, searching, evaluating expressions, prompting for input, or displaying key hints.
_Avoid_: Command palette, minibuffer, modal dialog, overlay panel

**Page Layer**:
A named set of visual annotations rendered directly over a document page, such as search highlights or OCR regions.
_Avoid_: Page overlay, highlight layer, annotation canvas

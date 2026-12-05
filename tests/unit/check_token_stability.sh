#!/usr/bin/env bash
# check_token_stability.sh
#
# Compare the whitespace- and comment-stripped token stream of a file in the
# working tree against a baseline: either the same path at a git ref (read via
# `git show`) or an explicit baseline file path.
#
# Tokenization is intentionally simple and conservative (embedded python3):
#   * whitespace is dropped;
#   * // line comments and /* ... */ block comments are dropped;
#   * string / char / raw-string literals are emitted as a single token with
#     their contents preserved (so comment markers inside strings are not
#     mistaken for comments);
#   * identifiers/numbers are maximal [A-Za-z0-9_] runs, all other characters
#     are one punctuation token each.
# This makes layout-only reflows compare equal while surfacing real token
# changes (e.g. introduced helper functions or wrapper call sites).
#
# Usage: see --help.

set -euo pipefail

usage() {
  cat <<'EOF'
Usage: check_token_stability.sh <file> <git-ref-or-baseline-file>

Compares the whitespace- and comment-stripped token stream of <file> in the
working tree against the same path at <git-ref> (extracted via `git show`),
or against <git-ref-or-baseline-file> if that argument names an existing file
and no such git object exists.

String/character/raw-string literal contents are preserved as single tokens.

Output:
  TOKEN-IDENTICAL <file>                     exit 0
  TOKEN-DIFF <file> (first diff at token N)  exit 1

Options:
  -h, --help   show this help and exit

Examples:
  bash tests/unit/check_token_stability.sh src/janet/bindings.cpp f9ba265^
  bash tests/unit/check_token_stability.sh src/ui/frame.cpp f9ba265^
  bash tests/unit/check_token_stability.sh src/ui/frame.cpp /tmp/frame.baseline.cpp
EOF
}

if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
  usage
  exit 0
fi

if [[ $# -ne 2 ]]; then
  usage >&2
  exit 2
fi

file=$1
baseline_arg=$2

repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || {
  echo "ERROR: not inside a git repository" >&2
  exit 2
}
cd "$repo_root" || exit 2

if [[ ! -f "$file" ]]; then
  echo "ERROR: working-tree file not found: ${file}" >&2
  exit 2
fi

tmpdir=$(mktemp -d) || exit 2
trap 'rm -rf "$tmpdir"' EXIT

# Resolve the baseline: prefer `git show <ref>:<file>`, fall back to a plain
# file path so the script is reusable outside pure git-ref comparisons.
if git show "${baseline_arg}:${file}" >"$tmpdir/baseline" 2>/dev/null; then
  :
elif [[ -f "$baseline_arg" ]]; then
  cp -- "$baseline_arg" "$tmpdir/baseline" || exit 2
else
  echo "ERROR: baseline not found: '${file}' at ref '${baseline_arg}'" >&2
  echo "       (and '${baseline_arg}' is not a readable file)" >&2
  exit 2
fi

cp -- "$file" "$tmpdir/current" || exit 2

python3 - "$tmpdir/baseline" "$tmpdir/current" "$file" <<'PY'
import sys


def tokenize(src):
    """Strip whitespace/comments; keep literal contents as single tokens."""
    out = []
    i, n = 0, len(src)
    while i < n:
        c = src[i]
        if c.isspace():
            i += 1
            continue
        # // line comment
        if c == '/' and i + 1 < n and src[i + 1] == '/':
            i += 2
            while i < n and src[i] != '\n':
                i += 1
            continue
        # /* ... */ block comment
        if c == '/' and i + 1 < n and src[i + 1] == '*':
            i += 2
            while i + 1 < n and not (src[i] == '*' and src[i + 1] == '/'):
                i += 1
            i = min(i + 2, n)
            continue
        # raw string literal: R"delim( ... )delim"
        if c == 'R' and i + 1 < n and src[i + 1] == '"':
            j = src.find('(', i + 2)
            if j != -1:
                delim = src[i + 2:j]
                end = src.find(')' + delim + '"', j + 1)
                if end != -1:
                    end += len(delim) + 2
                    out.append(src[i:end])
                    i = end
                    continue
        # "..." or '...' literal (escapes respected)
        if c in ('"', "'"):
            quote = c
            j = i + 1
            while j < n:
                if src[j] == '\\':
                    j += 2
                    continue
                if src[j] == quote:
                    j += 1
                    break
                j += 1
            out.append(src[i:j])
            i = j
            continue
        # identifiers and numeric literals
        if c.isalnum() or c == '_':
            j = i + 1
            while j < n and (src[j].isalnum() or src[j] == '_'):
                j += 1
            out.append(src[i:j])
            i = j
            continue
        # single punctuation token
        out.append(c)
        i += 1
    return out


base_path, curr_path, display = sys.argv[1], sys.argv[2], sys.argv[3]
with open(base_path, encoding='utf-8', errors='surrogateescape') as f:
    base = tokenize(f.read())
with open(curr_path, encoding='utf-8', errors='surrogateescape') as f:
    curr = tokenize(f.read())

if base == curr:
    print('TOKEN-IDENTICAL ' + display)
    sys.exit(0)

idx = 0
limit = min(len(base), len(curr))
while idx < limit and base[idx] == curr[idx]:
    idx += 1
b = base[idx] if idx < len(base) else '<end of stream>'
c = curr[idx] if idx < len(curr) else '<end of stream>'
print('TOKEN-DIFF %s (first diff at token %d, baseline=%r current=%r)'
      % (display, idx, b, c))
sys.exit(1)
PY
exit $?

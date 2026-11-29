#!/usr/bin/env python3
"""Derive comix.to's request key from its public client bundle at runtime.

Nothing site-specific is stored here except the shape of the bundle's
obfuscation: a base64 string table, an anti-tamper rotation checksum, and a
set of key shards with offsets/masks/modes. The site rotates all of these on
release, so they are read from the live JS rather than embedded.
"""

import base64
import json
import os
import re
import tempfile
import urllib.parse
import urllib.request

BASE = "https://comix.to"
UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36")
CACHE = os.path.expanduser("~/.cache/verso/comix/key-cache.json")
ALPHA = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+/="


def _checked_url(url):
    """Bundle URLs come from remote HTML/JS; allow only comix.to over HTTPS."""
    parts = urllib.parse.urlsplit(url)
    host = (parts.hostname or "").lower().rstrip(".")
    if (parts.scheme != "https" or not host or parts.username or parts.password
            or (host != "comix.to" and not host.endswith(".comix.to"))):
        raise ValueError("refusing to fetch non-comix URL: %r" % url)
    try:
        port = parts.port
    except ValueError:
        raise ValueError("invalid port in URL: %r" % url)
    if port not in (None, 443):
        raise ValueError("refusing non-standard port in URL: %r" % url)
    return url


class _SameOriginRedirect(urllib.request.HTTPRedirectHandler):
    """Apply the same URL checks to redirect targets."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        _checked_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


_OPENER = urllib.request.build_opener(_SameOriginRedirect())


def _get(url):
    _checked_url(url)
    req = urllib.request.Request(url, headers={"User-Agent": UA})
    with _OPENER.open(req, timeout=30) as resp:
        _checked_url(resp.geturl())
        return resp.read().decode("utf-8", "replace")


def _brace_end(src, start):
    """Index just past the brace opened at/after `start`.

    JS string literals (including template literals) and comments may contain
    braces; they must not affect the nesting depth.
    """
    depth = 0
    k = start
    size = len(src)
    while k < size:
        ch = src[k]
        if ch in "\"'`":
            quote = ch
            k += 1
            while k < size:
                if src[k] == "\\":
                    k += 2
                    continue
                if src[k] == quote:
                    k += 1
                    break
                k += 1
            continue
        if ch == "/" and k + 1 < size and src[k + 1] == "/":
            k += 2
            while k < size and src[k] not in "\r\n":
                k += 1
            continue
        if ch == "/" and k + 1 < size and src[k + 1] == "*":
            k += 2
            while k + 1 < size and not (src[k] == "*" and src[k + 1] == "/"):
                k += 1
            k += 2
            continue
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return k + 1
        k += 1
    raise ValueError("unbalanced braces")


def _parse_int(s):
    m = re.match(r"\s*([+-]?\d+)", s)
    return int(m.group(1)) if m else 0


def _decoded_string(encoded):
    """Emulate the bundle's base64 decoder + decodeURIComponent."""
    out = bytearray()
    acc = bits = 0
    for ch in encoded:
        v = ALPHA.find(ch)
        if v < 0:
            continue
        acc = (acc << 6) + v
        bits += 6
        if bits >= 8:
            bits -= 8
            out.append((acc >> bits) & 0xFF)
    raw = bytearray()
    i = 0
    while i < len(out):
        if out[i] == 0x25 and i + 2 < len(out):  # %XX
            try:
                value = int(bytes(out[i + 1:i + 3]).decode("ascii"), 16)
            except ValueError:
                pass  # malformed escape: keep the '%' literally
            else:
                raw.append(value)
                i += 3
                continue
        raw.append(out[i])
        i += 1
    return raw.decode("utf-8", "replace")


def _string_table(apicore):
    i = apicore.find("function e()")
    if i < 0:
        raise ValueError("no string table in bundle")
    fn = apicore[i:_brace_end(apicore, i)]
    m = re.search(r"const uz=\[(.*?)\];return", fn, re.S)
    if not m:
        raise ValueError("no string table array")
    uz = json.loads("[" + m.group(1) + "]")
    size = len(uz)
    if not size:
        raise ValueError("empty string table in bundle")
    # Rotate with an offset instead of mutating the list: repeated
    # uz.append(uz.pop(0)) is O(n^2) for large tables.
    rot = 0

    def j(c):
        index = c - 175
        if not 0 <= index < size:
            return ""
        return _decoded_string(uz[(index + rot) % size])

    # The bundle rotates the shared table until this checksum matches.
    idx = (647, 1400, 952, 935, 1003, 1115, 1356, 509, 799, 1296)
    for _ in range(size + 1):
        nums = [_parse_int(j(n)) for n in idx]
        value = (nums[0] * (nums[1] / 2) - nums[2] / 3 - nums[3] / 4
                 - nums[4] / 5 * (nums[5] / 6) - nums[6] / 7 * (nums[7] / 8)
                 + nums[8] / 9 + nums[9] / 10)
        if abs(value - 139951) < 1e-9:
            break
        rot = (rot + 1) % size
    else:
        raise ValueError("bundle checksum not found")
    return j


def _bundle_urls():
    home = _get(BASE + "/")
    m = re.search(r'<script[^>]+type="module"[^>]+src="([^"]+)"', home)
    if not m:
        m = re.search(r'<script[^>]+src="([^"]+\.js)"', home)
    if not m:
        raise ValueError("no script in homepage")
    main_url = urllib.parse.urljoin(BASE + "/", m.group(1))
    main = _get(main_url)
    m = re.search(r'["\']([^"\']*apicore[^"\']*\.js)["\']', main)
    if not m:
        raise ValueError("no apicore chunk in bundle")
    return urllib.parse.urljoin(main_url, m.group(1))


def derive():
    """Return (key_bytes, kid) fetched and derived from the live bundle."""
    url = _bundle_urls()
    js = _get(url)
    j = _string_table(js)

    shards = {}
    for m in re.finditer(r"Bj\[d4\((\d+)\)\]=\[([^\]]*)\]", js):
        shards[int(m.group(1))] = [int(x) for x in m.group(2).split(",") if x.strip()]
    for m in re.finditer(r"Bj\[d4\((\d+)\)\]=d4\((\d+)\)", js):
        shards[int(m.group(1))] = j(int(m.group(2)))

    objs = {}
    pattern = (r"(\w+)\.id=d4\((\d+)\)"
               r".*?\1\[d4\(369\)\]=(\d+)"
               r".*?\1\[d4\(1375\)\]=(\d+)"
               r".*?\1\[d4\(1098\)\]=(\d+)")
    for m in re.finditer(pattern, js, re.S):
        objs[m.group(1)] = (j(int(m.group(2))), int(m.group(3)),
                            int(m.group(4)), int(m.group(5)))

    ci = js.find("var Cj=[")
    if ci < 0:
        raise ValueError("no key shard list")
    order = re.findall(r"\b(\w+)\b",
                       js[ci:js.find("];", ci) + 1].split("[", 1)[1].rsplit("]", 1)[0])
    order = [name for name in order if name in objs]

    key = bytearray(1088)
    by_id = {j(k): v for k, v in shards.items()}
    for name in order:
        ident, off, mask, mode = objs[name]
        arr = by_id.get(ident)
        if arr is None:
            raise ValueError("missing shard " + ident)
        if mode == 1:
            values = [(ord(v) if isinstance(v, str) else v) - 33 for v in arr]
        elif mode == 2:
            values = arr[1:]
        else:
            values = arr
        key[off:off + len(values)] = bytes((v ^ mask) & 0xFF for v in values)

    kid = None
    for m in re.finditer(r"ep\[d4\((\d+)\)\]=d4\((\d+)\)", js):
        if j(int(m.group(1))) == "kid":
            kid = j(int(m.group(2)))
    if not kid:
        raise ValueError("no token prefix in bundle")
    return bytes(key), kid


def load(refresh=False):
    """Load the derived key from cache, deriving it from the site if needed."""
    if not refresh:
        try:
            with open(CACHE) as fh:
                cached = json.load(fh)
            key = base64.b64decode(cached["key"])
            kid = cached["kid"]
            if len(key) == 1088 and kid:
                return key, kid
        except (OSError, ValueError, KeyError):
            pass
    key, kid = derive()
    cache_dir = os.path.dirname(CACHE)
    os.makedirs(cache_dir, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".key-cache-", dir=cache_dir)
    try:
        with os.fdopen(fd, "w") as fh:
            json.dump({"key": base64.b64encode(key).decode(), "kid": kid}, fh)
        os.replace(tmp, CACHE)  # never leave a half-written cache behind
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass
    return key, kid


def invalidate():
    try:
        os.unlink(CACHE)
    except OSError:
        pass

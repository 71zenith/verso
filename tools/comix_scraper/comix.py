#!/usr/bin/env python3
"""comix.to scraper for verso.

Talks to the site's v1 API, reproduces its request-token and response
obfuscation, and can download a chapter into a CBZ for verso to open.

Usage:
  comix.py search QUERY [--limit N] [--page N]
  comix.py chapters TITLE_URL_OR_HID [--page N] [--limit N] [--group ID]
  comix.py chapter CHAPTER_ID [--no-pages] [--download OUT.cbz]
  comix.py title TITLE_URL_OR_HID          # metadata from the SSR page
  comix.py url URL                         # resolve any comix.to URL

All commands print one line of JSON to stdout. Progress/errors go to stderr.
The signing key is derived at runtime from the site's public client bundle via
keyderive.py, so key rotations need no code change. The Janet plugin
(runtime/plugins/comix.janet) reimplements the same derivation.
"""

import argparse
import base64
import json
import os
import re
import struct
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile

import keyderive

BASE = "https://comix.to"
API = BASE + "/api/v1"
UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36")


KCONST = [
    1116352408, 1899447441, 3049323471, 3921009573, 961987163, 1508970993,
    2453635748, 2870763221, 3624381080, 310598401, 607225278, 1426881987,
    1925078388, 2162078206, 2614888103, 3248222580, 3835390401, 4022224774,
    264347078, 604807628, 770255983, 1249150122, 1555081692, 1996064986,
    2554220882, 2821834349, 2952996808, 3210313671, 3336571891, 3584528711,
    113926993, 338241895, 666307205, 773529912, 1294757372, 1396182291,
    1695183700, 1986661051, 2177026350, 2456956037, 2730485921, 2820302411,
    3259730800, 3345764771, 3516065817, 3600352804, 4094571909, 275423344,
    430227734, 506948616, 659060556, 883997877, 958139571, 1322822218,
    1537002063, 1747873779, 1955562222, 2024104815, 2227730452, 2361852424,
    2428436474, 2756734187, 3204031479, 3329325298,
]

# Only the site itself and its CDN subdomains may be contacted. Page image
# URLs arrive in a remote API response, so they are untrusted input.
ALLOWED_HOSTS = ("comix.to",)
ALLOWED_HOST_SUFFIXES = (".comix.to",)
# Path/identifier segments must be plain path components: no dots, traversal,
# slashes or backslashes, escapes, or control characters. This is the allowlist
# every parsed hid/chapter id and every API path segment must satisfy.
SEGMENT_RE = re.compile(r"^[A-Za-z0-9_-]+$")


def _rotr(x, n):
    return ((x >> n) | (x << (32 - n))) & 0xFFFFFFFF


def _sha256_state(state, msg, extra=0):
    """comix.to's SHA-256 variant: initial state supplied by caller, and the
    length field counts `extra` additional bytes that are not in the message."""
    h = list(state)
    length = len(msg)
    pad_len = length + 1
    while pad_len % 64 != 56:
        pad_len += 1
    buf = bytearray(pad_len + 8)
    buf[0:length] = msg
    buf[length] = 0x80
    buf[pad_len:pad_len + 8] = struct.pack(">Q", 8 * (extra + length))
    for off in range(0, len(buf), 64):
        w = [struct.unpack(">I", buf[off + 4 * i:off + 4 * i + 4])[0] for i in range(16)]
        for i in range(16, 64):
            s0 = _rotr(w[i - 15], 7) ^ _rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            s1 = _rotr(w[i - 2], 17) ^ _rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w.append((w[i - 16] + s0 + w[i - 7] + s1) & 0xFFFFFFFF)
        a, b, c, d, e, f, g, hh = h
        for i in range(64):
            s1 = _rotr(e, 6) ^ _rotr(e, 11) ^ _rotr(e, 25)
            ch = (e & f) ^ (~e & g)
            t1 = (hh + s1 + ch + KCONST[i] + w[i]) & 0xFFFFFFFF
            s0 = _rotr(a, 2) ^ _rotr(a, 13) ^ _rotr(a, 22)
            maj = (a & b) ^ (a & c) ^ (b & c)
            t2 = (s0 + maj) & 0xFFFFFFFF
            hh, g, f, e = g, f, e, (d + t1) & 0xFFFFFFFF
            d, c, b, a = c, b, a, (t1 + t2) & 0xFFFFFFFF
        h = [(x + y) & 0xFFFFFFFF for x, y in zip(h, [a, b, c, d, e, f, g, hh])]
    return b"".join(struct.pack(">I", x) for x in h)


def _words(bs):
    return [struct.unpack(">I", bs[4 * i:4 * i + 4])[0] for i in range(8)]


def _b64encode(data):
    """URL-safe base64 without padding, as used by the request token."""
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def make_token(url_path):
    """Route-scoped token appended as `_=` to API requests."""
    key, kid = keyderive.load()
    first = _sha256_state(_words(key[0:32]), url_path.encode(), extra=64)
    second = _sha256_state(_words(key[32:64]), first, extra=64)
    return kid + "." + _b64encode(second)[:16]


def _decode_payload(s):
    """Decode the site's (possibly URL-safe) base64, keeping its 2-byte prefix."""
    # The site emits both alphabets over time; accept either. Whitespace was
    # ignored by the old bit-by-bit decoder, so keep ignoring it here.
    s = "".join(s.split()).translate(str.maketrans("-_", "+/"))
    return b"\x00\x00" + base64.b64decode(s + "=" * (-len(s) % 4), validate=True)


def _safe_segment(value, label):
    """Validate one path/identifier segment before interpolating it into a URL."""
    value = str(value or "")
    if not value or not SEGMENT_RE.fullmatch(value):
        raise ValueError("invalid %s: %r" % (label, value))
    return value


def _safe_path(path):
    """Validate an API path whose segments are separated by '/'."""
    path = str(path or "")
    if not path.startswith("/"):
        raise ValueError("invalid API path: %r" % path)
    for seg in path.split("/")[1:]:
        if seg:
            _safe_segment(seg, "API path segment")
    return path


def check_fetch_url(url, what="URL"):
    """Reject anything but a plain HTTPS request to comix.to or its CDN hosts."""
    if not isinstance(url, str):
        raise ValueError("invalid %s: %r" % (what, url))
    parts = urllib.parse.urlsplit(url)
    host = (parts.hostname or "").lower().rstrip(".")
    if parts.scheme != "https" or not host or parts.username or parts.password:
        raise ValueError("refusing non-HTTPS or malformed %s: %r" % (what, url))
    # Match the apex exactly and subdomains only at a dot boundary, so an
    # unrelated host like "evilcomix.to" cannot pass by suffix confusion.
    if not (host in ALLOWED_HOSTS
            or any(host.endswith(h) for h in ALLOWED_HOST_SUFFIXES)):
        raise ValueError("refusing %s host: %s" % (what, host))
    try:
        port = parts.port
    except ValueError:
        raise ValueError("invalid port in %s: %r" % (what, url))
    if port not in (None, 443):
        raise ValueError("refusing non-standard port in %s: %r" % (what, url))
    return url


class _SameOriginRedirect(urllib.request.HTTPRedirectHandler):
    """Apply the same URL checks to every hop, not just the first request."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        check_fetch_url(newurl, "redirect URL")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


_OPENER = urllib.request.build_opener(_SameOriginRedirect())


def guarded_response(req, timeout):
    """Open a validated HTTPS request and return the live response object."""
    if isinstance(req, str):
        req = urllib.request.Request(req)
    check_fetch_url(req.full_url)
    resp = _OPENER.open(req, timeout=timeout)
    try:
        check_fetch_url(resp.geturl(), "final URL")
    except Exception:
        resp.close()
        raise
    return resp


def decrypt(enc):
    """Decrypt a `{"e": "..."}` protected response into JSON text."""
    data = bytearray(_decode_payload(enc))
    if len(data) < 4:
        raise ValueError("protected response too short")
    rot = (data[2] << 8 | data[3]) % 1024
    stream = keyderive.load()[0][64:1088]
    stream = stream[rot:] + stream[:rot]
    words = len(data) // 4
    uw = list(struct.unpack("<%dI" % words, bytes(data[:words * 4])))
    ow = list(struct.unpack("<%dI" % (len(stream) // 4), stream))
    for i in range(1, words):
        uw[i] ^= ow[(i - 1) % 256]
    data[:words * 4] = struct.pack("<%dI" % words, *uw)
    for i in range(words * 4, len(data)):
        data[i] ^= stream[(i - 4) % 1024]
    return bytes(data[4:]).decode("utf-8")


def request_json(path, params=None):
    """GET an API path. `path` must start with '/' and exclude the /api/v1 prefix."""
    path = _safe_path(path)
    params = dict(params or {})
    items = sorted(params.items())
    # Signing keeps the original (unencoded) key/value text, including literal
    # brackets and spaces. urlencode builds the actual URL and escapes '&' and
    # '=' inside values so they cannot inject extra query parameters.
    signed = path + ("?" + "&".join("%s=%s" % kv for kv in items) if items else "")
    query = urllib.parse.urlencode(items, quote_via=urllib.parse.quote, safe="/[]")
    req_headers = {
        "User-Agent": UA,
        "Accept": "application/json",
        "X-Requested-With": "XMLHttpRequest",
        "Referer": BASE + "/",
    }
    for attempt in range(2):
        url = API + path + ("?" + query if query else "") + "&_=" + make_token(signed)
        req = urllib.request.Request(url, headers=req_headers)
        try:
            with guarded_response(req, timeout=30) as resp:
                raw = resp.read().decode("utf-8")
            break
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", "replace")
            if exc.code == 403 and "key_retired" in body and attempt == 0:
                # Site rotated its key: re-derive from the current bundle and
                # retry once. load(refresh=True) already replaces the cache.
                keyderive.load(refresh=True)
                continue
            raise RuntimeError("comix.to HTTP %d: %s" % (exc.code, body[:200]))
    obj = json.loads(raw)
    if isinstance(obj, dict) and "e" in obj and len(obj) == 1:
        obj = json.loads(decrypt(obj["e"]))
    if isinstance(obj, dict) and obj.get("status") not in (None, "ok"):
        raise RuntimeError(obj.get("message") or str(obj.get("status")))
    return obj


def html(url):
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "text/html"})
    with guarded_response(req, timeout=30) as resp:
        return resp.read().decode("utf-8", "replace")


def parse_hid(value):
    """Accept a hid, a /title/<hid>... path, or a full comix.to URL."""
    value = (value or "").strip()
    if not value:
        return ""
    m = re.search(r"/title/([a-z0-9]+)", value, re.I)
    hid = m.group(1).lower() if m else value.lower()
    return _safe_segment(hid, "title id")


def parse_chapter_id(value):
    m = re.search(r"/title/[^/]+/(\d+)-chapter", value or "")
    return _safe_segment(m.group(1) if m else value, "chapter id")


def search(query, limit=20, page=1, sort="relevance:desc"):
    sort_key, _, sort_dir = sort.partition(":")
    obj = request_json("/manga", {
        "content_rating[0]": "safe",
        "content_rating[1]": "suggestive",
        "keyword": query,
        "limit": limit,
        "order[%s]" % sort_key: sort_dir or "desc",
        "page": page,
    })
    result = obj.get("result") or {}
    return {"items": [_brief(x) for x in result.get("items", [])],
            "meta": result.get("meta", {}), "query": query}


def _brief(x):
    return {
        "id": x.get("id"),
        "hid": x.get("hid"),
        "title": x.get("title"),
        "url": x.get("url") or ("/title/" + str(x.get("hid", ""))),
        "poster": (x.get("poster") or {}).get("medium", ""),
        "type": x.get("type"),
        "chapters": x.get("latestChapter"),
        "score": x.get("ratedAvg"),
    }


def title_info(value):
    hid = parse_hid(value)
    page = html("%s/title/%s" % (BASE, hid))
    m = re.search(r'<script type="application/json" id="initial-data">(.*?)</script>',
                  page, re.S)
    if not m:
        raise RuntimeError("no initial-data on title page")
    data = json.loads(m.group(1))
    detail = None
    for key, val in data.get("queries", {}).items():
        if isinstance(val, dict) and val.get("hid") == hid and "title" in val:
            detail = val
            break
    if not detail:
        raise RuntimeError("title not found: " + hid)
    return {"id": detail.get("id"), "hid": detail.get("hid"),
            "title": detail.get("title"), "synopsis": detail.get("synopsis"),
            "poster": (detail.get("poster") or {}).get("medium", ""),
            "url": detail.get("url"), "chapters": detail.get("latestChapter"),
            "first_chapter_url": detail.get("firstChapterUrl"),
            "latest_chapter_url": detail.get("latestChapterUrl")}


def chapters(value, page=1, limit=100, group=None, order="desc"):
    hid = parse_hid(value)
    params = {"page": page, "limit": limit, "order[number]": order, "v": 0, "w": 0}
    if group is not None:
        params["group_id"] = group
    obj = request_json("/manga/%s/chapters" % hid, params)
    result = obj.get("result") or {}
    return {"items": [{"id": c.get("id"), "number": c.get("number"),
                       "volume": c.get("volume"), "title": c.get("name") or "",
                       "group": (c.get("group") or {}).get("name", ""),
                       "url": c.get("url"), "updated": c.get("createdAtFormatted")}
                      for c in result.get("items", [])],
            "meta": result.get("meta", {}), "hid": hid}


def chapter(chapter_id, with_pages=True):
    cid = parse_chapter_id(chapter_id)
    obj = request_json("/chapters/%s" % cid, {"v": 0, "w": 0})
    result = obj.get("result") or {}
    info = {
        "id": result.get("id"), "mangaId": result.get("mangaId"),
        "chapter": result.get("number"), "volume": result.get("volume"),
        "title": result.get("name") or "", "url": result.get("url"),
        "group": (result.get("group") or {}).get("name", ""),
        "next": (result.get("next") or {}).get("id"),
        "prev": (result.get("prev") or {}).get("id"),
    }
    if with_pages:
        pages = result.get("pages") or {}
        info["pages"] = [{"url": p["url"], "width": p.get("width"),
                          "height": p.get("height")} for p in pages.get("items", [])]
    return info


def download_cbz(chapter_id, out_path=None, progress=True):
    """Download all page images of a chapter and write a CBZ."""
    info = chapter(chapter_id)
    pages = info.get("pages") or []
    if not pages:
        raise RuntimeError("chapter has no pages")
    num = info.get("chapter") or 0
    out = out_path or os.path.join(
        os.path.expanduser("~/.cache/verso/comix"),
        "chapter_%s_%s.cbz" % (info.get("id"), str(num).replace(".", "_")))
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    tmpcbz = out + ".part.%d" % os.getpid()
    tmpdir = None
    names = []
    try:
        # Created inside the try so no failure path can leave it behind.
        tmpdir = tempfile.mkdtemp(prefix="comix-")
        for i, page in enumerate(pages, 1):
            src = check_fetch_url(page["url"], "page URL")
            ext = os.path.splitext(urllib.parse.urlparse(src).path)[1].lower()
            if ext not in (".jpg", ".jpeg", ".png", ".webp"):
                ext = ".webp"
            name = "%04d%s" % (i, ext)
            path = os.path.join(tmpdir, name)
            names.append((name, path))
            # These image CDNs reject requests carrying a browser-like `Accept`
            # header; a plain request is what works.
            req = urllib.request.Request(src, headers={"User-Agent": UA})
            with guarded_response(req, timeout=60) as resp, open(path, "wb") as fh:
                while True:
                    chunk = resp.read(65536)
                    if not chunk:
                        break
                    fh.write(chunk)
            if progress:
                print("page %d/%d" % (i, len(pages)), file=sys.stderr)
        with zipfile.ZipFile(tmpcbz, "w", zipfile.ZIP_STORED) as zf:
            for name, path in names:
                zf.write(path, name)
        os.replace(tmpcbz, out)  # atomic rename: readers never see a partial CBZ
    finally:
        for _, path in names:
            try:
                os.unlink(path)
            except OSError:
                pass
        for leftover in (tmpcbz, tmpdir):
            if not leftover:
                continue
            try:
                if os.path.isdir(leftover):
                    os.rmdir(leftover)
                else:
                    os.unlink(leftover)
            except OSError:
                pass
    return {"path": out, "pages": len(pages), "chapter": num,
            "title": info.get("title"), "mangaId": info.get("mangaId"),
            "id": info.get("id")}


def main():
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("search")
    p.add_argument("query")
    p.add_argument("--limit", type=int, default=20)
    p.add_argument("--page", type=int, default=1)
    p.add_argument("--sort", default="relevance:desc")

    p = sub.add_parser("chapters")
    p.add_argument("title")
    p.add_argument("--page", type=int, default=1)
    p.add_argument("--limit", type=int, default=100)
    p.add_argument("--group", type=int)
    p.add_argument("--order", default="desc")

    p = sub.add_parser("chapter")
    p.add_argument("chapter_id")
    p.add_argument("--download", metavar="OUT.cbz")
    p.add_argument("--no-pages", action="store_true")

    p = sub.add_parser("title")
    p.add_argument("title")

    p = sub.add_parser("url")
    p.add_argument("url")

    args = ap.parse_args()
    try:
        if args.cmd == "search":
            out = search(args.query, args.limit, args.page, args.sort)
        elif args.cmd == "chapters":
            out = chapters(args.title, args.page, args.limit, args.group, args.order)
        elif args.cmd == "chapter":
            if args.download:
                out = download_cbz(args.chapter_id, args.download)
            else:
                out = chapter(args.chapter_id, not args.no_pages)
        elif args.cmd == "title":
            out = title_info(args.title)
        elif args.cmd == "url":
            u = args.url
            if "/title/" in u:
                m = re.search(r"/title/[^/]+/(\d+)-chapter", u)
                if m:
                    out = {"kind": "chapter", "id": m.group(1),
                           "info": chapter(m.group(1))}
                else:
                    out = {"kind": "title", "id": parse_hid(u),
                           "info": title_info(u)}
            elif u.isdigit():
                out = {"kind": "chapter", "id": u, "info": chapter(u)}
            else:
                out = {"kind": "unknown", "id": u}
        print(json.dumps(out, ensure_ascii=False))
    except Exception as exc:
        print(json.dumps({"error": str(exc)}))
        sys.exit(1)


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""comix.to scraper for verso.

Talks to the site's v1 API, reproduces its request-token and response
obfuscation, and can download a chapter into a CBZ for verso to open.

Usage:
  comix.py search QUERY [--limit N] [--page N]
  comix.py chapters TITLE_URL_OR_HID [--page N] [--limit N] [--group ID]
  comix.py chapter CHAPTER_ID [--json] [--download OUT.cbz]
  comix.py title TITLE_URL_OR_HID          # metadata from the SSR page
  comix.py url URL                         # resolve any comix.to URL

All commands print one line of JSON to stdout. Progress/errors go to stderr.
The Janet plugin (runtime/plugins/comix.janet) is a self-contained reimplementation
of this logic; this script is kept as a standalone reference/CLI.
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

BASE = "https://comix.to"
API = BASE + "/api/v1"
UA = ("Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/152.0.0.0 Safari/537.36")

# Material derived from comix.to's client bundle (apicore chunk). The site
# derives the same 1088-byte key in the browser from static tables; embedding
# it keeps the scraper dependency-free and avoids executing site JavaScript.
KEY_B64 = (
    "ZzMmlMEANFXj07QYf9xJfECU+HzmmCY99az0TlJUcmQ44Gw7iJXeDqPbYrNJRv8TmSZ6zwEp7496DP0qzbbwlECGTXYdU85Ggl+IOWeEyfrQlJGSQZNyluBeNOhMBbPizz6UW/srnWXX52nM2OoNGxqC7xiq8BvcB8a0r1m6RQc6LVTBeQoWNYz5C9LMwsBqImXV89Qpe2JKYS5I1WAKaMqcnzmWO55wPoj54K8n9HbdVUQRdR2+0lcnxCU4F+Fi8iriMfy/ysmDwQRoEtX9wcDPDKICplOtBYoGlFZuDC6ZzYVyeQCLfiOWbNTd+vGRhs4ilSZTBCSUGTOMY4/f6Otl7ysuxKUACF+jqj5kxWnSCC2htjPUZexh3UDrotV+76iJ+KNI0JzgPUQuPrAHkJBfIE9dHL3+7iF0H8rxDiNT2mxvlzFarZ8Dtn6MwgPB4CGoRgsk6/Um0IC2yUMzZzec1i/My2HF/BLYGEGwZFX5a/HBi1kfsWL1jX8X2g1hD4mtA6oeckV1VGkGAJbMNkjXZvFjaTf7g0LgJgckZpiJYeIeVmlGLujeDvKrd06LX2+4JC8HIyyQFdKDdG/SWht66xSlFkVgI1s7DZMe0utqyTXXTFpqQc2yRL6EP4vkXf/hQhGhn06t4k8Lyn3QNp/al/CKkJk8f6u7PTOad8Fl6s6kTTSPOIJHzxYbY/abWqdcTZJSQXCbvYj7IYlSLxnpxH+QY//h+61iuTAD6JmnqSNZGvi2+WBlSDfXWgm/27P+vPecnbM4wtAKbDYhPwuNXDk9SsClQqa1VC8Ir3MAznejiKbAKjlkMWWrFMU0UDdaWLm6ZbeAtU0GYuts0CReHJHmYCvLI42yBV/w4tlHnOtPQeFhv8lQWpnLhbLIUH0SdB2DxYq/kjVPHWoahydJ9dRQlYqAehdhnYItay+VdMuTlIsPJHmc3bqU92NxfOF7qFEImWbEbF4Sn4D81mUW2mkxzFufOaQkgDOWEi5UlnNfwXxb7LpUJ9fuZYB08MWfAUNPPKd3bbMP3UL2X1IedVvMMtQ16SvZpPVvLPScpStG73D1iLtdhkLc+9IrQjRpAly2YJn5ZDQPCiIM6uHpeePmwloe3B6UsVT1Li6nzgtHMkAjRmJg/qdV3DyPH78bbEe08h1nFzr1y/4voGEJ8RhFgdAkAvUC2SavAz39fiGP2yMJUlUV6RQVL6SMhPBVBvR/JxlGxM+XAp0kitl4EtLLGRa51i8Ysx2ecCumHiKTpjdQB88JZgV0QkrePIi22lYvodKGUDkWX0ot9/BVxW2sTScd2V8iZLb0oezc8JD77vj6rUF2L8Z52z8KrJ9DUaP+TdRDHfF0fsmBXpg9F5y2tG/EmfXh2mvzxi+8cwlcbm0rAHqN9saF8QmBXHqmc4er5Mj2HntTPWPCA780f91ZExabmlud58RWKmw="
)
KEY = base64.b64decode(KEY_B64)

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

B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
B64DEC = {c: i for i, c in enumerate(B64)}
B64DEC["+"] = 62
B64DEC["/"] = 63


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
    out = []
    for i in range(0, len(data) - 2, 3):
        n = (data[i] << 16) | (data[i + 1] << 8) | data[i + 2]
        out += [B64[n >> 18], B64[(n >> 12) & 63], B64[(n >> 6) & 63], B64[n & 63]]
    rem = len(data) % 3
    if rem == 1:
        n = data[-1] << 16
        out += [B64[n >> 18], B64[(n >> 12) & 63]]
    elif rem == 2:
        n = (data[-2] << 8) | data[-1]
        out += [B64[n >> 18], B64[(n >> 12) & 63], B64[(n >> 6) & 63]]
    return "".join(out)


def make_token(url_path):
    """Route-scoped token appended as `_=` to API requests."""
    first = _sha256_state(_words(KEY[0:32]), url_path.encode(), extra=64)
    second = _sha256_state(_words(KEY[32:64]), first, extra=64)
    return "fnu." + _b64encode(second)[:16]


def _decode_payload(s):
    out = bytearray(2)  # first two output bytes are reserved by the site codec
    acc = bits = 0
    for ch in s:
        v = B64DEC.get(ch, -1)
        if v < 0:
            continue
        acc = (acc << 6) | v
        bits += 6
        if bits >= 8:
            bits -= 8
            out.append((acc >> bits) & 0xFF)
    return bytes(out)


def decrypt(enc):
    """Decrypt a `{"e": "..."}` protected response into JSON text."""
    data = bytearray(_decode_payload(enc))
    if len(data) < 4:
        raise ValueError("protected response too short")
    rot = (data[2] << 8 | data[3]) % 1024
    stream = KEY[64:1088]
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
    params = dict(params or {})
    # The site sorts keys and keeps brackets/spaces literal when signing.
    query = "&".join("%s=%s" % (k, v) for k, v in sorted(params.items()))
    signed = path + ("?" + query if query else "")
    url = API + urllib.parse.quote(signed, safe="/?=&[]") + "&_=" + make_token(signed)
    req = urllib.request.Request(url, headers={
        "User-Agent": UA,
        "Accept": "application/json",
        "X-Requested-With": "XMLHttpRequest",
        "Referer": BASE + "/",
    })
    with urllib.request.urlopen(req, timeout=30) as resp:
        raw = resp.read().decode("utf-8")
    obj = json.loads(raw)
    if isinstance(obj, dict) and "e" in obj and len(obj) == 1:
        obj = json.loads(decrypt(obj["e"]))
    if isinstance(obj, dict) and obj.get("status") not in (None, "ok"):
        raise RuntimeError(obj.get("message") or str(obj.get("status")))
    return obj


def html(url):
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "text/html"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read().decode("utf-8", "replace")


def parse_hid(value):
    """Accept a hid, a /title/<hid>... path, or a full comix.to URL."""
    value = (value or "").strip()
    if not value:
        return ""
    m = re.search(r"/title/([a-z0-9]+)", value, re.I)
    return m.group(1).lower() if m else value.lower()


def parse_chapter_id(value):
    m = re.search(r"/title/[^/]+/(\d+)-chapter", value or "")
    return m.group(1) if m else value


def search(query, limit=20, page=1, sort="relevance:desc"):
    obj = request_json("/manga", {
        "content_rating[0]": "safe",
        "content_rating[1]": "suggestive",
        "keyword": query,
        "limit": limit,
        "order[%s]" % sort.split(":")[0]: sort.split(":")[1],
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
    tmpdir = tempfile.mkdtemp(prefix="comix-")
    names = []
    for i, page in enumerate(pages, 1):
        src = page["url"]
        ext = os.path.splitext(urllib.parse.urlparse(src).path)[1].lower()
        if ext not in (".jpg", ".jpeg", ".png", ".webp"):
            ext = ".webp"
        name = "%04d%s" % (i, ext)
        path = os.path.join(tmpdir, name)
        # These image CDNs reject requests carrying a browser-like `Accept`
        # header; a plain request is what works.
        req = urllib.request.Request(src, headers={"User-Agent": UA})
        with urllib.request.urlopen(req, timeout=60) as resp, open(path, "wb") as fh:
            while True:
                chunk = resp.read(65536)
                if not chunk:
                    break
                fh.write(chunk)
        names.append((name, path))
        if progress:
            print("page %d/%d" % (i, len(pages)), file=sys.stderr)
    tmpcbz = out + ".part.%d" % os.getpid()
    with zipfile.ZipFile(tmpcbz, "w", zipfile.ZIP_STORED) as zf:
        for name, path in names:
            zf.write(path, name)
    os.replace(tmpcbz, out)
    for _, path in names:
        try:
            os.unlink(path)
        except OSError:
            pass
    try:
        os.rmdir(tmpdir)
    except OSError:
        pass
    return {"path": out, "cbz": out, "pages": len(pages), "chapter": num,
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
        else:
            ap.error("unknown command")
        print(json.dumps(out, ensure_ascii=False))
    except Exception as exc:
        print(json.dumps({"error": str(exc)}))
        sys.exit(1)


if __name__ == "__main__":
    main()

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import click
import httpx
import numpy as np
import pymupdf as fitz
import soundfile as sf
import xxhash

DEFAULT_FLM_URL = "http://127.0.0.1:52625/v1"
DEFAULT_FLM_MODEL = "qwen3.5:4b"

VOICE_POOLS: dict[str, dict[str, list[str]]] = {
    "pocket": {
        "female": ["alba", "fantine", "cosette", "eponine", "azelma"],
        "male": ["marius", "javert", "jean"],
        "default": ["alba"],
    },
    "kitten": {
        "female": ["Eleanor", "Martha", "Serena", "Iris", "Grace", "Edith"],
        "male": ["Otis", "Vincent", "Max", "Danny"],
        "default": ["Eleanor"],
    },
}

POCKET_CATALOG_VOICES = {
    "cosette", "marius", "javert", "alba", "jean", "anna", "vera", "fantine",
    "charles", "paul", "eponine", "azelma", "george", "mary", "jane", "michael",
    "eve", "bill_boerst", "peter_yearsley", "stuart_bell", "caro_davy",
    "giovanni", "lola", "juergen", "rafael", "daan", "estelle",
}
KITTEN_CATALOG_VOICES = {
    "Eleanor", "Martha", "Serena", "Iris", "Grace", "Edith",
    "Otis", "Vincent", "Max", "Danny",
    "Anna", "Mia", "Lukas", "Paul", "Sofia", "Elena", "Pablo", "Mateo",
    "Francesca", "Alessandro", "Giorgio", "Davide", "Juliana", "Larissa",
    "Gustavo", "Caio", "Olga", "Tatiana", "Sergei", "Alexei", "Priya",
    "Ananya", "Arjun", "Vikram", "Juliette", "Gabriel", "Nicolas",
}


def normalize_voice(engine: str, voice_id: str) -> str:
    """Return a built-in catalog voice, never a gated voice-cloning ID."""
    vid = str(voice_id or "").strip()
    if engine == "kitten":
        return vid if vid in KITTEN_CATALOG_VOICES else "Eleanor"
    return vid if vid in POCKET_CATALOG_VOICES else "alba"


SPEAKER_COLORS = ["#00afaf", "#5fd7d7", "#ffaf00", "#ff87af", "#af87ff", "#5faf5f", "#87d7ff"]
DEFAULT_QUOTE_PAIRS = [['"', '"'], ["\u201c", "\u201d"], ["\u300c", "\u300d"], ["\u300e", "\u300f"], ["\u00ab", "\u00bb"]]

SPEECH_VERBS = (
    "said|asked|replied|whispered|shouted|muttered|answered|cried|yelled|"
    "laughed|sighed|called|added|continued|explained|snapped|murmured|growled"
)
ATTRIB_AFTER_RE = re.compile(rf"^\s*(?:(?:{SPEECH_VERBS})\s+([A-Z][a-z]+)|([A-Z][a-z]+)\s+(?:{SPEECH_VERBS}))")
ATTRIB_BEFORE_RE = re.compile(rf"([A-Z][a-z]+)\s+(?:{SPEECH_VERBS})[^.!?]*[,:]\s*$")
NORM_RE = re.compile(r"[^\w]+")
SENTENCE_END_RE = re.compile(r"[.!?。！？][\"'\u201d\u300d\u300f\u00bb]?$")
PAREN_RE = re.compile(r"\s*[\(（\[][^\)）\]]*[\)）\]]")
HONORIFIC_RE = re.compile(
    r"(?:-(?:san|kun|chan|sama|senpai|sensei|dono|shi)\b|"
    r"(?:さん|くん|君|ちゃん|様|さま|先輩|せんぱい|先生|せんせい|殿))$",
    re.IGNORECASE,
)
BAD_NAME_CHARS_RE = re.compile(r"[<>\"'«»「」『』“”?!:,;/\\*`]|->|=>|\.\.")
SAFE_FILENAME_RE = re.compile(r"[^\w\s.\-]+")
NARRATOR_ALIASES = {"narrator", "unknown", "none", "n/a", "speaker unknown", "ナレーター", "語り手", "不明"}

ATTR_JSON_SCHEMA = {
    "name": "dialogue_attributions",
    "schema": {
        "type": "object",
        "properties": {
            "attributions": {
                "type": "array",
                "items": {
                    "type": "object",
                    "properties": {
                        "span_id": {"type": "integer"},
                        "speaker": {"type": "string"},
                        "gender": {"type": "string", "enum": ["male", "female", "unknown"]},
                        "delivery": {"type": "string", "enum": ["normal", "whisper", "excited"]},
                    },
                    "required": ["span_id", "speaker", "gender", "delivery"],
                    "additionalProperties": False,
                },
            }
        },
        "required": ["attributions"],
        "additionalProperties": False,
    },
}

SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS tts_cast (
  doc_hash TEXT NOT NULL, speaker TEXT NOT NULL, aliases_json TEXT DEFAULT '[]',
  voice_id TEXT NOT NULL, speed REAL DEFAULT 1.0, color_hex TEXT, locked INTEGER DEFAULT 0,
  PRIMARY KEY (doc_hash, speaker)
);
CREATE TABLE IF NOT EXISTS tts_chapters (
  doc_hash TEXT NOT NULL, chapter_idx INTEGER NOT NULL, title TEXT, start_page INTEGER,
  end_page INTEGER, audio_path TEXT NOT NULL, duration_ms INTEGER NOT NULL, engine TEXT, updated_at INTEGER,
  PRIMARY KEY (doc_hash, chapter_idx)
);
CREATE TABLE IF NOT EXISTS tts_words (
  doc_hash TEXT NOT NULL, chapter_idx INTEGER NOT NULL, seq INTEGER NOT NULL, start_ms INTEGER NOT NULL,
  end_ms INTEGER NOT NULL, page INTEGER NOT NULL, word_idx INTEGER NOT NULL, speaker TEXT NOT NULL,
  bboxes_json TEXT NOT NULL, PRIMARY KEY (doc_hash, chapter_idx, seq)
);
CREATE INDEX IF NOT EXISTS idx_tts_words_time ON tts_words(doc_hash, chapter_idx, start_ms);
CREATE INDEX IF NOT EXISTS idx_tts_words_page ON tts_words(doc_hash, page, word_idx);
"""


class CliReporter:
    STYLES = {
        "info": ("cyan", "INFO"),
        "ok": ("green", " OK "),
        "warn": ("yellow", "WARN"),
        "error": ("red", "ERR "),
        "flm": ("magenta", "FLM "),
        "tts": ("blue", "TTS "),
    }

    def __init__(self) -> None:
        self._on_bar = False
        self._tty = sys.stdout.isatty()

    def _clear(self) -> None:
        if self._on_bar:
            click.echo("\r" + " " * 96 + "\r", nl=False)
            self._on_bar = False

    def log(self, level: str, msg: str) -> None:
        self._clear()
        color, tag = self.STYLES.get(level.lower(), ("white", level.upper()[:4].ljust(4)))
        click.echo(f"  {click.style(f'[{tag}]', fg=color, bold=True)} {msg}")

    def progress(self, frac: float, stage: str) -> None:
        pct = max(0, min(100, int(frac * 100)))
        filled = int(22 * pct / 100)
        line = f"  [{'#' * filled}{'-' * (22 - filled)}] {pct:>3}%  {stage}"
        if self._tty:
            click.echo(f"\r{line:<96}", nl=False)
            self._on_bar = True
        else:
            click.echo(line)

    def finish(self, msg: str) -> None:
        self._clear()
        self.log("ok", msg)


def default_db_path() -> Path:
    if env := os.environ.get("VERSO_DB_PATH"):
        return Path(env)
    return Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share")) / "verso/verso.db"


def default_cache_root() -> Path:
    return Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache")) / "verso/tts"


def default_cache_dir(doc_hash: str) -> Path:
    return default_cache_root() / doc_hash


def compute_doc_hash(path: Path) -> str:
    return xxhash.xxh3_64_hexdigest(str(path.resolve()).encode("utf-8"))


def parse_index_spec(spec: str) -> set[int]:
    selected: set[int] = set()
    for part in spec.split(","):
        part = part.strip()
        if not part:
            continue
        if "-" in part:
            a_s, b_s = part.split("-", 1)
            a, b = int(a_s), int(b_s)
            if b < a:
                raise click.BadParameter(f"Invalid range '{part}'")
            selected.update(range(a, b + 1))
        else:
            selected.add(int(part))
    return selected


def dir_size_mb(path: Path) -> float:
    if not path.exists():
        return 0.0
    total = sum(p.stat().st_size for p in path.rglob("*") if p.is_file())
    return total / (1024 * 1024)


def find_audio_player() -> list[str] | None:
    for cmd in (["mpv"], ["pw-play"], ["ffplay", "-nodisp", "-autoexit"]):
        if shutil.which(cmd[0]):
            return cmd
    return None


def open_db(db_path: Path) -> sqlite3.Connection:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(db_path)
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("PRAGMA synchronous=NORMAL")
    conn.execute("PRAGMA busy_timeout=5000")
    conn.executescript(SCHEMA_SQL)
    conn.commit()
    return conn


def load_cast_from_db(conn: sqlite3.Connection, doc_hash: str) -> list[dict[str, Any]]:
    rows = conn.execute(
        "SELECT speaker, aliases_json, voice_id, speed, color_hex, locked FROM tts_cast WHERE doc_hash = ?",
        (doc_hash,),
    ).fetchall()
    return [
        {
            "speaker": r[0],
            "aliases": json.loads(r[1] or "[]"),
            "voice_id": r[2],
            "speed": float(r[3] or 1.0),
            "color_hex": r[4] or "#5fafff",
            "locked": bool(r[5]),
        }
        for r in rows
    ]


def save_bake_to_db(
    conn: sqlite3.Connection, doc_hash: str, chapter_idx: int, title: str,
    start_page: int, end_page: int, result_doc: dict[str, Any],
) -> None:
    with conn:
        for c in result_doc["cast"]:
            conn.execute(
                """
                INSERT INTO tts_cast (doc_hash, speaker, aliases_json, voice_id, speed, color_hex, locked)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(doc_hash, speaker) DO UPDATE SET
                  aliases_json = CASE WHEN locked = 1 THEN aliases_json ELSE excluded.aliases_json END,
                  voice_id     = CASE WHEN locked = 1 THEN voice_id     ELSE excluded.voice_id     END,
                  speed        = CASE WHEN locked = 1 THEN speed        ELSE excluded.speed        END,
                  color_hex    = CASE WHEN locked = 1 THEN color_hex    ELSE excluded.color_hex    END
                """,
                (
                    doc_hash, c["speaker"], json.dumps(c.get("aliases", [])), c["voice_id"],
                    float(c.get("speed", 1.0)), c.get("color_hex", "#5fafff"), 1 if c.get("locked") else 0,
                ),
            )
        conn.execute(
            """
            INSERT OR REPLACE INTO tts_chapters
              (doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                doc_hash, chapter_idx, title, start_page, end_page,
                result_doc["audio_path"], int(result_doc["duration_ms"]), result_doc["engine"], int(time.time()),
            ),
        )
        conn.execute("DELETE FROM tts_words WHERE doc_hash = ? AND chapter_idx = ?", (doc_hash, chapter_idx))
        conn.executemany(
            """
            INSERT INTO tts_words (doc_hash, chapter_idx, seq, start_ms, end_ms, page, word_idx, speaker, bboxes_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                (
                    doc_hash, chapter_idx, seq, int(w["start_ms"]), int(w["end_ms"]),
                    int(w["page"]), int(w["word_idx"]), w["speaker"], json.dumps(w["bboxes"]),
                )
                for seq, w in enumerate(result_doc["words"])
            ],
        )


def extract_chapters(doc: fitz.Document) -> list[dict[str, Any]]:
    total = len(doc)
    toc = doc.get_toc()
    if not toc:
        return [{"idx": 0, "title": doc.metadata.get("title") or "Full Document", "start_page": 1, "end_page": total}]
    min_lvl = min(item[0] for item in toc)
    entries = [item for item in toc if item[0] == min_lvl]
    if len(entries) == 1 and any(item[0] == min_lvl + 1 for item in toc):
        entries = [item for item in toc if item[0] == min_lvl + 1]
    chapters: list[dict[str, Any]] = []
    for i, (_lvl, raw_title, page) in enumerate(entries):
        sp = max(1, min(total, int(page)))
        if i + 1 < len(entries):
            next_p = max(sp, min(total, int(entries[i + 1][2])))
            ep = max(sp, next_p - 1) if next_p > sp else sp
        else:
            ep = total
        chapters.append({"idx": i, "title": str(raw_title).strip() or f"Chapter {i + 1}", "start_page": sp, "end_page": ep})
    return chapters


def extract_words(doc: fitz.Document, start_page: int, end_page: int) -> list[dict[str, Any]]:
    words: list[dict[str, Any]] = []
    for pno in range(start_page, end_page + 1):
        raw = doc[pno - 1].get_text("words")
        raw.sort(key=lambda r: (r[5], r[6], r[7]))
        page_idx = 0
        for x0, y0, x1, y1, text, blk, line, _wno in raw:
            bbox = [round(float(x0), 2), round(float(y0), 2), round(float(x1), 2), round(float(y1), 2)]
            if (
                words and words[-1]["page"] == pno and (words[-1]["block"], words[-1]["line"]) != (blk, line)
                and len(words[-1]["text"]) > 1 and words[-1]["text"].endswith("-") and text and text[0].islower()
            ):
                words[-1]["text"] = words[-1]["text"][:-1] + text
                words[-1]["bboxes"].append(bbox)
                continue
            words.append({"idx": page_idx, "page": pno, "block": int(blk), "line": int(line), "text": text, "bboxes": [bbox]})
            page_idx += 1
    return filter_footer_words(words)


@dataclass
class Span:
    span_id: int
    kind: str
    word_start: int
    word_end: int
    text: str
    speaker: str = "Narrator"
    delivery: str = "normal"
    paragraph_break_after: bool = False

    def to_dict(self) -> dict[str, Any]:
        return {
            "span_id": self.span_id, "kind": self.kind, "word_start": self.word_start,
            "word_end": self.word_end, "text": self.text, "speaker": self.speaker,
            "delivery": self.delivery, "paragraph_break_after": self.paragraph_break_after,
        }

    @classmethod
    def from_dict(cls, d: dict[str, Any]) -> Span:
        return cls(
            span_id=int(d["span_id"]), kind=str(d["kind"]),
            word_start=int(d["word_start"]), word_end=int(d["word_end"]),
            text=str(d["text"]), speaker=str(d.get("speaker", "Narrator")),
            delivery=str(d.get("delivery", "normal")),
            paragraph_break_after=bool(d.get("paragraph_break_after", False)),
        )


def segment_words(words: list[dict[str, Any]], quote_pairs: list[list[str]]) -> list[Span]:
    open_to_close = {p[0]: p[1] for p in quote_pairs if len(p) == 2}
    spans: list[Span] = []
    in_quote_close: str | None = None
    cur_kind, cur_start, cur_tokens = "narration", 0, []

    def flush(end_idx: int, para_break: bool = False) -> None:
        nonlocal cur_start, cur_tokens
        if cur_tokens:
            spans.append(Span(len(spans), cur_kind, cur_start, end_idx, " ".join(cur_tokens), paragraph_break_after=para_break))
            cur_tokens = []
        cur_start = end_idx

    prev_block: tuple[int, int] | None = None
    for i, w in enumerate(words):
        txt: str = w.get("text", "")
        if not txt:
            continue
        blk = (int(w.get("page", 1)), int(w.get("block", 0)))
        if prev_block is not None and blk != prev_block and cur_tokens:
            flush(i, para_break=True)
            in_quote_close, cur_kind = None, "narration"
        prev_block = blk

        if in_quote_close is None and txt[0] in open_to_close:
            if cur_tokens:
                flush(i)
            in_quote_close, cur_kind = open_to_close[txt[0]], "dialogue"
            cur_tokens.append(txt)
            if len(txt) > 1 and (txt.endswith(in_quote_close) or in_quote_close in txt[1:]):
                flush(i + 1)
                in_quote_close, cur_kind = None, "narration"
        elif in_quote_close is not None:
            cur_tokens.append(txt)
            if in_quote_close in txt:
                flush(i + 1)
                in_quote_close, cur_kind = None, "narration"
        else:
            cur_tokens.append(txt)

    if cur_tokens:
        flush(len(words))
    return spans


def sanitize_speaker(raw: str, known: dict[str, dict[str, Any]]) -> str | None:
    s = PAREN_RE.sub("", str(raw)).strip()
    s = s.strip("\"'`*_ \t\r\n")
    s = HONORIFIC_RE.sub("", s).strip()
    if not s:
        return None
    if s.lower() in NARRATOR_ALIASES:
        return "Narrator"
    if len(s) > 30 or len(s.split()) > 3 or BAD_NAME_CHARS_RE.search(s):
        return None

    low = s.lower()
    tokens = low.split()
    known_names = [k for k in known if k != "Narrator"]

    for k in known_names:
        if k.lower() == low:
            return k
    if len(tokens) == 2:
        tset = set(tokens)
        for k in known_names:
            kt = k.lower().split()
            if len(kt) == 2 and set(kt) == tset:
                return k
    if len(tokens) == 1 and len(low) >= 2:
        matches = [k for k in known_names if low in k.lower().split() or (low in k.lower() and not k.isascii())]
        if len(matches) == 1:
            return matches[0]
    if len(tokens) == 2:
        matches = [k for k in known_names if len(k.split()) == 1 and k.lower() in tokens]
        if len(matches) == 1:
            return matches[0]
    return s


SPEAKER_STOPWORDS = {"if", "we", "she", "he", "it", "they", "that", "this", "but", "and", "then", "there", "what", "why", "how", "my", "your"}

FOOTER_RE = re.compile(r"(?:mp4directs|goldenagato|page\s+\d+|\bscanlator\b|\btranslation\b)", re.I)
NAME_STOPWORDS = {"the", "this", "that", "but", "and", "if", "we", "she", "he", "it", "page",
                  "first", "phone", "call", "spring", "vacation", "goldenagato", "mp4directs", "ss"}


def is_footer_line(text: str) -> bool:
    t = text.strip()
    if not t:
        return True
    if FOOTER_RE.search(t):
        return True
    if re.fullmatch(r"[\d\s\-–—._|]+", t):
        return True
    return False


def filter_footer_words(words: list[dict[str, Any]]) -> list[dict[str, Any]]:
    grouped: dict[tuple[int, int, int], list[dict[str, Any]]] = {}
    for w in words:
        key = (int(w.get("page", 1)), int(w.get("block", 0)), int(w.get("line", 0)))
        grouped.setdefault(key, []).append(w)
    drop: set[int] = set()
    for group in grouped.values():
        line = " ".join(str(w.get("text", "")) for w in group)
        if is_footer_line(line):
            drop.update(id(w) for w in group)
    return [w for w in words if id(w) not in drop]


def infer_speaker_names(words: list[dict[str, Any]]) -> list[str]:
    text = " ".join(str(w.get("text", "")) for w in words[:160])
    m = re.search(r"\b([A-Z][a-z]+)\s+([A-Z][a-z]+)\s+SS\b", text)
    first = m.group(2) if m else None
    full_text = " ".join(str(w.get("text", "")) for w in words)
    pair_counts: Counter[str] = Counter()
    for a, b in re.findall(r"\b([A-Z][a-z]+)\s+([A-Z][a-z]+)\b", text):
        if a.lower() in NAME_STOPWORDS or b.lower() in NAME_STOPWORDS:
            continue
        if first and b == first:
            continue
        pair_counts[b] += 1
    standalone: Counter[str] = Counter(
        w["text"] for w in words
        if re.fullmatch(r"[A-Z][a-z]+", str(w.get("text", "")))
        and str(w.get("text", "")).lower() not in NAME_STOPWORDS
        and (not first or w["text"] != first)
    )
    chan_counts: Counter[str] = Counter(
        m.group(1) for m in re.finditer(r"\b([A-Z][a-z]+)-chan\b", full_text)
        if (not first or m.group(1) != first)
    )
    candidates = set(pair_counts) | {n for n, c in standalone.items() if c > 1} | set(chan_counts)
    if candidates:
        second = max(candidates, key=lambda n: standalone.get(n, 0) * 2 + pair_counts.get(n, 0) + chan_counts.get(n, 0) * 3)
    else:
        second = "She"
    return [first or "I", second]


def heuristic_attribute(spans: list[Span], speaker_names: list[str] | None = None) -> dict[str, dict[str, Any]]:
    recent: list[str] = []
    discovered: dict[str, dict[str, Any]] = {}
    named = [str(n).strip() for n in (speaker_names or []) if str(n).strip()]
    first, second = (named[0], named[1]) if len(named) >= 2 else (None, None)
    prev: str | None = None
    next_is_second = True

    for idx, sp in enumerate(spans):
        if sp.kind != "dialogue":
            continue
        speaker: str | None = None
        after = spans[idx + 1].text if idx + 1 < len(spans) and spans[idx + 1].kind == "narration" else ""
        before = spans[idx - 1].text if idx > 0 and spans[idx - 1].kind == "narration" else ""

        if first and second:
            # Direct address in the line identifies the *other* speaker.
            if re.search(rf"\b{re.escape(second)}\b", sp.text, re.I):
                speaker = first
            elif re.search(rf"\b{re.escape(first)}\b", sp.text, re.I):
                speaker = second
            # Narration before the line is the reliable attribution cue.
            elif re.search(r"\b(?:she|her)\b", before, re.I):
                speaker = second
            elif re.search(r"\b(?:I|my|me)\b", before, re.I):
                speaker = first
            else:
                # Phone-call style dialogue: alternate turns, starting with the other speaker.
                speaker = second if next_is_second else first
                next_is_second = not next_is_second
        else:
            if after:
                if m := ATTRIB_AFTER_RE.search(after):
                    cand = m.group(1) or m.group(2)
                    if cand and cand.lower() not in SPEAKER_STOPWORDS:
                        speaker = cand
            if not speaker and before:
                if m := ATTRIB_BEFORE_RE.search(before):
                    cand = m.group(1)
                    if cand and cand.lower() not in SPEAKER_STOPWORDS:
                        speaker = cand
            if not speaker and len(recent) >= 2:
                speaker = recent[-2]
            elif not speaker and len(recent) == 1:
                speaker = recent[-1]

        sp.speaker = speaker or "Narrator"
        if sp.speaker != "Narrator":
            discovered.setdefault(sp.speaker, {"name": sp.speaker, "gender": "unknown", "aliases": []})
            prev = sp.speaker
            if not recent or recent[-1] != sp.speaker:
                recent = (recent + [sp.speaker])[-4:]
    return discovered


def parse_json_attributions(raw: str) -> list[tuple[int, str, str, str]]:
    cleaned = re.sub(r"<think>.*?</think>", "", raw, flags=re.S).strip()
    cleaned = re.sub(r"^```(?:json)?\s*|\s*```$", "", cleaned, flags=re.S).strip()
    start, end = cleaned.find("{"), cleaned.rfind("}")
    if start == -1 or end <= start:
        return []
    data = json.loads(cleaned[start : end + 1])
    out: list[tuple[int, str, str, str]] = []
    for item in data.get("attributions", []):
        digits = re.sub(r"[^0-9]", "", str(item.get("span_id", -1)))
        if not digits:
            continue
        spk = str(item.get("speaker", "")).strip()
        gender = str(item.get("gender", "unknown")).lower()
        delivery = str(item.get("delivery", "normal")).lower()
        gender = gender if gender in ("male", "female", "unknown") else "unknown"
        delivery = delivery if delivery in ("normal", "whisper", "excited") else "normal"
        out.append((int(digits), spk, gender, delivery))
    return out


def llm_attribute(
    spans: list[Span], existing_cast: dict[str, dict[str, Any]],
    endpoint: str, model: str, log_fn: Any, *,
    book_title: str = "", chapter_title: str = "", strict: bool = False,
) -> dict[str, dict[str, Any]]:
    url = endpoint.rstrip("/") + "/chat/completions"
    base = endpoint.rstrip("/").removesuffix("/v1")
    model = model.strip() or DEFAULT_FLM_MODEL
    discovered: dict[str, dict[str, Any]] = {}

    dialogue_count = sum(1 for s in spans if s.kind == "dialogue")
    if dialogue_count == 0:
        log_fn("warn", "0 dialogue spans detected -- verify quote characters in this book")
        return discovered

    win = 24
    active_windows = [
        (s, min(len(spans), s + win))
        for s in range(0, len(spans), win)
        if any(x.kind == "dialogue" for x in spans[s : s + win])
    ]

    client = httpx.Client(timeout=None)
    use_schema = True
    try:
        loaded_note = ""
        try:
            ps = client.get(f"{base}/api/ps", timeout=5.0)
            if ps.is_success:
                loaded = [x for m in ps.json().get("models", []) if (x := m.get("name") or m.get("model", ""))]
                if loaded:
                    loaded_note = f" (currently loaded: {', '.join(loaded)})"
        except Exception:
            pass

        log_fn("flm", f"Model: {model} @ {endpoint}{loaded_note}")
        log_fn("flm", f"Attributing {dialogue_count} dialogue spans across {len(active_windows)} chunks (think=false, json_schema)")

        attributed_count, failed_chunks, rejected_names = 0, 0, 0
        system_msg = (
            "You tag speakers in Japanese light novels and web novels (English translation or Japanese).\n"
            "Dialogue is inside «», “”, 「」, 『』 or straight quotes; N lines are narration. These books are almost always "
            "told in FIRST PERSON by a POV protagonist, and most dialogues have NO named tag — they rely on pronouns, "
            "scene participants, and turn-taking. Apply these rules in STRICT priority order:\n"
            "1. SPEECH TAGS WIN. Check the narration immediately AFTER each dialogue, then before it, for a speech verb: "
            "'I said/asked/replied/answered/told him/continued/added', 'she said/asked/replied', 'he said/asked', "
            "'said Chabashira', 'Chabashira asked', '彼女は言った', '俺は言った', '～とXは言った'. "
            "A tag with 'I/my/me/私/俺/僕' names the POV protagonist; 'she/her/彼女' names the woman IN THIS SCENE; "
            "'he/him/彼' names the man IN THIS SCENE; a proper name names that character.\n"
            "2. PRONOUNS RESOLVE TO THE SCENE, NOT TO THE WHOLE CAST. Build a local scene cast from the excerpt: the "
            "POV ('I') plus everyone actually mentioned nearby. 'she' is the woman present here, never an arbitrary "
            "female name from Known characters. In a two-person scene, every 'she'/'he' is the one other participant.\n"
            "3. DIRECT ADDRESS IS THE ADDRESSEE, NEVER THE SPEAKER. «Kei, are you okay?» is spoken TO Kei. In a "
            "two-person scene between the POV and Kei, that line is spoken BY the POV. If a line addresses the POV by "
            "name ('Kiyotaka'), the other participant is speaking.\n"
            "4. TURN-TAKING: in a two-person exchange, consecutive dialogues normally alternate between the two "
            "participants. Use alternation to fill gaps with no tag, but an explicit tag always overrides it.\n"
            "5. FIRST PERSON INSIDE a quote ('I', 'my', 'me') usually means the POV protagonist speaks. A line narrated "
            "as 'I thought' is an unspoken thought, not speech.\n"
            "6. A story title like 'X SS – ...' names the POV protagonist X. Preserve exact canonical names already in "
            "Known characters, including forms like 'X-POV-protagonist'.\n"
            "7. NEVER assign a character absent from this scene. Do not pull in a character merely because they appear "
            "in the cast or in another chapter.\n"
            "8. Strip honorifics (-chan, -kun, -san, -sama, -senpai, ちゃん, くん, さん); they are not part of a name.\n"
            "9. 'Narrator' is ONLY for non-spoken quotes, titles, signs, or unspoken thoughts. NEVER tag a spoken dialogue as Narrator.\n"
            "10. Return ONLY canonical names, one per span_id, with no explanations.\n"
            "Worked examples from this corpus:\n"
            "  [N] Immediately after receiving the call, I clumsily replied after a short pause. / [D] «…Ya-hoo!» -> POV protagonist.\n"
            "  [D] «Are you even listening to me?» / [N] She noticed my lack of adequate replies and asked about it. -> the woman in the scene.\n"
            "  [D] «Maybe you should end it after all, Kei.» -> POV protagonist (Kei is addressed, not speaking).\n"
            "  [D] «That's right. Won't you fulfill this cute wish from your girlfriend?» / [N] She said impishly... -> the woman in the scene.\n"
            f"Allowed speaker names for this book (use these exact strings only): {', '.join(['Narrator'] + [k for k in existing_cast if k != 'Narrator'])}."
        )
        title_ctx = f"Book: {book_title or 'unknown'} | Chapter: {chapter_title or 'unknown'}\n" if (book_title or chapter_title) else ""

        for w_idx, (start, end) in enumerate(active_windows, 1):
            by_id = {s.span_id: s for s in spans[start:end] if s.kind == "dialogue"}
            target_ids = list(by_id.keys())
            chunk = spans[max(0, start - 6) : min(len(spans), end + 2)]
            merged = {**existing_cast, **discovered}
            cast_str = ", ".join(f"{k} ({v.get('gender', 'unknown')})" for k, v in merged.items() if k != "Narrator") or "none yet"
            numbered = "\n".join(f"[{'D' if s.kind == 'dialogue' else 'N'}{s.span_id}] {s.text}" for s in chunk)
            pos = {s.span_id: i for i, s in enumerate(spans)}
            evidence = []
            for sid in target_ids:
                idx = pos.get(sid, -1)
                prev_s = spans[idx - 1] if idx > 0 else None
                next_s = spans[idx + 1] if 0 <= idx < len(spans) - 1 else None
                evidence.append(f"TARGET D{sid}: {by_id[sid].text}")
                if prev_s:
                    evidence.append(f"  PREV [{'D' if prev_s.kind == 'dialogue' else 'N'}{prev_s.span_id}] {prev_s.text}")
                if next_s:
                    evidence.append(f"  NEXT [{'D' if next_s.kind == 'dialogue' else 'N'}{next_s.span_id}] {next_s.text}")
            user_msg = (
                f"{title_ctx}Known characters: {cast_str}\n"
                f"Target dialogue span_ids: {target_ids}\n"
                "Identify the local scene participants first. Use speech tags in PREV/NEXT narration, then pronoun "
                "resolution to those participants, then turn-taking. Direct address names the listener.\n\n"
                f"{numbered}\n\nEVIDENCE FOR TARGETS:\n" + "\n".join(evidence)
            )

            log_fn("flm", f"Chunk {w_idx}/{len(active_windows)} ({len(target_ids)} dialogue spans)...")
            parsed: list[tuple[int, str, str, str]] = []
            last_err, fatal_conn = "", False
            t_req = time.perf_counter()

            for attempt in range(8):
                payload: dict[str, Any] = {
                    "model": model, "think": False, "max_tokens": 1024,
                    "temperature": 0.1 if attempt == 0 else 0.25,
                    "messages": [{"role": "system", "content": system_msg}, {"role": "user", "content": user_msg}],
                }
                if use_schema:
                    payload["response_format"] = {"type": "json_schema", "json_schema": ATTR_JSON_SCHEMA}

                try:
                    resp = client.post(
                        url,
                        headers={"Authorization": "Bearer flm", "Content-Type": "application/json"},
                        json=payload,
                    )
                    if resp.status_code in (400, 422) and use_schema:
                        use_schema = False
                        log_fn("warn", "Server rejected json_schema; retrying unconstrained JSON")
                        continue
                    resp.raise_for_status()
                    content = resp.json()["choices"][0]["message"]["content"]
                    parsed = parse_json_attributions(content)
                    if parsed:
                        dt = time.perf_counter() - t_req
                        log_fn("flm", f"Chunk {w_idx}/{len(active_windows)} -> {len(parsed)}/{len(target_ids)} matched in {dt:.1f}s")
                        break
                    last_err = f"unparseable output: {content[:140]!r}"
                except httpx.ConnectError as exc:
                    last_err, fatal_conn = f"ConnectError: {exc}", True
                    break
                except httpx.ReadTimeout as exc:
                    last_err = f"ReadTimeout: {exc}"
                    log_fn("warn", f"Chunk {w_idx} timed out (attempt {attempt + 1}/8); retrying LLM")
                    continue
                except httpx.HTTPStatusError as exc:
                    last_err = f"HTTP {exc.response.status_code}: {exc.response.text[:200].replace(chr(10), ' ')}"
                except Exception as exc:
                    last_err = f"{type(exc).__name__}: {exc}"

            if fatal_conn:
                raise RuntimeError(f"Cannot reach FastFlowLM at {endpoint} ({last_err})")

            if not parsed:
                failed_chunks += 1
                raise RuntimeError(f"FastFlowLM failed on chunk {w_idx}/{len(active_windows)} ({last_err})")

            for sid, raw_spk, gender, delivery in parsed:
                if sid not in by_id:
                    continue
                spk = sanitize_speaker(raw_spk, {**existing_cast, **discovered})
                if not spk:
                    rejected_names += 1
                    continue
                by_id[sid].speaker = spk
                by_id[sid].delivery = delivery
                attributed_count += 1
                if spk != "Narrator" and spk not in existing_cast:
                    entry = discovered.setdefault(spk, {"name": spk, "gender": gender, "aliases": []})
                    if entry["gender"] == "unknown" and gender != "unknown":
                        entry["gender"] = gender

        notes: list[str] = []
        if failed_chunks:
            notes.append(f"{failed_chunks} chunk fallback")
        if rejected_names:
            notes.append(f"{rejected_names} invalid name(s) filtered")
        suffix = f" ({', '.join(notes)})" if notes else ""
        log_fn("ok", f"FLM attributed {attributed_count}/{dialogue_count} dialogue spans; {len(discovered)} new character(s){suffix}")
    finally:
        client.close()
    return discovered


def decision_verify_spans(
    spans: list[Span], existing_cast: dict[str, dict[str, Any]], discovered: dict[str, dict[str, Any]],
    endpoint: str, model: str, log_fn: Any,
) -> int:
    """Second pass: ask an FLM decision model to confirm each dialogue speaker."""
    if not model:
        return 0
    candidates = sorted({"Narrator"} | {k for k in existing_cast if k != "Narrator"}
                        | {k for k in discovered if k != "Narrator"})
    if len(candidates) < 2:
        return 0

    url = endpoint.rstrip("/") + "/systemone"
    client = httpx.Client(timeout=None)
    changed = 0
    evaluated = 0
    for i, sp in enumerate(spans):
        if sp.kind != "dialogue" or sp.speaker != "Narrator":
            continue
        evaluated += 1
        prev_s = spans[i - 1] if i > 0 else None
        next_s = spans[i + 1] if i + 1 < len(spans) else None
        state = (
            f"Dialogue span D{sp.span_id}: {sp.text}\n"
            f"Previous narration: {prev_s.text if prev_s else '(none)'}\n"
            f"Next narration: {next_s.text if next_s else '(none)'}\n"
            f"Current speaker guess: {sp.speaker}"
        )
        payload = {
            "model": model,
            "state": state,
            "questions": {
                "speaker": {
                    "type": "choice",
                    "instructions": "Who speaks this dialogue line? Use narration tags before pronouns.",
                    "criteria": {c: c for c in candidates},
                }
            },
        }
        try:
            resp = client.post(
                url,
                headers={"Authorization": "Bearer flm", "Content-Type": "application/json"},
                json=payload,
            )
            resp.raise_for_status()
            body = resp.json()
        except Exception as exc:
            raise RuntimeError(f"Decision model {model} failed on D{sp.span_id}: {exc}") from exc

        ans = body
        for key in ("answers", "questions"):
            group = body.get(key)
            if isinstance(group, dict) and isinstance(group.get("speaker"), dict):
                ans = group["speaker"]
                break
        choice = ans.get("choice") if isinstance(ans, dict) else None
        confidence = ans.get("confidence") if isinstance(ans, dict) else None
        log_fn("flm", f"  D{sp.span_id}: d3 -> {choice} (confidence={confidence})")
        if isinstance(choice, str) and choice in candidates and choice != sp.speaker:
            sp.speaker = choice
            changed += 1
            discovered.setdefault(choice, {"name": choice, "gender": "unknown", "aliases": []})

    log_fn("flm", f"Decision pass ({model}) corrected {changed}/{evaluated} uncertain dialogue span(s)")
    return changed


def assign_voices(
    doc_hash: str, engine: str, existing_cast: dict[str, dict[str, Any]],
    discovered: dict[str, dict[str, Any]], narrator_voice: str,
) -> dict[str, dict[str, Any]]:
    pools = VOICE_POOLS.get(engine, VOICE_POOLS["pocket"])
    cast = {k: dict(v) for k, v in existing_cast.items()}
    if "Narrator" not in cast:
        cast["Narrator"] = {
            "speaker": "Narrator", "aliases": [], "voice_id": narrator_voice or pools["default"][0],
            "speed": 1.0, "color_hex": "#5fafff", "locked": False, "gender": "unknown",
        }
    used = {v["voice_id"] for v in cast.values()}
    for name, meta in discovered.items():
        if name in cast:
            continue
        digest = int(hashlib.sha256(f"{doc_hash}:{name}".encode()).hexdigest()[:8], 16)
        gender = str(meta.get("gender", "unknown")).lower()
        pool = pools["female"] if gender == "female" else pools["male"] if gender == "male" else (pools["female"] + pools["male"])
        candidates = [v for v in pool if v not in used] or pool
        voice_id = candidates[digest % len(candidates)]
        used.add(voice_id)
        cast[name] = {
            "speaker": name, "aliases": meta.get("aliases", []), "voice_id": voice_id,
            "speed": 1.0, "color_hex": SPEAKER_COLORS[digest % len(SPEAKER_COLORS)], "locked": False, "gender": gender,
        }
    return cast


def normalize_token(s: str) -> str:
    return NORM_RE.sub("", s.lower())


def split_sentence_slices(words: list[dict[str, Any]], start: int, end: int) -> list[tuple[int, int]]:
    slices: list[tuple[int, int]] = []
    cur = start
    for i in range(start, end):
        if SENTENCE_END_RE.search(words[i].get("text", "")) or (i - cur >= 28):
            slices.append((cur, i + 1))
            cur = i + 1
    if cur < end:
        slices.append((cur, end))
    return slices


def estimate_word_timings(
    doc_words: list[dict[str, Any]], start_idx: int, end_idx: int, offset_sec: float, dur_sec: float, speaker: str
) -> list[dict[str, Any]]:
    weights: list[float] = []
    for i in range(start_idx, end_idx):
        txt = doc_words[i].get("text", "")
        w = float(max(1, len(normalize_token(txt))))
        w += 3.5 if txt.endswith((".", "!", "?", "。", "！", "？")) else 1.8 if txt.endswith((",", ";", ":", "、")) else 0.0
        weights.append(w)
    total_w = sum(weights) or 1.0
    t, out = offset_sec, []
    for k, i in enumerate(range(start_idx, end_idx)):
        dt = dur_sec * (weights[k] / total_w)
        w = doc_words[i]
        out.append({"start_ms": round(t * 1000), "end_ms": round((t + dt) * 1000), "page": int(w["page"]), "word_idx": int(w["idx"]), "speaker": speaker, "bboxes": w["bboxes"]})
        t += dt
    return out


def align_native_timestamps(
    tts_words: list[tuple[str, int, int]], doc_words: list[dict[str, Any]], start_idx: int, end_idx: int, speaker: str
) -> list[dict[str, Any]]:
    aligned: list[dict[str, Any]] = []
    if not tts_words or start_idx >= end_idx:
        return aligned
    cursor = start_idx
    for tok_text, start_ms, end_ms in tts_words:
        ntok, matched = normalize_token(tok_text), cursor
        if ntok:
            for j in range(cursor, min(end_idx, cursor + 5)):
                ndoc = normalize_token(doc_words[j].get("text", ""))
                if ndoc and (ndoc == ntok or ndoc.startswith(ntok) or ntok.startswith(ndoc)):
                    matched, cursor = j, min(end_idx - 1, j + 1)
                    break
        w = doc_words[min(matched, end_idx - 1)]
        aligned.append({"start_ms": start_ms, "end_ms": end_ms, "page": int(w["page"]), "word_idx": int(w["idx"]), "speaker": speaker, "bboxes": w["bboxes"]})
    return aligned


class PocketSynthesizer:
    def __init__(self, model_variant: str = "") -> None:
        self._has_timestamps = False
        self.variant = model_variant or "default"
        try:
            from pocket_tts_timestamped import TTSModel  # type: ignore
            self._has_timestamps = True
        except ImportError:
            from pocket_tts import TTSModel  # type: ignore
        self.model = TTSModel.load_model(model_variant) if model_variant else TTSModel.load_model()
        self.sample_rate = int(getattr(self.model, "sample_rate", 24_000))
        self._voice_cache: dict[str, Any] = {}

    def describe(self) -> str:
        mode = "native-timestamps" if self._has_timestamps else "sentence-proportional"
        return f"pocket-tts (variant={self.variant}, {self.sample_rate}Hz, {mode})"

    def _voice_state(self, voice_id: str) -> Any:
        voice_id = normalize_voice("pocket", voice_id)
        if voice_id not in self._voice_cache:
            self._voice_cache[voice_id] = self.model.get_state_for_audio_prompt(voice_id)
        return self._voice_cache[voice_id]

    def synthesize(self, text: str, voice_id: str, speed: float, delivery: str) -> tuple[np.ndarray, list[tuple[str, int, int]] | None]:
        vs = self._voice_state(voice_id)
        if self._has_timestamps and hasattr(self.model, "generate_audio_with_timestamps"):
            res = self.model.generate_audio_with_timestamps(vs, text)
            arr = res.audio.detach().cpu().numpy() if hasattr(res.audio, "detach") else np.asarray(res.audio, dtype=np.float32)
            ts = [(str(w.word), round(float(w.start) * 1000), round(float(w.end) * 1000)) for w in getattr(res, "timestamps", [])]
            return arr.astype(np.float32).reshape(-1), ts
        audio = self.model.generate_audio(vs, text)
        arr = audio.detach().cpu().numpy() if hasattr(audio, "detach") else np.asarray(audio, dtype=np.float32)
        return arr.astype(np.float32).reshape(-1), None


class KittenSynthesizer:
    def __init__(self, model_id: str = "KittenML/kitten-tts-2-nano") -> None:
        from kittenml import KittenTTS  # type: ignore
        self.model_id = model_id or "KittenML/kitten-tts-2-nano"
        self.is_expressive = self.model_id.rstrip("/").endswith("kitten-tts-2")
        self.model = KittenTTS(self.model_id)
        self.sample_rate = int(getattr(self.model, "sample_rate", 24_000))

    def describe(self) -> str:
        return f"kittenml (model={self.model_id}, {self.sample_rate}Hz, sentence-proportional)"

    def synthesize(self, text: str, voice_id: str, speed: float, delivery: str) -> tuple[np.ndarray, list[tuple[str, int, int]] | None]:
        voice_id = normalize_voice("kitten", voice_id)
        prompt = f"[{delivery}] {text}" if (self.is_expressive and delivery in ("whisper", "excited")) else text
        kwargs: dict[str, Any] = {"voice": voice_id}
        if not self.is_expressive:
            kwargs["speed"] = speed
        audio = self.model.generate(prompt, **kwargs)
        arr = audio.detach().cpu().numpy() if hasattr(audio, "detach") else np.asarray(audio, dtype=np.float32)
        return arr.astype(np.float32).reshape(-1), None


def span_cache_key(engine: str, model_id: str, voice_id: str, speed: float, delivery: str, text: str) -> str:
    raw = f"{engine}|{model_id}|{voice_id}|{speed:.3f}|{delivery}|{text}"
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()[:20]


def bake_manifest(
    manifest: dict[str, Any], output_dir: Path, *,
    synth: Any = None, progress_fn: Any = None, log_fn: Any = None,
    dry_run: bool = False, strict_llm: bool = False,
    reuse_spans: bool = False, use_span_cache: bool = True,
    speaker_names: list[str] | None = None,
    decision_model: str = "", decision_endpoint: str = "",
) -> tuple[dict[str, Any], Any]:
    progress = progress_fn or (lambda f, s: None)
    log = log_fn or (lambda l, m: None)
    doc_hash, chapter_idx = str(manifest["doc_hash"]), int(manifest["chapter_idx"])
    words: list[dict[str, Any]] = filter_footer_words(manifest.get("words", []))
    cfg: dict[str, Any] = manifest.get("config", {})

    engine = str(cfg.get("engine", "pocket")).lower()
    model_id = str(cfg.get("model", ""))
    quote_pairs = cfg.get("quote_pairs", DEFAULT_QUOTE_PAIRS)
    attr_mode = str(cfg.get("attribution_mode", "llm"))
    flm_url = str(cfg.get("llm_endpoint") or DEFAULT_FLM_URL)
    flm_model = str(cfg.get("llm_model") or DEFAULT_FLM_MODEL)
    narrator_voice = str(cfg.get("narrator_voice", ""))
    pause_dlg_ms, pause_para_ms = int(cfg.get("pause_dialogue_ms", 180)), int(cfg.get("pause_paragraph_ms", 350))
    book_title = str(manifest.get("book_title", ""))
    chapter_title = str(manifest.get("chapter_title", ""))

    existing_cast = {
        c["speaker"]: c
        for c in manifest.get("cast", [])
        if c["speaker"] == "Narrator" or sanitize_speaker(c["speaker"], {}) is not None
    }

    spans_path = output_dir / f"ch_{chapter_idx}.spans.json"
    spans: list[Span] | None = None
    discovered: dict[str, dict[str, Any]] = {}

    if reuse_spans and spans_path.exists():
        saved = json.loads(spans_path.read_text(encoding="utf-8"))
        if saved.get("words") and not words:
            words = saved["words"]
        if saved.get("spans") and len(saved.get("words", [])) == len(words):
            spans = [Span.from_dict(s) for s in saved["spans"]]
            for s in spans:
                if s.speaker != "Narrator" and s.speaker not in existing_cast:
                    discovered.setdefault(s.speaker, {"name": s.speaker, "gender": "unknown", "aliases": []})
            log("info", f"Reused {len(spans)} attributed spans from {spans_path.name} (FLM skipped)")

    if spans is None:
        progress(0.05, "segmenting")
        spans = segment_words(words, quote_pairs)
        dlg_spans = [s for s in spans if s.kind == "dialogue"]
        log("info", f"Segmented {len(words)} words -> {len(spans)} spans ({len(dlg_spans)} dialogue, {len(spans) - len(dlg_spans)} narration)")

        progress(0.12, f"attributing ({attr_mode})")
        if attr_mode == "llm":
            discovered = llm_attribute(
                spans, existing_cast, flm_url, flm_model, log,
                book_title=book_title, chapter_title=chapter_title, strict=strict_llm,
            )
        elif attr_mode == "heuristic":
            inferred = list(speaker_names or cfg.get("speaker_names") or [])
            if len(inferred) < 2:
                inferred = infer_speaker_names(words)
            log("info", f"Attribution mode: heuristic, speakers={inferred[0]}/{inferred[1]} (LLM skipped)")
            discovered = heuristic_attribute(spans, inferred)
        else:
            log("info", "Attribution mode: narrator-only (single voice)")
            discovered = {}
    else:
        dlg_spans = [s for s in spans if s.kind == "dialogue"]

    if attr_mode == "llm" and decision_model:
        decision_verify_spans(spans, existing_cast, discovered,
                              decision_endpoint or flm_url, decision_model, log)

    cast = assign_voices(doc_hash, engine, existing_cast, discovered, narrator_voice)
    for entry in cast.values():
        entry["voice_id"] = normalize_voice(engine, entry.get("voice_id", ""))
    counts = Counter(s.speaker for s in spans)
    log("info", "Voice cast: " + ", ".join(f"{spk}->{cast.get(spk, cast['Narrator'])['voice_id']} ({cnt})" for spk, cnt in counts.most_common()))

    if dry_run:
        samples = [
            {"span_id": s.span_id, "speaker": s.speaker, "voice": cast.get(s.speaker, cast["Narrator"])["voice_id"], "text": s.text[:100]}
            for s in dlg_spans[:15]
        ]
        return {"doc_hash": doc_hash, "chapter_idx": chapter_idx, "audio_path": "", "duration_ms": 0, "engine": engine, "cast": list(cast.values()), "words": [], "samples": samples}, synth

    output_dir.mkdir(parents=True, exist_ok=True)
    spans_path.write_text(
        json.dumps({"doc_hash": doc_hash, "chapter_idx": chapter_idx, "words": words, "spans": [s.to_dict() for s in spans]}, ensure_ascii=False),
        encoding="utf-8",
    )

    span_cache_dir = output_dir / "span_cache"
    if use_span_cache:
        span_cache_dir.mkdir(parents=True, exist_ok=True)

    sr = synth.sample_rate if synth is not None else 24_000
    pcm_chunks: list[np.ndarray] = []
    aligned_words: list[dict[str, Any]] = []
    total_samples = 0
    cache_hits, synth_calls = 0, 0

    for i, sp in enumerate(spans):
        ventry = cast.get(sp.speaker, cast["Narrator"])
        vid, vspeed = ventry["voice_id"], float(ventry.get("speed", 1.0))
        for s_start, s_end in split_sentence_slices(words, sp.word_start, sp.word_end):
            sent_text = " ".join(words[k].get("text", "") for k in range(s_start, s_end)).strip()
            if not sent_text:
                continue

            audio_arr: np.ndarray | None = None
            native_ts: list[tuple[str, int, int]] | None = None
            ckey = span_cache_key(engine, model_id, vid, vspeed, sp.delivery, sent_text)
            c_flac = span_cache_dir / f"{ckey}.flac"
            c_ts = span_cache_dir / f"{ckey}.ts.json"

            if use_span_cache and c_flac.exists():
                try:
                    cached_arr, cached_sr = sf.read(c_flac, dtype="float32")
                    if synth is None or cached_sr == synth.sample_rate:
                        sr = int(cached_sr)
                        audio_arr = np.asarray(cached_arr, dtype=np.float32).reshape(-1)
                        if c_ts.exists():
                            native_ts = [tuple(x) for x in json.loads(c_ts.read_text(encoding="utf-8"))]  # type: ignore[misc]
                        cache_hits += 1
                except Exception:
                    audio_arr = None

            if audio_arr is None:
                if synth is None:
                    progress(0.20, f"loading {engine}")
                    synth = KittenSynthesizer(model_id) if engine == "kitten" else PocketSynthesizer(model_id)
                    sr = synth.sample_rate
                    log("tts", f"Loaded {synth.describe()}")
                elif synth_calls == 0:
                    log("tts", f"Reusing {synth.describe()}")
                audio_arr, native_ts = synth.synthesize(sent_text, vid, vspeed, sp.delivery)
                synth_calls += 1
                if use_span_cache:
                    sf.write(c_flac, audio_arr, sr, format="FLAC", subtype="PCM_16")
                    if native_ts is not None:
                        c_ts.write_text(json.dumps(native_ts, ensure_ascii=False), encoding="utf-8")

            offset_sec, dur_sec = total_samples / sr, len(audio_arr) / sr
            if native_ts:
                base_ms = round(offset_sec * 1000)
                shifted = [(w, base_ms + st, base_ms + et) for w, st, et in native_ts]
                aligned_words.extend(align_native_timestamps(shifted, words, s_start, s_end, sp.speaker))
            else:
                aligned_words.extend(estimate_word_timings(words, s_start, s_end, offset_sec, dur_sec, sp.speaker))
            pcm_chunks.append(audio_arr)
            total_samples += len(audio_arr)

        pause_ms = pause_para_ms if sp.paragraph_break_after else pause_dlg_ms
        if i + 1 < len(spans) and pause_ms > 0:
            sil = np.zeros(int(sr * pause_ms / 1000), dtype=np.float32)
            pcm_chunks.append(sil)
            total_samples += len(sil)

        progress(round(0.22 + 0.72 * ((i + 1) / max(1, len(spans))), 3), f"synthesizing {i + 1}/{len(spans)} ({sp.speaker} / {vid})")

    if cache_hits:
        log("tts", f"Span cache: {cache_hits} hit(s), {synth_calls} newly synthesized")

    audio_path = output_dir / f"ch_{chapter_idx}.flac"
    aligned_path = output_dir / f"ch_{chapter_idx}.aligned.json"
    full_audio = np.concatenate(pcm_chunks) if pcm_chunks else np.zeros(sr // 10, dtype=np.float32)
    sf.write(audio_path, full_audio, sr, format="FLAC", subtype="PCM_16")

    result_doc = {
        "doc_hash": doc_hash, "chapter_idx": chapter_idx, "audio_path": str(audio_path),
        "duration_ms": round(len(full_audio) * 1000 / sr), "engine": engine,
        "cast": list(cast.values()), "words": aligned_words,
    }
    aligned_path.write_text(json.dumps(result_doc, ensure_ascii=False), encoding="utf-8")
    return result_doc, synth


def run_bake_targets(
    file: Path, chapter_spec: str | None, page_spec: str | None, engine: str, model: str, attr: str,
    flm_url: str, flm_model: str, narrator_voice: str, db_path: Path | None, no_db: bool,
    force: bool, dry_run: bool, strict_llm: bool, reuse_spans: bool, no_span_cache: bool,
    decision_model: str, decision_endpoint: str,
) -> None:
    rep = CliReporter()
    doc = fitz.open(file)
    doc_hash = compute_doc_hash(file)
    out_dir = default_cache_dir(doc_hash)
    resolved_db = db_path or default_db_path()
    conn = None if (no_db or dry_run) else open_db(resolved_db)
    book_title = (doc.metadata.get("title") or "").strip() or file.stem

    click.echo(click.style(f"\nverso-bake  {file.name}", bold=True))
    rep.log("info", f"doc_hash   : {doc_hash} ({len(doc)} pages)")
    rep.log("tts", f"engine     : {engine} (model={model or 'default'}, narrator={narrator_voice}, span-cache={'off' if no_span_cache else 'on'})")
    attr_label = "reuse-spans" if reuse_spans else attr
    rep.log("flm", f"attribution: {attr_label}" + (f" (model={flm_model} @ {flm_url})" if attr_label == "llm" else ""))
    if decision_model and attr_label == "llm":
        rep.log("flm", f"decision pass: {decision_model} @ {decision_endpoint}")
    rep.log("info", f"output     : {out_dir}" + (" [dry-run]" if dry_run else f" | db: {'disabled' if no_db else resolved_db}"))

    if page_spec:
        parts = page_spec.split("-")
        sp, ep = max(1, int(parts[0])), min(len(doc), int(parts[-1]))
        targets = [{"idx": 0, "title": f"Pages {sp}-{ep}", "start_page": sp, "end_page": ep}]
    else:
        all_ch = extract_chapters(doc)
        if chapter_spec:
            selected = parse_index_spec(chapter_spec)
            targets = [c for c in all_ch if c["idx"] in selected]
        else:
            targets = all_ch

    if not targets:
        rep.log("error", "No matching chapters found.")
        sys.exit(1)

    already_baked: set[int] = set()
    if conn and not force:
        rows = conn.execute("SELECT chapter_idx FROM tts_chapters WHERE doc_hash = ?", (doc_hash,)).fetchall()
        already_baked = {int(r[0]) for r in rows}

    synth = None
    for ch in targets:
        idx, title, sp, ep = ch["idx"], ch["title"], ch["start_page"], ch["end_page"]
        if idx in already_baked:
            rep.log("info", f"Skipping ch {idx}: {title} (already baked; use --force or rebake)")
            continue

        click.echo(click.style(f"\n==> Chapter {idx}: {title} (p.{sp}-{ep})", fg="white", bold=True))
        words = extract_words(doc, sp, ep)
        if not words:
            rep.log("warn", "No extractable text on these pages; skipping.")
            continue

        manifest = {
            "doc_hash": doc_hash, "chapter_idx": idx,
            "book_title": book_title, "chapter_title": title,
            "words": words,
            "cast": load_cast_from_db(conn, doc_hash) if conn else [],
            "config": {
                "engine": engine, "model": model, "attribution_mode": attr,
                "llm_endpoint": flm_url, "llm_model": flm_model, "narrator_voice": narrator_voice,
                "pause_dialogue_ms": 180, "pause_paragraph_ms": 350, "quote_pairs": DEFAULT_QUOTE_PAIRS,
                "dry_run": dry_run, "strict_llm": strict_llm, "reuse_spans": reuse_spans,
                "use_span_cache": not no_span_cache,
            },
        }
        t0 = time.perf_counter()
        try:
            res, synth = bake_manifest(
                manifest, out_dir, synth=synth, progress_fn=rep.progress, log_fn=rep.log,
                dry_run=dry_run, strict_llm=strict_llm,
                reuse_spans=reuse_spans, use_span_cache=not no_span_cache,
                decision_model=decision_model, decision_endpoint=decision_endpoint,
            )
        except Exception as exc:
            rep.log("error", str(exc))
            sys.exit(1)

        elapsed = time.perf_counter() - t0
        if dry_run:
            rep.finish(f"Dry-run finished in {elapsed:.1f}s (no audio written)")
            for s in res.get("samples", []):
                click.echo(f"      [D{s['span_id']:>3}] {s['speaker']:<20} ({s['voice']:<8})  {s['text']}")
            continue

        dur_s = res["duration_ms"] / 1000.0
        rep.finish(f"{dur_s:.1f}s audio in {elapsed:.1f}s ({dur_s / max(0.1, elapsed):.1f}x realtime) -> {res['audio_path']}")
        if conn:
            save_bake_to_db(conn, doc_hash, idx, title, sp, ep, res)
            rep.log("ok", f"Saved {len(res['words'])} aligned words + {len(res['cast'])} cast voices to {resolved_db.name}")


def _emit_jsonl(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


@click.group(invoke_without_command=True)
@click.option("--manifest", type=click.Path(exists=True, path_type=Path), default=None)
@click.option("--output-dir", type=click.Path(path_type=Path), default=None)
@click.pass_context
def cli(ctx: click.Context, manifest: Path | None, output_dir: Path | None) -> None:
    """Offline multi-voice TTS baker for verso (FastFlowLM + Pocket TTS / KittenTTS)."""
    if ctx.invoked_subcommand is not None:
        return
    if manifest and output_dir:
        try:
            data = json.loads(manifest.read_text(encoding="utf-8"))
            cfg = data.get("config") or {}
            res, _ = bake_manifest(
                data, output_dir,
                progress_fn=lambda f, s: _emit_jsonl({"type": "progress", "fraction": f, "stage": s}),
                log_fn=lambda l, m: _emit_jsonl({"type": "log", "level": l, "msg": m}),
                dry_run=bool(cfg.get("dry_run", False)),
                strict_llm=bool(cfg.get("strict_llm", False)),
                reuse_spans=bool(cfg.get("reuse_spans", False)),
                use_span_cache=bool(cfg.get("use_span_cache", True)),
            )
            _emit_jsonl({
                "type": "done", "audio_path": res["audio_path"],
                "aligned_path": str(output_dir / f"ch_{res['chapter_idx']}.aligned.json"),
                "duration_ms": res["duration_ms"], "cast": res["cast"],
            })
        except Exception as exc:
            _emit_jsonl({"type": "error", "msg": str(exc)})
            sys.exit(1)
    else:
        click.echo(ctx.get_help())


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
def chapters(file: Path) -> None:
    """List TOC chapters and page ranges for a PDF/EPUB."""
    doc = fitz.open(file)
    click.echo(f"{click.style(file.name, bold=True)}  (hash: {compute_doc_hash(file)}, pages: {len(doc)})")
    for ch in extract_chapters(doc):
        click.echo(f"  [{ch['idx']:>2}] p.{ch['start_page']:>4}-{ch['end_page']:<4}  {ch['title']}")


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--chapters", "chapter_spec", default=None, help="Chapter indices, e.g. '0,1' or '0-3'.")
@click.option("--pages", "page_spec", default=None, help="Explicit page range, e.g. '1-10'.")
@click.option("--engine", type=click.Choice(["pocket", "kitten"]), default="pocket", show_default=True)
@click.option("--model", default="", help="Optional TTS model variant override.")
@click.option("--attribution", "attr", type=click.Choice(["llm", "heuristic", "narrator-only"]), default="llm", show_default=True)
@click.option("--llm-endpoint", "flm_url", default=DEFAULT_FLM_URL, show_default=True)
@click.option("--llm-model", "flm_model", default=DEFAULT_FLM_MODEL, show_default=True)
@click.option("--voice", "narrator_voice", default="alba", show_default=True)
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
@click.option("--no-database", "no_db", is_flag=True)
@click.option("--force", is_flag=True, help="Re-bake chapters already present in verso.db.")
@click.option("--reuse-spans", is_flag=True, help="Reuse saved FLM attribution spans if present.")
@click.option("--no-span-cache", is_flag=True, help="Disable per-sentence audio caching.")
@click.option("--dry-run", is_flag=True, help="Run segmentation + FLM attribution only.")
@click.option("--strict-llm", is_flag=True, help="Compatibility flag; LLM attribution always aborts on error.")
@click.option("--decision-model", default="", help="FLM decision model for a second attribution pass (e.g. d3:mini).")
@click.option("--decision-endpoint", default=DEFAULT_FLM_URL, show_default=True)
def book(
    file: Path, chapter_spec: str | None, page_spec: str | None, engine: str, model: str, attr: str,
    flm_url: str, flm_model: str, narrator_voice: str, db_path: Path | None, no_db: bool,
    force: bool, reuse_spans: bool, no_span_cache: bool, dry_run: bool, strict_llm: bool,
    decision_model: str, decision_endpoint: str,
) -> None:
    """Bake a PDF or EPUB directly into verso's cache and SQLite DB."""
    run_bake_targets(
        file, chapter_spec, page_spec, engine, model, attr, flm_url, flm_model, narrator_voice,
        db_path, no_db, force, dry_run, strict_llm, reuse_spans, no_span_cache,
        decision_model, decision_endpoint,
    )


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--chapters", "chapter_spec", default=None, help="Chapter indices to rebake (default: all).")
@click.option("--pages", "page_spec", default=None, help="Explicit page range, e.g. '1-10'.")
@click.option("--keep-attribution", is_flag=True, help="Skip FastFlowLM and reuse saved spans.")
@click.option("--fresh-audio", is_flag=True, help="Ignore span audio cache and synthesize every line fresh.")
@click.option("--engine", type=click.Choice(["pocket", "kitten"]), default="pocket", show_default=True)
@click.option("--model", default="")
@click.option("--attribution", "attr", type=click.Choice(["llm", "heuristic", "narrator-only"]), default="llm", show_default=True)
@click.option("--llm-endpoint", "flm_url", default=DEFAULT_FLM_URL, show_default=True)
@click.option("--llm-model", "flm_model", default=DEFAULT_FLM_MODEL, show_default=True)
@click.option("--voice", "narrator_voice", default="alba", show_default=True)
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
@click.option("--strict-llm", is_flag=True)
@click.option("--decision-model", default="", help="FLM decision model for a second attribution pass.")
@click.option("--decision-endpoint", default=DEFAULT_FLM_URL, show_default=True)
def rebake(
    file: Path, chapter_spec: str | None, page_spec: str | None, keep_attribution: bool, fresh_audio: bool,
    engine: str, model: str, attr: str, flm_url: str, flm_model: str, narrator_voice: str,
    db_path: Path | None, strict_llm: bool, decision_model: str, decision_endpoint: str,
) -> None:
    """Force re-bake chapters (optionally keeping existing FLM speaker attribution)."""
    run_bake_targets(
        file, chapter_spec, page_spec, engine, model, attr, flm_url, flm_model, narrator_voice,
        db_path, False, True, False, strict_llm, keep_attribution, fresh_audio,
        decision_model, decision_endpoint,
    )


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--chapters", "chapter_spec", default=None, help="Chapters to recast (default: all baked chapters).")
@click.option("--engine", type=click.Choice(["pocket", "kitten"]), default="pocket", show_default=True)
@click.option("--model", default="")
@click.option("--voice", "narrator_voice", default="alba", show_default=True)
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
def recast(file: Path, chapter_spec: str | None, engine: str, model: str, narrator_voice: str, db_path: Path | None) -> None:
    """Fast surgical voice swap: skip FLM and only re-synthesize changed characters."""
    doc_hash = compute_doc_hash(file)
    conn = open_db(db_path or default_db_path())
    baked_rows = conn.execute("SELECT chapter_idx FROM tts_chapters WHERE doc_hash = ? ORDER BY chapter_idx", (doc_hash,)).fetchall()
    if not baked_rows:
        click.echo("No baked chapters found for this book. Run `verso-bake book` first.", err=True)
        sys.exit(1)
    if chapter_spec is None:
        chapter_spec = ",".join(str(r[0]) for r in baked_rows)
    run_bake_targets(
        file, chapter_spec, None, engine, model, "llm", DEFAULT_FLM_URL, DEFAULT_FLM_MODEL, narrator_voice,
        db_path, False, True, False, False, True, False, "", DEFAULT_FLM_URL,
    )


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--set-voice", "assignments", multiple=True, help="Set voice: 'Speaker=voice_id' (locks automatically).")
@click.option("--set-speed", "speeds", multiple=True, help="Set speed: 'Speaker=1.15' (locks automatically).")
@click.option("--set-color", "colors", multiple=True, help="Set highlight hex: 'Speaker=#ffaf00'.")
@click.option("--rename-speaker", "renames", multiple=True, help="Rename/merge speaker: 'Old Name=New Name'.")
@click.option("--lock-voice", "locks", multiple=True, help="Lock a speaker's voice against overwrite.")
@click.option("--unlock-voice", "unlocks", multiple=True, help="Unlock a speaker's voice.")
@click.option("--clear", is_flag=True, help="Delete all cast entries for this book from verso.db.")
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
def cast(
    file: Path, assignments: tuple[str, ...], speeds: tuple[str, ...], colors: tuple[str, ...],
    renames: tuple[str, ...], locks: tuple[str, ...], unlocks: tuple[str, ...],
    clear: bool, db_path: Path | None,
) -> None:
    """View, edit, rename, lock, or clear character voices for a book."""
    doc_hash = compute_doc_hash(file)
    conn = open_db(db_path or default_db_path())
    if clear:
        with conn:
            deleted = conn.execute("DELETE FROM tts_cast WHERE doc_hash = ?", (doc_hash,)).rowcount
        click.echo(f"Cleared {deleted} cast entry(ies) for {file.name}.")
        if not any((assignments, speeds, colors, renames, locks, unlocks)):
            return

    with conn:
        for item in renames:
            if "=" not in item:
                raise click.BadParameter("Expected 'Old Name=New Name'")
            old, new = (x.strip() for x in item.split("=", 1))
            exists_new = conn.execute("SELECT 1 FROM tts_cast WHERE doc_hash = ? AND speaker = ?", (doc_hash, new)).fetchone()
            if exists_new:
                conn.execute("DELETE FROM tts_cast WHERE doc_hash = ? AND speaker = ?", (doc_hash, old))
            else:
                conn.execute("UPDATE tts_cast SET speaker = ? WHERE doc_hash = ? AND speaker = ?", (new, doc_hash, old))
            conn.execute("UPDATE tts_words SET speaker = ? WHERE doc_hash = ? AND speaker = ?", (new, doc_hash, old))
            cache_dir = default_cache_dir(doc_hash)
            for sp_file in cache_dir.glob("ch_*.spans.json"):
                blob = json.loads(sp_file.read_text(encoding="utf-8"))
                changed = False
                for s in blob.get("spans", []):
                    if s.get("speaker") == old:
                        s["speaker"] = new
                        changed = True
                if changed:
                    sp_file.write_text(json.dumps(blob, ensure_ascii=False), encoding="utf-8")
            click.echo(f"Renamed '{old}' -> '{new}' (run `recast` to rebuild audio with the updated voice).")

        for item in assignments:
            if "=" not in item:
                raise click.BadParameter("Expected 'Speaker=voice_id'")
            spk, vid = (x.strip() for x in item.split("=", 1))
            conn.execute(
                "INSERT INTO tts_cast (doc_hash, speaker, voice_id, locked) VALUES (?, ?, ?, 1) "
                "ON CONFLICT(doc_hash, speaker) DO UPDATE SET voice_id = excluded.voice_id, locked = 1",
                (doc_hash, spk, vid),
            )
        for item in speeds:
            if "=" not in item:
                raise click.BadParameter("Expected 'Speaker=1.1'")
            spk, spd = (x.strip() for x in item.split("=", 1))
            conn.execute("UPDATE tts_cast SET speed = ?, locked = 1 WHERE doc_hash = ? AND speaker = ?", (float(spd), doc_hash, spk))
        for item in colors:
            if "=" not in item:
                raise click.BadParameter("Expected 'Speaker=#hex'")
            spk, col = (x.strip() for x in item.split("=", 1))
            conn.execute("UPDATE tts_cast SET color_hex = ? WHERE doc_hash = ? AND speaker = ?", (col, doc_hash, spk))
        for spk in locks:
            conn.execute("UPDATE tts_cast SET locked = 1 WHERE doc_hash = ? AND speaker = ?", (doc_hash, spk.strip()))
        for spk in unlocks:
            conn.execute("UPDATE tts_cast SET locked = 0 WHERE doc_hash = ? AND speaker = ?", (doc_hash, spk.strip()))

    rows = load_cast_from_db(conn, doc_hash)
    if not rows:
        click.echo("No cast entries yet. Bake at least one chapter first.")
        return
    click.echo(click.style(f"Cast for {file.name} ({doc_hash}):", bold=True))
    for c in rows:
        lock = click.style(" [locked]", fg="yellow") if c["locked"] else ""
        click.echo(f"  {c['speaker']:<22} -> {c['voice_id']:<16} {c['speed']:.2f}x  ({c['color_hex']}){lock}")


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--chapter", "chapter_idx", type=int, default=0, show_default=True)
@click.option("--speaker", default=None, help="Filter spans by speaker name (substring match).")
@click.option("--dialogue-only", is_flag=True, help="Show only dialogue spans.")
@click.option("--limit", type=int, default=40, show_default=True)
def inspect(file: Path, chapter_idx: int, speaker: str | None, dialogue_only: bool, limit: int) -> None:
    """Inspect attributed dialogue/narration spans for a baked chapter."""
    doc_hash = compute_doc_hash(file)
    sp_path = default_cache_dir(doc_hash) / f"ch_{chapter_idx}.spans.json"
    if not sp_path.exists():
        click.echo(f"No saved spans found at {sp_path}. Bake chapter {chapter_idx} first.", err=True)
        sys.exit(1)
    spans = json.loads(sp_path.read_text(encoding="utf-8")).get("spans", [])
    shown = 0
    for s in spans:
        if dialogue_only and s.get("kind") != "dialogue":
            continue
        if speaker and speaker.lower() not in str(s.get("speaker", "")).lower():
            continue
        tag = click.style(f"D{s['span_id']:<3}", fg="cyan") if s["kind"] == "dialogue" else click.style(f"N{s['span_id']:<3}", fg="bright_black")
        click.echo(f"  [{tag}] {s['speaker']:<20} ({s.get('delivery', 'normal'):<7})  {s['text'][:100]}")
        shown += 1
        if shown >= limit:
            break
    click.echo(f"Shown {shown} span(s) (total in chapter: {len(spans)}).")


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
def status(file: Path, db_path: Path | None) -> None:
    """Show baked chapters, duration, and cache size for one book."""
    doc_hash = compute_doc_hash(file)
    conn = open_db(db_path or default_db_path())
    rows = conn.execute(
        "SELECT chapter_idx, title, start_page, end_page, duration_ms, engine, audio_path "
        "FROM tts_chapters WHERE doc_hash = ? ORDER BY chapter_idx",
        (doc_hash,),
    ).fetchall()
    if not rows:
        click.echo(f"No baked chapters for {file.name} ({doc_hash}).")
        return
    total_ms = 0
    for idx, title, sp, ep, dur_ms, eng, apath in rows:
        total_ms += dur_ms
        exists = click.style("ok", fg="green") if Path(apath).exists() else click.style("MISSING", fg="red")
        click.echo(f"  [{idx:>2}] p.{sp}-{ep}  {dur_ms / 1000:>6.1f}s  ({eng}, {exists})  {title}")
    cache_mb = dir_size_mb(default_cache_dir(doc_hash))
    span_mb = dir_size_mb(default_cache_dir(doc_hash) / "span_cache")
    click.echo(f"Total: {total_ms / 60000:.1f} min | cache: {cache_mb:.1f} MB (span cache: {span_mb:.1f} MB)")


@cli.command()
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
def library(db_path: Path | None) -> None:
    """List all baked books tracked in verso.db."""
    conn = open_db(db_path or default_db_path())
    has_docs = conn.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='documents'").fetchone() is not None
    rows = conn.execute(
        "SELECT doc_hash, COUNT(*), SUM(duration_ms), MIN(title) FROM tts_chapters GROUP BY doc_hash ORDER BY MAX(updated_at) DESC"
    ).fetchall()
    if not rows:
        click.echo("No baked books in verso.db yet.")
        return
    doc_paths: dict[str, str] = {}
    if has_docs:
        try:
            for dh, path in conn.execute("SELECT doc_hash, path FROM documents").fetchall():
                doc_paths[dh] = Path(path).name
        except Exception:
            pass
    click.echo(click.style("Baked TTS Library:", bold=True))
    total_mb = 0.0
    for dh, n_ch, sum_ms, first_title in rows:
        mb = dir_size_mb(default_cache_dir(dh))
        total_mb += mb
        label = doc_paths.get(dh) or first_title or dh
        click.echo(f"  {dh}  {n_ch:>2} ch  {(sum_ms or 0) / 60000:>5.1f}m  {mb:>6.1f} MB  {label}")
    click.echo(f"Total cache size: {total_mb:.1f} MB")


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--chapter", "chapter_idx", type=int, default=0, show_default=True)
@click.option("--all", "play_all", is_flag=True, help="Play all baked chapters sequentially.")
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
def play(file: Path, chapter_idx: int, play_all: bool, db_path: Path | None) -> None:
    """Play baked chapter(s) directly from the terminal."""
    player = find_audio_player()
    if not player:
        click.echo("No CLI audio player found (install mpv, pw-play, or ffplay).", err=True)
        sys.exit(1)
    doc_hash = compute_doc_hash(file)
    conn = open_db(db_path or default_db_path())
    if play_all:
        rows = conn.execute(
            "SELECT chapter_idx, title, audio_path, duration_ms FROM tts_chapters WHERE doc_hash = ? ORDER BY chapter_idx",
            (doc_hash,),
        ).fetchall()
    else:
        rows = conn.execute(
            "SELECT chapter_idx, title, audio_path, duration_ms FROM tts_chapters WHERE doc_hash = ? AND chapter_idx = ?",
            (doc_hash, chapter_idx),
        ).fetchall()
    if not rows:
        click.echo(f"No matching baked chapter(s) for {file.name}.", err=True)
        sys.exit(1)
    for idx, title, audio_path, dur_ms in rows:
        if not Path(audio_path).exists():
            click.echo(f"Audio file missing: {audio_path}", err=True)
            continue
        click.echo(f"Playing [{idx}] {title} ({dur_ms / 1000:.1f}s) via {player[0]}...")
        subprocess.run([*player, audio_path], check=False)


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.argument("dest", type=click.Path(path_type=Path))
@click.option("--chapters", "chapter_spec", default=None, help="Chapter indices to export (default: all baked).")
@click.option("--merge", is_flag=True, help="Concatenate exported chapters into one single .flac file.")
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
def export(file: Path, dest: Path, chapter_spec: str | None, merge: bool, db_path: Path | None) -> None:
    """Export baked chapters as standalone audiobook .flac files."""
    doc_hash = compute_doc_hash(file)
    conn = open_db(db_path or default_db_path())
    rows = conn.execute(
        "SELECT chapter_idx, title, audio_path FROM tts_chapters WHERE doc_hash = ? ORDER BY chapter_idx",
        (doc_hash,),
    ).fetchall()
    if chapter_spec:
        selected = parse_index_spec(chapter_spec)
        rows = [r for r in rows if r[0] in selected]
    if not rows:
        click.echo("No matching baked chapters to export.", err=True)
        sys.exit(1)
    dest.mkdir(parents=True, exist_ok=True)
    if merge:
        chunks: list[np.ndarray] = []
        sr = 24_000
        for _idx, _title, apath in rows:
            arr, sr = sf.read(apath, dtype="float32")
            chunks.append(np.asarray(arr, dtype=np.float32).reshape(-1))
            chunks.append(np.zeros(sr, dtype=np.float32))
        out_file = dest / f"{SAFE_FILENAME_RE.sub('', file.stem).strip() or doc_hash}.flac"
        sf.write(out_file, np.concatenate(chunks), sr, format="FLAC", subtype="PCM_16")
        click.echo(f"Merged {len(rows)} chapter(s) -> {out_file}")
    else:
        for idx, title, apath in rows:
            safe = SAFE_FILENAME_RE.sub("", title or f"Chapter {idx}").strip()[:60]
            out_file = dest / f"{idx:02d} - {safe}.flac"
            shutil.copy2(apath, out_file)
            click.echo(f"  -> {out_file}")


@cli.command()
@click.option("--engine", type=click.Choice(["pocket", "kitten"]), default="pocket", show_default=True)
@click.option("--preview-voice", "voice_id", default=None, help="Synthesize & play a sample with this voice ID or .wav path.")
@click.option("--text", default="Hello. This is a quick voice preview for verso.", show_default=True)
@click.option("--model", default="")
def voices(engine: str, voice_id: str | None, text: str, model: str) -> None:
    """List built-in voices or audition a voice live."""
    if not voice_id:
        for eng, pools in VOICE_POOLS.items():
            click.echo(click.style(f"{eng}:", bold=True))
            click.echo(f"  female : {', '.join(pools['female'])}")
            click.echo(f"  male   : {', '.join(pools['male'])}")
            click.echo(f"  default: {', '.join(pools['default'])}")
        click.echo("Tip: pocket-tts also accepts a local 3-5s .wav/.safetensors clip path for zero-shot cloning.")
        return

    player = find_audio_player()
    if not player:
        click.echo("No CLI audio player found (install mpv, pw-play, or ffplay).", err=True)
        sys.exit(1)
    synth = KittenSynthesizer(model) if engine == "kitten" else PocketSynthesizer(model)
    click.echo(f"Synthesizing '{voice_id}' with {synth.describe()}...")
    arr, _ = synth.synthesize(text, voice_id, 1.0, "normal")
    with tempfile.NamedTemporaryFile(suffix=".flac", delete=False) as tf:
        tmp_path = Path(tf.name)
    try:
        sf.write(tmp_path, arr, synth.sample_rate, format="FLAC", subtype="PCM_16")
        subprocess.run([*player, str(tmp_path)], check=False)
    finally:
        tmp_path.unlink(missing_ok=True)


@cli.command()
@click.argument("file", required=False, type=click.Path(exists=True, path_type=Path))
@click.option("--chapters", "chapter_spec", default=None, help="Delete only specific chapters (e.g. '0,2-3').")
@click.option("--keep-cast", is_flag=True, help="Preserve cast voice assignments in verso.db.")
@click.option("--span-cache-only", is_flag=True, help="Delete only intermediate span_cache/ to save disk space.")
@click.option("--all", "clear_all", is_flag=True, help="Wipe ALL baked TTS data across all books.")
@click.option("-y", "--yes", is_flag=True, help="Skip confirmation prompt when using --all.")
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
def clear(
    file: Path | None, chapter_spec: str | None, keep_cast: bool,
    span_cache_only: bool, clear_all: bool, yes: bool, db_path: Path | None,
) -> None:
    """Clear baked TTS audio, timestamps, span cache, and/or cast entries."""
    conn = open_db(db_path or default_db_path())

    if clear_all:
        if not yes and not click.confirm("Delete ALL baked TTS chapters, words, cast, and cache files?"):
            return
        with conn:
            w = conn.execute("DELETE FROM tts_words").rowcount
            ch = conn.execute("DELETE FROM tts_chapters").rowcount
            c = 0 if keep_cast else conn.execute("DELETE FROM tts_cast").rowcount
        root = default_cache_root()
        if root.exists():
            shutil.rmtree(root)
        click.echo(f"Cleared ALL books: {ch} chapter(s), {w} words, {c} cast entries, and {root}.")
        return

    if file is None:
        raise click.UsageError("Provide a FILE or pass --all.")

    doc_hash = compute_doc_hash(file)
    cache_dir = default_cache_dir(doc_hash)

    if span_cache_only:
        sc = cache_dir / "span_cache"
        mb = dir_size_mb(sc)
        if sc.exists():
            shutil.rmtree(sc)
        click.echo(f"Freed {mb:.1f} MB of span_cache for {file.name} ({doc_hash}).")
        return

    if chapter_spec:
        selected = sorted(parse_index_spec(chapter_spec))
        w_tot, ch_tot = 0, 0
        with conn:
            for idx in selected:
                w_tot += conn.execute("DELETE FROM tts_words WHERE doc_hash = ? AND chapter_idx = ?", (doc_hash, idx)).rowcount
                ch_tot += conn.execute("DELETE FROM tts_chapters WHERE doc_hash = ? AND chapter_idx = ?", (doc_hash, idx)).rowcount
                for ext in (".flac", ".aligned.json", ".spans.json", ".manifest.json"):
                    (cache_dir / f"ch_{idx}{ext}").unlink(missing_ok=True)
        click.echo(f"Cleared chapter(s) {selected} of {file.name}: {ch_tot} chapter row(s), {w_tot} words.")
        return

    with conn:
        w = conn.execute("DELETE FROM tts_words WHERE doc_hash = ?", (doc_hash,)).rowcount
        ch = conn.execute("DELETE FROM tts_chapters WHERE doc_hash = ?", (doc_hash,)).rowcount
        c = 0 if keep_cast else conn.execute("DELETE FROM tts_cast WHERE doc_hash = ?", (doc_hash,)).rowcount
    if cache_dir.exists():
        shutil.rmtree(cache_dir)
    click.echo(f"Cleared {file.name} ({doc_hash}): {ch} chapter(s), {w} words, {c} cast entries, and cache.")


@cli.command()
@click.option("--llm-endpoint", "flm_url", default=DEFAULT_FLM_URL, show_default=True)
@click.option("--llm-model", "flm_model", default=DEFAULT_FLM_MODEL, show_default=True)
@click.option("--database", "db_path", type=click.Path(path_type=Path), default=None)
def doctor(flm_url: str, flm_model: str, db_path: Path | None) -> None:
    """Check FastFlowLM, TTS engines, SQLite DB, and CLI audio players."""
    rep = CliReporter()
    click.echo(click.style("\nverso-bake doctor", bold=True))

    # 1. TTS engines
    try:
        import pocket_tts_timestamped  # type: ignore  # noqa: F401
        rep.log("ok", "pocket-tts-timestamped installed (native word timestamps)")
    except ImportError:
        try:
            import pocket_tts  # type: ignore  # noqa: F401
            rep.log("ok", "pocket-tts installed (sentence-proportional timestamps)")
        except ImportError:
            rep.log("error", "pocket-tts not installed")

    try:
        import kittenml  # type: ignore  # noqa: F401
        rep.log("ok", "kittenml installed (optional fallback)")
    except ImportError:
        rep.log("info", "kittenml not installed (optional)")

    # 2. FastFlowLM
    base = flm_url.rstrip("/").removesuffix("/v1")
    try:
        with httpx.Client(timeout=20.0) as client:
            ps = client.get(f"{base}/api/ps", timeout=5.0)
            loaded = [x for m in ps.json().get("models", []) if (x := m.get("name") or m.get("model", ""))] if ps.is_success else []
            rep.log("flm", f"Server reachable @ {flm_url} | loaded: {', '.join(loaded) or 'none'}")
            t0 = time.perf_counter()
            r = client.post(
                f"{flm_url.rstrip('/')}/chat/completions",
                headers={"Authorization": "Bearer flm", "Content-Type": "application/json"},
                json={"model": flm_model, "think": False, "max_tokens": 16, "messages": [{"role": "user", "content": "Reply OK"}]},
            )
            r.raise_for_status()
            dt = time.perf_counter() - t0
            reply = r.json()["choices"][0]["message"]["content"].strip()[:40]
            rep.log("ok", f"FLM model '{flm_model}' responded in {dt:.2f}s -> {reply!r}")
    except Exception as exc:
        rep.log("error", f"FastFlowLM check failed ({type(exc).__name__}: {exc})")

    # 3. DB, cache, and player
    resolved_db = db_path or default_db_path()
    rep.log("info", f"verso.db : {resolved_db} ({'exists' if resolved_db.exists() else 'will be created'})")
    rep.log("info", f"TTS cache: {default_cache_root()} ({dir_size_mb(default_cache_root()):.1f} MB)")
    player = find_audio_player()
    rep.log("ok" if player else "warn", f"CLI player: {player[0] if player else 'none found (install mpv or pw-play)'}")


if __name__ == "__main__":
    cli()
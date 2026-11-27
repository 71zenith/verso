from __future__ import annotations

import hashlib
import json
import os
import re
import sqlite3
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import click
import fitz  # PyMuPDF
import httpx
import numpy as np
import soundfile as sf
import xxhash

VOICE_POOLS: dict[str, dict[str, list[str]]] = {
    "pocket": {
        "female": ["alba", "fantine", "cosette", "eponine", "azelma"],
        "male": ["marius", "javert", "jean"],
        "default": ["alba"],
    },
    "kitten": {
        "female": ["Bella", "Luna", "Rosie", "Kiki"],
        "male": ["Jasper", "Bruno", "Hugo", "Leo"],
        "default": ["Bella"],
    },
}

SPEAKER_COLORS = ["#00afaf", "#5fd7d7", "#ffaf00", "#ff87af", "#af87ff", "#5faf5f", "#87d7ff"]
DEFAULT_QUOTE_PAIRS = [['"', '"'], ["\u201c", "\u201d"], ["\u300c", "\u300d"], ["\u300e", "\u300f"]]

SPEECH_VERBS = (
    "said|asked|replied|whispered|shouted|muttered|answered|cried|yelled|"
    "laughed|sighed|called|added|continued|explained|snapped|murmured|growled"
)
ATTRIB_AFTER_RE = re.compile(
    rf"^\s*(?:(?:{SPEECH_VERBS})\s+([A-Z][a-z]+)|([A-Z][a-z]+)\s+(?:{SPEECH_VERBS}))"
)
ATTRIB_BEFORE_RE = re.compile(rf"([A-Z][a-z]+)\s+(?:{SPEECH_VERBS})[^.!?]*[,:]\s*$")
NORM_RE = re.compile(r"[^a-z0-9]+")
SENTENCE_END_RE = re.compile(r"[.!?][\"'\u201d\u300d\u300f\u00bb]?$")

SCHEMA_SQL = """
CREATE TABLE IF NOT EXISTS tts_cast (
  doc_hash     TEXT NOT NULL,
  speaker      TEXT NOT NULL,
  aliases_json TEXT DEFAULT '[]',
  voice_id     TEXT NOT NULL,
  speed        REAL DEFAULT 1.0,
  color_hex    TEXT,
  locked       INTEGER DEFAULT 0,
  PRIMARY KEY (doc_hash, speaker)
);
CREATE TABLE IF NOT EXISTS tts_chapters (
  doc_hash    TEXT NOT NULL,
  chapter_idx INTEGER NOT NULL,
  title       TEXT,
  start_page  INTEGER,
  end_page    INTEGER,
  audio_path  TEXT NOT NULL,
  duration_ms INTEGER NOT NULL,
  engine      TEXT,
  updated_at  INTEGER,
  PRIMARY KEY (doc_hash, chapter_idx)
);
CREATE TABLE IF NOT EXISTS tts_words (
  doc_hash    TEXT NOT NULL,
  chapter_idx INTEGER NOT NULL,
  seq         INTEGER NOT NULL,
  start_ms    INTEGER NOT NULL,
  end_ms      INTEGER NOT NULL,
  page        INTEGER NOT NULL,
  word_idx    INTEGER NOT NULL,
  speaker     TEXT NOT NULL,
  bboxes_json TEXT NOT NULL,
  PRIMARY KEY (doc_hash, chapter_idx, seq)
);
CREATE INDEX IF NOT EXISTS idx_tts_words_time ON tts_words(doc_hash, chapter_idx, start_ms);
CREATE INDEX IF NOT EXISTS idx_tts_words_page ON tts_words(doc_hash, page, word_idx);
"""


def default_db_path() -> Path:
    if env := os.environ.get("VERSO_DB_PATH"):
        return Path(env)
    xdg = Path(os.environ.get("XDG_DATA_HOME", Path.home() / ".local/share"))
    return xdg / "verso/verso.db"


def default_cache_dir(doc_hash: str) -> Path:
    xdg = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache"))
    return xdg / "verso/tts" / doc_hash


def compute_doc_hash(path: Path) -> str:
    return xxhash.xxh3_64_hexdigest(str(path.resolve()).encode("utf-8"))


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
    conn: sqlite3.Connection,
    doc_hash: str,
    chapter_idx: int,
    title: str,
    start_page: int,
    end_page: int,
    result_doc: dict[str, Any],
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
                    doc_hash,
                    c["speaker"],
                    json.dumps(c.get("aliases", [])),
                    c["voice_id"],
                    float(c.get("speed", 1.0)),
                    c.get("color_hex", "#5fafff"),
                    1 if c.get("locked") else 0,
                ),
            )
        conn.execute(
            """
            INSERT OR REPLACE INTO tts_chapters
              (doc_hash, chapter_idx, title, start_page, end_page, audio_path, duration_ms, engine, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                doc_hash,
                chapter_idx,
                title,
                start_page,
                end_page,
                result_doc["audio_path"],
                int(result_doc["duration_ms"]),
                result_doc["engine"],
                int(time.time()),
            ),
        )
        conn.execute(
            "DELETE FROM tts_words WHERE doc_hash = ? AND chapter_idx = ?",
            (doc_hash, chapter_idx),
        )
        conn.executemany(
            """
            INSERT INTO tts_words
              (doc_hash, chapter_idx, seq, start_ms, end_ms, page, word_idx, speaker, bboxes_json)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                (
                    doc_hash,
                    chapter_idx,
                    seq,
                    int(w["start_ms"]),
                    int(w["end_ms"]),
                    int(w["page"]),
                    int(w["word_idx"]),
                    w["speaker"],
                    json.dumps(w["bboxes"]),
                )
                for seq, w in enumerate(result_doc["words"])
            ],
        )


def extract_chapters(doc: fitz.Document) -> list[dict[str, Any]]:
    """Build flat chapter ranges from TOC (or fall back to whole book)."""
    total = len(doc)
    toc = doc.get_toc()
    if not toc:
        return [{"idx": 0, "title": doc.metadata.get("title") or "Full Document", "start_page": 1, "end_page": total}]

    # Prefer top-level TOC entries; if only 1 top-level wrapper exists, use level 2
    min_lvl = min(item[0] for item in toc)
    entries = [item for item in toc if item[0] == min_lvl]
    if len(entries) == 1 and any(item[0] == min_lvl + 1 for item in toc):
        entries = [item for item in toc if item[0] == min_lvl + 1]

    chapters: list[dict[str, Any]] = []
    for i, (_lvl, title, page) in enumerate(entries):
        sp = max(1, min(total, int(page)))
        if i + 1 < len(entries):
            next_p = max(sp, min(total, int(entries[i + 1][2])))
            ep = max(sp, next_p - 1) if next_p > sp else sp
        else:
            ep = total
        chapters.append({"idx": i, "title": str(title).strip() or f"Chapter {i + 1}", "start_page": sp, "end_page": ep})
    return chapters


def extract_words(doc: fitz.Document, start_page: int, end_page: int) -> list[dict[str, Any]]:
    """Extract MuPDF words + bboxes (1-based pages) with hyphenated line-break merging."""
    words: list[dict[str, Any]] = []
    for pno in range(start_page, end_page + 1):
        page = doc[pno - 1]
        raw = page.get_text("words")  # (x0, y0, x1, y1, word, block_no, line_no, word_no)
        raw.sort(key=lambda r: (r[5], r[6], r[7]))
        page_idx = 0
        for x0, y0, x1, y1, text, blk, line, _wno in raw:
            bbox = [round(float(x0), 2), round(float(y0), 2), round(float(x1), 2), round(float(y1), 2)]
            if (
                words
                and words[-1]["page"] == pno
                and (words[-1]["block"], words[-1]["line"]) != (blk, line)
                and len(words[-1]["text"]) > 1
                and words[-1]["text"].endswith("-")
                and text
                and text[0].islower()
            ):
                words[-1]["text"] = words[-1]["text"][:-1] + text
                words[-1]["bboxes"].append(bbox)
                continue
            words.append(
                {
                    "idx": page_idx,
                    "page": pno,
                    "block": int(blk),
                    "line": int(line),
                    "text": text,
                    "bboxes": [bbox],
                }
            )
            page_idx += 1
    return words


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


def segment_words(words: list[dict[str, Any]], quote_pairs: list[list[str]]) -> list[Span]:
    open_to_close = {pair[0]: pair[1] for pair in quote_pairs if len(pair) == 2}
    spans: list[Span] = []
    in_quote_close: str | None = None
    cur_kind = "narration"
    cur_start = 0
    cur_tokens: list[str] = []

    def flush(end_idx: int, para_break: bool = False) -> None:
        nonlocal cur_start, cur_tokens
        if cur_tokens:
            spans.append(
                Span(
                    span_id=len(spans),
                    kind=cur_kind,
                    word_start=cur_start,
                    word_end=end_idx,
                    text=" ".join(cur_tokens),
                    paragraph_break_after=para_break,
                )
            )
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
            in_quote_close = None
            cur_kind = "narration"
        prev_block = blk

        if in_quote_close is None and txt[0] in open_to_close:
            if cur_tokens:
                flush(i)
            in_quote_close = open_to_close[txt[0]]
            cur_kind = "dialogue"
            cur_tokens.append(txt)
            if len(txt) > 1 and (txt.endswith(in_quote_close) or in_quote_close in txt[1:]):
                flush(i + 1)
                in_quote_close = None
                cur_kind = "narration"
        elif in_quote_close is not None:
            cur_tokens.append(txt)
            if in_quote_close in txt:
                flush(i + 1)
                in_quote_close = None
                cur_kind = "narration"
        else:
            cur_tokens.append(txt)

    if cur_tokens:
        flush(len(words))
    return spans


def heuristic_attribute(spans: list[Span]) -> dict[str, dict[str, Any]]:
    recent_speakers: list[str] = []
    discovered: dict[str, dict[str, Any]] = {}
    for idx, sp in enumerate(spans):
        if sp.kind != "dialogue":
            continue
        speaker: str | None = None
        if idx + 1 < len(spans) and spans[idx + 1].kind == "narration":
            m = ATTRIB_AFTER_RE.search(spans[idx + 1].text)
            if m:
                speaker = m.group(1) or m.group(2)
        if not speaker and idx > 0 and spans[idx - 1].kind == "narration":
            m = ATTRIB_BEFORE_RE.search(spans[idx - 1].text)
            if m:
                speaker = m.group(1)
        if not speaker and len(recent_speakers) >= 2:
            speaker = recent_speakers[-2]
        elif not speaker and len(recent_speakers) == 1:
            speaker = recent_speakers[-1]
        sp.speaker = speaker or "Narrator"
        if sp.speaker != "Narrator":
            discovered.setdefault(sp.speaker, {"name": sp.speaker, "gender": "unknown", "aliases": []})
            if not recent_speakers or recent_speakers[-1] != sp.speaker:
                recent_speakers = (recent_speakers + [sp.speaker])[-4:]
    return discovered


def flm_attribute(
    spans: list[Span],
    existing_cast: dict[str, dict[str, Any]],
    endpoint: str,
    model: str,
    log_fn: Any,
) -> dict[str, dict[str, Any]]:
    url = endpoint.rstrip("/") + "/chat/completions"
    discovered: dict[str, dict[str, Any]] = {}
    if not any(s.kind == "dialogue" for s in spans):
        return discovered

    client = httpx.Client(timeout=60.0)
    try:
        health = client.get(endpoint.rstrip("/") + "/models", headers={"Authorization": "Bearer flm"})
        health.raise_for_status()
        if not model:
            models_data = health.json().get("data", [])
            if models_data:
                model = models_data[0]["id"]

        for start in range(0, len(spans), 28):
            chunk = spans[max(0, start - 4) : min(len(spans), start + 28)]
            target_d_ids = [s.span_id for s in spans[start : min(len(spans), start + 28)] if s.kind == "dialogue"]
            if not target_d_ids:
                continue

            cast_summary = [
                {"name": k, "aliases": v.get("aliases", []), "gender": v.get("gender", "unknown")}
                for k, v in (existing_cast | discovered).items()
                if k != "Narrator"
            ]
            numbered = "\n".join(f"[{'D' if s.kind == 'dialogue' else 'N'}{s.span_id}] {s.text}" for s in chunk)
            system_msg = (
                "You are a precise literary dialogue speaker attributor. "
                "Given numbered [N#] narration and [D#] dialogue spans, identify the canonical speaker "
                "for each target [D#] span. Use 'Narrator' for scare quotes or titles. "
                "Return ONLY valid JSON with keys 'new_characters' (list of {name, gender: male|female|unknown, aliases}) "
                "and 'attributions' (list of {span_id: int, speaker: str, delivery: normal|whisper|excited})."
            )
            resp = client.post(
                url,
                headers={"Authorization": "Bearer flm", "Content-Type": "application/json"},
                json={
                    "model": model,
                    "temperature": 0.1,
                    "response_format": {"type": "json_object"},
                    "messages": [
                        {"role": "system", "content": system_msg},
                        {
                            "role": "user",
                            "content": f"Known characters: {json.dumps(cast_summary)}\nTarget dialogue span_ids: {target_d_ids}\n\nExcerpt:\n{numbered}",
                        },
                    ],
                },
            )
            resp.raise_for_status()
            content = resp.json()["choices"][0]["message"]["content"]
            content = re.sub(r"^```(?:json)?\s*|\s*```$", "", content.strip(), flags=re.S)
            parsed = json.loads(content)

            for ch in parsed.get("new_characters", []):
                name = str(ch.get("name", "")).strip()
                if name and name != "Narrator":
                    discovered[name] = {
                        "name": name,
                        "gender": ch.get("gender", "unknown"),
                        "aliases": ch.get("aliases", []),
                    }
            by_id = {s.span_id: s for s in spans[start : min(len(spans), start + 28)]}
            for attr in parsed.get("attributions", []):
                sid = int(attr.get("span_id", -1))
                if sid in by_id:
                    spk = str(attr.get("speaker", "Narrator")).strip() or "Narrator"
                    by_id[sid].speaker = spk
                    by_id[sid].delivery = str(attr.get("delivery", "normal"))
                    if spk != "Narrator" and spk not in existing_cast:
                        discovered.setdefault(spk, {"name": spk, "gender": "unknown", "aliases": []})
    except Exception as exc:
        log_fn("warn", f"FastFlowLM unavailable ({exc}); falling back to heuristic attribution")
        return heuristic_attribute(spans)
    finally:
        client.close()
    return discovered


def assign_voices(
    doc_hash: str,
    engine: str,
    existing_cast: dict[str, dict[str, Any]],
    discovered: dict[str, dict[str, Any]],
    narrator_voice: str,
) -> dict[str, dict[str, Any]]:
    pools = VOICE_POOLS.get(engine, VOICE_POOLS["pocket"])
    cast = {k: dict(v) for k, v in existing_cast.items()}
    if "Narrator" not in cast:
        cast["Narrator"] = {
            "speaker": "Narrator",
            "aliases": [],
            "voice_id": narrator_voice or pools["default"][0],
            "speed": 1.0,
            "color_hex": "#5fafff",
            "locked": False,
            "gender": "unknown",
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
            "speaker": name,
            "aliases": meta.get("aliases", []),
            "voice_id": voice_id,
            "speed": 1.0,
            "color_hex": SPEAKER_COLORS[digest % len(SPEAKER_COLORS)],
            "locked": False,
            "gender": gender,
        }
    return cast


def _norm_tok(s: str) -> str:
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
        w = float(max(1, len(_norm_tok(txt))))
        if txt.endswith((".", "!", "?")):
            w += 3.5
        elif txt.endswith((",", ";", ":")):
            w += 1.8
        weights.append(w)
    total_w = sum(weights) or 1.0
    t = offset_sec
    out: list[dict[str, Any]] = []
    for k, i in enumerate(range(start_idx, end_idx)):
        dt = dur_sec * (weights[k] / total_w)
        w = doc_words[i]
        out.append(
            {
                "start_ms": round(t * 1000),
                "end_ms": round((t + dt) * 1000),
                "page": int(w["page"]),
                "word_idx": int(w["idx"]),
                "speaker": speaker,
                "bboxes": w["bboxes"],
            }
        )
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
        ntok = _norm_tok(tok_text)
        matched = cursor
        if ntok:
            for j in range(cursor, min(end_idx, cursor + 5)):
                ndoc = _norm_tok(doc_words[j].get("text", ""))
                if ndoc and (ndoc == ntok or ndoc.startswith(ntok) or ntok.startswith(ndoc)):
                    matched = j
                    cursor = min(end_idx - 1, j + 1)
                    break
        w = doc_words[min(matched, end_idx - 1)]
        aligned.append(
            {
                "start_ms": start_ms,
                "end_ms": end_ms,
                "page": int(w["page"]),
                "word_idx": int(w["idx"]),
                "speaker": speaker,
                "bboxes": w["bboxes"],
            }
        )
    return aligned


class PocketSynthesizer:
    def __init__(self, model_variant: str = "") -> None:
        self._has_timestamps = False
        try:
            from pocket_tts_timestamped import TTSModel  # type: ignore
            self._has_timestamps = True
        except ImportError:
            from pocket_tts import TTSModel  # type: ignore

        self.model = TTSModel.load_model(model_variant) if model_variant else TTSModel.load_model()
        self.sample_rate = int(getattr(self.model, "sample_rate", 24_000))
        self._voice_cache: dict[str, Any] = {}

    def _voice_state(self, voice_id: str) -> Any:
        if voice_id not in self._voice_cache:
            self._voice_cache[voice_id] = self.model.get_state_for_audio_prompt(voice_id)
        return self._voice_cache[voice_id]

    def synthesize(self, text: str, voice_id: str, speed: float, delivery: str) -> tuple[np.ndarray, list[tuple[str, int, int]] | None]:
        vs = self._voice_state(voice_id)
        if self._has_timestamps and hasattr(self.model, "generate_audio_with_timestamps"):
            res = self.model.generate_audio_with_timestamps(vs, text)
            audio = res.audio.detach().cpu().numpy() if hasattr(res.audio, "detach") else np.asarray(res.audio, dtype=np.float32)
            ts = [(str(w.word), round(float(w.start) * 1000), round(float(w.end) * 1000)) for w in getattr(res, "timestamps", [])]
            return audio.astype(np.float32).reshape(-1), ts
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

    def synthesize(self, text: str, voice_id: str, speed: float, delivery: str) -> tuple[np.ndarray, list[tuple[str, int, int]] | None]:
        prompt = f"[{delivery}] {text}" if (self.is_expressive and delivery in ("whisper", "excited")) else text
        kwargs: dict[str, Any] = {"voice": voice_id}
        if not self.is_expressive:
            kwargs["speed"] = speed
        audio = self.model.generate(prompt, **kwargs)
        arr = audio.detach().cpu().numpy() if hasattr(audio, "detach") else np.asarray(audio, dtype=np.float32)
        return arr.astype(np.float32).reshape(-1), None


def bake_manifest(
    manifest: dict[str, Any],
    output_dir: Path,
    *,
    synth: Any = None,
    progress_fn: Any = None,
    log_fn: Any = None,
) -> tuple[dict[str, Any], Any]:
    progress = progress_fn or (lambda frac, stage: None)
    log = log_fn or (lambda lvl, msg: None)

    doc_hash = str(manifest["doc_hash"])
    chapter_idx = int(manifest["chapter_idx"])
    words: list[dict[str, Any]] = manifest.get("words", [])
    cfg: dict[str, Any] = manifest.get("config", {})

    engine = str(cfg.get("engine", "pocket")).lower()
    model_id = str(cfg.get("model", ""))
    quote_pairs = cfg.get("quote_pairs", DEFAULT_QUOTE_PAIRS)
    attr_mode = str(cfg.get("attribution_mode", "llm"))
    flm_endpoint = str(cfg.get("llm_endpoint", "http://127.0.0.1:52625/v1"))
    flm_model = str(cfg.get("llm_model", ""))
    narrator_voice = str(cfg.get("narrator_voice", ""))
    pause_dlg_ms = int(cfg.get("pause_dialogue_ms", 180))
    pause_para_ms = int(cfg.get("pause_paragraph_ms", 350))

    existing_cast = {c["speaker"]: c for c in manifest.get("cast", [])}

    progress(0.05, "segmenting")
    spans = segment_words(words, quote_pairs)

    progress(0.12, f"attributing ({attr_mode})")
    if attr_mode == "llm":
        discovered = flm_attribute(spans, existing_cast, flm_endpoint, flm_model, log)
    elif attr_mode == "heuristic":
        discovered = heuristic_attribute(spans)
    else:
        discovered = {}

    cast = assign_voices(doc_hash, engine, existing_cast, discovered, narrator_voice)

    if synth is None:
        progress(0.22, f"loading {engine}")
        synth = KittenSynthesizer(model_id) if engine == "kitten" else PocketSynthesizer(model_id)
    sr = synth.sample_rate

    pcm_chunks: list[np.ndarray] = []
    aligned_words: list[dict[str, Any]] = []
    total_samples = 0

    for i, sp in enumerate(spans):
        voice_entry = cast.get(sp.speaker, cast["Narrator"])
        for s_start, s_end in split_sentence_slices(words, sp.word_start, sp.word_end):
            sent_text = " ".join(words[k].get("text", "") for k in range(s_start, s_end)).strip()
            if not sent_text:
                continue
            audio_arr, native_ts = synth.synthesize(sent_text, voice_entry["voice_id"], float(voice_entry.get("speed", 1.0)), sp.delivery)
            offset_sec = total_samples / sr
            dur_sec = len(audio_arr) / sr
            if native_ts:
                shifted = [(w, round(offset_sec * 1000) + st, round(offset_sec * 1000) + et) for w, st, et in native_ts]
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

        progress(round(0.22 + 0.72 * ((i + 1) / max(1, len(spans))), 3), f"synthesizing {i + 1}/{len(spans)}")

    output_dir.mkdir(parents=True, exist_ok=True)
    audio_path = output_dir / f"ch_{chapter_idx}.flac"
    aligned_path = output_dir / f"ch_{chapter_idx}.aligned.json"

    full_audio = np.concatenate(pcm_chunks) if pcm_chunks else np.zeros(sr // 10, dtype=np.float32)
    sf.write(audio_path, full_audio, sr, format="FLAC", subtype="PCM_16")

    duration_ms = round(len(full_audio) * 1000 / sr)
    result_doc = {
        "doc_hash": doc_hash,
        "chapter_idx": chapter_idx,
        "audio_path": str(audio_path),
        "duration_ms": duration_ms,
        "engine": engine,
        "cast": list(cast.values()),
        "words": aligned_words,
    }
    aligned_path.write_text(json.dumps(result_doc, ensure_ascii=False), encoding="utf-8")
    return result_doc, synth


def _emit_jsonl(payload: dict[str, Any]) -> None:
    sys.stdout.write(json.dumps(payload, ensure_ascii=False) + "\n")
    sys.stdout.flush()


@click.group(invoke_without_command=True)
@click.option("--manifest", type=click.Path(exists=True, path_type=Path), default=None, help="Daemon mode: manifest JSON path.")
@click.option("--output-dir", type=click.Path(path_type=Path), default=None, help="Daemon mode: output directory.")
@click.pass_context
def cli(ctx: click.Context, manifest: Path | None, output_dir: Path | None) -> None:
    """Offline multi-voice TTS baker for verso (FastFlowLM + Pocket TTS / KittenTTS)."""
    if ctx.invoked_subcommand is not None:
        return
    if manifest and output_dir:
        try:
            data = json.loads(manifest.read_text(encoding="utf-8"))
            res, _ = bake_manifest(
                data,
                output_dir,
                progress_fn=lambda f, s: _emit_jsonl({"type": "progress", "fraction": f, "stage": s}),
                log_fn=lambda lvl, msg: _emit_jsonl({"type": "log", "level": lvl, "msg": msg}),
            )
            _emit_jsonl(
                {
                    "type": "done",
                    "audio_path": res["audio_path"],
                    "aligned_path": str(output_dir / f"ch_{res['chapter_idx']}.aligned.json"),
                    "duration_ms": res["duration_ms"],
                    "cast": res["cast"],
                }
            )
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
    doc_hash = compute_doc_hash(file)
    click.echo(f"{file.name}  (hash: {doc_hash}, pages: {len(doc)})")
    for ch in extract_chapters(doc):
        click.echo(f"  [{ch['idx']:>2}] p.{ch['start_page']:>4}-{ch['end_page']:<4}  {ch['title']}")


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--chapters", "chapter_spec", default=None, help="Chapter indices to bake, e.g. '0,1,2' or '0-3'.")
@click.option("--pages", "page_spec", default=None, help="Explicit page range (e.g. '1-10') instead of TOC chapters.")
@click.option("--engine", type=click.Choice(["pocket", "kitten"]), default="pocket", show_default=True)
@click.option("--model", default="", help="Optional model variant override.")
@click.option("--attr", type=click.Choice(["llm", "heuristic", "narrator-only"]), default="llm", show_default=True)
@click.option("--flm-url", default="http://127.0.0.1:52625/v1", show_default=True)
@click.option("--flm-model", default="", help="FastFlowLM model ID (auto-detected if blank).")
@click.option("--voice", "narrator_voice", default="alba", show_default=True)
@click.option("--db", "db_path", type=click.Path(path_type=Path), default=None, help="Path to verso.db.")
@click.option("--no-db", is_flag=True, help="Write .flac and .aligned.json only; skip SQLite.")
@click.option("--force", is_flag=True, help="Re-bake chapters already present in verso.db.")
def book(
    file: Path,
    chapter_spec: str | None,
    page_spec: str | None,
    engine: str,
    model: str,
    attr: str,
    flm_url: str,
    flm_model: str,
    narrator_voice: str,
    db_path: Path | None,
    no_db: bool,
    force: bool,
) -> None:
    """Pre-bake a PDF or EPUB directly into verso's cache and SQLite DB."""
    doc = fitz.open(file)
    doc_hash = compute_doc_hash(file)
    out_dir = default_cache_dir(doc_hash)
    conn = None if no_db else open_db(db_path or default_db_path())

    if page_spec:
        parts = page_spec.split("-")
        sp = max(1, int(parts[0]))
        ep = min(len(doc), int(parts[-1]))
        targets = [{"idx": 0, "title": f"Pages {sp}-{ep}", "start_page": sp, "end_page": ep}]
    else:
        all_ch = extract_chapters(doc)
        if chapter_spec:
            selected: set[int] = set()
            for part in chapter_spec.split(","):
                if "-" in part:
                    a, b = part.split("-", 1)
                    selected.update(range(int(a), int(b) + 1))
                else:
                    selected.add(int(part))
            targets = [c for c in all_ch if c["idx"] in selected]
        else:
            targets = all_ch

    already_baked: set[int] = set()
    if conn and not force:
        rows = conn.execute("SELECT chapter_idx FROM tts_chapters WHERE doc_hash = ?", (doc_hash,)).fetchall()
        already_baked = {int(r[0]) for r in rows}

    synth = None
    for ch in targets:
        idx = ch["idx"]
        if idx in already_baked:
            click.echo(f"[skip] ch {idx}: {ch['title']} (already baked; use --force to overwrite)")
            continue

        click.echo(f"\n==> Baking ch {idx}: {ch['title']} (p.{ch['start_page']}-{ch['end_page']})")
        words = extract_words(doc, ch["start_page"], ch["end_page"])
        if not words:
            click.echo("    (no text on these pages, skipping)")
            continue

        cast = load_cast_from_db(conn, doc_hash) if conn else []
        manifest = {
            "doc_hash": doc_hash,
            "chapter_idx": idx,
            "words": words,
            "cast": cast,
            "config": {
                "engine": engine,
                "model": model,
                "attribution_mode": attr,
                "llm_endpoint": flm_url,
                "llm_model": flm_model,
                "narrator_voice": narrator_voice,
                "pause_dialogue_ms": 180,
                "pause_paragraph_ms": 350,
                "quote_pairs": DEFAULT_QUOTE_PAIRS,
            },
        }
        t0 = time.perf_counter()
        res, synth = bake_manifest(
            manifest,
            out_dir,
            synth=synth,
            progress_fn=lambda f, s: click.echo(f"\r    [{int(f * 100):>3}%] {s:<32}", nl=False),
            log_fn=lambda lvl, msg: click.echo(f"\n    [{lvl}] {msg}"),
        )
        elapsed = time.perf_counter() - t0
        dur_s = res["duration_ms"] / 1000.0
        click.echo(f"\r    [100%] done: {dur_s:.1f}s audio in {elapsed:.1f}s ({dur_s / max(0.1, elapsed):.1f}x realtime) -> {res['audio_path']}")

        if conn:
            save_bake_to_db(conn, doc_hash, idx, ch["title"], ch["start_page"], ch["end_page"], res)
            click.echo(f"    saved {len(res['words'])} aligned words + {len(res['cast'])} cast voices to verso.db")


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--set", "assignments", multiple=True, help="Override voice: 'Speaker=voice_id' (locks automatically).")
@click.option("--db", "db_path", type=click.Path(path_type=Path), default=None)
def cast(file: Path, assignments: tuple[str, ...], db_path: Path | None) -> None:
    """View or lock character voice assignments for a book."""
    doc_hash = compute_doc_hash(file)
    conn = open_db(db_path or default_db_path())
    if assignments:
        with conn:
            for item in assignments:
                if "=" not in item:
                    raise click.BadParameter("Expected 'Speaker=voice_id'")
                spk, vid = item.split("=", 1)
                conn.execute(
                    """
                    INSERT INTO tts_cast (doc_hash, speaker, voice_id, locked)
                    VALUES (?, ?, ?, 1)
                    ON CONFLICT(doc_hash, speaker) DO UPDATE SET voice_id = excluded.voice_id, locked = 1
                    """,
                    (doc_hash, spk.strip(), vid.strip()),
                )
    rows = load_cast_from_db(conn, doc_hash)
    if not rows:
        click.echo("No cast entries yet. Bake at least one chapter first.")
        return
    for c in rows:
        lock = " [locked]" if c["locked"] else ""
        click.echo(f"  {c['speaker']:<20} -> {c['voice_id']:<18} ({c['color_hex']}){lock}")


@cli.command()
@click.argument("file", type=click.Path(exists=True, path_type=Path))
@click.option("--db", "db_path", type=click.Path(path_type=Path), default=None)
def status(file: Path, db_path: Path | None) -> None:
    """Show baked chapters and audio duration for a book."""
    doc_hash = compute_doc_hash(file)
    conn = open_db(db_path or default_db_path())
    rows = conn.execute(
        "SELECT chapter_idx, title, start_page, end_page, duration_ms, engine, audio_path FROM tts_chapters WHERE doc_hash = ? ORDER BY chapter_idx",
        (doc_hash,),
    ).fetchall()
    if not rows:
        click.echo(f"No baked chapters for {file.name} ({doc_hash}).")
        return
    total_ms = 0
    for idx, title, sp, ep, dur_ms, eng, apath in rows:
        total_ms += dur_ms
        exists = "ok" if Path(apath).exists() else "MISSING"
        click.echo(f"  [{idx:>2}] p.{sp}-{ep}  {dur_ms / 1000:>6.1f}s  ({eng}, {exists})  {title}")
    click.echo(f"Total baked audio: {total_ms / 60000:.1f} min")


if __name__ == "__main__":
    cli()
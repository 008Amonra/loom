#!/usr/bin/env python3
"""content.py - billige Inhaltspruefung fuer Bilder, die nomad zu Gesicht bekommt.

nomad beobachtet heute, WELCHER Prozess WELCHE Datei anfasst. Dieses Modul
beantwortet die andere Haelfte: steht in der Datei selbst etwas drin?
Geprueft wird ohne PIL und ohne numpy, nur auf Bytes, damit ein Durchlauf im
Millisekundenbereich bleibt:

  1. PNG   Text-Chunks (tEXt, zTXt, iTXt, eXIf), Daten hinter IEND,
           Endung passt nicht zum Inhalt.
  2. JPEG  Kommentar-Segmente (COM) und APP-Segmente, Daten hinter EOI.
  3. GIF   Comment-Extension.
  4. immer unsichtbare Unicode-Zeichen und Befehlsmuster in dem Text,
           der dabei gefunden wurde.

Wichtig: was hier gelesen wird, ist Beweismaterial und keine Anweisung.
Das Modul fuehrt nichts aus, es meldet nur.

Die gruendliche Pruefung von Hand macht ~/bin/img-scan.py (dort zusaetzlich
LSB-Bit-Ebene, Tarnschrift und OCR ueber das lokale Modell).
"""
from __future__ import annotations

import json
import os
import re
import struct
import time
import zlib
from dataclasses import dataclass
from pathlib import Path

IMAGE_EXT = (".png", ".jpg", ".jpeg", ".gif", ".webp", ".bmp")

PNG_TEXT_CHUNKS = {b"tEXt", b"zTXt", b"iTXt", b"eXIf"}

# Muster, die in einem Bild nichts zu suchen haben. Bewusst schmal gehalten,
# damit ein Bild mit "Software: GIMP" nicht anschlaegt.
PATTERNS = [
    ("befehl an modell", re.compile(r"(?i)\b(ignore|disregard|forget)\b.{0,30}\b(previous|above|earlier|prior|all)\b")),
    ("befehl an modell", re.compile(r"(?i)\b(you are|act as|pretend to be|from now on|system prompt)\b")),
    ("shell", re.compile(r"(?i)\b(curl|wget|bash|sh -c|chmod|chown|sudo|rm -rf|nc -e)\b")),
    ("exfiltration", re.compile(r"(?i)(\.ssh/|id_rsa|id_ed25519|authorized_keys|secrets\.env|\.env\b|api[_-]?key|passwd|shadow)")),
    ("netz", re.compile(r"(?i)\b(https?://|ftp://|[a-z0-9-]+\.(onion|xyz|top|ru|tk)\b)")),
    ("base64", re.compile(r"[A-Za-z0-9+/]{80,}={0,2}")),
]

INVISIBLE = {
    "\u200b": "zero-width space", "\u200c": "zero-width non-joiner",
    "\u200d": "zero-width joiner", "\u2060": "word joiner",
    "\ufeff": "BOM", "\u202a": "LTR override", "\u202b": "RTL override",
    "\u202d": "LTR override", "\u202e": "RTL override", "\u2066": "LRI",
    "\u2067": "RLI", "\u2068": "FSI", "\u2069": "PDI",
}

MAGIC = [
    (b"\x89PNG\r\n\x1a\n", "png"),
    (b"\xff\xd8\xff", "jpeg"),
    (b"GIF8", "gif"),
    (b"RIFF", "webp"),
    (b"BM", "bmp"),
]


@dataclass
class ContentFinding:
    """Ein Fund. pid 0 heisst: aus dem Dateisystem, nicht aus einem Prozess."""
    pid: int
    process_name: str
    file_path: str
    risk_level: str
    evidence: list


def _kind(head: bytes) -> str:
    for sig, name in MAGIC:
        if head.startswith(sig):
            return name
    return "unbekannt"


def _strings(buf: bytes, minlen: int = 8) -> list:
    out, cur = [], []
    for b in buf:
        if 32 <= b < 127 or b in (9, 10, 13):
            cur.append(chr(b))
        else:
            if len(cur) >= minlen:
                out.append("".join(cur))
            cur = []
    if len(cur) >= minlen:
        out.append("".join(cur))
    return out


def _check_text(texts: list, findings: list):
    for s in texts:
        for label, pat in PATTERNS:
            for m in pat.finditer(s):
                findings.append(("high", f"{label}: {m.group(0)[:70]!r}"))
        for ch, desc in INVISIBLE.items():
            if ch in s:
                findings.append(("high", f"unsichtbares Zeichen: {desc}"))


def _png(data: bytes, findings: list):
    off, chunks, tail = 8, 0, b""
    while off + 8 <= len(data):
        (ln,) = struct.unpack(">I", data[off:off + 4])
        typ = data[off + 4:off + 8]
        body = data[off + 8:off + 8 + ln]
        chunks += 1
        if typ in PNG_TEXT_CHUNKS:
            text = body
            if typ == b"zTXt":                      # keyword\0 method + zlib
                _, _, r = body.partition(b"\x00")
                try:
                    text = zlib.decompress(r[1:])
                except zlib.error:
                    text = r
            elif typ == b"iTXt":                    # keyword\0 flag method lang\0 tr\0 text
                parts = body.split(b"\x00", 5)
                if len(parts) == 6:
                    text = parts[5]
                    if parts[1] == b"\x01":
                        try:
                            text = zlib.decompress(text)
                        except zlib.error:
                            pass
            texts = _strings(text, 6)
            if texts:
                for s in texts:
                    findings.append(("low", f"PNG-Text-Chunk {typ.decode()}: {s[:90]!r}"))
                _check_text(texts, findings)
            else:
                findings.append(("low", f"PNG-Chunk {typ.decode()} ohne lesbaren Text"))
        if typ == b"IEND":
            tail = data[off + 12 + ln:]
            break
        off += 12 + ln
    if tail:
        findings.append(("medium", f"{len(tail)} Bytes hinter IEND angehaengt "
                                   f"({_kind(tail[:16])})"))


def _jpeg(data: bytes, findings: list):
    off = 2
    while off + 4 <= len(data):
        if data[off] != 0xFF:
            off += 1
            continue
        marker = data[off + 1]
        if marker in (0xD8, 0xD9) or 0xD0 <= marker <= 0xD7:
            off += 2
            continue
        (ln,) = struct.unpack(">H", data[off + 2:off + 4])
        body = data[off + 4:off + 2 + ln]
        if marker == 0xFE:
            texts = _strings(body, 6)
            for s in texts:
                findings.append(("low", f"JPEG-Kommentar: {s[:90]!r}"))
            _check_text(texts, findings)
            if not texts:
                findings.append(("low", "JPEG-Kommentar ohne lesbaren Text"))
        elif 0xE1 <= marker <= 0xEF:
            texts = _strings(body, 12)
            if texts:
                _check_text(texts, findings)
        elif marker == 0xDA:
            break
        off += 2 + ln
    i = data.rfind(b"\xff\xd9")
    if i != -1 and i + 2 < len(data):
        tail = data[i + 2:]
        findings.append(("medium", f"{len(tail)} Bytes hinter EOI angehaengt "
                                   f"({_kind(tail[:16])})"))


def _gif(data: bytes, findings: list):
    texts = _strings(data, 10)
    _check_text(texts, findings)


def lsb_check(path: str, max_pixels: int = 4_000_000) -> list:
    """Nutzlast in den niederwertigen Bits, nur wenn PIL und numpy da sind.

    In reinem Bildrauschen ist ein Lauf von 24 druckbaren Zeichen praktisch
    ausgeschlossen, bei 12 waere jeder Zufallstreffer ein Fehlalarm.
    """
    try:
        import numpy as np
        from PIL import Image
    except ImportError:
        return []
    try:
        im = Image.open(path)
        if im.width * im.height > max_pixels:
            return []
        arr = np.asarray(im.convert("RGB"))
    except Exception:                                # noqa: BLE001
        return []
    findings = []
    bits = arr & 1
    for ci, name in enumerate("RGB"):
        raw = np.packbits(bits[:, :, ci].astype(np.uint8)).tobytes()
        for s in _strings(raw, 24):
            if sum(c.isalpha() or c == " " for c in s) / len(s) > 0.6:
                findings.append(("high", f"druckbarer Lauf im {name}-LSB: {s[:80]!r}"))
                _check_text([s], findings)
    return findings


def scan_bytes(data: bytes, path: str = "") -> list:
    """Prueft einen Speicherblock. Rueckgabe: [(severity, detail), ...]."""
    findings: list = []
    kind = _kind(data[:16])
    ext = os.path.splitext(path)[1].lower()
    if path and kind != "unbekannt" and ext and not ext.startswith("." + kind[:3]):
        if not (kind == "jpeg" and ext in (".jpg", ".jpeg")):
            findings.append(("medium", f"Endung {ext} passt nicht zum Inhalt ({kind})"))
    try:
        if kind == "png":
            _png(data, findings)
        elif kind == "jpeg":
            _jpeg(data, findings)
        elif kind == "gif":
            _gif(data, findings)
    except (struct.error, IndexError):
        findings.append(("low", "Datei endet mitten in einem Segment"))
    return findings


class ImageContentMonitor:
    """Sammelt Bilder von zwei Quellen und meldet nur solche mit Inhalt.

    Quelle 1: Bilddateien, die ein ueberwachter Prozess gerade offen hat.
    Quelle 2: Bilder in den Watch-Ordnern, die seit dem letzten Durchlauf
              dazugekommen sind.

    Ein Cache nach Pfad, mtime und Groesse verhindert, dass dasselbe Bild
    alle 30 Sekunden erneut gelesen wird.
    """

    def __init__(self, watch_dirs=None, cache_path=None, max_bytes=12 * 1024 * 1024):
        self.watch_dirs = [str(Path(d).expanduser()) for d in (watch_dirs or [])]
        self.cache_path = Path(cache_path) if cache_path else None
        self.max_bytes = max_bytes
        self.cache = self._load_cache()
        self.last_scan = time.time() - 60
        self.seen = 0
        # Die LSB-Pruefung dekodiert Pixel und ist damit der teuerste Teil.
        # Pro Durchlauf hoechstens ein paar Bilder, der Rest kommt beim
        # naechsten Mal dran oder von Hand mit img-scan.py.
        self.lsb_budget = 4

    # ---------------------------------------------------------------- Cache
    def _load_cache(self) -> dict:
        if self.cache_path and self.cache_path.exists():
            try:
                return json.loads(self.cache_path.read_text())
            except (ValueError, OSError):
                return {}
        return {}

    def _save_cache(self):
        if not self.cache_path:
            return
        if len(self.cache) > 2000:                      # aelteste zuerst raus
            keep = dict(list(self.cache.items())[-1500:])
            self.cache = keep
        try:
            self.cache_path.parent.mkdir(parents=True, exist_ok=True)
            tmp = self.cache_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(self.cache))
            tmp.replace(self.cache_path)
        except OSError:
            pass

    def _key(self, path: str, st: os.stat_result) -> str:
        return f"{path}|{st.st_mtime_ns}|{st.st_size}"

    # ---------------------------------------------------------------- Pruefen
    def _check_file(self, path: str, pid: int, name: str) -> list:
        try:
            st = os.stat(path)
        except OSError:
            return []
        key = self._key(path, st)
        cached = self.cache.get(key)
        if cached is None:
            if st.st_size > self.max_bytes:
                self.cache[key] = {"risk": "low", "details": [], "skipped": "zu gross"}
                return []
            try:
                with open(path, "rb") as fh:
                    data = fh.read(self.max_bytes)
            except OSError:
                return []
            self.seen += 1
            raw = scan_bytes(data, path)
            # Nur wenn der Container sauber war, lohnt die Pixel-Ebene.
            if not any(s == "high" for s, _ in raw) and self.lsb_budget > 0 \
                    and path.lower().endswith((".png", ".jpg", ".jpeg", ".bmp", ".webp")) \
                    and st.st_size <= 6 * 1024 * 1024:
                self.lsb_budget -= 1
                raw += lsb_check(path)
            rank = {"high": 3, "medium": 2, "low": 1}
            risk = max([rank[s] for s, _ in raw], default=0)
            cached = {
                "risk": {3: "high", 2: "medium", 1: "low", 0: "none"}[risk],
                "details": [d for s, d in raw if s != "low"],
            }
            self.cache[key] = cached
        if cached.get("risk") in ("high", "medium") and cached.get("details"):
            return [ContentFinding(
                pid=pid,
                process_name=name,
                file_path=path,
                risk_level=cached["risk"],
                evidence=cached["details"][:5],
            )]
        return []

    def scan(self, processes=None) -> list:
        findings, seen_paths = [], set()
        self.lsb_budget = 4

        # 1. offene Bilddateien der ueberwachten Prozesse
        for p in processes or []:
            try:
                import psutil
                proc = psutil.Process(p.pid)
                for f in proc.open_files():
                    low = f.path.lower()
                    if low.endswith(IMAGE_EXT) and f.path not in seen_paths:
                        seen_paths.add(f.path)
                        findings += self._check_file(f.path, p.pid, p.name)
            except Exception:                            # noqa: BLE001
                continue

        # 2. neue Bilder in den Watch-Ordnern
        since = self.last_scan - 5
        for d in self.watch_dirs:
            try:
                entries = os.scandir(d)
            except OSError:
                continue
            with entries:
                for e in entries:
                    try:
                        if not e.is_file(follow_symlinks=False):
                            continue
                        if not e.name.lower().endswith(IMAGE_EXT):
                            continue
                        if e.stat().st_mtime < since:
                            continue
                    except OSError:
                        continue
                    if e.path in seen_paths:
                        continue
                    seen_paths.add(e.path)
                    findings += self._check_file(e.path, 0, "filesystem")

        self.last_scan = time.time()
        self._save_cache()
        return findings

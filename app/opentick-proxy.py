#!/usr/bin/env python3
"""OpenTick data proxy for the OpenTick-Proxmox installer.

Serves a small same-origin JSON API under /ot-api/ (nginx -> 127.0.0.1:8091)
for symbol search, candles and quotes of stocks/ETFs/indices via the keyless
public endpoints of stockanalysis.com. Crypto pairs come directly from Binance
in the browser, so this proxy only handles non-Binance symbols.

Endpoints (prefix /ot-api is optional):
  GET /health
  GET /search?q=apple
  GET /candles?symbol=AAPL&tf=1d&limit=1500      tf: 1m 5m 15m 30m 1h 4h 1d 1w
  GET /quotes?symbols=AAPL,ETR-SAP
"""
from __future__ import annotations

import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SA_BASE = "https://stockanalysis.com/api"
UA = (
    "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/131.0 Safari/537.36"
)
PORT = int(os.environ.get("OT_API_PORT", "8091"))
SYMBOL_RE = re.compile(r"^[A-Z0-9._-]{1,24}$")

# tf -> (stockanalysis chart range, resample step in seconds or None)
TF_MAP = {
    "1m": ("1D", None),   # 1-minute candles of the latest session
    "5m": ("5D", None),   # 5-minute candles of the last 5 sessions
    "15m": ("5D", 900),
    "30m": ("5D", 1800),
    "1h": ("5D", 3600),
    "4h": ("5D", 14400),
    "1d": ("5Y", None),
    "1w": ("5Y", 604800),
}

_cache: dict[tuple, tuple[float, object]] = {}
_lock = threading.Lock()


def cache_get(key: tuple):
    with _lock:
        item = _cache.get(key)
        if item and item[0] > time.time():
            return item[1]
        if item:
            _cache.pop(key, None)
    return None


def cache_set(key: tuple, ttl: float, value) -> None:
    with _lock:
        if len(_cache) > 3000:
            _cache.clear()
        _cache[key] = (time.time() + ttl, value)


def fetch_json(url: str, timeout: float = 10.0):
    req = urllib.request.Request(
        url,
        headers={
            "User-Agent": UA,
            "Accept": "application/json",
            "Referer": "https://stockanalysis.com/",
        },
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read()
    return json.loads(raw.decode("utf-8"))


def clean_symbol(value: str) -> str:
    sym = (value or "").strip().upper()
    return sym if SYMBOL_RE.match(sym) else ""


def sa_charts(db: str, rng: str) -> list[dict]:
    """OHLCV bars for one stockanalysis chart range (1D/5D/1Y/5Y/...)."""
    key = ("chart", db, rng)
    hit = cache_get(key)
    if hit is not None:
        return hit
    url = f"{SA_BASE}/charts/s/{urllib.parse.quote(db, safe='')}/{rng}/c"
    payload = fetch_json(url)
    data = payload.get("data") if isinstance(payload, dict) else None
    if not isinstance(data, list):
        raise ValueError("Ungueltige Chart-Antwort")
    bars: list[dict] = []
    for row in data:
        if not isinstance(row, dict):
            continue
        try:
            t = int(row["t"])
            c = float(row["c"])
            o = float(row.get("o", c))
            h = float(row.get("h", max(o, c)))
            l = float(row.get("l", min(o, c)))
            v = float(row.get("v") or 0)
        except (KeyError, TypeError, ValueError):
            continue
        if t > 10**12:
            t //= 1000
        if c <= 0 or t <= 0:
            continue
        if h < max(o, c):
            h = max(o, c)
        if l > min(o, c):
            l = min(o, c)
        if l <= 0:
            l = min(o, c)
        bars.append({"t": t, "o": o, "h": h, "l": l, "c": c, "v": v})
    bars.sort(key=lambda b: b["t"])
    cache_set(key, 30 if rng in ("1D", "5D") else 600, bars)
    return bars


def resample(bars: list[dict], step: int) -> list[dict]:
    out: list[dict] = []
    offset = 3 * 86400 if step == 604800 else 0  # weeks start on Monday (1970-01-01 was Thursday)
    for b in bars:
        bucket = ((b["t"] - offset) // step) * step + offset
        if out and out[-1]["t"] == bucket:
            last = out[-1]
            if b["h"] > last["h"]:
                last["h"] = b["h"]
            if b["l"] < last["l"]:
                last["l"] = b["l"]
            last["c"] = b["c"]
            last["v"] += b.get("v", 0)
        else:
            out.append({"t": bucket, "o": b["o"], "h": b["h"], "l": b["l"], "c": b["c"], "v": b.get("v", 0)})
    return out


def candles_for(db: str, tf: str, limit: int) -> list[dict]:
    rng, step = TF_MAP[tf]
    bars = sa_charts(db, rng)
    bars = resample(bars, step) if step else [dict(b) for b in bars]
    if limit > 0:
        bars = bars[-limit:]
    return bars


def sa_quote(db: str) -> dict | None:
    key = ("quote", db)
    hit = cache_get(key)
    if hit is not None:
        return hit
    quote = None
    try:
        payload = fetch_json(f"{SA_BASE}/quotes/s/{urllib.parse.quote(db, safe='')}")
        data = payload.get("data") if isinstance(payload, dict) else None
        if isinstance(data, dict) and data.get("p") is not None:
            ts_raw = data.get("ts")
            ts = int(float(ts_raw) / 1000) if ts_raw else 0
            quote = {
                "last": float(data.get("p")),
                "changePct": float(data.get("cp") or 0),
                "ts": ts,
                "open": data.get("o"),
                "high": data.get("h"),
                "low": data.get("l"),
                "prevClose": data.get("cl"),
                "volume": data.get("v"),
                "exchange": data.get("ex") or "",
                "marketState": data.get("ms") or "",
            }
    except Exception:
        quote = None
    if not quote:
        try:
            bars = sa_charts(db, "1D")
            if bars:
                last = bars[-1]
                last_close = last["c"]
                prev = 0.0
                try:
                    daily = sa_charts(db, "5Y")
                    if len(daily) >= 2:
                        prev = daily[-2]["c"]
                    elif daily:
                        prev = daily[-1]["o"]
                except Exception:
                    prev = 0.0
                if not prev:
                    prev = last["o"]
                change = ((last_close - prev) / prev * 100) if prev else 0.0
                quote = {
                    "last": last_close,
                    "changePct": change,
                    "ts": last["t"] + 59,
                    "high": last["h"],
                    "low": last["l"],
                    "open": last["o"],
                    "prevClose": prev,
                    "volume": last.get("v", 0),
                    "exchange": "",
                    "marketState": "",
                }
        except Exception:
            quote = None
    if quote:
        cache_set(key, 5, quote)
    return quote


def sa_search(query: str) -> list[dict]:
    key = ("search", query.lower())
    hit = cache_get(key)
    if hit is not None:
        return hit
    payload = fetch_json(f"{SA_BASE}/search?q={urllib.parse.quote(query)}")
    data = payload.get("data") if isinstance(payload, dict) else []
    results: list[dict] = []
    for item in data or []:
        if not isinstance(item, dict):
            continue
        kind = item.get("t")
        subtype = item.get("st")
        if kind not in ("s", "e") and not (kind == "sy" and subtype in ("s", "e")):
            continue
        db = str(item.get("id") or "").strip().upper()
        if not SYMBOL_RE.match(db):
            continue
        path = str(item.get("s") or "")
        exchange = path.split("/", 1)[0].upper() if "/" in path else "US"
        typ = "ETF" if (kind == "e" or subtype == "e") else "Aktie"
        results.append(
            {
                "symbol": db.replace("-", ":"),
                "dbSymbol": db,
                "name": str(item.get("n") or db).strip(),
                "exchange": exchange,
                "type": typ,
                "source": "stock",
                "base": db.replace("-", ":"),
                "quote": "USD" if exchange == "US" else "",
            }
        )
        if len(results) >= 20:
            break
    cache_set(key, 300, results)
    return results


class Handler(BaseHTTPRequestHandler):
    server_version = "OpenTickProxy/1.0"
    protocol_version = "HTTP/1.1"

    def log_message(self, fmt, *args):  # concise journald lines
        sys.stderr.write("%s %s\n" % (self.log_date_time_string(), fmt % args))

    def _json(self, status: int, payload: dict) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _error(self, status: int, message: str) -> None:
        self._json(status, {"ok": False, "error": message})

    def do_HEAD(self):  # noqa: N802
        self.do_GET()

    def do_GET(self):  # noqa: N802
        parsed = urllib.parse.urlparse(self.path)
        path = parsed.path
        if path.startswith("/ot-api/"):
            path = path[len("/ot-api"):]
        query = urllib.parse.parse_qs(parsed.query, keep_blank_values=False)

        def one(name: str) -> str:
            vals = query.get(name) or [""]
            return vals[0].strip()

        try:
            if path == "/health":
                self._json(200, {"ok": True, "service": "opentick-api"})
                return
            if path == "/search":
                q = one("q")[:64]
                if not q:
                    self._json(200, {"ok": True, "results": []})
                    return
                results = sa_search(q)
                self._json(200, {"ok": True, "results": results})
                return
            if path == "/candles":
                db = clean_symbol(one("symbol"))
                tf = one("tf") or "1d"
                if not db:
                    self._error(400, "Parameter 'symbol' fehlt oder ist ungueltig")
                    return
                if tf not in TF_MAP:
                    self._error(400, "Parameter 'tf' ungueltig (1m 5m 15m 30m 1h 4h 1d 1w)")
                    return
                try:
                    limit = int(one("limit") or "1500")
                except ValueError:
                    limit = 1500
                limit = max(10, min(5000, limit))
                bars = candles_for(db, tf, limit)
                self._json(200, {"ok": True, "symbol": db, "tf": tf, "candles": bars})
                return
            if path == "/quotes":
                raw = one("symbols")
                symbols = []
                for part in raw.split(","):
                    sym = clean_symbol(part)
                    if sym and sym not in symbols:
                        symbols.append(sym)
                symbols = symbols[:30]
                if not symbols:
                    self._json(200, {"ok": True, "quotes": {}})
                    return
                quotes = {}
                for sym in symbols:
                    try:
                        q = sa_quote(sym)
                    except Exception:
                        q = None
                    if q:
                        quotes[sym] = q
                self._json(200, {"ok": True, "quotes": quotes})
                return
            self._error(404, "Unbekannter Endpunkt")
        except urllib.error.HTTPError as exc:
            self._error(502, f"Datenquelle HTTP {exc.code}")
        except (urllib.error.URLError, TimeoutError, OSError) as exc:
            self._error(502, f"Datenquelle nicht erreichbar: {exc}")
        except ValueError as exc:
            self._error(502, f"Datenquelle antwortet unerwartet: {exc}")
        except Exception as exc:  # never leak a traceback to the client
            self._error(500, f"Interner Fehler: {type(exc).__name__}")


class Server(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True


def main() -> None:
    host = os.environ.get("OT_API_HOST", "127.0.0.1")
    httpd = Server((host, PORT), Handler)
    sys.stderr.write(f"opentick-api listening on http://{host}:{PORT}\n")
    sys.stderr.flush()
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        httpd.server_close()


if __name__ == "__main__":
    main()

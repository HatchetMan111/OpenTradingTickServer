#!/usr/bin/env python3
"""Mobiler UI-Check für die OpenTick-Browser-App (Playwright/Chromium).

Prüft eine laufende Instanz bei 320 / 360 / 375 / 390 / 414 / 430 px in mehreren
UI-Zuständen (Start, Symbol-Menü, Indikator-Menü, Sidebar-Tabs, Footer-Tabs,
Order-Typ LIMIT, Symbolsuche-Modal, Suchtreffer):
  - kein horizontales Scrollen (scrollWidth ≤ innerWidth, scrollX bleibt 0)
  - html/body: overflow-x: clip, overscroll-behavior-x: none
  - innere horizontale Scroller: overscroll-behavior-x: contain
  - sichtbare Eingabefelder ≥ 16px Schrift (kein iOS-Safari-Auto-Zoom)
  - sichtbare Touch-Ziele (Buttons/Links/Menüzeilen) ≥ 40px hoch
  - keine JS-Fehler auf der Seite
Screenshots (optional) landen in $SHOTS_DIR.

Usage:
  BASE_URL=http://10.120.1.50:8080 SHOTS_DIR=/tmp/ot-shots python3 harness/ui_check.py
"""

from __future__ import annotations

import os
import sys

from playwright.sync_api import sync_playwright

BASE = os.environ.get("BASE_URL", "http://127.0.0.1:8080").rstrip("/")
SHOTS = os.environ.get("SHOTS_DIR", "")
WIDTHS = [320, 360, 375, 390, 414, 430]

# Zustand → Klick-Selektoren (per evaluate geklickt, damit keine Playwright-Timeouts entstehen)
STATES = [
    ("initial", []),
    ("symbol-menu", ["#symBtn"]),
    ("indicator-menu", ["#indBtn"]),
    ("depth-tab", ["#sideTabs button[data-p='domPane']"]),
    ("watchlist-tab", ["#sideTabs button[data-p='watch']"]),
    ("orders-tab", ["#botTabs button[data-p='bOrd']"]),
    ("history-tab", ["#botTabs button[data-p='bHist']"]),
    ("alerts-tab", ["#botTabs button[data-p='bAlerts']"]),
    ("limit-order", ["#tkKinds button[data-k='LIMIT']"]),
    ("search-modal", ["#otxSearchBtn"]),
    ("search-results", ["#otxSearchBtn", "type:apple"]),
]

CHECK_JS = r"""
() => {
  const iw = window.innerWidth;
  const de = document.documentElement;
  const body = document.body;
  const out = {
    iw,
    scrollWidth: de.scrollWidth,
    bodyScrollWidth: body.scrollWidth,
    scrollX: 0,
    htmlOverflowX: getComputedStyle(de).overflowX,
    htmlOverscrollX: getComputedStyle(de).overscrollBehaviorX,
    smallInputs: [],
    overflowing: [],
    smallTargets: [],
    badScrollers: [],
  };
  window.scrollTo(200, 0);
  out.scrollX = window.scrollX;

  const visible = (el) => {
    const r = el.getBoundingClientRect();
    if (r.width === 0 || r.height === 0) return false;
    const cs = getComputedStyle(el);
    return cs.visibility !== "hidden" && cs.display !== "none" && parseFloat(cs.opacity) > 0;
  };

  for (const el of document.querySelectorAll("input, select, textarea")) {
    if (!visible(el)) continue;
    if (el.type === "checkbox" || el.type === "radio" || el.type === "hidden") continue;
    const fs = parseFloat(getComputedStyle(el).fontSize);
    if (fs < 16) out.smallInputs.push({ id: el.id, fontSize: fs });
  }

  const inScroller = (el) => {
    let p = el.parentElement;
    while (p && p !== document.body) {
      const cs = getComputedStyle(p);
      if (["auto", "scroll"].includes(cs.overflowX) && p.scrollWidth > p.clientWidth + 1) return true;
      p = p.parentElement;
    }
    return false;
  };

  const clippedByAncestor = (el) => {
    let p = el.parentElement;
    while (p && p !== document.documentElement) {
      const cs = getComputedStyle(p);
      if (["hidden", "clip"].includes(cs.overflowX)) return true;
      p = p.parentElement;
    }
    return false;
  };

  for (const el of document.querySelectorAll("body *")) {
    if (!visible(el)) continue;
    const r = el.getBoundingClientRect();
    if (r.right > iw + 0.5 || r.left < -0.5) {
      if (!inScroller(el) && !clippedByAncestor(el)) {
        out.overflowing.push({
          tag: el.tagName,
          id: el.id,
          cls: (el.className || "").toString().slice(0, 50),
          left: Math.round(r.left),
          right: Math.round(r.right),
        });
      }
    }
  }

  for (const el of document.querySelectorAll("body *")) {
    if (!visible(el)) continue;
    const cs = getComputedStyle(el);
    if (["auto", "scroll"].includes(cs.overflowX) && el.scrollWidth > el.clientWidth + 1) {
      if (cs.overscrollBehaviorX !== "contain") {
        out.badScrollers.push({
          tag: el.tagName,
          cls: (el.className || "").toString().slice(0, 50),
          overscroll: cs.overscrollBehaviorX,
        });
      }
    }
  }

  for (const el of document.querySelectorAll("button, a[href], .menu .row, .ind-menu label")) {
    if (!visible(el)) continue;
    const r = el.getBoundingClientRect();
    if (r.height < 40) {
      out.smallTargets.push({
        tag: el.tagName,
        id: el.id,
        cls: (el.className || "").toString().slice(0, 40),
        text: (el.textContent || "").trim().slice(0, 24),
        h: Math.round(r.height),
      });
    }
  }
  return out;
}
"""


def main() -> int:
    errors: list[str] = []
    if SHOTS:
        os.makedirs(SHOTS, exist_ok=True)

    with sync_playwright() as p:
        browser = p.chromium.launch(headless=True)
        ctx = browser.new_context(
            viewport={"width": 390, "height": 844},
            is_mobile=True,
            has_touch=True,
            device_scale_factor=3,
        )
        page = ctx.new_page()
        js_errors: list[str] = []
        page.on("pageerror", lambda e: js_errors.append(str(e)))

        page.goto(BASE + "/", wait_until="load", timeout=30000)
        # Warten, bis die Engine verbunden ist (LIVE · BINANCE DATA / DEMO · SIMULATED DATA)
        page.wait_for_function(
            "() => { const m = document.getElementById('mode'); return m && /LIVE|DEMO/.test(m.textContent); }",
            timeout=20000,
        )
        page.wait_for_timeout(800)
        mode = page.locator("#mode").inner_text().strip()
        print(f"Modus: {mode} | Ziel: {BASE}")

        for state, clicks in STATES:
            if state != "initial":
                page.reload(wait_until="load", timeout=30000)
                page.wait_for_function(
                    "() => { const m = document.getElementById('mode'); return m && /LIVE|DEMO/.test(m.textContent); }",
                    timeout=20000,
                )
                page.wait_for_timeout(400)
                # Creator-Popup schließen, damit es die Zustände nicht verdeckt
                page.evaluate("() => { const m = document.getElementById('maker'); if (m) m.classList.remove('open'); }")
                for sel in clicks:
                    if sel.startswith("type:"):
                        query = sel.split(":", 1)[1]
                        page.evaluate(
                            """(q) => {
                                const el = document.getElementById('otxInput');
                                if (!el) return;
                                el.value = q;
                                el.dispatchEvent(new Event('input', { bubbles: true }));
                            }""",
                            query,
                        )
                        try:
                            page.wait_for_selector(".otx-row", timeout=15000)
                        except Exception:
                            errors.append(f"{state}: keine Suchtreffer für '{query}'")
                            print(f"[FAIL] {state} :: keine Suchtreffer für '{query}'")
                        page.wait_for_timeout(250)
                    else:
                        page.evaluate(
                            "(s) => { const el = document.querySelector(s); if (el) el.click(); }",
                            sel,
                        )
                        page.wait_for_timeout(250)

            for width in WIDTHS:
                page.set_viewport_size({"width": width, "height": 844})
                page.wait_for_timeout(120)
                res = page.evaluate(CHECK_JS)
                problems: list[str] = []
                if res["scrollWidth"] > width + 1 or res["bodyScrollWidth"] > width + 1:
                    problems.append(
                        f"horizontal overflow: doc={res['scrollWidth']} body={res['bodyScrollWidth']} (vw={width})"
                    )
                if res["scrollX"] != 0:
                    problems.append(f"scrollX={res['scrollX']}")
                if res["htmlOverflowX"] != "clip":
                    problems.append(f"html overflow-x={res['htmlOverflowX']}")
                if res["htmlOverscrollX"] != "none":
                    problems.append(f"overscroll-behavior-x={res['htmlOverscrollX']}")
                if res["smallInputs"]:
                    problems.append(f"inputs <16px: {res['smallInputs'][:4]}")
                if res["overflowing"]:
                    problems.append(f"overflowing: {res['overflowing'][:4]}")
                if res["badScrollers"]:
                    problems.append(f"scroller ohne contain: {res['badScrollers'][:3]}")
                if res["smallTargets"]:
                    problems.append(f"Touch-Ziele <40px: {res['smallTargets'][:6]}")
                label = f"[{'OK  ' if not problems else 'FAIL'}] {state} @ {width}px"
                if problems:
                    errors.append(f"{state}@{width}: " + " | ".join(problems))
                    print(label + " :: " + " | ".join(problems))
                else:
                    print(label)

            if SHOTS and state in ("initial", "symbol-menu", "indicator-menu", "limit-order", "search-modal", "search-results"):
                page.set_viewport_size({"width": 390, "height": 844})
                page.wait_for_timeout(150)
                page.screenshot(path=os.path.join(SHOTS, f"{state}-390.png"))
                page.set_viewport_size({"width": 320, "height": 844})
                page.wait_for_timeout(150)
                page.screenshot(path=os.path.join(SHOTS, f"{state}-320.png"))

        if js_errors:
            errors.append(f"JS-Fehler: {js_errors[:3]}")
            print(f"JS-Fehler: {js_errors[:3]}")
        browser.close()

    print(f"\nErgebnis: {len(STATES)} Zustände × {len(WIDTHS)} Breiten, {len(errors)} Problem(e)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())

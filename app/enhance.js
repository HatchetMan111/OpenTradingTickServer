/* OpenTick-Proxmox enhancement v1: dynamic symbol search (stocks/ETFs via /ot-api, all Binance USDT pairs). */
(function () {
  'use strict';
  if (typeof window === 'undefined' || typeof document === 'undefined') return;
  const OT = window.OT;
  if (!OT || OT.__otxEnhanced) return;
  OT.__otxEnhanced = true;

  const API_BASE = '/ot-api';
  const LS_EXTRA = 'opentick.extraSymbols';
  const LS_SYMBOL = 'opentick.symbol';
  const LS_BINANCE = 'opentick.binanceSymbols';
  const BINANCE_PRICE_URL = 'https://data-api.binance.vision/api/v3/ticker/price';
  const STOCK_POLL_MS = 10000;

  const httpJson = async (path, timeoutMs = 12000) => {
    const ctl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = ctl ? setTimeout(() => ctl.abort(), timeoutMs) : null;
    try {
      const res = await fetch(API_BASE + path, {
        headers: { Accept: 'application/json' },
        signal: ctl ? ctl.signal : undefined,
      });
      const j = await res.json().catch(() => ({}));
      if (!res.ok || j.ok === false) throw new Error(j.error || ('Server HTTP ' + res.status));
      return j;
    } finally {
      if (timer) clearTimeout(timer);
    }
  };

  const loadExtraDefs = () => {
    try {
      const v = JSON.parse(localStorage.getItem(LS_EXTRA) || '[]');
      return Array.isArray(v) ? v.filter((d) => d && d.id && d.symbol && (d.dbSymbol || d.pair)) : [];
    } catch (_) {
      return [];
    }
  };
  const saveExtraDefs = (defs) => {
    try { localStorage.setItem(LS_EXTRA, JSON.stringify(defs)); } catch (_) { /* storage off */ }
  };

  function cryptoTick(price) {
    const p = Number(price);
    if (!(p > 0)) return 0.01;
    const dec = Math.min(6, Math.max(2, Math.ceil(-Math.log10(p)) + 4));
    return Math.pow(10, -dec);
  }

  // Binance USDT symbol catalogue (prices included), cached 6h in localStorage.
  let _binanceList = null;
  async function binanceCatalogue() {
    if (_binanceList) return _binanceList;
    try {
      const raw = JSON.parse(localStorage.getItem(LS_BINANCE) || 'null');
      if (raw && Array.isArray(raw.list) && raw.list.length > 50 && Date.now() - raw.at < 6 * 3600 * 1000) {
        _binanceList = raw.list;
        return _binanceList;
      }
    } catch (_) { /* ignore */ }
    const ctl = typeof AbortController !== 'undefined' ? new AbortController() : null;
    const timer = ctl ? setTimeout(() => ctl.abort(), 9000) : null;
    try {
      const res = await fetch(BINANCE_PRICE_URL, ctl ? { signal: ctl.signal } : undefined);
      if (!res.ok) throw new Error('Binance HTTP ' + res.status);
      const arr = await res.json();
      const list = (Array.isArray(arr) ? arr : [])
        .filter((x) => x && typeof x.symbol === 'string' && x.symbol.endsWith('USDT') && Number(x.price) > 0)
        .map((x) => ({ symbol: x.symbol, base: x.symbol.slice(0, -4), price: Number(x.price) }))
        .sort((a, b) => a.symbol.localeCompare(b.symbol));
      if (list.length) {
        _binanceList = list;
        try { localStorage.setItem(LS_BINANCE, JSON.stringify({ at: Date.now(), list })); } catch (_) { /* ignore */ }
      }
      return list;
    } catch (_) {
      try {
        const raw = JSON.parse(localStorage.getItem(LS_BINANCE) || 'null');
        if (raw && Array.isArray(raw.list)) return raw.list;
      } catch (_) { /* ignore */ }
      return [];
    } finally {
      if (timer) clearTimeout(timer);
    }
  }

  function enhance(be) {
    if (be.__otx) return be;
    const live = be.source === 'binance';
    const otx = {
      live: live,
      change: {},
      inflight: new Map(),
      cache: live ? be.cache : new Map(),
      defs: loadExtraDefs(),
      pollTimer: null,
    };
    be.__otx = otx;
    const cache = otx.cache;

    if (live) {
      const origOpenStream = be.openStream.bind(be);
      be.openStream = function () {
        const all = this.markets;
        this.markets = all.filter((m) => !m.otSource || m.otSource === 'binance');
        try { return origOpenStream(); } finally { this.markets = all; }
      };
    }
    const origEnsure = typeof be.ensure === 'function' ? be.ensure.bind(be) : null;
    const origIngest = be.ingest.bind(be);
    const origNextPrice = be.nextPrice.bind(be);
    const origDom = be.dom.bind(be);
    const origBarsFor = be.barsFor.bind(be);
    const origCandles = be.candles.bind(be);
    const origChange24 = be.change24h.bind(be);

    const ttlFor = (tf) => (tf === '1d' || tf === '1w') ? 600000 : 30000;

    function stockBars(m, tf, cutoff) {
      const c = cache.get(`${m.inst.id}|${tf}`);
      let bars = c && c.bars ? c.bars.map((b) => ({ ...b })) : [];
      if (cutoff != null) bars = bars.filter((b) => b.t <= cutoff);
      return bars;
    }

    async function ensureStock(m, tf, force) {
      const key = `${m.inst.id}|${tf}`;
      const have = cache.get(key);
      if (have && !force && Date.now() - have.at < ttlFor(tf)) return;
      if (otx.inflight.has(key)) return otx.inflight.get(key);
      const p = httpJson(`/candles?symbol=${encodeURIComponent(m.dbSymbol)}&tf=${encodeURIComponent(tf)}&limit=1500`)
        .then((j) => {
          const bars = (j.candles || [])
            .map((b) => ({ t: +b.t, o: +b.o, h: +b.h, l: +b.l, c: +b.c, v: +b.v || 0 }))
            .filter((b) => Number.isFinite(b.t) && Number.isFinite(b.o) && Number.isFinite(b.h) && Number.isFinite(b.l) && Number.isFinite(b.c) && b.c > 0)
            .sort((a, b) => a.t - b.t);
          if (!bars.length) throw new Error('Keine Kursdaten für ' + m.dbSymbol);
          cache.set(key, { bars: bars, at: Date.now() });
        })
        .catch((e) => {
          if (!have) throw e;
          have.at = Date.now() - ttlFor(tf) / 2;
        })
        .finally(() => otx.inflight.delete(key));
      otx.inflight.set(key, p);
      return p;
    }

    be.ensure = function (m, tf, force = false, timeoutMs = 8000) {
      if (m.otSource === 'stock') return ensureStock(m, tf, force);
      if (origEnsure) return origEnsure(m, tf, force, timeoutMs);
      return Promise.resolve();
    };
    be.ingest = function (m, tSec, price, vol) {
      if (m.otSource === 'stock') return;
      return origIngest(m, tSec, price, vol);
    };
    be.nextPrice = function (m) {
      if (m.otSource === 'stock') return { price: m.last, vol: 0 };
      return origNextPrice(m);
    };
    be.dom = async function (sym, levels = 12) {
      const m = this.market(sym);
      if (m.otSource === 'stock') {
        return OT.syntheticBook(sym, OT.toMicro(m.last), OT.toMicro(m.inst.tick), Math.min(50, Math.max(1, levels)));
      }
      return origDom(sym, levels);
    };
    be.barsFor = function (m, tf, cutoff) {
      if (m.otSource === 'stock') return stockBars(m, tf, cutoff);
      return origBarsFor(m, tf, cutoff);
    };
    be.candles = async function (q) {
      const m = this.market(q.symbol);
      if (m.otSource === 'stock') {
        const tf = OT.TF_SECS[q.tf] ? q.tf : '1m';
        await ensureStock(m, tf);
        if (m.replay.state !== 'off') await ensureStock(m, m.replay.tf);
      }
      return origCandles(q);
    };
    be.change24h = function (m) {
      if (m.otSource === 'stock') return otx.change[m.inst.id] || 0;
      return origChange24(m);
    };

    function makeMarket(def) {
      const m = {
        inst: {
          id: def.id,
          symbol: def.symbol,
          base: def.base || def.symbol,
          quote: def.quote || 'USD',
          tick: Number(def.tick) > 0 ? Number(def.tick) : 0.01,
          maxLeverage: Number(def.maxLeverage) > 0 ? Number(def.maxLeverage) : 10,
        },
        minutes: [],
        dailyOld: [],
        last: 0,
        replay: new OT.Replay(0),
        replayTime: 0,
        otSource: def.source === 'binance' ? 'binance' : 'stock',
      };
      if (m.otSource === 'binance') m.pair = def.pair;
      else m.dbSymbol = def.dbSymbol;
      return m;
    }

    function findExisting(def) {
      return be.markets.find((m) => {
        if (def.source === 'stock') return m.otSource === 'stock' && m.dbSymbol === def.dbSymbol;
        if (def.source === 'binance') return m.pair === def.pair;
        return false;
      }) || null;
    }

    async function fetchStockQuote(db) {
      try {
        const j = await httpJson(`/quotes?symbols=${encodeURIComponent(db)}`);
        const q = j.quotes && j.quotes[db];
        if (q && Number(q.last) > 0) {
          return { last: Number(q.last), changePct: Number(q.changePct) || 0, ts: Number(q.ts) || 0 };
        }
      } catch (_) { /* ignore */ }
      return null;
    }

    async function initMarket(def) {
      const m = makeMarket(def);
      be.markets.push(m);
      if (live) {
        if (!be.vol) be.vol = {};
        if (!be.change) be.change = {};
        if (!be.book) be.book = {};
        be.vol[m.inst.id] = 0;
        be.change[m.inst.id] = 0;
      }
      try {
        if (m.otSource === 'binance') {
          if (!live) throw new Error('Binance ist nicht erreichbar (Krypto-Live nicht verfügbar)');
          await origEnsure(m, '1m', true, 8000);
          const c = cache.get(`${m.inst.id}|1m`);
          const bars = c && c.bars ? c.bars : [];
          if (!bars.length) throw new Error('Keine Binance-Kerzen für ' + m.pair);
          m.last = bars[bars.length - 1].c;
          try {
            const syms = encodeURIComponent(JSON.stringify([m.pair]));
            const [stats, books] = await Promise.all([
              be.getJson(`/api/v3/ticker/24hr?symbols=${syms}`),
              be.getJson(`/api/v3/ticker/bookTicker?symbols=${syms}`),
            ]);
            const st = Array.isArray(stats) ? stats.find((x) => x.symbol === m.pair) : null;
            const bk = Array.isArray(books) ? books.find((x) => x.symbol === m.pair) : null;
            if (st) be.change[m.inst.id] = +st.priceChangePercent || 0;
            if (bk) be.book[m.inst.id] = { bid: +bk.bidPrice, ask: +bk.askPrice };
          } catch (_) { /* stream delivers stats too */ }
        } else {
          await ensureStock(m, '1d', true);
          const c = cache.get(`${m.inst.id}|1d`);
          const bars = c && c.bars ? c.bars : [];
          if (!bars.length) throw new Error('Keine Kursdaten für ' + m.dbSymbol);
          m.last = bars[bars.length - 1].c;
          const q = await fetchStockQuote(m.dbSymbol);
          if (q) {
            m.last = q.last;
            otx.change[m.inst.id] = q.changePct;
          } else if (bars.length > 1 && bars[bars.length - 2].c > 0) {
            const prev = bars[bars.length - 2].c;
            otx.change[m.inst.id] = ((m.last - prev) / prev) * 100;
          }
          if (m.last < 0.01) m.inst.tick = 0.000001;
          else if (m.last < 1) m.inst.tick = 0.0001;
        }
        if (!(m.last > 0)) throw new Error('Kein Kurs für ' + def.symbol);
        m.tickPrice = m.last;
        be.engine.setLastPrice(m.inst.id, OT.toMicro(m.last));
        return m;
      } catch (e) {
        const idx = be.markets.indexOf(m);
        if (idx >= 0) be.markets.splice(idx, 1);
        throw e;
      }
    }

    function reopenStream() {
      if (!live) return;
      const ws = be.ws;
      if (ws) {
        try { ws.onclose = null; ws.close(); } catch (_) { /* already closed */ }
      }
      be.ws = null;
      try { be.openStream(); } catch (_) { /* stream is best-effort */ }
    }

    async function initSaved() {
      const saved = otx.defs;
      if (!saved.length) return;
      let addedBinance = false;
      let addedAny = false;
      for (const def of saved) {
        if (!def || !def.id || !def.symbol) continue;
        if (findExisting(def)) continue;
        try {
          const m = await initMarket(def);
          addedAny = true;
          if (m.otSource === 'binance') addedBinance = true;
        } catch (e) {
          console.warn('OpenTick: gespeichertes Symbol nicht geladen:', def.symbol, e && e.message ? e.message : e);
        }
      }
      if (addedBinance) reopenStream();
      if (addedAny) startPolling();
    }

    async function pollStocks() {
      const stocks = be.markets.filter((m) => m.otSource === 'stock');
      if (!stocks.length) return;
      const syms = Array.from(new Set(stocks.map((m) => m.dbSymbol)));
      try {
        const j = await httpJson('/quotes?symbols=' + encodeURIComponent(syms.join(',')));
        const quotes = j.quotes || {};
        for (const m of stocks) {
          const q = quotes[m.dbSymbol];
          if (!q) continue;
          const last = Number(q.last);
          if (!(last > 0)) continue;
          m.last = last;
          if (Number.isFinite(Number(q.changePct))) otx.change[m.inst.id] = Number(q.changePct);
          if (live) {
            if (!be.book) be.book = {};
            be.book[m.inst.id] = { bid: last, ask: last };
          }
          const ts = Number(q.ts) > 0 ? Math.floor(Number(q.ts)) : Math.floor(Date.now() / 1000);
          for (const [key, c] of cache) {
            if (!key.startsWith(m.inst.id + '|') || !c || !c.bars || !c.bars.length) continue;
            const tf = key.slice(key.indexOf('|') + 1);
            const step = OT.TF_SECS[tf];
            if (!step) continue;
            const lastBar = c.bars[c.bars.length - 1];
            if (ts < lastBar.t) continue;
            if (ts < lastBar.t + step) {
              if (last > lastBar.h) lastBar.h = last;
              if (last < lastBar.l) lastBar.l = last;
              lastBar.c = last;
            } else if (ts < lastBar.t + step * 60) {
              OT.ingestAligned(c.bars, step, ts, last, 0);
            }
          }
        }
      } catch (_) { /* transient proxy error */ }
    }

    function startPolling() {
      if (otx.pollTimer) return;
      if (!be.markets.some((m) => m.otSource === 'stock')) return;
      otx.pollTimer = setInterval(() => {
        if (document.visibilityState !== 'hidden') pollStocks();
      }, STOCK_POLL_MS);
      document.addEventListener('visibilitychange', () => {
        if (document.visibilityState === 'visible') pollStocks();
      });
      pollStocks();
    }

    be.searchSymbols = async function (query) {
      const q = String(query || '').trim();
      if (!q) return [];
      const stocks = [];
      try {
        const j = await httpJson('/search?q=' + encodeURIComponent(q));
        for (const r of (j.results || [])) {
          if (!r || !r.dbSymbol) continue;
          stocks.push({
            symbol: r.symbol,
            displaySymbol: r.symbol,
            name: r.name || r.symbol,
            exchange: r.exchange || '',
            type: r.type || 'Aktie',
            source: 'stock',
            dbSymbol: r.dbSymbol,
            base: r.base || r.symbol,
            quote: r.quote || 'USD',
            tick: Number(r.tick) > 0 ? Number(r.tick) : 0.01,
          });
        }
      } catch (_) { /* stock search unavailable */ }
      const cryptoTop = [];
      const cryptoRest = [];
      try {
        const list = await binanceCatalogue();
        const uq = q.toUpperCase().replace(/[^A-Z0-9]/g, '');
        if (uq) {
          const hits = [];
          for (const s of list) {
            if (s.symbol.includes(uq) || s.base.includes(uq)) {
              const rank = s.base === uq ? 0 : (s.symbol === uq + 'USDT' ? 0 : (s.symbol.startsWith(uq) ? 1 : 2));
              hits.push({
                symbol: s.symbol,
                displaySymbol: s.symbol,
                name: s.base + ' / USDT · Binance',
                exchange: 'Binance',
                type: 'Krypto',
                source: 'binance',
                pair: s.symbol,
                base: s.base,
                quote: 'USDT',
                last: s.price,
                tick: cryptoTick(s.price),
                _rank: rank,
              });
            }
          }
          hits.sort((a, b) => a._rank - b._rank || a.symbol.length - b.symbol.length || a.symbol.localeCompare(b.symbol));
          for (const h of hits.slice(0, 12)) {
            const rank = h._rank;
            delete h._rank;
            if (rank === 0) cryptoTop.push(h);
            else cryptoRest.push(h);
          }
        }
      } catch (_) { /* Binance catalogue unavailable */ }
      const out = cryptoTop.concat(stocks, cryptoRest);
      const seen = new Set();
      return out.filter((r) => {
        const k = r.source + ':' + (r.dbSymbol || r.pair || r.symbol);
        if (seen.has(k)) return false;
        seen.add(k);
        return true;
      }).slice(0, 40);
    };

    be.addSymbolFromResult = async function (res) {
      if (!res || !res.source) throw new Error('Ungültiges Symbol');
      const existing = findExisting(res);
      if (existing) return { id: existing.inst.id, existed: true };
      const id = Math.max(
        1000,
        ...be.markets.map((m) => Number(m.inst.id) || 0),
        ...otx.defs.map((d) => Number(d.id) || 0)
      ) + 1;
      const basePrice = Number(res.last) || 0;
      const tick = res.source === 'binance' ? cryptoTick(basePrice || 1) : (Number(res.tick) > 0 ? Number(res.tick) : 0.01);
      const def = {
        id: id,
        symbol: res.displaySymbol || res.symbol,
        name: res.name || res.symbol,
        exchange: res.exchange || '',
        type: res.type || '',
        source: res.source,
        dbSymbol: res.source === 'stock' ? String(res.dbSymbol || res.symbol) : undefined,
        pair: res.source === 'binance' ? String(res.pair || res.symbol) : undefined,
        base: res.base || res.symbol,
        quote: res.quote || (res.source === 'binance' ? 'USDT' : 'USD'),
        tick: tick,
        maxLeverage: 10,
      };
      await initMarket(def);
      const same = (d) => d && d.source === def.source &&
        ((def.source === 'stock' && d.dbSymbol === def.dbSymbol) || (def.source === 'binance' && d.pair === def.pair));
      otx.defs = otx.defs.filter((d) => !same(d));
      otx.defs.push(def);
      saveExtraDefs(otx.defs);
      if (live && def.source === 'binance') reopenStream();
      startPolling();
      return { id: id, def: def, existed: false };
    };

    be.removeSymbol = function (id) {
      otx.defs = otx.defs.filter((d) => Number(d.id) !== Number(id));
      saveExtraDefs(otx.defs);
    };

    otx.init = async function () {
      await initSaved();
      startPolling();
    };
    return be;
  }

  const origConnect = OT.connect;
  OT.connect = async function () {
    const be = await origConnect.apply(this, arguments);
    try {
      if (be && typeof be.markets !== 'undefined' && typeof be.engine !== 'undefined') {
        enhance(be);
        await be.__otx.init();
        window.__otxBackend = be;
      }
    } catch (e) {
      console.warn('OpenTick enhancement:', e);
    }
    return be;
  };

  // ---------- UI: search button, symbol-menu row and modal ----------
  let modal = null, inputEl = null, resultsEl = null, statusEl = null, savedEl = null;
  let searchSeq = 0, debounceTimer = null;

  function injectStyles() {
    if (document.getElementById('otxStyle')) return;
    const st = document.createElement('style');
    st.id = 'otxStyle';
    st.textContent = `
.otx-hbtn{padding:4px 8px !important;font-size:14px;line-height:1}
.otx-menu-row{color:var(--accent) !important;font-weight:600}
.otx-modal{position:fixed;inset:0;z-index:300;background:rgba(4,6,10,.72);display:none;align-items:flex-start;justify-content:center;padding:max(12px, env(safe-area-inset-top)) 12px max(12px, env(safe-area-inset-bottom));overflow-y:auto;overscroll-behavior:contain}
.otx-modal.open{display:flex}
.otx-box{width:min(560px,100%);max-height:calc(100dvh - 24px);display:flex;flex-direction:column;background:#12151c;border:1px solid #222836;border-radius:12px;box-shadow:0 20px 60px rgba(0,0,0,.75);color:#d7dce5;font:14px/1.4 Inter,system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;overflow:hidden}
.otx-head{display:flex;align-items:center;justify-content:space-between;padding:8px 8px 8px 14px;border-bottom:1px solid #222836;font-weight:700;font-size:15px}
.otx-close{width:40px;height:40px;min-width:40px;display:grid;place-items:center;border-radius:8px;color:#d7dce5;font-size:16px;flex:none}
.otx-close:hover{background:#171b24}
.otx-body{padding:12px 14px 14px;display:flex;flex-direction:column;gap:10px;min-height:0;overflow-y:auto;overscroll-behavior:contain}
.otx-input{width:100%;min-height:44px;font-size:16px;padding:10px 12px;border-radius:8px;border:1px solid #222836;background:#0c0e13;color:#d7dce5;outline:0;font-family:inherit}
.otx-input:focus{border-color:rgba(22,199,132,.4)}
.otx-status{color:#7d8698;font-size:12px;min-height:16px}
.otx-status.err{color:#ff8a92}
.otx-results{display:flex;flex-direction:column;gap:2px;min-width:0}
.otx-row{display:flex;align-items:center;justify-content:space-between;gap:10px;width:100%;min-height:44px;padding:8px 10px;border-radius:8px;text-align:left;color:#d7dce5;background:transparent;border:0;cursor:pointer}
.otx-row:hover,.otx-row:focus{background:#171b24}
.otx-row:disabled{opacity:.5;cursor:default}
.otx-row-main{display:flex;flex-direction:column;min-width:0;flex:1}
.otx-row-sym{font-family:var(--mono,ui-monospace,monospace);font-weight:700;color:#fff;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.otx-row-name{color:#7d8698;font-size:12px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.otx-row-side{display:flex;align-items:center;gap:6px;flex:none}
.otx-badge{font-size:10px;font-weight:700;padding:2px 6px;border-radius:4px;background:rgba(59,130,246,.13);color:#93b4f5;white-space:nowrap}
.otx-badge.crypto{background:rgba(22,199,132,.13);color:#16c784}
.otx-exch{color:#7d8698;font-size:11px;white-space:nowrap}
.otx-saved{margin-top:4px;border-top:1px solid #222836;padding-top:10px;display:flex;flex-direction:column;gap:6px}
.otx-saved h4{font-size:11px;letter-spacing:.6px;text-transform:uppercase;color:#7d8698;font-weight:700}
.otx-saved-row{display:flex;align-items:center;justify-content:space-between;gap:8px;min-height:40px;font-size:13px;min-width:0}
.otx-saved-row span{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;min-width:0}
.otx-del{min-width:40px;min-height:40px;border-radius:8px;color:#ff8a92;font-size:15px;flex:none}
.otx-del:hover{background:rgba(234,57,67,.11)}
`;
    document.head.appendChild(st);
  }

  function setStatus(text, isErr) {
    if (!statusEl) return;
    statusEl.textContent = text;
    statusEl.className = 'otx-status' + (isErr ? ' err' : '');
  }

  function renderSaved() {
    if (!savedEl) return;
    const be = window.__otxBackend;
    const defs = (be && be.__otx && Array.isArray(be.__otx.defs)) ? be.__otx.defs : loadExtraDefs();
    savedEl.innerHTML = '';
    if (!defs.length) return;
    const h = document.createElement('h4');
    h.textContent = 'Meine Symbole';
    savedEl.appendChild(h);
    for (const d of defs) {
      const row = document.createElement('div');
      row.className = 'otx-saved-row';
      const label = document.createElement('span');
      label.textContent = (d.symbol || '?') + (d.name ? ' – ' + d.name : '');
      const del = document.createElement('button');
      del.type = 'button';
      del.className = 'otx-del';
      del.title = 'Symbol entfernen';
      del.setAttribute('aria-label', 'Symbol entfernen');
      del.textContent = '✕';
      del.addEventListener('click', () => {
        try {
          if (be && typeof be.removeSymbol === 'function') be.removeSymbol(d.id);
          else saveExtraDefs(loadExtraDefs().filter((x) => Number(x.id) !== Number(d.id)));
          let cur = null;
          try { cur = JSON.parse(localStorage.getItem(LS_SYMBOL) || 'null'); } catch (_) { /* ignore */ }
          if (Number(cur) === Number(d.id)) {
            try { localStorage.setItem(LS_SYMBOL, '1'); } catch (_) { /* ignore */ }
          }
          location.reload();
        } catch (_) { /* ignore */ }
      });
      row.appendChild(label);
      row.appendChild(del);
      savedEl.appendChild(row);
    }
  }

  function closeModal() {
    if (modal) modal.classList.remove('open');
  }

  function openModal() {
    createModal();
    modal.classList.add('open');
    renderSaved();
    setTimeout(() => { try { inputEl.focus(); } catch (_) { /* ignore */ } }, 30);
  }

  async function addAndGo(r, row) {
    const be = window.__otxBackend;
    if (!be || typeof be.addSymbolFromResult !== 'function') {
      setStatus('Backend nicht bereit – bitte Seite neu laden.', true);
      return;
    }
    if (row) row.disabled = true;
    setStatus('Lade ' + (r.displaySymbol || r.symbol) + ' …', false);
    try {
      const res = await be.addSymbolFromResult(r);
      try { localStorage.setItem(LS_SYMBOL, JSON.stringify(res.id)); } catch (_) { /* ignore */ }
      setStatus('Öffne ' + (r.displaySymbol || r.symbol) + ' …', false);
      location.reload();
    } catch (e) {
      if (row) row.disabled = false;
      setStatus('Konnte das Symbol nicht laden: ' + (e && e.message ? e.message : e), true);
    }
  }

  async function runSearch() {
    const q = inputEl.value.trim();
    const seq = ++searchSeq;
    if (!q) {
      resultsEl.innerHTML = '';
      setStatus('', false);
      return;
    }
    setStatus('Suche …', false);
    let results = [];
    try {
      const be = window.__otxBackend;
      if (!be || typeof be.searchSymbols !== 'function') throw new Error('Backend nicht bereit');
      results = await be.searchSymbols(q);
    } catch (e) {
      if (seq === searchSeq) setStatus('Suche fehlgeschlagen: ' + (e && e.message ? e.message : e), true);
      return;
    }
    if (seq !== searchSeq) return;
    resultsEl.innerHTML = '';
    if (!results.length) {
      setStatus('Keine Treffer für „' + q + '“.', false);
      return;
    }
    setStatus(results.length + ' Treffer', false);
    for (const r of results) {
      const row = document.createElement('button');
      row.type = 'button';
      row.className = 'otx-row';
      const main = document.createElement('span');
      main.className = 'otx-row-main';
      const sym = document.createElement('span');
      sym.className = 'otx-row-sym';
      sym.textContent = r.displaySymbol || r.symbol;
      const nm = document.createElement('span');
      nm.className = 'otx-row-name';
      nm.textContent = r.name || '';
      main.appendChild(sym);
      main.appendChild(nm);
      const side = document.createElement('span');
      side.className = 'otx-row-side';
      const badge = document.createElement('span');
      badge.className = 'otx-badge' + (r.source === 'binance' ? ' crypto' : '');
      badge.textContent = r.type || (r.source === 'binance' ? 'Krypto' : 'Aktie');
      side.appendChild(badge);
      if (r.exchange) {
        const ex = document.createElement('span');
        ex.className = 'otx-exch';
        ex.textContent = r.exchange;
        side.appendChild(ex);
      }
      row.appendChild(main);
      row.appendChild(side);
      row.addEventListener('click', () => addAndGo(r, row));
      resultsEl.appendChild(row);
    }
  }

  function createModal() {
    if (modal) return;
    injectStyles();
    modal = document.createElement('div');
    modal.id = 'otxModal';
    modal.className = 'otx-modal';
    modal.innerHTML = `
      <div class="otx-box" role="dialog" aria-modal="true" aria-labelledby="otxTitle">
        <div class="otx-head"><span id="otxTitle">Symbol suchen</span><button type="button" class="otx-close" id="otxClose" aria-label="Schließen">✕</button></div>
        <div class="otx-body">
          <input id="otxInput" class="otx-input" type="search" placeholder="Aktie, ETF oder Krypto – z. B. Apple, SAP, DAX, Doge" autocomplete="off" autocapitalize="characters" spellcheck="false" />
          <div id="otxStatus" class="otx-status"></div>
          <div id="otxResults" class="otx-results"></div>
          <div id="otxSaved" class="otx-saved"></div>
        </div>
      </div>`;
    document.body.appendChild(modal);
    inputEl = modal.querySelector('#otxInput');
    resultsEl = modal.querySelector('#otxResults');
    statusEl = modal.querySelector('#otxStatus');
    savedEl = modal.querySelector('#otxSaved');
    modal.addEventListener('click', (e) => { if (e.target === modal) closeModal(); });
    modal.querySelector('#otxClose').addEventListener('click', closeModal);
    inputEl.addEventListener('input', () => {
      clearTimeout(debounceTimer);
      debounceTimer = setTimeout(runSearch, 300);
    });
    inputEl.addEventListener('keydown', (e) => { if (e.key === 'Escape') closeModal(); });
    document.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && modal && modal.classList.contains('open')) closeModal();
    });
  }

  function stockSymbolSelected() {
    const nmEl = document.getElementById('symName');
    const nm = nmEl ? nmEl.textContent : '';
    const be = window.__otxBackend;
    return !!(be && nm && be.markets.some((m) => m.inst.symbol === nm && m.otSource === 'stock'));
  }

  function syncModeLabel() {
    const modeEl = document.getElementById('mode');
    if (!modeEl) return;
    if (stockSymbolSelected()) {
      if (modeEl.textContent === 'LIVE · BINANCE DATA') modeEl.textContent = 'LIVE · STOCK DATA';
    } else if (modeEl.textContent === 'LIVE · STOCK DATA') {
      modeEl.textContent = 'LIVE · BINANCE DATA';
    }
  }

  function initUI() {
    if (document.getElementById('otxSearchBtn')) return;
    injectStyles();
    const modeEl = document.getElementById('mode');
    if (modeEl) {
      new MutationObserver(syncModeLabel).observe(modeEl, { childList: true, characterData: true, subtree: true });
      syncModeLabel();
    }
    const nameEl = document.getElementById('symName');
    if (nameEl) {
      new MutationObserver(syncModeLabel).observe(nameEl, { childList: true, characterData: true, subtree: true });
    }
    setTimeout(syncModeLabel, 500);
    const header = document.querySelector('header');
    if (header) {
      const btn = document.createElement('button');
      btn.id = 'otxSearchBtn';
      btn.type = 'button';
      btn.className = 'hbtn otx-hbtn';
      btn.title = 'Symbol suchen (Aktien, ETFs, Krypto)';
      btn.setAttribute('aria-label', 'Symbol suchen');
      btn.textContent = '🔍';
      const brand = header.querySelector('.brand');
      if (brand && brand.nextSibling) header.insertBefore(btn, brand.nextSibling);
      else header.appendChild(btn);
      btn.addEventListener('click', (e) => {
        e.stopPropagation();
        openModal();
      });
    }
    const menu = document.getElementById('symMenu');
    if (menu) {
      const obs = new MutationObserver(() => {
        if (menu.querySelector('.otx-menu-row')) return;
        if (!menu.children.length) return;
        const row = document.createElement('div');
        row.className = 'row otx-menu-row';
        row.innerHTML = '<span>🔍 Anderes Symbol suchen …</span>';
        row.addEventListener('click', (e) => {
          e.stopPropagation();
          menu.classList.remove('open');
          openModal();
        });
        menu.appendChild(row);
      });
      obs.observe(menu, { childList: true });
    }
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', initUI);
  } else {
    initUI();
  }
})();

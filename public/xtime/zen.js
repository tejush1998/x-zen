// X Zen extras for the topic timeline:
//  - ScrapeAnim: the panel shown while a scrape (or reclassify) runs. Tweets stream in,
//    get pulled into a vortex, and drop into topic rows as the LLM sorts them. It is driven
//    by /api/status (phase, done, total) and eases between polls.
//  - Digest: the "You're caught up" card at the end of the list, and a shareable image of
//    today's topics.

const REPO_URL = "github.com/tejush1998/x-zen";
const reduceMotion = () => window.matchMedia?.("(prefers-reduced-motion: reduce)").matches;

// Topic names as shown: first letter lowercase ("Crypto" → "crypto"), but names that
// start with an acronym ("AI agents", "LLM evals") are left alone. Display only; the
// stored names don't change.
function topicLabel(name) {
  if (!name || !/^\p{Lu}\p{Ll}/u.test(name)) return name;
  return name[0].toLowerCase() + name.slice(1);
}

function cssVar(name, fallback) {
  const v = getComputedStyle(document.body).getPropertyValue(name).trim();
  return v || fallback;
}

/* ------------------------------------------------------------------ scrape panel */

const PHASES = {
  starting: { fetch: "Fetching your For You feed", other: "Reading this batch" },
  "naming topics": "Naming today's topics",
  classifying: "Sorting tweets into topics",
  translating: "Translating non-English tweets",
  "finding events": "Finding today's events",
};
const BINS = 6;

const ScrapeAnim = (() => {
  let root, canvas, ctx, phaseEl, detailEl;
  let running = false; // panel visible and animating
  let raf = 0;
  let last = 0;
  let gen = 0; // bumps when a new job starts, so an older finish() can't close the panel
  const s = {
    kind: "scrape",
    phase: "starting",
    total: 0,
    done: 0,
    shown: 0, // eased progress 0..1 for the bins
    startedAt: 0,
    cards: [],
    dots: [],
    spin: 0,
    bins: [], // { w: share of tweets, vis: 0..1 appearance }
    spawnAcc: 0,
    dotAcc: 0,
    sweep: -1,
    ending: 0, // >0 while the finish flash plays
    ok: true,
  };

  function ensure() {
    if (root) return;
    root = document.getElementById("scrapeAnim");
    canvas = root.querySelector("canvas");
    ctx = canvas.getContext("2d");
    phaseEl = root.querySelector(".sa-phase");
    detailEl = root.querySelector(".sa-detail");
    window.addEventListener("resize", size);
  }

  function size() {
    if (!canvas) return;
    const dpr = window.devicePixelRatio || 1;
    const w = canvas.clientWidth, h = canvas.clientHeight;
    canvas.width = Math.round(w * dpr);
    canvas.height = Math.round(h * dpr);
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
  }

  function reset(kind) {
    s.kind = kind;
    s.phase = "starting";
    s.total = 0;
    s.done = 0;
    s.shown = 0;
    s.startedAt = performance.now();
    s.cards = [];
    s.dots = [];
    s.spin = 0;
    s.spawnAcc = 0;
    s.dotAcc = 0;
    s.sweep = -1;
    s.ending = 0;
    s.ok = true;
    // Uneven shares, like a real feed: one big topic, a long tail.
    const raw = Array.from({ length: BINS }, (_, i) => 1 / (i + 1.4) + Math.random() * 0.08);
    const sum = raw.reduce((a, b) => a + b, 0);
    s.bins = raw.map((r) => ({ w: r / sum, vis: 0 }));
  }

  function label() {
    const p = PHASES[s.phase];
    if (!p) return s.phase ? s.phase[0].toUpperCase() + s.phase.slice(1) : "Working";
    if (typeof p === "string") return p;
    return s.kind === "reclassify" ? p.other : p.fetch;
  }

  function writeText(elapsedMs) {
    phaseEl.textContent = s.ending ? (s.ok ? "Done. Your list is ready." : "That didn't work") : label();
    const bits = [];
    if (!s.ending && s.total && (s.phase === "classifying" || s.phase === "translating")) {
      bits.push(`${Math.min(s.done, s.total)} / ${s.total} tweets`);
    }
    if (elapsedMs != null) bits.push(`${Math.round(elapsedMs / 1000)}s`);
    detailEl.textContent = s.ending && s.ok ? "" : bits.join(" · ");
  }

  // Called on every status poll while a job runs.
  function update(active, cls) {
    if (active.kind === "events") return; // the status bar is enough for a quick events pass
    ensure();
    const kind = active.kind === "reclassify" ? "reclassify" : "scrape";
    if (!running || s.ending) {
      gen++;
      reset(kind);
      root.hidden = false;
      root.classList.remove("sa-error", "sa-closing");
      document.body.classList.add("scraping");
      document.getElementById("shareBtn").disabled = true; // until the scrape view closes
      size();
      if (!running) {
        running = true;
        last = performance.now();
        raf = requestAnimationFrame(frame);
      }
    }
    if (cls?.running) {
      s.phase = cls.phase || s.phase;
      s.total = cls.total || 0;
      s.done = cls.done || 0;
    }
    writeText(active.elapsedMs);
  }

  // Called once the job is gone from /api/status.
  function finish(ok, message) {
    if (!running || s.ending) return;
    ensure();
    s.ok = ok;
    s.ending = 1;
    if (ok) {
      s.done = s.total;
      s.phase = "done";
    } else {
      root.classList.add("sa-error");
    }
    writeText(null);
    if (!ok && message) detailEl.textContent = message;
    const mine = gen;
    setTimeout(() => {
      if (mine !== gen) return;
      root.classList.add("sa-closing");
      setTimeout(() => {
        if (mine !== gen) return;
        running = false;
        cancelAnimationFrame(raf);
        root.hidden = true;
        document.body.classList.remove("scraping");
        document.getElementById("shareBtn").disabled = !canShare;
        window.scrollTo(0, 0);
        root.classList.remove("sa-closing", "sa-error");
      }, 450);
    }, ok ? 1100 : 5000);
  }

  // Preview with ?preview=scrape: plays a fake scrape without calling X or the LLM.
  function preview() {
    const t0 = Date.now();
    const total = 60;
    const steps = [
      [0, "starting"],
      [3500, "naming topics"],
      [6000, "classifying"],
      [12000, "translating"],
      [14000, null],
    ];
    const tick = () => {
      const t = Date.now() - t0;
      const cur = steps.filter(([at]) => at <= t).pop();
      if (!cur[1]) return finish(true);
      const done = cur[1] === "classifying" ? Math.round(total * Math.min(1, (t - 6000) / 6000))
        : cur[1] === "translating" ? Math.round(5 * Math.min(1, (t - 12000) / 2000)) : 0;
      update({ kind: "scrape", elapsedMs: t }, {
        running: true, phase: cur[1],
        total: cur[1] === "translating" ? 5 : cur[1] === "classifying" ? total : 0, done,
      });
      setTimeout(tick, 400);
    };
    tick();
  }

  /* drawing */

  function rr(x, y, w, h, r) {
    ctx.beginPath();
    ctx.moveTo(x + r, y);
    ctx.arcTo(x + w, y, x + w, y + h, r);
    ctx.arcTo(x + w, y + h, x, y + h, r);
    ctx.arcTo(x, y + h, x, y, r);
    ctx.arcTo(x, y, x + w, y, r);
    ctx.closePath();
  }

  function frame(now) {
    if (!running) return;
    const dt = Math.min(0.05, (now - last) / 1000);
    last = now;
    const W = canvas.clientWidth, H = canvas.clientHeight;
    if (!W) {
      raf = requestAnimationFrame(frame);
      return;
    }
    const still = reduceMotion();
    const C = {
      panel: cssVar("--panel", "#161b22"),
      panel2: cssVar("--panel-2", "#1c2330"),
      border: cssVar("--border", "#2d3542"),
      muted: cssVar("--muted", "#8b949e"),
      text: cssVar("--text", "#e6edf3"),
      accent: cssVar("--accent", "#58a6ff"),
    };
    ctx.clearRect(0, 0, W, H);

    const vx = W * 0.42, vy = H / 2; // the vortex
    const binX = W * 0.56, binW = W * 0.4;
    const binH = Math.min(18, (H - 30) / BINS - 6), binGap = (H - 24 - BINS * binH) / (BINS - 1);
    const binY = (i) => 12 + i * (binH + binGap);

    const fetching = s.phase === "starting" && !s.ending;
    const naming = s.phase === "naming topics";
    const sorting = s.phase === "classifying" || s.phase === "translating" || s.phase === "done" || s.ending;

    // eased progress
    let target = 0;
    if (s.phase === "classifying") target = s.total ? s.done / s.total : 0;
    if (s.phase === "translating" || s.phase === "done" || (s.ending && s.ok)) target = 1;
    s.shown += (target - s.shown) * Math.min(1, dt * 3);

    // Topic rows are faint while fetching, appear one by one (every 0.4s) while topics
    // are named, and are all there once sorting starts.
    if (naming) s.namingAt ??= now;
    else s.namingAt = undefined;
    const named = naming ? Math.min(BINS, Math.floor((now - s.namingAt) / 400) + 1) : 0;
    s.bins.forEach((b, i) => {
      const want = sorting ? 1 : naming ? (i < named ? 1 : 0.18) : 0.18;
      b.vis += (want - b.vis) * Math.min(1, dt * 5);
    });

    if (!still) {
      s.spin += dt * (naming ? 5 : fetching ? 2.6 : 1.6);

      // tweets streaming in from the left while fetching
      if (fetching) {
        s.spawnAcc += dt * 9;
        while (s.spawnAcc > 1) {
          s.spawnAcc -= 1;
          s.cards.push({ x: -50, y: 14 + Math.random() * (H - 42), v: 70 + Math.random() * 70, a: 0, r: 0, mode: "in" });
        }
      }
      // sorted dots flying from the vortex into the bins
      if (s.phase === "classifying" && !s.ending) {
        s.dotAcc += dt * 14;
        while (s.dotAcc > 1) {
          s.dotAcc -= 1;
          let pick = Math.random(), i = 0;
          while (i < BINS - 1 && (pick -= s.bins[i].w) > 0) i++;
          s.dots.push({ t: 0, i, wob: Math.random() * 2 - 1 });
        }
      }
    }

    // vortex rings
    for (let k = 0; k < 3; k++) {
      const rad = 16 + k * 11;
      const a0 = s.spin * (1 + k * 0.35) + k * 2;
      ctx.strokeStyle = C.accent;
      ctx.globalAlpha = (s.ending ? 0.25 : 0.55) - k * 0.14;
      ctx.lineWidth = 2;
      ctx.beginPath();
      ctx.arc(vx, vy, rad, a0, a0 + Math.PI * 1.25);
      ctx.stroke();
    }
    ctx.globalAlpha = 1;
    ctx.fillStyle = C.accent;
    ctx.beginPath();
    ctx.arc(vx, vy, 4 + (naming ? Math.sin(now / 120) * 1.5 : 0), 0, Math.PI * 2);
    ctx.fill();

    // cards
    s.cards = s.cards.filter((c) => {
      if (c.mode === "in") {
        c.x += c.v * dt * (1 + Math.max(0, c.x) / (W * 0.25));
        c.y += (vy - c.y) * Math.min(1, dt * Math.max(0, c.x / vx) * 2.2);
        if (c.x > vx - 70) {
          c.mode = "spiral";
          c.a = Math.atan2(c.y - vy, c.x - vx);
          c.r = Math.hypot(c.x - vx, c.y - vy);
        }
      } else {
        c.a += dt * 7;
        c.r -= dt * 110;
        c.x = vx + Math.cos(c.a) * c.r;
        c.y = vy + Math.sin(c.a) * c.r;
        if (c.r < 4) return false;
      }
      const k = c.mode === "spiral" ? Math.max(0.15, c.r / 70) : 1;
      const w = 46 * k, h = 15 * k;
      ctx.save();
      ctx.translate(c.x, c.y);
      if (c.mode === "spiral") ctx.rotate(c.a + Math.PI / 2);
      ctx.globalAlpha = Math.min(1, (c.x + 50) / 60);
      ctx.fillStyle = C.panel2;
      ctx.strokeStyle = C.border;
      ctx.lineWidth = 1;
      rr(-w / 2, -h / 2, w, h, 3 * k);
      ctx.fill();
      ctx.stroke();
      ctx.fillStyle = C.muted;
      ctx.beginPath();
      ctx.arc(-w / 2 + 6 * k, 0, 3 * k, 0, Math.PI * 2);
      ctx.fill();
      ctx.fillRect(-w / 2 + 12 * k, -3 * k, w * 0.55, 2 * k);
      ctx.fillRect(-w / 2 + 12 * k, 1.5 * k, w * 0.38, 2 * k);
      ctx.restore();
      return true;
    });
    ctx.globalAlpha = 1;

    // bins (the topic list being built)
    s.bins.forEach((b, i) => {
      const y = binY(i);
      ctx.globalAlpha = 0.25 + 0.75 * b.vis;
      ctx.fillStyle = C.panel2;
      ctx.strokeStyle = C.border;
      ctx.lineWidth = 1;
      rr(binX, y, binW, binH, binH / 2);
      ctx.fill();
      ctx.stroke();
      const maxW = binW * (0.35 + 0.65 * (b.w / s.bins[0].w));
      const fill = maxW * s.shown;
      if (fill > 2) {
        ctx.fillStyle = C.accent;
        ctx.globalAlpha = (0.35 + 0.5 * b.vis) * (s.ending && s.ok ? 1 : 0.85);
        rr(binX, y, Math.max(binH, fill), binH, binH / 2);
        ctx.fill();
      }
      if (naming && b.vis > 0.5) {
        // shimmer while the topic is being named
        const sx = binX + ((now / 6 + i * 40) % (binW + 60)) - 30;
        const g = ctx.createLinearGradient(sx - 30, 0, sx + 30, 0);
        g.addColorStop(0, "transparent");
        g.addColorStop(0.5, C.accent);
        g.addColorStop(1, "transparent");
        ctx.globalAlpha = 0.35;
        ctx.fillStyle = g;
        rr(binX, y, binW, binH, binH / 2);
        ctx.fill();
      }
    });
    ctx.globalAlpha = 1;

    // translating: a light sweep down the list
    if (s.phase === "translating" && !s.ending && !still) {
      s.sweep = (s.sweep + dt * 0.8) % 1.2;
      const y = 6 + s.sweep * (H - 12);
      const g = ctx.createLinearGradient(binX, 0, binX + binW, 0);
      g.addColorStop(0, "transparent");
      g.addColorStop(0.5, C.text);
      g.addColorStop(1, "transparent");
      ctx.globalAlpha = 0.5;
      ctx.fillStyle = g;
      ctx.fillRect(binX, y, binW, 2);
      ctx.globalAlpha = 1;
    }

    // dots
    s.dots = s.dots.filter((d) => {
      d.t += dt * 1.6;
      if (d.t >= 1) return false;
      const tx = binX + 8, ty = binY(d.i) + binH / 2;
      const e = d.t * d.t * (3 - 2 * d.t);
      const x = vx + (tx - vx) * e;
      const y = vy + (ty - vy) * e + Math.sin(d.t * Math.PI) * (18 * d.wob);
      ctx.fillStyle = C.accent;
      ctx.globalAlpha = 1 - d.t * 0.4;
      ctx.beginPath();
      ctx.arc(x, y, 3, 0, Math.PI * 2);
      ctx.fill();
      return true;
    });
    ctx.globalAlpha = 1;

    raf = requestAnimationFrame(frame);
  }

  return { update, finish, preview, get running() { return running; } };
})();

/* ------------------------------------------------------------------ digest */

let canShare = false; // whether there are topics to share; Share stays off while scraping

const Digest = (() => {
  let rows = [];
  let stats = null;
  let blob = null;
  const logo = new Image();
  logo.src = "logo.svg";

  // Topics worth listing: real topics, biggest first. "other" and "Unsorted" only count.
  const listed = () => rows.filter((r) => !/^(other|unsorted)$/i.test(r.topic)).sort((a, b) => b.count - a.count);

  // Called after every render; the Share button in the top bar uses this data.
  function setData(snapRows, snapStats, filters) {
    rows = snapRows;
    stats = snapStats;
    const btn = document.getElementById("shareBtn");
    const can = listed().length > 0 && !filters.likedOnly;
    canShare = can;
    btn.disabled = !can || document.body.classList.contains("scraping");
    btn.title = can ? "Share an image of today's topics (names and counts only)"
      : filters.likedOnly ? "Turn off the liked filter to share today's topics" : "No topics to share yet";
  }

  // The end of the list: one quiet line.
  function endCard() {
    const end = document.createElement("div");
    end.className = "caught-up";
    end.textContent = "You're caught up.";
    return end;
  }

  function fit(ctx, text, max) {
    if (ctx.measureText(text).width <= max) return text;
    let t = text;
    while (t.length > 1 && ctx.measureText(t + "…").width > max) t = t.slice(0, -1);
    return t.trimEnd() + "…";
  }

  async function draw() {
    if (!logo.complete) await new Promise((r) => { logo.onload = logo.onerror = r; });
    const W = 1200, H = 675;
    const c = document.createElement("canvas");
    c.width = W;
    c.height = H;
    const g = c.getContext("2d");
    const font = (w, px) => `${w} ${px}px -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif`;
    const col = { bg: "#0d1117", panel: "#161b22", panel2: "#1c2330", border: "#2d3542", text: "#e6edf3", muted: "#8b949e", accent: "#58a6ff" };

    g.fillStyle = col.bg;
    g.fillRect(0, 0, W, H);
    const glow = g.createRadialGradient(W * 0.85, 0, 0, W * 0.85, 0, 700);
    glow.addColorStop(0, "rgba(88,166,255,0.13)");
    glow.addColorStop(1, "rgba(88,166,255,0)");
    g.fillStyle = glow;
    g.fillRect(0, 0, W, H);

    // header
    try { g.drawImage(logo, 64, 52, 64, 64); } catch {}
    g.fillStyle = col.text;
    g.font = font(800, 30);
    g.textBaseline = "middle";
    g.fillText("X Zen", 144, 84);
    g.fillStyle = col.muted;
    g.font = font(500, 22);
    g.textAlign = "right";
    g.fillText(new Date().toLocaleDateString(undefined, { weekday: "short", month: "short", day: "numeric" }), W - 64, 84);
    g.textAlign = "left";

    const topics = listed();
    const total = rows.reduce((a, r) => a + r.count, 0);
    g.fillStyle = col.text;
    g.font = font(800, 46);
    g.fillText(`My feed today, in ${rows.length} topics`, 64, 172);

    // rows
    const show = topics.slice(0, 7);
    const top = 226, rowH = 50, nameW = 560, barX = 64 + nameW + 24, barMax = W - 64 - barX - 70;
    const maxCount = show[0]?.count || 1;
    show.forEach((t, i) => {
      const y = top + i * rowH;
      g.fillStyle = col.panel;
      g.strokeStyle = col.border;
      g.lineWidth = 1.5;
      g.beginPath();
      g.roundRect(64, y, W - 128, rowH - 10, 10);
      g.fill();
      g.stroke();
      g.fillStyle = col.text;
      g.font = font(600, 22);
      g.fillText(fit(g, topicLabel(t.topic), nameW - 24), 84, y + (rowH - 10) / 2 + 1);
      g.fillStyle = col.panel2;
      g.beginPath();
      g.roundRect(barX, y + 14, barMax, 12, 6);
      g.fill();
      g.fillStyle = col.accent;
      g.beginPath();
      g.roundRect(barX, y + 14, Math.max(12, (barMax * t.count) / maxCount), 12, 6);
      g.fill();
      g.fillStyle = col.muted;
      g.font = font(600, 20);
      g.textAlign = "right";
      g.fillText(String(t.count), W - 84, y + (rowH - 10) / 2 + 1);
      g.textAlign = "left";
    });
    const more = topics.length - show.length;
    const afterRows = top + show.length * rowH;
    if (more > 0) {
      g.fillStyle = col.muted;
      g.font = font(500, 20);
      g.fillText(`+ ${more} more topic${more === 1 ? "" : "s"}`, 84, afterRows + 8);
    }

    // footer
    g.fillStyle = col.muted;
    g.font = font(500, 21);
    g.fillText(`${total} tweets. One list. Then it ends.`, 64, H - 52);
    g.textAlign = "right";
    g.fillStyle = col.accent;
    g.fillText(REPO_URL, W - 64, H - 52);
    g.textAlign = "left";

    return new Promise((r) => c.toBlob(r, "image/png"));
  }

  function asText() {
    const topics = listed();
    const lines = [`My X feed today, in ${rows.length} topics:`];
    for (const t of topics.slice(0, 10)) lines.push(`• ${topicLabel(t.topic)} (${t.count})`);
    if (topics.length > 10) lines.push(`• + ${topics.length - 10} more`);
    lines.push("", `Read as one list that ends, with X Zen: ${REPO_URL}`);
    return lines.join("\n");
  }

  async function open() {
    const dlg = document.getElementById("shareModal");
    const img = dlg.querySelector("img");
    const note = dlg.querySelector(".share-note");
    note.textContent = "";
    img.removeAttribute("src");
    dlg.showModal();
    blob = await draw();
    img.src = URL.createObjectURL(blob);
  }

  function say(msg, error) {
    const note = document.querySelector("#shareModal .share-note");
    note.textContent = msg;
    note.classList.toggle("error", Boolean(error));
  }

  function wire() {
    document.getElementById("shareBtn").addEventListener("click", open);
    const dlg = document.getElementById("shareModal");
    dlg.querySelector("[data-act=copy]").addEventListener("click", async () => {
      try {
        await navigator.clipboard.write([new ClipboardItem({ "image/png": blob })]);
        say("Image copied. Paste it into a post.");
      } catch (err) {
        say(`Couldn't copy the image (${err.message}). Download it instead.`, true);
      }
    });
    dlg.querySelector("[data-act=download]").addEventListener("click", () => {
      const a = document.createElement("a");
      a.href = URL.createObjectURL(blob);
      a.download = `x-zen-${new Date().toISOString().slice(0, 10)}.png`;
      a.click();
      say("Saved.");
    });
    dlg.querySelector("[data-act=text]").addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(asText());
        say("Text copied.");
      } catch (err) {
        say(`Couldn't copy (${err.message}).`, true);
      }
    });
    dlg.querySelector("[data-act=close]").addEventListener("click", () => dlg.close());
    dlg.addEventListener("click", (e) => { if (e.target === dlg) dlg.close(); });
  }

  return { setData, endCard, wire };
})();

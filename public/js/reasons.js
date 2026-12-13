// x-time: fills the tweet page's #reasons panel ("Why they think this") by
// polling /api/reasons. Nothing runs until its button is clicked.
(() => {
  const STEPS = [
    "Reading the tweet and its replies",
    "Writing searches over the author's posts",
    "Searching their posts and reading their latest",
    "Picking the reasons",
  ];

  const el = (tag, className, text) => {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = text;
    return node;
  };

  const init = () => {
    const panel = document.getElementById("reasons");
    if (!panel) return;
    const id = panel.dataset.tweetid;
    const author = panel.dataset.author;
    let pollToken = 0;
    let lastStage = 0;
    let searchesOpen = false;

    // A "⋯" button after the main tweet's date opens a small menu whose item
    // opens and closes the panel; nothing runs until it is first chosen. A
    // stored result loads quietly and only puts a dot on the button.
    const wrap = el("span", "reasons-menu-wrap");
    const trigger = el("button", "reasons-trigger", "⋯");
    trigger.type = "button";
    trigger.title = "More";
    trigger.setAttribute("aria-haspopup", "menu");
    const menu = el("div", "reasons-menu");
    menu.setAttribute("role", "menu");
    menu.hidden = true;
    const item = el("button", "reasons-menu-item");
    item.type = "button";
    item.setAttribute("role", "menuitem");
    const itemLabel = el("span", null, `Why does @${author} think this?`);
    const itemHint = el("span", "reasons-menu-hint", "~30s");
    item.title = "Finds their earlier posts that explain this one (about 4 X searches and 2 LLM calls)";
    item.append(itemLabel, itemHint);
    menu.appendChild(item);
    wrap.append(trigger, menu);
    // next to the date, which sits at the header's top right
    const slot = document.querySelector(".main-tweet .tweet-date") ||
      document.querySelector(".main-tweet .tweet-name-row");
    if (!slot) return;
    slot.appendChild(wrap);

    const setMenu = (open) => {
      menu.hidden = !open;
      trigger.classList.toggle("open", open);
      trigger.setAttribute("aria-expanded", String(open));
    };

    const head = el("div", "reasons-head");
    head.appendChild(el("span", "reasons-title", `Why @${author} thinks this`));
    const actions = el("span", "reasons-actions");
    const refresh = el("button", "reasons-refresh", "Refresh");
    refresh.type = "button";
    refresh.title = "Search again and re-pick (uses X searches again)";
    const hide = el("button", "reasons-refresh", "Hide");
    hide.type = "button";
    actions.append(refresh, hide);
    head.appendChild(actions);
    const body = el("div", "reasons-body");
    panel.append(head, body);
    panel.hidden = true;
    let hasRun = false; // a result or a run in progress is in the panel

    const setOpen = (open) => {
      panel.hidden = !open;
      itemLabel.textContent = open ? `Hide why @${author} thinks this` : `Why does @${author} think this?`;
    };

    const renderSteps = (data) => {
      const list = el("div", "reasons-steps");
      STEPS.forEach((label, i) => {
        const state = i < data.stage ? "done"
          : i > data.stage ? "pending"
          : data.status === "error" ? "error" : "running";
        const row = el("div", `reasons-step ${state}`);
        row.append(el("span", "reasons-dot"), el("span", null, label));
        let note = "";
        if (i === 0 && data.stage > 0) note = `${data.replies} replies`;
        if (i === 2 && data.stage > 2) note = `${data.poolSize} posts`;
        if (state === "running") note = `${Math.round((data.elapsedMs ?? 0) / 1000)}s`;
        if (note) row.appendChild(el("span", "reasons-step-note", note));
        list.appendChild(row);
      });
      return list;
    };

    const renderTweetCard = (p, tag) => {
      const card = el("div", "reasons-pick");
      const note = el("div", "reasons-note");
      if (tag) note.appendChild(el("span", "reasons-tag", tag));
      note.appendChild(el("span", null, p.note));
      let { url, user, date } = p;
      if (!url && p.html) {
        // results saved before 2026-12-12 carry the rendered tweet instead of a link
        const doc = new DOMParser().parseFromString(p.html, "text/html");
        url = doc.querySelector(".tweet-link")?.getAttribute("href")?.replace(/#m$/, "");
        user = doc.querySelector(".username")?.textContent?.replace(/^@/, "");
        date = doc.querySelector(".tweet-date a")?.textContent;
      }
      card.appendChild(note);
      if (url) {
        const link = el("a", "reasons-link", [user && `@${user}`, date].filter(Boolean).join(" · ") || "Open tweet");
        link.href = url;
        card.appendChild(link);
      }
      return card;
    };

    const renderSearches = (data) => {
      const box = el("details", "reasons-searches");
      box.open = searchesOpen;
      box.addEventListener("toggle", () => { searchesOpen = box.open; });
      box.appendChild(el("summary", null, "How these were found"));
      if (data.subjects?.length) {
        box.appendChild(el("div", "reasons-subjects", `Subjects: ${data.subjects.join(", ")}`));
      }
      for (const s of data.searches) {
        const row = el("div", "reasons-search");
        row.appendChild(el("span", "reasons-search-label", s.label));
        const query = el("a", "reasons-search-query", s.keywords);
        query.href = s.url;
        query.title = s.query;
        const meta = s.error ? `failed: ${s.error}`
          : !s.done ? "searching…"
          : s.retried ? `${s.count} found (nothing, so retried as ${s.retried})`
          : `${s.count} found`;
        row.append(query, el("span", `reasons-search-meta${s.error ? " error" : ""}`, meta));
        box.appendChild(row);
      }
      if (data.status === "done") {
        box.appendChild(el("div", "reasons-meta",
          `Posts from the ${data.days} days before this one · ${data.replies} replies read · ` +
          `${data.poolSize} posts read (${data.recent ?? 0} latest, ${data.poolSize - (data.recent ?? 0)} from searches) · ` +
          `${Math.round(data.elapsedMs / 1000)}s`));
      }
      return box;
    };

    const renderResult = (data) => {
      const frag = document.createDocumentFragment();
      if (data.claim) {
        const claim = el("div", "reasons-claim");
        claim.append(el("b", null, "Claim: "), document.createTextNode(data.claim));
        frag.appendChild(claim);
      }
      if (data.challenge) {
        const ch = el("div", "reasons-challenge");
        ch.append(el("b", null, "Pushback: "), document.createTextNode(data.challenge));
        frag.appendChild(ch);
      }
      if (!data.picks.length) {
        frag.appendChild(el("div", "reasons-empty", data.poolSize
          ? `None of the ${data.poolSize} posts found gives a reason for this claim.`
          : `The searches found no earlier posts by @${data.author}.`));
      }
      // One flat list of notes, no section headings (the user's choice, 2026-12-12).
      for (const p of data.picks) {
        frag.appendChild(renderTweetCard(p, p.kind === "endorsed" ? "Retweeted" : null));
      }
      return frag;
    };

    const render = (data) => {
      hasRun = true;
      trigger.classList.toggle("ready", data.status === "done");
      trigger.classList.toggle("running", data.status === "running");
      itemHint.textContent = data.status === "done" ? "saved"
        : data.status === "running" ? "running…"
        : data.status === "error" ? "failed" : "~30s";
      lastStage = data.stage ?? lastStage;
      body.innerHTML = "";
      refresh.disabled = data.status === "running";
      if (data.status === "done") {
        body.appendChild(renderResult(data));
        window.__xtimeScan?.(); // translate the injected tweets
      } else {
        body.appendChild(renderSteps(data));
        if (data.status === "error") body.appendChild(el("div", "reasons-error", data.error));
      }
      if (data.searches?.length) body.appendChild(renderSearches(data));
    };

    // mode: "check" (report a cached run only), "start" or "refresh"
    const poll = async (mode) => {
      const token = ++pollToken;
      try {
        const q = new URLSearchParams({ id, path: location.pathname });
        if (mode === "start" || mode === "refresh") q.set(mode, "1");
        const res = await fetch(`/api/reasons?${q}`);
        const data = await res.json().catch(() => ({}));
        if (token !== pollToken) return;
        if (data.disabled) {
          // switched off from the dashboard after this page loaded
          setOpen(false);
          wrap.remove();
          return;
        }
        if (!res.ok) throw new Error(data.error || `HTTP ${res.status}`);
        if (data.status === "idle") return;
        render(data);
        if (data.status === "running") {
          setTimeout(() => { if (token === pollToken) poll("check"); }, 1000);
        }
      } catch (err) {
        if (token !== pollToken) return;
        render({ status: "error", stage: lastStage, error: err.message, searches: [], picks: [], against: [] });
      }
    };

    refresh.addEventListener("click", () => poll("refresh"));
    hide.addEventListener("click", () => setOpen(false));
    trigger.addEventListener("click", (e) => {
      e.preventDefault();
      e.stopPropagation(); // the tweet itself is a link
      setMenu(menu.hidden);
    });
    item.addEventListener("click", (e) => {
      e.preventDefault();
      e.stopPropagation();
      setMenu(false);
      if (!panel.hidden) return setOpen(false);
      setOpen(true);
      if (!hasRun) {
        render({ status: "running", stage: 0, elapsedMs: 0, searches: [], picks: [], against: [] });
        poll("start");
      }
    });
    document.addEventListener("click", (e) => {
      if (!menu.hidden && !wrap.contains(e.target)) setMenu(false);
    });
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape" && !menu.hidden) setMenu(false);
    });
    poll("check");
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", init);
  } else {
    init();
  }
})();

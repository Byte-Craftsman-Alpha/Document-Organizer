(() => {
  "use strict";

  const { invoke } = window.__TAURI__.core;
  const { listen } = window.__TAURI__.event;
  const dialog = window.__TAURI__.dialog;
  const I = window.Icons;
  const tr = (k) => window.t(k);

  const state = {
    route: "home", // home|documents|search|upload|alerts|share|trash|settings
    account: null,
    prefs: null,
    docs: [],
    alerts: [],
    savedSearches: [],
    storage: null,
    cacheBytes: 0,
    hw: null,
    peers: [],
    scanning: false,
    receiving: false,
    pairing: null,
    qrMorphing: false,
    qrOverlayText: "Initializing receiver…",
    transferCfg: {
      wifiEnabled: true,
      usbEnabled: true,
      turboWireSpeed: false,
      autoCompress: true,
      parallelStreams: 4,
      maxInflightMb: 16,
    },
    transferSnap: { state: "idle" },
    history: [],
    shareMode: "landing", // landing|receive|send
    sendTab: "nearby", // nearby|qr|manual
    recentTab: "uploaded", // uploaded|modified|browsed
    docView: "grid", // grid|list
    docFilterKind: "",
    docQuery: "",
    searchQuery: "",
    searchFilter: { sort: "newest", kind: null, owner: "", renewal: null, tags: [] },
    searchResults: null,
    uploadDraft: null,
    manualHost: "",
    manualPort: "45789",
    qrPaste: "",
    lastSendTarget: null,
  };

  function esc(v) {
    return String(v ?? "")
      .replace(/&/g, "&amp;")
      .replace(/</g, "&lt;")
      .replace(/>/g, "&gt;")
      .replace(/"/g, "&quot;")
      .replace(/'/g, "&#39;");
  }

  function bytesLabel(n) {
    const b = Number(n || 0);
    if (b < 1024) return `${b} B`;
    if (b < 1024 * 1024) return `${(b / 1024).toFixed(1)} KB`;
    if (b < 1024 * 1024 * 1024) return `${(b / (1024 * 1024)).toFixed(1)} MB`;
    return `${(b / (1024 * 1024 * 1024)).toFixed(2)} GB`;
  }

  function fmtDate(iso) {
    if (!iso) return "—";
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return iso.slice(0, 10);
    return d.toLocaleDateString(undefined, { year: "numeric", month: "short", day: "numeric" });
  }

  function fmtEta(remBytes, bps) {
    if (!bps || bps < 1024 || remBytes <= 0) return "—";
    const s = Math.ceil(remBytes / bps);
    if (s < 60) return `${s}s`;
    const m = Math.floor(s / 60);
    return `${m}m ${s % 60}s`;
  }

  function toast(msg) {
    const root = document.getElementById("toastRoot");
    const el = document.createElement("div");
    el.className = "toast";
    el.textContent = msg;
    root.appendChild(el);
    setTimeout(() => el.remove(), Math.min(9000, Math.max(3600, msg.length * 45)));
  }

  function applyTheme() {
    const mode = state.prefs?.theme || "system";
    const dark = mode === "dark" || (mode === "system" && matchMedia("(prefers-color-scheme: dark)").matches);
    document.documentElement.setAttribute("data-theme", dark ? "dark" : "light");
    window.__vaultyLang = state.prefs?.language || "en";
  }

  async function boot() {
    try {
      state.prefs = await invoke("get_preferences");
      applyTheme();
      state.account = await invoke("get_account_state");
      state.transferSnap = await invoke("get_transfer_snapshot");
      state.history = await invoke("get_transfer_history");
      if (state.account.mode !== "signed_out" && !state.account.locked) {
        await refreshVault(false);
      }
      invoke("get_hardware_caps").then((hw) => {
        state.hw = hw;
        if (hw) {
          state.transferCfg.parallelStreams = hw.recommendedStreams || 4;
          state.transferCfg.maxInflightMb = hw.recommendedInflightMb || 16;
        }
        if (state.route === "share") render();
      }).catch(() => {});
    } catch (e) {
      toast("Startup warning: " + e);
    }

    listen("account-updated", async (evt) => {
      state.account = evt.payload;
      await refreshVault(true);
      render();
    });
    listen("transfer-snapshot", (evt) => {
      state.transferSnap = evt.payload;
      if (state.route === "share" || evt.payload?.state === "completed" || evt.payload?.state === "cancelled") {
        render();
      }
    });
    listen("transfer-incoming", (evt) => {
      showApprovalModal(evt.payload);
    });
    listen("transfer-history-updated", (evt) => {
      state.history = evt.payload || [];
      if (state.route === "share") render();
    });
    listen("tauri://drag-drop", (evt) => {
      const paths = evt.payload?.paths || [];
      if (!paths.length || !state.account || state.account.mode === "signed_out") return;
      const p = paths[0];
      const name = p.split(/[\\/]/).pop();
      state.uploadDraft = { path: p, fileName: name, title: name.replace(/\.[^.]+$/, ""), belongsTo: state.account.name || "" };
      go("upload");
      toast("Ready to encrypt & upload: " + name);
    }).catch(() => {});

    window.addEventListener("keydown", (e) => {
      if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "k") {
        e.preventDefault();
        go("search");
      } else if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "u") {
        e.preventDefault();
        go("upload");
      } else if (e.key === "Escape") {
        closeModal();
      }
    });
    matchMedia("(prefers-color-scheme: dark)").addEventListener("change", () => {
      if (state.prefs?.theme === "system") applyTheme();
    });

    render();
  }

  async function refreshVault(remote = true) {
    try {
      state.docs = await invoke("list_documents", { refresh: remote });
      state.account = await invoke("get_account_state");
      state.alerts = await invoke("get_renewal_alerts");
      state.savedSearches = await invoke("get_saved_searches");
      state.storage = await invoke("get_storage_info");
      state.cacheBytes = await invoke("get_cache_bytes");
    } catch (e) {
      toast(String(e));
    }
  }

  function go(route) {
    state.route = route;
    if (route === "share" && !state.hw) {
      invoke("get_hardware_caps").then((hw) => { state.hw = hw; render(); }).catch(() => {});
    }
    render();
  }

  function closeModal() {
    document.getElementById("modalRoot").innerHTML = "";
  }

  function openModal(html, wide = false) {
    const root = document.getElementById("modalRoot");
    root.innerHTML = `<div class="modal-backdrop" id="mBackdrop"><div class="modal ${wide ? "wide" : ""}">${html}</div></div>`;
    root.querySelector("#mBackdrop").addEventListener("click", (e) => {
      if (e.target.id === "mBackdrop") closeModal();
    });
  }

  function activeDocs() {
    return state.docs.filter((d) => !d.deletedAt);
  }
  function trashedDocs() {
    return state.docs.filter((d) => !!d.deletedAt);
  }

  // ── Welcome & App Lock Screens ──────────────────────────────────────────────
  function renderWelcome() {
    return `
      <div class="welcome-screen">
        <div class="welcome-card">
          <div style="display:flex;justify-content:center">
            <div class="brand-mark" style="width:62px;height:62px;border-radius:18px">
              <img src="vendor/vaulty_icon.svg" style="width:38px;height:38px" alt="Vaulty" />
            </div>
          </div>
          <div>
            <h1 style="font-size:28px;margin:0;letter-spacing:-0.025em">vaulty</h1>
            <p style="color:var(--muted);margin:6px 0 0;font-size:14px">
              Your private document vault &amp; multi-path USB + LAN Direct Share for Windows and Linux.
            </p>
          </div>
          <div class="chip-row" style="justify-content:center">
            <span class="pill healthy">AES-256-GCM Encrypted</span>
            <span class="pill primary">Rust + Tauri 2.0</span>
            <span class="pill">Android Compatible</span>
          </div>
          <div style="display:flex;flex-direction:column;gap:10px;margin-top:6px">
            <button class="btn btn-primary" id="wGoogle" style="min-height:46px">${I.google}<span>Sign in with Google</span></button>
            <button class="btn btn-secondary" id="wLocal" style="min-height:44px">${I.shield}<span>Open Private Local Vault</span></button>
          </div>
          <p style="font-size:11.5px;color:var(--muted);margin:0">
            Zero cloud backend. Syncs with your own hidden Google Drive <code>appDataFolder</code> or stays 100% offline.
          </p>
        </div>
      </div>`;
  }

  function renderLockScreen() {
    return `
      <div class="welcome-screen">
        <div class="welcome-card">
          <div style="display:flex;justify-content:center">
            <div class="brand-mark" style="width:58px;height:58px;border-radius:16px">${I.lock}</div>
          </div>
          <div>
            <h1 style="font-size:23px;margin:0">Vaulty is locked</h1>
            <p style="color:var(--muted);margin:6px 0 0">Enter your Vaulty PIN or passphrase to decrypt your vault.</p>
          </div>
          <form id="lockForm" style="display:flex;flex-direction:column;gap:12px">
            <input id="lockPin" type="password" class="input" placeholder="PIN / passphrase" autofocus />
            <div id="lockErr" class="banner danger hidden"></div>
            <button type="submit" class="btn btn-primary" style="min-height:44px">Unlock vault</button>
          </form>
        </div>
      </div>`;
  }

  // ── Page Renderers ──────────────────────────────────────────────────────────
  function renderHome() {
    const active = activeDocs();
    const st = state.storage || { vaultBytes: 0, otherBytes: 0, totalBytes: 15 * 1024 ** 3, usedBytes: 0, offline: true };
    const totalCap = st.totalBytes || 15 * 1024 ** 3;
    const vaultPct = Math.min(100, (st.vaultBytes / totalCap) * 100);
    const otherPct = Math.min(100 - vaultPct, (st.otherBytes / totalCap) * 100);
    const freeBytes = Math.max(0, totalCap - st.usedBytes);

    let recent = [...active];
    if (state.recentTab === "modified") {
      recent = recent.filter((d) => d.modifiedAt).sort((a, b) => (b.modifiedAt || "").localeCompare(a.modifiedAt || ""));
    } else if (state.recentTab === "browsed") {
      recent = recent.filter((d) => d.lastBrowsedAt).sort((a, b) => (b.lastBrowsedAt || "").localeCompare(a.lastBrowsedAt || ""));
    } else {
      recent.sort((a, b) => (b.uploadedAt || "").localeCompare(a.uploadedAt || ""));
    }
    recent = recent.slice(0, 6);

    return `
      ${state.account.offline ? `<div class="banner warning">${I.warning}<span>${state.account.mode === "local" ? "Private Local Vault — all documents stay encrypted on this device with AES-256-GCM." : "Offline · showing encrypted local cache. Reconnect to sync with Google Drive."}</span></div>` : ""}
      <div class="hero-card">
        <div>
          <span class="pill primary">${I.shield}<span>Private Vault</span></span>
          <div class="hero-title">${tr("heroTitle")}</div>
          <p class="hero-desc">${tr("heroSub")}</p>
          <div class="chip-row">
            <span class="pill">${active.length} documents</span>
            <button class="btn btn-secondary btn-sm" id="hQuickShare">${I.share}<span>Direct Share</span></button>
          </div>
        </div>
        <div class="hero-art">
          <div class="hero-blob b1"></div>
          <div class="hero-blob b2"></div>
          <div class="hero-blob b3"></div>
          <div class="hero-wallet">${I.wallet}</div>
        </div>
      </div>

      <div class="card">
        <div style="display:flex;justify-content:space-between;align-items:flex-start;gap:12px">
          <div>
            <div style="font-size:17px;font-weight:600">${state.account.mode === "google" ? tr("driveTitle") : tr("localTitle")}</div>
            <div style="font-size:12.5px;color:var(--muted)">${bytesLabel(st.usedBytes)} of ${bytesLabel(totalCap)} used</div>
          </div>
          <span class="pill ${st.offline ? "warning" : "healthy"}">${st.offline ? "Offline Cache" : "Synced"}</span>
        </div>
        <div class="bar-track" style="margin:14px 0 12px;display:flex;height:10px">
          <div style="width:${vaultPct.toFixed(2)}%;background:var(--primary);height:100%"></div>
          <div style="width:${otherPct.toFixed(2)}%;background:var(--mint);height:100%"></div>
        </div>
        <div class="chip-row" style="font-size:12.5px;color:var(--muted)">
          <span class="pill healthy">Vaulty · ${bytesLabel(st.vaultBytes)}</span>
          <span class="pill">Other · ${bytesLabel(st.otherBytes)}</span>
          <span class="pill">Free · ${bytesLabel(freeBytes)}</span>
        </div>
      </div>

      <div class="grid-2">
        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
            <div>
              <div style="font-size:16px;font-weight:600">${tr("renewalsTitle")}</div>
              <div style="font-size:12px;color:var(--muted)">${tr("renewalsSub")}</div>
            </div>
            <button class="btn btn-ghost btn-sm" id="hViewAlerts">View all</button>
          </div>
          ${state.alerts.length === 0 ? `
            <div class="empty-state"><strong>${tr("allCaughtUp")}</strong>${tr("noRenewals")}</div>
          ` : state.alerts.slice(0, 4).map((a) => `
            <div class="doc-row" style="margin-bottom:8px" data-open-doc="${esc(a.documentId)}">
              <div class="doc-row-icon" style="background:${a.status === "overdue" ? "var(--danger-bg)" : "var(--amber-bg)"};color:${a.status === "overdue" ? "var(--danger)" : "var(--ink)"}">${a.daysRemaining < 0 ? Math.abs(a.daysRemaining) + "d!" : a.daysRemaining + "d"}</div>
              <div style="flex:1;min-width:0">
                <div class="doc-title">${esc(a.title)}</div>
                <div class="doc-meta">${esc(a.belongsTo)} · Due ${esc(a.expiry)}</div>
              </div>
              <span class="pill ${a.status === "overdue" ? "danger" : "warning"}">${a.status === "overdue" ? "Overdue" : "Due soon"}</span>
            </div>
          `).join("")}
        </div>

        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px;gap:8px;flex-wrap:wrap">
            <div>
              <div style="font-size:16px;font-weight:600">${tr("recentTitle")}</div>
              <div style="font-size:12px;color:var(--muted)">Pick up where you left off.</div>
            </div>
            <div class="chip-row">
              ${["uploaded", "modified", "browsed"].map((t) => `<button class="chip ${state.recentTab === t ? "active" : ""}" data-recent="${t}">${t[0].toUpperCase() + t.slice(1)}</button>`).join("")}
            </div>
          </div>
          ${recent.length === 0 ? `
            <div class="empty-state"><strong>Nothing here yet</strong>Add a document to see it here.</div>
          ` : recent.map((d) => docRowHtml(d)).join("")}
        </div>
      </div>`;
  }

  function docCardHtml(d) {
    const thumbCls = d.kind === "pdf" ? "pdf" : d.kind === "docx" ? "docx" : "img";
    return `
      <div class="doc-card" data-open-doc="${esc(d.id)}">
        <div class="doc-thumb ${thumbCls}">${esc(d.kind.toUpperCase())}</div>
        <div>
          <div class="doc-title" title="${esc(d.title)}">${esc(d.title)}</div>
          <div class="doc-meta">${esc(d.belongsTo)} · ${bytesLabel(d.sizeBytes)}</div>
        </div>
        <div class="chip-row">
          <span class="pill ${d.renewalRequired ? "warning" : ""}">${d.renewalRequired && d.expiry ? "Due " + esc(d.expiry) : "No renewal"}</span>
          ${d.cachedLocally ? `<span class="pill healthy" style="font-size:10.5px;padding:2px 8px">Offline</span>` : ""}
        </div>
      </div>`;
  }

  function docRowHtml(d) {
    return `
      <div class="doc-row" style="margin-bottom:8px" data-open-doc="${esc(d.id)}">
        <div class="doc-row-icon">${esc(d.kind.toUpperCase())}</div>
        <div style="flex:1;min-width:0">
          <div class="doc-title">${esc(d.title)}</div>
          <div class="doc-meta">${esc(d.belongsTo)} · ${bytesLabel(d.sizeBytes)}${d.tags?.length ? " · " + d.tags.map((t) => "#" + esc(t)).join(" ") : ""}</div>
        </div>
        ${d.renewalRequired && d.expiry ? `<span class="pill warning">${esc(d.expiry)}</span>` : ""}
      </div>`;
  }

  function renderDocuments() {
    const q = state.docQuery.trim().toLowerCase();
    const list = activeDocs().filter((d) =>
      (!state.docFilterKind || d.kind === state.docFilterKind) &&
      (!q || d.title.toLowerCase().includes(q) || d.belongsTo.toLowerCase().includes(q) || (d.tags || []).some((t) => t.toLowerCase().includes(q)))
    );
    const kinds = [["", "All files"], ["pdf", "PDF"], ["jpg", "JPG"], ["docx", "DOCX"], ["png", "PNG"], ["webp", "WEBP"]];
    return `
      <div style="display:flex;gap:12px;align-items:center;flex-wrap:wrap">
        <input id="docFilterInput" class="input" style="max-width:340px" placeholder="Filter by title, owner, or tag…" value="${esc(state.docQuery)}" />
        <div class="chip-row" style="flex:1">
          ${kinds.map(([v, label]) => `<button class="chip ${state.docFilterKind === v ? "active" : ""}" data-dkind="${v}">${label}</button>`).join("")}
        </div>
        <button class="btn-icon" id="toggleDocView" title="Toggle grid/list">${state.docView === "grid" ? I.list : I.grid}</button>
      </div>
      <div style="font-size:12.5px;color:var(--muted)">${list.length} document${list.length === 1 ? "" : "s"}</div>
      ${list.length === 0 ? `<div class="empty-state"><strong>No matching documents</strong>Upload a file or clear your filters.</div>` :
        state.docView === "grid" ? `<div class="grid-docs">${list.map(docCardHtml).join("")}</div>` : `<div>${list.map(docRowHtml).join("")}</div>`
      }`;
  }

  function renderSearch() {
    const res = state.searchResults ?? activeDocs();
    return `
      <div class="card">
        <form id="searchForm" style="display:flex;flex-direction:column;gap:12px">
          <div style="display:flex;gap:10px;flex-wrap:wrap">
            <input id="sQuery" class="input" style="flex:1;min-width:220px" placeholder="Search title, owner, or tag…" value="${esc(state.searchQuery)}" />
            <select id="sKind" class="select" style="width:130px">
              <option value="">All types</option>
              ${["pdf", "jpg", "docx", "png", "webp", "gif", "heic"].map((k) => `<option value="${k}" ${state.searchFilter.kind === k ? "selected" : ""}>${k.toUpperCase()}</option>`).join("")}
            </select>
            <select id="sSort" class="select" style="width:150px">
              <option value="newest" ${state.searchFilter.sort === "newest" ? "selected" : ""}>Sort: Newest</option>
              <option value="title" ${state.searchFilter.sort === "title" ? "selected" : ""}>Sort: Title</option>
              <option value="expiry" ${state.searchFilter.sort === "expiry" ? "selected" : ""}>Sort: Expiry</option>
              <option value="size" ${state.searchFilter.sort === "size" ? "selected" : ""}>Sort: Largest</option>
            </select>
            <button type="submit" class="btn btn-primary">${I.search}<span>Search</span></button>
            <button type="button" class="btn btn-secondary" id="sSaveBtn">Save search</button>
          </div>
          <div style="display:flex;gap:10px;flex-wrap:wrap;align-items:center">
            <input id="sOwner" class="input" style="max-width:200px" placeholder="Owner name" value="${esc(state.searchFilter.owner || "")}" />
            <select id="sRenewal" class="select" style="max-width:170px">
              <option value="">Renewal: Any</option>
              <option value="true" ${state.searchFilter.renewal === true ? "selected" : ""}>Renewal required</option>
              <option value="false" ${state.searchFilter.renewal === false ? "selected" : ""}>No renewal</option>
            </select>
          </div>
        </form>
        ${state.savedSearches.length > 0 ? `
          <div class="chip-row" style="margin-top:12px">
            <span style="font-size:11.5px;color:var(--muted);font-weight:600">Saved:</span>
            ${state.savedSearches.map((s) => `<button class="chip" data-saved-search="${esc(s.name)}">${esc(s.name)} <span data-del-saved="${esc(s.name)}" style="margin-left:4px;opacity:0.6">×</span></button>`).join("")}
          </div>` : ""}
      </div>
      <div style="font-size:12.5px;color:var(--muted)">${res.length} result${res.length === 1 ? "" : "s"}</div>
      ${res.length === 0 ? `<div class="empty-state"><strong>No results</strong>Try adjusting your keywords or filters.</div>` : `<div>${res.map(docRowHtml).join("")}</div>`}`;
  }

  function renderUpload() {
    const d = state.uploadDraft;
    return `
      <div class="card">
        <div class="dropzone" id="dropzone">
          <div style="width:48px;height:48px;margin:0 auto 12px;border-radius:14px;background:var(--container);color:var(--primary);display:grid;place-items:center">${I.upload}</div>
          <div style="font-size:16px;font-weight:600">${d ? esc(d.fileName) : "Choose a document or drop it here"}</div>
          <div style="font-size:12.5px;color:var(--muted);margin-top:4px">Supports PDF, JPG, PNG, WEBP, GIF, HEIC, DOCX (up to 50 MB). For multi-GB files, use Direct Share.</div>
          <div style="margin-top:14px"><button type="button" class="btn btn-secondary" id="pickUploadBtn">Browse computer…</button></div>
        </div>
        ${d ? `
          <form id="uploadForm" style="display:flex;flex-direction:column;gap:12px;margin-top:18px">
            <div class="grid-2">
              <div><label class="field-label">Title</label><input id="uTitle" class="input" required value="${esc(d.title)}" /></div>
              <div><label class="field-label">Belongs to</label><input id="uOwner" class="input" value="${esc(d.belongsTo)}" placeholder="Aditya" /></div>
            </div>
            <div><label class="field-label">Tags (comma separated)</label><input id="uTags" class="input" placeholder="insurance, passport, 2027" /></div>
            <div style="display:flex;gap:16px;align-items:center;flex-wrap:wrap">
              <label style="display:flex;align-items:center;gap:8px;cursor:pointer;font-weight:500">
                <input id="uRenewal" type="checkbox" /> Renewal required
              </label>
              <input id="uExpiry" type="date" class="input" style="max-width:200px" disabled />
            </div>
            <div style="display:flex;justify-content:flex-end;gap:8px">
              <button type="button" class="btn btn-ghost" id="uClear">Clear</button>
              <button type="submit" class="btn btn-primary" id="uSubmit">${I.upload}<span>Save encrypted document</span></button>
            </div>
          </form>` : ""}
      </div>`;
  }

  function renderAlerts() {
    const overdue = state.alerts.filter((a) => a.status === "overdue");
    const soon = state.alerts.filter((a) => a.status !== "overdue");
    return `
      <div class="grid-2">
        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
            <div style="font-size:16px;font-weight:600">Overdue</div>
            <span class="pill danger">${overdue.length}</span>
          </div>
          ${overdue.length === 0 ? `<div class="empty-state"><strong>Zero overdue</strong>Nothing has expired.</div>` :
            overdue.map((a) => `<div class="doc-row" style="margin-bottom:8px" data-open-doc="${esc(a.documentId)}"><div class="doc-row-icon" style="background:var(--danger-bg);color:var(--danger)">${Math.abs(a.daysRemaining)}d!</div><div style="flex:1"><div class="doc-title">${esc(a.title)}</div><div class="doc-meta">${esc(a.belongsTo)} · Expired ${esc(a.expiry)}</div></div></div>`).join("")}
        </div>
        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
            <div style="font-size:16px;font-weight:600">Due in ${state.prefs?.reminderDays || 30} days</div>
            <span class="pill warning">${soon.length}</span>
          </div>
          ${soon.length === 0 ? `<div class="empty-state"><strong>All clear</strong>No upcoming renewals in your reminder window.</div>` :
            soon.map((a) => `<div class="doc-row" style="margin-bottom:8px" data-open-doc="${esc(a.documentId)}"><div class="doc-row-icon" style="background:var(--amber-bg);color:var(--ink)">${a.daysRemaining}d</div><div style="flex:1"><div class="doc-title">${esc(a.title)}</div><div class="doc-meta">${esc(a.belongsTo)} · Due ${esc(a.expiry)}</div></div></div>`).join("")}
        </div>
      </div>`;
  }

  function renderTrash() {
    const list = trashedDocs();
    return `
      <div class="card">
        ${list.length === 0 ? `<div class="empty-state"><strong>Trash is empty</strong>Deleted documents stay here until restored or permanently deleted.</div>` :
          list.map((d) => `
            <div class="doc-row" style="margin-bottom:8px;cursor:default">
              <div class="doc-row-icon">${esc(d.kind.toUpperCase())}</div>
              <div style="flex:1;min-width:0">
                <div class="doc-title">${esc(d.title)}</div>
                <div class="doc-meta">${esc(d.belongsTo)} · ${bytesLabel(d.sizeBytes)} · Deleted ${fmtDate(d.deletedAt)}</div>
              </div>
              <button class="btn btn-secondary btn-sm" data-restore="${esc(d.id)}">${I.restore}<span>Restore</span></button>
              <button class="btn btn-danger btn-sm" data-purge="${esc(d.id)}">${I.trash}<span>Delete</span></button>
            </div>`).join("")}
      </div>`;
  }

  // ── Direct Share (USB + LAN + Rust Data Plane v3.1) ─────────────────────────
  function renderHwBar() {
    const hw = state.hw;
    const enabledCount = [state.transferCfg.wifiEnabled, state.transferCfg.usbEnabled, state.transferCfg.turboWireSpeed, state.transferCfg.autoCompress].filter(Boolean).length;
    const label = hw
      ? `~${Math.round(hw.estimatedMaxMbps)} MB/s · ${hw.usbVersion}${hw.adbConnected ? " (ADB)" : ""} · ${hw.wifiStandard} · ${hw.cryptoAccelLabel}`
      : "Detecting hardware…";
    return `
      <div style="display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap">
        <span class="pill ${hw && (hw.hasUsb3 || hw.ethernetActive || hw.hasAesHw) ? "healthy" : ""}">${I.cpu}<span>${esc(label)}</span></span>
        <div class="chip-row">
          <button class="btn btn-secondary btn-sm" id="dsHwModal">Hardware details</button>
          <button class="btn btn-secondary btn-sm" id="dsOptsModal">${I.settings}<span>Options (${enabledCount})</span></button>
        </div>
      </div>`;
  }

  function renderPipelineStepper(snap) {
    const steps = ["Connect", "Prepare", "Approve", "Stream", "Verify"];
    const idx = snap.stageIndex || 0;
    const isErr = snap.state === "failed" || snap.state === "cancelled" || snap.state === "declined";
    return `
      <div class="stepper">
        <div class="stepper-track">
          ${steps.map((lbl, i) => {
            const done = snap.state === "completed" || i < idx;
            const active = !isErr && i === idx && snap.state !== "completed";
            const err = isErr && i === idx;
            return `
              <div class="step-node">
                <div class="step-dot ${done ? "done" : err ? "error" : active ? "active" : ""}">${done ? "✓" : err ? "×" : i + 1}</div>
                <div class="step-label ${active || err ? "active" : ""}">${lbl}</div>
              </div>
              ${i < 4 ? `<div class="step-line ${i < idx || snap.state === "completed" ? "done" : ""}"></div>` : ""}`;
          }).join("")}
        </div>
        <div>
          <div style="font-weight:600;font-size:13.5px;color:${isErr ? "var(--danger)" : "var(--ink)"}">${esc(snap.stageTitle || snap.error || snap.state)}</div>
          ${snap.stageDetail ? `<div style="font-size:12px;color:var(--muted)">${esc(snap.stageDetail)}</div>` : ""}
        </div>
      </div>`;
  }

  function renderProgressCard() {
    const s = state.transferSnap;
    if (!s || s.state === "idle") return "";
    const pct = s.totalBytes > 0 ? Math.min(100, Math.round((s.transferredBytes / s.totalBytes) * 100)) : 0;
    const indet = ["scanning", "preparing", "waitingApproval", "reconstructing", "verifying"].includes(s.state);
    const active = ["preparing", "waitingApproval", "transferring", "paused"].includes(s.state);
    const showRipple = s.pairingPin && ["waitingApproval", "transferring"].includes(s.state);
    return `
      <div class="card" style="display:flex;flex-direction:column;gap:12px">
        ${showRipple ? `
          <div class="ripple-banner">
            <div class="ripple-icon">${I.check}</div>
            <div>
              <div style="font-weight:700;font-size:13.5px">Connected · PIN ${esc(s.pairingPin)}</div>
              <div style="font-size:12px;color:var(--muted)">End-to-end encrypted X25519 + AES-256-GCM session established</div>
            </div>
          </div>` : ""}
        <div style="display:flex;justify-content:space-between;align-items:center;gap:12px">
          <div style="font-size:16px;font-weight:600;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(s.fileName || "Transfer")}</div>
          <span class="pill ${s.state === "completed" ? "healthy" : s.state === "failed" || s.state === "cancelled" ? "danger" : "primary"}">${esc(s.state)}</span>
        </div>
        ${renderPipelineStepper(s)}
        <div class="bar-track" style="height:9px"><div class="bar-fill ${s.state === "completed" ? "mint" : ""} ${indet ? "indeterminate" : ""}" style="width:${pct}%"></div></div>
        <div style="display:flex;justify-content:space-between;font-size:12.5px;color:var(--muted)">
          <span>${bytesLabel(s.transferredBytes)} / ${bytesLabel(s.totalBytes)}${s.totalChunks > 0 ? ` · ${s.completedChunks}/${s.totalChunks} chunks` : ""}</span>
          <strong style="color:var(--ink)">${pct}%</strong>
        </div>
        ${s.state === "transferring" && s.aggregateSpeedBps > 0 ? `
          <div style="display:flex;justify-content:space-between;font-size:13px">
            <strong style="color:var(--primary)">${bytesLabel(s.aggregateSpeedBps)}/s (peak ${bytesLabel(s.peakSpeedBps)}/s)</strong>
            <span style="color:var(--muted)">ETA ${fmtEta(s.totalBytes - s.transferredBytes, s.aggregateSpeedBps)}</span>
          </div>` : ""}
        ${s.state === "completed" ? `<div style="font-size:13px;color:var(--primary);font-weight:600">Total time: ${(s.elapsedMs / 1000).toFixed(2)}s · ${s.retriedChunks || 0} retries · ${s.hedgedChunks || 0} hedges${s.deltaReusedPct ? ` · FastCDC reused ${s.deltaReusedPct.toFixed(1)}%` : ""}</div>` : ""}
        ${s.outputPath ? `<div style="font-size:12px;color:var(--muted)">Saved: ${esc(s.outputPath)}</div>` : ""}
        ${s.error ? `<div class="banner danger">${esc(s.error)}</div>` : ""}
        <div style="display:flex;gap:8px;justify-content:flex-end">
          ${active ? `
            ${["transferring", "paused"].includes(s.state) ? `<button class="btn btn-secondary" id="txPause">${s.state === "paused" ? "Resume" : "Pause"}</button>` : ""}
            <button class="btn btn-danger" id="txCancel">${I.close}<span>Cancel</span></button>
          ` : `
            ${s.state !== "completed" && state.lastSendTarget ? `<button class="btn btn-secondary" id="txRetry">${I.refresh}<span>Retry</span></button>` : ""}
            <button class="btn btn-secondary" id="txDismiss">Dismiss</button>
          `}
        </div>
      </div>`;
  }

  function renderShare() {
    if (state.shareMode === "receive") {
      const p = state.pairing;
      const blurred = !state.receiving || state.qrMorphing || !p;
      return `
        ${renderHwBar()}
        <div class="card" style="text-align:center;display:flex;flex-direction:column;gap:14px;align-items:center">
          <div style="display:flex;align-items:center;gap:8px;font-weight:600;font-size:13.5px">
            ${blurred ? `<span class="spinner" style="width:14px;height:14px;border-width:2px"></span>` : `<span class="status-dot"></span>`}
            <span>${blurred ? esc(state.qrOverlayText) : "Ready to scan · Port " + p.port}</span>
          </div>
          <div class="qr-stage">
            <div class="qr-box ${blurred ? "blurred" : ""}">${p ? p.qrSvg : `<div style="width:220px;height:220px;background:var(--variant)"></div>`}</div>
            <div class="qr-overlay ${blurred ? "visible" : ""}">
              <div class="spinner"></div>
              <div style="font-weight:600;font-size:13px">${esc(state.qrOverlayText)}</div>
              <div style="font-size:11.5px;color:var(--muted)">QR unlocks when ready</div>
            </div>
          </div>
          ${p ? `
            <div>
              <div style="font-size:16px;font-weight:600">${esc(p.deviceName)}</div>
              <div style="font-size:12.5px;color:var(--muted)">${esc(p.host)}:${p.port}${p.lanAddresses?.length > 1 ? " · " + p.lanAddresses.join(", ") : ""}</div>
            </div>
            <div class="chip-row">
              <button class="btn btn-secondary btn-sm" id="copyQrBtn" ${blurred ? "disabled" : ""}>${I.copy}<span>Copy QR data</span></button>
              <button class="btn btn-secondary btn-sm" id="newQrBtn" ${blurred ? "disabled" : ""}>${I.refresh}<span>New QR</span></button>
              <button class="btn btn-danger btn-sm" id="stopRecvBtn">Stop receiving</button>
            </div>` : ""}
        </div>
        ${renderProgressCard()}`;
    }

    if (state.shareMode === "send") {
      return `
        ${renderHwBar()}
        ${renderProgressCard()}
        <div class="card" style="display:flex;flex-direction:column;gap:14px">
          <div class="segmented">
            <button class="seg-btn ${state.sendTab === "nearby" ? "active" : ""}" data-stab="nearby">${I.share}<span>Nearby</span></button>
            <button class="seg-btn ${state.sendTab === "qr" ? "active" : ""}" data-stab="qr">${I.qr}<span>Paste QR URI</span></button>
            <button class="seg-btn ${state.sendTab === "manual" ? "active" : ""}" data-stab="manual">${I.edit}<span>Manual IP</span></button>
          </div>

          ${state.sendTab === "nearby" ? `
            <div style="display:flex;justify-content:space-between;align-items:center">
              <div>
                <div style="font-weight:600;font-size:15px">Nearby receivers</div>
                <div style="font-size:12px;color:var(--muted)">${state.scanning ? "Scanning LAN for 3.5s…" : state.peers.length === 0 ? "Tap Refresh to discover Android / Linux / Windows peers" : state.peers.length + " found"}</div>
              </div>
              <button class="btn btn-secondary btn-sm" id="scanBtn" ${state.scanning ? "disabled" : ""}>${I.refresh}<span>${state.scanning ? "Scanning…" : "Refresh"}</span></button>
            </div>
            ${state.hw?.adbConnected ? `
              <div class="doc-row" style="background:var(--mint-bg)">
                <div class="doc-row-icon" style="background:var(--mint);color:var(--status-ink)">USB</div>
                <div style="flex:1"><div class="doc-title">Android USB device (${esc(state.hw.adbDeviceSerial)})</div><div class="doc-meta">Direct USB + Wi-Fi LAN bonding via adb forward</div></div>
                <button class="btn btn-primary btn-sm" data-send-target="127.0.0.1:45789">Select file &amp; send</button>
              </div>` : ""}
            ${state.peers.map((p) => `
              <div class="doc-row" style="background:${p.isReceiving ? "var(--mint-bg)" : "var(--variant)"}">
                <div class="doc-row-icon">${I.download}</div>
                <div style="flex:1;min-width:0">
                  <div class="doc-title">${esc(p.name)}</div>
                  <div class="doc-meta">${p.isReceiving ? "Ready · " : ""}${esc(p.host)}:${p.port} · ${p.mediums.join(" + ")}</div>
                </div>
                <button class="btn btn-primary btn-sm" data-send-target="${esc(p.host)}:${p.port}">Send</button>
              </div>`).join("")}
            ${!state.scanning && state.peers.length === 0 && !state.hw?.adbConnected ? `<div class="empty-state"><strong>No nearby receivers yet</strong>Open Direct Share → Receive on Android, Windows, or Linux, then click Refresh.</div>` : ""}
          ` : state.sendTab === "qr" ? `
            <div>
              <label class="field-label">Paste QR pairing data (<code>vaulty://ds1?...</code>)</label>
              <input id="qrPasteInput" class="input" placeholder="vaulty://ds1?v=1&..." value="${esc(state.qrPaste)}" />
            </div>
            <div><button class="btn btn-primary" id="qrSendBtn">${I.share}<span>Parse QR, select file &amp; send</span></button></div>
          ` : `
            <div style="display:flex;gap:12px;align-items:flex-end;flex-wrap:wrap">
              <div style="flex:1;min-width:200px"><label class="field-label">Host IP</label><input id="mHost" class="input" placeholder="192.168.1.x or 127.0.0.1" value="${esc(state.manualHost)}" /></div>
              <div style="width:120px"><label class="field-label">Port</label><input id="mPort" class="input" type="number" min="1" max="65535" value="${esc(state.manualPort)}" /></div>
              <button class="btn btn-primary" id="mSendBtn">${I.share}<span>Select file &amp; send</span></button>
            </div>
          `}
        </div>`;
    }

    return `
      ${renderHwBar()}
      <div class="grid-2">
        <div class="card interactive" id="goReceive" style="display:flex;align-items:center;gap:16px;padding:24px">
          <div style="width:52px;height:52px;border-radius:14px;background:var(--mint-bg);display:grid;place-items:center;flex-shrink:0">${I.download}</div>
          <div style="flex:1">
            <div style="font-size:19px;font-weight:600">Receive</div>
            <div style="font-size:13px;color:var(--muted)">${state.receiving ? "Active on port 45789 · Broadcasts LAN beacon + USB adb reverse" : "Show QR pairing code &amp; listen on USB + LAN"}</div>
          </div>
          ${I.forward}
        </div>
        <div class="card interactive" id="goSend" style="display:flex;align-items:center;gap:16px;padding:24px">
          <div style="width:52px;height:52px;border-radius:14px;background:var(--container);color:var(--primary);display:grid;place-items:center;flex-shrink:0">${I.share}</div>
          <div style="flex:1">
            <div style="font-size:19px;font-weight:600">Send</div>
            <div style="font-size:13px;color:var(--muted)">Bond USB + Wi-Fi/Ethernet LAN · Rust Data Plane v3.1 + FastCDC delta</div>
          </div>
          ${I.forward}
        </div>
      </div>
      ${renderProgressCard()}
      ${state.history.length > 0 ? `
        <div class="card">
          <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
            <div style="font-size:16px;font-weight:600">Recent transfers</div>
            <button class="btn btn-ghost btn-sm" id="clearHistBtn" style="color:var(--danger)">${I.trash}<span>Clear</span></button>
          </div>
          ${state.history.slice(0, 8).map((h) => `
            <div class="doc-row" style="margin-bottom:6px;cursor:default">
              <div class="doc-row-icon" style="background:${h.status === "completed" ? "var(--mint-bg)" : "var(--danger-bg)"};color:${h.status === "completed" ? "var(--ink)" : "var(--danger)"}">${h.direction === "sent" ? "TX" : "RX"}</div>
              <div style="flex:1;min-width:0">
                <div class="doc-title">${esc(h.fileName)}</div>
                <div class="doc-meta">${bytesLabel(h.sizeBytes)} · ${(h.durationMs / 1000).toFixed(1)}s · ${h.mediums?.join(" + ") || "LAN"} · ${esc(h.status)}</div>
              </div>
              <span style="font-size:12px;font-weight:600;color:var(--muted)">${h.peakBps > 0 ? bytesLabel(h.peakBps) + "/s" : ""}</span>
            </div>`).join("")}
        </div>` : ""}`;
  }

  function renderSettings() {
    const p = state.prefs || {};
    return `
      <div class="card">
        <div class="setting-row">
          <div>
            <div class="setting-title">${state.account.mode === "google" ? "Google Account connected" : "Private Local Vault"}</div>
            <div class="setting-desc">${state.account.mode === "google" ? esc(state.account.email || "") : "Offline encrypted storage — connect Google Drive to sync across Android, Windows & Linux."}</div>
          </div>
          <div class="chip-row">
            <button class="btn btn-secondary btn-sm" id="sOpenOAuth">${I.google}<span>${state.account.mode === "google" ? "Switch Google" : "Connect Google"}</span></button>
            <button class="btn btn-danger btn-sm" id="sSignOut">Sign out</button>
          </div>
        </div>
        <div class="setting-row">
          <div><div class="setting-title">Device name (Direct Share)</div><div class="setting-desc">Shown to nearby Android, Windows &amp; Linux devices.</div></div>
          <div style="display:flex;gap:8px;width:260px">
            <input id="sDeviceName" class="input" value="${esc(p.deviceName || "")}" />
            <button class="btn btn-secondary btn-sm" id="sSaveName">Save</button>
          </div>
        </div>
        <div class="setting-row">
          <div><div class="setting-title">Theme</div><div class="setting-desc">Matches Vaulty Android Warm Paper &amp; Dark palettes.</div></div>
          <select id="sTheme" class="select" style="width:150px">
            <option value="system" ${p.theme === "system" ? "selected" : ""}>System</option>
            <option value="light" ${p.theme === "light" ? "selected" : ""}>Light</option>
            <option value="dark" ${p.theme === "dark" ? "selected" : ""}>Dark</option>
          </select>
        </div>
        <div class="setting-row">
          <div><div class="setting-title">Language</div><div class="setting-desc">Switch between English and हिन्दी (Devanagari).</div></div>
          <select id="sLang" class="select" style="width:150px">
            <option value="en" ${p.language !== "hi" ? "selected" : ""}>English</option>
            <option value="hi" ${p.language === "hi" ? "selected" : ""}>हिन्दी</option>
          </select>
        </div>
        <div class="setting-row">
          <div><div class="setting-title">Renewal reminder window</div><div class="setting-desc">Flag documents expiring within this many days.</div></div>
          <select id="sRemDays" class="select" style="width:150px">
            <option value="7" ${p.reminderDays === 7 ? "selected" : ""}>7 days</option>
            <option value="14" ${p.reminderDays === 14 ? "selected" : ""}>14 days</option>
            <option value="30" ${p.reminderDays === 30 ? "selected" : ""}>30 days</option>
          </select>
        </div>
        <div class="setting-row">
          <div><div class="setting-title">App Lock (PIN / passphrase)</div><div class="setting-desc">${state.account.lockEnabled ? "Enabled — required to open Vaulty." : "Disabled — add a local lock for extra privacy."}</div></div>
          <button class="btn btn-secondary btn-sm" id="sLockBtn">${I.lock}<span>${state.account.lockEnabled ? "Remove lock" : "Set PIN lock"}</span></button>
        </div>
        <div class="setting-row">
          <div><div class="setting-title">Encrypted offline cache</div><div class="setting-desc">${bytesLabel(state.cacheBytes)} currently stored encrypted on disk.</div></div>
          <button class="btn btn-secondary btn-sm" id="sClearCache">Clear cache</button>
        </div>
        <div class="setting-row">
          <div><div class="setting-title">Export backup (ZIP)</div><div class="setting-desc">Save all cached documents and metadata to a private ZIP archive.</div></div>
          <button class="btn btn-secondary btn-sm" id="sExportZip">${I.download}<span>Export ZIP</span></button>
        </div>
        <div class="setting-row">
          <div><div class="setting-title" style="color:var(--danger)">Delete local vault data</div><div class="setting-desc">Removes encrypted cache and signs out on this computer.</div></div>
          <button class="btn btn-danger btn-sm" id="sDeleteAll">Delete my data</button>
        </div>
      </div>`;
  }

  // ── Modals ──────────────────────────────────────────────────────────────────
  async function showDocumentModal(id) {
    const doc = state.docs.find((d) => d.id === id);
    if (!doc) return;
    openModal(`
      <div class="modal-head">
        <h2 class="modal-title">${esc(doc.title)}</h2>
        <button class="btn-icon" id="mClose">${I.close}</button>
      </div>
      <div id="previewArea" class="empty-state">Loading encrypted preview…</div>
      <dl class="info-kv">
        <dt>Owner</dt><dd>${esc(doc.belongsTo)}</dd>
        <dt>Type / Size</dt><dd>${esc(doc.kind.toUpperCase())} · ${bytesLabel(doc.sizeBytes)}</dd>
        <dt>Uploaded</dt><dd>${fmtDate(doc.uploadedAt)}</dd>
        <dt>Tags</dt><dd>${doc.tags?.length ? doc.tags.map((t) => `<span class="pill">#${esc(t)}</span>`).join(" ") : "—"}</dd>
        <dt>Renewal</dt><dd>${doc.renewalRequired && doc.expiry ? esc(doc.expiry) : "None"}</dd>
      </dl>
      <div class="modal-actions">
        <button class="btn btn-secondary" id="dOpenExt">Open externally</button>
        <button class="btn btn-secondary" id="dExport">${I.download}<span>Save copy</span></button>
        <button class="btn btn-secondary" id="dEdit">${I.edit}<span>Edit</span></button>
        <button class="btn btn-danger" id="dTrash">${I.trash}<span>Move to Trash</span></button>
      </div>`, true);
    document.getElementById("mClose").onclick = closeModal;

    let preview = null;
    try {
      preview = await invoke("read_document_preview", { id });
      const area = document.getElementById("previewArea");
      if (area) {
        if (preview.base64Data && preview.mimeType.startsWith("image/")) {
          area.outerHTML = `<img class="preview-frame" src="data:${preview.mimeType};base64,${preview.base64Data}" alt="${esc(doc.title)}" />`;
        } else if (preview.base64Data && preview.mimeType === "application/pdf") {
          area.outerHTML = `<iframe class="preview-frame" style="height:440px" src="data:application/pdf;base64,${preview.base64Data}"></iframe>`;
        } else {
          area.innerHTML = `<strong>${esc(preview.name)}</strong>${preview.fromCache ? "Loaded from encrypted offline cache." : "Downloaded & cached."} Click <b>Open externally</b> to view.`;
        }
      }
      refreshVault(false);
    } catch (e) {
      const area = document.getElementById("previewArea");
      if (area) area.innerHTML = `<span style="color:var(--danger)">${esc(String(e))}</span>`;
    }

    document.getElementById("dOpenExt").onclick = () => {
      if (preview?.savedTempPath) invoke("open_path_external", { path: preview.savedTempPath }).catch((e) => toast(String(e)));
    };
    document.getElementById("dExport").onclick = async () => {
      const dest = await dialog.save({ defaultPath: `${doc.title}.${doc.kind}` });
      if (!dest) return;
      try {
        await invoke("export_document", { id, destPath: dest });
        toast("Saved copy to " + dest);
      } catch (e) { toast(String(e)); }
    };
    document.getElementById("dEdit").onclick = () => showEditDocModal(doc);
    document.getElementById("dTrash").onclick = async () => {
      try {
        await invoke("set_trashed", { id, trashed: true });
        await refreshVault(false);
        closeModal();
        render();
        toast("Moved to Trash");
      } catch (e) { toast(String(e)); }
    };
  }

  function showEditDocModal(doc) {
    openModal(`
      <div class="modal-head"><h2 class="modal-title">Edit document</h2><button class="btn-icon" id="mClose">${I.close}</button></div>
      <form id="editForm" style="display:flex;flex-direction:column;gap:12px">
        <div><label class="field-label">Title</label><input id="eTitle" class="input" required value="${esc(doc.title)}" /></div>
        <div><label class="field-label">Belongs to</label><input id="eOwner" class="input" value="${esc(doc.belongsTo)}" /></div>
        <div><label class="field-label">Tags (comma separated)</label><input id="eTags" class="input" value="${esc((doc.tags || []).join(", "))}" /></div>
        <div style="display:flex;gap:14px;align-items:center">
          <label style="display:flex;align-items:center;gap:8px"><input id="eRen" type="checkbox" ${doc.renewalRequired ? "checked" : ""} /> Renewal required</label>
          <input id="eExp" type="date" class="input" style="max-width:200px" value="${esc((doc.expiry || "").slice(0, 10))}" ${doc.renewalRequired ? "" : "disabled"} />
        </div>
        <div class="modal-actions">
          <button type="button" class="btn btn-secondary" id="eCancel">Cancel</button>
          <button type="submit" class="btn btn-primary">Save changes</button>
        </div>
      </form>`);
    document.getElementById("mClose").onclick = closeModal;
    document.getElementById("eCancel").onclick = closeModal;
    const eRen = document.getElementById("eRen");
    const eExp = document.getElementById("eExp");
    eRen.onchange = () => { eExp.disabled = !eRen.checked; };
    document.getElementById("editForm").onsubmit = async (ev) => {
      ev.preventDefault();
      const updated = {
        ...doc,
        title: document.getElementById("eTitle").value.trim(),
        belongsTo: document.getElementById("eOwner").value.trim(),
        tags: document.getElementById("eTags").value.split(",").map((s) => s.trim()).filter(Boolean),
        renewalRequired: eRen.checked,
        expiry: eRen.checked ? eExp.value || null : null,
      };
      try {
        await invoke("update_document", { doc: updated });
        await refreshVault(false);
        closeModal();
        render();
        toast("Document updated");
      } catch (e) { toast(String(e)); }
    };
  }

  function showApprovalModal(req) {
    openModal(`
      <div class="modal-head"><h2 class="modal-title">${I.download} Incoming file</h2></div>
      <dl class="info-kv">
        <dt>From</dt><dd>${esc(req.senderName)}</dd>
        <dt>File</dt><dd>${esc(req.fileName)}</dd>
        <dt>Size</dt><dd>${bytesLabel(req.sizeBytes)}</dd>
        <dt>Paths</dt><dd>${esc((req.mediums || []).join(" + "))}</dd>
        <dt>Security</dt><dd><span class="pill primary">PIN ${esc(req.pairingPin)}</span></dd>
      </dl>
      <div class="modal-actions">
        <button class="btn btn-secondary" id="apReject">Reject</button>
        <button class="btn btn-primary" id="apAccept">${I.check}<span>Accept</span></button>
      </div>`);
    document.getElementById("apReject").onclick = () => {
      invoke("respond_approval", { transferId: req.transferId, accept: false });
      closeModal();
    };
    document.getElementById("apAccept").onclick = () => {
      invoke("respond_approval", { transferId: req.transferId, accept: true });
      closeModal();
    };
  }

  function showHwModal() {
    const h = state.hw;
    if (!h) return;
    openModal(`
      <div class="modal-head"><h2 class="modal-title">Hardware acceleration profile</h2><button class="btn-icon" id="mClose">${I.close}</button></div>
      <dl class="info-kv">
        <dt>OS / Arch</dt><dd>${esc(h.osName)} · ${esc(h.arch)}</dd>
        <dt>CPU</dt><dd>${esc(h.cpuBrand)} (${h.cpuCores} threads)</dd>
        <dt>Crypto Engine</dt><dd><span class="pill healthy">${esc(h.cryptoAccelLabel)}</span></dd>
        <dt>GPU</dt><dd>${esc(h.gpuName)} (Hardware UI compositing)</dd>
        <dt>Memory</dt><dd>${(h.availRamMb / 1024).toFixed(1)} GB free / ${(h.totalRamMb / 1024).toFixed(1)} GB total</dd>
        <dt>Network</dt><dd>${esc(h.wifiStandard)}${h.wifiFreqMhz >= 5000 ? " · 5 GHz" : ""}${h.wifiLinkMbps ? ` · ${h.wifiLinkMbps} Mbps` : ""}${h.ethernetActive ? " · Ethernet active" : ""}</dd>
        <dt>USB / ADB</dt><dd>${esc(h.usbVersion)}${h.adbConnected ? ` · Connected (${esc(h.adbDeviceSerial)})` : " · No ADB device"}</dd>
        <dt>Best Mode</dt><dd><strong>${esc(h.recommendedMethod)}</strong> (~${Math.round(h.estimatedMaxMbps)} MB/s)</dd>
        <dt>Tuning</dt><dd>${h.recommendedStreams} streams · ${bytesLabel(h.recommendedChunkBytes)} chunks · ${h.recommendedSocketBufMb} MB buffers</dd>
      </dl>
      <p style="font-size:11.5px;color:var(--muted);margin:0">
        Bulk AES-256-GCM, BLAKE3, XXH3-64, FastCDC, and LZ4 execute directly inside native CPU vector instructions (AES-NI / AVX2 / SHA-NI / ARMv8 AES) to avoid PCIe copy latency, while the GPU accelerates UI compositing.
      </p>
      <div class="modal-actions"><button class="btn btn-primary" id="mOk">Done</button></div>`);
    document.getElementById("mClose").onclick = closeModal;
    document.getElementById("mOk").onclick = closeModal;
  }

  function showTransferOptionsModal() {
    const c = state.transferCfg;
    openModal(`
      <div class="modal-head"><h2 class="modal-title">Transfer options</h2><button class="btn-icon" id="mClose">${I.close}</button></div>
      <label class="setting-row" style="cursor:pointer"><div><div class="setting-title">Wi-Fi / Ethernet LAN</div><div class="setting-desc">Bond high-speed LAN links</div></div><input id="optWifi" type="checkbox" ${c.wifiEnabled ? "checked" : ""} /></label>
      <label class="setting-row" style="cursor:pointer"><div><div class="setting-title">USB cable (ADB / RNDIS)</div><div class="setting-desc">Auto-tunnel Android devices over USB</div></div><input id="optUsb" type="checkbox" ${c.usbEnabled ? "checked" : ""} /></label>
      <label class="setting-row" style="cursor:pointer"><div><div class="setting-title">Turbo (wire speed)</div><div class="setting-desc">Encrypted handshake + raw checksummed chunks</div></div><input id="optTurbo" type="checkbox" ${c.turboWireSpeed ? "checked" : ""} /></label>
      <label class="setting-row" style="cursor:pointer"><div><div class="setting-title">Auto-compress</div><div class="setting-desc">LZ4 / Deflate on compressible files; skips photos/video</div></div><input id="optComp" type="checkbox" ${c.autoCompress ? "checked" : ""} /></label>
      <div class="modal-actions"><button class="btn btn-primary" id="optSave">Save</button></div>`);
    document.getElementById("mClose").onclick = closeModal;
    document.getElementById("optSave").onclick = () => {
      c.wifiEnabled = document.getElementById("optWifi").checked;
      c.usbEnabled = document.getElementById("optUsb").checked;
      c.turboWireSpeed = document.getElementById("optTurbo").checked;
      c.autoCompress = document.getElementById("optComp").checked;
      closeModal();
      render();
    };
  }

  async function pickAndSend(host, port) {
    if (!host || !port || port < 1 || port > 65535) {
      toast("Enter a valid host IP and port (1–65535).");
      return;
    }
    const selected = await dialog.open({ multiple: false });
    if (!selected || typeof selected !== "string") return;
    state.lastSendTarget = { filePath: selected, host, port };
    try {
      await invoke("send_direct_file", {
        filePath: selected,
        host,
        port,
        config: state.transferCfg,
      });
    } catch (e) {
      toast(String(e));
    }
  }

  // ── Main Shell Render ───────────────────────────────────────────────────────
  function render() {
    const root = document.getElementById("root");
    if (!state.account || state.account.mode === "signed_out") {
      root.innerHTML = renderWelcome();
      document.getElementById("wGoogle").onclick = () => invoke("open_oauth_window").catch((e) => toast(String(e)));
      document.getElementById("wLocal").onclick = async () => {
        state.account = await invoke("open_local_vault");
        await refreshVault(false);
        render();
      };
      return;
    }
    if (state.account.locked) {
      root.innerHTML = renderLockScreen();
      document.getElementById("lockForm").onsubmit = async (ev) => {
        ev.preventDefault();
        const pin = document.getElementById("lockPin").value;
        const ok = await invoke("unlock_vault", { pin });
        if (ok) {
          state.account.locked = false;
          await refreshVault(false);
          render();
        } else {
          const err = document.getElementById("lockErr");
          err.textContent = "Incorrect PIN or passphrase.";
          err.classList.remove("hidden");
        }
      };
      return;
    }

    const nav = [
      ["home", I.home, tr("home"), null],
      ["documents", I.folder, tr("documents"), activeDocs().length],
      ["search", I.search, tr("search"), null],
      ["upload", I.upload, tr("upload"), null],
      ["alerts", I.bell, tr("alerts"), state.alerts.length || null, state.alerts.some((a) => a.status === "overdue")],
      ["share", I.share, tr("share"), null],
      ["trash", I.trash, tr("trash"), trashedDocs().length || null],
      ["settings", I.settings, tr("settings"), null],
    ];
    const titles = {
      home: [tr("homeTitle"), tr("homeSub")],
      documents: [tr("docsTitle"), tr("docsSub")],
      search: [tr("searchTitle"), tr("searchSub")],
      upload: [tr("uploadTitle"), tr("uploadSub")],
      alerts: [tr("alertsTitle"), tr("alertsSub")],
      share: [state.shareMode === "receive" ? "Receive" : state.shareMode === "send" ? "Send" : tr("shareTitle"), tr("shareSub")],
      trash: [tr("trashTitle"), tr("trashSub")],
      settings: [tr("settingsTitle"), tr("settingsSub")],
    };
    const [pageTitle, pageSub] = titles[state.route];
    const body = {
      home: renderHome,
      documents: renderDocuments,
      search: renderSearch,
      upload: renderUpload,
      alerts: renderAlerts,
      share: renderShare,
      trash: renderTrash,
      settings: renderSettings,
    }[state.route]();

    const st = state.storage || { vaultBytes: 0, totalBytes: 15 * 1024 ** 3 };
    const cap = st.totalBytes || 15 * 1024 ** 3;

    root.innerHTML = `
      <div class="app-shell">
        <aside class="sidebar">
          <div class="brand">
            <div class="brand-mark"><img src="vendor/vaulty_icon.svg" alt="Vaulty" /></div>
            <div>
              <div class="brand-title">vaulty</div>
              <div class="brand-sub">Desktop · Rust + Tauri</div>
            </div>
          </div>
          <button class="btn btn-primary" id="sideAddBtn" style="width:100%;margin-bottom:4px">${I.plus}<span>${tr("addDocument")}</span></button>
          <nav class="nav-list">
            ${nav.map(([id, icon, label, count, isAlert]) => `
              <button class="nav-item ${state.route === id ? "active" : ""}" data-nav="${id}">
                ${icon}<span>${label}</span>
                ${count ? `<span class="nav-badge ${isAlert ? "alert" : ""}">${count}</span>` : ""}
              </button>`).join("")}
          </nav>
          <div class="shortcuts-hint">Ctrl+K Search · Ctrl+U Upload</div>
          <div class="sidebar-footer">
            <div class="sidebar-storage-row"><span>${bytesLabel(st.vaultBytes)} vault</span><span>${bytesLabel(cap)}</span></div>
            <div class="bar-track" style="height:5px"><div class="bar-fill" style="width:${Math.min(100, (st.vaultBytes / cap) * 100).toFixed(1)}%"></div></div>
            <div class="sidebar-account">
              <span class="status-dot ${state.account.offline ? "offline" : ""}"></span>
              <span>${esc(state.account.mode === "google" ? (state.account.email || "Google Drive") : "Encrypted offline vault")}</span>
            </div>
          </div>
        </aside>

        <main class="main-pane">
          <header class="topbar">
            <div style="display:flex;align-items:center;gap:12px">
              ${state.route === "share" && state.shareMode !== "landing" ? `<button class="btn-icon" id="dsBackBtn">${I.back}</button>` : ""}
              <div>
                <h1 class="page-title">${pageTitle}</h1>
                <p class="page-subtitle">${pageSub}</p>
              </div>
            </div>
            <div class="topbar-actions">
              <button class="btn btn-secondary btn-sm" id="topRefreshBtn">${I.refresh}<span>Refresh</span></button>
            </div>
          </header>
          <div class="page-scroll">
            <div class="page-inner">${body}</div>
          </div>
        </main>
      </div>`;

    wireEvents();
  }

  function wireEvents() {
    document.querySelectorAll("[data-nav]").forEach((b) => (b.onclick = () => go(b.dataset.nav)));
    document.getElementById("sideAddBtn").onclick = () => go("upload");
    document.getElementById("topRefreshBtn").onclick = async () => {
      if (state.route === "share") {
        state.hw = await invoke("get_hardware_caps").catch(() => state.hw);
        render();
        toast("Hardware capabilities refreshed");
      } else {
        await refreshVault(true);
        render();
        toast(state.account.offline ? "Offline — showing cached vault" : "Vault synced");
      }
    };

    document.querySelectorAll("[data-open-doc]").forEach((el) => (el.onclick = () => showDocumentModal(el.dataset.openDoc)));

    // Home
    document.querySelectorAll("[data-recent]").forEach((b) => (b.onclick = () => { state.recentTab = b.dataset.recent; render(); }));
    const hqs = document.getElementById("hQuickShare");
    if (hqs) hqs.onclick = () => go("share");
    const hva = document.getElementById("hViewAlerts");
    if (hva) hva.onclick = () => go("alerts");

    // Documents
    const dfi = document.getElementById("docFilterInput");
    if (dfi) dfi.oninput = (e) => {
      const pos = e.target.selectionStart || 0;
      state.docQuery = e.target.value;
      render();
      const next = document.getElementById("docFilterInput");
      if (next) { next.focus(); try { next.setSelectionRange(pos, pos); } catch (_) {} }
    };
    document.querySelectorAll("[data-dkind]").forEach((b) => (b.onclick = () => { state.docFilterKind = b.dataset.dkind; render(); }));
    const tdv = document.getElementById("toggleDocView");
    if (tdv) tdv.onclick = () => { state.docView = state.docView === "grid" ? "list" : "grid"; render(); };

    // Search
    const sf = document.getElementById("searchForm");
    if (sf) {
      sf.onsubmit = async (ev) => {
        ev.preventDefault();
        state.searchQuery = document.getElementById("sQuery").value;
        state.searchFilter = {
          sort: document.getElementById("sSort").value,
          kind: document.getElementById("sKind").value || null,
          owner: document.getElementById("sOwner").value.trim() || null,
          renewal: document.getElementById("sRenewal").value === "" ? null : document.getElementById("sRenewal").value === "true",
          tags: [],
        };
        state.searchResults = await invoke("search_documents", { query: state.searchQuery, filter: state.searchFilter });
        render();
      };
      document.getElementById("sSaveBtn").onclick = async () => {
        const name = (document.getElementById("sQuery").value || "Saved filter").trim();
        state.savedSearches = await invoke("save_search", {
          search: { name, query: document.getElementById("sQuery").value, filter: state.searchFilter },
        });
        render();
        toast("Saved search: " + name);
      };
    }
    document.querySelectorAll("[data-saved-search]").forEach((b) => (b.onclick = async (ev) => {
      if (ev.target.dataset.delSaved) {
        ev.stopPropagation();
        state.savedSearches = await invoke("delete_saved_search", { name: ev.target.dataset.delSaved });
        render();
        return;
      }
      const s = state.savedSearches.find((x) => x.name === b.dataset.savedSearch);
      if (s) {
        state.searchQuery = s.query;
        state.searchFilter = s.filter;
        state.searchResults = await invoke("search_documents", { query: s.query, filter: s.filter });
        render();
      }
    }));

    // Upload
    const dz = document.getElementById("dropzone");
    const pickBtn = document.getElementById("pickUploadBtn");
    const startPick = async () => {
      const p = await dialog.open({ multiple: false });
      if (p && typeof p === "string") {
        const name = p.split(/[\\/]/).pop();
        state.uploadDraft = { path: p, fileName: name, title: name.replace(/\.[^.]+$/, ""), belongsTo: state.account.name || "" };
        render();
      }
    };
    if (pickBtn) pickBtn.onclick = startPick;
    if (dz) dz.onclick = (e) => { if (e.target.id !== "pickUploadBtn") startPick(); };
    const uRen = document.getElementById("uRenewal");
    if (uRen) uRen.onchange = () => { document.getElementById("uExpiry").disabled = !uRen.checked; };
    const uClr = document.getElementById("uClear");
    if (uClr) uClr.onclick = () => { state.uploadDraft = null; render(); };
    const uf = document.getElementById("uploadForm");
    if (uf) uf.onsubmit = async (ev) => {
      ev.preventDefault();
      const btn = document.getElementById("uSubmit");
      btn.disabled = true;
      try {
        await invoke("upload_document", {
          path: state.uploadDraft.path,
          title: document.getElementById("uTitle").value.trim(),
          belongsTo: document.getElementById("uOwner").value.trim(),
          tags: document.getElementById("uTags").value.split(",").map((s) => s.trim()).filter(Boolean),
          renewalRequired: document.getElementById("uRenewal").checked,
          expiry: document.getElementById("uRenewal").checked ? document.getElementById("uExpiry").value || null : null,
        });
        state.uploadDraft = null;
        await refreshVault(false);
        go("documents");
        toast("Document encrypted & saved");
      } catch (e) {
        toast(String(e));
        btn.disabled = false;
      }
    };

    // Trash
    document.querySelectorAll("[data-restore]").forEach((b) => (b.onclick = async () => {
      await invoke("set_trashed", { id: b.dataset.restore, trashed: false });
      await refreshVault(false);
      render();
      toast("Document restored");
    }));
    document.querySelectorAll("[data-purge]").forEach((b) => (b.onclick = async () => {
      if (!confirm("Permanently delete this document? This cannot be undone.")) return;
      await invoke("delete_permanently", { id: b.dataset.purge });
      await refreshVault(false);
      render();
      toast("Permanently deleted");
    }));

    // Direct Share
    const dsBack = document.getElementById("dsBackBtn");
    if (dsBack) dsBack.onclick = () => { state.shareMode = "landing"; render(); };
    const dsHw = document.getElementById("dsHwModal");
    if (dsHw) dsHw.onclick = showHwModal;
    const dsOpts = document.getElementById("dsOptsModal");
    if (dsOpts) dsOpts.onclick = showTransferOptionsModal;
    const goRecv = document.getElementById("goReceive");
    if (goRecv) goRecv.onclick = async () => {
      state.shareMode = "receive";
      state.qrOverlayText = "Starting listener & USB tunnel…";
      render();
      try {
        const info = await invoke("start_receiving", { outputDir: null });
        state.pairing = info;
        state.receiving = true;
        setTimeout(() => render(), 60);
      } catch (e) {
        toast(String(e));
        state.shareMode = "landing";
        render();
      }
    };
    const goSend = document.getElementById("goSend");
    if (goSend) goSend.onclick = async () => {
      state.shareMode = "send";
      state.sendTab = "nearby";
      state.hw = await invoke("get_hardware_caps").catch(() => state.hw);
      render();
      runScan();
    };
    const stopRecv = document.getElementById("stopRecvBtn");
    if (stopRecv) stopRecv.onclick = async () => {
      await invoke("stop_receiving");
      state.receiving = false;
      state.pairing = null;
      state.shareMode = "landing";
      render();
    };
    const copyQr = document.getElementById("copyQrBtn");
    if (copyQr) copyQr.onclick = () => { navigator.clipboard?.writeText(state.pairing.uri); toast("QR pairing data copied (3 min TTL)"); };
    const newQr = document.getElementById("newQrBtn");
    if (newQr) newQr.onclick = async () => {
      if (state.qrMorphing) return;
      state.qrMorphing = true;
      state.qrOverlayText = "Refreshing QR…";
      render();
      await new Promise((r) => setTimeout(r, 280));
      state.pairing = await invoke("refresh_pairing_qr", { customHost: null });
      await new Promise((r) => setTimeout(r, 120));
      state.qrMorphing = false;
      render();
    };
    document.querySelectorAll("[data-stab]").forEach((b) => (b.onclick = () => { state.sendTab = b.dataset.stab; render(); }));
    const scanBtn = document.getElementById("scanBtn");
    if (scanBtn) scanBtn.onclick = runScan;
    document.querySelectorAll("[data-send-target]").forEach((b) => (b.onclick = () => {
      const [h, p] = b.dataset.sendTarget.split(":");
      pickAndSend(h, Number(p));
    }));
    const qrSend = document.getElementById("qrSendBtn");
    if (qrSend) qrSend.onclick = async () => {
      const raw = document.getElementById("qrPasteInput").value.trim();
      state.qrPaste = raw;
      try {
        const parsed = await invoke("parse_qr_payload", { raw });
        pickAndSend(parsed.host, parsed.port);
      } catch (e) { toast(String(e)); }
    };
    const mSend = document.getElementById("mSendBtn");
    if (mSend) mSend.onclick = () => {
      state.manualHost = document.getElementById("mHost").value.trim();
      state.manualPort = document.getElementById("mPort").value.trim();
      pickAndSend(state.manualHost, Number(state.manualPort));
    };
    const txPause = document.getElementById("txPause");
    if (txPause) txPause.onclick = () => invoke("pause_transfer", { paused: state.transferSnap.state !== "paused" });
    const txCancel = document.getElementById("txCancel");
    if (txCancel) txCancel.onclick = () => invoke("cancel_transfer");
    const txDismiss = document.getElementById("txDismiss");
    if (txDismiss) txDismiss.onclick = async () => { await invoke("reset_transfer_snapshot"); state.transferSnap = { state: "idle" }; render(); };
    const txRetry = document.getElementById("txRetry");
    if (txRetry) txRetry.onclick = () => {
      const t = state.lastSendTarget;
      if (t) invoke("send_direct_file", { filePath: t.filePath, host: t.host, port: t.port, config: state.transferCfg }).catch((e) => toast(String(e)));
    };
    const clrHist = document.getElementById("clearHistBtn");
    if (clrHist) clrHist.onclick = async () => { await invoke("clear_transfer_history"); state.history = []; render(); };

    // Settings
    const sOAuth = document.getElementById("sOpenOAuth");
    if (sOAuth) sOAuth.onclick = () => invoke("open_oauth_window");
    const sOut = document.getElementById("sSignOut");
    if (sOut) sOut.onclick = async () => { state.account = await invoke("sign_out", { clearLocal: false }); render(); };
    const sDel = document.getElementById("sDeleteAll");
    if (sDel) sDel.onclick = async () => {
      if (!confirm("Delete all local encrypted vault data and sign out?")) return;
      state.account = await invoke("sign_out", { clearLocal: true });
      state.docs = [];
      render();
    };
    const sSaveName = document.getElementById("sSaveName");
    if (sSaveName) sSaveName.onclick = async () => {
      state.prefs = await invoke("save_preferences", { prefs: { ...state.prefs, deviceName: document.getElementById("sDeviceName").value.trim() } });
      toast("Device name saved");
    };
    const sTheme = document.getElementById("sTheme");
    if (sTheme) sTheme.onchange = async () => {
      state.prefs = await invoke("save_preferences", { prefs: { ...state.prefs, theme: sTheme.value } });
      applyTheme();
      render();
    };
    const sLang = document.getElementById("sLang");
    if (sLang) sLang.onchange = async () => {
      state.prefs = await invoke("save_preferences", { prefs: { ...state.prefs, language: sLang.value } });
      applyTheme();
      render();
    };
    const sRem = document.getElementById("sRemDays");
    if (sRem) sRem.onchange = async () => {
      state.prefs = await invoke("save_preferences", { prefs: { ...state.prefs, reminderDays: Number(sRem.value) } });
      state.alerts = await invoke("get_renewal_alerts");
      render();
    };
    const sLock = document.getElementById("sLockBtn");
    if (sLock) sLock.onclick = async () => {
      if (state.account.lockEnabled) {
        state.account = await invoke("set_app_lock", { pin: null });
        toast("App Lock removed");
        render();
      } else {
        const pin = prompt("Choose a PIN or passphrase (at least 4 characters):");
        if (!pin) return;
        try {
          state.account = await invoke("set_app_lock", { pin });
          toast("App Lock enabled");
          render();
        } catch (e) { toast(String(e)); }
      }
    };
    const sClearCache = document.getElementById("sClearCache");
    if (sClearCache) sClearCache.onclick = async () => {
      await invoke("clear_file_cache");
      state.cacheBytes = await invoke("get_cache_bytes");
      render();
      toast("File cache cleared");
    };
    const sExpZip = document.getElementById("sExportZip");
    if (sExpZip) sExpZip.onclick = async () => {
      const dest = await dialog.save({ defaultPath: "vaulty-backup.zip" });
      if (!dest) return;
      try {
        const sz = await invoke("export_backup_zip", { destPath: dest });
        toast(`Backup exported (${bytesLabel(sz)})`);
      } catch (e) { toast(String(e)); }
    };
  }

  async function runScan() {
    if (state.scanning) return;
    state.scanning = true;
    render();
    try {
      state.peers = await invoke("scan_peers", { durationMs: 3500 });
    } catch (e) {
      toast(String(e));
    } finally {
      state.scanning = false;
      render();
    }
  }

  boot();
})();

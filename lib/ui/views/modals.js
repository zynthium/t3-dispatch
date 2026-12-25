/**
 * Native <dialog closedby="any"> modals with pointerdown/pointerup fallback
 * when !('closedBy' in HTMLDialogElement.prototype).
 * Unifies 3-tab model capability profile & prompts, quirks CRUD, and per-model
 * provider priority sorting in #model-dialog.
 */

import {
  store,
  UI_PREFS,
  EFFORT_OPTIONS,
  collectKnownDomains,
  apiPost,
  toast,
  esc,
  fmtRem,
  countWords,
  stripModelPrefix,
  extractModelIdFromTarget,
  instDisplayName,
  formatScopeDisplay,
  tierBadgeHtml,
  rankPillHtml,
  compareEffectiveProvider,
} from "../api.js";

const chipState = {
  preferred: [],
  avoid: [],
  isComposing: false,
};

function showModalDialog(dialog) {
  if (!dialog) return;
  if (!dialog.open) dialog.showModal();
}

export function closeDialog(id) {
  const dialog = document.getElementById(id);
  if (dialog && dialog.open) dialog.close();
}

export function initDialogs() {
  for (const dialog of document.querySelectorAll("dialog")) {
    dialog.addEventListener("close", () => {
      dialog.returnValue = "";
      if (dialog.id === "model-dialog") {
        store.activeModelDialogId = null;
        store.activeModelDialogTarget = "";
        closeQuirkForm();
      }
    });
  }

  // Fallback light-dismiss when closedby="any" is unsupported (e.g. Safari)
  if (!("closedBy" in HTMLDialogElement.prototype)) {
    const outside = (e, dialog) => {
      const r = dialog.getBoundingClientRect();
      return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
    };
    for (const dialog of document.querySelectorAll('dialog[closedby="any"]')) {
      let pressedOutside = false;
      dialog.addEventListener("pointerdown", (e) => {
        pressedOutside = outside(e, dialog);
      });
      dialog.addEventListener("pointerup", (e) => {
        if (pressedOutside && outside(e, dialog)) dialog.close();
        pressedOutside = false;
      });
    }
  }
}

function getRepresentativeModel(mid, targetKey) {
  const st = store.state;
  if (!st || !Array.isArray(st.models)) return null;
  if (targetKey && !targetKey.startsWith("*:") && !targetKey.includes("*")) {
    const exact = st.models.find((m) => m.key === targetKey);
    if (exact) return exact;
  }
  if (!mid) return null;
  const members = st.models.filter((m) => m.model_id === mid);
  return members.find((m) => m.enabled) || members[0] || null;
}

function getSelectedBannedEfforts() {
  const group = document.getElementById("pm-ban-eff-group");
  if (!group) return [];
  return Array.from(group.querySelectorAll('input[type="checkbox"]:checked'))
    .map((el) => el.value.trim().toLowerCase())
    .filter(Boolean);
}

function setSelectedBannedEfforts(bannedList, baseBannedList = []) {
  const bannedSet = new Set((bannedList || []).map((e) => String(e).trim().toLowerCase()));
  const baseSet = new Set((baseBannedList || []).map((e) => String(e).trim().toLowerCase()));
  const group = document.getElementById("pm-ban-eff-group");
  if (!group) return;
  for (const label of group.querySelectorAll(".effort-pill")) {
    const chk = label.querySelector('input[type="checkbox"]');
    if (!chk) continue;
    const val = chk.value.trim().toLowerCase();
    chk.checked = bannedSet.has(val);
    const isBase = baseSet.has(val);
    label.classList.toggle("is-base-banned", isBase);
    let tag = label.querySelector(".effort-pill-base-tag");
    if (isBase && !tag) {
      tag = document.createElement("span");
      tag.className = "effort-pill-base-tag";
      tag.textContent = "基线";
      label.appendChild(tag);
    } else if (!isBase && tag) {
      tag.remove();
    }
  }
  const hintEl = document.getElementById("pm-ban-eff-hint");
  if (hintEl) {
    hintEl.textContent = baseSet.size ? `routing 基线已禁: ${Array.from(baseSet).join(", ")}` : "";
  }
}

/* ---------------------------------------------------------------------------
 * Chip-Tag Domain Editor (IME-safe Enter + suggestions)
 * ------------------------------------------------------------------------- */
function renderChipList(field) {
  const listEl = document.getElementById(field === "avoid" ? "pm-avoid-chips" : "pm-pref-chips");
  if (!listEl) return;
  const values = chipState[field] || [];
  listEl.innerHTML = values
    .map(
      (v) => `<span class="chip-tag">${esc(v)}<button type="button" class="chip-tag-rm" data-action="remove-domain-chip" data-field="${esc(field)}" data-value="${esc(v)}" aria-label="移除 ${esc(v)}">×</button></span>`
    )
    .join("");
}

export function renderDomainSuggestions(field) {
  const box = document.getElementById(field === "avoid" ? "pm-avoid-suggest" : "pm-pref-suggest");
  const inp = document.getElementById(field === "avoid" ? "pm-avoid-input" : "pm-pref-input");
  if (!box) return;
  const query = (inp ? inp.value : "").trim().toLowerCase();
  const chosen = new Set(chipState[field] || []);
  const otherChosen = new Set(chipState[field === "avoid" ? "preferred" : "avoid"] || []);
  const known = collectKnownDomains(store.state);
  const cands = known
    .filter((d) => !chosen.has(d) && !otherChosen.has(d))
    .filter((d) => !query || d.toLowerCase().includes(query))
    .slice(0, 8);
  box.innerHTML = cands
    .map(
      (d) => `<button type="button" class="chip-suggest-btn" data-action="add-domain-chip" data-field="${esc(field)}" data-value="${esc(d)}">+ ${esc(d)}</button>`
    )
    .join("");
}

function setDomainChips(field, list) {
  const uniq = [];
  for (const item of list || []) {
    const s = String(item || "").trim();
    if (s && !uniq.includes(s)) uniq.push(s);
  }
  chipState[field] = uniq;
  const inp = document.getElementById(field === "avoid" ? "pm-avoid-input" : "pm-pref-input");
  if (inp) inp.value = "";
  renderChipList(field);
  renderDomainSuggestions(field);
}

export function addDomainChip(field, rawValue) {
  if (field !== "preferred" && field !== "avoid") return;
  const parts = String(rawValue || "")
    .split(/[,，\s]+/)
    .map((s) => s.trim())
    .filter(Boolean);
  if (!parts.length) return;
  let changed = false;
  for (const p of parts) {
    if (!chipState[field].includes(p)) {
      chipState[field].push(p);
      changed = true;
    }
  }
  const inp = document.getElementById(field === "avoid" ? "pm-avoid-input" : "pm-pref-input");
  if (inp) inp.value = "";
  if (changed) renderChipList(field);
  renderDomainSuggestions(field);
  renderEffectiveProfileSummary();
}

export function removeDomainChip(field, value) {
  if (field !== "preferred" && field !== "avoid") return;
  chipState[field] = chipState[field].filter((v) => v !== value);
  renderChipList(field);
  renderDomainSuggestions(field);
  renderEffectiveProfileSummary();
}

export function commitPendingChipInput(field) {
  const inp = document.getElementById(field === "avoid" ? "pm-avoid-input" : "pm-pref-input");
  if (!inp) return;
  const val = inp.value.trim();
  if (val) addDomainChip(field, val);
}

export function handleChipComposition(isStart) {
  chipState.isComposing = Boolean(isStart);
}

export function handleChipKeydown(e) {
  const inp = e.target.closest("[data-chip-input]");
  if (!inp) return;
  const field = inp.dataset.chipInput;
  if (e.isComposing || e.keyCode === 229 || chipState.isComposing) return;

  if (e.key === "Enter" || e.key === "," || e.key === "，") {
    const val = inp.value.trim();
    if (val) {
      e.preventDefault();
      addDomainChip(field, val);
    } else if (e.key === "Enter") {
      e.preventDefault();
    }
  } else if (e.key === "Backspace" && !inp.value && chipState[field].length) {
    chipState[field].pop();
    renderChipList(field);
    renderDomainSuggestions(field);
    renderEffectiveProfileSummary();
  }
}

/* ---------------------------------------------------------------------------
 * Live Merged Effective-Profile Summary & Budget Meters
 * ------------------------------------------------------------------------- */
function computeLiveMergedProfile() {
  const targetVal = (document.getElementById("pm-target")?.value || "").trim();
  const editVal = (document.getElementById("pm-edit")?.value || "").trim();
  const revVal = (document.getElementById("pm-rev")?.value || "").trim();
  const statusVal = (document.getElementById("pm-status")?.value || "active").trim().toLowerCase();
  const editingId = (document.getElementById("pm-id")?.value || "").trim();
  const curDefEff = (document.getElementById("pm-def-eff")?.value || "").trim().toLowerCase();
  const curBanEffs = getSelectedBannedEfforts();
  const curActive = statusVal !== "disabled" && statusVal !== "expired" && statusVal !== "rejected";

  const mid = store.activeModelDialogId || extractModelIdFromTarget(targetVal);
  const rep = getRepresentativeModel(mid, targetVal);
  const prof = rep && rep.personalization ? rep.personalization : null;

  const baseStrengths = prof ? [...(prof.base_domain_strengths || [])] : [];
  const baseBanned = prof ? [...(prof.base_banned_efforts || [])] : [];
  const matchedQuirks = prof ? [...(prof.matched_quirks || [])] : [];
  const allMatchedPrompts = prof ? [...(prof.matched_prompts || [])] : [];

  const otherPrompts = allMatchedPrompts.filter((p) => {
    if (editingId && p.id === editingId) return false;
    if (targetVal && p.target === targetVal) return false;
    return true;
  });

  const editRules = [];
  const reviewRules = [];
  let quirkBriefCount = 0;
  let quirkBriefWords = 0;
  let otherPromptEditCount = 0;
  let otherPromptEditWords = 0;

  for (const q of matchedQuirks) {
    if (q.lever === "brief" && q.rule && !editRules.includes(q.rule)) {
      editRules.push(q.rule);
      quirkBriefCount += 1;
      quirkBriefWords += countWords(q.rule);
    }
  }

  const strengthItems = baseStrengths.map((d) => ({ domain: d, source: "基线", kind: "base" }));
  const seenStrengths = new Set(baseStrengths);
  const avoidItems = [];
  const seenAvoid = new Set();
  const bannedMap = new Map();
  for (const b of baseBanned) bannedMap.set(b, "基线");
  let effDefault = "";
  let effDefaultSource = "";

  for (const p of otherPrompts) {
    const srcLabel = p.target || p.id || "继承";
    if (p.edit_prompt && !editRules.includes(p.edit_prompt)) {
      editRules.push(p.edit_prompt);
      otherPromptEditCount += 1;
      otherPromptEditWords += countWords(p.edit_prompt);
    }
    if (p.review_prompt && !reviewRules.includes(p.review_prompt)) {
      reviewRules.push(p.review_prompt);
    }
    for (const d of p.preferred_domains || []) {
      if (!seenStrengths.has(d)) {
        seenStrengths.add(d);
        strengthItems.push({ domain: d, source: srcLabel, kind: "inherited" });
      }
    }
    for (const d of p.avoid_domains || []) {
      if (!seenAvoid.has(d)) {
        seenAvoid.add(d);
        avoidItems.push({ domain: d, source: srcLabel, kind: "inherited" });
      }
    }
    for (const b of p.banned_efforts || []) {
      if (!bannedMap.has(b)) bannedMap.set(b, srcLabel);
    }
    if (p.default_effort) {
      effDefault = p.default_effort;
      effDefaultSource = srcLabel;
    }
  }

  let curEditWords = 0;
  if (curActive) {
    if (editVal && !editRules.includes(editVal)) {
      editRules.push(editVal);
      curEditWords = countWords(editVal);
    }
    if (revVal && !reviewRules.includes(revVal)) {
      reviewRules.push(revVal);
    }
    for (const d of chipState.preferred) {
      if (!seenStrengths.has(d)) {
        seenStrengths.add(d);
        strengthItems.push({ domain: d, source: "当前", kind: "current" });
      }
    }
    for (const d of chipState.avoid) {
      if (!seenAvoid.has(d)) {
        seenAvoid.add(d);
        avoidItems.push({ domain: d, source: "当前", kind: "current" });
      }
    }
    for (const b of curBanEffs) {
      if (!bannedMap.has(b)) bannedMap.set(b, "当前");
    }
    if (curDefEff) {
      effDefault = curDefEff;
      effDefaultSource = "当前";
    }
  }

  const editWords = editRules.reduce((acc, r) => acc + countWords(r), 0);
  const reviewWords = reviewRules.reduce((acc, r) => acc + countWords(r), 0);
  const editOver = editRules.length > 4 || editWords > 120;
  const revOver = reviewRules.length > 4 || reviewWords > 120;

  return {
    hasModel: Boolean(rep),
    mid,
    curActive,
    baseBanned,
    strengthItems,
    avoidItems,
    bannedEntries: Array.from(bannedMap.entries()),
    effDefault,
    effDefaultSource,
    matchedQuirks,
    editRuleCount: editRules.length,
    editWords,
    reviewRuleCount: reviewRules.length,
    reviewWords,
    editOver,
    revOver,
    quirkBriefCount,
    quirkBriefWords,
    otherPromptEditCount,
    otherPromptEditWords,
    curEditWords,
  };
}

export function renderEffectiveProfileSummary() {
  const box = document.getElementById("md-effective-summary");
  if (!box) return;
  const m = computeLiveMergedProfile();
  const editPct = Math.min(100, (m.editWords / 120) * 100);
  const revPct = Math.min(100, (m.reviewWords / 120) * 100);
  const editColor = m.editOver ? "var(--err)" : m.editWords > 90 || m.editRuleCount >= 4 ? "var(--warn)" : "var(--ok)";
  const revColor = m.revOver ? "var(--err)" : m.reviewWords > 90 || m.reviewRuleCount >= 4 ? "var(--warn)" : "var(--ok)";

  const strengthHtml = m.strengthItems.length
    ? m.strengthItems
        .map(
          (it) => `<span class="prov-chip prov-chip-${it.kind}" title="来源: ${esc(it.source)}">${esc(it.domain)} <span class="prov-tag">${esc(it.source)}</span></span>`
        )
        .join("")
    : `<span class="meta-muted">暂无擅长领域</span>`;

  const avoidHtml = m.avoidItems.length
    ? m.avoidItems
        .map(
          (it) => `<span class="prov-chip prov-chip-avoid" title="来源: ${esc(it.source)}">✕ ${esc(it.domain)} <span class="prov-tag">${esc(it.source)}</span></span>`
        )
        .join("")
    : "";

  const effDefaultHtml = m.effDefault
    ? `<span class="prov-chip prov-chip-current">默认: ${esc(m.effDefault)} <span class="prov-tag">${esc(m.effDefaultSource)}</span></span>`
    : `<span class="badge b-neutral">默认: 跟随角色</span>`;
  const bannedHtml = m.bannedEntries
    .map(([eff, src]) => `<span class="prov-chip prov-chip-eff">禁 ${esc(eff)} <span class="prov-tag">${esc(src)}</span></span>`)
    .join("");

  const quirksSummaryHtml = m.matchedQuirks.length
    ? m.matchedQuirks
        .slice(0, 4)
        .map((q) => {
          const isZeroTok = q.lever !== "brief";
          const cls = isZeroTok ? "b-ok" : "b-info";
          const tag = isZeroTok ? `${q.lever}·0tok` : `brief·${q.word_count}w`;
          return `<span class="badge ${cls}" title="${esc(q.rule)}">${esc(q.id)} (${esc(tag)})</span>`;
        })
        .join("") +
      (m.matchedQuirks.length > 4 ? `<span class="meta-muted">+${m.matchedQuirks.length - 4}</span>` : "")
    : `<span class="meta-muted">当前无生效弱点</span>`;

  const statusTag = !m.curActive
    ? `<span class="badge b-neutral">当前草稿已停用（不计入合并）</span>`
    : m.editOver || m.revOver
      ? `<span class="badge b-err">超出合并预算</span>`
      : `<span class="badge b-ok">预算健康</span>`;

  const overAlert =
    m.editOver || m.revOver
      ? `<div class="eff-alert">合并后超出上限（≤ 4 条规则且 ≤ 120 词），保存将被后端拒绝。请精简提示词或先在「已知弱点」中停用冗余 brief 弱点。</div>`
      : "";

  box.innerHTML = `
    <div class="eff-summary-hd">
      <span class="eff-summary-title">实时合并生效画像${m.mid ? ` · <span class="mono">${esc(stripModelPrefix(m.mid))}</span>` : ""}</span>
      ${statusTag}
    </div>
    <div class="eff-budgets">
      <div class="eff-budget-box ${m.editOver ? "is-over" : ""}">
        <div class="eff-budget-top">
          <span>写代码合并预算</span>
          <strong class="mono">${m.editRuleCount}/4 条 · ${m.editWords}/120 词</strong>
        </div>
        <div class="meter"><div class="meter-fill" style="width:${editPct}%;background:${editColor}"></div></div>
        <div class="eff-budget-sub">弱点 ${m.quirkBriefCount}条(${m.quirkBriefWords}w) + 继承 ${m.otherPromptEditCount}条(${m.otherPromptEditWords}w) + 当前 ${m.curEditWords}w</div>
      </div>
      <div class="eff-budget-box ${m.revOver ? "is-over" : ""}">
        <div class="eff-budget-top">
          <span>终验合并预算</span>
          <strong class="mono">${m.reviewRuleCount}/4 条 · ${m.reviewWords}/120 词</strong>
        </div>
        <div class="meter"><div class="meter-fill" style="width:${revPct}%;background:${revColor}"></div></div>
        <div class="eff-budget-sub">所有命中终验规则合并上限 ≤ 4 条 / 120 词</div>
      </div>
    </div>
    ${overAlert}
    <div class="eff-row">
      <span class="eff-row-label">擅长 / 规避</span>
      <div class="eff-chips">${strengthHtml}${avoidHtml}</div>
    </div>
    <div class="eff-row">
      <span class="eff-row-label">推理档位</span>
      <div class="eff-chips">${effDefaultHtml}${bannedHtml}</div>
    </div>
    <div class="eff-row">
      <span class="eff-row-label">命中弱点</span>
      <div class="eff-chips">
        ${quirksSummaryHtml}
        <button type="button" class="link-btn meta-muted" data-action="switch-model-dialog-tab" data-tab="quirks">管理弱点 (${m.matchedQuirks.length}) →</button>
      </div>
    </div>
  `;
}

export function updateModalScopeLabels() {
  const pairs = [
    ["sm-scope", "sm-scope-label"],
    ["pm-target", "pm-target-label"],
  ];
  for (const [inId, lblId] of pairs) {
    const inp = document.getElementById(inId);
    const lbl = document.getElementById(lblId);
    if (inp && lbl) {
      const v = inp.value.trim();
      const d = formatScopeDisplay(v);
      lbl.textContent = v && d !== v ? d : "";
    }
  }
  const pmTarget = document.getElementById("pm-target");
  if (pmTarget && document.getElementById("model-dialog")?.open) {
    store.activeModelDialogTarget = pmTarget.value.trim();
    const inferredMid = extractModelIdFromTarget(pmTarget.value);
    if (inferredMid !== (store.activeModelDialogId || "")) {
      store.activeModelDialogId = inferredMid || null;
      const tabProv = document.getElementById("md-tab-providers");
      if (tabProv) tabProv.hidden = !inferredMid;
      renderModelQuirksPane(inferredMid);
      renderModelProviderPane(inferredMid);
    }
    const rep = getRepresentativeModel(store.activeModelDialogId, store.activeModelDialogTarget);
    const baseBanned = rep && rep.personalization ? rep.personalization.base_banned_efforts || [] : [];
    setSelectedBannedEfforts(getSelectedBannedEfforts(), baseBanned);
    renderEffectiveProfileSummary();
  }
}

export function updateWordMeters() {
  const editEl = document.getElementById("pm-edit");
  const revEl = document.getElementById("pm-rev");
  if (!editEl || !revEl) return;
  const ew = countWords(editEl.value);
  const rw = countWords(revEl.value);
  const editWc = document.getElementById("pm-edit-wc");
  const revWc = document.getElementById("pm-rev-wc");
  if (editWc) editWc.textContent = `${ew} / 120 词`;
  if (revWc) revWc.textContent = `${rw} / 120 词`;

  const setBar = (id, wc) => {
    const bar = document.getElementById(id);
    if (!bar) return;
    bar.style.width = `${Math.min(100, (wc / 120) * 100)}%`;
    bar.style.background = wc > 120 ? "var(--err)" : wc > 90 ? "var(--warn)" : "var(--ok)";
  };
  setBar("pm-edit-bar", ew);
  setBar("pm-rev-bar", rw);
  renderEffectiveProfileSummary();
}

export function switchModelDialogTab(tab) {
  const valid = ["prompt", "quirks", "providers"];
  const nextTab = valid.includes(tab) ? tab : "prompt";
  store.activeModelDialogTab = nextTab;

  const map = [
    ["prompt", "md-tab-prompt", "md-pane-prompt"],
    ["quirks", "md-tab-quirks", "md-pane-quirks"],
    ["providers", "md-tab-providers", "md-pane-providers"],
  ];
  for (const [key, tabId, paneId] of map) {
    const tabEl = document.getElementById(tabId);
    const paneEl = document.getElementById(paneId);
    const active = key === nextTab;
    if (tabEl) {
      tabEl.setAttribute("aria-selected", active ? "true" : "false");
      tabEl.tabIndex = active ? 0 : -1;
    }
    if (paneEl) paneEl.hidden = !active;
  }
}

function populatePromptFields(targetKey, existingRule, mid) {
  const p = existingRule || null;
  const rep = getRepresentativeModel(mid, targetKey);
  const baseBanned = rep && rep.personalization ? rep.personalization.base_banned_efforts || [] : [];

  document.getElementById("pm-id").value = p ? p.id || "" : "";
  document.getElementById("pm-target").value = p ? p.target || "" : targetKey || "";
  document.getElementById("pm-status").value = p ? p.status || "active" : "trial";
  document.getElementById("pm-ttl").value = p ? String(p.ttl_days || 14) : "14";
  document.getElementById("pm-edit").value = p ? p.edit_prompt || "" : "";
  document.getElementById("pm-rev").value = p ? p.review_prompt || "" : "";
  setDomainChips("preferred", p ? p.preferred_domains || [] : []);
  setDomainChips("avoid", p ? p.avoid_domains || [] : []);
  const defEffEl = document.getElementById("pm-def-eff");
  if (defEffEl) {
    const val = p && p.default_effort ? String(p.default_effort).trim().toLowerCase() : "";
    defEffEl.value = EFFORT_OPTIONS.includes(val) ? val : "";
  }
  setSelectedBannedEfforts(p ? p.banned_efforts || [] : [], baseBanned);
  document.getElementById("pm-notes").value = p ? p.notes || "" : "";
  updateWordMeters();
  updateModalScopeLabels();
}

/* ---------------------------------------------------------------------------
 * Tab 2: Known Quirks (quirks.toml CRUD)
 * ------------------------------------------------------------------------- */
function populateQuirkDatalists() {
  const st = store.state;
  const modList = document.getElementById("qm-model-list");
  if (modList) {
    const mids = Array.from(new Set((st && st.models ? st.models : []).map((m) => m.model_id).filter(Boolean))).sort();
    modList.innerHTML = [`<option value="all"></option>`, ...mids.map((m) => `<option value="${esc(m)}"></option>`)].join("");
  }
  const domList = document.getElementById("qm-domain-list");
  if (domList) {
    const doms = ["all", ...collectKnownDomains(st)];
    domList.innerHTML = doms.map((d) => `<option value="${esc(d)}"></option>`).join("");
  }
}

export function updateQuirkFormPreview() {
  const fb = document.getElementById("qm-rule-feedback");
  const lever = (document.getElementById("qm-lever")?.value || "brief").trim().toLowerCase();
  const status = (document.getElementById("qm-status")?.value || "trial").trim().toLowerCase();
  const rule = (document.getElementById("qm-rule")?.value || "").trim();
  const model = (document.getElementById("qm-model")?.value || "").trim();
  if (!fb) return;

  if (!rule) {
    fb.className = "meta-muted";
    fb.textContent = lever === "gate" ? "请输入正则表达式（0 token）" : "请输入规则文本";
    return;
  }

  if (lever === "gate") {
    try {
      RegExp(rule);
      fb.className = "feedback-ok";
      fb.textContent = "✓ 正则语法有效 (0 token)";
    } catch (err) {
      fb.className = "feedback-err";
      fb.textContent = `✕ 正则错误: ${err.message}`;
    }
    return;
  }

  if (lever === "brief") {
    const wc = countWords(rule);
    if (status === "disabled") {
      fb.className = "meta-muted";
      fb.textContent = `${wc} 词（已停用，不占预算）`;
      return;
    }
    if (wc > 120) {
      fb.className = "feedback-err";
      fb.textContent = `${wc} / 120 词（超限）`;
      return;
    }
    const rep = model && model !== "all" ? getRepresentativeModel(model, "") : null;
    if (rep && rep.personalization) {
      const editingId = (document.getElementById("qm-editing-id")?.value || "").trim();
      const existingQuirk = editingId
        ? (rep.personalization.matched_quirks || []).find((q) => q.id === editingId && q.lever === "brief" && q.in_brief !== false)
        : null;
      const otherEditRules = (rep.personalization.edit_rules || []).filter(
        (r) => !(existingQuirk && r === existingQuirk.rule)
      );
      const isDuplicateRule = otherEditRules.includes(rule);
      const baseWords = otherEditRules.reduce((acc, r) => acc + countWords(r), 0);
      const baseRules = otherEditRules.length;
      const nextWords = isDuplicateRule ? baseWords : baseWords + wc;
      const nextRules = isDuplicateRule ? baseRules : baseRules + 1;
      const over = nextRules > 4 || nextWords > 120;
      fb.className = over ? "feedback-err" : nextWords > 90 || nextRules >= 4 ? "feedback-warn" : "feedback-ok";
      fb.textContent = `${wc} 词 · 合并后 ${nextRules}/4 条 (${nextWords}/120 词)`;
    } else {
      fb.className = wc > 90 ? "feedback-warn" : "feedback-ok";
      fb.textContent = `${wc} / 120 词`;
    }
    return;
  }

  fb.className = "feedback-ok";
  fb.textContent = `${lever} 规则 (0 token)`;
}

export function openQuirkForm(existingQuirk = null, defaultModel = "") {
  populateQuirkDatalists();
  const wrap = document.getElementById("md-quirk-form-wrap");
  if (!wrap) return;
  const q = existingQuirk || null;
  const titleEl = document.getElementById("qm-form-title");
  if (titleEl) titleEl.textContent = q ? `编辑弱点 · ${q.id}` : "新增弱点规则";

  const idEl = document.getElementById("qm-id");
  const editIdEl = document.getElementById("qm-editing-id");
  if (idEl) {
    idEl.value = q ? q.id || "" : "";
    idEl.readOnly = Boolean(q);
  }
  if (editIdEl) editIdEl.value = q ? q.id || "" : "";

  document.getElementById("qm-model").value = q ? q.model || "" : defaultModel || store.activeModelDialogId || "all";
  document.getElementById("qm-lever").value = q ? String(q.lever || "brief").toLowerCase() : "brief";
  document.getElementById("qm-domain").value = q ? q.domain || "all" : "all";
  document.getElementById("qm-status").value = q ? String(q.status || "trial").toLowerCase() : "trial";
  document.getElementById("qm-ttl").value = q ? String(q.ttl_days || 60) : "14";
  document.getElementById("qm-rule").value = q ? q.rule || "" : "";
  document.getElementById("qm-evidence").value = q ? q.evidence || "" : "";

  wrap.hidden = false;
  updateQuirkFormPreview();
  const focusTarget = q ? document.getElementById("qm-rule") : document.getElementById("qm-id");
  if (focusTarget) focusTarget.focus();
}

export function closeQuirkForm() {
  const wrap = document.getElementById("md-quirk-form-wrap");
  if (wrap) wrap.hidden = true;
  const editIdEl = document.getElementById("qm-editing-id");
  if (editIdEl) editIdEl.value = "";
  const idEl = document.getElementById("qm-id");
  if (idEl) idEl.readOnly = false;
}

export function renderModelQuirksPane(mid) {
  const st = store.state;
  const listEl = document.getElementById("md-quirks-list");
  const countEl = document.getElementById("md-quirks-count");
  const noteEl = document.getElementById("md-quirks-scope-note");
  if (!st || !listEl) return;

  populateQuirkDatalists();
  const allQuirks = st.quirks || [];
  const relevant = mid
    ? allQuirks.filter((q) => {
        const qm = String(q.model || "").trim().toLowerCase();
        return qm === mid.toLowerCase() || qm === "all";
      })
    : allQuirks.slice();

  relevant.sort((a, b) => {
    const aGlobal = String(a.model || "").trim().toLowerCase() === "all" ? 1 : 0;
    const bGlobal = String(b.model || "").trim().toLowerCase() === "all" ? 1 : 0;
    if (aGlobal !== bGlobal) return aGlobal - bGlobal;
    return String(a.id || "").localeCompare(String(b.id || ""));
  });

  const activeCount = relevant.filter((q) => {
    const s = String(q.status || "trial").toLowerCase();
    return s === "active" || s === "trial";
  }).length;

  if (countEl) {
    countEl.textContent = relevant.length ? `${activeCount}/${relevant.length}` : "";
  }
  if (noteEl) {
    noteEl.textContent = mid
      ? `显示作用于 ${stripModelPrefix(mid)} 及全局 (all) 的弱点规则（生效 ${activeCount} / 共 ${relevant.length} 条）。`
      : `显示全部 quirks.toml 弱点规则（生效 ${activeCount} / 共 ${relevant.length} 条）。`;
  }

  listEl.innerHTML = relevant.length
    ? relevant
        .map((q) => {
          const qid = String(q.id || "");
          const qm = String(q.model || "");
          const qst = String(q.status || "trial").toLowerCase();
          const qlever = String(q.lever || "brief").toLowerCase();
          const isEnabled = qst === "active" || qst === "trial";
          const isGlobal = qm.toLowerCase() === "all";
          const leverBadge =
            qlever === "brief"
              ? `<span class="badge b-info">brief · ${countWords(q.rule)}w</span>`
              : `<span class="badge b-ok">${esc(qlever)} · 0tok</span>`;
          const statusCls = qst === "active" ? "b-ok" : qst === "trial" ? "b-warn" : "b-neutral";
          const scopeBadge = isGlobal
            ? `<span class="badge b-neutral">全局 all</span>`
            : `<span class="badge b-info">${esc(stripModelPrefix(qm))}</span>`;
          const domBadge =
            q.domain && q.domain !== "all" ? `<span class="badge b-neutral">${esc(q.domain)}</span>` : "";

          return `<div class="quirk-card ${isEnabled ? "" : "is-disabled"}">
            <div class="quirk-card-top">
              <div class="quirk-card-meta">
                <strong class="mono">${esc(qid)}</strong>
                ${scopeBadge}
                ${leverBadge}
                <span class="badge ${statusCls}">${esc(qst)}</span>
                ${domBadge}
                <span class="meta-muted">${esc(q.ttl_days || "-")}d</span>
              </div>
              <div class="quirk-card-actions">
                <label class="switch-inline" title="切换启用/停用">
                  <input type="checkbox" switch ${isEnabled ? "checked" : ""} data-action="toggle-quirk-status" data-quirk-id="${esc(qid)}" aria-label="启用或停用弱点 ${esc(qid)}">
                  <span>${isEnabled ? "启用" : "停用"}</span>
                </label>
                <button type="button" class="sm" data-action="edit-quirk" data-quirk-id="${esc(qid)}">编辑</button>
                <button type="button" class="sm danger" data-action="delete-quirk" data-quirk-id="${esc(qid)}">删除</button>
              </div>
            </div>
            <div class="quirk-rule-txt ${qlever === "gate" ? "mono" : ""}">${esc(q.rule || "")}</div>
            ${q.evidence ? `<div class="quirk-evidence-txt">依据：${esc(q.evidence)}</div>` : ""}
          </div>`;
        })
        .join("")
    : `<div class="empty-note">当前模型暂无已知弱点规则，点击右上角「+ 新增弱点」添加。</div>`;
}

export async function saveQuirkFromDialog(onSaved) {
  const editId = (document.getElementById("qm-editing-id")?.value || "").trim();
  const inputId = (document.getElementById("qm-id")?.value || "").trim();
  const payload = {
    id: editId || inputId || undefined,
    model: (document.getElementById("qm-model")?.value || "").trim(),
    lever: (document.getElementById("qm-lever")?.value || "brief").trim(),
    domain: (document.getElementById("qm-domain")?.value || "all").trim() || "all",
    status: (document.getElementById("qm-status")?.value || "trial").trim(),
    ttl_days: parseInt(document.getElementById("qm-ttl")?.value || "14", 10),
    rule: (document.getElementById("qm-rule")?.value || "").trim(),
    evidence: (document.getElementById("qm-evidence")?.value || "").trim(),
  };
  try {
    const res = await apiPost("/api/quirk", payload);
    closeQuirkForm();
    toast(`弱点规则 ${res.quirk.id} 已保存`);
    if (onSaved) await onSaved();
  } catch (e) {
    toast(`保存弱点失败: ${e.message}`);
  }
}

export async function toggleQuirkStatus(quirkId, enabled, onSaved) {
  if (!quirkId) return;
  try {
    await apiPost("/api/quirk", {
      id: quirkId,
      status: enabled ? "active" : "disabled",
    });
    toast(`已${enabled ? "启用" : "停用"}弱点 ${quirkId}`);
    if (onSaved) await onSaved();
  } catch (e) {
    toast(`更新弱点状态失败: ${e.message}`);
    if (onSaved) await onSaved();
  }
}

export async function deleteQuirkById(quirkId, onSaved) {
  if (!quirkId) return;
  try {
    await apiPost("/api/quirk", { delete: true, id: quirkId });
    const editId = (document.getElementById("qm-editing-id")?.value || "").trim();
    if (editId && editId === quirkId) closeQuirkForm();
    toast(`已删除弱点 ${quirkId}`);
    if (onSaved) await onSaved();
  } catch (e) {
    toast(`删除弱点失败: ${e.message}`);
  }
}

/* ---------------------------------------------------------------------------
 * Tab 3: Per-Model Provider Priority
 * ------------------------------------------------------------------------- */
export function renderModelProviderPane(mid) {
  const st = store.state;
  const badgeEl = document.getElementById("md-badge");
  const resetWrap = document.getElementById("mpm-reset-wrap");
  const listEl = document.getElementById("model-prov-list");
  if (!st || !listEl) return;

  if (!mid) {
    if (badgeEl) badgeEl.hidden = true;
    if (resetWrap) resetWrap.innerHTML = "";
    listEl.dataset.key = "";
    listEl.innerHTML = `<div class="empty-note">请先填写具体模型目标（如 <span class="mono">*:gemini-4-neon</span>）以管理其供应商优先级。</div>`;
    return;
  }

  const allMembers = (st.models || []).filter((m) => m.model_id === mid);
  const visibleMembers = UI_PREFS.showDisabled ? allMembers : allMembers.filter((m) => m.enabled);
  const hiddenDisCount = allMembers.length - visibleMembers.length;
  const ordered = visibleMembers.slice().sort(compareEffectiveProvider);
  const customized = Boolean(
    (st.model_provider_priorities && st.model_provider_priorities[mid]) ||
      allMembers.some((m) => m.model_provider_customized)
  );

  if (badgeEl) {
    badgeEl.hidden = false;
    badgeEl.className = customized ? "badge b-info" : "badge b-neutral";
    badgeEl.textContent = customized ? "单模型自定义" : "跟随全局供应商优先级";
  }

  if (resetWrap) {
    resetWrap.innerHTML = customized
      ? `<button type="button" class="sm" data-action="reset-model-provider-priority" data-model="${esc(mid)}">恢复跟随全局</button>`
      : "";
  }

  listEl.dataset.key = mid;
  listEl.innerHTML = ordered.length
    ? ordered
        .map((m, idx) => {
          const iid = m.instance_id;
          const disp = m.instance_display_name || instDisplayName(iid);
          const sn = m.quota_snooze_info;
          const isSn = Boolean(m.quota_snoozed && sn);
          const dotCls = !m.enabled ? "dot-err" : !m.can_delegate ? "dot-off" : isSn ? "dot-warn" : "dot-ok";
          const snChip = isSn
            ? `<span class="badge b-warn" title="至 ${esc(sn.reset_at)}">挂起 ${fmtRem(sn.remaining_minutes)}</span>`
            : "";
          const snBtn = isSn
            ? `<button type="button" class="sm ok-btn" data-action="unsnooze" data-scope="${esc(sn.scope)}">恢复</button>`
            : `<button type="button" class="sm warn-btn" data-action="quick-snooze" data-scope="${esc(m.key)}" data-reset-in="5h">挂起 5h</button>`;
          const upDis = idx === 0 ? "disabled" : "";
          const dnDis = idx === ordered.length - 1 ? "disabled" : "";
          return `<div class="queue-row" data-dnd-item data-id="${esc(iid)}" data-label="${esc(disp)}">
            <button type="button" class="drag-handle" aria-label="拖动调整 ${esc(disp)} 优先级">⋮⋮</button>
            ${rankPillHtml(idx, true)}
            <div class="dnd-main" title="${esc(m.key)}">
              <span class="dot ${dotCls}"></span>
              <strong class="prov-row-name">${esc(disp)}</strong>
              ${tierBadgeHtml(m.subscription_tier)}
              ${snChip}
            </div>
            <div class="row-actions row-actions-visible">
              <button type="button" class="ghost icon-btn" data-action="move-item" data-move="-1" aria-label="上移 ${esc(disp)}" ${upDis}>↑</button>
              <button type="button" class="ghost icon-btn" data-action="move-item" data-move="1" aria-label="下移 ${esc(disp)}" ${dnDis}>↓</button>
              ${snBtn}
            </div>
          </div>`;
        })
        .join("")
    : `<div class="empty-note">${hiddenDisCount > 0 ? `当前无已启用供应商托管此模型（已隐藏 ${hiddenDisCount} 个已禁用供应商）` : "暂无可用供应商托管此模型"}</div>`;
}

/* ---------------------------------------------------------------------------
 * Open / Refresh / Save Dialogs
 * ------------------------------------------------------------------------- */
export function openModelDialog({ modelId = "", targetKey = "", pane = "prompt", openNewQuirk = false, editQuirkId = "" } = {}) {
  const st = store.state;
  const resolvedMid = modelId || extractModelIdFromTarget(targetKey);
  const resolvedTarget = targetKey || (resolvedMid ? `*:${resolvedMid}` : "");
  store.activeModelDialogId = resolvedMid || null;
  store.activeModelDialogTarget = resolvedTarget;

  const existing =
    st && resolvedTarget
      ? (st.raw_prompts || []).find((p) => p.target === resolvedTarget) ||
        (resolvedMid ? (st.raw_prompts || []).find((p) => p.target === `*:${resolvedMid}`) : null)
      : null;

  const titleEl = document.getElementById("md-title");
  if (titleEl) {
    titleEl.textContent = resolvedMid ? `${stripModelPrefix(resolvedMid)} · 模型配置` : "模型能力画像与弱点规则";
    titleEl.title = resolvedMid || "";
  }

  closeQuirkForm();
  populatePromptFields(resolvedTarget, existing, resolvedMid);
  renderModelQuirksPane(resolvedMid);
  renderModelProviderPane(resolvedMid);

  const tabProv = document.getElementById("md-tab-providers");
  if (tabProv) tabProv.hidden = !resolvedMid;

  const targetPane = pane === "providers" && !resolvedMid ? "prompt" : pane;
  switchModelDialogTab(targetPane);

  showModalDialog(document.getElementById("model-dialog"));

  if (editQuirkId && st) {
    const q = (st.quirks || []).find((x) => x.id === editQuirkId);
    if (q) openQuirkForm(q, resolvedMid);
  } else if (openNewQuirk) {
    openQuirkForm(null, resolvedMid || "all");
  }
}

export function openPromptRuleById(id) {
  const st = store.state;
  const p = st && (st.raw_prompts || []).find((x) => x.id === id);
  if (!p) return;
  const resolvedMid = extractModelIdFromTarget(p.target);
  store.activeModelDialogId = resolvedMid || null;
  store.activeModelDialogTarget = p.target || "";

  const titleEl = document.getElementById("md-title");
  if (titleEl) {
    titleEl.textContent = resolvedMid ? `${stripModelPrefix(resolvedMid)} · 模型配置` : "编辑提示词规则";
    titleEl.title = p.target || "";
  }

  closeQuirkForm();
  populatePromptFields(p.target, p, resolvedMid);
  renderModelQuirksPane(resolvedMid);
  renderModelProviderPane(resolvedMid);

  const tabProv = document.getElementById("md-tab-providers");
  if (tabProv) tabProv.hidden = !resolvedMid;
  switchModelDialogTab("prompt");

  showModalDialog(document.getElementById("model-dialog"));
}

export function openQuirkRuleById(quirkId) {
  const st = store.state;
  const q = st && (st.quirks || []).find((x) => x.id === quirkId);
  if (!q) return;
  const mid = q.model && q.model !== "all" ? q.model : "";
  openModelDialog({
    modelId: mid,
    targetKey: mid ? `*:${mid}` : "",
    pane: "quirks",
    editQuirkId: quirkId,
  });
}

export function refreshOpenModelDialog() {
  const dialog = document.getElementById("model-dialog");
  if (dialog && dialog.open) {
    renderModelQuirksPane(store.activeModelDialogId);
    renderModelProviderPane(store.activeModelDialogId);
    renderEffectiveProfileSummary();
  }
}

export async function savePromptFromDialog(onSaved) {
  commitPendingChipInput("preferred");
  commitPendingChipInput("avoid");
  try {
    await apiPost("/api/model-prompt", {
      id: document.getElementById("pm-id").value || undefined,
      target: document.getElementById("pm-target").value.trim(),
      status: document.getElementById("pm-status").value,
      ttl_days: parseInt(document.getElementById("pm-ttl").value || "14", 10),
      edit_prompt: document.getElementById("pm-edit").value.trim(),
      review_prompt: document.getElementById("pm-rev").value.trim(),
      preferred_domains: [...chipState.preferred],
      avoid_domains: [...chipState.avoid],
      default_effort: (document.getElementById("pm-def-eff")?.value || "").trim(),
      banned_efforts: getSelectedBannedEfforts(),
      notes: document.getElementById("pm-notes").value.trim(),
    });
    closeDialog("model-dialog");
    toast("提示词与能力画像已保存");
    if (onSaved) await onSaved();
  } catch (e) {
    toast(`保存失败: ${e.message}`);
  }
}

export function openSnoozeDialog(scope, defaultResetIn) {
  const st = store.state;
  const fallbackScope = st && st.instances && st.instances[0] ? st.instances[0].instance_id : "codex";
  document.getElementById("sm-scope").value = scope || fallbackScope;
  document.getElementById("sm-reset-in").value = defaultResetIn || "5h";
  document.getElementById("sm-reset-at").value = "";
  document.getElementById("sm-reason").value = "Subscription quota window exhausted";
  updateModalScopeLabels();
  showModalDialog(document.getElementById("snooze-dialog"));
}

export function pickSnoozePreset(val) {
  document.getElementById("sm-reset-in").value = val;
  document.getElementById("sm-reset-at").value = "";
}

export async function saveSnoozeFromDialog(onSaved) {
  try {
    const res = await apiPost("/api/quota-snooze", {
      scope: document.getElementById("sm-scope").value.trim(),
      reset_in: document.getElementById("sm-reset-in").value.trim() || "5h",
      reset_at: document.getElementById("sm-reset-at").value.trim(),
      reason: document.getElementById("sm-reason").value.trim(),
    });
    closeDialog("snooze-dialog");
    toast(`已挂起 ${formatScopeDisplay(res.snooze.scope)}`);
    if (onSaved) await onSaved();
  } catch (e) {
    toast(`挂起失败: ${e.message}`);
  }
}

export function openChannelDialog(cid) {
  const st = store.state;
  const c = st && (st.channels || []).find((x) => x.id === cid);
  if (!c) return;
  document.getElementById("cm-id").value = c.id;
  document.getElementById("cm-status").value = c.status;
  document.getElementById("cm-mult").value = c.configured_multiplier;
  document.getElementById("cm-exp").value = c.expires_at || "";
  document.getElementById("cm-cool").value = c.cooldown_until || "";
  document.getElementById("cm-notes").value = c.notes || "";
  showModalDialog(document.getElementById("channel-dialog"));
}

export async function saveChannelFromDialog(onSaved) {
  try {
    await apiPost("/api/channel", {
      id: document.getElementById("cm-id").value.trim(),
      status: document.getElementById("cm-status").value,
      cost_multiplier: parseFloat(document.getElementById("cm-mult").value || "1.0"),
      expires_at: document.getElementById("cm-exp").value.trim(),
      cooldown_until: document.getElementById("cm-cool").value.trim(),
      notes: document.getElementById("cm-notes").value.trim(),
    });
    closeDialog("channel-dialog");
    toast("渠道已更新");
    if (onSaved) await onSaved();
  } catch (e) {
    toast(`保存失败: ${e.message}`);
  }
}

export function openInboxDialog() {
  document.getElementById("im-topic").value = "";
  document.getElementById("im-text").value = "";
  document.getElementById("im-urgent").checked = false;
  showModalDialog(document.getElementById("inbox-dialog"));
}

export async function saveInboxFromDialog() {
  try {
    const res = await apiPost("/api/inbox", {
      text: document.getElementById("im-text").value.trim(),
      topic: document.getElementById("im-topic").value.trim(),
      urgent: document.getElementById("im-urgent").checked,
    });
    closeDialog("inbox-dialog");
    toast(`已写入 inbox/${res.note.file}`);
  } catch (e) {
    toast(`保存失败: ${e.message}`);
  }
}

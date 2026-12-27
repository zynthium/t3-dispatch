/**
 * Shared state store, API client, and formatting helpers for t3-dispatch Web UI.
 */

export const SLOT_LABELS = {
  SCANNER: "快扫/扇出",
  MAPPER: "大上下文测绘",
  BUILDER: "主力写码/TDD",
  DEEP_RCA: "深度排障",
  VISUAL_DATA: "视觉/数据",
};

export const EFFORT_OPTIONS = ["low", "medium", "high", "xhigh", "auto"];

export const REVIEW_MODE_LABELS = {
  risk_gated: "按风险终验",
  sampled: "抽检终验",
  on_demand: "仅高风险终验",
};

export const QUIRK_LEVER_LABELS = {
  brief: "brief (注入提示)",
  gate: "gate (正则拦截 · 0tok)",
  routing: "routing (路由 · 0tok)",
  channel: "channel (渠道 · 0tok)",
};

export const DEFAULT_DOMAIN_SUGGESTIONS = [
  "ts-frontend",
  "backend-tdd",
  "production-tdd",
  "sql-migration",
  "long-context-map",
  "multimodal-pdf",
  "cross-repo-plan",
  "deep-async-rca",
  "architecture-audit",
  "security-invariants",
  "concurrency-fix",
  "rapid-edit-loop",
  "codex-code-review",
  "high-snr-code-review",
  "ui-screenshot-check",
  "desktop-ops",
  "data-pipeline-script",
  "refactor-ergonomics",
  "cli-tooling",
  "rust-borrow-check",
  "boilerplate",
  "formatting",
  "log-scan",
  "doc-fanout",
  "scoped-edits",
];

export function collectKnownDomains(st) {
  const set = new Set(DEFAULT_DOMAIN_SUGGESTIONS);
  if (st && Array.isArray(st.models)) {
    for (const m of st.models) {
      const p = m.personalization || {};
      for (const d of p.base_domain_strengths || []) if (d) set.add(d);
      for (const d of p.preferred_domains || []) if (d) set.add(d);
      for (const d of p.avoid_domains || []) if (d) set.add(d);
    }
  }
  if (st && Array.isArray(st.raw_prompts)) {
    for (const pr of st.raw_prompts) {
      for (const d of pr.preferred_domains || []) if (d) set.add(d);
      for (const d of pr.avoid_domains || []) if (d) set.add(d);
    }
  }
  if (st && Array.isArray(st.quirks)) {
    for (const q of st.quirks) {
      if (q.domain && q.domain !== "all") set.add(q.domain);
    }
  }
  return Array.from(set).sort((a, b) => a.localeCompare(b));
}

export const UI_PREFS = {
  showDisabled: false,
  showUnrouted: false,
  showHidden: false,
  search: "",
  prov: "",
  role: "",
  ticketStatus: "",
};

export const store = {
  state: null,
  ticketsFeed: null,
  stateLoadSeq: 0,
  activeTab: "models",
  activeSubtab: "tickets",
  activeModelDialogId: null,
  activeModelDialogTarget: "",
  activeModelDialogTab: "prompt",
  expandedModels: new Set(),
  expandedInstances: new Set(),
  dirty: {
    models: true,
    providers: true,
    ops: true,
  },
  uiPrefs: UI_PREFS,
};

function getCsrfToken() {
  const meta = document.querySelector('meta[name="t3-csrf-token"]');
  return meta ? meta.getAttribute("content") || "" : "";
}

export async function apiGet(path) {
  const r = await fetch(path, { cache: "no-store" });
  const j = await r.json();
  if (!r.ok || !j.ok) throw new Error(j.error || `HTTP ${r.status}`);
  return j;
}

export async function apiPost(path, payload) {
  const r = await fetch(path, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "X-T3-Token": getCsrfToken(),
    },
    body: JSON.stringify(payload),
  });
  const j = await r.json();
  if (!r.ok || !j.ok) throw new Error(j.error || `HTTP ${r.status}`);
  return j;
}

export function esc(s) {
  return String(s ?? "").replace(/[&<>"']/g, (c) => ({
    "&": "&amp;",
    "<": "&lt;",
    ">": "&gt;",
    '"': "&quot;",
    "'": "&#39;",
  }[c]));
}

export function stripModelPrefix(mid) {
  const s = String(mid || "").trim();
  const idx = s.lastIndexOf("/");
  return idx >= 0 && idx < s.length - 1 ? s.slice(idx + 1) : s;
}

export function extractModelIdFromTarget(target) {
  const s = String(target || "").trim();
  if (!s) return "";
  const idx = s.indexOf(":");
  if (idx >= 0) {
    const rest = s.slice(idx + 1).trim();
    return rest && rest !== "*" ? rest : "";
  }
  return s !== "*" ? s : "";
}

export function buildModelDisplayMap(modelIds) {
  const counts = new Map();
  const uniqueIds = Array.from(new Set((modelIds || []).map((x) => String(x || ""))));
  for (const id of uniqueIds) {
    const short = stripModelPrefix(id);
    counts.set(short, (counts.get(short) || 0) + 1);
  }
  const map = new Map();
  for (const id of uniqueIds) {
    const short = stripModelPrefix(id);
    if ((counts.get(short) || 0) > 1 && id.includes("/")) {
      const prefix = id.slice(0, id.lastIndexOf("/"));
      map.set(id, `${short} (${prefix})`);
    } else {
      map.set(id, short);
    }
  }
  return map;
}

export function instDisplayName(instId) {
  if (!instId) return "";
  const st = store.state;
  if (st && Array.isArray(st.instances)) {
    const found = st.instances.find((i) => i.instance_id === instId);
    if (found && found.display_name) return found.display_name;
  }
  if (st && Array.isArray(st.models)) {
    const found = st.models.find((m) => m.instance_id === instId);
    if (found && found.instance_display_name) return found.instance_display_name;
  }
  return instId;
}

export function formatScopeDisplay(scope) {
  if (!scope) return "";
  const s = String(scope);
  const idx = s.indexOf(":");
  if (idx > 0) {
    const iid = s.slice(0, idx);
    const rest = s.slice(idx + 1);
    return iid === "*" ? `全部实例 · ${rest}` : `${instDisplayName(iid)}:${rest}`;
  }
  return instDisplayName(s);
}

export function fmtRem(min) {
  const m = Number(min || 0);
  if (m >= 1440) return `${(m / 1440).toFixed(1)}d`;
  if (m >= 60) return `${Math.floor(m / 60)}h${m % 60 ? `${m % 60}m` : ""}`;
  return `${m}m`;
}

export function tierBadgeHtml(tier) {
  const map = {
    premium: ["b-ok", "premium"],
    standard: ["b-info", "standard"],
    minimal: ["b-warn", "minimal 惜售"],
    metered: ["b-neutral", "metered"],
  };
  const pair = map[tier] || ["b-info", tier || "standard"];
  return `<span class="badge ${pair[0]}">${esc(pair[1])}</span>`;
}

export function rankPillHtml(idx, twoTierAccent = true) {
  if (idx === 0) return `<span class="rank-pill rank-1">#1</span>`;
  if (twoTierAccent && idx === 1) return `<span class="rank-pill rank-2">#2</span>`;
  return `<span class="rank-pill rank-other">#${idx + 1}</span>`;
}

export function countWords(s) {
  const t = String(s || "").trim();
  return t ? t.split(/\s+/).length : 0;
}

export function effectiveProviderOrderPair(m) {
  if (m && m.model_provider_rank !== null && m.model_provider_rank !== undefined) {
    return [0, Number(m.model_provider_rank)];
  }
  return [1, Number((m && m.instance_priority) ?? 100)];
}

export function compareEffectiveProvider(a, b) {
  const pa = effectiveProviderOrderPair(a);
  const pb = effectiveProviderOrderPair(b);
  if (pa[0] !== pb[0]) return pa[0] - pb[0];
  if (pa[1] !== pb[1]) return pa[1] - pb[1];
  return (a.instance_display_name || a.instance_id || "").localeCompare(
    b.instance_display_name || b.instance_id || ""
  );
}

export function buildModelGroupsById(models) {
  const map = new Map();
  for (const m of models || []) {
    if (!map.has(m.model_id)) map.set(m.model_id, []);
    map.get(m.model_id).push(m);
  }
  for (const list of map.values()) {
    list.sort(compareEffectiveProvider);
  }
  return map;
}

export function visibleInstances() {
  if (!store.state) return [];
  const showDis = UI_PREFS.showDisabled;
  return (store.state.instances || []).filter((inst) => showDis || inst.enabled);
}

export function getModelSummary(mid, modelGroups) {
  const st = store.state;
  const members = modelGroups.get(mid) || [];
  const modelProviderCustomized = Boolean(
    (st && st.model_provider_priorities && st.model_provider_priorities[mid]) ||
    members.some((m) => m.model_provider_customized)
  );
  if (!members.length) {
    return {
      exists: false,
      tier: 2,
      telemetry: { runs: 0, passes: 0, win_rate_pct: null },
      dotCls: "dot-err",
      tooltip: "未在当前目录中找到可用实例（将顺延）",
      targetKey: `*:${mid}`,
      enabledCount: 0,
      totalCount: 0,
      modelProviderCustomized,
    };
  }
  const rep = members.find((m) => m.enabled) || members[0];
  const enabledMembers = members.filter((m) => m.enabled);
  const delegatable = enabledMembers.filter((m) => m.can_delegate);
  const healthy = delegatable.filter((m) => !(m.quota_snoozed && m.quota_snooze_info));
  const snoozed = delegatable.filter((m) => Boolean(m.quota_snoozed && m.quota_snooze_info));
  let dotCls = "dot-ok";
  if (!delegatable.length || !healthy.length) dotCls = "dot-err";
  else if (snoozed.length > 0) dotCls = "dot-warn";

  const tipLines = members.map((m) => {
    const nm = m.instance_display_name || instDisplayName(m.instance_id);
    const status = !m.enabled
      ? "禁用"
      : !m.can_delegate
        ? "禁子"
        : m.quota_snoozed
          ? `挂起(${fmtRem((m.quota_snooze_info || {}).remaining_minutes)})`
          : "就绪";
    const ordTag = m.model_provider_rank !== null && m.model_provider_rank !== undefined
      ? `自定#${Number(m.model_provider_rank) + 1}`
      : `P${Number(m.instance_priority ?? 100)}`;
    return `${nm} [${ordTag}]: ${status}`;
  });
  return {
    exists: true,
    tier: Number(rep.capability_tier || 2),
    telemetry: rep.telemetry_7d || { runs: 0, passes: 0, win_rate_pct: null },
    dotCls,
    tooltip: tipLines.join("\n"),
    targetKey: members.length === 1 ? rep.key : `*:${mid}`,
    enabledCount: enabledMembers.length,
    totalCount: members.length,
    modelProviderCustomized,
  };
}

export function getEligibleDelegateModels(modelGroups) {
  const list = [];
  for (const [mid, members] of modelGroups.entries()) {
    const delegatable = members.filter((m) => m.enabled && m.can_delegate);
    if (!delegatable.length) continue;
    const rep = delegatable[0];
    list.push({
      model_id: mid,
      tier: Number(rep.capability_tier || 2),
      family: String(rep.family || "").toLowerCase(),
      disqualified_from_review: delegatable.some((m) => Boolean(m.disqualified_from_review)),
    });
  }
  list.sort((a, b) => (b.tier - a.tier) || a.model_id.localeCompare(b.model_id));
  return list;
}

let toastTimer = null;
export function toast(msg) {
  const el = document.getElementById("toast");
  if (!el) return;
  el.textContent = msg;
  el.style.display = "block";
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    el.style.display = "none";
  }, 2600);
}

let liveTimer = null;
export function announceLive(msg) {
  const live = document.getElementById("dnd-live");
  if (!live) return;
  clearTimeout(liveTimer);
  live.textContent = "";
  liveTimer = setTimeout(() => {
    live.textContent = msg;
  }, 500);
}

export function markAllDirty() {
  store.dirty.models = true;
  store.dirty.providers = true;
  store.dirty.ops = true;
}

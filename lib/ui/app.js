/**
 * Application controller: dirty-flag lazy rendering per active tab,
 * unified data-action event delegation, and state synchronization.
 */

import {
  store,
  UI_PREFS,
  apiGet,
  apiPost,
  toast,
  stripModelPrefix,
  instDisplayName,
  formatScopeDisplay,
  markAllDirty,
} from "./api.js";
import { initReorderEngine, moveListItemBtn, isDragging } from "./dnd.js";
import { renderModelsTab } from "./views/models.js";
import { renderProvidersTab } from "./views/providers.js";
import { renderOpsTab, renderTickets, renderCatalog } from "./views/ops.js";
import {
  initDialogs,
  openModelDialog,
  openPromptRuleById,
  openQuirkRuleById,
  switchModelDialogTab,
  refreshOpenModelDialog,
  savePromptFromDialog,
  openQuirkForm,
  closeQuirkForm,
  saveQuirkFromDialog,
  toggleQuirkStatus,
  deleteQuirkById,
  updateQuirkFormPreview,
  renderEffectiveProfileSummary,
  addDomainChip,
  removeDomainChip,
  commitPendingChipInput,
  renderDomainSuggestions,
  handleChipComposition,
  handleChipKeydown,
  openSnoozeDialog,
  pickSnoozePreset,
  saveSnoozeFromDialog,
  openChannelDialog,
  saveChannelFromDialog,
  openInboxDialog,
  saveInboxFromDialog,
  closeDialog,
  updateModalScopeLabels,
  updateWordMeters,
} from "./views/modals.js";

const THEME_STORAGE_KEY = "color-scheme";
const darkSchemeQuery = window.matchMedia("(prefers-color-scheme: dark)");

function getColorSchemeMeta() {
  return document.querySelector('meta[name="color-scheme"]');
}

function readStoredColorScheme() {
  try {
    const val = localStorage.getItem(THEME_STORAGE_KEY);
    return val === "light" || val === "dark" ? val : null;
  } catch {
    return null;
  }
}

function getActiveColorSchemeOverride() {
  const content = getColorSchemeMeta()?.content;
  if (content === "light" || content === "dark") return content;
  return readStoredColorScheme();
}

function getSystemColorScheme() {
  return darkSchemeQuery.matches ? "dark" : "light";
}

function syncThemeToggleTitle() {
  const btn = document.getElementById("theme-toggle");
  if (!btn) return;
  const override = getActiveColorSchemeOverride();
  const system = getSystemColorScheme();
  const rendered = override || system;
  const target = rendered === "dark" ? "light" : "dark";
  const targetLabel = target === "dark" ? "暗色主题" : "亮色主题";
  const modeNote = target === system ? "恢复跟随系统" : "手动固定";
  btn.title = `切换到${targetLabel}（${modeNote}）`;
}

function applyColorScheme(override) {
  const meta = getColorSchemeMeta();
  if (meta) {
    meta.content = override === "light" || override === "dark" ? override : "light dark";
  }
  syncThemeToggleTitle();
}

function toggleColorScheme() {
  const system = getSystemColorScheme();
  const rendered = getActiveColorSchemeOverride() || system;
  const target = rendered === "dark" ? "light" : "dark";
  const nextOverride = target === system ? null : target;

  try {
    if (nextOverride) {
      localStorage.setItem(THEME_STORAGE_KEY, nextOverride);
    } else {
      localStorage.removeItem(THEME_STORAGE_KEY);
    }
  } catch {
    // Still apply in-memory via <meta> even when storage is blocked
  }

  applyColorScheme(nextOverride);
}

function initThemeToggle() {
  syncThemeToggleTitle();
  darkSchemeQuery.addEventListener("change", syncThemeToggleTitle);
  window.addEventListener("storage", (e) => {
    if (e.key === THEME_STORAGE_KEY || e.key === null) {
      const val = e.newValue === "light" || e.newValue === "dark" ? e.newValue : null;
      applyColorScheme(val);
    }
  });
}

function closeMoreMenu() {
  const menu = document.getElementById("more-menu");
  if (menu) menu.open = false;
}

function renderHeaderStatus() {
  const st = store.state;
  const el = document.getElementById("hdr-status");
  if (!st || !el) return;
  const enModels = (st.models || []).filter((m) => m.enabled);
  const routed = enModels.filter((m) => (m.sources || []).includes("routing.toml") || m.role_customized);
  const orchCnt = new Set(routed.filter((m) => m.can_orchestrate).map((m) => m.model_id)).size;
  const workCnt = new Set(routed.filter((m) => m.can_delegate).map((m) => m.model_id)).size;
  const snCnt = (st.active_snoozes || []).length;
  const runs = st.telemetry_total_runs_7d || 0;
  const snHtml =
    snCnt > 0
      ? `<button type="button" class="badge b-warn badge-btn" data-action="switch-tab" data-tab="providers">挂起 ${snCnt} 项</button>`
      : `<span>全部就绪</span>`;
  el.innerHTML =
    `<span>主控 ${orchCnt}</span><span class="status-sep">·</span>` +
    `<span>工作 ${workCnt}</span><span class="status-sep">·</span>` +
    `${snHtml}<span class="status-sep">·</span>` +
    `<span>7天 ${runs} 单</span>`;
}

function renderActiveTab() {
  if (!store.state) return;
  const tab = store.activeTab;
  if (!store.dirty[tab]) return;
  if (tab === "models") renderModelsTab();
  else if (tab === "providers") renderProvidersTab();
  else if (tab === "ops") renderOpsTab();
  store.dirty[tab] = false;
}

async function loadTickets() {
  try {
    const j = await apiGet("/api/tickets");
    store.ticketsFeed = j.data;
    if (store.activeTab === "ops") renderTickets();
  } catch (e) {
    toast(`加载流水失败: ${e.message}`);
  }
}

async function loadState() {
  const reqSeq = ++store.stateLoadSeq;
  try {
    const j = await apiGet("/api/state");
    if (reqSeq !== store.stateLoadSeq) return;
    store.state = j.data;
    renderHeaderStatus();
    markAllDirty();
    renderActiveTab();
    refreshOpenModelDialog();
  } catch (e) {
    if (reqSeq !== store.stateLoadSeq) return;
    toast(`加载失败: ${e.message}`);
  }
}

function switchTab(name) {
  if (!["models", "providers", "ops"].includes(name)) return;
  store.activeTab = name;
  document.querySelectorAll('.tabs [role="tab"]').forEach((btn) => {
    const active = btn.dataset.tab === name;
    btn.setAttribute("aria-selected", active ? "true" : "false");
    btn.tabIndex = active ? 0 : -1;
  });
  document.querySelectorAll("main > section.panel").forEach((panel) => {
    panel.hidden = panel.id !== `panel-${name}`;
  });
  renderActiveTab();
  if (name === "ops" && !store.ticketsFeed) {
    loadTickets();
  }
}

function switchSubtab(name) {
  if (!["tickets", "catalog", "rules-audit"].includes(name)) return;
  store.activeSubtab = name;
  document.querySelectorAll('.subtabs [role="tab"]').forEach((btn) => {
    const active = btn.dataset.subtab === name;
    btn.setAttribute("aria-selected", active ? "true" : "false");
    btn.tabIndex = active ? 0 : -1;
  });
  document.querySelectorAll("#panel-ops > .subpanel").forEach((panel) => {
    panel.hidden = panel.id !== `subpanel-${name}`;
  });
  if (name === "tickets") loadTickets();
}

function openUnroutedCatalog(searchText = "") {
  const q = String(searchText || "").trim();
  UI_PREFS.showUnrouted = true;
  UI_PREFS.search = q;
  UI_PREFS.role = q ? "" : "worker";
  UI_PREFS.prov = "";

  const searchEl = document.getElementById("q-search");
  if (searchEl) searchEl.value = UI_PREFS.search;
  const roleEl = document.getElementById("q-role");
  if (roleEl) roleEl.value = UI_PREFS.role;
  const provEl = document.getElementById("q-prov");
  if (provEl) provEl.value = UI_PREFS.prov;
  const unrEl = document.getElementById("q-show-unrouted");
  if (unrEl) unrEl.checked = true;

  store.dirty.ops = true;
  switchTab("ops");
  switchSubtab("catalog");
  const panel = document.getElementById("subpanel-catalog");
  if (panel) panel.scrollIntoView({ block: "nearest" });
}

function syncShowDisabledCheckboxes() {
  document.querySelectorAll('[data-action="toggle-show-disabled"]').forEach((el) => {
    el.checked = UI_PREFS.showDisabled;
  });
}

async function toggleModelRole(targetKey, field, checkedVal) {
  try {
    const payload = { target: targetKey };
    payload[field] = Boolean(checkedVal);
    await apiPost("/api/role-policy", payload);
    toast(`已更新 ${formatScopeDisplay(targetKey)}`);
    await loadState();
  } catch (e) {
    toast(`更新失败: ${e.message}`);
    await loadState();
  }
}

async function changeModelTier(targetKey, tierNum) {
  try {
    await apiPost("/api/role-policy", { target: targetKey, capability_tier: tierNum });
    toast(`${formatScopeDisplay(targetKey)} 水位设为 T${tierNum}`);
    await loadState();
  } catch (e) {
    toast(`更新失败: ${e.message}`);
    await loadState();
  }
}

async function saveGlobalPolicy() {
  try {
    const strictTurnsEl = document.getElementById("pol-strict-turn-budgets");
    const tierFloorEl = document.getElementById("pol-reviewer-tier-floor");
    const sameFamEl = document.getElementById("pol-same-family-fallback");
    const revModeEl = document.getElementById("pol-review-mode");
    const warmTtlEl = document.getElementById("pol-warm-ttl");
    const warmCtxEl = document.getElementById("pol-warm-ctx-cap");
    const payload = {
      forbid_uphill_edit: document.getElementById("pol-forbid-uphill").checked,
      allow_t2_readonly_t3: document.getElementById("pol-t2-readonly-t3").checked,
      block_unknown_caller: document.getElementById("pol-block-unknown").checked,
      allow_native_readonly_scouts: document.getElementById("pol-native-scouts").checked,
      strict_turn_budgets: strictTurnsEl ? strictTurnsEl.checked : false,
      enforce_reviewer_tier_floor: tierFloorEl ? tierFloorEl.checked : true,
      allow_same_family_fallback: sameFamEl ? sameFamEl.checked : true,
      review_mode: revModeEl ? revModeEl.value : "risk_gated",
      max_critics: Number(document.getElementById("pol-max-critics").value),
    };
    if (warmTtlEl && warmTtlEl.value !== "") payload.warm_cache_ttl_s = Math.trunc(Number(warmTtlEl.value));
    if (warmCtxEl && warmCtxEl.value !== "") payload.warm_ctx_cap_k = Math.trunc(Number(warmCtxEl.value));
    await apiPost("/api/role-policy", { global: payload });
    toast("全局护栏已保存");
    await loadState();
  } catch (e) {
    toast(`保存失败: ${e.message}`);
    await loadState();
  }
}

async function resetAllRoles() {
  try {
    await apiPost("/api/role-policy", { target: "all", reset_default: true });
    toast("已重置默认角色推荐");
    await loadState();
  } catch (e) {
    toast(`重置失败: ${e.message}`);
  }
}

async function changeRoleEffort(slot, eff) {
  try {
    await apiPost("/api/role-priorities", { slot, default_effort: eff });
    toast(`${slot} 档位设为 ${eff}`);
    await loadState();
  } catch (e) {
    toast(`更新档位失败: ${e.message}`);
    await loadState();
  }
}

async function resetRoleQueue(slot) {
  try {
    await apiPost("/api/role-priorities", { slot, reset_default: true });
    toast(`${slot} 已恢复默认`);
    await loadState();
  } catch (e) {
    toast(`重置失败: ${e.message}`);
  }
}

async function addRoleQueueModel(slot, mid) {
  if (!mid || !store.state) return;
  const rq = (store.state.role_queues || []).find((q) => q.slot === slot);
  const next = Array.from(new Set([...(rq ? rq.models : []), mid]));
  try {
    await apiPost("/api/role-priorities", { slot, models: next });
    toast(`${slot} 优先级已更新：首选 ${stripModelPrefix(next[0])}`);
    await loadState();
  } catch (e) {
    toast(`添加失败: ${e.message}`);
  }
}

async function removeRoleQueueModel(slot, mid) {
  if (!store.state) return;
  const rq = (store.state.role_queues || []).find((q) => q.slot === slot);
  if (!rq || (rq.models || []).length <= 1) return;
  const next = rq.models.filter((x) => x !== mid);
  if (!next.length) return;
  try {
    await apiPost("/api/role-priorities", { slot, models: next });
    toast(`${slot} 优先级已更新：首选 ${stripModelPrefix(next[0])}`);
    await loadState();
  } catch (e) {
    toast(`移除失败: ${e.message}`);
  }
}

async function resetReviewerQueue(fam) {
  try {
    await apiPost("/api/reviewer-priorities", { author_family: fam, reset_default: true });
    toast(`${fam.toUpperCase()} 终验已恢复默认`);
    await loadState();
  } catch (e) {
    toast(`重置失败: ${e.message}`);
  }
}

async function addReviewerQueueModel(fam, mid) {
  if (!mid || !store.state) return;
  const rq = (store.state.reviewer_queues || []).find((q) => q.author_family === fam);
  const next = Array.from(new Set([...(rq ? rq.models : []), mid]));
  try {
    await apiPost("/api/reviewer-priorities", { author_family: fam, models: next });
    toast(`${fam.toUpperCase()} 终验优先级已更新：首选 ${stripModelPrefix(next[0])}`);
    await loadState();
  } catch (e) {
    toast(`添加失败: ${e.message}`);
  }
}

async function removeReviewerQueueModel(fam, mid) {
  if (!store.state) return;
  const rq = (store.state.reviewer_queues || []).find((q) => q.author_family === fam);
  if (!rq || (rq.models || []).length <= 1) return;
  const next = rq.models.filter((x) => x !== mid);
  if (!next.length) return;
  try {
    await apiPost("/api/reviewer-priorities", { author_family: fam, models: next });
    toast(`${fam.toUpperCase()} 终验优先级已更新：首选 ${stripModelPrefix(next[0])}`);
    await loadState();
  } catch (e) {
    toast(`移除失败: ${e.message}`);
  }
}

async function resetModelProviderPriority(mid) {
  try {
    await apiPost("/api/model-provider-priorities", { model_id: mid, reset_default: true });
    toast(`${stripModelPrefix(mid)} 已恢复跟随全局供应商优先级`);
    await loadState();
  } catch (e) {
    toast(`重置失败: ${e.message}`);
  }
}

async function changeSubscription(instanceId, tier) {
  try {
    await apiPost("/api/subscription", { instance_id: instanceId, subscription_tier: tier });
    toast(`${instDisplayName(instanceId)} 水位设为 ${tier}`);
    await loadState();
  } catch (e) {
    toast(`更新失败: ${e.message}`);
  }
}

async function resetInstancePriorities() {
  try {
    await apiPost("/api/instance-priorities", { clear: true });
    toast("供应商优先级已恢复默认");
    await loadState();
  } catch (e) {
    toast(`重置失败: ${e.message}`);
  }
}

async function quickSnooze(scope, resetIn) {
  try {
    const res = await apiPost("/api/quota-snooze", {
      scope,
      reset_in: resetIn || "5h",
      reason: `Quick ${resetIn || "5h"} quota snooze from Web UI`,
    });
    toast(`已挂起 ${formatScopeDisplay(scope)} 至 ${res.snooze.reset_at}`);
    await loadState();
  } catch (e) {
    toast(`挂起失败: ${e.message}`);
  }
}

async function unsnoozeScope(scope) {
  try {
    await apiPost("/api/quota-snooze", { scope, clear: true });
    toast(scope === "all" ? "已恢复全部挂起" : `已恢复 ${formatScopeDisplay(scope)}`);
    await loadState();
  } catch (e) {
    toast(`恢复失败: ${e.message}`);
  }
}

async function deleteRule(id) {
  try {
    await apiPost("/api/model-prompt", { delete: true, id });
    toast(`已删除规则 ${id}`);
    await loadState();
  } catch (e) {
    toast(`删除失败: ${e.message}`);
  }
}

async function tripCooldown(cid) {
  const until = new Date(Date.now() + 72 * 3600 * 1000).toISOString().replace(/\.\d+Z$/, "Z");
  try {
    await apiPost("/api/channel", { id: cid, status: "cooldown", cooldown_until: until });
    toast(`渠道 ${cid} 已熔断 72h`);
    await loadState();
  } catch (e) {
    toast(`熔断失败: ${e.message}`);
  }
}

async function runPulse(mode) {
  switchTab("ops");
  switchSubtab("rules-audit");
  const box = document.getElementById("digest-box");
  if (box) box.textContent = "正在生成报告...";
  try {
    const res = await apiPost("/api/pulse", { mode });
    if (box) box.textContent = res.report;
  } catch (e) {
    if (box) box.textContent = `执行出错: ${e.message}`;
  }
}

function handleTablistKeydown(e) {
  if (isDragging()) return;
  const tab = e.target.closest('[role="tab"]');
  if (!tab) return;
  const tablist = tab.closest('[role="tablist"]');
  if (!tablist) return;
  const tabs = Array.from(tablist.querySelectorAll('[role="tab"]')).filter((t) => !t.hidden);
  const idx = tabs.indexOf(tab);
  if (idx < 0) return;

  let nextIdx = -1;
  if (e.key === "ArrowRight") nextIdx = (idx + 1) % tabs.length;
  else if (e.key === "ArrowLeft") nextIdx = (idx - 1 + tabs.length) % tabs.length;
  else if (e.key === "Home") nextIdx = 0;
  else if (e.key === "End") nextIdx = tabs.length - 1;
  if (nextIdx < 0) return;

  e.preventDefault();
  const nextTab = tabs[nextIdx];
  nextTab.focus();
  nextTab.click();
}

function handleDocumentClick(e) {
  const menu = document.getElementById("more-menu");
  if (menu && menu.open && !menu.contains(e.target)) {
    menu.open = false;
  }

  const el = e.target.closest("[data-action]");
  if (!el) return;
  if (el.matches("input, select, textarea")) return;

  const action = el.dataset.action;
  if (menu && menu.contains(el)) closeMoreMenu();

  switch (action) {
    case "toggle-theme":
      toggleColorScheme();
      break;
    case "refresh":
      loadState();
      break;
    case "switch-tab":
      switchTab(el.dataset.tab);
      break;
    case "switch-subtab":
      switchSubtab(el.dataset.subtab);
      break;
    case "open-unrouted-catalog":
      openUnroutedCatalog(el.dataset.search || "");
      break;
    case "open-guardrails": {
      const det = document.getElementById("guardrails-details");
      if (det) {
        det.open = true;
        det.scrollIntoView({ behavior: "smooth", block: "nearest" });
      }
      break;
    }
    case "reset-all-roles":
      resetAllRoles();
      break;
    case "toggle-model-role-btn":
      toggleModelRole(el.dataset.target, el.dataset.field, el.dataset.value === "true");
      break;
    case "open-model-dialog":
      openModelDialog({
        modelId: el.dataset.model || "",
        targetKey: el.dataset.target || "",
        pane: el.dataset.pane || "prompt",
      });
      break;
    case "open-prompt-modal":
      openModelDialog({ targetKey: el.dataset.target || "", pane: "prompt" });
      break;
    case "open-new-quirk-modal":
      openModelDialog({ pane: "quirks", openNewQuirk: true });
      break;
    case "edit-rule":
      openPromptRuleById(el.dataset.ruleId);
      break;
    case "delete-rule":
      deleteRule(el.dataset.ruleId);
      break;
    case "switch-model-dialog-tab":
      switchModelDialogTab(el.dataset.tab);
      break;
    case "add-domain-chip":
      addDomainChip(el.dataset.field, el.dataset.value);
      break;
    case "remove-domain-chip":
      removeDomainChip(el.dataset.field, el.dataset.value);
      break;
    case "new-quirk":
      openQuirkForm(null, store.activeModelDialogId || "all");
      break;
    case "edit-quirk": {
      const qid = el.dataset.quirkId;
      const q = store.state && (store.state.quirks || []).find((x) => x.id === qid);
      if (q) openQuirkForm(q, store.activeModelDialogId || "");
      break;
    }
    case "edit-quirk-from-table":
      openQuirkRuleById(el.dataset.quirkId);
      break;
    case "cancel-quirk-edit":
      closeQuirkForm();
      break;
    case "save-quirk":
      saveQuirkFromDialog(loadState);
      break;
    case "delete-quirk":
      deleteQuirkById(el.dataset.quirkId, loadState);
      break;
    case "move-item":
      moveListItemBtn(el, Number(el.dataset.move));
      break;
    case "remove-role-model":
      removeRoleQueueModel(el.dataset.slot, el.dataset.model);
      break;
    case "reset-role-queue":
      resetRoleQueue(el.dataset.slot);
      break;
    case "remove-reviewer-model":
      removeReviewerQueueModel(el.dataset.family, el.dataset.model);
      break;
    case "reset-reviewer-queue":
      resetReviewerQueue(el.dataset.family);
      break;
    case "reset-model-provider-priority":
      resetModelProviderPriority(el.dataset.model);
      break;
    case "open-snooze-modal":
      openSnoozeDialog(el.dataset.scope || "", el.dataset.resetIn || "5h");
      break;
    case "pick-snooze-preset":
      pickSnoozePreset(el.dataset.val);
      break;
    case "quick-snooze":
      quickSnooze(el.dataset.scope, el.dataset.resetIn || "5h");
      break;
    case "unsnooze":
      unsnoozeScope(el.dataset.scope);
      break;
    case "reset-instance-priorities":
      resetInstancePriorities();
      break;
    case "toggle-expand-instance": {
      const iid = el.dataset.instance;
      if (store.expandedInstances.has(iid)) store.expandedInstances.delete(iid);
      else store.expandedInstances.add(iid);
      store.dirty.providers = true;
      renderActiveTab();
      break;
    }
    case "toggle-expand-model": {
      const mid = el.dataset.model;
      if (store.expandedModels.has(mid)) store.expandedModels.delete(mid);
      else store.expandedModels.add(mid);
      renderCatalog();
      break;
    }
    case "open-channel-modal":
      openChannelDialog(el.dataset.channel);
      break;
    case "trip-cooldown":
      tripCooldown(el.dataset.channel);
      break;
    case "open-inbox-modal":
      openInboxDialog();
      break;
    case "run-pulse":
      runPulse(el.dataset.mode);
      break;
    case "refresh-tickets":
      loadTickets();
      break;
    case "close-dialog":
      closeDialog(el.dataset.dialog);
      break;
    case "save-prompt":
      savePromptFromDialog(loadState);
      break;
    case "save-snooze":
      saveSnoozeFromDialog(loadState);
      break;
    case "save-channel":
      saveChannelFromDialog(loadState);
      break;
    case "save-inbox":
      saveInboxFromDialog();
      break;
    default:
      break;
  }
}

function handleDocumentChange(e) {
  const el = e.target.closest("[data-action]");
  if (!el) return;
  const action = el.dataset.action;

  switch (action) {
    case "add-orchestrator":
      if (el.value) {
        const val = el.value;
        el.value = "";
        toggleModelRole(val, "can_orchestrate", true);
      }
      break;
    case "change-model-tier":
      changeModelTier(el.dataset.target, Number(el.value));
      break;
    case "toggle-model-role":
      toggleModelRole(el.dataset.target, el.dataset.field, el.checked);
      break;
    case "change-role-effort":
      changeRoleEffort(el.dataset.slot, el.value);
      break;
    case "add-role-model":
      if (el.value) {
        const mid = el.value;
        el.value = "";
        addRoleQueueModel(el.dataset.slot, mid);
      }
      break;
    case "add-reviewer-model":
      if (el.value) {
        const mid = el.value;
        el.value = "";
        addReviewerQueueModel(el.dataset.family, mid);
      }
      break;
    case "save-global-policy":
      saveGlobalPolicy();
      break;
    case "toggle-show-disabled":
      UI_PREFS.showDisabled = Boolean(el.checked);
      syncShowDisabledCheckboxes();
      renderHeaderStatus();
      markAllDirty();
      renderActiveTab();
      refreshOpenModelDialog();
      break;
    case "change-subscription":
      changeSubscription(el.dataset.instance, el.value);
      break;
    case "filter-tickets":
      UI_PREFS.ticketStatus = el.value;
      renderTickets();
      break;
    case "filter-catalog":
      if (el.id === "q-prov") UI_PREFS.prov = el.value;
      else if (el.id === "q-role") UI_PREFS.role = el.value;
      else if (el.id === "q-show-unrouted") {
        UI_PREFS.showUnrouted = Boolean(el.checked);
        renderHeaderStatus();
      } else if (el.id === "q-show-hidden") {
        UI_PREFS.showHidden = Boolean(el.checked);
      }
      renderCatalog();
      break;
    case "update-profile-preview":
      renderEffectiveProfileSummary();
      break;
    case "update-quirk-preview":
      updateQuirkFormPreview();
      break;
    case "toggle-quirk-status":
      toggleQuirkStatus(el.dataset.quirkId, Boolean(el.checked), loadState);
      break;
    default:
      break;
  }
}

function handleDocumentInput(e) {
  const chipInp = e.target.closest("[data-chip-input]");
  if (chipInp) {
    renderDomainSuggestions(chipInp.dataset.chipInput);
    return;
  }
  const el = e.target.closest("[data-action]");
  if (!el) return;
  const action = el.dataset.action;

  if (action === "filter-catalog" && el.id === "q-search") {
    UI_PREFS.search = el.value;
    renderCatalog();
  } else if (action === "update-scope-labels") {
    updateModalScopeLabels();
  } else if (action === "update-word-meters") {
    updateWordMeters();
  } else if (action === "update-quirk-preview") {
    updateQuirkFormPreview();
  }
}

function handleDocumentKeydown(e) {
  if (e.target.closest("[data-chip-input]")) {
    handleChipKeydown(e);
    return;
  }
  handleTablistKeydown(e);
}

function handleDocumentFocusout(e) {
  const chipInp = e.target.closest("[data-chip-input]");
  if (chipInp && !e.relatedTarget?.closest?.(".chip-suggest")) {
    commitPendingChipInput(chipInp.dataset.chipInput);
  }
}

function boot() {
  initThemeToggle();
  initDialogs();
  initReorderEngine({ onPersisted: loadState });
  document.addEventListener("click", handleDocumentClick);
  document.addEventListener("change", handleDocumentChange);
  document.addEventListener("input", handleDocumentInput);
  document.addEventListener("keydown", handleDocumentKeydown);
  document.addEventListener("compositionstart", (e) => {
    if (e.target.closest("[data-chip-input]")) handleChipComposition(true);
  });
  document.addEventListener("compositionend", (e) => {
    if (e.target.closest("[data-chip-input]")) handleChipComposition(false);
  });
  document.addEventListener("focusout", handleDocumentFocusout);
  loadState();
}

boot();

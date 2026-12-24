/**
 * Native <dialog closedby="any"> modals with pointerdown/pointerup fallback
 * when !('closedBy' in HTMLDialogElement.prototype).
 * Unifies model prompt editing and per-model provider priority sorting in #model-dialog.
 */

import {
  store,
  UI_PREFS,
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
    const inferredMid = extractModelIdFromTarget(pmTarget.value);
    if (inferredMid && inferredMid !== store.activeModelDialogId) {
      store.activeModelDialogId = inferredMid;
      renderModelProviderPane(inferredMid);
    }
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
  const bar = document.getElementById("pm-edit-bar");
  if (bar) {
    bar.style.width = `${Math.min(100, (ew / 120) * 100)}%`;
    bar.style.background = ew > 120 ? "var(--err)" : ew > 90 ? "var(--warn)" : "var(--ok)";
  }
}

export function switchModelDialogTab(tab) {
  const nextTab = tab === "providers" ? "providers" : "prompt";
  store.activeModelDialogTab = nextTab;
  const tabPrompt = document.getElementById("md-tab-prompt");
  const tabProv = document.getElementById("md-tab-providers");
  const panePrompt = document.getElementById("md-pane-prompt");
  const paneProv = document.getElementById("md-pane-providers");

  if (tabPrompt) {
    tabPrompt.setAttribute("aria-selected", nextTab === "prompt" ? "true" : "false");
    tabPrompt.tabIndex = nextTab === "prompt" ? 0 : -1;
  }
  if (tabProv) {
    tabProv.setAttribute("aria-selected", nextTab === "providers" ? "true" : "false");
    tabProv.tabIndex = nextTab === "providers" ? 0 : -1;
  }
  if (panePrompt) panePrompt.hidden = nextTab !== "prompt";
  if (paneProv) paneProv.hidden = nextTab !== "providers";
}

function populatePromptFields(targetKey, existingRule) {
  const p = existingRule || null;
  document.getElementById("pm-id").value = p ? p.id || "" : "";
  document.getElementById("pm-target").value = p ? p.target || "" : targetKey || "";
  document.getElementById("pm-status").value = p ? p.status || "active" : "trial";
  document.getElementById("pm-ttl").value = p ? String(p.ttl_days || 14) : "14";
  document.getElementById("pm-edit").value = p ? p.edit_prompt || "" : "";
  document.getElementById("pm-rev").value = p ? p.review_prompt || "" : "";
  document.getElementById("pm-pref-dom").value = p ? (p.preferred_domains || []).join(", ") : "";
  document.getElementById("pm-avoid-dom").value = p ? (p.avoid_domains || []).join(", ") : "";
  document.getElementById("pm-ban-eff").value = p ? (p.banned_efforts || []).join(", ") : "";
  document.getElementById("pm-notes").value = p ? p.notes || "" : "";
  updateWordMeters();
  updateModalScopeLabels();
}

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

export function openModelDialog({ modelId = "", targetKey = "", pane = "prompt" } = {}) {
  const st = store.state;
  const resolvedMid = modelId || extractModelIdFromTarget(targetKey);
  const resolvedTarget = targetKey || (resolvedMid ? `*:${resolvedMid}` : "");
  store.activeModelDialogId = resolvedMid || null;

  const existing =
    st && resolvedTarget
      ? (st.raw_prompts || []).find((p) => p.target === resolvedTarget) ||
        (resolvedMid ? (st.raw_prompts || []).find((p) => p.target === `*:${resolvedMid}`) : null)
      : null;

  const titleEl = document.getElementById("md-title");
  if (titleEl) {
    titleEl.textContent = resolvedMid ? `${stripModelPrefix(resolvedMid)} · 模型配置` : "新增模型提示词规则";
    titleEl.title = resolvedMid || "";
  }

  populatePromptFields(resolvedTarget, existing);
  renderModelProviderPane(resolvedMid);

  const tabsEl = document.getElementById("md-tabs");
  if (tabsEl) tabsEl.hidden = !resolvedMid;
  switchModelDialogTab(resolvedMid ? pane : "prompt");

  showModalDialog(document.getElementById("model-dialog"));
}

export function openPromptRuleById(id) {
  const st = store.state;
  const p = st && (st.raw_prompts || []).find((x) => x.id === id);
  if (!p) return;
  const resolvedMid = extractModelIdFromTarget(p.target);
  store.activeModelDialogId = resolvedMid || null;

  const titleEl = document.getElementById("md-title");
  if (titleEl) {
    titleEl.textContent = resolvedMid ? `${stripModelPrefix(resolvedMid)} · 模型配置` : "编辑提示词规则";
    titleEl.title = p.target || "";
  }

  populatePromptFields(p.target, p);
  renderModelProviderPane(resolvedMid);

  const tabsEl = document.getElementById("md-tabs");
  if (tabsEl) tabsEl.hidden = !resolvedMid;
  switchModelDialogTab("prompt");

  showModalDialog(document.getElementById("model-dialog"));
}

export function refreshOpenModelDialog() {
  const dialog = document.getElementById("model-dialog");
  if (dialog && dialog.open && store.activeModelDialogId) {
    renderModelProviderPane(store.activeModelDialogId);
  }
}

export async function savePromptFromDialog(onSaved) {
  const splitCsv = (id) =>
    document
      .getElementById(id)
      .value.split(",")
      .map((s) => s.trim())
      .filter(Boolean);
  try {
    await apiPost("/api/model-prompt", {
      id: document.getElementById("pm-id").value || undefined,
      target: document.getElementById("pm-target").value.trim(),
      status: document.getElementById("pm-status").value,
      ttl_days: parseInt(document.getElementById("pm-ttl").value || "14", 10),
      edit_prompt: document.getElementById("pm-edit").value.trim(),
      review_prompt: document.getElementById("pm-rev").value.trim(),
      preferred_domains: splitCsv("pm-pref-dom"),
      avoid_domains: splitCsv("pm-avoid-dom"),
      banned_efforts: splitCsv("pm-ban-eff"),
      notes: document.getElementById("pm-notes").value.trim(),
    });
    closeDialog("model-dialog");
    toast("提示词已保存");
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

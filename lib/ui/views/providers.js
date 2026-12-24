/**
 * Tab 2 (供应商与配额): Provider priority list + quota snooze controls
 * and collapsible Channels Discount table (<details>).
 */

import {
  store,
  UI_PREFS,
  esc,
  fmtRem,
  stripModelPrefix,
  buildModelDisplayMap,
  visibleInstances,
} from "../api.js";

function renderInstances() {
  const st = store.state;
  if (!st) return;
  const allInstances = st.instances || [];
  const instances = visibleInstances();
  const hiddenDisCount = allInstances.filter((i) => !i.enabled).length;
  const activeSnoozes = st.active_snoozes || [];

  const chk = document.getElementById("q-show-disabled");
  if (chk) chk.checked = UI_PREFS.showDisabled;

  const clearWrap = document.getElementById("clear-all-snooze-wrap");
  if (clearWrap) {
    clearWrap.innerHTML = activeSnoozes.length
      ? `<button type="button" class="sm ok-btn" data-action="unsnooze" data-scope="all">恢复全部 (${activeSnoozes.length})</button>`
      : "";
  }

  const rows = instances.map((inst, idx) => {
    const sn = inst.quota_snooze_info;
    const isSn = Boolean(inst.quota_snoozed && sn);
    const tier = inst.subscription_tier || "standard";
    const prio = Number(inst.instance_priority ?? 100);
    const disp = inst.display_name || inst.instance_id;
    const isExp = store.expandedInstances.has(inst.instance_id);
    const dotCls = !inst.enabled ? "dot-err" : isSn ? "dot-warn" : "dot-ok";

    const snChip = isSn
      ? `<span class="badge b-warn" title="至 ${esc(sn.reset_at)}">挂起 ${fmtRem(sn.remaining_minutes)}</span>`
      : "";
    const minChip = tier === "minimal" ? `<span class="badge b-warn">惜售降级</span>` : "";
    const snoozeAction = isSn
      ? `<button type="button" class="sm ok-btn" data-action="unsnooze" data-scope="${esc(inst.instance_id)}">恢复</button>`
      : `<button type="button" class="sm warn-btn" data-action="quick-snooze" data-scope="${esc(inst.instance_id)}" data-reset-in="5h">挂起 5h</button>`;

    let drawerHtml = "";
    if (isExp) {
      const hosted = (st.models || []).filter((m) => m.instance_id === inst.instance_id);
      const hostedDispMap = buildModelDisplayMap(hosted.map((m) => m.model_id));
      const mItems = hosted
        .map((m) => {
          const mSn = m.quota_snooze_info;
          const mIsSn = Boolean(m.quota_snoozed && mSn);
          const mBtn = mIsSn
            ? `<button type="button" class="sm ok-btn" data-action="unsnooze" data-scope="${esc(mSn.scope)}">恢复</button>`
            : `<button type="button" class="sm warn-btn" data-action="quick-snooze" data-scope="${esc(m.key)}" data-reset-in="5h">挂起 5h</button>`;
          const mLabel = hostedDispMap.get(m.model_id) || stripModelPrefix(m.model_id);
          return `<div class="inst-model-item">
            <div class="inst-model-info">
              <span class="mono" title="${esc(m.model_id)}">${esc(mLabel)}</span>
              <span class="meta-muted">T${m.capability_tier}</span>
              ${mIsSn ? `<span class="badge b-warn">挂起 ${fmtRem(mSn.remaining_minutes)}</span>` : ""}
            </div>
            <div class="inst-model-actions">
              <button type="button" class="sm ghost" data-action="open-model-dialog" data-model="${esc(m.model_id)}" data-target="${esc(m.key)}" data-pane="prompt">提示</button>
              ${mBtn}
            </div>
          </div>`;
        })
        .join("");

      drawerHtml = `<div class="inst-drawer">
        <div class="inst-drawer-top">
          <span class="mono">${esc(inst.instance_id)}</span>
          <button type="button" class="sm" data-action="open-snooze-modal" data-scope="${esc(inst.instance_id)}" data-reset-in="24h">定时挂起</button>
        </div>
        ${mItems || `<div class="empty-note">暂无模型</div>`}
      </div>`;
    }

    return `<div class="inst-row ${isSn ? "snoozed" : ""} ${!inst.enabled ? "disabled-inst" : ""}" data-dnd-item data-id="${esc(inst.instance_id)}" data-label="${esc(disp)}">
      <div class="inst-row-main">
        <button type="button" class="drag-handle" aria-label="拖动调整 ${esc(disp)} 优先级">⋮⋮</button>
        <span class="rank-pill ${idx === 0 ? "rank-1" : "rank-other"}" title="当前优先级 P${prio}">#${idx + 1}</span>
        <div class="inst-row-info">
          <span class="dot ${dotCls}"></span>
          <strong class="inst-disp-name">${esc(disp)}</strong>
          <span class="meta-muted mono">${esc(inst.t3_provider || "")}</span>
          ${snChip}${minChip}
          <button type="button" class="sm ghost" data-action="toggle-expand-instance" data-instance="${esc(inst.instance_id)}" aria-expanded="${isExp ? "true" : "false"}">${inst.model_count} 模型 ${isExp ? "▴" : "▾"}</button>
        </div>
        <div class="inst-row-right">
          <select aria-label="${esc(disp)} 订阅水位" class="inst-tier-select" data-action="change-subscription" data-instance="${esc(inst.instance_id)}">
            <option value="premium" ${tier === "premium" ? "selected" : ""}>premium</option>
            <option value="standard" ${tier === "standard" ? "selected" : ""}>standard</option>
            <option value="minimal" ${tier === "minimal" ? "selected" : ""}>minimal</option>
            <option value="metered" ${tier === "metered" ? "selected" : ""}>metered</option>
          </select>
          <button type="button" class="ghost icon-btn" data-action="move-item" data-move="-1" aria-label="上移 ${esc(disp)}" ${idx === 0 ? "disabled" : ""}>↑</button>
          <button type="button" class="ghost icon-btn" data-action="move-item" data-move="1" aria-label="下移 ${esc(disp)}" ${idx === instances.length - 1 ? "disabled" : ""}>↓</button>
          ${snoozeAction}
        </div>
      </div>
      ${drawerHtml}
    </div>`;
  });

  const emptyMsg =
    hiddenDisCount > 0
      ? `当前无已启用实例（已隐藏 ${hiddenDisCount} 个已禁用实例）`
      : "暂无 T3 实例";
  const listEl = document.getElementById("inst-list");
  if (listEl) {
    listEl.innerHTML = rows.join("") || `<div class="empty-note">${emptyMsg}</div>`;
  }
}

function renderChannels() {
  const st = store.state;
  if (!st) return;
  const channels = st.channels || [];
  const degradedCount = channels.filter((c) => c.effective_status !== "healthy").length;

  const sumEl = document.getElementById("channels-summary");
  if (sumEl) {
    sumEl.innerHTML = degradedCount > 0
      ? `<span>${channels.length} 渠道</span><span class="badge b-warn">${degradedCount} 异常/熔断</span>`
      : `<span>${channels.length} 渠道 · 全部健康</span>`;
  }

  const rows = channels.map((c) => {
    const stClass =
      c.effective_status === "healthy"
        ? "b-ok"
        : c.effective_status === "throttled"
          ? "b-warn"
          : "b-err";
    const expBadge = c.promo_expired
      ? `<span class="badge b-warn">已过期</span>`
      : c.expires_at
        ? `<span class="meta-muted">至 ${esc(c.expires_at)}</span>`
        : "";
    return `<tr>
      <td class="mono"><strong>${esc(c.id)}</strong></td>
      <td><span class="badge ${stClass}">${esc(c.effective_status)}</span></td>
      <td class="mono">${c.cost_multiplier}x ${expBadge}</td>
      <td class="mono">${c.telemetry_7d.runs} / 429×${c.telemetry_7d["429_total"] || 0}</td>
      <td class="meta-muted">${esc(c.notes)}</td>
      <td>
        <div class="cell-actions">
          <button type="button" class="sm" data-action="open-channel-modal" data-channel="${esc(c.id)}">编辑</button>
          <button type="button" class="sm danger" data-action="trip-cooldown" data-channel="${esc(c.id)}">熔断 72h</button>
        </div>
      </td>
    </tr>`;
  });

  const tb = document.getElementById("tbody-channels");
  if (tb) {
    tb.innerHTML = rows.join("") || `<tr><td colspan="6" class="meta-muted">暂无渠道配置</td></tr>`;
  }
}

export function renderProvidersTab() {
  if (!store.state) return;
  renderInstances();
  renderChannels();
}

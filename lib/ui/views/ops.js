/**
 * Tab 3 (监控与高级): 3 streamlined subtabs
 *   1. 派单流水 (tickets)
 *   2. 模型目录 (catalog)
 *   3. 规则与周审 (rules-audit)
 */

import {
  store,
  UI_PREFS,
  esc,
  stripModelPrefix,
  buildModelDisplayMap,
  buildModelGroupsById,
  instDisplayName,
  formatScopeDisplay,
  tierBadgeHtml,
  visibleInstances,
} from "../api.js";

export function renderInstanceFilter() {
  if (!store.state) return;
  const provSel = document.getElementById("q-prov");
  if (!provSel) return;
  const list = visibleInstances();
  provSel.innerHTML =
    `<option value="">全部实例</option>` +
    list
      .map(
        (inst) =>
          `<option value="${esc(inst.instance_id)}">${esc(inst.display_name || inst.instance_id)}${inst.enabled ? "" : " (禁用)"}</option>`
      )
      .join("");
  if (UI_PREFS.prov && list.some((i) => i.instance_id === UI_PREFS.prov)) {
    provSel.value = UI_PREFS.prov;
  } else {
    UI_PREFS.prov = "";
    provSel.value = "";
  }
}

function renderRoleControlsHtml(targetKey, stateObj, disabledFlag, mixedFlag) {
  const capTier = Number(stateObj.capability_tier || 2);
  const mixedHint = mixedFlag ? ' title="各实例设置不同，操作将统一写入通配规则"' : "";
  const disAttr = disabledFlag ? "disabled" : "";
  return `<div class="role-cell"${mixedHint}>
    <label class="role-chk">
      <input type="checkbox" ${stateObj.can_orchestrate ? "checked" : ""} ${disAttr} data-action="toggle-model-role" data-target="${esc(targetKey)}" data-field="can_orchestrate">
      <span>允许做主控</span>
    </label>
    <label class="role-chk">
      <input type="checkbox" ${stateObj.can_delegate ? "checked" : ""} ${disAttr} data-action="toggle-model-role" data-target="${esc(targetKey)}" data-field="can_delegate">
      <span>允许做子模型</span>
    </label>
    <select aria-label="能力水位" class="role-tier-select" data-action="change-model-tier" data-target="${esc(targetKey)}">
      <option value="3" ${capTier === 3 ? "selected" : ""}>T3 旗舰</option>
      <option value="2" ${capTier === 2 ? "selected" : ""}>T2 主力</option>
      <option value="1" ${capTier === 1 ? "selected" : ""}>T1 轻量</option>
    </select>
  </div>`;
}

export function renderCatalog() {
  const st = store.state;
  const tb = document.getElementById("tbody-models");
  if (!st || !tb) return;

  const chkDis = document.getElementById("q-show-disabled-catalog");
  if (chkDis) chkDis.checked = UI_PREFS.showDisabled;
  const chkUnr = document.getElementById("q-show-unrouted");
  if (chkUnr) chkUnr.checked = UI_PREFS.showUnrouted;
  const chkHid = document.getElementById("q-show-hidden");
  if (chkHid) chkHid.checked = UI_PREFS.showHidden;

  const q = UI_PREFS.search.trim().toLowerCase();
  const prov = UI_PREFS.prov;
  const roleFilter = UI_PREFS.role;
  const showHidden = UI_PREFS.showHidden;
  const showUnrouted = UI_PREFS.showUnrouted;
  const showDisabled = UI_PREFS.showDisabled;

  const filtered = (st.models || []).filter((m) => {
    const isRouted = (m.sources || []).includes("routing.toml") || m.role_customized;
    if (!showDisabled && !m.enabled) return false;
    if (!showUnrouted && !isRouted) return false;
    if (!showHidden && m.hidden_in_t3 && !m.role_customized) return false;
    if (prov && m.instance_id !== prov) return false;
    if (roleFilter === "orch" && !m.can_orchestrate) return false;
    if (roleFilter === "worker" && !m.can_delegate) return false;
    if (roleFilter === "t1" && m.capability_tier !== 1) return false;
    if (q) {
      const hay = `${m.instance_display_name || ""} ${m.key} ${m.model_id} ${m.family} ${m.personalization.preferred_domains.join(" ")}`.toLowerCase();
      if (!hay.includes(q)) return false;
    }
    return true;
  });

  const groupsMap = buildModelGroupsById(filtered);
  const sortedGroups = Array.from(groupsMap.entries()).sort((a, b) =>
    stripModelPrefix(a[0]).localeCompare(stripModelPrefix(b[0]))
  );
  const modelDispMap = buildModelDisplayMap(sortedGroups.map(([mid]) => mid));
  const rows = [];

  for (const [mid, members] of sortedGroups) {
    const displayMid = modelDispMap.get(mid) || stripModelPrefix(mid);
    const rep = members.find((m) => m.enabled) || members[0];
    const anyEnabled = members.some((m) => m.enabled);
    const allSnoozed = members.every((m) => Boolean(m.quota_snoozed && m.quota_snooze_info));
    const isSingle = members.length === 1;
    const groupTarget = isSingle || prov ? rep.key : `*:${mid}`;
    const roleMixed =
      new Set(members.map((m) => Boolean(m.can_orchestrate))).size > 1 ||
      new Set(members.map((m) => Boolean(m.can_delegate))).size > 1 ||
      new Set(members.map((m) => Number(m.capability_tier || 2))).size > 1;
    const groupRoleState = {
      can_orchestrate: members.some((m) => m.can_orchestrate),
      can_delegate: members.some((m) => m.can_delegate),
      capability_tier: rep.capability_tier,
    };

    const instChips = members
      .map((m) => {
        const nm = m.instance_display_name || instDisplayName(m.instance_id);
        const isSn = Boolean(m.quota_snoozed && m.quota_snooze_info);
        const cls = !m.enabled ? "b-err" : isSn ? "b-warn" : "b-ok";
        return `<span class="badge ${cls}" title="${esc(m.key)}">${esc(nm)}${isSn ? " (挂起)" : ""}</span>`;
      })
      .join("");

    const p = rep.personalization;
    const t = rep.telemetry_7d;
    const winBadge =
      t.runs === 0
        ? `<span class="badge b-neutral">暂无</span>`
        : `<span class="badge ${t.win_rate_pct >= 80 ? "b-ok" : t.win_rate_pct >= 55 ? "b-warn" : "b-err"}">${t.win_rate_pct}% (${t.passes}/${t.runs})</span>`;
    const rulesHtml = p.edit_rules.length
      ? `<div class="rule-snippet">${esc(p.edit_rules.join(" | "))}</div>`
      : `<span class="meta-muted">—</span>`;

    const isExpanded = !isSingle && store.expandedModels.has(mid);
    const mpCustomized = Boolean(
      (st.model_provider_priorities && st.model_provider_priorities[mid]) ||
        members.some((m) => m.model_provider_customized)
    );
    const provOrderBtn =
      !isSingle || mpCustomized
        ? `<button type="button" class="sm" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(groupTarget)}" data-pane="providers">${mpCustomized ? "自定账号" : "供应商排序"}</button>`
        : "";
    const expandBtn = isSingle
      ? ""
      : `<button type="button" class="sm" data-action="toggle-expand-model" data-model="${esc(mid)}">${isExpanded ? "收起" : `展开(${members.length})`}</button>`;
    const snBtn = isSingle
      ? allSnoozed && rep.quota_snooze_info
        ? `<button type="button" class="sm ok-btn" data-action="unsnooze" data-scope="${esc(rep.quota_snooze_info.scope)}">恢复</button>`
        : `<button type="button" class="sm warn-btn" data-action="quick-snooze" data-scope="${esc(rep.key)}" data-reset-in="5h">挂起</button>`
      : "";

    rows.push(`<tr class="${allSnoozed ? "row-snoozed" : ""}">
      <td>
        <div class="mono" title="${esc(mid)}"><strong>${esc(displayMid)}</strong></div>
        <div class="inst-chips-wrap">${instChips}</div>
      </td>
      <td>${renderRoleControlsHtml(groupTarget, groupRoleState, !anyEnabled, roleMixed)}</td>
      <td>${tierBadgeHtml(rep.subscription_tier)}</td>
      <td>${winBadge}</td>
      <td class="cell-narrow">${rulesHtml}</td>
      <td>
        <div class="cell-actions">
          <button type="button" class="sm" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(groupTarget)}" data-pane="prompt">提示</button>
          ${provOrderBtn}${snBtn}${expandBtn}
        </div>
      </td>
    </tr>`);

    if (isExpanded) {
      for (const m of members) {
        const sn = m.quota_snooze_info;
        const isSn = Boolean(m.quota_snoozed && sn);
        const nm = m.instance_display_name || instDisplayName(m.instance_id);
        const mSnBtn = isSn
          ? `<button type="button" class="sm ok-btn" data-action="unsnooze" data-scope="${esc(sn.scope)}">恢复</button>`
          : `<button type="button" class="sm warn-btn" data-action="quick-snooze" data-scope="${esc(m.key)}" data-reset-in="5h">挂起</button>`;
        rows.push(`<tr class="sub-row ${isSn ? "row-snoozed" : ""}">
          <td>↳ <strong>${esc(nm)}</strong> <span class="mono meta-muted">${esc(m.key)}</span></td>
          <td>${renderRoleControlsHtml(m.key, m, !m.enabled, false)}</td>
          <td><span class="badge b-neutral">P${Number(m.instance_priority ?? 100)}</span> ${tierBadgeHtml(m.subscription_tier)}</td>
          <td class="meta-muted">单实例覆盖</td>
          <td class="meta-muted">—</td>
          <td>
            <div class="cell-actions">
              <button type="button" class="sm" data-action="open-model-dialog" data-model="${esc(m.model_id)}" data-target="${esc(m.key)}" data-pane="prompt">提示</button>
              ${mSnBtn}
            </div>
          </td>
        </tr>`);
      }
    }
  }

  tb.innerHTML = rows.join("") || `<tr><td colspan="6" class="meta-muted">没有匹配的模型</td></tr>`;
}

export function renderRules() {
  const st = store.state;
  const tb = document.getElementById("tbody-rules");
  if (!st || !tb) return;
  const rows = (st.raw_prompts || []).map(
    (p) => `<tr>
      <td><div><strong>${esc(formatScopeDisplay(p.target))}</strong></div><div class="meta-muted mono">${esc(p.id)}</div></td>
      <td><span class="badge ${p.status === "active" ? "b-ok" : p.status === "trial" ? "b-warn" : "b-neutral"}">${esc(p.status)}</span> <span class="meta-muted">${esc(p.ttl_days || "-")}d</span></td>
      <td class="mono cell-narrow">${esc(p.edit_prompt || "—")}</td>
      <td class="mono cell-narrow">${esc(p.review_prompt || "—")}</td>
      <td>
        <div class="cell-actions">
          <button type="button" class="sm" data-action="edit-rule" data-rule-id="${esc(p.id)}">编辑</button>
          <button type="button" class="sm danger" data-action="delete-rule" data-rule-id="${esc(p.id)}">删除</button>
        </div>
      </td>
    </tr>`
  );
  tb.innerHTML = rows.join("") || `<tr><td colspan="5" class="meta-muted">暂无提示词条目</td></tr>`;
}

export function renderTickets() {
  const tb = document.getElementById("tbody-tickets");
  if (!tb || !store.ticketsFeed) return;
  const filt = UI_PREFS.ticketStatus || "";
  const list = (store.ticketsFeed.tickets || []).filter((t) => {
    if (!filt) return true;
    if (filt === "FAIL") return String(t.stage1_status || "").startsWith("FAIL_");
    if (filt === "REJECT") return t.review_verdict === "reject";
    return t.stage1_status === filt;
  });
  tb.innerHTML =
    list
      .map((t) => {
        const st = t.stage1_status || "LOCKED";
        const cls =
          st === "PASS"
            ? "b-ok"
            : st.startsWith("FAIL_")
              ? "b-err"
              : st === "UNAVAILABLE_QUOTA"
                ? "b-warn"
                : "b-neutral";
        const revHtml = t.review_verdict
          ? `<span class="badge ${t.review_verdict === "approve" ? "b-ok" : "b-err"}">${esc(t.review_verdict)}</span>`
          : "";
        return `<tr>
          <td><div class="mono"><strong>${esc(t.task_id)}</strong></div><div class="meta-muted">${esc(t.created_at)}</div></td>
          <td><span class="badge b-neutral">${esc(t.role)}</span> <span class="meta-muted">${esc(t.domain)}</span></td>
          <td class="mono">${esc(t.worker)} (${esc(t.effort)})</td>
          <td><span class="badge ${cls}">${esc(st)}</span>${revHtml}</td>
          <td class="cell-wide">${esc(t.goal)}</td>
        </tr>`;
      })
      .join("") || `<tr><td colspan="5" class="meta-muted">暂无派单记录</td></tr>`;
}

export function renderOpsTab() {
  if (!store.state) return;
  renderInstanceFilter();
  renderCatalog();
  renderRules();
  if (store.ticketsFeed) renderTickets();
}

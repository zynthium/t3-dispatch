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
  countWords,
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

function buildCatalogProfileHtml(mid, groupTarget, p) {
  const pref = p.preferred_domains || [];
  const avoid = p.avoid_domains || [];
  const banned = p.banned_efforts || [];
  const defEff = p.default_effort_override || "";
  const matchedQuirks = p.matched_quirks || [];
  const editRules = p.edit_rules || [];
  const editWc = Number(p.edit_word_count || 0);

  const prefChips = pref
    .slice(0, 4)
    .map((d) => `<span class="badge b-ok">${esc(d)}</span>`)
    .join("") + (pref.length > 4 ? `<span class="badge b-neutral" title="${esc(pref.join(", "))}">+${pref.length - 4}</span>` : "");

  const avoidChips = avoid
    .slice(0, 3)
    .map((d) => `<span class="badge b-err">✕ ${esc(d)}</span>`)
    .join("") + (avoid.length > 3 ? `<span class="badge b-err" title="${esc(avoid.join(", "))}">+${avoid.length - 3}</span>` : "");

  const effChips = [
    defEff ? `<span class="badge b-info">默认:${esc(defEff)}</span>` : "",
    ...banned.map((b) => `<span class="badge b-warn">禁:${esc(b)}</span>`),
  ].join("");

  const budgetCls = !p.budget_ok ? "b-err" : editWc > 90 || editRules.length >= 4 ? "b-warn" : "b-neutral";
  const rulesSummary = editRules.length
    ? `<span class="badge ${budgetCls}" title="${esc(editRules.join("\n"))}">规则 ${editRules.length}/4 · ${editWc}w</span>`
    : `<span class="meta-muted">0 规则</span>`;
  const quirksBtn = `<button type="button" class="badge ${matchedQuirks.length ? "b-info" : "b-neutral"} badge-btn" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(groupTarget)}" data-pane="quirks" title="查看或管理该模型弱点">弱点 ${matchedQuirks.length}</button>`;

  const chipRow = prefChips || avoidChips ? `<div class="profile-chip-row">${prefChips}${avoidChips}</div>` : "";
  const effRow = effChips ? `<div class="profile-chip-row">${effChips}</div>` : "";
  return `<div class="profile-cell">
    ${chipRow}
    ${effRow}
    <div class="profile-counts">${rulesSummary}${quirksBtn}</div>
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

  const isUnroutedModel = (m) => !((m.sources || []).includes("routing.toml") || m.role_customized);
  const unroutedDelegatableIds = new Set();
  for (const m of st.models || []) {
    if (isUnroutedModel(m) && m.enabled && m.can_delegate && !m.hidden_in_t3) {
      unroutedDelegatableIds.add(m.model_id);
    }
  }
  const unrBadge = document.getElementById("unrouted-count-badge");
  if (unrBadge) {
    if (unroutedDelegatableIds.size > 0) {
      unrBadge.textContent = `${unroutedDelegatableIds.size} 可派单`;
      unrBadge.hidden = false;
    } else {
      unrBadge.textContent = "";
      unrBadge.hidden = true;
    }
  }

  const q = UI_PREFS.search.trim().toLowerCase();
  const prov = UI_PREFS.prov;
  const roleFilter = UI_PREFS.role;
  const showHidden = UI_PREFS.showHidden;
  const showUnrouted = UI_PREFS.showUnrouted;
  const showDisabled = UI_PREFS.showDisabled;

  const rawPrompts = st.raw_prompts || [];
  const promptNotesById = new Map(rawPrompts.map((pr) => [String(pr.id || ""), String(pr.notes || "")]));
  const allQuirks = st.quirks || [];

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
      const p = m.personalization || {};
      const matchedNotes = (p.matched_prompts || [])
        .map((mp) => `${promptNotesById.get(String(mp.id || "")) || ""} ${mp.edit_prompt || ""} ${mp.review_prompt || ""}`)
        .join(" ");
      const directNotes = rawPrompts
        .filter((pr) => pr.target === m.key || pr.target === `*:${m.model_id}`)
        .map((pr) => pr.notes || "")
        .join(" ");
      const quirkHay = allQuirks
        .filter((qk) => {
          const qm = String(qk.model || "").trim().toLowerCase();
          return qm === m.model_id.toLowerCase() || qm === "all";
        })
        .map((qk) => `${qk.id || ""} ${qk.rule || ""} ${qk.evidence || ""} ${qk.domain || ""} ${qk.lever || ""}`)
        .join(" ");
      const hay = [
        m.instance_display_name || "",
        m.key,
        m.model_id,
        m.family,
        ...(p.preferred_domains || []),
        ...(p.avoid_domains || []),
        ...(p.banned_efforts || []),
        p.default_effort_override || "",
        matchedNotes,
        directNotes,
        quirkHay,
      ]
        .join(" ")
        .toLowerCase();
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

    const p = rep.personalization || {};
    const t = rep.telemetry_7d;
    const winBadge =
      t.runs === 0
        ? `<span class="badge b-neutral">暂无</span>`
        : `<span class="badge ${t.win_rate_pct >= 80 ? "b-ok" : t.win_rate_pct >= 55 ? "b-warn" : "b-err"}">${t.win_rate_pct}% (${t.passes}/${t.runs})</span>`;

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

    const isUnroutedGroup = members.every(isUnroutedModel);
    const unroutedRowBadge = isUnroutedGroup
      ? `<span class="badge unrouted-badge" title="未纳入 routing.toml 的发现模型，修改角色或水位后将自动纳管">未纳管</span>`
      : "";

    rows.push(`<tr class="${allSnoozed ? "row-snoozed" : ""}">
      <td>
        <div class="mono catalog-model-hd" title="${esc(mid)}"><strong>${esc(displayMid)}</strong>${unroutedRowBadge}</div>
        <div class="inst-chips-wrap">${instChips}</div>
      </td>
      <td>${renderRoleControlsHtml(groupTarget, groupRoleState, !anyEnabled, roleMixed)}</td>
      <td>${tierBadgeHtml(rep.subscription_tier)}</td>
      <td>${winBadge}</td>
      <td>${buildCatalogProfileHtml(mid, groupTarget, p)}</td>
      <td>
        <div class="cell-actions">
          <button type="button" class="sm" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(groupTarget)}" data-pane="prompt">画像</button>
          <button type="button" class="sm" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(groupTarget)}" data-pane="quirks">弱点</button>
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
        const subUnroutedBadge = !isUnroutedGroup && isUnroutedModel(m)
          ? ` <span class="badge unrouted-badge" title="该实例未纳入 routing.toml">未纳管</span>`
          : "";
        rows.push(`<tr class="sub-row ${isSn ? "row-snoozed" : ""}">
          <td>↳ <strong>${esc(nm)}</strong> <span class="mono meta-muted">${esc(m.key)}</span>${subUnroutedBadge}</td>
          <td>${renderRoleControlsHtml(m.key, m, !m.enabled, false)}</td>
          <td><span class="badge b-neutral">P${Number(m.instance_priority ?? 100)}</span> ${tierBadgeHtml(m.subscription_tier)}</td>
          <td class="meta-muted">单实例覆盖</td>
          <td class="meta-muted">—</td>
          <td>
            <div class="cell-actions">
              <button type="button" class="sm" data-action="open-model-dialog" data-model="${esc(m.model_id)}" data-target="${esc(m.key)}" data-pane="prompt">画像</button>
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
  const rows = (st.raw_prompts || []).map((p) => {
    const prefHtml = (p.preferred_domains || []).map((d) => `<span class="badge b-ok">${esc(d)}</span>`).join("");
    const avoidHtml = (p.avoid_domains || []).map((d) => `<span class="badge b-err">✕ ${esc(d)}</span>`).join("");
    const defEffHtml = p.default_effort ? `<span class="badge b-info">默认:${esc(p.default_effort)}</span>` : "";
    const banHtml = (p.banned_efforts || []).map((b) => `<span class="badge b-warn">禁:${esc(b)}</span>`).join("");
    const metaChips = prefHtml || avoidHtml || defEffHtml || banHtml
      ? `<div class="profile-chip-row">${prefHtml}${avoidHtml}${defEffHtml}${banHtml}</div>`
      : `<span class="meta-muted">—</span>`;
    const notesLine = p.notes ? `<div class="meta-muted wrap-text">${esc(p.notes)}</div>` : "";
    return `<tr>
      <td>
        <div><strong>${esc(formatScopeDisplay(p.target))}</strong></div>
        <div class="meta-muted mono">${esc(p.id)}</div>
        ${notesLine}
      </td>
      <td><span class="badge ${p.status === "active" ? "b-ok" : p.status === "trial" ? "b-warn" : "b-neutral"}">${esc(p.status)}</span> <span class="meta-muted">${esc(p.ttl_days || "-")}d</span></td>
      <td class="cell-narrow">${metaChips}</td>
      <td class="mono cell-narrow">${esc(p.edit_prompt || "—")}</td>
      <td class="mono cell-narrow">${esc(p.review_prompt || "—")}</td>
      <td>
        <div class="cell-actions">
          <button type="button" class="sm" data-action="edit-rule" data-rule-id="${esc(p.id)}">编辑</button>
          <button type="button" class="sm danger" data-action="delete-rule" data-rule-id="${esc(p.id)}">删除</button>
        </div>
      </td>
    </tr>`;
  });
  tb.innerHTML = rows.join("") || `<tr><td colspan="6" class="meta-muted">暂无提示词条目</td></tr>`;
}

export function renderQuirksTable() {
  const st = store.state;
  const tb = document.getElementById("tbody-quirks");
  const subEl = document.getElementById("quirks-table-sub");
  if (!st || !tb) return;

  const quirks = st.quirks || [];
  const activeCount = quirks.filter((q) => {
    const s = String(q.status || "trial").toLowerCase();
    return s === "active" || s === "trial";
  }).length;
  if (subEl) {
    subEl.textContent = `共 ${quirks.length} 条 · 生效 ${activeCount} 条`;
  }

  const rows = quirks.map((q) => {
    const qid = String(q.id || "");
    const qm = String(q.model || "");
    const qst = String(q.status || "trial").toLowerCase();
    const qlever = String(q.lever || "brief").toLowerCase();
    const isEnabled = qst === "active" || qst === "trial";
    const leverBadge =
      qlever === "brief"
        ? `<span class="badge b-info">brief · ${countWords(q.rule)}w</span>`
        : `<span class="badge b-ok">${esc(qlever)} · 0tok</span>`;
    const statusCls = qst === "active" ? "b-ok" : qst === "trial" ? "b-warn" : "b-neutral";
    const modelDisp = qm.toLowerCase() === "all" ? "全局 (all)" : stripModelPrefix(qm);
    const domChip = q.domain && q.domain !== "all" ? `<span class="badge b-neutral">${esc(q.domain)}</span>` : "";

    return `<tr class="${isEnabled ? "" : "row-snoozed"}">
      <td>
        <div class="mono"><strong>${esc(qid)}</strong></div>
        <div class="profile-chip-row">
          <span class="badge ${qm.toLowerCase() === "all" ? "b-neutral" : "b-info"}" title="${esc(qm)}">${esc(modelDisp)}</span>
          ${domChip}
        </div>
      </td>
      <td>
        <div>${leverBadge}</div>
        <div><span class="badge ${statusCls}">${esc(qst)}</span> <span class="meta-muted">${esc(q.ttl_days || "-")}d</span></div>
      </td>
      <td class="cell-wide">
        <div class="${qlever === "gate" ? "mono" : ""}">${esc(q.rule || "—")}</div>
        ${q.evidence ? `<div class="quirk-evidence-txt">${esc(q.evidence)}</div>` : ""}
      </td>
      <td>
        <div class="cell-actions">
          <label class="switch-inline" title="切换启用/停用">
            <input type="checkbox" switch ${isEnabled ? "checked" : ""} data-action="toggle-quirk-status" data-quirk-id="${esc(qid)}" aria-label="启用或停用弱点 ${esc(qid)}">
            <span>${isEnabled ? "启用" : "停用"}</span>
          </label>
          <button type="button" class="sm" data-action="edit-quirk-from-table" data-quirk-id="${esc(qid)}">编辑</button>
          <button type="button" class="sm danger" data-action="delete-quirk" data-quirk-id="${esc(qid)}">删除</button>
        </div>
      </td>
    </tr>`;
  });

  tb.innerHTML = rows.join("") || `<tr><td colspan="4" class="meta-muted">暂无已知弱点规则</td></tr>`;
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
  renderQuirksTable();
  if (store.ticketsFeed) renderTickets();
}

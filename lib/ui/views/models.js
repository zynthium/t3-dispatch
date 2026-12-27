/**
 * Tab 1 (模型路由): Orchestrators strip, Role & Reviewer priority queues,
 * and collapsible Global Guardrails (<details>).
 */

import {
  store,
  SLOT_LABELS,
  EFFORT_OPTIONS,
  REVIEW_MODE_LABELS,
  esc,
  stripModelPrefix,
  buildModelDisplayMap,
  buildModelGroupsById,
  getModelSummary,
  getEligibleDelegateModels,
  rankPillHtml,
} from "../api.js";

function renderOrchestrators() {
  const st = store.state;
  if (!st) return;
  const allModels = st.models || [];
  const enabledModels = allModels.filter((m) => m.enabled);

  const provSet = Array.from(new Set(enabledModels.map((m) => m.t3_provider).filter(Boolean))).sort();
  const orchProvs = new Set(enabledModels.filter((m) => m.can_orchestrate).map((m) => m.t3_provider));
  const badgesEl = document.getElementById("orch-symlink-badges");
  if (badgesEl) {
    badgesEl.innerHTML = provSet
      .map((p) =>
        orchProvs.has(p)
          ? `<span class="badge b-ok" title="${esc(p)} 已挂载 t3-dispatch Skill 软链">${esc(p)} ✓</span>`
          : `<span class="badge b-neutral" title="${esc(p)} 纯执行器（无主控，0 token 开销）">${esc(p)}</span>`
      )
      .join("");
  }

  const routed = enabledModels.filter((m) => (m.sources || []).includes("routing.toml") || m.role_customized);
  const groups = buildModelGroupsById(routed);
  const orchEntries = [];
  const nonOrchEntries = [];
  for (const [mid, members] of groups.entries()) {
    const rep = members[0];
    const targetKey = members.length === 1 ? rep.key : `*:${mid}`;
    const item = { mid, targetKey, tier: Number(rep.capability_tier || 2), family: rep.family || "" };
    if (members.some((m) => m.can_orchestrate)) orchEntries.push(item);
    else nonOrchEntries.push(item);
  }
  orchEntries.sort((a, b) => (b.tier - a.tier) || stripModelPrefix(a.mid).localeCompare(stripModelPrefix(b.mid)));
  nonOrchEntries.sort((a, b) => (b.tier - a.tier) || stripModelPrefix(a.mid).localeCompare(stripModelPrefix(b.mid)));
  const orchDispMap = buildModelDisplayMap(orchEntries.map((o) => o.mid));
  const nonOrchDispMap = buildModelDisplayMap(nonOrchEntries.map((o) => o.mid));

  const chipsEl = document.getElementById("orch-chips");
  if (chipsEl) {
    chipsEl.innerHTML = orchEntries.length
      ? orchEntries
          .map((o) => {
            const label = orchDispMap.get(o.mid) || stripModelPrefix(o.mid);
            return `<span class="orch-chip" title="${esc(o.mid)}">
              <span class="mono">${esc(label)}</span>
              <select class="orch-chip-tier" aria-label="调整 ${esc(label)} 能力水位" data-action="change-model-tier" data-target="${esc(o.targetKey)}">
                <option value="3" ${o.tier === 3 ? "selected" : ""}>T3</option>
                <option value="2" ${o.tier === 2 ? "selected" : ""}>T2</option>
                <option value="1" ${o.tier === 1 ? "selected" : ""}>T1</option>
              </select>
              <button type="button" class="orch-chip-rm" title="关闭主控权限" aria-label="关闭 ${esc(label)} 主控权限" data-action="toggle-model-role-btn" data-target="${esc(o.targetKey)}" data-field="can_orchestrate" data-value="false">×</button>
            </span>`;
          })
          .join("")
      : `<span class="empty-note">当前未启用任何主控模型，请从右侧下拉启用。</span>`;
  }

  const addSel = document.getElementById("orch-add-select");
  if (addSel) {
    addSel.innerHTML =
      `<option value="">+ 启用主控…</option>` +
      nonOrchEntries
        .map((o) => {
          const label = nonOrchDispMap.get(o.mid) || stripModelPrefix(o.mid);
          return `<option value="${esc(o.targetKey)}">${esc(label)} · T${o.tier}</option>`;
        })
        .join("");
  }
}

function renderQueueRow(mid, displayLabel, idx, total, kind, key, info) {
  const label = displayLabel || stripModelPrefix(mid);
  const upDis = idx === 0 ? "disabled" : "";
  const dnDis = idx === total - 1 ? "disabled" : "";
  const rmDis = total <= 1 ? "disabled" : "";
  const wr =
    info.telemetry && info.telemetry.runs > 0
      ? `<span class="meta-muted" title="7天胜率 ${info.telemetry.passes}/${info.telemetry.runs}">${info.telemetry.win_rate_pct}%</span>`
      : "";
  const rmAttrs =
    kind === "role"
      ? `data-action="remove-role-model" data-slot="${esc(key)}" data-model="${esc(mid)}"`
      : `data-action="remove-reviewer-model" data-family="${esc(key)}" data-model="${esc(mid)}"`;
  const fullTip = `${mid}\n${info.tooltip}`;
  const statusBadge =
    info.dotCls === "dot-err"
      ? `<span class="badge b-err queue-status-badge">不可用</span>`
      : info.dotCls === "dot-warn"
        ? `<span class="badge b-warn queue-status-badge">挂起</span>`
        : "";
  const provBadge = info.modelProviderCustomized
    ? `<button type="button" class="prov-pill prov-pill-custom" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(`*:${mid}`)}" data-pane="providers" title="已自定义该模型的供应商优先级，点击调整">自定账号</button>`
    : info.enabledCount >= 2
      ? `<button type="button" class="prov-pill prov-pill-ghost" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(`*:${mid}`)}" data-pane="providers" title="该模型有 ${info.enabledCount} 个可用供应商，点击调整优先级">${info.enabledCount}账号</button>`
      : "";

  return `<div class="queue-row" data-dnd-item data-id="${esc(mid)}" data-label="${esc(label)}">
    <button type="button" class="drag-handle" aria-label="拖动调整 ${esc(label)} 优先级">⋮⋮</button>
    ${rankPillHtml(idx, true)}
    <div class="dnd-main" title="${esc(fullTip)}">
      <button type="button" class="dot-btn" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(`*:${mid}`)}" data-pane="providers" title="配置 ${esc(label)} 供应商优先级&#10;${esc(fullTip)}" aria-label="配置 ${esc(label)} 供应商优先级"><span class="dot ${info.dotCls}" aria-hidden="true"></span></button>
      ${statusBadge}
      <button type="button" class="link-btn dnd-mid" data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(`*:${mid}`)}" data-pane="prompt" title="点击编辑个性化提示词&#10;${esc(fullTip)}">${esc(label)}</button>
      <span class="meta-muted">T${info.tier}</span>
      ${wr}
      ${provBadge}
    </div>
    <div class="row-actions">
      <button type="button" class="ghost icon-btn" data-action="move-item" data-move="-1" aria-label="提高 ${esc(label)} 优先级" ${upDis}>↑</button>
      <button type="button" class="ghost icon-btn" data-action="move-item" data-move="1" aria-label="降低 ${esc(label)} 优先级" ${dnDis}>↓</button>
      <button type="button" class="ghost danger icon-btn" ${rmAttrs} aria-label="移除 ${esc(label)}" ${rmDis}>×</button>
    </div>
  </div>`;
}

function renderRoleQueues(modelGroups, eligible) {
  const queues = store.state.role_queues || [];
  const el = document.getElementById("role-queues");
  if (!el) return;

  el.innerHTML = queues
    .map((rq) => {
      const slot = rq.slot;
      const models = rq.models || [];
      const customBadge = rq.priority_customized
        ? `<span class="badge b-info">手动优先</span>`
        : `<span class="badge b-neutral">默认</span>`;
      const effList =
        rq.default_effort && !EFFORT_OPTIONS.includes(rq.default_effort)
          ? [...EFFORT_OPTIONS, rq.default_effort]
          : EFFORT_OPTIONS;
      const effOpts = effList.map(
        (e) => `<option value="${esc(e)}" ${rq.default_effort === e ? "selected" : ""}>${esc(e)}</option>`
      ).join("");
      const resetBtn = rq.customized
        ? `<button type="button" class="sm ghost" data-action="reset-role-queue" data-slot="${esc(slot)}" title="恢复跟随 routing.toml">重置</button>`
        : "";
      const rowDispMap = buildModelDisplayMap(models);
      const itemsHtml = models
        .map((mid, idx) => renderQueueRow(mid, rowDispMap.get(mid), idx, models.length, "role", slot, getModelSummary(mid, modelGroups)))
        .join("");
      const addCands = eligible.filter((c) => !models.includes(c.model_id));
      const addDispMap = buildModelDisplayMap(addCands.map((c) => c.model_id));
      const addOpts = addCands
        .map((c) => `<option value="${esc(c.model_id)}">${esc(addDispMap.get(c.model_id) || stripModelPrefix(c.model_id))} · T${c.tier}</option>`)
        .join("");

      return `<div class="queue-card">
        <div class="queue-hd">
          <div class="queue-title">
            <span class="queue-slot">${esc(slot)}</span>
            <span class="queue-label">${esc(SLOT_LABELS[slot] || "")}</span>
            ${customBadge}
          </div>
          <div class="queue-hd-ctrl">
            <select aria-label="${esc(slot)} 推理档位" class="queue-effort-select" data-action="change-role-effort" data-slot="${esc(slot)}">${effOpts}</select>
            ${resetBtn}
          </div>
        </div>
        <div class="queue-body">
          <div class="dnd-list" data-reorder-list data-kind="role" data-key="${esc(slot)}">
            ${itemsHtml || `<div class="empty-note">暂无模型</div>`}
          </div>
        </div>
        <div class="queue-footer">
          <select aria-label="添加模型到 ${esc(slot)}" data-action="add-role-model" data-slot="${esc(slot)}">
            <option value="">+ 添加模型${addCands.length ? "…" : "（已满）"}</option>
            ${addOpts}
          </select>
        </div>
      </div>`;
    })
    .join("");
}

function renderEffectiveCriticsSection(rq) {
  const hasCritics = Array.isArray(rq.effective_critics);
  const fb =
    rq.standard_fallback_critic &&
    typeof rq.standard_fallback_critic === "object" &&
    !Array.isArray(rq.standard_fallback_critic)
      ? rq.standard_fallback_critic
      : null;
  if (!hasCritics && !fb) return "";

  const critics = hasCritics ? rq.effective_critics : [];
  const maxCritics = Number(((store.state && store.state.role_policy_global) || {}).max_critics || 1);
  const dispIds = critics.map((c) => c.model_id).filter(Boolean);
  if (fb && fb.model_id) dispIds.push(fb.model_id);
  const dispMap = buildModelDisplayMap(dispIds);

  const bodyHtml = critics.length
    ? `<ol class="rev-eff-list" role="list">${critics
        .map((c, idx) => {
          const mid = String(c.model_id || "");
          const label = dispMap.get(mid) || stripModelPrefix(mid || c.key);
          const instName = c.instance_display_name || c.instance_id || "";
          const tier = Number(c.capability_tier || 2);
          const isOverflow = !c.in_queue;
          const isUnmanaged = !c.managed;
          const isSnoozed = Boolean(c.quota_snoozed);
          const isSameFamilyFallback = Boolean(c.same_family_fallback);
          const isBelowTierFloor = Boolean(c.below_tier_floor);

          const badges = [];
          if (isSameFamilyFallback) badges.push(`<span class="badge b-warn rev-eff-badge">同族降级</span>`);
          if (isBelowTierFloor) badges.push(`<span class="badge b-warn rev-eff-badge">低于水位</span>`);
          if (isOverflow) badges.push(`<span class="badge b-info rev-eff-badge">补位</span>`);
          if (isUnmanaged) badges.push(`<span class="badge b-warn rev-eff-badge">未纳管</span>`);
          if (isSnoozed) badges.push(`<span class="badge b-warn rev-eff-badge">挂起</span>`);

          const clsParts = ["rev-eff-chip"];
          if (isOverflow) clsParts.push("is-overflow");
          if (isUnmanaged) clsParts.push("is-unmanaged");
          if (isSnoozed) clsParts.push("is-snoozed");
          if (isSameFamilyFallback) clsParts.push("is-fallback");

          const tipNotes = [];
          if (isSameFamilyFallback) tipNotes.push("跨家族评委不可用，降级为同家族全新上下文终验");
          if (isBelowTierFloor) tipNotes.push("评委能力水位低于当前要求下限（兜底入选）");
          if (isOverflow) tipNotes.push("队列外自动补位");
          if (isUnmanaged) tipNotes.push("未纳入 routing.toml");
          if (isSnoozed) tipNotes.push("当前配额挂起");
          const actionHint = isUnmanaged
            ? "点击前往模型目录筛选并管理"
            : "点击打开模型配置";
          const tip = [
            `${mid || c.key}${instName ? ` · ${instName}` : ""} · T${tier}`,
            tipNotes.join(" / "),
            actionHint,
          ]
            .filter(Boolean)
            .join("\n");

          const actionAttrs = isUnmanaged
            ? `data-action="open-unrouted-catalog" data-search="${esc(mid)}"`
            : `data-action="open-model-dialog" data-model="${esc(mid)}" data-target="${esc(`*:${mid}`)}" data-pane="prompt"`;

          return `<li>
            <button type="button" class="${clsParts.join(" ")}" ${actionAttrs} title="${esc(tip)}">
              <span class="rev-eff-rank">#${idx + 1}</span>
              <span class="rev-eff-name">${esc(label)}</span>
              ${badges.length ? `<span class="rev-eff-badges">${badges.join("")}</span>` : ""}
            </button>
          </li>`;
        })
        .join("")}</ol>`
    : `<div class="rev-eff-empty">暂无可用跨家族终验评委</div>`;

  let fallbackHtml = "";
  if (fb && (fb.model_id || fb.key)) {
    const fbMid = String(fb.model_id || "");
    const fbTarget = fbMid ? `*:${fbMid}` : String(fb.key || "");
    const fbLabel = dispMap.get(fbMid) || stripModelPrefix(fbMid || fb.key || "");
    const fbInstName = fb.instance_display_name || fb.instance_id || "";
    const fbTier = fb.capability_tier != null ? Number(fb.capability_tier) : null;
    const fbBelowFloor = Boolean(fb.below_tier_floor);
    const fbSnoozed = Boolean(fb.quota_snoozed);

    const fbBadges = [`<span class="badge b-warn rev-eff-badge">同族降级</span>`];
    if (fbBelowFloor) fbBadges.push(`<span class="badge b-warn rev-eff-badge">低于水位</span>`);
    if (fbSnoozed) fbBadges.push(`<span class="badge b-warn rev-eff-badge">挂起</span>`);

    const fbCls = ["rev-eff-chip", "is-fallback"];
    if (fbSnoozed) fbCls.push("is-snoozed");

    const fbTipNotes = ["常规改动在跨家族评委不可用时，使用同家族全新上下文降级兜底（高风险仍强跨家族）"];
    if (fbBelowFloor) fbTipNotes.push("评委能力水位低于当前要求下限（兜底入选）");
    if (fbSnoozed) fbTipNotes.push("当前配额挂起");
    const fbTip = [
      `${fbMid || fb.key}${fbInstName ? ` · ${fbInstName}` : ""}${fbTier != null ? ` · T${fbTier}` : ""}`,
      fbTipNotes.join(" / "),
      "点击打开模型配置",
    ]
      .filter(Boolean)
      .join("\n");

    fallbackHtml = `<div class="rev-eff-fallback-row">
      <span class="rev-eff-fallback-label">常规改动降级兜底</span>
      <button type="button" class="${fbCls.join(" ")}" data-action="open-model-dialog" data-model="${esc(fbMid)}" data-target="${esc(fbTarget)}" data-pane="prompt" title="${esc(fbTip)}">
        <span class="rev-eff-name">${esc(fbLabel)}</span>
        <span class="rev-eff-badges">${fbBadges.join("")}</span>
      </button>
    </div>`;
  }

  return `<div class="rev-effective">
    <div class="rev-eff-hd">
      <span class="rev-eff-title">实际生效评委</span>
      <span class="meta-muted">${critics.length} / ${maxCritics}</span>
    </div>
    ${bodyHtml}
    ${fallbackHtml}
  </div>`;
}

function renderReviewerQueues(modelGroups, eligible) {
  const rqs = store.state.reviewer_queues || [];
  const el = document.getElementById("reviewer-queues");
  if (!el) return;

  const hintEl = document.getElementById("reviewer-unrouted-hint");
  if (hintEl) {
    const unroutedReviewIds = new Set();
    for (const m of store.state.models || []) {
      const isRouted = (m.sources || []).includes("routing.toml") || m.role_customized;
      if (!isRouted && m.enabled && m.can_delegate && !m.hidden_in_t3 && !m.disqualified_from_review) {
        unroutedReviewIds.add(m.model_id);
      }
    }
    hintEl.innerHTML = unroutedReviewIds.size
      ? `<button type="button" class="sm unrouted-hint-btn" data-action="open-unrouted-catalog" title="查看并纳管当前已发现但未写入 routing.toml 的可终验模型">未纳管发现模型 (${unroutedReviewIds.size}) · 去目录管理 →</button>`
      : "";
  }

  el.innerHTML = rqs
    .map((rq) => {
      const fam = rq.author_family;
      const models = rq.models || [];
      const badge = rq.customized
        ? `<span class="badge b-info">手动优先</span>`
        : `<span class="badge b-neutral">默认</span>`;
      const resetBtn = rq.customized
        ? `<button type="button" class="sm ghost" data-action="reset-reviewer-queue" data-family="${esc(fam)}">重置</button>`
        : "";
      const rowDispMap = buildModelDisplayMap(models);
      const itemsHtml = models
        .map((mid, idx) => renderQueueRow(mid, rowDispMap.get(mid), idx, models.length, "reviewer", fam, getModelSummary(mid, modelGroups)))
        .join("");
      const addCands = eligible.filter(
        (c) => c.family !== String(fam || "").toLowerCase() && !c.disqualified_from_review && !models.includes(c.model_id)
      );
      const addDispMap = buildModelDisplayMap(addCands.map((c) => c.model_id));
      const addOpts = addCands
        .map((c) => `<option value="${esc(c.model_id)}">${esc(addDispMap.get(c.model_id) || stripModelPrefix(c.model_id))} · T${c.tier}</option>`)
        .join("");
      const effectiveHtml = renderEffectiveCriticsSection(rq);

      return `<div class="rev-subcard">
        <div class="rev-subhd">
          <div class="rev-subhd-title">
            <span class="mono rev-fam-name">${esc(fam.toUpperCase())}</span>
            ${badge}
          </div>
          ${resetBtn}
        </div>
        <div class="rev-subbody">
          <div class="dnd-list" data-reorder-list data-kind="reviewer" data-key="${esc(fam)}">
            ${itemsHtml || `<div class="empty-note">暂无终验模型</div>`}
          </div>
        </div>
        <div class="rev-subfooter">
          <select aria-label="添加 ${esc(fam)} 跨家族终验模型" data-action="add-reviewer-model" data-family="${esc(fam)}">
            <option value="">+ 添加终验模型${addCands.length ? "…" : "（无更多）"}</option>
            ${addOpts}
          </select>
        </div>
        ${effectiveHtml}
      </div>`;
    })
    .join("");
}

function renderGuardrails() {
  const st = store.state;
  if (!st) return;
  const t3s = st.t3_settings || {};
  const metaEl = document.getElementById("hdr-meta");
  if (metaEl) {
    metaEl.textContent =
      (t3s.exists ? `只读关联 ${t3s.path}（${t3s.instance_count} 实例）` : "使用基线配置") +
      (st.capabilities_synced_at ? ` · 能力同步 ${st.capabilities_synced_at}` : "");
  }

  const gp = st.role_policy_global || {};
  const forbid = gp.forbid_uphill_edit !== false;
  const t2RoT3 = gp.allow_t2_readonly_t3 !== false;
  const blockUnk = gp.block_unknown_caller !== false;
  const scouts = gp.allow_native_readonly_scouts !== false;
  const strictTurns = gp.strict_turn_budgets !== false;
  const tierFloor = gp.enforce_reviewer_tier_floor !== false;
  const sameFamFallback = gp.allow_same_family_fallback !== false;
  const reviewMode = String(gp.review_mode || "risk_gated");
  const maxCritics = Number(gp.max_critics || 1);
  const warmTtl = Number.isFinite(Number(gp.warm_cache_ttl_s)) ? Number(gp.warm_cache_ttl_s) : 300;
  const warmCtxCap = Number.isFinite(Number(gp.warm_ctx_cap_k)) ? Number(gp.warm_ctx_cap_k) : 0;

  const setChk = (id, val) => {
    const el = document.getElementById(id);
    if (el) el.checked = val;
  };
  const setVal = (id, val) => {
    const el = document.getElementById(id);
    if (el) el.value = String(val);
  };
  setChk("pol-forbid-uphill", forbid);
  setChk("pol-t2-readonly-t3", t2RoT3);
  setChk("pol-block-unknown", blockUnk);
  setChk("pol-native-scouts", scouts);
  setChk("pol-strict-turn-budgets", strictTurns);
  setChk("pol-reviewer-tier-floor", tierFloor);
  setChk("pol-same-family-fallback", sameFamFallback);
  setVal("pol-review-mode", reviewMode);
  setVal("pol-max-critics", maxCritics);
  setVal("pol-warm-ttl", warmTtl);
  setVal("pol-warm-ctx-cap", warmCtxCap);

  const sumEl = document.getElementById("guardrails-summary");
  if (sumEl) {
    const parts = [];
    if (forbid) parts.push("防越级");
    if (blockUnk) parts.push("拦未知主控");
    parts.push(REVIEW_MODE_LABELS[reviewMode] || reviewMode);
    parts.push(`终验 ≤ ${maxCritics} 评委`);
    if (!strictTurns) parts.push("不限轮次");
    if (warmCtxCap > 0) parts.push(`暖上限 ${warmCtxCap}K`);
    sumEl.textContent = parts.join(" · ");
  }
}

export function renderModelsTab() {
  if (!store.state) return;
  const modelGroups = buildModelGroupsById(store.state.models || []);
  const eligible = getEligibleDelegateModels(modelGroups);
  renderOrchestrators();
  renderRoleQueues(modelGroups, eligible);
  renderReviewerQueues(modelGroups, eligible);
  renderGuardrails();
}

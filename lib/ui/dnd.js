/**
 * Zero-dependency Pointer-Capture Drag-and-Drop Engine.
 * Uses [data-dnd-item] hook decoupled from visual row classes.
 */

import {
  apiPost,
  toast,
  announceLive,
  stripModelPrefix,
  instDisplayName,
} from "./api.js";

let activeDrag = null;
let dragSeq = 0;
const listPersistQueue = new Map();
let onPersistedCallback = null;

function prefersReducedMotion() {
  return Boolean(window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches);
}

function getListItems(list) {
  return Array.from(list.children).filter(
    (el) => el.hasAttribute && el.hasAttribute("data-dnd-item")
  );
}

function moveNode(list, item, ref) {
  if ("moveBefore" in Element.prototype) {
    list.moveBefore(item, ref);
  } else if (ref) {
    ref.before(item);
  } else {
    list.append(item);
  }
}

function clearDropMarker(list) {
  if (!list) return;
  delete list.dataset.drop;
  list.style.removeProperty("--drop-x");
  list.style.removeProperty("--drop-y");
  list.style.removeProperty("--drop-w");
  list.style.removeProperty("--drop-h");
}

function computeDropDestination(d) {
  const list = d.list;
  const items = getListItems(list);
  const listRect = list.getBoundingClientRect();
  const clampedClientY = Math.max(listRect.top, Math.min(listRect.bottom, d.lastY));
  const pointerInList = (clampedClientY - listRect.top) - list.clientTop + list.scrollTop;

  let ref = null;
  for (const sibling of items) {
    if (sibling === d.item) continue;
    const midY = sibling.offsetTop + sibling.offsetHeight / 2;
    if (pointerInList < midY) {
      ref = sibling;
      break;
    }
  }
  const isNoOp = ref === d.origNext;
  return { ref, isNoOp, items };
}

function updateDropMarker(d) {
  const { ref, isNoOp, items } = computeDropDestination(d);
  d.dropRef = ref;
  d.isNoOp = isNoOp;
  if (isNoOp || items.length < 2) {
    clearDropMarker(d.list);
    return;
  }

  const siblings = items.filter((el) => el !== d.item);
  if (!siblings.length) {
    clearDropMarker(d.list);
    return;
  }

  let y = 0;
  const refBox = d.list.getBoundingClientRect();
  if (ref === null) {
    y = siblings[siblings.length - 1].getBoundingClientRect().bottom + 3;
  } else {
    const refIdx = siblings.indexOf(ref);
    if (refIdx <= 0) {
      y = ref.getBoundingClientRect().top - 3;
    } else {
      const prevRect = siblings[refIdx - 1].getBoundingClientRect();
      const nextRect = ref.getBoundingClientRect();
      y = (prevRect.bottom + nextRect.top) / 2;
    }
  }
  d.list.dataset.drop = "1";
  d.list.style.setProperty("--drop-x", `${refBox.left}px`);
  d.list.style.setProperty("--drop-y", `${y}px`);
  d.list.style.setProperty("--drop-w", `${refBox.width}px`);
  d.list.style.setProperty("--drop-h", "2px");
}

function runFlipAnimations(items, beforeRects, scrollDeltaY, liftedItem, seq) {
  const reduced = prefersReducedMotion();
  const promises = [];
  for (const el of items) {
    const oldR = beforeRects.get(el);
    if (!oldR) continue;
    el.getAnimations().forEach((a) => a.finish());
    const newR = el.getBoundingClientRect();
    const dx = oldR.left - newR.left;
    const dy = oldR.top - newR.top - scrollDeltaY;
    if (reduced || (Math.abs(dx) < 0.5 && Math.abs(dy) < 0.5)) {
      if (el === liftedItem && Number(el.dataset.dragSeq || 0) === seq) {
        el.classList.remove("is-lifted");
      }
      continue;
    }
    const anim = el.animate(
      [{ translate: `${dx}px ${dy}px` }, { translate: "0px 0px" }],
      { duration: 180, easing: "cubic-bezier(0.22, 1, 0.36, 1)" }
    );
    promises.push(
      anim.finished.catch(() => {}).finally(() => {
        if (el === liftedItem && Number(el.dataset.dragSeq || 0) === seq) {
          el.classList.remove("is-lifted");
        }
      })
    );
  }
  if (liftedItem && !promises.length && Number(liftedItem.dataset.dragSeq || 0) === seq) {
    liftedItem.classList.remove("is-lifted");
  }
  return Promise.all(promises);
}

function syncListRowControls(list) {
  const kind = list.dataset.kind;
  const items = getListItems(list);
  const last = items.length - 1;
  items.forEach((el, idx) => {
    const up = el.querySelector('button[data-move="-1"]');
    const dn = el.querySelector('button[data-move="1"]');
    if (up) up.disabled = idx === 0;
    if (dn) dn.disabled = idx === last;
    const pill = el.querySelector(".rank-pill");
    if (pill) {
      pill.textContent = `#${idx + 1}`;
      if (kind === "instance") {
        pill.className = `rank-pill ${idx === 0 ? "rank-1" : "rank-other"}`;
      } else {
        pill.className = `rank-pill ${idx === 0 ? "rank-1" : idx === 1 ? "rank-2" : "rank-other"}`;
      }
    }
  });
}

function hasPendingListPersists() {
  for (const entry of listPersistQueue.values()) {
    if (entry.running || entry.pending) return true;
  }
  return false;
}

async function persistListOrder(list, animPromise, focusRestore) {
  const kind = list.dataset.kind;
  const key = list.dataset.key || "";
  const orderedIds = getListItems(list).map((el) => el.dataset.id).filter(Boolean);
  if (!orderedIds.length) return;
  syncListRowControls(list);

  const listKey = `${kind}:${key}`;
  let entry = listPersistQueue.get(listKey);
  if (!entry) {
    entry = { running: false, seq: 0, pending: null };
    listPersistQueue.set(listKey, entry);
  }
  const mySeq = ++entry.seq;
  entry.pending = { orderedIds, animPromise, focusRestore, seq: mySeq };
  if (entry.running) return;

  entry.running = true;
  let lastFocus = null;
  let lastSeq = mySeq;
  try {
    while (entry.pending) {
      const job = entry.pending;
      entry.pending = null;
      lastFocus = job.focusRestore;
      lastSeq = job.seq;
      let reqPromise;
      if (kind === "role") {
        reqPromise = apiPost("/api/role-priorities", { slot: key, models: job.orderedIds }).then(() => {
          toast(`${key} 优先级已更新：首选 ${stripModelPrefix(job.orderedIds[0])}`);
        });
      } else if (kind === "reviewer") {
        reqPromise = apiPost("/api/reviewer-priorities", { author_family: key, models: job.orderedIds }).then(() => {
          toast(`${key.toUpperCase()} 终验优先级已更新：首选 ${stripModelPrefix(job.orderedIds[0])}`);
        });
      } else if (kind === "instance") {
        reqPromise = apiPost("/api/instance-priorities", { instance_ids: job.orderedIds }).then(() => {
          toast(`供应商优先级已更新：首选 ${instDisplayName(job.orderedIds[0])}`);
        });
      } else if (kind === "model-provider") {
        reqPromise = apiPost("/api/model-provider-priorities", { model_id: key, instance_ids: job.orderedIds }).then(() => {
          toast(`${stripModelPrefix(key)} 供应商优先级已更新：首选 ${instDisplayName(job.orderedIds[0])}`);
        });
      } else {
        return;
      }
      try {
        await Promise.all([reqPromise, job.animPromise]);
      } catch (e) {
        toast(`保存优先级失败: ${e.message}`);
      }
    }
  } finally {
    entry.running = false;
  }

  if (entry.pending || entry.seq !== lastSeq || activeDrag || hasPendingListPersists()) return;
  if (onPersistedCallback) await onPersistedCallback();
  if (entry.seq !== lastSeq || activeDrag) return;
  if (lastFocus) {
    const sel = `[data-reorder-list][data-kind="${CSS.escape(kind)}"]${key ? `[data-key="${CSS.escape(key)}"]` : ""}`;
    const newList = document.querySelector(sel);
    if (newList) {
      const newItem = Array.from(newList.children).find((el) => el.dataset && el.dataset.id === lastFocus.id);
      if (newItem) {
        let targetBtn = null;
        if (lastFocus.type === "handle") {
          targetBtn = newItem.querySelector(".drag-handle");
        } else {
          const sameBtn = newItem.querySelector(`button[data-move="${lastFocus.delta}"]`);
          const altBtn = newItem.querySelector(`button[data-move="${-lastFocus.delta}"]`);
          targetBtn = sameBtn && !sameBtn.disabled ? sameBtn : altBtn;
        }
        if (targetBtn && !targetBtn.disabled) targetBtn.focus({ preventScroll: true });
      }
    }
  }
}

function cleanupActiveDrag(d) {
  if (!d) return;
  if (d.rafId) cancelAnimationFrame(d.rafId);
  document.removeEventListener("pointermove", onDragPointerMove);
  document.removeEventListener("pointerup", onDragPointerUp);
  document.removeEventListener("pointercancel", onDragPointerCancel);
  document.removeEventListener("keydown", onDragKeyDown, true);
  d.handle.removeEventListener("lostpointercapture", onDragLostCapture);
  document.documentElement.classList.remove("is-dragging");
  clearDropMarker(d.list);
  try {
    if (d.handle.hasPointerCapture(d.pointerId)) d.handle.releasePointerCapture(d.pointerId);
  } catch (_) {
    // Ignore release errors when pointer capture already ended.
  }
  if (activeDrag === d) activeDrag = null;
}

function cancelActiveDrag(d) {
  if (!d) return;
  const fromRect = d.item.getBoundingClientRect();
  const label = d.item.dataset.label || d.item.dataset.id || "";
  cleanupActiveDrag(d);
  d.item.style.translate = "";
  d.item.scrollIntoView({ block: "nearest", inline: "nearest" });
  runFlipAnimations([d.item], new Map([[d.item, fromRect]]), 0, d.item, d.seq);
  announceLive(`已取消调整 ${label} 优先级`);
}

function updateDraggedVisual(d) {
  const dy = (d.lastY - d.startY) + (d.list.scrollTop - d.startScrollTop) + (window.scrollY - d.startWinY);
  d.item.style.translate = `0px ${dy}px`;
  updateDropMarker(d);
}

function startAutoScrollLoop(d) {
  let lastTs = performance.now();
  const step = (ts) => {
    if (activeDrag !== d) return;
    const dt = Math.min(0.05, Math.max(0.001, (ts - lastTs) / 1000));
    lastTs = ts;
    const edge = Math.min(d.itemHeight, window.innerHeight / 3);
    let vy = 0;
    if (d.lastY < edge) vy = -Math.min(640, (edge - d.lastY) * 8);
    else if (d.lastY > window.innerHeight - edge) vy = Math.min(640, (d.lastY - (window.innerHeight - edge)) * 8);
    if (vy !== 0) {
      const prevY = window.scrollY;
      window.scrollBy(0, vy * dt);
      if (window.scrollY !== prevY) updateDraggedVisual(d);
    }
    d.rafId = requestAnimationFrame(step);
  };
  d.rafId = requestAnimationFrame(step);
}

function onDragPointerMove(e) {
  const d = activeDrag;
  if (!d || e.pointerId !== d.pointerId) return;
  d.lastY = e.clientY;
  updateDraggedVisual(d);
}

function onDragPointerUp(e) {
  const d = activeDrag;
  if (!d || e.pointerId !== d.pointerId) return;
  const { list, item, dropRef: ref, isNoOp, seq } = d;
  const label = item.dataset.label || item.dataset.id || "";
  const beforeRects = new Map(getListItems(list).map((el) => [el, el.getBoundingClientRect()]));
  const winYBefore = window.scrollY;
  cleanupActiveDrag(d);
  item.style.translate = "";

  if (isNoOp) {
    runFlipAnimations([item], beforeRects, 0, item, seq);
    return;
  }
  moveNode(list, item, ref);
  item.scrollIntoView({ block: "nearest", inline: "nearest" });
  const newIndex = getListItems(list).indexOf(item);
  const animP = runFlipAnimations(getListItems(list), beforeRects, window.scrollY - winYBefore, item, seq);
  announceLive(`已将 ${label} 移至第 ${newIndex + 1} 位`);
  persistListOrder(list, animP, { type: "handle", id: item.dataset.id });
}

function onDragPointerCancel(e) {
  if (activeDrag && e.pointerId === activeDrag.pointerId) cancelActiveDrag(activeDrag);
}

function onDragLostCapture(e) {
  if (activeDrag && e.pointerId === activeDrag.pointerId) cancelActiveDrag(activeDrag);
}

function onDragKeyDown(e) {
  if (activeDrag && e.key === "Escape") {
    e.preventDefault();
    e.stopPropagation();
    cancelActiveDrag(activeDrag);
  }
}

export function reorderItemByDelta(list, item, delta, focusRestore) {
  const items = getListItems(list);
  const idx = items.indexOf(item);
  const nextIdx = idx + delta;
  if (idx < 0 || nextIdx < 0 || nextIdx >= items.length) return;

  const beforeRects = new Map(items.map((el) => [el, el.getBoundingClientRect()]));
  const winYBefore = window.scrollY;
  const ref = delta < 0 ? items[nextIdx] : items[nextIdx + 1] || null;
  moveNode(list, item, ref);
  item.scrollIntoView({ block: "nearest", inline: "nearest" });
  const seq = ++dragSeq;
  item.dataset.dragSeq = String(seq);
  const animP = runFlipAnimations(getListItems(list), beforeRects, window.scrollY - winYBefore, null, seq);
  announceLive(`已将 ${item.dataset.label || item.dataset.id} 移至第 ${nextIdx + 1} 位`);
  persistListOrder(list, animP, focusRestore);
}

export function moveListItemBtn(btn, delta) {
  const item = btn && btn.closest("[data-dnd-item]");
  const list = btn && btn.closest("[data-reorder-list]");
  if (!item || !list) return;
  reorderItemByDelta(list, item, delta, { type: "btn", id: item.dataset.id, delta });
}

export function isDragging() {
  return Boolean(activeDrag);
}

export function initReorderEngine({ onPersisted } = {}) {
  onPersistedCallback = onPersisted || null;

  document.addEventListener("pointerdown", (e) => {
    if (e.button !== 0 || activeDrag) return;
    const handle = e.target.closest(".drag-handle");
    if (!handle) return;
    const item = handle.closest("[data-dnd-item]");
    const list = handle.closest("[data-reorder-list]");
    if (!item || !list || getListItems(list).length < 2) return;

    e.preventDefault();
    item.getAnimations().forEach((a) => a.finish());
    const seq = ++dragSeq;
    item.dataset.dragSeq = String(seq);
    try {
      handle.setPointerCapture(e.pointerId);
    } catch (_) {
      // Ignore if pointer capture is unsupported.
    }

    activeDrag = {
      pointerId: e.pointerId,
      handle,
      item,
      list,
      seq,
      startY: e.clientY,
      lastY: e.clientY,
      startScrollTop: list.scrollTop,
      startWinY: window.scrollY,
      origNext: item.nextElementSibling,
      dropRef: item.nextElementSibling,
      isNoOp: true,
      itemHeight: item.offsetHeight || 40,
      rafId: 0,
    };
    document.documentElement.classList.add("is-dragging");
    item.classList.add("is-lifted");
    document.addEventListener("pointermove", onDragPointerMove);
    document.addEventListener("pointerup", onDragPointerUp);
    document.addEventListener("pointercancel", onDragPointerCancel);
    document.addEventListener("keydown", onDragKeyDown, true);
    handle.addEventListener("lostpointercapture", onDragLostCapture);
    startAutoScrollLoop(activeDrag);
  });

  document.addEventListener("keydown", (e) => {
    if (activeDrag) return;
    if (!e.altKey || (e.key !== "ArrowUp" && e.key !== "ArrowDown")) return;
    const handle = document.activeElement && document.activeElement.closest(".drag-handle");
    if (!handle) return;
    const item = handle.closest("[data-dnd-item]");
    const list = handle.closest("[data-reorder-list]");
    if (!item || !list) return;
    e.preventDefault();
    reorderItemByDelta(list, item, e.key === "ArrowUp" ? -1 : 1, { type: "handle", id: item.dataset.id });
  });
}

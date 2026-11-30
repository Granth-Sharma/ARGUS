(() => {
  "use strict";

  const SVG_NS = "http://www.w3.org/2000/svg";

  const state = {
    token: "",
    sessionId: "",
    sessionCode: "",
    actorDisplay: "",
    activeView: "incidents",
    incidentsLayout: "split",
    selectedRunId: "",
    selectedIncidentId: null,
    selectedTimelineEventId: null,
    openDetails: { why: false, evidence: false },
    lastDetailSig: "",
    pollTimer: null,
    pollInFlight: false,
    pollGen: 0,
    runs: [],
    incidentIds: [],
    seenIncidentIds: new Set(),
    newIncidentIds: new Set(),
    eventsRows: [],
    selectedHistBin: null,
    selectedFileId: null,
    previewFileId: null,
    previewData: null,
    lastFilesSig: "",
    seenModifiedFiles: new Set(),
    verifiedFiles: {},
    verifyResults: {},
    addFileContent: "",
    addFileNotice: "",
    openAuditIds: new Set(),
    lastAuditSig: "",
    activityScope: "all",
    activityPaused: false,
    activityCursorSeq: 0,
    activityItems: [],
    activityBySeq: new Map(),
    activityLastUpdated: ""
  };

  const $ = (id) => document.getElementById(id);

  function svgEl(tag, attrs = {}) {
    const el = document.createElementNS(SVG_NS, tag);
    for (const [k, v] of Object.entries(attrs)) {
      if (v !== undefined && v !== null) el.setAttribute(k, String(v));
    }
    return el;
  }

  function fmtUtc(ms) {
    if (ms === null || ms === undefined || ms === "") return "-";
    const d = new Date(Number(ms));
    if (Number.isNaN(d.getTime())) return String(ms);
    return d.toISOString().replace(".000Z", "Z");
  }

  function fmtElapsed(ms) {
    const s = Math.round(ms / 1000);
    if (s < 60) return `+${s}s`;
    const m = Math.floor(s / 60);
    const rem = s % 60;
    if (m < 60) return rem === 0 ? `+${m}m` : `+${m}m ${rem}s`;
    const h = Math.floor(m / 60);
    const remM = m % 60;
    return remM === 0 ? `+${h}h` : `+${h}h ${remM}m`;
  }

  function numWord(n, capitalize = false) {
    const words = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"];
    const w = n >= 0 && n <= 10 ? words[n] : String(n);
    if (!capitalize) return w;
    return w.charAt(0).toUpperCase() + w.slice(1);
  }

  function showGlobalError(msg) {
    const el = $("global-banner");
    if (!msg) {
      el.classList.add("hidden");
      el.textContent = "";
    } else {
      el.textContent = msg;
      el.classList.remove("hidden");
    }
  }

  async function apiFetch(path, opts = {}) {
    const headers = Object.assign({}, opts.headers || {}, {
      "X-Argus-Token": state.token
    });
    if (state.sessionId) {
      headers["X-Argus-Session"] = state.sessionId;
    }
    if (opts.method === "POST") {
      headers["Content-Type"] = "application/json";
    }
    const res = await fetch(`/api${path}`, {
      method: opts.method || "GET",
      headers,
      body: opts.body ? JSON.stringify(opts.body) : undefined
    });
    const payload = await res.json().catch(() => ({ error: `HTTP ${res.status}` }));
    if (!res.ok) {
      throw new Error(payload.error || `Request failed (${res.status})`);
    }
    return payload.data;
  }

  function sevBadge(sev) {
    const span = document.createElement("span");
    span.className = `badge sev-${sev || "low"}`;
    span.textContent = (sev || "low").toUpperCase();
    return span;
  }

  function provBadge(mode, provenance) {
    const span = document.createElement("span");
    const isReplay = mode === "replay" || provenance === "replay";
    const isDecoy = provenance === "decoy";
    span.className = "tag-prov " + (isReplay ? "prov-replay" : isDecoy ? "prov-decoy" : "prov-live");
    if (isReplay) span.textContent = "REPLAY";
    else if (isDecoy) span.textContent = "LIVE · DECOY";
    else span.textContent = "LIVE";
    return span;
  }

  function getRunLabel(runId) {
    if (!runId) return "All runs";
    const found = state.runs.find((r) => r.run_id === runId);
    return found ? `${found.label} (${found.mode})` : runId;
  }

  function renderSensors(health) {
    const sensors = health.sensors || [];
    const btn = $("sensor-summary-btn");
    const dot = $("sensor-summary-dot");
    const txt = $("sensor-summary-text");
    const popList = $("sensor-popover-list");

    popList.textContent = "";
    const degraded = [];
    let okCount = 0;

    for (const s of sensors) {
      const isOk = s.status === "active" || s.status === "healthy_idle";
      const isCrit = s.status === "unavailable";
      if (isOk) okCount++;
      else degraded.push(s);

      const row = document.createElement("div");
      row.className = "sensor-pop-row";
      const left = document.createElement("div");
      left.className = "ctx-item";
      const d = document.createElement("span");
      d.className = "dot " + (isOk ? "dot-ok" : isCrit ? "dot-crit" : "dot-warn");
      const name = document.createElement("span");
      name.className = "mono";
      name.textContent = s.sensor;
      left.append(d, name);

      const right = document.createElement("span");
      right.className = "mono muted-sm";
      right.textContent = s.status;
      row.title = s.detail || "";
      row.append(left, right);
      popList.appendChild(row);
    }

    btn.classList.remove("sensor-warn", "sensor-crit");
    dot.className = "dot";

    if (sensors.length === 0) {
      dot.classList.add("dot-muted");
      txt.textContent = "Sensors: unknown";
    } else if (degraded.length === 0) {
      dot.classList.add("dot-ok");
      txt.textContent = "Sensors OK";
    } else {
      const hasCrit = degraded.some((s) => s.status === "unavailable");
      dot.classList.add(hasCrit ? "dot-crit" : "dot-warn");
      btn.classList.add(hasCrit ? "sensor-crit" : "sensor-warn");
      const first = degraded[0];
      const extra = degraded.length > 1 ? ` (+${degraded.length - 1})` : "";
      txt.textContent = `${okCount} OK · ${first.sensor}: ${first.status}${extra}`;
    }

    $("auto-mode-toggle").checked = Boolean(health.auto_containment);

    const repSel = $("replay-fixture-select");
    if (repSel.options.length === 0 && Array.isArray(health.fixtures)) {
      for (const f of health.fixtures) {
        const opt = document.createElement("option");
        opt.value = f;
        opt.textContent = f;
        repSel.appendChild(opt);
      }
    }
  }

  function renderRuns(runs) {
    state.runs = runs || [];
    const sel = $("global-run-select");
    const prev = state.selectedRunId;
    sel.textContent = "";
    const allOpt = document.createElement("option");
    allOpt.value = "";
    allOpt.textContent = "All runs";
    sel.appendChild(allOpt);
    for (const r of state.runs) {
      const opt = document.createElement("option");
      opt.value = r.run_id;
      opt.textContent = `${r.label} (${r.mode})`;
      sel.appendChild(opt);
    }
    sel.value = prev;
  }

  function genHeadline(inc, evts = [], breakdown = {}) {
    if (inc.category === "file") {
      const fname = inc.file_id || "Managed file";
      return `${fname} changed outside trusted baseline on ${inc.host || "host"}.`;
    }

    const fails = evts.filter((e) => e.event_type === "auth_failure");
    const successes = evts.filter((e) => e.event_type === "auth_success");
    const decoys = evts.filter((e) => e.event_type === "decoy_connection" || e.sensor === "decoy");

    const failCount = fails.length > 0 ? fails.length : Number(breakdown.fail_count || 0);
    const userSet = new Set(fails.map((e) => e.username).filter(Boolean));
    const distinctUsers = userSet.size > 0 ? userSet.size : Number(breakdown.distinct_users || 0);
    const hasSuccess = successes.length > 0 || Boolean(breakdown.success_after_fail);
    const hasDecoy = decoys.length > 0 || Boolean(breakdown.decoy_contact);
    const successUsers = [...new Set(successes.map((e) => e.username).filter(Boolean))];

    if (failCount === 0 && hasDecoy) {
      return `SSH honeypot contact observed from ${inc.source_ip || "unknown IP"}.`;
    }

    if (failCount > 0) {
      const parts = [];
      if (distinctUsers > 1) {
        parts.push(`${numWord(failCount, true)} failed ${failCount === 1 ? "login" : "logins"} across ${numWord(distinctUsers)} accounts`);
      } else if (distinctUsers === 1) {
        const onlyUser = [...userSet][0] || "one account";
        parts.push(`${numWord(failCount, true)} failed ${failCount === 1 ? "login" : "logins"} targeting ${onlyUser}`);
      } else {
        parts.push(`${numWord(failCount, true)} failed ${failCount === 1 ? "login" : "logins"}`);
      }

      if (hasSuccess && hasDecoy) {
        const who = successUsers.length > 0 ? ` as ${successUsers.join(", ")}` : "";
        return `${parts[0]}, a successful login${who}, and an SSH honeypot contact.`;
      }
      if (hasSuccess) {
        const who = successUsers.length > 0 ? ` as ${successUsers.join(", ")}` : "";
        return `${parts[0]}, then a successful login${who}.`;
      }
      if (hasDecoy) {
        return `${parts[0]} and an SSH honeypot contact.`;
      }
      return `${parts[0]}.`;
    }

    return inc.title || "Security incident detected";
  }

  function createScoreBar(label, value, kind) {
    const val = Math.max(0, Math.min(100, Number(value || 0)));
    const wrap = document.createElement("div");
    wrap.className = "score-bar-item";

    const head = document.createElement("div");
    head.className = "score-bar-head";
    const lbl = document.createElement("span");
    lbl.className = "score-bar-label";
    lbl.textContent = label;
    const num = document.createElement("span");
    num.className = "score-bar-val tabular";
    num.textContent = `${val} / 100`;
    head.append(lbl, num);

    const svg = svgEl("svg", {
      class: "score-bar-svg",
      viewBox: "0 0 100 8",
      preserveAspectRatio: "none",
      role: "img",
      "aria-label": `${label} ${val} out of 100`
    });
    svg.appendChild(svgEl("rect", { x: 0, y: 0, width: 100, height: 8, fill: "#262a2e" }));

    let fill = "#5b8def";
    if (kind === "risk") {
      if (val >= 80) fill = "#ef4444";
      else if (val >= 55) fill = "#f59e0b";
      else fill = "#5b8def";
    } else {
      fill = "#7c98c9";
    }
    if (val > 0) {
      svg.appendChild(svgEl("rect", { x: 0, y: 0, width: val, height: 8, fill }));
    }

    wrap.append(head, svg);
    return wrap;
  }

  function renderTimeline(inc, evts) {
    const card = document.createElement("div");
    card.className = "timeline-card";

    const head = document.createElement("div");
    head.className = "timeline-head";

    const sorted = [...evts].sort((a, b) => Number(a.event_utc_ms) - Number(b.event_utc_ms));
    const minMs = sorted.length > 0 ? Number(sorted[0].event_utc_ms) : Number(inc.first_seen_ms || 0);
    const maxMs = sorted.length > 0 ? Number(sorted[sorted.length - 1].event_utc_ms) : minMs;
    const rawSpan = Math.max(1000, maxMs - minMs);

    const titleWrap = document.createElement("div");
    const tTitle = document.createElement("span");
    tTitle.className = "timeline-title";
    tTitle.textContent = "Incident Timeline ";
    const tStart = document.createElement("span");
    tStart.className = "mono muted-sm";
    tStart.textContent = `· UTC start ${fmtUtc(minMs)}`;
    titleWrap.append(tTitle, tStart);

    const legend = document.createElement("div");
    legend.className = "timeline-legend";
    const legendItems = [
      ["×", "Failure", "legend-fail"],
      ["✓", "Success", "legend-ok"],
      ["◆", "SSH Honeypot", "legend-decoy"]
    ];
    for (const [sym, lbl, cls] of legendItems) {
      const li = document.createElement("span");
      li.className = "legend-item";
      const s = document.createElement("span");
      s.className = `mono ${cls}`;
      s.textContent = sym;
      const t = document.createElement("span");
      t.textContent = lbl;
      li.append(s, t);
      legend.appendChild(li);
    }
    head.append(titleWrap, legend);
    card.appendChild(head);

    if (sorted.length === 0) {
      const empty = document.createElement("div");
      empty.className = "muted-sm";
      empty.textContent = "No linked events to plot for this incident.";
      card.appendChild(empty);
      return card;
    }

    // Build swimlanes: one per username, plus SSH Honeypot lane if decoy exists
    const lanes = [];
    const laneIndex = new Map();

    for (const e of sorted) {
      const isDecoy = e.event_type === "decoy_connection" || e.sensor === "decoy";
      if (!isDecoy && e.username) {
        const key = `user:${e.username}`;
        if (!laneIndex.has(key)) {
          laneIndex.set(key, lanes.length);
          lanes.push({ key, label: e.username, isDecoy: false });
        }
      } else if (!isDecoy && e.file_id) {
        const key = `file:${e.file_id}`;
        if (!laneIndex.has(key)) {
          laneIndex.set(key, lanes.length);
          lanes.push({ key, label: e.file_id, isDecoy: false });
        }
      }
    }

    const hasServiceOther = sorted.some(
      (e) => e.event_type !== "decoy_connection" && e.sensor !== "decoy" && !e.username && !e.file_id
    );
    if (hasServiceOther) {
      laneIndex.set("other:host", lanes.length);
      lanes.push({ key: "other:host", label: "host / service", isDecoy: false });
    }

    const hasDecoy = sorted.some((e) => e.event_type === "decoy_connection" || e.sensor === "decoy");
    if (hasDecoy) {
      laneIndex.set("decoy", lanes.length);
      lanes.push({ key: "decoy", label: "SSH Honeypot", isDecoy: true });
    }

    if (lanes.length === 0) {
      laneIndex.set("default", 0);
      lanes.push({ key: "default", label: "events", isDecoy: false });
    }

    const svgW = 820;
    const labelW = 138;
    const plotX = labelW + 14;
    const plotW = svgW - plotX - 36;
    const topPad = 10;
    const laneH = 38;
    const axisH = 30;
    const svgH = topPad + lanes.length * laneH + axisH;

    const wrap = document.createElement("div");
    wrap.className = "timeline-svg-wrap";
    const svg = svgEl("svg", {
      class: "timeline-svg",
      viewBox: `0 0 ${svgW} ${svgH}`,
      role: "group",
      "aria-label": "Incident event timeline"
    });

    // Draw lane backgrounds and labels
    lanes.forEach((lane, i) => {
      const y = topPad + i * laneH;
      svg.appendChild(svgEl("rect", {
        x: 0,
        y,
        width: svgW,
        height: laneH,
        class: lane.isDecoy ? "tl-lane-decoy" : (i % 2 === 0 ? "tl-lane-bg" : "tl-lane-bg-alt")
      }));
      svg.appendChild(svgEl("line", {
        x1: 0,
        y1: y + laneH,
        x2: svgW,
        y2: y + laneH,
        class: "tl-grid-line"
      }));
      const lbl = svgEl("text", {
        x: labelW - 8,
        y: y + laneH / 2 + 4,
        "text-anchor": "end",
        class: lane.isDecoy ? "tl-lane-label-decoy" : "tl-lane-label"
      });
      lbl.textContent = lane.label;
      svg.appendChild(lbl);
    });

    // Vertical grid ticks & elapsed time axis
    const axisY = topPad + lanes.length * laneH;
    svg.appendChild(svgEl("line", {
      x1: plotX,
      y1: axisY,
      x2: plotX + plotW,
      y2: axisY,
      class: "tl-axis-line"
    }));

    const tickCount = 5;
    for (let t = 0; t <= tickCount; t++) {
      const frac = t / tickCount;
      const tx = plotX + frac * plotW;
      const elapsed = frac * rawSpan;
      svg.appendChild(svgEl("line", {
        x1: tx,
        y1: topPad,
        x2: tx,
        y2: axisY + 4,
        class: "tl-grid-line"
      }));
      const txt = svgEl("text", {
        x: tx,
        y: axisY + 18,
        "text-anchor": t === 0 ? "start" : t === tickCount ? "end" : "middle",
        class: "tl-axis-text"
      });
      txt.textContent = fmtElapsed(elapsed);
      svg.appendChild(txt);
    }

    // Inspector strip below SVG
    const inspector = document.createElement("div");
    inspector.className = "tl-inspector";

    function updateInspector(ev) {
      inspector.textContent = "";
      if (!ev) {
        const hint = document.createElement("div");
        hint.className = "muted-sm";
        hint.textContent = "Click or press Enter on any timeline marker to inspect its timestamp, source, and redacted evidence.";
        inspector.appendChild(hint);
        return;
      }
      const meta = document.createElement("div");
      meta.className = "tl-inspector-meta";

      const ts = document.createElement("span");
      ts.className = "mono";
      ts.textContent = `${fmtUtc(ev.event_utc_ms)} (${fmtElapsed(Number(ev.event_utc_ms) - minMs)})`;

      const prov = provBadge(ev.mode, ev.provenance);

      const typeEl = document.createElement("span");
      typeEl.className = "mono";
      typeEl.textContent = ev.event_type;

      const srcEl = document.createElement("span");
      srcEl.className = "muted-sm";
      srcEl.textContent = `sensor: ${ev.sensor} · ip: ${ev.source_ip || "-"}${ev.username ? ` · user: ${ev.username}` : ""}`;

      meta.append(ts, prov, typeEl, srcEl);

      const ex = document.createElement("div");
      ex.className = "tl-inspector-excerpt";
      ex.textContent = ev.evidence_excerpt || "-";

      inspector.append(meta, ex);
    }

    // Plot markers, handling simultaneous collisions per lane
    const placedByLane = new Map();
    const markerEls = [];

    sorted.forEach((ev, idx) => {
      const isDecoy = ev.event_type === "decoy_connection" || ev.sensor === "decoy";
      let lKey = "default";
      if (isDecoy) lKey = "decoy";
      else if (ev.username) lKey = `user:${ev.username}`;
      else if (ev.file_id) lKey = `file:${ev.file_id}`;
      else if (laneIndex.has("other:host")) lKey = "other:host";

      const lIdx = laneIndex.get(lKey) ?? 0;
      const baseX = plotX + ((Number(ev.event_utc_ms) - minMs) / rawSpan) * plotW;
      const baseY = topPad + lIdx * laneH + laneH / 2;

      const prevList = placedByLane.get(lIdx) || [];
      let cx = baseX;
      let cy = baseY;
      const collisions = prevList.filter((px) => Math.abs(px - baseX) < 15).length;
      if (collisions > 0) {
        cy += (collisions % 2 === 1 ? -7 : 7);
        cx += Math.min(12, collisions * 4);
      }
      prevList.push(cx);
      placedByLane.set(lIdx, prevList);

      const isSelected = state.selectedTimelineEventId === ev.event_id;
      const g = svgEl("g", {
        class: "tl-marker" + (isSelected ? " active" : ""),
        tabindex: "0",
        role: "button",
        "data-event-id": ev.event_id,
        "aria-label": `${ev.event_type} ${ev.username || ev.sensor} at ${fmtElapsed(Number(ev.event_utc_ms) - minMs)}`
      });

      g.appendChild(svgEl("circle", {
        cx,
        cy,
        r: 12,
        class: "tl-marker-ring"
      }));

      // Invisible larger hit target for easy clicking
      g.appendChild(svgEl("circle", {
        cx,
        cy,
        r: 14,
        fill: "transparent"
      }));

      const isGenerated = ev.provenance === "replay";

      if (ev.event_type === "auth_success") {
        g.appendChild(svgEl("circle", {
          cx,
          cy,
          r: 8,
          fill: "#166534",
          stroke: "#4ade80",
          "stroke-width": 2,
          "stroke-dasharray": isGenerated ? "3 2" : null
        }));
        g.appendChild(svgEl("path", {
          d: `M${cx - 3.5} ${cy} L${cx - 1} ${cy + 2.8} L${cx + 4} ${cy - 3}`,
          fill: "none",
          stroke: "#f5f2ed",
          "stroke-width": 2,
          "stroke-linecap": "round",
          "stroke-linejoin": "round"
        }));
        const lblX = cx > plotX + plotW - 95 ? cx - 12 : cx + 12;
        const anchor = cx > plotX + plotW - 95 ? "end" : "start";
        const lbl = svgEl("text", {
          x: lblX,
          y: cy + 4,
          "text-anchor": anchor,
          class: "tl-direct-label"
        });
        lbl.textContent = `${ev.username || "login"} ✓`;
        g.appendChild(lbl);
      } else if (isDecoy) {
        const dPath = `M${cx} ${cy - 7} L${cx + 7} ${cy} L${cx} ${cy + 7} L${cx - 7} ${cy} Z`;
        g.appendChild(svgEl("path", {
          d: dPath,
          fill: isGenerated ? "#262a2e" : "#f59e0b",
          stroke: "#f59e0b",
          "stroke-width": 2
        }));
        const lblX = cx > plotX + plotW - 95 ? cx - 11 : cx + 11;
        const anchor = cx > plotX + plotW - 95 ? "end" : "start";
        const lbl = svgEl("text", {
          x: lblX,
          y: cy + 4,
          "text-anchor": anchor,
          class: "tl-decoy-label"
        });
        lbl.textContent = isGenerated ? "Honeypot (replay)" : "Honeypot (observed)";
        g.appendChild(lbl);
      } else if (ev.event_type === "auth_failure") {
        g.appendChild(svgEl("circle", {
          cx,
          cy,
          r: 7,
          fill: "#1e2124",
          stroke: isGenerated ? "#d97706" : "#ef4444",
          "stroke-width": 1.5,
          "stroke-dasharray": isGenerated ? "2 2" : null
        }));
        g.appendChild(svgEl("path", {
          d: `M${cx - 3.2} ${cy - 3.2} L${cx + 3.2} ${cy + 3.2} M${cx + 3.2} ${cy - 3.2} L${cx - 3.2} ${cy + 3.2}`,
          stroke: "#f59e0b",
          "stroke-width": 2,
          "stroke-linecap": "round"
        }));
      } else if (ev.event_type === "file_modified" || ev.event_type === "file_deleted") {
        g.appendChild(svgEl("path", {
          d: `M${cx} ${cy - 7} L${cx + 7} ${cy + 6} L${cx - 7} ${cy + 6} Z`,
          fill: "#f59e0b"
        }));
      } else {
        g.appendChild(svgEl("circle", {
          cx,
          cy,
          r: 4.5,
          fill: "#88847e"
        }));
      }

      const selectThis = () => {
        state.selectedTimelineEventId = ev.event_id;
        for (const m of markerEls) {
          m.classList.toggle("active", m.getAttribute("data-event-id") === ev.event_id);
        }
        updateInspector(ev);
      };

      g.addEventListener("click", selectThis);
      g.addEventListener("keydown", (e) => {
        if (e.key === "Enter" || e.key === " ") {
          e.preventDefault();
          selectThis();
        } else if (e.key === "ArrowRight" && idx + 1 < markerEls.length) {
          e.preventDefault();
          markerEls[idx + 1].focus();
          markerEls[idx + 1].dispatchEvent(new Event("click"));
        } else if (e.key === "ArrowLeft" && idx - 1 >= 0) {
          e.preventDefault();
          markerEls[idx - 1].focus();
          markerEls[idx - 1].dispatchEvent(new Event("click"));
        }
      });

      markerEls.push(g);
      svg.appendChild(g);
    });

    const selectedEv = sorted.find((e) => e.event_id === state.selectedTimelineEventId) || null;
    updateInspector(selectedEv);

    wrap.appendChild(svg);
    card.append(wrap, inspector);
    return card;
  }

  async function loadIncidents(myGen = state.pollGen) {
    const params = new URLSearchParams();
    if (state.selectedRunId) params.set("run_id", state.selectedRunId);
    const sev = $("inc-filter-sev").value;
    const st = $("inc-filter-status").value;
    if (sev) params.set("severity", sev);
    if (st) params.set("status", st);

    const list = await apiFetch(`/incidents?${params.toString()}`);
    if (myGen !== state.pollGen) return;

    const q = $("incident-queue");
    const scrollTop = q.scrollTop;
    q.textContent = "";
    state.incidentIds = [];

    if (!list || list.length === 0) {
      const empty = document.createElement("div");
      empty.className = "empty-state";
      const detailPane = $("incident-detail");
      const dBox = document.createElement("div");
      dBox.className = "empty-state";

      if (sev || st) {
        const msg = "No incidents match the active severity/status filters.";
        empty.textContent = msg;
        dBox.textContent = msg;
        const acts = document.createElement("div");
        acts.className = "empty-actions";
        const clr = document.createElement("button");
        clr.type = "button";
        clr.className = "btn btn-sm btn-accent";
        clr.textContent = "Clear incident filters";
        clr.addEventListener("click", () => {
          $("inc-filter-sev").value = "";
          $("inc-filter-status").value = "";
          refreshActiveView();
        });
        acts.appendChild(clr);
        dBox.appendChild(acts);
      } else if (state.selectedRunId) {
        let runEvents = [];
        try {
          runEvents = await apiFetch(`/events?run_id=${encodeURIComponent(state.selectedRunId)}&limit=100`);
        } catch (_) {}
        if (myGen !== state.pollGen) return;
        const n = runEvents.length;
        const runLbl = getRunLabel(state.selectedRunId);
        if (n === 0) {
          empty.textContent = `Empty run (0 events) in ${runLbl}.`;
          dBox.textContent = `Empty run — 0 events ingested in ${runLbl}.`;
        } else {
          const msg = `${n} ${n === 1 ? "event" : "events"} processed. The alert threshold was not reached.`;
          empty.textContent = msg;
          dBox.textContent = `${msg} (${runLbl})`;
          const acts = document.createElement("div");
          acts.className = "empty-actions";
          const goBtn = document.createElement("button");
          goBtn.type = "button";
          goBtn.className = "btn btn-sm btn-primary";
          goBtn.textContent = `Inspect ${n} ${n === 1 ? "event" : "events"}`;
          goBtn.addEventListener("click", () => switchView("events"));
          acts.appendChild(goBtn);
          dBox.appendChild(acts);
        }
      } else {
        const msg = "No incidents recorded yet. Run a replay or wait for live sensor events.";
        empty.textContent = msg;
        dBox.textContent = msg;
      }

      q.appendChild(empty);
      if (!state.selectedIncidentId) {
        detailPane.textContent = "";
        detailPane.appendChild(dBox);
        state.lastDetailSig = "";
      }
      await loadLiveActivity();
      return;
    }

    const initialLoad = state.seenIncidentIds.size === 0;
    for (const inc of list) {
      state.incidentIds.push(inc.incident_id);
      if (!initialLoad && !state.seenIncidentIds.has(inc.incident_id)) {
        state.newIncidentIds.add(inc.incident_id);
      }
      state.seenIncidentIds.add(inc.incident_id);

      const item = document.createElement("div");
      const isSelected = state.selectedIncidentId === inc.incident_id;
      item.className = `queue-item sev-rail-${inc.severity || "low"}` + (isSelected ? " selected" : "");
      item.setAttribute("role", "option");
      item.setAttribute("aria-selected", isSelected ? "true" : "false");
      item.dataset.id = inc.incident_id;

      const top = document.createElement("div");
      top.className = "queue-top";
      const badgeWrap = document.createElement("div");
      badgeWrap.appendChild(sevBadge(inc.severity));
      if (state.newIncidentIds.has(inc.incident_id) && !isSelected) {
        const nb = document.createElement("span");
        nb.className = "badge-new";
        nb.textContent = "NEW";
        badgeWrap.appendChild(nb);
      }
      const score = document.createElement("span");
      score.className = "mono tabular muted-sm";
      score.textContent = `R:${inc.risk_score} C:${inc.confidence_score}`;
      top.append(badgeWrap, score);

      const title = document.createElement("div");
      title.className = "queue-title";
      title.textContent = inc.title;

      const meta = document.createElement("div");
      meta.className = "queue-meta";
      const leftM = document.createElement("span");
      leftM.textContent = `${inc.mode === "replay" ? "Replay" : "Live"} · ${inc.analyst_status}`;
      const rightM = document.createElement("span");
      rightM.className = "mono";
      rightM.textContent = fmtUtc(inc.last_seen_ms).slice(11, 19) + "Z";
      meta.append(leftM, rightM);

      item.append(top, title, meta);
      item.addEventListener("click", () => selectIncident(inc.incident_id));
      q.appendChild(item);
    }
    q.scrollTop = scrollTop;

    if (state.selectedIncidentId) {
      if (state.incidentIds.includes(state.selectedIncidentId)) {
        await loadIncidentDetail(state.selectedIncidentId);
      }
      // Keep the currently open incident graph pinned; never auto-switch to list[0].
    } else if (list.length > 0) {
      await selectIncident(list[0].incident_id);
    }
    await loadLiveActivity();
  }

  function setIncidentsLayout(layout) {
    state.incidentsLayout = layout;
    const split = $("incidents-split");
    split.classList.remove("layout-split", "layout-detail", "layout-activity");
    split.classList.add(`layout-${layout}`);
    $("btn-layout-split").classList.toggle("btn-primary", layout === "split");
    $("btn-layout-detail").classList.toggle("btn-primary", layout === "detail");
    $("btn-layout-activity").classList.toggle("btn-primary", layout === "activity");
  }

  function activitySeverityLabel(sev) {
    if (sev === "dangerous") return "Dangerous";
    if (sev === "suspicious") return "Suspicious";
    return "Info";
  }

  function renderLiveActivity() {
    const feed = $("activity-feed");
    const prevTop = feed.scrollTop;
    const prevHeight = feed.scrollHeight;

    if (state.activityScope === "incident" && !state.selectedIncidentId) {
      state.activityScope = "all";
    }
    const scopeIncBtn = $("btn-act-scope-inc");
    const scopeAllBtn = $("btn-act-scope-all");
    scopeAllBtn.classList.toggle("btn-primary", state.activityScope === "all");
    scopeAllBtn.setAttribute("aria-selected", state.activityScope === "all" ? "true" : "false");
    scopeIncBtn.classList.toggle("btn-primary", state.activityScope === "incident");
    scopeIncBtn.setAttribute("aria-selected", state.activityScope === "incident" ? "true" : "false");
    scopeIncBtn.disabled = !state.selectedIncidentId;

    $("act-last-updated").textContent = state.activityPaused
      ? `Paused (${state.activityLastUpdated || "idle"})`
      : (state.activityLastUpdated ? `Updated ${state.activityLastUpdated.slice(11, 19)}Z` : "Waiting…");

    let items = state.activityItems;
    if (state.activityScope === "incident" && state.selectedIncidentId) {
      const linkedOps = new Set(
        items
          .filter((it) => it.incident_id === state.selectedIncidentId && it.operation_id)
          .map((it) => it.operation_id)
      );
      items = items.filter(
        (it) => it.incident_id === state.selectedIncidentId || (it.operation_id && linkedOps.has(it.operation_id))
      );
    }

    const sevFlt = $("act-filter-sev").value;
    if (sevFlt) {
      items = items.filter((it) => it.severity === sevFlt);
    }
    const actorFlt = $("act-filter-actor").value.trim().toLowerCase();
    if (actorFlt) {
      items = items.filter((it) => {
        const hay = `${it.actor_display || ""} ${it.command_text || ""} ${it.target || ""} ${it.outcome || ""}`.toLowerCase();
        return hay.includes(actorFlt);
      });
    }

    feed.textContent = "";
    if (items.length === 0) {
      const empty = document.createElement("div");
      empty.className = "empty-state";
      empty.textContent = state.activityScope === "incident"
        ? "No console activity linked to the selected incident."
        : "No console activity recorded yet. Commands and actions from Lab or Defender appear here.";
      feed.appendChild(empty);
      return;
    }

    const ordered = [...items].reverse();
    for (const it of ordered) {
      const card = document.createElement("article");
      card.className = `act-card act-sev-${it.severity || "info"}`;

      const top = document.createElement("div");
      top.className = "act-card-top";

      const badges = document.createElement("div");
      badges.className = "act-badges";

      const sevEl = document.createElement("span");
      sevEl.className = `badge sev-${it.severity || "info"}`;
      sevEl.textContent = activitySeverityLabel(it.severity);

      const provEl = provBadge(it.provenance === "replay" ? "replay" : "live", it.provenance);

      const origEl = document.createElement("span");
      origEl.className = "act-console-tag";
      origEl.textContent = (it.origin_console || "system").toUpperCase();

      const outEl = document.createElement("span");
      outEl.className = "act-outcome-tag";
      outEl.textContent = it.outcome || "Recorded";

      badges.append(sevEl, provEl, origEl, outEl);

      const tsEl = document.createElement("span");
      tsEl.className = "mono muted-sm";
      tsEl.textContent = fmtUtc(it.created_utc_ms).slice(11, 19) + "Z";

      top.append(badges, tsEl);

      const actorRow = document.createElement("div");
      actorRow.className = "act-actor-row";
      actorRow.textContent = it.actor_display || "System";

      const cmdRow = document.createElement("div");
      cmdRow.className = "act-cmd-row mono";
      cmdRow.textContent = it.target ? `${it.command_text}  →  ${it.target}` : it.command_text;

      const reasonRow = document.createElement("div");
      reasonRow.className = "act-reason-row";
      const reasonTxt = document.createElement("span");
      reasonTxt.textContent = it.severity_reason || "";
      reasonRow.appendChild(reasonTxt);

      if (it.incident_id) {
        const jumpBtn = document.createElement("button");
        jumpBtn.type = "button";
        jumpBtn.className = "btn btn-sm";
        jumpBtn.textContent = "Incident";
        jumpBtn.addEventListener("click", () => openIncidentById(it.incident_id));
        reasonRow.appendChild(jumpBtn);
      }

      card.append(top, actorRow, cmdRow, reasonRow);
      feed.appendChild(card);
    }

    if (prevTop > 4) {
      feed.scrollTop = prevTop + Math.max(0, feed.scrollHeight - prevHeight);
    }
  }

  async function loadLiveActivity(forceFetch = false) {
    if (state.activityPaused && !forceFetch) {
      renderLiveActivity();
      return;
    }
    try {
      const res = await apiFetch(`/activity?after_seq=${state.activityCursorSeq}&limit=200`);
      const newItems = (res && res.items) || [];
      for (const item of newItems) {
        if (!state.activityBySeq.has(item.activity_seq)) {
          state.activityBySeq.set(item.activity_seq, item);
          state.activityItems.push(item);
        }
        if (item.activity_seq > state.activityCursorSeq) {
          state.activityCursorSeq = item.activity_seq;
        }
      }
      if (state.activityItems.length > 500) {
        state.activityItems = state.activityItems.slice(-500);
      }
      if (res && res.latest_seq && res.latest_seq > state.activityCursorSeq) {
        state.activityCursorSeq = res.latest_seq;
      }
      state.activityLastUpdated = fmtUtc((res && res.server_time_ms) || Date.now());
      renderLiveActivity();
    } catch (_) {}
  }

  async function openIncidentById(incidentId) {
    if (!incidentId) return;
    state.pollGen++;
    if (state.selectedRunId && !state.incidentIds.includes(incidentId)) {
      state.selectedRunId = "";
      $("global-run-select").value = "";
    }
    if (state.activeView !== "incidents") {
      state.activeView = "incidents";
      for (const btn of document.querySelectorAll(".nav-tab")) {
        btn.classList.toggle("active", btn.dataset.view === "incidents");
      }
      for (const p of document.querySelectorAll(".view-panel")) {
        p.classList.toggle("hidden", p.id !== "view-incidents");
      }
    }
    if (state.incidentsLayout === "activity") {
      setIncidentsLayout("split");
    }
    await selectIncident(incidentId);
    await refreshActiveView(true);
  }

  async function selectIncident(id) {
    state.pollGen++;
    if (state.selectedIncidentId !== id) {
      state.selectedTimelineEventId = null;
      state.lastDetailSig = "";
    }
    state.selectedIncidentId = id;
    state.newIncidentIds.delete(id);
    $("incidents-split").classList.add("mobile-detail");
    for (const el of $("incident-queue").querySelectorAll(".queue-item")) {
      const active = el.dataset.id === id;
      el.classList.toggle("selected", active);
      el.setAttribute("aria-selected", active ? "true" : "false");
      if (active) {
        const nb = el.querySelector(".badge-new");
        if (nb) nb.remove();
      }
    }
    await loadIncidentDetail(id);
    if (state.activityScope === "incident") {
      renderLiveActivity();
    }
  }

  async function loadIncidentDetail(id) {
    const detailPane = $("incident-detail");
    let data;
    try {
      data = await apiFetch(`/incident?id=${encodeURIComponent(id)}`);
    } catch (e) {
      if (id !== state.selectedIncidentId) return;
      detailPane.textContent = "";
      const err = document.createElement("div");
      err.className = "empty-state";
      err.textContent = e.message;
      detailPane.appendChild(err);
      state.lastDetailSig = "";
      return;
    }
    if (id !== state.selectedIncidentId) return;

    const inc = data.incident;
    const evts = data.events || [];
    const sig = `${inc.incident_id}|${inc.updated_utc_ms}|${inc.analyst_status}|${inc.containment_status}|${inc.recovery_status}|${evts.length}`;
    if (sig === state.lastDetailSig) {
      return;
    }
    state.lastDetailSig = sig;
    const scrollTop = detailPane.scrollTop;

    let breakdown = {};
    try { breakdown = JSON.parse(inc.score_breakdown_json || "{}"); } catch (_) {}

    detailPane.textContent = "";

    const backBtn = document.createElement("button");
    backBtn.className = "btn btn-sm back-btn";
    backBtn.type = "button";
    backBtn.textContent = "< Back to Queue";
    backBtn.addEventListener("click", () => $("incidents-split").classList.remove("mobile-detail"));
    detailPane.appendChild(backBtn);

    // 1. Hero: Headline + Severity + Source IP / Host / Provenance
    const hero = document.createElement("div");
    hero.className = "inc-hero";

    const heroLeft = document.createElement("div");
    const h2 = document.createElement("h2");
    h2.className = "inc-headline";
    h2.textContent = genHeadline(inc, evts, breakdown);

    const ctx = document.createElement("div");
    ctx.className = "inc-context-row";
    ctx.appendChild(provBadge(inc.mode, inc.mode === "replay" ? "replay" : "live"));

    const ctxPairs = [
      ["Source", inc.source_ip || "-"],
      ["Host", inc.host || "-"],
      ["Status", inc.analyst_status]
    ];
    if (inc.file_id) ctxPairs.push(["File", inc.file_id]);
    for (const [k, v] of ctxPairs) {
      const item = document.createElement("span");
      item.className = "ctx-item";
      const kl = document.createElement("span");
      kl.textContent = `${k}:`;
      const vl = document.createElement("span");
      vl.className = k === "Source" || k === "Host" || k === "File" ? "ctx-val mono" : "ctx-val";
      vl.textContent = v;
      item.append(kl, vl);
      ctx.appendChild(item);
    }

    heroLeft.append(h2, ctx);
    hero.append(heroLeft, sevBadge(inc.severity));
    detailPane.appendChild(hero);

    // 2. Risk & Confidence Bars + Status/Containment Actions
    const summaryBar = document.createElement("div");
    summaryBar.className = "inc-summary-bar";

    const barsCol = document.createElement("div");
    barsCol.className = "score-bars-col";
    barsCol.append(
      createScoreBar("Risk", inc.risk_score, "risk"),
      createScoreBar("Confidence", inc.confidence_score, "confidence")
    );

    const actCol = document.createElement("div");
    actCol.className = "inc-actions-col";
    for (const st of ["Open", "Investigating", "Closed"]) {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.className = "btn btn-sm" + (inc.analyst_status === st ? " btn-primary" : "");
      btn.textContent = st;
      btn.disabled = inc.analyst_status === st;
      btn.addEventListener("click", async () => {
        try {
          await apiFetch("/incidents/status", {
            method: "POST",
            body: { incident_id: inc.incident_id, analyst_status: st }
          });
          state.lastDetailSig = "";
          await refreshActiveView();
        } catch (err) {
          showGlobalError(err.message);
        }
      });
      actCol.appendChild(btn);
    }

    if (inc.category === "auth" && inc.mode !== "replay" && inc.source_ip === "192.0.2.20") {
      const blkBtn = document.createElement("button");
      blkBtn.type = "button";
      blkBtn.className = "btn btn-sm btn-danger";
      blkBtn.textContent = "Block 192.0.2.20 (60s)";
      blkBtn.addEventListener("click", async () => {
        const reason = window.prompt("Audit reason for manual block:", "Containment approved during analyst triage");
        if (!reason) return;
        try {
          await apiFetch("/containment/block", {
            method: "POST",
            body: { incident_id: inc.incident_id, reason, confirm: true }
          });
          state.lastDetailSig = "";
          await refreshActiveView();
        } catch (err) {
          showGlobalError(err.message);
        }
      });
      const unblkBtn = document.createElement("button");
      unblkBtn.type = "button";
      unblkBtn.className = "btn btn-sm";
      unblkBtn.textContent = "Unblock";
      unblkBtn.addEventListener("click", async () => {
        const reason = window.prompt("Audit reason for manual unblock:", "Verified release after containment check");
        if (!reason) return;
        try {
          await apiFetch("/containment/unblock", {
            method: "POST",
            body: { incident_id: inc.incident_id, reason, confirm: true }
          });
          state.lastDetailSig = "";
          await refreshActiveView();
        } catch (err) {
          showGlobalError(err.message);
        }
      });
      actCol.append(blkBtn, unblkBtn);
    } else if (inc.mode === "replay") {
      const sim = document.createElement("span");
      sim.className = "sim-pill";
      sim.textContent = `Simulated containment (${inc.containment_status || "simulated"})`;
      actCol.appendChild(sim);
    }

    summaryBar.append(barsCol, actCol);
    detailPane.appendChild(summaryBar);

    // 2b. Objective 4: Local IP Reputation & Risk Calculation
    if (inc.category === "auth") {
      const rep = breakdown.ip_reputation || {};
      const curRisk = rep.current_risk !== undefined ? Number(rep.current_risk) : Number(breakdown.current_risk ?? inc.risk_score);
      const bonus = rep.bonus_points !== undefined ? Number(rep.bonus_points) : Number(breakdown.ip_history_bonus ?? 0);
      const priorCnt = Number(rep.prior_incident_count || 0);
      const finalRisk = rep.final_risk !== undefined ? Number(rep.final_risk) : Number(inc.risk_score);
      const formula = rep.formula || (bonus > 0
        ? `Current evidence ${curRisk} + IP history ${bonus} = final risk ${finalRisk}`
        : `Current evidence ${curRisk} + IP history +0 = final risk ${finalRisk}`);

      const repCard = document.createElement("div");
      repCard.className = "ip-rep-card";

      const repHead = document.createElement("div");
      repHead.className = "ip-rep-head";
      const repTitle = document.createElement("span");
      repTitle.className = "timeline-title";
      repTitle.textContent = "IP Reputation Context";
      const formulaEl = document.createElement("span");
      formulaEl.className = "ip-rep-formula";
      formulaEl.textContent = formula;
      repHead.append(repTitle, formulaEl);
      repCard.appendChild(repHead);

      const repGrid = document.createElement("div");
      repGrid.className = "ip-rep-grid";
      const repPairs = [
        ["Source IP", inc.source_ip || rep.source_ip || "-"],
        ["Prior qualifying incidents", String(priorCnt)],
        ["Last prior observation", rep.last_prior_ms ? fmtUtc(rep.last_prior_ms) : "None"],
        ["Current-evidence risk", String(curRisk)],
        ["Historical bonus", bonus > 0 ? `+${bonus}` : "IP history +0"],
        ["Final risk", String(finalRisk)]
      ];
      for (const [k, v] of repPairs) {
        const cell = document.createElement("div");
        const kl = document.createElement("span");
        kl.className = "muted-sm";
        kl.textContent = `${k}: `;
        const vl = document.createElement("span");
        vl.className = "mono";
        vl.textContent = v;
        cell.append(kl, vl);
        repGrid.appendChild(cell);
      }
      repCard.appendChild(repGrid);

      if (rep.prior_incident_id) {
        const linkRow = document.createElement("div");
        linkRow.className = "action-bar";
        const linkBtn = document.createElement("button");
        linkBtn.type = "button";
        linkBtn.className = "btn btn-sm btn-accent";
        linkBtn.textContent = `Inspect prior incident (${rep.prior_incident_id})`;
        linkBtn.addEventListener("click", () => openIncidentById(rep.prior_incident_id));
        linkRow.appendChild(linkBtn);
        repCard.appendChild(linkRow);
      }

      detailPane.appendChild(repCard);
    }

    // 3. Visual Timeline Centerpiece
    detailPane.appendChild(renderTimeline(inc, evts));

    // 4. Expandable: Why this fired
    const whyDet = document.createElement("details");
    whyDet.className = "panel-details";
    whyDet.open = Boolean(state.openDetails.why);
    whyDet.addEventListener("toggle", () => { state.openDetails.why = whyDet.open; });

    const whySum = document.createElement("summary");
    const contribs = breakdown.contributions || [];
    whySum.textContent = `Why this fired (${contribs.length} rule ${contribs.length === 1 ? "factor" : "factors"})`;
    const whyBody = document.createElement("div");
    whyBody.className = "details-body";
    if (contribs.length > 0) {
      const ul = document.createElement("ul");
      ul.className = "contrib-list";
      for (const c of contribs) {
        const li = document.createElement("li");
        li.textContent = c;
        ul.appendChild(li);
      }
      whyBody.appendChild(ul);
    } else {
      const p = document.createElement("div");
      p.className = "muted-sm";
      p.textContent = inc.summary || "No rule breakdown recorded.";
      whyBody.appendChild(p);
    }
    whyDet.append(whySum, whyBody);
    detailPane.appendChild(whyDet);

    // 5. Expandable: Technical IDs & Raw Evidence
    const rawDet = document.createElement("details");
    rawDet.className = "panel-details";
    rawDet.open = Boolean(state.openDetails.evidence);
    rawDet.addEventListener("toggle", () => { state.openDetails.evidence = rawDet.open; });

    const rawSum = document.createElement("summary");
    rawSum.textContent = `Raw Evidence & Technical IDs (${evts.length} events)`;
    const rawBody = document.createElement("div");
    rawBody.className = "details-body";

    const techGrid = document.createElement("div");
    techGrid.className = "tech-grid";
    const techItems = [
      ["Incident ID", inc.incident_id],
      ["Run ID", inc.run_id],
      ["Rule Version", inc.rule_version],
      ["Containment", inc.containment_status],
      ["Recovery", inc.recovery_status],
      ["First Seen", fmtUtc(inc.first_seen_ms)]
    ];
    for (const [k, v] of techItems) {
      const cell = document.createElement("div");
      const kl = document.createElement("span");
      kl.className = "muted-sm";
      kl.textContent = `${k}: `;
      const vl = document.createElement("span");
      vl.className = "mono";
      vl.textContent = v || "-";
      cell.append(kl, vl);
      techGrid.appendChild(cell);
    }
    rawBody.appendChild(techGrid);

    const tbl = document.createElement("table");
    tbl.className = "data-table";
    const thead = document.createElement("thead");
    const hr = document.createElement("tr");
    for (const h of ["Time (UTC)", "Source", "Type", "User / File", "Excerpt"]) {
      const th = document.createElement("th");
      th.textContent = h;
      hr.appendChild(th);
    }
    thead.appendChild(hr);
    tbl.appendChild(thead);

    const tbody = document.createElement("tbody");
    for (const e of evts) {
      const tr = document.createElement("tr");
      const vals = [
        fmtUtc(e.event_utc_ms),
        e.provenance,
        e.event_type,
        e.username || e.file_id || "-",
        e.evidence_excerpt
      ];
      vals.forEach((v, i) => {
        const td = document.createElement("td");
        if (i === 0 || i === 4) td.className = "mono";
        if (i === 1) td.appendChild(provBadge(e.mode, v));
        else td.textContent = v;
        tr.appendChild(td);
      });
      tbody.appendChild(tr);
    }
    tbl.appendChild(tbody);
    rawBody.appendChild(tbl);
    rawDet.append(rawSum, rawBody);
    detailPane.appendChild(rawDet);

    detailPane.scrollTop = scrollTop;
  }

  function chooseBinSizeMs(rangeMs) {
    if (rangeMs <= 30000) return 1000;
    if (rangeMs <= 120000) return 5000;
    if (rangeMs <= 600000) return 30000;
    if (rangeMs <= 3600000) return 60000;
    if (rangeMs <= 21600000) return 300000;
    return 3600000;
  }

  function renderEventsHistogram(rows) {
    const container = $("events-histogram");
    const note = $("hist-scope-note");
    const selBar = $("hist-selection-bar");
    const selLbl = $("hist-selection-label");

    container.textContent = "";
    note.textContent = ` · Loaded ${rows.length} record(s)${rows.length >= 100 ? " (capped at 100)" : ""} · ${getRunLabel(state.selectedRunId)}`;

    if (state.selectedHistBin) {
      selBar.classList.remove("hidden");
      selLbl.textContent = state.selectedHistBin.label + " ";
    } else {
      selBar.classList.add("hidden");
    }

    if (!rows || rows.length === 0) {
      const empty = document.createElement("div");
      empty.className = "muted-sm";
      empty.textContent = "No events in current filter scope to chart.";
      container.appendChild(empty);
      return;
    }

    const times = rows.map((r) => Number(r.event_utc_ms)).filter((n) => !Number.isNaN(n));
    const minMs = Math.min(...times);
    const maxMs = Math.max(...times);
    const rangeMs = Math.max(1000, maxMs - minMs);

    let binMs = chooseBinSizeMs(rangeMs);
    let startBin = Math.floor(minMs / binMs) * binMs;
    let endBin = Math.floor(maxMs / binMs) * binMs + binMs;
    while ((endBin - startBin) / binMs > 60) {
      binMs *= 2;
      startBin = Math.floor(minMs / binMs) * binMs;
      endBin = Math.floor(maxMs / binMs) * binMs + binMs;
    }

    const numBins = Math.max(1, Math.round((endBin - startBin) / binMs));
    const bins = Array.from({ length: numBins }, (_, i) => ({
      startMs: startBin + i * binMs,
      endMs: startBin + (i + 1) * binMs,
      count: 0,
      hasAlert: false
    }));

    for (const r of rows) {
      const t = Number(r.event_utc_ms);
      const idx = Math.min(numBins - 1, Math.max(0, Math.floor((t - startBin) / binMs)));
      bins[idx].count++;
      if (
        r.event_type === "auth_success" ||
        r.event_type === "decoy_connection" ||
        r.event_type === "file_modified" ||
        r.event_type === "file_deleted"
      ) {
        bins[idx].hasAlert = true;
      }
    }

    const maxCount = Math.max(1, ...bins.map((b) => b.count));
    const svgW = 860;
    const svgH = 114;
    const padL = 32;
    const padR = 14;
    const padT = 14;
    const padB = 24;
    const chartW = svgW - padL - padR;
    const chartH = svgH - padT - padB;

    const svg = svgEl("svg", {
      class: "hist-svg",
      viewBox: `0 0 ${svgW} ${svgH}`,
      role: "group",
      "aria-label": "Event count histogram"
    });

    svg.appendChild(svgEl("line", {
      x1: padL,
      y1: padT + chartH,
      x2: svgW - padR,
      y2: padT + chartH,
      class: "tl-axis-line"
    }));

    const maxLbl = svgEl("text", { x: padL - 6, y: padT + 8, "text-anchor": "end", class: "hist-axis-text" });
    maxLbl.textContent = String(maxCount);
    const zeroLbl = svgEl("text", { x: padL - 6, y: padT + chartH, "text-anchor": "end", class: "hist-axis-text" });
    zeroLbl.textContent = "0";
    svg.append(maxLbl, zeroLbl);

    const stepW = chartW / numBins;
    const barW = Math.max(4, stepW - 3);

    bins.forEach((b, i) => {
      const h = b.count > 0 ? Math.max(4, (b.count / maxCount) * chartH) : 0;
      const x = padL + i * stepW + (stepW - barW) / 2;
      const y = padT + chartH - h;
      const isSelected = state.selectedHistBin &&
        state.selectedHistBin.startMs === b.startMs &&
        state.selectedHistBin.endMs === b.endMs;

      if (b.count > 0) {
        const rect = svgEl("rect", {
          x,
          y,
          width: barW,
          height: h,
          rx: 2,
          tabindex: "0",
          role: "button",
          class: "hist-bar" + (b.hasAlert ? " has-alert" : "") + (isSelected ? " selected" : ""),
          "aria-label": `${b.count} events from ${fmtUtc(b.startMs)} to ${fmtUtc(b.endMs)}`
        });
        const title = svgEl("title");
        title.textContent = `${b.count} event(s) · ${fmtUtc(b.startMs)} – ${fmtUtc(b.endMs)}`;
        rect.appendChild(title);

        const toggleBin = () => {
          if (isSelected) {
            state.selectedHistBin = null;
          } else {
            state.selectedHistBin = {
              startMs: b.startMs,
              endMs: b.endMs,
              label: `${fmtUtc(b.startMs).slice(11, 19)}Z – ${fmtUtc(b.endMs).slice(11, 19)}Z (${b.count})`
            };
          }
          renderEventsHistogram(state.eventsRows);
          renderEventsTable(state.eventsRows);
        };
        rect.addEventListener("click", toggleBin);
        rect.addEventListener("keydown", (e) => {
          if (e.key === "Enter" || e.key === " ") {
            e.preventDefault();
            toggleBin();
          }
        });
        svg.appendChild(rect);
      }

      if (i === 0 || i === numBins - 1 || (numBins > 6 && i === Math.floor(numBins / 2))) {
        const ax = svgEl("text", {
          x: x + barW / 2,
          y: svgH - 6,
          "text-anchor": i === 0 ? "start" : i === numBins - 1 ? "end" : "middle",
          class: "hist-axis-text"
        });
        ax.textContent = fmtElapsed(b.startMs - startBin);
        svg.appendChild(ax);
      }
    });

    container.appendChild(svg);
  }

  function renderEventsTable(rows) {
    const tb = $("events-tbody");
    tb.textContent = "";

    const filtered = state.selectedHistBin
      ? rows.filter((r) => {
          const t = Number(r.event_utc_ms);
          return t >= state.selectedHistBin.startMs && t < state.selectedHistBin.endMs;
        })
      : rows;

    if (!filtered || filtered.length === 0) {
      const tr = document.createElement("tr");
      const td = document.createElement("td");
      td.colSpan = 9;
      td.className = "empty-state";
      td.textContent = state.selectedHistBin
        ? "No events in the selected histogram interval."
        : "No events match current filters.";
      tr.appendChild(td);
      tb.appendChild(tr);
      return;
    }

    for (const r of filtered) {
      const tr = document.createElement("tr");
      const cells = [
        fmtUtc(r.event_utc_ms),
        r.provenance,
        r.sensor,
        r.event_type,
        r.host,
        r.source_ip || "-",
        r.username || r.file_id || "-",
        r.evidence_excerpt
      ];
      cells.forEach((c, idx) => {
        const td = document.createElement("td");
        if (idx === 0 || idx === 5 || idx === 7) td.className = "mono";
        if (idx === 1) td.appendChild(provBadge(r.mode, c));
        else td.textContent = c;
        tr.appendChild(td);
      });
      const tdInc = document.createElement("td");
      if (r.incident_id) {
        const btn = document.createElement("button");
        btn.type = "button";
        btn.className = "btn btn-sm btn-accent";
        btn.textContent = "Inspect";
        btn.addEventListener("click", () => openIncidentById(r.incident_id));
        tdInc.appendChild(btn);
      } else {
        tdInc.textContent = "-";
      }
      tr.appendChild(tdInc);
      tb.appendChild(tr);
    }
  }

  async function loadEvents() {
    const params = new URLSearchParams();
    if (state.selectedRunId) params.set("run_id", state.selectedRunId);
    const sensor = $("evt-filter-sensor").value;
    const etype = $("evt-filter-type").value;
    const user = $("evt-filter-user").value.trim();
    const ip = $("evt-filter-ip").value.trim();
    if (sensor) params.set("sensor", sensor);
    if (etype) params.set("event_type", etype);
    if (user) params.set("username", user);
    if (ip) params.set("source_ip", ip);
    params.set("limit", "100");

    const rows = await apiFetch(`/events?${params.toString()}`);
    state.eventsRows = rows || [];
    renderEventsHistogram(state.eventsRows);
    renderEventsTable(state.eventsRows);
  }

  function renderDiffTable(diffText) {
    const wrap = document.createElement("div");
    wrap.className = "diff-table-wrap";
    const tbl = document.createElement("table");
    tbl.className = "diff-table";
    const tbody = document.createElement("tbody");

    const lines = (diffText || "[No line diff available]").split("\n");
    let oldLn = 0;
    let newLn = 0;

    for (const line of lines) {
      if (line.startsWith("---") || line.startsWith("+++")) continue;
      const tr = document.createElement("tr");
      const tdOld = document.createElement("td");
      tdOld.className = "diff-ln";
      const tdNew = document.createElement("td");
      tdNew.className = "diff-ln";
      const tdSign = document.createElement("td");
      tdSign.className = "diff-sign";
      const tdCode = document.createElement("td");
      tdCode.className = "diff-code";

      if (line.startsWith("@@")) {
        const m = line.match(/@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@/);
        if (m) {
          oldLn = parseInt(m[1], 10);
          newLn = parseInt(m[2], 10);
        }
        tr.className = "diff-row-hunk";
        tdOld.textContent = "…";
        tdNew.textContent = "…";
        tdSign.textContent = "@";
        tdCode.textContent = line;
      } else if (line.startsWith("+")) {
        tr.className = "diff-row-add";
        tdOld.textContent = "";
        tdNew.textContent = String(newLn++);
        tdSign.textContent = "+";
        tdCode.textContent = line.slice(1);
      } else if (line.startsWith("-")) {
        tr.className = "diff-row-del";
        tdOld.textContent = String(oldLn++);
        tdNew.textContent = "";
        tdSign.textContent = "-";
        tdCode.textContent = line.slice(1);
      } else {
        tdOld.textContent = oldLn ? String(oldLn++) : "";
        tdNew.textContent = newLn ? String(newLn++) : "";
        tdSign.textContent = " ";
        tdCode.textContent = line.startsWith(" ") ? line.slice(1) : line;
      }

      tr.append(tdOld, tdNew, tdSign, tdCode);
      tbody.appendChild(tr);
    }

    tbl.appendChild(tbody);
    wrap.appendChild(tbl);
    return wrap;
  }

  async function loadFiles() {
    const scopeBanner = $("files-scope-banner");
    const files = await apiFetch("/files");
    const totalFiles = files.length;
    $("files-pane-title").textContent = `Monitored Files (${totalFiles})`;

    const currentRun = state.runs.find((r) => r.run_id === state.selectedRunId);
    if (state.addFileNotice) {
      scopeBanner.className = "scope-banner scope-info";
      scopeBanner.textContent = state.addFileNotice;
    } else if (currentRun && currentRun.mode === "replay") {
      scopeBanner.className = "scope-banner";
      scopeBanner.textContent = `Scope: Current live host file state (independent of selected replay "${currentRun.label}").`;
    } else {
      scopeBanner.className = "scope-banner scope-info";
      scopeBanner.textContent = `Scope: Current live host file state (${totalFiles} monitored files under ~/argus-lab/monitored/).`;
    }

    const sorted = [...files].sort((a, b) => {
      const aChg = a.state === "modified" || a.state === "missing" ? 0 : 1;
      const bChg = b.state === "modified" || b.state === "missing" ? 0 : 1;
      return aChg - bChg;
    });

    for (const f of sorted) {
      if (f.state === "modified" || f.state === "missing") {
        delete state.verifiedFiles[f.file_id];
      }
    }

    const changedCount = sorted.filter((f) => f.state === "modified" || f.state === "missing").length;
    $("files-changed-count").textContent = `${changedCount} changed`;

    const sig = sorted.map((f) => `${f.file_id}:${f.state}:${f.current_hash}:${f.recovery_stage}:${f.last_verified_ms || ""}:${f.last_verify_result || ""}`).join("|") + `|sel:${state.selectedFileId}|prev:${state.previewFileId}`;
    if (sig === state.lastFilesSig) return;
    state.lastFilesSig = sig;

    if (!state.selectedFileId || !sorted.some((f) => f.file_id === state.selectedFileId)) {
      state.selectedFileId = sorted.length > 0 ? sorted[0].file_id : null;
    }

    const listEl = $("files-list");
    const scrollTop = listEl.scrollTop;
    listEl.textContent = "";

    for (const f of sorted) {
      const isSelected = f.file_id === state.selectedFileId;
      const row = document.createElement("div");
      row.className = `file-row state-${f.state}` + (isSelected ? " selected" : "");
      row.setAttribute("role", "option");
      row.setAttribute("aria-selected", isSelected ? "true" : "false");

      const top = document.createElement("div");
      top.className = "file-row-top";
      const name = document.createElement("span");
      name.className = "file-row-name";
      name.textContent = f.display_name && f.display_name !== f.file_id
        ? `${f.display_name} (${f.file_id})`
        : (f.basename || f.file_id);

      const pill = document.createElement("span");
      const isOk = f.state === "ok" || f.state === "restored";
      pill.className = "state-pill " + (isOk ? "st-ok" : f.state === "missing" ? "st-crit" : "st-warn");
      const verified = isOk && (f.recovery_stage === "verified" || state.verifiedFiles[f.file_id]);
      pill.textContent = verified ? "Verified" : f.state.toUpperCase();
      top.append(name, pill);

      const desc = document.createElement("div");
      desc.className = "file-row-desc";
      desc.textContent = (f.origin === "imported" ? "[Imported] " : "") + (f.description || "Monitored demonstration file");

      row.append(top, desc);
      row.addEventListener("click", () => {
        state.selectedFileId = f.file_id;
        if (state.previewFileId !== f.file_id) {
          state.previewFileId = null;
          state.previewData = null;
        }
        state.lastFilesSig = "";
        loadFiles();
      });
      listEl.appendChild(row);
    }
    listEl.scrollTop = scrollTop;

    const selected = sorted.find((f) => f.file_id === state.selectedFileId);
    renderFileDetail(selected);
  }

  async function verifyFileRecovery(fileId) {
    try {
      const res = await apiFetch("/files/verify", {
        method: "POST",
        body: { file_id: fileId }
      });
      state.verifyResults[fileId] = res;
      if (res.result_code === "recovery_verified") {
        state.verifiedFiles[fileId] = true;
      } else {
        delete state.verifiedFiles[fileId];
      }
      state.lastFilesSig = "";
      showGlobalError("");
      await loadFiles();
      if (state.activeView === "incidents") {
        await loadLiveActivity();
      }
    } catch (err) {
      showGlobalError(err.message);
    }
  }

  function renderFileDetail(f) {
    const pane = $("file-detail-pane");
    pane.textContent = "";
    if (!f) {
      const empty = document.createElement("div");
      empty.className = "empty-state";
      empty.textContent = "Select a monitored file to inspect its path, hashes, and diff.";
      pane.appendChild(empty);
      return;
    }

    const head = document.createElement("div");
    head.className = "file-card-head";
    const titleWrap = document.createElement("div");
    const h2 = document.createElement("h2");
    h2.className = "inc-headline";
    h2.textContent = f.display_name && f.display_name !== f.file_id
      ? `${f.display_name} (${f.file_id})`
      : (f.basename || f.file_id);
    const desc = document.createElement("div");
    desc.className = "muted-sm";
    desc.textContent = (f.origin === "imported" ? "Imported baseline · " : "") + (f.description || "Monitored demonstration file");
    titleWrap.append(h2, desc);

    const isOk = f.state === "ok" || f.state === "restored";
    const verified = isOk && (f.recovery_stage === "verified" || state.verifiedFiles[f.file_id]);
    const pill = document.createElement("span");
    pill.className = "state-pill " + (isOk ? "st-ok" : f.state === "missing" ? "st-crit" : "st-warn");
    pill.textContent = verified ? "Recovery verified" : f.state.toUpperCase();
    head.append(titleWrap, pill);
    pane.appendChild(head);

    // Exact path + Copy path button
    const pathRow = document.createElement("div");
    pathRow.className = "file-path-row";
    const pathLbl = document.createElement("span");
    pathLbl.className = "muted-sm";
    pathLbl.textContent = "Monitored path:";
    const pathVal = document.createElement("code");
    pathVal.className = "mono";
    pathVal.textContent = f.path || `~/argus-lab/monitored/${f.file_id}`;
    const copyBtn = document.createElement("button");
    copyBtn.type = "button";
    copyBtn.className = "btn btn-sm";
    copyBtn.textContent = "Copy path";
    copyBtn.addEventListener("click", async () => {
      try {
        await navigator.clipboard.writeText(pathVal.textContent);
        copyBtn.textContent = "Copied";
        setTimeout(() => { copyBtn.textContent = "Copy path"; }, 1500);
      } catch (_) {
        copyBtn.textContent = "Copy failed";
      }
    });
    pathRow.append(pathLbl, pathVal, copyBtn);
    pane.appendChild(pathRow);

    // Metadata
    const meta = document.createElement("div");
    meta.className = "file-meta-grid";
    const obsTime = f.last_changed_ms ? fmtUtc(f.last_changed_ms) : fmtUtc(f.last_checked_ms);
    const metaRows = [
      ["Observed at", obsTime],
      ["Last checked", fmtUtc(f.last_checked_ms)],
      ["Actor", isOk ? "baseline" : "actor unknown (external or unattributed write)"],
      ["Recovery stage", verified ? "verified (SHA-256 match)" : (f.recovery_stage || "none")]
    ];
    for (const [k, v] of metaRows) {
      const cell = document.createElement("div");
      const kl = document.createElement("span");
      kl.className = "muted-sm";
      kl.textContent = `${k}: `;
      const vl = document.createElement("span");
      vl.className = "mono";
      vl.textContent = v;
      cell.append(kl, vl);
      meta.appendChild(cell);
    }
    pane.appendChild(meta);

    // Hashes
    const hashBox = document.createElement("details");
    hashBox.className = "panel-details";
    hashBox.open = !isOk;
    const hSum = document.createElement("summary");
    hSum.textContent = "Baseline & Observed SHA-256 Hashes";
    const hBody = document.createElement("div");
    hBody.className = "details-body mono muted-sm";
    const l1 = document.createElement("div");
    l1.textContent = `Baseline: ${f.baseline_hash}`;
    const l2 = document.createElement("div");
    l2.textContent = `Observed: ${f.current_hash || "MISSING"}`;
    hBody.append(l1, l2);
    hashBox.append(hSum, hBody);
    pane.appendChild(hashBox);

    // Action Bar: Review Changes | Approve Restore | Verify Recovery
    const isChanged = f.state === "modified" || f.state === "missing";
    const hasPreview = isChanged && state.previewFileId === f.file_id && state.previewData;

    const bar = document.createElement("div");
    bar.className = "action-bar";

    const revBtn = document.createElement("button");
    revBtn.type = "button";
    revBtn.className = "btn btn-sm btn-primary";
    revBtn.textContent = hasPreview ? "Refresh diff" : "Review changes";
    revBtn.disabled = !isChanged;
    revBtn.addEventListener("click", () => previewFileRestore(f.file_id));

    const approveTopBtn = document.createElement("button");
    approveTopBtn.type = "button";
    approveTopBtn.className = "btn btn-sm btn-warn";
    approveTopBtn.textContent = "Approve restore";
    approveTopBtn.disabled = !hasPreview;
    if (!hasPreview && isChanged) {
      approveTopBtn.title = "Click Review changes first to inspect the diff";
    }
    approveTopBtn.addEventListener("click", () => approveFileRestore());

    const verifyBtn = document.createElement("button");
    verifyBtn.type = "button";
    verifyBtn.id = "btn-verify-recovery";
    verifyBtn.className = "btn btn-sm btn-accent";
    verifyBtn.textContent = "Verify Recovery";
    verifyBtn.addEventListener("click", () => verifyFileRecovery(f.file_id));

    bar.append(revBtn, approveTopBtn, verifyBtn);
    pane.appendChild(bar);

    async function approveFileRestore() {
      if (!state.previewData || state.previewFileId !== f.file_id) return;
      const p = state.previewData;
      try {
        const res = await apiFetch("/files/restore", {
          method: "POST",
          body: {
            file_id: p.file_id,
            expected_current_hash: p.current_hash || "MISSING",
            expected_baseline_hash: p.baseline_hash,
            confirm: true,
            reason: "Operator approved baseline restoration after reviewing diff"
          }
        });
        if (res && res.verification === "verified") {
          state.verifiedFiles[p.file_id] = true;
        }
        state.previewFileId = null;
        state.previewData = null;
        state.lastFilesSig = "";
        showGlobalError("");
        await refreshActiveView();
      } catch (err) {
        showGlobalError(err.message);
      }
    }

    if (hasPreview) {
      const p = state.previewData;
      const diffSection = document.createElement("div");
      diffSection.style.marginTop = "12px";
      diffSection.appendChild(renderDiffTable(p.diff_excerpt));
      pane.appendChild(diffSection);
    } else if (verified) {
      const okNote = document.createElement("div");
      okNote.className = "sim-pill";
      okNote.style.marginTop = "10px";
      okNote.textContent = "Recovery verified: restored file matches pinned baseline SHA-256.";
      pane.appendChild(okNote);
    }

    // Verification Check Result Card (from clicking Verify Recovery or persisted DB check)
    const vRes = state.verifyResults[f.file_id] || (f.last_verified_ms ? {
      checked_utc_ms: f.last_verified_ms,
      baseline_hash: f.baseline_hash,
      observed_hash: f.last_verify_hash || f.current_hash || "MISSING",
      matches: f.last_verify_result === "Matches baseline." || f.last_verify_result === "Recovery verified.",
      result_label: f.last_verify_result
    } : null);

    if (vRes && vRes.result_label) {
      const vCard = document.createElement("div");
      vCard.className = "verify-card " + (vRes.matches ? "verify-ok" : "verify-bad");
      const vHead = document.createElement("div");
      vHead.className = "verify-card-head";
      const vTitle = document.createElement("strong");
      vTitle.textContent = `Verification Result: ${vRes.result_label}`;
      const vTime = document.createElement("span");
      vTime.className = "mono muted-sm";
      vTime.textContent = `Checked ${fmtUtc(vRes.checked_utc_ms)}`;
      vHead.append(vTitle, vTime);

      const vHashes = document.createElement("div");
      vHashes.className = "verify-hashes mono";
      const vh1 = document.createElement("div");
      vh1.textContent = `Baseline SHA-256: ${vRes.baseline_hash}`;
      const vh2 = document.createElement("div");
      vh2.textContent = `Current SHA-256:  ${vRes.observed_hash}`;
      vHashes.append(vh1, vh2);

      vCard.append(vHead, vHashes);
      pane.appendChild(vCard);
    }
  }

  async function previewFileRestore(fileId) {
    try {
      const p = await apiFetch(`/files/preview?file_id=${encodeURIComponent(fileId)}`);
      state.previewFileId = fileId;
      state.previewData = p;
      state.lastFilesSig = "";
      await loadFiles();
    } catch (err) {
      showGlobalError(err.message);
    }
  }

  function formatAuditSentence(r) {
    const actor = (r.actor || "system").toLowerCase();
    const actorLabel = actor === "operator" ? "Operator" : actor === "policy" ? "Auto-policy" : "Replay";
    const op = r.event_type || "action";

    if (op === "replay") return `${actorLabel} ingested fixture replay`;
    if (op === "incident_status") return `${actorLabel} updated incident status`;
    if (op === "auto_mode") return `${actorLabel} updated Auto Block setting`;
    if (op === "file_restore" || op === "restore") return `${actorLabel} restored baseline file`;
    if (op === "file_add") return `${actorLabel} imported monitored file`;
    if (op === "file_verify") return `${actorLabel} verified file recovery`;
    if (op === "containment_block" || op === "block") return `${actorLabel} applied IP containment block`;
    if (op === "containment_unblock" || op === "unblock") return `${actorLabel} released IP containment block`;
    return `${actorLabel} executed ${op}`;
  }

  async function loadAudit() {
    const scope = $("audit-scope-banner");
    scope.className = "scope-banner scope-info";
    scope.textContent = "Scope: All runs (chronological operator, policy, and simulated replay audit log).";

    const rows = await apiFetch("/audit");
    const sig = rows && rows.length > 0 ? `${rows.length}|${rows[0].audit_id}|${rows[0].created_utc_ms}` : "empty";
    if (sig === state.lastAuditSig) {
      return;
    }
    state.lastAuditSig = sig;

    const feed = $("audit-feed");
    feed.textContent = "";

    if (!rows || rows.length === 0) {
      const empty = document.createElement("div");
      empty.className = "empty-state";
      empty.textContent = "No audit records yet.";
      feed.appendChild(empty);
      return;
    }

    for (const r of rows) {
      const entry = document.createElement("article");
      entry.className = "audit-entry";

      const top = document.createElement("div");
      top.className = "audit-entry-top";

      const hl = document.createElement("div");
      hl.className = "audit-headline";

      const actorSpan = document.createElement("span");
      const actorKey = r.actor === "operator" || r.actor === "policy" ? r.actor : "replay";
      actorSpan.className = `actor-badge actor-${actorKey}`;
      actorSpan.textContent = r.actor || "system";

      const sentence = document.createElement("span");
      sentence.textContent = formatAuditSentence(r);

      const outcome = document.createElement("span");
      const ok = r.outcome === "succeeded";
      outcome.className = "state-pill " + (ok ? "st-ok" : "st-crit");
      outcome.textContent = r.outcome || "unknown";

      hl.append(actorSpan, sentence, outcome);

      const timeEl = document.createElement("span");
      timeEl.className = "mono muted-sm";
      timeEl.textContent = fmtUtc(r.created_utc_ms);

      top.append(hl, timeEl);

      const meta = document.createElement("div");
      meta.className = "audit-meta";
      const target = r.incident_id || r.file_id || "-";
      const tgtSpan = document.createElement("span");
      const tgtLbl = document.createElement("span");
      tgtLbl.textContent = "Target: ";
      const tgtVal = document.createElement("span");
      tgtVal.className = "mono";
      tgtVal.textContent = target;
      tgtSpan.append(tgtLbl, tgtVal);

      const verSpan = document.createElement("span");
      verSpan.textContent = `Verification: ${r.verification || "none"}`;

      const reasonSpan = document.createElement("span");
      reasonSpan.textContent = r.reason || "";

      meta.append(tgtSpan, verSpan, reasonSpan);

      const det = document.createElement("details");
      det.className = "panel-details audit-details";
      det.open = state.openAuditIds.has(r.audit_id);
      det.addEventListener("toggle", () => {
        if (det.open) state.openAuditIds.add(r.audit_id);
        else state.openAuditIds.delete(r.audit_id);
      });
      const sum = document.createElement("summary");
      sum.textContent = "Technical details & IDs";
      const body = document.createElement("div");
      body.className = "details-body mono muted-sm";
      const d1 = document.createElement("div");
      d1.textContent = `Action ID: ${r.action_id || "-"} · Audit ID: ${r.audit_id || "-"}`;
      const d2 = document.createElement("div");
      d2.textContent = `Detail: ${r.detail || "-"}`;
      body.append(d1, d2);
      det.append(sum, body);

      entry.append(top, meta, det);
      feed.appendChild(entry);
    }
  }

  async function updateAlertBadges() {
    try {
      const files = await apiFetch("/files");
      const hasChanged = files.some((f) => f.state === "modified" || f.state === "missing");
      $("nav-badge-files").classList.toggle("hidden", !hasChanged || state.activeView === "files");
      if (state.activeView !== "incidents") {
        $("nav-badge-incidents").classList.toggle("hidden", state.newIncidentIds.size === 0);
      } else {
        $("nav-badge-incidents").classList.add("hidden");
      }
    } catch (_) {}
  }

  async function refreshActiveView(force = false) {
    if ((state.pollInFlight && !force) || !state.token) return;
    if (state.pollInFlight && force) return;
    const myGen = state.pollGen;
    state.pollInFlight = true;
    try {
      const [health, runs] = await Promise.all([apiFetch("/health"), apiFetch("/runs")]);
      if (myGen !== state.pollGen) return;
      renderSensors(health);
      renderRuns(runs);
      if (state.activeView === "incidents") await loadIncidents(myGen);
      else if (state.activeView === "events") await loadEvents();
      else if (state.activeView === "files") await loadFiles();
      else if (state.activeView === "audit") await loadAudit();

      if (myGen !== state.pollGen) return;
      await updateAlertBadges();
      $("refresh-status").textContent = `Synced ${new Date().toLocaleTimeString()}`;
      showGlobalError("");
    } catch (e) {
      showGlobalError(`Console refresh error: ${e.message}`);
    } finally {
      state.pollInFlight = false;
    }
  }

  function switchView(view) {
    state.activeView = view;
    for (const btn of document.querySelectorAll(".nav-tab")) {
      btn.classList.toggle("active", btn.dataset.view === view);
    }
    for (const p of document.querySelectorAll(".view-panel")) {
      p.classList.toggle("hidden", p.id !== `view-${view}`);
    }
    refreshActiveView();
  }

  function lockConsole() {
    state.pollGen++;
    state.token = "";
    state.sessionId = "";
    state.sessionCode = "";
    state.actorDisplay = "";
    state.lastDetailSig = "";
    state.previewFileId = null;
    state.activityCursorSeq = 0;
    state.activityItems = [];
    state.activityBySeq.clear();
    if (state.pollTimer) {
      clearInterval(state.pollTimer);
      state.pollTimer = null;
    }
    $("token-input").value = "";
    $("defender-session-pill").classList.add("hidden");
    $("app-shell").classList.add("hidden");
    $("unlock-screen").classList.remove("hidden");
  }

  // Sensor popover toggle
  $("sensor-summary-btn").addEventListener("click", (e) => {
    e.stopPropagation();
    const pop = $("sensor-popover");
    const open = pop.classList.toggle("hidden") === false;
    $("sensor-summary-btn").setAttribute("aria-expanded", open ? "true" : "false");
  });

  document.addEventListener("click", (e) => {
    const pop = $("sensor-popover");
    if (!pop.classList.contains("hidden") && !e.target.closest(".sensor-wrap")) {
      pop.classList.add("hidden");
      $("sensor-summary-btn").setAttribute("aria-expanded", "false");
    }
  });

  // Keyboard shortcuts
  document.addEventListener("keydown", (e) => {
    if (!state.token) return;
    const tag = (e.target && e.target.tagName) || "";
    if (tag === "INPUT" || tag === "TEXTAREA" || tag === "SELECT") return;
    if (e.target && e.target.closest && e.target.closest(".tl-marker")) return;

    if (e.key === "1") switchView("incidents");
    else if (e.key === "2") switchView("events");
    else if (e.key === "3") switchView("files");
    else if (e.key === "4") switchView("audit");
    else if (state.activeView === "incidents" && state.incidentIds.length > 0 && (e.key === "ArrowDown" || e.key === "ArrowUp")) {
      e.preventDefault();
      const idx = state.incidentIds.indexOf(state.selectedIncidentId);
      const next = e.key === "ArrowDown"
        ? Math.min(state.incidentIds.length - 1, idx + 1)
        : Math.max(0, idx - 1);
      selectIncident(state.incidentIds[next]);
    }
  });

  $("unlock-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const tok = $("token-input").value.trim();
    const lbl = $("defender-label-input").value.trim();
    if (!tok) return;
    state.token = tok;
    $("unlock-error").classList.add("hidden");
    try {
      await apiFetch("/health");
      const sess = await apiFetch("/sessions/register", {
        method: "POST",
        body: { console_type: "defender", display_label: lbl }
      });
      state.sessionId = sess.session_id;
      state.sessionCode = sess.session_code;
      state.actorDisplay = sess.actor_display;
      const pill = $("defender-session-pill");
      pill.textContent = state.actorDisplay;
      pill.classList.remove("hidden");

      $("unlock-screen").classList.add("hidden");
      $("app-shell").classList.remove("hidden");
      await refreshActiveView();
      state.pollTimer = setInterval(refreshActiveView, 3000);
    } catch (err) {
      state.token = "";
      state.sessionId = "";
      $("unlock-error").textContent = err.message;
      $("unlock-error").classList.remove("hidden");
    }
  });

  // Live Console Activity & Layout controls
  $("btn-layout-split").addEventListener("click", () => setIncidentsLayout("split"));
  $("btn-layout-detail").addEventListener("click", () => setIncidentsLayout("detail"));
  $("btn-layout-activity").addEventListener("click", () => setIncidentsLayout("activity"));
  $("btn-act-scope-all").addEventListener("click", () => {
    state.activityScope = "all";
    renderLiveActivity();
  });
  $("btn-act-scope-inc").addEventListener("click", () => {
    if (!state.selectedIncidentId) return;
    state.activityScope = "incident";
    renderLiveActivity();
  });
  $("btn-act-pause").addEventListener("click", async () => {
    state.activityPaused = !state.activityPaused;
    $("btn-act-pause").textContent = state.activityPaused ? "Resume" : "Pause";
    if (!state.activityPaused) {
      await loadLiveActivity(true);
    } else {
      renderLiveActivity();
    }
  });
  $("act-filter-sev").addEventListener("change", renderLiveActivity);
  $("act-filter-actor").addEventListener("input", renderLiveActivity);

  // Add File workflow
  function resetAddFileForm() {
    state.addFileContent = "";
    $("add-file-form").reset();
    $("add-file-preview").value = "";
    $("add-file-size").textContent = "";
    $("add-file-error").classList.add("hidden");
  }

  $("btn-add-file").addEventListener("click", () => {
    resetAddFileForm();
    $("add-file-panel").classList.remove("hidden");
  });

  $("btn-add-file-cancel").addEventListener("click", () => {
    $("add-file-panel").classList.add("hidden");
    resetAddFileForm();
  });

  $("add-file-picker").addEventListener("change", async (e) => {
    const file = e.target.files && e.target.files[0];
    const errEl = $("add-file-error");
    errEl.classList.add("hidden");
    if (!file) {
      state.addFileContent = "";
      $("add-file-preview").value = "";
      $("add-file-size").textContent = "";
      return;
    }
    if (file.size > 16384) {
      errEl.textContent = `Selected file is too large (${file.size} bytes; max 16384 bytes).`;
      errEl.classList.remove("hidden");
      state.addFileContent = "";
      return;
    }
    try {
      const buf = await file.arrayBuffer();
      const bytes = new Uint8Array(buf);
      for (let i = 0; i < bytes.length; i++) {
        if (bytes[i] === 0) {
          throw new Error("Binary files are not supported (plain text files only).");
        }
      }
      const text = new TextDecoder("utf-8", { fatal: true }).decode(bytes);
      state.addFileContent = text;
      $("add-file-preview").value = text;
      $("add-file-size").textContent = `(${bytes.length} bytes)`;
      const suggestedId = file.name.replace(/[^a-zA-Z0-9._-]/g, "-").replace(/^[^a-zA-Z0-9]+/, "").slice(0, 64);
      if (!$("add-file-id").value) $("add-file-id").value = suggestedId;
      if (!$("add-file-display").value) $("add-file-display").value = file.name.slice(0, 80);
    } catch (err) {
      state.addFileContent = "";
      errEl.textContent = err.message || "Unsupported file: must be valid UTF-8 plain text.";
      errEl.classList.remove("hidden");
    }
  });

  $("add-file-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const errEl = $("add-file-error");
    errEl.classList.add("hidden");

    const fileId = $("add-file-id").value.trim();
    const displayName = $("add-file-display").value.trim();
    const description = $("add-file-purpose").value.trim();
    const confirmBaseline = $("add-file-confirm").checked;

    if (!fileId || !displayName || !description) {
      errEl.textContent = "Managed file name, display name, and purpose are required.";
      errEl.classList.remove("hidden");
      return;
    }
    if (!confirmBaseline) {
      errEl.textContent = "Please confirm that the starting contents are the trusted baseline.";
      errEl.classList.remove("hidden");
      return;
    }
    if (!state.addFileContent && !$("add-file-picker").files.length) {
      errEl.textContent = "Please select a local text file first.";
      errEl.classList.remove("hidden");
      return;
    }

    try {
      const res = await apiFetch("/files/add", {
        method: "POST",
        body: {
          file_id: fileId,
          display_name: displayName,
          description,
          content: state.addFileContent,
          confirm_baseline: true
        }
      });
      $("add-file-panel").classList.add("hidden");
      resetAddFileForm();
      state.selectedFileId = res.file_id;
      state.addFileNotice = `Imported ${res.file_id} — monitoring managed copy at ${res.path}`;
      state.lastFilesSig = "";
      await loadFiles();
    } catch (err) {
      errEl.textContent = err.message;
      errEl.classList.remove("hidden");
    }
  });

  $("btn-lock-console").addEventListener("click", lockConsole);

  for (const btn of document.querySelectorAll(".nav-tab")) {
    btn.addEventListener("click", () => switchView(btn.dataset.view));
  }

  $("global-run-select").addEventListener("change", (e) => {
    state.pollGen++;
    state.selectedRunId = e.target.value;
    state.selectedIncidentId = null;
    state.selectedHistBin = null;
    state.lastDetailSig = "";
    refreshActiveView();
  });

  $("inc-filter-sev").addEventListener("change", refreshActiveView);
  $("inc-filter-status").addEventListener("change", refreshActiveView);
  $("evt-filter-apply").addEventListener("click", () => {
    state.selectedHistBin = null;
    refreshActiveView();
  });
  $("evt-filter-reset").addEventListener("click", () => {
    $("evt-filter-sensor").value = "";
    $("evt-filter-type").value = "";
    $("evt-filter-user").value = "";
    $("evt-filter-ip").value = "";
    state.selectedHistBin = null;
    refreshActiveView();
  });
  $("btn-clear-time-filter").addEventListener("click", () => {
    state.selectedHistBin = null;
    renderEventsHistogram(state.eventsRows);
    renderEventsTable(state.eventsRows);
  });

  $("btn-run-replay").addEventListener("click", async () => {
    const fixture = $("replay-fixture-select").value;
    if (!fixture) return;
    try {
      const res = await apiFetch("/replay", { method: "POST", body: { fixture_name: fixture } });
      state.pollGen++;
      state.selectedRunId = res.run_id;
      state.selectedIncidentId = null;
      state.selectedHistBin = null;
      state.lastDetailSig = "";
      await refreshActiveView();
    } catch (err) {
      showGlobalError(err.message);
    }
  });

  $("auto-mode-toggle").addEventListener("change", async (e) => {
    try {
      await apiFetch("/auto-mode", { method: "POST", body: { enabled: e.target.checked } });
      await refreshActiveView();
    } catch (err) {
      showGlobalError(err.message);
    }
  });
})();

(() => {
  "use strict";

  const state = {
    token: "",
    sessionId: "",
    sessionCode: "",
    displayLabel: "",
    actorDisplay: "",
    flow: null,
    files: [],
    exercises: []
  };

  const $ = (id) => document.getElementById(id);

  function nowHms() {
    return new Date().toTimeString().slice(0, 8);
  }

  function appendLine(text, cls = "term-info", echoPrompt = null) {
    const log = $("terminal-log");
    const div = document.createElement("div");
    div.className = `term-line ${cls}`;
    if (echoPrompt) {
      const p = document.createElement("span");
      p.className = "term-prompt-echo";
      p.textContent = echoPrompt;
      div.appendChild(p);
      div.appendChild(document.createTextNode(text));
    } else {
      div.textContent = text;
    }
    log.appendChild(div);
    log.scrollTop = log.scrollHeight;
  }

  function recordActivity(text) {
    const list = $("lab-activity-list");
    const row = document.createElement("div");
    row.className = "activity-row";
    row.textContent = `${nowHms()} ${text}`;
    list.prepend(row);
  }

  function setPrompt(label) {
    $("terminal-prompt").textContent = label;
  }

  function hideEditor() {
    $("lab-editor-panel").classList.add("hidden");
    $("lab-editor-textarea").value = "";
  }

  function resetFlow() {
    state.flow = null;
    hideEditor();
    setPrompt("argus-lab>");
    $("terminal-input").placeholder = "Type a command (e.g. help, files, edit demo-passwd) or click an exercise";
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
      const err = new Error(payload.error || `Request failed (${res.status})`);
      err.status = res.status;
      throw err;
    }
    return payload.data;
  }

  async function reportClientActivity(actionKind, commandText, target, outcome, reason) {
    if (!state.token || !state.sessionId) return;
    try {
      await apiFetch("/activity/client", {
        method: "POST",
        body: {
          action_kind: actionKind,
          command_text: commandText,
          target: target || "",
          outcome: outcome || "Completed",
          severity_reason: reason || ""
        }
      });
    } catch (_) {}
  }

  function updateSessionChip() {
    $("lab-session-display").textContent = state.actorDisplay || state.sessionCode || "Lab session";
  }

  function renderNumberedContent(content) {
    const lines = (content || "").split("\n");
    lines.forEach((line, idx) => {
      appendLine(`${String(idx + 1).padStart(3, " ")} | ${line}`, "term-info");
    });
  }

  function renderDiffLines(diffExcerpt) {
    if (!diffExcerpt) {
      appendLine("(No line differences — content matches current file on disk.)", "term-muted");
      return;
    }
    for (const line of diffExcerpt.split("\n")) {
      if (line.startsWith("+") && !line.startsWith("+++")) {
        appendLine(line, "term-diff-add");
      } else if (line.startsWith("-") && !line.startsWith("---")) {
        appendLine(line, "term-diff-del");
      } else {
        appendLine(line, "term-muted");
      }
    }
  }

  async function previewAndPromptConfirm(flow) {
    const body = {
      file_id: flow.file_id,
      operation: flow.operation,
      group: flow.group,
      member: flow.member,
      setting_key: flow.setting_key,
      setting_val: flow.setting_val,
      new_content: flow.new_content,
      operation_id: flow.operation_id,
      command_label: flow.command_label
    };
    const prev = await apiFetch("/lab/preview", { method: "POST", body });
    flow.expected_hash = prev.base_hash;
    flow.operation_id = prev.operation_id || flow.operation_id;
    flow.step = "confirm";
    hideEditor();

    if (flow.operation === "save_unchanged") {
      appendLine(`File: ${prev.file_id} (${prev.path})`, "term-muted");
      appendLine("Proposed write: identical bytes (no content change)", "term-info");
      setPrompt("Save unchanged bytes? [y/N]:");
      $("terminal-input").placeholder = "Type y to save or n to cancel";
    } else if (flow.operation === "text_replace") {
      appendLine(`Preview diff for ${prev.file_id} (${prev.path}):`, "term-muted");
      renderDiffLines(prev.diff_excerpt);
      if (prev.unchanged) {
        appendLine("Note: proposed text matches the current file on disk.", "term-warn");
      }
      setPrompt("Save this change? [y/N]:");
      $("terminal-input").placeholder = "Type y to save or n to cancel";
    } else {
      appendLine(`File: ${prev.file_id}`, "term-muted");
      appendLine(`Current:  ${prev.current_line || "(not set)"}`, "term-diff-del");
      appendLine(`Proposed: ${prev.proposed_line}`, "term-diff-add");
      if (prev.unchanged) {
        appendLine("Note: proposed line already matches current file.", "term-warn");
      }
      setPrompt("Save this change? [y/N]:");
      $("terminal-input").placeholder = "Type y to save or n to cancel";
    }
    $("terminal-input").focus();
  }

  async function openTextEditorFlow(fileId, opts = {}) {
    const shown = await apiFetch(`/lab/show?file_id=${encodeURIComponent(fileId)}&record=1`);
    appendLine(`--- ${shown.file_id} (${shown.path}) [sha256: ${shown.sha256.slice(0, 12)}...] ---`, "term-muted");
    renderNumberedContent(shown.content);

    let initialText = shown.content || "";
    if (typeof opts.transformContent === "function") {
      initialText = opts.transformContent(initialText);
    }

    state.flow = {
      operation: "text_replace",
      file_id: shown.file_id,
      new_content: initialText,
      expected_hash: shown.sha256,
      command_label: opts.commandLabel || `edit ${shown.file_id}`,
      onAfterSave: opts.onAfterSave || null,
      step: "editing"
    };

    $("lab-editor-title").textContent = `Editing ${shown.file_id} (${shown.path})`;
    $("lab-editor-hint").textContent = opts.hint || "Modify contents below, then click Preview Diff (Ctrl+Enter) or Cancel (Esc)";
    $("lab-editor-textarea").value = initialText;
    $("lab-editor-panel").classList.remove("hidden");
    setPrompt(`Editing ${shown.file_id} (use editor above or type cancel):`);
    $("terminal-input").placeholder = "Use the editor above, or type cancel to abort";
    $("lab-editor-textarea").focus();
  }

  async function startGroupExercise(cmdLabel = "edit demo-group") {
    resetFlow();
    appendLine(cmdLabel, "term-cmd", "argus-lab>");
    state.flow = {
      operation: "group_add",
      file_id: "demo-group",
      group: "lab-reviewers",
      member: "",
      command_label: cmdLabel,
      step: "ask_group"
    };
    setPrompt("Group to edit [lab-reviewers]:");
    $("terminal-input").placeholder = "Press Enter for lab-reviewers or type a group";
    $("terminal-input").focus();
  }

  async function startProfileExercise(opts = {}) {
    resetFlow();
    const cmdLabel = opts.commandLabel || "edit demo-profile";
    appendLine(cmdLabel, "term-cmd", "argus-lab>");
    state.flow = {
      operation: "profile_set",
      file_id: "demo-profile",
      setting_key: opts.defaultKey || "LAB_BANNER",
      setting_val: "",
      default_val: opts.defaultVal || "",
      command_label: cmdLabel,
      onAfterSave: opts.onAfterSave || null,
      step: "ask_key"
    };
    const defKey = state.flow.setting_key;
    setPrompt(`Setting to edit [${defKey}]:`);
    $("terminal-input").placeholder = `Press Enter for ${defKey} or type LAB_LOG_LEVEL / LAB_TIMEOUT`;
    $("terminal-input").focus();
  }

  async function startUnchangedExercise(fid = "demo-group") {
    resetFlow();
    appendLine(`save-unchanged ${fid}`, "term-cmd", "argus-lab>");
    state.flow = {
      operation: "save_unchanged",
      file_id: fid,
      command_label: `save-unchanged ${fid}`,
      step: "preview"
    };
    try {
      await previewAndPromptConfirm(state.flow);
    } catch (err) {
      appendLine(`Error: ${err.message}`, "term-err");
      resetFlow();
    }
  }

  async function runProbeExercise() {
    resetFlow();
    appendLine("probe", "term-cmd", "argus-lab>");
    appendLine("Connecting to isolated SSH decoy (192.0.2.10:2222)...", "term-muted");
    try {
      const res = await apiFetch("/lab/probe", { method: "POST", body: {} });
      appendLine(`Decoy replied (rc=${res.rc}): ${res.banner || "(no banner)"}`, "term-ok");
      recordActivity("Contacted SSH decoy");
    } catch (err) {
      appendLine(`Decoy unavailable: ${err.message}`, "term-warn");
      recordActivity("SSH decoy probe unavailable");
    }
  }

  async function runReplayExercise(ex) {
    resetFlow();
    appendLine(ex.command || `exercise ${ex.id}`, "term-cmd", "argus-lab>");
    appendLine(`Running ${ex.title} (${ex.kind_label})...`, "term-muted");
    try {
      const res = await apiFetch("/lab/exercise-replay", {
        method: "POST",
        body: { exercise_id: ex.id }
      });
      appendLine(`Replay run ${res.run_id} completed in clean scope (${res.history_scope}).`, "term-ok");
      for (const inc of (res.incidents || [])) {
        appendLine(`  Incident ${inc.incident_id}: ${inc.title} [risk=${inc.risk_score}, conf=${inc.confidence_score}, sev=${inc.severity}]`, "term-info");
      }
      recordActivity(`${ex.title} (${res.run_id})`);
    } catch (err) {
      appendLine(`Replay exercise failed: ${err.message}`, "term-err");
    }
  }

  async function executeExercise(ex, fromRail = false) {
    if (!ex) return;
    if (fromRail) {
      reportClientActivity("exercise_select", `Selected ${ex.title}`, (ex.targets || []).join(", "), "Opened", `Opened ${ex.kind_label}: ${ex.title}`);
    }

    if (ex.action === "guided_group") {
      await startGroupExercise(ex.command);
      return;
    }
    if (ex.action === "guided_profile") {
      await startProfileExercise({ commandLabel: ex.command });
      return;
    }
    if (ex.action === "save_unchanged") {
      await startUnchangedExercise((ex.targets && ex.targets[0]) || "demo-group");
      return;
    }
    if (ex.action === "probe") {
      await runProbeExercise();
      return;
    }
    if (ex.action === "replay_exercise") {
      await runReplayExercise(ex);
      return;
    }
    if (ex.action === "prepared_append") {
      resetFlow();
      const target = ex.targets[0];
      appendLine(ex.command, "term-cmd", "argus-lab>");
      appendLine(`Prepared ${ex.title} on ${target}. Inspect or adjust the proposed line below:`, "term-muted");
      try {
        await openTextEditorFlow(target, {
          commandLabel: ex.command,
          hint: "Review or customize the prepared entry, then click Preview Diff",
          transformContent: (cur) => {
            const line = ex.prepared_line || "";
            if (!line || cur.includes(line)) return cur;
            const sep = cur.endsWith("\n") || cur === "" ? "" : "\n";
            return `${cur}${sep}${line}\n`;
          }
        });
      } catch (err) {
        appendLine(`Error: ${err.message}`, "term-err");
        resetFlow();
      }
      return;
    }
    if (ex.action === "prepared_replace") {
      resetFlow();
      const target = ex.targets[0];
      appendLine(ex.command, "term-cmd", "argus-lab>");
      appendLine(`Prepared ${ex.title} on ${target}. Inspect or adjust the change below:`, "term-muted");
      try {
        await openTextEditorFlow(target, {
          commandLabel: ex.command,
          hint: "Inspect or modify the service description, then click Preview Diff",
          transformContent: (cur) => {
            if (ex.find_text && cur.includes(ex.find_text)) {
              return cur.replace(ex.find_text, ex.replace_text);
            }
            const sep = cur.endsWith("\n") || cur === "" ? "" : "\n";
            return `${cur}${sep}${ex.replace_text || ""}\n`;
          }
        });
      } catch (err) {
        appendLine(`Error: ${err.message}`, "term-err");
        resetFlow();
      }
      return;
    }
    if (ex.action === "two_files_sequence") {
      appendLine(ex.command, "term-cmd", "argus-lab>");
      appendLine("Exercise 4 — Step 1 of 2: Save a setting change in demo-profile.", "term-warn");
      await startProfileExercise({
        commandLabel: "exercise ex-two-files (step 1: demo-profile)",
        defaultKey: ex.step1_key || "LAB_BANNER",
        defaultVal: ex.step1_val || "two-file-demo",
        onAfterSave: async () => {
          appendLine("Exercise 4 — Step 2 of 2: Now save a host entry in demo-hosts under the same session.", "term-warn");
          try {
            await openTextEditorFlow("demo-hosts", {
              commandLabel: "exercise ex-two-files (step 2: demo-hosts)",
              hint: "Step 2: Review or customize the demo-hosts addition, then click Preview Diff",
              transformContent: (cur) => {
                const line = ex.step2_line || "198.51.100.99 demo-staging.example.invalid";
                if (cur.includes(line)) return cur;
                const sep = cur.endsWith("\n") || cur === "" ? "" : "\n";
                return `${cur}${sep}${line}\n`;
              }
            });
          } catch (err) {
            appendLine(`Error starting Step 2: ${err.message}`, "term-err");
            resetFlow();
          }
        }
      });
    }
  }

  function renderExerciseRail() {
    const coreEl = $("rail-core-list");
    const classEl = $("rail-classroom-list");
    coreEl.textContent = "";
    classEl.textContent = "";

    for (const ex of state.exercises) {
      const btn = document.createElement("button");
      btn.type = "button";
      btn.id = `btn-${ex.id}`;
      btn.className = "rail-btn" + (ex.kind === "replay" ? " rail-replay" : "");

      const top = document.createElement("div");
      top.className = "rail-btn-top";
      const title = document.createElement("span");
      title.className = "rail-btn-title";
      title.textContent = ex.title;
      const tag = document.createElement("span");
      tag.className = "rail-kind-tag " + (ex.kind === "replay" ? "kind-replay" : "kind-live");
      tag.textContent = ex.kind_label;
      top.append(title, tag);

      const desc = document.createElement("span");
      desc.className = "rail-btn-desc";
      desc.textContent = ex.description;

      const sub = document.createElement("span");
      sub.className = "rail-btn-sub mono";
      sub.textContent = `${ex.command} · ${(ex.targets || []).join(", ")}`;

      btn.append(top, desc, sub);
      btn.addEventListener("click", () => executeExercise(ex, true));

      if (ex.group === "core") coreEl.appendChild(btn);
      else classEl.appendChild(btn);
    }
  }

  async function cancelActiveEdit(reasonText = "Cancelled — no changes written.") {
    const tgt = (state.flow && state.flow.file_id) || "";
    if (state.flow) {
      await reportClientActivity("edit_cancel", `Cancelled edit${tgt ? ` on ${tgt}` : ""}`, tgt, "Cancelled", "Operator cancelled edit before saving");
    }
    appendLine(reasonText, "term-warn");
    resetFlow();
    $("terminal-input").focus();
  }

  async function handleFlowInput(raw) {
    const flow = state.flow;
    const val = raw.trim();

    if (val.toLowerCase() === "cancel" && flow.step !== "confirm") {
      await cancelActiveEdit();
      return;
    }

    if (flow.step === "editing") {
      appendLine("Use 'Preview Diff' in the editor above or type 'cancel' to abort.", "term-muted");
      return;
    }

    if (flow.step === "ask_group") {
      flow.group = val || "lab-reviewers";
      appendLine(flow.group, "term-info", "Group to edit [lab-reviewers]:");
      flow.step = "ask_member";
      setPrompt("Fictional member to add:");
      $("terminal-input").placeholder = "Type a fictional username (e.g. prof_sharma)";
      return;
    }

    if (flow.step === "ask_member") {
      if (!val) {
        await cancelActiveEdit("Cancelled (empty username).");
        return;
      }
      flow.member = val;
      appendLine(flow.member, "term-info", "Fictional member to add:");
      try {
        await previewAndPromptConfirm(flow);
      } catch (err) {
        appendLine(`Error: ${err.message}`, "term-err");
        resetFlow();
      }
      return;
    }

    if (flow.step === "ask_key") {
      const defK = flow.setting_key || "LAB_BANNER";
      flow.setting_key = val || defK;
      appendLine(flow.setting_key, "term-info", `Setting to edit [${defK}]:`);
      flow.step = "ask_val";
      const defV = flow.default_val || "";
      setPrompt(defV ? `New value [${defV}]:` : "New value:");
      $("terminal-input").placeholder = defV ? `Press Enter for ${defV} or type a new value` : "Type a new value (e.g. exam-mode)";
      return;
    }

    if (flow.step === "ask_val") {
      const finalVal = val || flow.default_val || "";
      if (!finalVal) {
        await cancelActiveEdit("Cancelled (empty value).");
        return;
      }
      flow.setting_val = finalVal;
      appendLine(flow.setting_val, "term-info", $("terminal-prompt").textContent);
      try {
        await previewAndPromptConfirm(flow);
      } catch (err) {
        appendLine(`Error: ${err.message}`, "term-err");
        resetFlow();
      }
      return;
    }

    if (flow.step === "confirm") {
      const promptEcho = $("terminal-prompt").textContent;
      appendLine(val || "N", "term-info", promptEcho);
      if (val.toLowerCase() !== "y" && val.toLowerCase() !== "yes") {
        await cancelActiveEdit("Cancelled — no changes written.");
        return;
      }
      try {
        const res = await apiFetch("/lab/apply", {
          method: "POST",
          body: {
            file_id: flow.file_id,
            operation: flow.operation,
            group: flow.group,
            member: flow.member,
            setting_key: flow.setting_key,
            setting_val: flow.setting_val,
            new_content: flow.new_content,
            expected_hash: flow.expected_hash,
            operation_id: flow.operation_id,
            command_label: flow.command_label
          }
        });
        const t = nowHms();
        appendLine(`Saved ${res.file_id} at ${t} (${res.path})`, "term-ok");
        recordActivity(flow.operation === "save_unchanged" ? `Saved unchanged ${res.file_id}` : `Saved ${res.file_id}`);
        const nextFn = flow.onAfterSave;
        resetFlow();
        if (typeof nextFn === "function") {
          await nextFn();
        }
      } catch (err) {
        if (err.status === 409) {
          appendLine("Conflict: file changed on disk during preview! Loading latest version for review...", "term-warn");
          try {
            if (flow.operation === "text_replace") {
              await openTextEditorFlow(flow.file_id, {
                commandLabel: flow.command_label,
                hint: "CONFLICT: File changed on disk. Review latest contents below and edit again.",
                onAfterSave: flow.onAfterSave
              });
            } else {
              await previewAndPromptConfirm(flow);
            }
          } catch (err2) {
            appendLine(`Error: ${err2.message}`, "term-err");
            resetFlow();
          }
        } else {
          appendLine(`Save failed: ${err.message}`, "term-err");
          resetFlow();
        }
      }
    }
  }

  async function runCommand(raw) {
    const trimmed = raw.trim();
    if (!trimmed) return;
    appendLine(trimmed, "term-cmd", "argus-lab>");

    const parts = trimmed.split(/\s+/);
    const cmd = parts[0].toLowerCase();
    const arg1 = parts[1] || "";

    if (cmd === "help") {
      reportClientActivity("ui_help", "help", "", "Displayed", "Displayed available Lab Console commands");
      appendLine("Available commands:", "term-info");
      appendLine("  files                  List all registered monitored files", "term-muted");
      appendLine("  show <file_id>         Print current file contents", "term-muted");
      appendLine("  edit <file_id>         Edit any registered monitored text file", "term-muted");
      appendLine("  save-unchanged [file]  Write identical bytes (default: demo-group)", "term-muted");
      appendLine("  exercise <id>          Run a catalog exercise (e.g. ex-passwd, ex-returning-ip)", "term-muted");
      appendLine("  probe                  Make one benign connection to SSH decoy", "term-muted");
      appendLine("  clear                  Clear terminal output (preserves activity history)", "term-muted");
      return;
    }

    if (cmd === "clear") {
      reportClientActivity("ui_clear", "clear", "", "Cleared", "Cleared Lab terminal display (activity history preserved)");
      $("terminal-log").textContent = "";
      return;
    }

    if (cmd === "files") {
      try {
        const files = await apiFetch("/lab/files?record=1");
        state.files = files;
        for (const f of files) {
          const originTag = f.display_name && f.display_name !== f.file_id ? ` [${f.display_name}]` : "";
          appendLine(`  ${f.file_id.padEnd(22)} ${f.description}${originTag}`, "term-info");
        }
      } catch (err) {
        appendLine(`Error: ${err.message}`, "term-err");
      }
      return;
    }

    if (cmd === "show") {
      if (!arg1) {
        appendLine("Usage: show <file_id> (example: show demo-group)", "term-warn");
        return;
      }
      try {
        const res = await apiFetch(`/lab/show?file_id=${encodeURIComponent(arg1)}&record=1`);
        appendLine(`--- ${res.file_id} (${res.path}) ---`, "term-muted");
        renderNumberedContent(res.content);
      } catch (err) {
        appendLine(`Error: ${err.message}`, "term-err");
      }
      return;
    }

    if (cmd === "edit") {
      if (!arg1) {
        appendLine("Usage: edit <file_id> (run 'files' to list available files)", "term-warn");
        return;
      }
      if (arg1 === "demo-group") {
        await startGroupExercise("edit demo-group");
        return;
      }
      if (arg1 === "demo-profile") {
        await startProfileExercise({ commandLabel: "edit demo-profile" });
        return;
      }
      try {
        await openTextEditorFlow(arg1, { commandLabel: `edit ${arg1}` });
      } catch (err) {
        appendLine(`Error: ${err.message}`, "term-err");
        resetFlow();
      }
      return;
    }

    if (cmd === "save-unchanged") {
      await startUnchangedExercise(arg1 || "demo-group");
      return;
    }

    if (cmd === "exercise") {
      if (!arg1) {
        appendLine("Available exercises:", "term-info");
        for (const ex of state.exercises) {
          appendLine(`  ${ex.id.padEnd(18)} [${ex.kind_label}] ${ex.title}`, "term-muted");
        }
        return;
      }
      const found = state.exercises.find((e) => e.id === arg1);
      if (!found) {
        appendLine(`Unknown exercise '${arg1}'. Type 'exercise' to list IDs.`, "term-warn");
        return;
      }
      await executeExercise(found, false);
      return;
    }

    if (cmd === "probe") {
      await runProbeExercise();
      return;
    }

    appendLine(`Unknown command '${cmd}'. Type 'help' to see available commands.`, "term-warn");
  }

  $("btn-editor-preview").addEventListener("click", async () => {
    if (!state.flow || state.flow.step !== "editing") return;
    state.flow.new_content = $("lab-editor-textarea").value;
    try {
      await previewAndPromptConfirm(state.flow);
    } catch (err) {
      appendLine(`Preview error: ${err.message}`, "term-err");
      resetFlow();
    }
  });

  $("btn-editor-cancel").addEventListener("click", () => cancelActiveEdit());

  $("lab-editor-textarea").addEventListener("keydown", async (e) => {
    if ((e.ctrlKey || e.metaKey) && e.key === "Enter") {
      e.preventDefault();
      $("btn-editor-preview").click();
    } else if (e.key === "Escape") {
      e.preventDefault();
      await cancelActiveEdit();
    }
  });

  $("terminal-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const input = $("terminal-input");
    const val = input.value;
    input.value = "";
    if (state.flow) {
      await handleFlowInput(val);
    } else {
      await runCommand(val);
    }
  });

  $("lab-terminal").addEventListener("click", (e) => {
    if (e.target.closest("#lab-editor-panel")) return;
    $("terminal-input").focus();
  });

  $("btn-lab-rename").addEventListener("click", async () => {
    if (!state.token || !state.sessionId) return;
    const nextLbl = window.prompt("Enter optional display label for this Lab session (e.g. Professor):", state.displayLabel || "");
    if (nextLbl === null) return;
    try {
      const res = await apiFetch("/sessions/label", {
        method: "POST",
        body: { session_id: state.sessionId, display_label: nextLbl.trim() }
      });
      state.displayLabel = res.display_label || "";
      state.actorDisplay = res.actor_display;
      updateSessionChip();
      recordActivity(`Session label: ${state.actorDisplay}`);
    } catch (err) {
      appendLine(`Label update failed: ${err.message}`, "term-err");
    }
  });

  $("btn-lab-lock").addEventListener("click", () => {
    state.token = "";
    state.sessionId = "";
    state.sessionCode = "";
    state.displayLabel = "";
    state.actorDisplay = "";
    resetFlow();
    $("lab-token-input").value = "";
    $("lab-shell").classList.add("hidden");
    $("lab-unlock-screen").classList.remove("hidden");
  });

  $("lab-unlock-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const tok = $("lab-token-input").value.trim();
    const lbl = $("lab-label-input").value.trim();
    if (!tok) return;
    state.token = tok;
    $("lab-unlock-error").classList.add("hidden");
    try {
      const [files, exercises, health, sess] = await Promise.all([
        apiFetch("/lab/files"),
        apiFetch("/lab/exercises"),
        apiFetch("/health"),
        apiFetch("/sessions/register", {
          method: "POST",
          body: { console_type: "lab", display_label: lbl }
        })
      ]);
      state.files = files || [];
      state.exercises = exercises || [];
      state.sessionId = sess.session_id;
      state.sessionCode = sess.session_code;
      state.displayLabel = sess.display_label || "";
      state.actorDisplay = sess.actor_display;

      updateSessionChip();
      renderExerciseRail();

      const netBanner = $("lab-netlab-banner");
      if (health && !health.netlab_available) {
        netBanner.textContent = `Isolated network lab unavailable (${health.netlab_detail || "rootless namespace unsupported"}). File and replay exercises remain fully usable.`;
        netBanner.classList.remove("hidden");
      } else {
        netBanner.classList.add("hidden");
      }

      $("lab-unlock-screen").classList.add("hidden");
      $("lab-shell").classList.remove("hidden");
      $("terminal-log").textContent = "";
      appendLine(`ARGUS Classroom Lab Console ready (${state.actorDisplay}).`, "term-ok");
      appendLine(`Monitoring ${state.files.length} files under ~/argus-lab/monitored/. Type 'help' or choose an exercise on the left.`, "term-muted");
      $("terminal-input").focus();
    } catch (err) {
      state.token = "";
      state.sessionId = "";
      $("lab-unlock-error").textContent = err.message;
      $("lab-unlock-error").classList.remove("hidden");
    }
  });
})();

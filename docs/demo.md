# ARGUS — Five-Minute Classroom Demonstration Walkthrough

This walkthrough uses **two browser tabs side-by-side at `1366×768`**:
- **Tab 1 — Classroom Lab Console** (`http://127.0.0.1:8080/lab.html` or `/lab`), operated by the **Professor** (unlocked with session label `Professor`).
- **Tab 2 — Defender Console** (`http://127.0.0.1:8080/`), watched by a **Teammate** (unlocked with session label `Teammate`).

Each step lists **Professor (Lab Console)**, **Teammate (Defender Console)**, and **What It Demonstrates**.

---

## Startup Commands & Unlock

```bash
cd /home/granth-kali/Desktop/Project
./bin/argus doctor
./bin/argus init
./bin/argus start
./bin/argus token
```

1. Open **Tab 2 (`http://127.0.0.1:8080/`)**, paste the token from `./bin/argus token`, enter optional Session Label `Teammate`, and click **Unlock Console**. Leave **Incidents (`1`)** in **Split (Incidents + Live Activity)** mode.
2. Open **Tab 1 (`http://127.0.0.1:8080/lab.html`)**, paste the same token, enter Session Label `Professor`, and click **Unlock Lab Console**.
3. If the host kernel or sandbox restricts rootless network namespaces, the Lab Console displays an informational banner while all file and replay exercises remain usable.

---

## 0:00 – 1:15 | Manual File Edit & Live Console Activity

1. **Professor (Lab Console):**
   - Run `files` to confirm all monitored demonstration files are listed, then type `edit demo-passwd` (or click **1. Unexpected account entry** in the left rail).
   - Inspect the current contents, add or customize a fictional account line (for example, `guest-audit:x:2099:2099:Classroom Guest Audit:/home/guest-audit:/bin/bash`), click **Preview Diff**, review the `-`/`+` lines, and type `y` at `Save this change? [y/N]:`.
2. **Teammate (Defender Console — Incidents + Live Console Activity):**
   - Even while the incident queue is initially empty, **Live Console Activity** shows `Professor · Lab session 01` running `files` (`Info · Listed`), `show demo-passwd` (`Info · Viewed`), `Previewed` (`Info`), and `Saved` (`Info`).
   - Within ~3 seconds, `inotifywait` independently detects the disk change, raises a `file` incident (`65/95 · HIGH`) for `demo-passwd`, and appends a **Dangerous** (`red`) watcher row linked to the Lab save's `operation_id` and resulting SHA-256 hash.
3. **What It Demonstrates:**
   - The Lab Console writes only to the managed lab copy (`~/argus-lab/monitored/demo-passwd`) and never generates alerts directly.
   - Live Console Activity separates operator actions (`Info`) from confirmed sensor evidence (`Dangerous`) and proves attribution via SHA-256 without guessing.

---

## 1:15 – 2:30 | Diff Inspection, Approved Restore & Verify Recovery

1. **Professor (Lab Console):**
   - Run `save-unchanged demo-group` and confirm `y` (writes identical bytes).
   - Optionally open a Linux terminal and append `# external edit` to `~/argus-lab/monitored/demo-hosts` (or run **3. Service configuration drift** on `demo-app.service`).
2. **Teammate (Defender Console):**
   - Switch to **File Integrity (`3`)** and select `demo-passwd` (sorted to the top as **MODIFIED**).
   - Click **Review changes** to inspect the exact added line in the line-numbered unified diff, then click **Approve restore**.
   - Click **Verify Recovery** right beside **Review changes** and **Approve restore** to trigger a fresh backend SHA-256 comparison.
   - Observe the **Verification Result** card showing **Recovery verified.**, the UTC check timestamp, and both matching SHA-256 hashes. (Click **Verify Recovery** on an untouched file such as `demo-app.conf` to observe **Matches baseline.**)
   - Notice in **Live Console Activity** that `save-unchanged demo-group` logged `Saved unchanged` (`Info`) with **zero** new divergence incidents, while any unattributed terminal edit displays **External change · actor unknown** (`Dangerous`).
3. **What It Demonstrates:**
   - Two-step hash-checked atomic restoration returns the managed copy to its pinned baseline without overwriting the baseline itself.
   - On-demand **Verify Recovery** leaves files untouched and accurately distinguishes `Matches baseline.`, `Recovery verified.`, and post-restore tampering.

---

## 2:30 – 3:15 | Optional: Add File & Immediate Two-Console Sync

1. **Teammate (Defender Console — File Integrity):**
   - Click **+ Add File**, choose a small local plain-text file (<= 16 KiB), enter a display name and purpose, confirm the starting contents are the trusted baseline, and click **Import & Pin Baseline**.
   - Observe the exact managed path (`~/argus-lab/monitored/<file_id>`) and **Matches baseline.** when clicking **Verify Recovery**.
2. **Professor (Lab Console):**
   - Type `files` and `edit <new_file_id>` immediately—without restarting ARGUS—to edit the newly imported file and see the watcher detect it.
3. **What It Demonstrates:**
   - Dynamic file registration persists across restarts (`./bin/argus stop && ./bin/argus start`) and updates both consoles and the live `inotifywait` watcher immediately.

---

## 3:15 – 5:00 | Objective 4: Returning Source IP vs. Fresh Source IP

1. **Professor (Lab Console):**
   - Click **5. Returning source IP** (or type `exercise ex-returning-ip`). This replays two spaced qualifying episodes (5 failed logins + 1 success for `deploy`, spaced > 120s apart) from example IP `198.51.100.77` inside a fresh, isolated replay history scope.
   - Next, click **6. Same behavior, fresh IP** (or type `exercise ex-fresh-ip`). This replays the exact same 6-event pattern from `203.0.113.77` with zero prior history.
2. **Teammate (Defender Console — Incidents):**
   - Select the **first** `198.51.100.77` incident: **IP Reputation Context** displays `Current evidence 55 + IP history +0 = final risk 55` (`MEDIUM`).
   - Select the **second** `198.51.100.77` incident: **IP Reputation Context** displays **1 prior qualifying incident**, **Last prior observation**, **Current-evidence risk 55**, **Historical bonus +5**, **Final risk 60** (`HIGH`), the exact formula `Current evidence 55 + IP history 5 = final risk 60`, and a clickable **Inspect prior incident** link back to Incident 1.
   - Select the `203.0.113.77` incident from Exercise 6: **IP Reputation Context** displays `Current evidence 55 + IP history +0 = final risk 55` (`MEDIUM`) and `IP history +0`.
   - Switch **Live Console Activity** between **All console activity** and **This incident**, test severity/actor filters and **Pause / Resume**, and open **Audit Log (`4`)** to review operator decisions.
3. **What It Demonstrates:**
   - Identical current behavior yields different final risk scores (`55` vs `60`) solely because `198.51.100.77` has a prior qualifying incident in the 30-day lookback window, while confidence (`55`), qualification rules, and containment boundaries remain unchanged and replay history never contaminates live host scoring.

---

## Cleanup

```bash
./bin/argus stop
```

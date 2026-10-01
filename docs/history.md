# RAM history schema

The SQLite database is local to the current macOS user, under `~/Library/Application Support/RamCleaner/History/`. The dedicated directory has mode 0700 and the database and exports have mode 0600. Retention is a maximum of 30 days and 128 MiB of compressed payloads. Oldest records expire first. The SQLite `user_version` and exported `schemaVersion` are currently 1; the cleanup rule `version` is independently recorded as 2. Rule version 2 adds verified idle Gradle daemons; older records retain their original rule version.

The `records` table stores a precise Unix timestamp (`captured_at`), `kind` (`sample` or `event`), zlib-compressed UTF-8 JSON (`payload`), compressed length (`payload_bytes`), and summary columns for system memory and pressure. `history_stats` and insert/delete triggers maintain the total compressed payload size across connections. Use an export or SQLite's backup API rather than copying a live database without its WAL files.

## Export fields

`--history-export PATH` writes JSON Lines in timestamp/record order. Dates are UTC ISO 8601 strings; `uptime` retains the monotonic sampling time. Every record has:

| Field | Meaning |
| --- | --- |
| `schemaVersion`, `sessionID`, `appVersion` | Schema and app version; a fresh session ID at each launch |
| `date`, `uptime` | Capture time and monotonic seconds; use session boundaries when comparing uptimes |
| `memory` | System `total`, `used`, `compressed`, `wired`, `cached`, nullable `swapUsed`, and `pressure`; missing on a failed memory read |
| `processReadFailed`, `readableProcessCount` | Whether process capture failed and how many processes were readable |
| `foregroundPID`, `foregroundBundleIdentifier`, `panelVisible` | User-activity context at capture |
| `rules` | Cleanup rule version, idle/memory/score thresholds, enabled/popups/automatic state, and snooze state |
| `apps` | App PID/name/bundle identifier, grouped resident bytes and process count |
| `processes` | All readable processes owned by the current user, including excluded candidates and small processes |
| `event` | Present for an event, absent for a periodic/transition sample |

Optional values can be absent rather than explicit JSON `null`. A process-read failure stores empty app/process arrays, never the last successful arrays. Events include a fresh system memory read and omit full app/process lists to keep their storage and sampling overhead small.

Each process includes its full `identity` (PID, native start seconds/microseconds, executable path), parent PID, category/executable, resident/footprint bytes, cumulative CPU nanoseconds and disk bytes, current CPU percentage, idle seconds, activity reliability/reason, protection, eligibility, decision/safety reasons, automatic/force grants, listening ports/truncation, and optional Blender task/dirty status. Processes outside the monitored categories use category `Process`. Project labels are not persisted. An executable path may contain a username or installed package version.

An optional `agentActivity` object contains `provider` (`codex`/`claude`), `hostPID`, `connected`, and `chats` (`id`, `state`, `stateSinceUptime`, optional `canStop`). Live control tokens are omitted from saved and exported history. It contains no chat titles, prompts, responses, or tool arguments. Host reports are also inherited by identifiable descendants; deduplicate by host native identity before counting sessions or host memory. `stateSinceUptime` uses the same native uptime clock as recording; compare it to the record's `uptime`, with session boundaries and gaps kept visible. Native process idle excludes blanket foreground resets for AI workers, but foreground protection still prevents process cleanup. Explicit per-chat Stop is separate from cleanup eligibility. Agent metadata is optional and older exports remain readable.

Events have a typed `kind`, human-readable `message`, and optional `identity`, `actionID`, native `result`, `previousFootprintBytes`, and typed `outcome`. Requests and subsequent outcomes share the action ID. Native result 0 records an accepted request; it does not confirm exit. Outcomes distinguish `exited`, `exitedOrIdentityChanged`, `unconfirmed`, `canceled`, and `failed`. Normal quit flushes pending history writes and records a session end. A crash or forced termination may have no end event and may lose a write that was not yet committed.

## Analysis considerations

- Use `event` absence to select samples. Event memory readings are excluded from the built-in sampled average and peaks.
- Pressure sample counts describe captured observations, not time spent under pressure. Sampling every 30 seconds also records pressure changes and read failures, so an unweighted average is a sampled average.
- Keep gaps visible. App downtime and sleep are not evidence of healthy pressure or idle work.
- Match complete process identities and session context. A reused PID must not inherit another process's history. Compare cumulative CPU/disk counters only while identities match and counters do not regress. `cpuPercent` describes the live scan interval before capture, rather than an average over the 30-second history interval.
- App memory is grouped resident memory and can double-count shared pages. Process physical footprint and system used memory measure different quantities; summing footprints does not reproduce system RAM usage.
- Compare system memory and pressure before/after matching action IDs, then check exit outcomes and later observations for restarted workers. Net RAM changes also reflect concurrent apps and kernel activity; `previousFootprintBytes` is not RAM confirmed freed.
- Unknown or quiet activity is not a safe termination label. Hidden workloads are retained to study exclusion reasons, not to authorize them. Evaluate revised thresholds within the conservative safety policy before changing rules.

For example, load the export with Python's standard library:

```python
import json
from collections import Counter

with open("RamCleaner-history.jsonl") as source:
    rows = [json.loads(line) for line in source if line.strip()]
samples = [row for row in rows if "event" not in row]
print(Counter(row["memory"]["pressure"] for row in samples if "memory" in row))
print(Counter(process["decisionReason"] for row in samples for process in row["processes"]))
events = [row for row in rows if "event" in row]
```

`RamCleaner --history-summary` returns a JSON summary without starting the app or taking live samples. `--history-db PATH` selects an alternate database for these history commands, useful for isolated tooling. Summary/export enforce the same retention limits as recording.

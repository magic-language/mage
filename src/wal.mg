struct TrajectoryEntry {
    step: i64
    event: str
    cache_read_tokens: i64
    cache_write_tokens: i64
    input_tokens: i64
    output_tokens: i64
    cost_cents: i64
    latency_ms: i64
}

struct HandoffCheckpoint {
    task: str
    workdir: str
    turns_used: i64
    spent_cents: i64
    completed: [str]
    failed_attempts: [str]
    next_action: str
}

struct WalEvent {
    step: i64
    run_id: str
    tool_call_id: str
    tool: str
    phase: str
    rev_hash: str
    status: str
}

struct WalRecovery {
    entries: [TrajectoryEntry]
    valid_bytes: i64
    total_bytes: i64
    truncated_tail: bool
}

fn format_trajectory_jsonl(e: TrajectoryEntry) -> str {
    let sb = StrBuf.new(256)
    sb.push("{\"step\":")
    sb.push_i64(e.step)
    sb.push(",\"event\":")
    sb.push(json_escape(e.event))
    sb.push(",\"cache_read_tokens\":")
    sb.push_i64(e.cache_read_tokens)
    sb.push(",\"cache_write_tokens\":")
    sb.push_i64(e.cache_write_tokens)
    sb.push(",\"input_tokens\":")
    sb.push_i64(e.input_tokens)
    sb.push(",\"output_tokens\":")
    sb.push_i64(e.output_tokens)
    sb.push(",\"cost_cents\":")
    sb.push_i64(e.cost_cents)
    sb.push(",\"latency_ms\":")
    sb.push_i64(e.latency_ms)
    sb.push("}")
    return sb.to_str()
}

fn parse_trajectory_jsonl(line: str) -> Result<TrajectoryEntry, str> {
    if not json_valid(line) {
        return Err("invalid trajectory json")
    }
    let step = json_get_i64(line, "step")?
    let event = json_get_str(line, "event")?
    let cr = json_get_i64(line, "cache_read_tokens")?
    let cw = json_get_i64(line, "cache_write_tokens")?
    let inp = json_get_i64(line, "input_tokens")?
    let outp = json_get_i64(line, "output_tokens")?
    let cost = json_get_i64(line, "cost_cents")?
    let lat = json_get_i64(line, "latency_ms")?
    return Ok(TrajectoryEntry(
        step: step,
        event: event,
        cache_read_tokens: cr,
        cache_write_tokens: cw,
        input_tokens: inp,
        output_tokens: outp,
        cost_cents: cost,
        latency_ms: lat
    ))
}

fn format_wal_event_json(ev: WalEvent) -> str {
    let sb = StrBuf.new(320)
    sb.push("{\"step\":")
    sb.push_i64(ev.step)
    sb.push(",\"event\":")
    sb.push(json_escape("tool_" + ev.phase))
    sb.push(",\"cache_read_tokens\":0,\"cache_write_tokens\":0,\"input_tokens\":0,\"output_tokens\":0,\"cost_cents\":0,\"latency_ms\":0")
    sb.push(",\"run_id\":")
    sb.push(json_escape(ev.run_id))
    sb.push(",\"tool_call_id\":")
    sb.push(json_escape(ev.tool_call_id))
    sb.push(",\"tool\":")
    sb.push(json_escape(ev.tool))
    sb.push(",\"phase\":")
    sb.push(json_escape(ev.phase))
    sb.push(",\"rev_hash\":")
    sb.push(json_escape(ev.rev_hash))
    sb.push(",\"status\":")
    sb.push(json_escape(ev.status))
    sb.push("}")
    return sb.to_str()
}

fn parse_wal_event_json(line: str) -> Result<WalEvent, str> {
    if not json_valid(line) {
        return Err("invalid wal event json")
    }
    let step = json_get_i64(line, "step")?
    let run_id = json_get_str(line, "run_id")?
    let tool_call_id = json_get_str(line, "tool_call_id")?
    let tool = json_get_str(line, "tool")?
    let phase = json_get_str(line, "phase")?
    let rev_hash = json_get_str(line, "rev_hash")?
    let status = json_get_str(line, "status")?
    return Ok(WalEvent(
        step: step,
        run_id: run_id,
        tool_call_id: tool_call_id,
        tool: tool,
        phase: phase,
        rev_hash: rev_hash,
        status: status
    ))
}

priv fn parent_dir_of(path: str) -> str {
    let mut last_slash: i64 = -1
    let mut i: i64 = 0
    while i < path.len() {
        if path.byte_at(i) == 47 {
            last_slash = i
        }
        i += 1
    }
    if last_slash <= 0 {
        return ""
    }
    return path[..last_slash]
}

priv fn wal_parse_record(line: str) -> Result<TrajectoryEntry, str> {
    let entry = parse_trajectory_jsonl(line)?
    if entry.event == "tool_started" or entry.event == "tool_completed" {
        let ev = parse_wal_event_json(line)?
        if entry.event != "tool_" + ev.phase or ev.run_id == "" or ev.tool_call_id == "" or ev.tool == "" or ev.status == "" {
            return Err("incomplete wal tool event")
        }
    }
    return Ok(entry)
}

priv fn wal_has_later_content(content: str, from: i64) -> bool {
    let mut i: i64 = from
    while i < content.len() {
        let b = content.byte_at(i)
        if b != 32 and b != 9 and b != 10 and b != 13 {
            return true
        }
        i += 1
    }
    return false
}

priv fn wal_scan_content(content: str) -> Result<WalRecovery, str> {
    let total = content.len()
    let mut entries: [TrajectoryEntry] = []
    let mut valid_bytes: i64 = 0
    let mut truncated = false
    let mut line_start: i64 = 0
    let mut i: i64 = 0
    let mut done = false
    while i < total and not done {
        if content.byte_at(i) == 10 {
            let line = content[line_start..i].trim()
            if line == "" {
                valid_bytes = i + 1
            } else {
                match wal_parse_record(line) {
                    Ok(entry) => {
                        entries.push(entry)
                        valid_bytes = i + 1
                    }
                    Err(e) => {
                        if wal_has_later_content(content, i + 1) {
                            return Err(f"corrupt wal line at byte {line_start}: {e}")
                        }
                        truncated = true
                        done = true
                    }
                }
            }
            if not done {
                line_start = i + 1
            }
        }
        i += 1
    }
    if not done and line_start < total {
        let tail = content[line_start..total].trim()
        if tail == "" {
            valid_bytes = total
        } else {
            match wal_parse_record(tail) {
                Ok(entry) => {
                    entries.push(entry)
                    valid_bytes = total
                }
                Err(_) => {
                    truncated = true
                }
            }
        }
    }
    return Ok(WalRecovery(
        entries: entries,
        valid_bytes: valid_bytes,
        total_bytes: total,
        truncated_tail: truncated
    ))
}

priv fn wal_quarantine_tail(wal_path: str, tail: [u8]) -> Result<void, str> needs { fs } {
    let qpath = wal_path + ".quarantine"
    let mut archived = if fs_exists(qpath)? { fs_read_bytes(qpath)? } else { [] }
    for byte in tail { archived.push(byte) }
    archived.push(u8(10))
    let _ = fs_create_private(qpath, archived)?
    return Ok()
}

priv fn wal_repair_tail(wal_path: str, content: str, valid_bytes: i64) -> Result<i64, str> needs { fs } {
    let tail = content[valid_bytes..]
    if tail.trim() != "" {
        wal_quarantine_tail(wal_path, str_to_bytes(tail))?
    }
    let _ = fs_create_private(wal_path, str_to_bytes(content[..valid_bytes]))?
    return Ok(valid_bytes)
}

priv fn wal_read_content(wal_path: str) -> Result<str, str> needs { fs } {
    match fs_read_text(wal_path) {
        Ok(content) => return Ok(content)
        Err(_) {}
    }
    let bytes = fs_read_bytes(wal_path)?
    let mut end = bytes.len()
    while end > 0 and [u8(9), u8(10), u8(13), u8(32)].contains(bytes[end - 1]) {
        end -= 1
    }
    let mut start = end
    while start > 0 and bytes[start - 1] != u8(10) { start -= 1 }
    let mut prefix_bytes: [u8] = []
    let mut tail: [u8] = []
    for i in 0..bytes.len() {
        if i < start { prefix_bytes.push(bytes[i]) } else { tail.push(bytes[i]) }
    }
    let prefix = bytes_to_str(prefix_bytes)?
    if bytes_to_str(tail).is_ok() {
        return Err("wal: cannot read journal as text")
    }
    if wal_scan_content(prefix)?.truncated_tail {
        return Err("wal: corrupt record before unreadable tail")
    }
    wal_quarantine_tail(wal_path, tail)?
    let _ = fs_create_private(wal_path, prefix_bytes)?
    return Ok(prefix)
}

priv fn wal_append_prefix(wal_path: str) -> Result<str, str> needs { fs } {
    if not fs_exists(wal_path)? {
        return Ok("")
    }
    let content = wal_read_content(wal_path)?
    if content.len() == 0 {
        return Ok("")
    }
    let rec = wal_scan_content(content)?
    if rec.truncated_tail {
        let _ = wal_repair_tail(wal_path, content, rec.valid_bytes)?
        if rec.valid_bytes > 0 and content.byte_at(rec.valid_bytes - 1) != 10 {
            return Ok("\n")
        }
        return Ok("")
    }
    if rec.valid_bytes < content.len() {
        let _ = fs_create_private(wal_path, str_to_bytes(content[..rec.valid_bytes]))?
    }
    if rec.valid_bytes == 0 {
        return Ok("")
    }
    if content.byte_at(rec.valid_bytes - 1) == 10 {
        return Ok("")
    }
    return Ok("\n")
}

fn wal_append(wal_path: str, e: TrajectoryEntry) -> Result<i64, str> needs { fs } {
    let parent = parent_dir_of(wal_path)
    if parent != "" {
        fs_mkdir_all(parent)?
    }
    let prefix = wal_append_prefix(wal_path)?
    let line = format_trajectory_jsonl(e) + "\n"
    return fs_append_text(wal_path, prefix + line)
}

fn wal_append_event(wal_path: str, ev: WalEvent) -> Result<i64, str> needs { fs } {
    let parent = parent_dir_of(wal_path)
    if parent != "" {
        fs_mkdir_all(parent)?
    }
    let prefix = wal_append_prefix(wal_path)?
    let line = format_wal_event_json(ev) + "\n"
    return fs_append_text(wal_path, prefix + line)
}

fn wal_append_tool_started(wal_path: str, run_id: str, tool_call_id: str, tool: str, rev_hash: str, step: i64) -> Result<i64, str> needs { fs } {
    return wal_append_event(wal_path, WalEvent(
        step: step,
        run_id: run_id,
        tool_call_id: tool_call_id,
        tool: tool,
        phase: "started",
        rev_hash: rev_hash,
        status: "pending"
    ))
}

fn wal_append_tool_completed(wal_path: str, run_id: str, tool_call_id: str, tool: str, rev_hash: str, status: str, step: i64) -> Result<i64, str> needs { fs } {
    return wal_append_event(wal_path, WalEvent(
        step: step,
        run_id: run_id,
        tool_call_id: tool_call_id,
        tool: tool,
        phase: "completed",
        rev_hash: rev_hash,
        status: status
    ))
}

fn wal_recover_valid_prefix(wal_path: str) -> Result<i64, str> needs { fs } {
    let content = wal_read_content(wal_path)?
    let rec = wal_scan_content(content)?
    if rec.truncated_tail {
        return wal_repair_tail(wal_path, content, rec.valid_bytes)
    }
    if rec.valid_bytes < content.len() {
        let _ = fs_create_private(wal_path, str_to_bytes(content[..rec.valid_bytes]))?
    }
    return Ok(rec.valid_bytes)
}

fn wal_read_all(wal_path: str) -> Result<[TrajectoryEntry], str> needs { fs } {
    let content = wal_read_content(wal_path)?
    let rec = wal_scan_content(content)?
    if rec.truncated_tail {
        let _ = wal_repair_tail(wal_path, content, rec.valid_bytes)?
    }
    return Ok(rec.entries)
}

fn wal_read_events(wal_path: str) -> Result<[WalEvent], str> needs { fs } {
    let content = wal_read_content(wal_path)?
    let rec = wal_scan_content(content)?
    if rec.truncated_tail {
        let _ = wal_repair_tail(wal_path, content, rec.valid_bytes)?
    }
    let mut out: [WalEvent] = []
    for line in content[..rec.valid_bytes].lines() {
        let trimmed = line.trim()
        if trimmed != "" {
            let kind = json_get_str(trimmed, "event")?
            if kind == "tool_started" or kind == "tool_completed" {
                out.push(parse_wal_event_json(trimmed)?)
            }
        }
    }
    return Ok(out)
}

priv fn wal_replay_tool_calls(events: [WalEvent]) -> ([str], [str]) {
    let mut starts: [WalEvent] = []
    let mut matched: [bool] = []
    for ev in events {
        if ev.phase == "started" {
            starts.push(ev)
            matched.push(false)
        } else if ev.phase == "completed" {
            let mut i = 0
            while i < starts.len() {
                let start = starts[i]
                if not matched[i] and start.run_id == ev.run_id and start.tool_call_id == ev.tool_call_id and start.tool == ev.tool and start.rev_hash == ev.rev_hash and start.step <= ev.step {
                    matched[i] = true
                    break
                }
                i += 1
            }
        }
    }
    let mut pending: [str] = []
    let mut complete: [str] = []
    for i in 0..starts.len() {
        let id = starts[i].tool_call_id
        if not matched[i] and not pending.contains(id) {
            pending.push(id)
        }
    }
    for i in 0..starts.len() {
        let id = starts[i].tool_call_id
        if matched[i] and not pending.contains(id) and not complete.contains(id) {
            complete.push(id)
        }
    }
    return (complete, pending)
}

fn wal_completed_tool_calls(events: [WalEvent]) -> [str] {
    return wal_replay_tool_calls(events).0
}

fn wal_pending_tool_calls(events: [WalEvent]) -> [str] {
    return wal_replay_tool_calls(events).1
}

priv fn format_str_array_json(items: [str]) -> str {
    let sb = StrBuf.new(128)
    sb.push("[")
    let mut i: i64 = 0
    while i < items.len() {
        if i > 0 {
            sb.push(",")
        }
        sb.push(json_escape(items[i]))
        i += 1
    }
    sb.push("]")
    return sb.to_str()
}

priv fn parse_str_array_json(raw: str) -> Result<[str], str> {
    let raw_items = json_array_items(raw)?
    let mut out: [str] = []
    for item in raw_items {
        let wrapped = f"{{\"v\":{item}}}"
        let val = json_get_str(wrapped, "v")?
        out.push(val)
    }
    return Ok(out)
}

fn format_checkpoint_json(cp: HandoffCheckpoint) -> str {
    let sb = StrBuf.new(512)
    sb.push("{\"task\":")
    sb.push(json_escape(cp.task))
    sb.push(",\"workdir\":")
    sb.push(json_escape(cp.workdir))
    sb.push(",\"turns_used\":")
    sb.push_i64(cp.turns_used)
    sb.push(",\"spent_cents\":")
    sb.push_i64(cp.spent_cents)
    sb.push(",\"completed\":")
    sb.push(format_str_array_json(cp.completed))
    sb.push(",\"failed_attempts\":")
    sb.push(format_str_array_json(cp.failed_attempts))
    sb.push(",\"next_action\":")
    sb.push(json_escape(cp.next_action))
    sb.push("}")
    return sb.to_str()
}

fn parse_checkpoint_json(raw: str) -> Result<HandoffCheckpoint, str> {
    if not json_valid(raw) {
        return Err("invalid checkpoint json")
    }
    let task = json_get_str(raw, "task")?
    let workdir = json_get_str(raw, "workdir")?
    let turns_used = json_get_i64(raw, "turns_used")?
    let spent_cents = json_get_i64(raw, "spent_cents")?
    let completed_raw = json_get_raw(raw, "completed")?
    let failed_raw = json_get_raw(raw, "failed_attempts")?
    let next_action = json_get_str(raw, "next_action")?
    let completed = parse_str_array_json(completed_raw)?
    let failed_attempts = parse_str_array_json(failed_raw)?
    return Ok(HandoffCheckpoint(
        task: task,
        workdir: workdir,
        turns_used: turns_used,
        spent_cents: spent_cents,
        completed: completed,
        failed_attempts: failed_attempts,
        next_action: next_action
    ))
}

fn save_checkpoint(path: str, cp: HandoffCheckpoint) -> Result<void, str> needs { fs } {
    let parent = parent_dir_of(path)
    if parent != "" {
        fs_mkdir_all(parent)?
    }
    let body = format_checkpoint_json(cp) + "\n"
    let _ = fs_write_atomic(path, str_to_bytes(body))?
    return Ok()
}

fn load_checkpoint(path: str) -> Result<HandoffCheckpoint, str> needs { fs } {
    let raw = fs_read_text(path)?
    return parse_checkpoint_json(raw)
}

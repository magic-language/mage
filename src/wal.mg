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

fn wal_append(wal_path: str, e: TrajectoryEntry) -> Result<i64, str> needs { fs } {
    let parent = parent_dir_of(wal_path)
    if parent != "" {
        fs_mkdir_all(parent)?
    }
    let line = format_trajectory_jsonl(e) + "\n"
    return fs_append_text(wal_path, line)
}

fn wal_read_all(wal_path: str) -> Result<[TrajectoryEntry], str> needs { fs } {
    let content = fs_read_text(wal_path)?
    let mut entries: [TrajectoryEntry] = []
    for line in content.lines() {
        let trimmed = line.trim()
        if trimmed != "" {
            let entry = parse_trajectory_jsonl(trimmed)?
            entries.push(entry)
        }
    }
    return Ok(entries)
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

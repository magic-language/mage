import budget

struct LlmTurnEvent {
    event: str
    run_id: str
    task_id: str
    span_id: str
    ts_ms: i64
    start_ms: i64
    end_ms: i64
    outcome: str
    worker_id: str
    turn: i64
    attempt: i64
    model: str
    provider: str
    http_status: i64
    finish_reason: str
    backoff_ms: i64
    request_bytes: i64
    context_chars: i64
    prompt_tokens: i64
    cached_tokens: i64
    output_tokens: i64
    cache_hit_pct: i64
    ttft_ms: i64
    decode_ms: i64
    total_ms: i64
    decode_tps: i64
    cost_micro_usd: i64
    reserved_micro_usd: i64
    settled_micro_usd: i64
    forfeited_micro_usd: i64
    overrun_micro_usd: i64
    queue_wait_ms: i64
    reasoning_chunks: i64
    reasoning_chars: i64
    streamed: bool
    error: str
}

struct ToolCallEvent {
    event: str
    run_id: str
    task_id: str
    span_id: str
    ts_ms: i64
    start_ms: i64
    end_ms: i64
    outcome: str
    worker_id: str
    turn: i64
    tool: str
    category: str
    duration_ms: i64
    queue_wait_ms: i64
    exit_code: i64
    files_scanned: i64
    bytes_scanned: i64
    matches: i64
    ok: bool
    rejection_reason: str
}

struct WorktreeOpEvent {
    event: str
    run_id: str
    task_id: str
    span_id: str
    ts_ms: i64
    start_ms: i64
    end_ms: i64
    outcome: str
    worker_id: str
    phase: str
    duration_ms: i64
    ok: bool
    detail: str
}

struct RefineryMergeEvent {
    event: str
    run_id: str
    task_id: str
    span_id: str
    ts_ms: i64
    start_ms: i64
    end_ms: i64
    duration_ms: i64
    total_ms: i64
    outcome: str
    worker_id: str
    wait_ms: i64
    verify_wait_ms: i64
    merge_ms: i64
    verify_ms: i64
    rollback_ms: i64
    conflicts: i64
    failure_phase: str
    preserved_branch: str
    preserved_worktree: str
    ok: bool
}

struct WatchdogTickEvent {
    event: str
    run_id: str
    span_id: str
    ts_ms: i64
    elapsed_s: i64
    active_workers: i64
    merged_tasks: i64
    failed_tasks: i64
    total_tasks: i64
    cost_micro_usd: i64
    excluded_providers: [str]
    alerts: i64
}

struct WatchdogAlertEvent {
    event: str
    run_id: str
    task_id: str
    span_id: str
    ts_ms: i64
    worker_id: str
    alert_type: str
    detail: str
}

struct PeerReviewEvent {
    event: str
    run_id: str
    task_id: str
    span_id: str
    ts_ms: i64
    start_ms: i64
    end_ms: i64
    duration_ms: i64
    total_ms: i64
    worker_id: str
    cycle: i64
    verdict: str
    reason: str
    issues_count: i64
    latency_ms: i64
    cost_micro_usd: i64
    settled_micro_usd: i64
    overrun_micro_usd: i64
    forfeited_micro_usd: i64
    model: str
    provider: str
}

struct OracleEvalEvent {
    event: str
    run_id: str
    task_id: str
    span_id: str
    ts_ms: i64
    wave: i64
    score: i64
    total: i64
    holdout_score: i64
    holdout_total: i64
    zero_loss: i64
    regressed_count: i64
    accepted: bool
    duration_ms: i64
}

struct OracleRejectedEvent {
    event: str
    run_id: str
    task_id: str
    span_id: str
    ts_ms: i64
    wave: i64
    worker_id: str
    prev_score: i64
    new_score: i64
    prev_holdout_score: i64
    new_holdout_score: i64
    regressed_count: i64
    reason: str
    preserved_branch: str
    preserved_worktree: str
}

struct RunSummaryEvent {
    event: str
    run_id: str
    ts_ms: i64
    start_ms: i64
    end_ms: i64
    outcome: str
    trt_ms: i64
    workers: i64
    sum_worker_llm_ms: i64
    sum_worker_wall_ms: i64
    concurrency_factor: f64
    total_llm_ms: i64
    total_tool_ms: i64
    total_worktree_ms: i64
    queue_wait_ms: i64
    refinery_ms: i64
    avg_cache_hit_pct: i64
    avg_decode_tps: i64
    total_cost_micro_usd: i64
    total_overrun_micro_usd: i64
    total_forfeited_micro_usd: i64
    total_turns: i64
    merges_ok: i64
    merges_failed: i64
    refinery_poisoned: bool
}

struct TraceState {
    run_id: str
    start_ms: i64
    next_span_seq: i64
    total_llm_ms: i64
    total_tool_ms: i64
    total_worktree_ms: i64
    total_queue_wait_ms: i64
    total_refinery_ms: i64
    total_cost_micro_usd: i64
    total_overrun_micro_usd: i64
    total_forfeited_micro_usd: i64
    sum_worker_wall_ms: i64
    sum_cache_hit_pct: i64
    sum_decode_tps: i64
    sum_decode_ms: i64
    sum_output_tokens: i64
    llm_turns: i64
    merges_ok: i64
    merges_failed: i64
    refinery_poisoned: bool
}

struct TraceWriter {
    path: str
    pending_lines: [str]
    summary: Option<RunSummaryEvent>
    flush_threshold: i64
    write_errors: i64
    last_flush_failed: bool
    retry_offset: i64
    flush_count: i64
    last_flush_ms: i64
}

struct TraceHandle {
    state: Mutex<TraceState>
    write_mu: Mutex<TraceWriter>
}

priv fn trace_parent_dir(path: str) -> str {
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

priv fn trace_resume_append(path: str, offset: i64, batch: str) -> Result<void, str> needs { fs } {
    let file = fs_open_rw(path)?
    defer fs_close(file)
    let bytes = str_to_bytes(batch)
    let size = fs_size(file)?
    if size < offset or size - offset > bytes.len() {
        return Err("trace file changed during append recovery")
    }
    let prefix = fs_pread(file, offset, size - offset)?
    if prefix.len() != size - offset {
        return Err("could not read interrupted trace append")
    }
    for i in range(0, prefix.len()) {
        if prefix[i] != bytes[i] {
            return Err("trace file changed during append recovery")
        }
    }
    if prefix.len() < bytes.len() {
        let written = fs_pwrite(file, offset, bytes)?
        if written != bytes.len() { return Err("short trace append") }
    }
    if fs_sync(file) != 0 { return Err("could not sync trace append") }
    return Ok()
}

priv fn trace_flush_limit(threshold: i64) -> i64 {
    if threshold < 1 or threshold > 16 {
        return 16
    }
    return threshold
}

priv fn trace_flush_pending(mut w: TraceWriter, now: i64) -> i64 needs { fs } {
    w.last_flush_ms = now
    let count = w.pending_lines.len()
    if w.path == "" or count == 0 {
        return if w.last_flush_failed { -1 } else { 0 }
    }
    let batch = str_join(w.pending_lines, "")
    w.flush_count = w.flush_count + 1
    let size = fs_stat_size(w.path).unwrap_or(-1)
    let needs_recovery = w.retry_offset >= 0 and size > w.retry_offset
    let mut wrote = false
    if needs_recovery {
        wrote = trace_resume_append(w.path, w.retry_offset, batch).is_ok()
    } else {
        w.retry_offset = max(size, 0)
        wrote = fs_append_text(w.path, batch).is_ok()
    }
    if not wrote {
        w.last_flush_failed = true
        w.write_errors = w.write_errors + 1
        return -1
    }
    w.pending_lines = []
    w.last_flush_failed = false
    w.retry_offset = -1
    return count
}

priv fn trace_write_line(handle: TraceHandle, line: str) needs { fs, clock } {
    lock handle.write_mu as mut w {
        if w.path != "" {
            w.pending_lines.push(line)
            let now = now_ms()
            let limit = trace_flush_limit(w.flush_threshold)
            if w.pending_lines.len() >= limit or now - w.last_flush_ms >= 1000 {
                let _ = trace_flush_pending(mut w, now)
            }
        }
    }
}

fn trace_flush(handle: TraceHandle) -> i64 needs { fs, clock } {
    let mut wrote: i64 = 0
    let now = now_ms()
    lock handle.write_mu as mut w {
        wrote = trace_flush_pending(mut w, now)
    }
    return wrote
}

fn trace_flush_count(handle: TraceHandle) -> i64 {
    let mut n: i64 = 0
    lock handle.write_mu as w {
        n = w.flush_count
    }
    return n
}

fn trace_write_errors(handle: TraceHandle) -> i64 {
    let mut n: i64 = 0
    lock handle.write_mu as w {
        n = w.write_errors
    }
    return n
}

fn trace_pending_count(handle: TraceHandle) -> i64 {
    let mut n: i64 = 0
    lock handle.write_mu as w {
        n = w.pending_lines.len()
    }
    return n
}

fn trace_last_flush_ms(handle: TraceHandle) -> i64 {
    let mut t: i64 = 0
    lock handle.write_mu as w {
        t = w.last_flush_ms
    }
    return t
}

fn trace_new_with_run_id(path: str, run_id: str, start_ms: i64) -> Result<TraceHandle, str> needs { fs, clock } {
    if path != "" {
        let parent = trace_parent_dir(path)
        if parent != "" {
            fs_mkdir_all(parent)?
        }
        let existing = match fs_exists(path) {
            Ok(b) => b
            Err(_) => false
        }
        if not existing {
            let _ = fs_append_text(path, "")?
        }
    }
    let rid = if run_id.trim() != "" { run_id.trim() } else { f"run_{start_ms}" }
    let st = Mutex.new(TraceState(
        run_id: rid,
        start_ms: start_ms,
        next_span_seq: 0,
        total_llm_ms: 0,
        total_tool_ms: 0,
        total_worktree_ms: 0,
        total_queue_wait_ms: 0,
        total_refinery_ms: 0,
        total_cost_micro_usd: 0,
        total_overrun_micro_usd: 0,
        total_forfeited_micro_usd: 0,
        sum_worker_wall_ms: 0,
        sum_cache_hit_pct: 0,
        sum_decode_tps: 0,
        sum_decode_ms: 0,
        sum_output_tokens: 0,
        llm_turns: 0,
        merges_ok: 0,
        merges_failed: 0,
        refinery_poisoned: false
    ))
    let wmu = Mutex.new(TraceWriter(
        path: path,
        pending_lines: [],
        summary: None,
        flush_threshold: 16,
        write_errors: 0,
        last_flush_failed: false,
        retry_offset: -1,
        flush_count: 0,
        last_flush_ms: now_ms()
    ))
    return Ok(TraceHandle(state: st, write_mu: wmu))
}

fn trace_new(path: str, start_ms: i64) -> Result<TraceHandle, str> needs { fs, clock } {
    return trace_new_with_run_id(path, f"run_{start_ms}", start_ms)
}

fn trace_emit_llm_turn_ex(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    turn: i64,
    attempt: i64,
    model: str,
    provider: str,
    http_status: i64,
    finish_reason: str,
    backoff_ms: i64,
    request_bytes: i64,
    context_chars: i64,
    prompt_tokens: i64,
    cached_tokens: i64,
    output_tokens: i64,
    cache_hit_pct: i64,
    start_ms: i64,
    end_ms: i64,
    ttft_ms: i64,
    decode_ms: i64,
    total_ms: i64,
    decode_tps: i64,
    cost_micro_usd: i64,
    reserved_micro_usd: i64,
    settled_micro_usd: i64,
    forfeited_micro_usd: i64,
    overrun_micro_usd: i64,
    queue_wait_ms: i64,
    reasoning_chunks: i64,
    reasoning_chars: i64,
    streamed: bool,
    outcome: str,
    error: str
) needs { fs, clock } {
    let ts = now_ms()
    let eff_decode_ms = if total_ms > 0 and decode_ms > 0 and ((ttft_ms >= total_ms and decode_ms == 1) or (decode_ms < 10 and output_tokens >= 8 and total_ms > 50)) {
        total_ms
    } else {
        decode_ms
    }
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
        st.total_llm_ms = st.total_llm_ms + max(total_ms, 0)
        st.total_queue_wait_ms = st.total_queue_wait_ms + max(queue_wait_ms, 0)
        st.total_cost_micro_usd = add_cost_units(st.total_cost_micro_usd, settled_micro_usd)
        st.total_overrun_micro_usd = add_cost_units(st.total_overrun_micro_usd, overrun_micro_usd)
        st.total_forfeited_micro_usd = add_cost_units(st.total_forfeited_micro_usd, forfeited_micro_usd)
        if outcome == "ok" {
            st.sum_cache_hit_pct = st.sum_cache_hit_pct + cache_hit_pct
            st.sum_decode_tps = st.sum_decode_tps + decode_tps
            if eff_decode_ms > 0 {
                st.sum_decode_ms = st.sum_decode_ms + eff_decode_ms
                st.sum_output_tokens = st.sum_output_tokens + max(output_tokens, 0)
            }
            st.llm_turns = st.llm_turns + 1
        }
    }
    let ev = LlmTurnEvent(
        event: "llm_turn",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        start_ms: start_ms,
        end_ms: end_ms,
        outcome: outcome,
        worker_id: worker_id,
        turn: turn,
        attempt: attempt,
        model: model,
        provider: provider,
        http_status: http_status,
        finish_reason: finish_reason,
        backoff_ms: backoff_ms,
        request_bytes: request_bytes,
        context_chars: context_chars,
        prompt_tokens: prompt_tokens,
        cached_tokens: cached_tokens,
        output_tokens: output_tokens,
        cache_hit_pct: cache_hit_pct,
        ttft_ms: ttft_ms,
        decode_ms: eff_decode_ms,
        total_ms: total_ms,
        decode_tps: decode_tps,
        cost_micro_usd: cost_micro_usd,
        reserved_micro_usd: reserved_micro_usd,
        settled_micro_usd: settled_micro_usd,
        forfeited_micro_usd: forfeited_micro_usd,
        overrun_micro_usd: overrun_micro_usd,
        queue_wait_ms: queue_wait_ms,
        reasoning_chunks: reasoning_chunks,
        reasoning_chars: reasoning_chars,
        streamed: streamed,
        error: error
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_emit_llm_turn(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    turn: i64,
    attempt: i64,
    model: str,
    provider: str,
    http_status: i64,
    finish_reason: str,
    backoff_ms: i64,
    request_bytes: i64,
    context_chars: i64,
    prompt_tokens: i64,
    cached_tokens: i64,
    output_tokens: i64,
    cache_hit_pct: i64,
    start_ms: i64,
    end_ms: i64,
    ttft_ms: i64,
    decode_ms: i64,
    total_ms: i64,
    decode_tps: i64,
    cost_micro_usd: i64,
    reserved_micro_usd: i64,
    settled_micro_usd: i64,
    forfeited_micro_usd: i64,
    overrun_micro_usd: i64,
    queue_wait_ms: i64,
    streamed: bool,
    outcome: str,
    error: str
) needs { fs, clock } {
    trace_emit_llm_turn_ex(
        handle,
        task_id,
        worker_id,
        turn,
        attempt,
        model,
        provider,
        http_status,
        finish_reason,
        backoff_ms,
        request_bytes,
        context_chars,
        prompt_tokens,
        cached_tokens,
        output_tokens,
        cache_hit_pct,
        start_ms,
        end_ms,
        ttft_ms,
        decode_ms,
        total_ms,
        decode_tps,
        cost_micro_usd,
        reserved_micro_usd,
        settled_micro_usd,
        forfeited_micro_usd,
        overrun_micro_usd,
        queue_wait_ms,
        0,
        0,
        streamed,
        outcome,
        error
    )
}

fn trace_emit_tool_call_ex(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    turn: i64,
    tool: str,
    category: str,
    start_ms: i64,
    end_ms: i64,
    duration_ms: i64,
    queue_wait_ms: i64,
    exit_code: i64,
    files_scanned: i64,
    bytes_scanned: i64,
    matches: i64,
    ok: bool,
    rejection_reason: str
) needs { fs, clock } {
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
        st.total_tool_ms = st.total_tool_ms + max(duration_ms, 0)
        st.total_queue_wait_ms = st.total_queue_wait_ms + max(queue_wait_ms, 0)
    }
    let ev = ToolCallEvent(
        event: "tool_call",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        start_ms: start_ms,
        end_ms: end_ms,
        outcome: if ok { "ok" } else { "error" },
        worker_id: worker_id,
        turn: turn,
        tool: tool,
        category: category,
        duration_ms: duration_ms,
        queue_wait_ms: queue_wait_ms,
        exit_code: exit_code,
        files_scanned: files_scanned,
        bytes_scanned: bytes_scanned,
        matches: matches,
        ok: ok,
        rejection_reason: rejection_reason
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_emit_tool_call(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    turn: i64,
    tool: str,
    category: str,
    start_ms: i64,
    end_ms: i64,
    duration_ms: i64,
    queue_wait_ms: i64,
    exit_code: i64,
    files_scanned: i64,
    bytes_scanned: i64,
    matches: i64,
    ok: bool
) needs { fs, clock } {
    trace_emit_tool_call_ex(
        handle,
        task_id,
        worker_id,
        turn,
        tool,
        category,
        start_ms,
        end_ms,
        duration_ms,
        queue_wait_ms,
        exit_code,
        files_scanned,
        bytes_scanned,
        matches,
        ok,
        ""
    )
}

fn trace_emit_worktree_op(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    phase: str,
    start_ms: i64,
    end_ms: i64,
    duration_ms: i64,
    ok: bool,
    detail: str
) needs { fs, clock } {
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
        st.total_worktree_ms = st.total_worktree_ms + max(duration_ms, 0)
    }
    let ev = WorktreeOpEvent(
        event: "worktree_op",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        start_ms: start_ms,
        end_ms: end_ms,
        outcome: if ok { "ok" } else { "error" },
        worker_id: worker_id,
        phase: phase,
        duration_ms: duration_ms,
        ok: ok,
        detail: detail
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_record_worker_wall(handle: TraceHandle, worker_wall_ms: i64) {
    lock handle.state as mut st {
        st.sum_worker_wall_ms = st.sum_worker_wall_ms + max(worker_wall_ms, 0)
    }
}

fn trace_mark_refinery_poisoned(handle: TraceHandle) {
    lock handle.state as mut st {
        st.refinery_poisoned = true
    }
}

fn trace_total_cost_micro_usd(handle: TraceHandle) -> i64 {
    let mut c: i64 = 0
    lock handle.state as st {
        c = st.total_cost_micro_usd
    }
    return c
}

fn trace_emit_watchdog_tick(
    handle: TraceHandle,
    elapsed_s: i64,
    active_workers: i64,
    merged_tasks: i64,
    failed_tasks: i64,
    total_tasks: i64,
    cost_micro_usd: i64,
    excluded_providers: [str],
    alerts: i64
) needs { fs, clock } {
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
    }
    let ev = WatchdogTickEvent(
        event: "watchdog_tick",
        run_id: rid,
        span_id: f"span_{seq}",
        ts_ms: ts,
        elapsed_s: elapsed_s,
        active_workers: active_workers,
        merged_tasks: merged_tasks,
        failed_tasks: failed_tasks,
        total_tasks: total_tasks,
        cost_micro_usd: cost_micro_usd,
        excluded_providers: excluded_providers,
        alerts: alerts
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_emit_watchdog_alert(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    alert_type: str,
    detail: str
) needs { fs, clock } {
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
    }
    let ev = WatchdogAlertEvent(
        event: "watchdog_alert",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        worker_id: worker_id,
        alert_type: alert_type,
        detail: detail
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_emit_peer_review(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    cycle: i64,
    verdict: str,
    reason: str,
    issues_count: i64,
    start_ms: i64,
    end_ms: i64,
    latency_ms: i64,
    cost_micro_usd: i64,
    model: str,
    provider: str
) needs { fs, clock } {
    trace_emit_peer_review_settled(handle, task_id, worker_id, cycle, verdict, reason, issues_count, start_ms, end_ms, latency_ms, cost_micro_usd, model, provider, 0, 0)
}

fn trace_emit_peer_review_settled(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    cycle: i64,
    verdict: str,
    reason: str,
    issues_count: i64,
    start_ms: i64,
    end_ms: i64,
    latency_ms: i64,
    cost_micro_usd: i64,
    model: str,
    provider: str,
    overrun_micro_usd: i64,
    forfeited_micro_usd: i64
) needs { fs, clock } {
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
        st.total_cost_micro_usd = add_cost_units(st.total_cost_micro_usd, cost_micro_usd)
        st.total_overrun_micro_usd = add_cost_units(st.total_overrun_micro_usd, overrun_micro_usd)
        st.total_forfeited_micro_usd = add_cost_units(st.total_forfeited_micro_usd, forfeited_micro_usd)
    }
    let dur = max(end_ms - start_ms, 0)
    let eff_lat = if latency_ms > 0 { latency_ms } else { dur }
    let ev = PeerReviewEvent(
        event: "peer_review",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        start_ms: start_ms,
        end_ms: end_ms,
        duration_ms: dur,
        total_ms: dur,
        worker_id: worker_id,
        cycle: cycle,
        verdict: verdict,
        reason: reason,
        issues_count: issues_count,
        latency_ms: eff_lat,
        cost_micro_usd: cost_micro_usd,
        settled_micro_usd: cost_micro_usd,
        overrun_micro_usd: overrun_micro_usd,
        forfeited_micro_usd: forfeited_micro_usd,
        model: model,
        provider: provider
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_emit_oracle_eval(
    handle: TraceHandle,
    task_id: str,
    wave: i64,
    score: i64,
    total: i64,
    holdout_score: i64,
    holdout_total: i64,
    zero_loss: i64,
    regressed_count: i64,
    accepted: bool,
    duration_ms: i64
) needs { fs, clock } {
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
    }
    let ev = OracleEvalEvent(
        event: "oracle_eval",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        wave: wave,
        score: score,
        total: total,
        holdout_score: holdout_score,
        holdout_total: holdout_total,
        zero_loss: zero_loss,
        regressed_count: regressed_count,
        accepted: accepted,
        duration_ms: duration_ms
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_emit_oracle_rejected(
    handle: TraceHandle,
    task_id: str,
    worker_id: str,
    wave: i64,
    prev_score: i64,
    new_score: i64,
    prev_holdout_score: i64,
    new_holdout_score: i64,
    regressed_count: i64,
    reason: str,
    preserved_branch: str,
    preserved_worktree: str
) needs { fs, clock } {
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
    }
    let ev = OracleRejectedEvent(
        event: "oracle_rejected",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        wave: wave,
        worker_id: worker_id,
        prev_score: prev_score,
        new_score: new_score,
        prev_holdout_score: prev_holdout_score,
        new_holdout_score: new_holdout_score,
        regressed_count: regressed_count,
        reason: reason,
        preserved_branch: preserved_branch,
        preserved_worktree: preserved_worktree
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_emit_refinery_merge(
    handle: TraceHandle,
    worker_id: str,
    task_id: str,
    start_ms: i64,
    end_ms: i64,
    wait_ms: i64,
    verify_wait_ms: i64,
    merge_ms: i64,
    verify_ms: i64,
    rollback_ms: i64,
    conflicts: i64,
    failure_phase: str,
    preserved_branch: str,
    preserved_worktree: str,
    ok: bool
) needs { fs, clock } {
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    let dur = max(end_ms - start_ms, 0)
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
        let sub_ms = max(merge_ms, 0) + max(verify_ms, 0) + max(rollback_ms, 0)
        st.total_refinery_ms = st.total_refinery_ms + max(sub_ms, dur)
        st.total_queue_wait_ms = st.total_queue_wait_ms + max(wait_ms, 0) + max(verify_wait_ms, 0)
        if ok {
            st.merges_ok = st.merges_ok + 1
        } else {
            st.merges_failed = st.merges_failed + 1
        }
    }
    let outcome = if ok { "ok" } else if failure_phase != "" { failure_phase } else { "failed" }
    let ev = RefineryMergeEvent(
        event: "refinery_merge",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        start_ms: start_ms,
        end_ms: end_ms,
        duration_ms: dur,
        total_ms: dur,
        outcome: outcome,
        worker_id: worker_id,
        wait_ms: wait_ms,
        verify_wait_ms: verify_wait_ms,
        merge_ms: merge_ms,
        verify_ms: verify_ms,
        rollback_ms: rollback_ms,
        conflicts: conflicts,
        failure_phase: failure_phase,
        preserved_branch: preserved_branch,
        preserved_worktree: preserved_worktree,
        ok: ok
    )
    let line = json_encode(ev) + "\n"
    trace_write_line(handle, line)
}

fn trace_emit_summary(handle: TraceHandle, workers: i64) -> RunSummaryEvent needs { fs, clock } {
    return trace_emit_summary_outcome(handle, workers, "")
}

fn trace_emit_summary_outcome(handle: TraceHandle, workers: i64, outcome: str) -> RunSummaryEvent needs { fs, clock } {
    let ts = now_ms()
    let mut summary = RunSummaryEvent(
        event: "run_summary",
        run_id: "",
        ts_ms: ts,
        start_ms: ts,
        end_ms: ts,
        outcome: "ok",
        trt_ms: 1,
        workers: workers,
        sum_worker_llm_ms: 0,
        sum_worker_wall_ms: 0,
        concurrency_factor: 1.0,
        total_llm_ms: 0,
        total_tool_ms: 0,
        total_worktree_ms: 0,
        queue_wait_ms: 0,
        refinery_ms: 0,
        avg_cache_hit_pct: 0,
        avg_decode_tps: 0,
        total_cost_micro_usd: 0,
        total_overrun_micro_usd: 0,
        total_forfeited_micro_usd: 0,
        total_turns: 0,
        merges_ok: 0,
        merges_failed: 0,
        refinery_poisoned: false
    )
    lock handle.state as st {
        let trt = max(ts - st.start_ms, 1)
        let avg_hit = if st.llm_turns > 0 { st.sum_cache_hit_pct / st.llm_turns } else { 0 }
        let avg_tps = if st.sum_decode_ms > 0 {
            (st.sum_output_tokens * 1000) / st.sum_decode_ms
        } else if st.llm_turns > 0 {
            st.sum_decode_tps / st.llm_turns
        } else {
            0
        }
        let work_sum = if st.sum_worker_wall_ms > 0 { st.sum_worker_wall_ms } else { st.total_llm_ms }
        let cfactor = f64(work_sum) / f64(trt)
        let out_status = if outcome != "" { outcome } else if st.refinery_poisoned { "refinery_poisoned" } else if st.merges_failed > 0 { "partial_failure" } else { "ok" }
        summary = RunSummaryEvent(
            event: "run_summary",
            run_id: st.run_id,
            ts_ms: ts,
            start_ms: st.start_ms,
            end_ms: ts,
            outcome: out_status,
            trt_ms: trt,
            workers: workers,
            sum_worker_llm_ms: st.total_llm_ms,
            sum_worker_wall_ms: work_sum,
            concurrency_factor: cfactor,
            total_llm_ms: st.total_llm_ms,
            total_tool_ms: st.total_tool_ms,
            total_worktree_ms: st.total_worktree_ms,
            queue_wait_ms: st.total_queue_wait_ms,
            refinery_ms: st.total_refinery_ms,
            avg_cache_hit_pct: avg_hit,
            avg_decode_tps: avg_tps,
            total_cost_micro_usd: st.total_cost_micro_usd,
            total_overrun_micro_usd: st.total_overrun_micro_usd,
            total_forfeited_micro_usd: st.total_forfeited_micro_usd,
            total_turns: st.llm_turns,
            merges_ok: st.merges_ok,
            merges_failed: st.merges_failed,
            refinery_poisoned: st.refinery_poisoned
        )
    }
    lock handle.write_mu as mut w {
        match w.summary {
            Some(first) { summary = first }
            None {
                w.summary = Some(summary)
                if w.path != "" { w.pending_lines.push(json_encode(summary) + "\n") }
            }
        }
        let _ = trace_flush_pending(mut w, ts)
    }
    return summary
}

struct TraceProviderStat {
    turns: i64
    sum_tps: i64
    sum_ms: i64
    max_ms: i64
    sum_decode_ms: i64
    sum_output_tokens: i64
    sum_decode_tokens: i64
}

struct TraceToolStat {
    ok: i64
    err: i64
}

priv fn trace_empty_provider_stat() -> TraceProviderStat {
    return TraceProviderStat(turns: 0, sum_tps: 0, sum_ms: 0, max_ms: 0, sum_decode_ms: 0, sum_output_tokens: 0, sum_decode_tokens: 0)
}

priv fn trace_analyze_i64(line: str, key: str, dflt: i64) -> i64 {
    return match json_get_i64(line, key) {
        Ok(v) => v
        Err(_) => dflt
    }
}

priv fn trace_analyze_str(line: str, key: str, dflt: str) -> str {
    return match json_get_str(line, key) {
        Ok(v) => v
        Err(_) => dflt
    }
}

priv fn trace_analyze_bool(line: str, key: str, dflt: bool) -> bool {
    return match json_get_bool(line, key) {
        Ok(v) => v
        Err(_) => dflt
    }
}

priv fn trace_analyze_pct(part: i64, total: i64) -> i64 {
    if total <= 0 or part <= 0 {
        return 0
    }
    return (part * 100) / total
}

fn analyze_trace_file(path: str) -> Result<str, str> needs { fs } {
    let content = fs_read_text(path)?
    return Ok(analyze_trace_jsonl(content))
}

fn analyze_trace_jsonl(content: str) -> str {
    let mut turns: i64 = 0
    let mut streamed_n: i64 = 0
    let mut err_n: i64 = 0
    let mut llm_ms: i64 = 0
    let mut tool_ms: i64 = 0
    let mut prompt_tok: i64 = 0
    let mut cached_tok: i64 = 0
    let mut output_tok: i64 = 0
    let mut cost_micro: i64 = 0
    let mut slow_cnt: i64 = 0
    let mut slow_ms: i64 = 0
    let mut big_out: i64 = 0
    let mut length_stops: i64 = 0
    let mut run_outcome = "unknown"
    let mut merges_ok: i64 = 0
    let mut merges_failed: i64 = 0
    let mut recorded_merges_ok: i64 = -1
    let mut recorded_merges_failed: i64 = -1
    let mut prov: Map<str, TraceProviderStat> = {}
    let mut tools: Map<str, TraceToolStat> = {}
    let mut rejects: Map<str, i64> = {}
    let mut merge_failures: Map<str, i64> = {}
    for raw in content.lines() {
        let line = raw.trim()
        if line.len() == 0 {
            continue
        }
        let kind = trace_analyze_str(line, "event", "")
        if kind == "run_summary" {
            run_outcome = trace_analyze_str(line, "outcome", "unknown")
            recorded_merges_ok = trace_analyze_i64(line, "merges_ok", -1)
            recorded_merges_failed = trace_analyze_i64(line, "merges_failed", -1)
        } else if kind == "refinery_merge" {
            let outcome = trace_analyze_str(line, "outcome", "")
            if trace_analyze_bool(line, "ok", outcome == "ok") {
                merges_ok += 1
            } else {
                merges_failed += 1
                let phase = trace_analyze_str(line, "failure_phase", "").trim()
                let reason = if phase != "" { phase } else if outcome != "" { outcome } else { "unknown" }
                merge_failures.set(reason, merge_failures.get(reason).unwrap_or(0) + 1)
            }
        } else if kind == "llm_turn" {
            let provider = trace_analyze_str(line, "provider", "").trim()
            let pkey = if provider != "" { provider } else { "unknown" }
            let total_ms = max(trace_analyze_i64(line, "total_ms", 0), 0)
            let tps = max(trace_analyze_i64(line, "decode_tps", 0), 0)
            let ptok = max(trace_analyze_i64(line, "prompt_tokens", 0), 0)
            let ctok = max(trace_analyze_i64(line, "cached_tokens", 0), 0)
            let otok = max(trace_analyze_i64(line, "output_tokens", 0), 0)
            let dms = trace_analyze_i64(line, "decode_ms", 0)
            let outcome = trace_analyze_str(line, "outcome", "ok").trim()
            let err = trace_analyze_str(line, "error", "")
            let cost = trace_analyze_i64(line, "cost_micro_usd", 0)
            let settled = trace_analyze_i64(line, "settled_micro_usd", -1)
            turns = turns + 1
            if trace_analyze_bool(line, "streamed", false) {
                streamed_n = streamed_n + 1
            }
            if outcome == "error" or outcome == "failed" or err.len() > 0 {
                err_n = err_n + 1
            }
            if trace_analyze_str(line, "finish_reason", "") == "length" {
                length_stops += 1
            }
            llm_ms = llm_ms + total_ms
            prompt_tok = prompt_tok + ptok
            cached_tok = cached_tok + ctok
            output_tok = output_tok + otok
            cost_micro = add_cost_units(cost_micro, if settled >= 0 { settled } else { cost })
            if total_ms >= 30000 {
                slow_cnt = slow_cnt + 1
                slow_ms = slow_ms + total_ms
            }
            if otok >= 10000 {
                big_out = big_out + 1
            }
            let mut st = prov.get(pkey).unwrap_or(trace_empty_provider_stat())
            st.turns = st.turns + 1
            st.sum_tps = st.sum_tps + tps
            st.sum_ms = st.sum_ms + total_ms
            st.sum_output_tokens += otok
            if dms > 0 {
                st.sum_decode_ms = st.sum_decode_ms + dms
                st.sum_decode_tokens += otok
            }
            if total_ms > st.max_ms {
                st.max_ms = total_ms
            }
            prov.set(pkey, st)
        } else if kind == "peer_review" {
            let cost = trace_analyze_i64(line, "cost_micro_usd", 0)
            cost_micro = add_cost_units(cost_micro, trace_analyze_i64(line, "settled_micro_usd", cost))
        } else if kind == "tool_call" {
            let dur = max(trace_analyze_i64(line, "duration_ms", 0), 0)
            tool_ms = tool_ms + dur
            let reason = trace_analyze_str(line, "rejection_reason", "").trim()
            let tool = trace_analyze_str(line, "tool", "unknown")
            let outcome = trace_analyze_str(line, "outcome", "")
            let mut counts = tools.get(tool).unwrap_or(TraceToolStat(ok: 0, err: 0))
            if trace_analyze_bool(line, "ok", outcome == "ok") {
                counts.ok += 1
            } else {
                counts.err += 1
            }
            tools.set(tool, counts)
            if reason.len() > 0 {
                let cur = match rejects.get(reason) {
                    Some(v) => v
                    None => 0
                }
                rejects.set(reason, cur + 1)
            }
        }
    }
    let total_time = llm_ms + tool_ms
    let hit_pct = trace_analyze_pct(cached_tok, prompt_tok)
    let usd = f64(cost_micro) / 1000000.0
    let mut out: [str] = []
    let ok_count = if recorded_merges_ok >= 0 { recorded_merges_ok } else { merges_ok }
    let failed_count = if recorded_merges_failed >= 0 { recorded_merges_failed } else { merges_failed }
    let wall_tps = if llm_ms > 0 { (output_tok * 1000) / llm_ms } else { 0 }
    out.push(f"Run outcome: {run_outcome} | merges_ok={ok_count} merges_failed={failed_count}")
    for reason in merge_failures.keys() {
        out.push(f"  {reason}: {merge_failures.get(reason).unwrap_or(0)}")
    }
    out.push(f"LLM turns: {turns} (streamed: {streamed_n} / {trace_analyze_pct(streamed_n, turns)}%, errors: {err_n})")
    out.push(f"Length truncations: {length_stops} | wall_tps={wall_tps}")
    out.push(f"Time split: LLM {llm_ms} ms ({trace_analyze_pct(llm_ms, total_time)}%) | Tools {tool_ms} ms ({trace_analyze_pct(tool_ms, total_time)}%)")
    out.push(f"Tokens: prompt={prompt_tok} cached={cached_tok} ({hit_pct}% hit) output={output_tok} | cost=${fmt_f64(usd, 4)}")
    out.push(f"Slow turns (>=30s): {slow_cnt} ({slow_ms} ms, {trace_analyze_pct(slow_ms, llm_ms)}% of LLM time) | >=10k out: {big_out}")
    out.push("Providers:")
    if prov.len() == 0 {
        out.push("  (none)")
    } else {
        for pkey in prov.keys() {
            let st = prov.get(pkey).unwrap_or(trace_empty_provider_stat())
            let avg_tps = if st.sum_decode_ms > 0 {
                (st.sum_decode_tokens * 1000) / st.sum_decode_ms
            } else if st.turns > 0 {
                st.sum_tps / st.turns
            } else {
                0
            }
            let avg_ms = if st.turns > 0 { st.sum_ms / st.turns } else { 0 }
            let provider_wall_tps = if st.sum_ms > 0 { (st.sum_output_tokens * 1000) / st.sum_ms } else { 0 }
            out.push(f"  {pkey}: turns={st.turns} avg_tps={avg_tps} avg_ms={avg_ms} max_ms={st.max_ms} wall_tps={provider_wall_tps}")
        }
    }
    out.push("Tool calls:")
    if tools.len() == 0 { out.push("  (none)") }
    for tool in tools.keys() {
        let counts = tools.get(tool).unwrap_or(TraceToolStat(ok: 0, err: 0))
        out.push(f"  {tool}: ok={counts.ok} err={counts.err}")
    }
    out.push("Rejections:")
    if rejects.len() == 0 {
        out.push("  (none)")
    } else {
        for reason in rejects.keys() {
            let cnt = match rejects.get(reason) {
                Some(v) => v
                None => 0
            }
            out.push(f"  {reason}: {cnt}")
        }
    }
    return str_join(out, "\n")
}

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
    worker_id: str
    cycle: i64
    verdict: str
    reason: str
    issues_count: i64
    latency_ms: i64
    cost_micro_usd: i64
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
    llm_turns: i64
    merges_ok: i64
    merges_failed: i64
    refinery_poisoned: bool
}

struct TraceWriter {
    path: str
    pending_lines: [str]
    flush_threshold: i64
    write_errors: i64
    flush_count: i64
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

priv fn trace_append_batch(path: str, batch: str) -> bool needs { fs } {
    if path == "" or batch == "" {
        return true
    }
    match fs_append_text(path, batch) {
        Ok(_) {
            return true
        }
        Err(_) {
            return false
        }
    }
}

priv fn trace_write_line(handle: TraceHandle, line: str) needs { fs } {
    lock handle.write_mu as mut w {
        if w.path != "" {
            w.pending_lines.push(line)
            let limit = if w.flush_threshold < 1 { 1 } else { w.flush_threshold }
            if w.pending_lines.len() >= limit {
                let batch = str_join(w.pending_lines, "")
                w.pending_lines = []
                w.flush_count = w.flush_count + 1
                if not trace_append_batch(w.path, batch) {
                    w.write_errors = w.write_errors + 1
                }
            }
        }
    }
}

fn trace_flush(handle: TraceHandle) -> i64 needs { fs } {
    let mut wrote: i64 = 0
    lock handle.write_mu as mut w {
        if w.path != "" and w.pending_lines.len() > 0 {
            let batch = str_join(w.pending_lines, "")
            wrote = w.pending_lines.len()
            w.pending_lines = []
            w.flush_count = w.flush_count + 1
            if not trace_append_batch(w.path, batch) {
                w.write_errors = w.write_errors + 1
            }
        }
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

fn trace_new_with_run_id(path: str, run_id: str, start_ms: i64) -> Result<TraceHandle, str> needs { fs } {
    if path != "" {
        let parent = trace_parent_dir(path)
        if parent != "" {
            fs_mkdir_all(parent)?
        }
        let _ = fs_write_text(path, "")?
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
        llm_turns: 0,
        merges_ok: 0,
        merges_failed: 0,
        refinery_poisoned: false
    ))
    let wmu = Mutex.new(TraceWriter(
        path: path,
        pending_lines: [],
        flush_threshold: 32,
        write_errors: 0,
        flush_count: 0
    ))
    return Ok(TraceHandle(state: st, write_mu: wmu))
}

fn trace_new(path: str, start_ms: i64) -> Result<TraceHandle, str> needs { fs } {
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
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
        st.total_llm_ms = st.total_llm_ms + max(total_ms, 0)
        st.total_queue_wait_ms = st.total_queue_wait_ms + max(queue_wait_ms, 0)
        st.total_cost_micro_usd = st.total_cost_micro_usd + max(settled_micro_usd, 0)
        st.total_overrun_micro_usd = st.total_overrun_micro_usd + max(overrun_micro_usd, 0)
        st.total_forfeited_micro_usd = st.total_forfeited_micro_usd + max(forfeited_micro_usd, 0)
        if outcome == "ok" {
            st.sum_cache_hit_pct = st.sum_cache_hit_pct + cache_hit_pct
            st.sum_decode_tps = st.sum_decode_tps + decode_tps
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
        decode_ms: decode_ms,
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
    let ts = now_ms()
    let mut rid = ""
    let mut seq: i64 = 0
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
        st.total_cost_micro_usd = st.total_cost_micro_usd + max(cost_micro_usd, 0)
    }
    let ev = PeerReviewEvent(
        event: "peer_review",
        run_id: rid,
        task_id: task_id,
        span_id: f"span_{seq}",
        ts_ms: ts,
        start_ms: start_ms,
        end_ms: end_ms,
        worker_id: worker_id,
        cycle: cycle,
        verdict: verdict,
        reason: reason,
        issues_count: issues_count,
        latency_ms: latency_ms,
        cost_micro_usd: cost_micro_usd,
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
    lock handle.state as mut st {
        st.next_span_seq = st.next_span_seq + 1
        seq = st.next_span_seq
        rid = st.run_id
        st.total_refinery_ms = st.total_refinery_ms + max(merge_ms, 0) + max(verify_ms, 0) + max(rollback_ms, 0)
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
        let avg_tps = if st.llm_turns > 0 { st.sum_decode_tps / st.llm_turns } else { 0 }
        let work_sum = if st.sum_worker_wall_ms > 0 { st.sum_worker_wall_ms } else { st.total_llm_ms }
        let cfactor = f64(work_sum) / f64(trt)
        let out_status = if st.refinery_poisoned { "refinery_poisoned" } else if st.merges_failed > 0 { "partial_failure" } else { "ok" }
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
    let line = json_encode(summary) + "\n"
    trace_write_line(handle, line)
    let _ = trace_flush(handle)
    return summary
}

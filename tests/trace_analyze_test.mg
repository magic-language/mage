import "../src/trace"
import "../src/tools"

priv fn ta_line(event: str, provider: str, model: str, streamed: bool, total_ms: i64, decode_tps: i64, prompt_tokens: i64, cached_tokens: i64, output_tokens: i64, cost_micro_usd: i64, outcome: str, error: str) -> str {
    return json_encode(LlmTurnEvent(
        event: event,
        run_id: "run_a",
        task_id: "t1",
        span_id: "span_1",
        ts_ms: 1000,
        start_ms: 1000,
        end_ms: 1000 + total_ms,
        outcome: outcome,
        worker_id: "worker-1",
        turn: 1,
        attempt: 1,
        model: model,
        provider: provider,
        http_status: 200,
        finish_reason: "stop",
        backoff_ms: 0,
        request_bytes: 1024,
        context_chars: 512,
        prompt_tokens: prompt_tokens,
        cached_tokens: cached_tokens,
        output_tokens: output_tokens,
        cache_hit_pct: 0,
        ttft_ms: 10,
        decode_ms: total_ms,
        total_ms: total_ms,
        decode_tps: decode_tps,
        cost_micro_usd: cost_micro_usd,
        reserved_micro_usd: 0,
        settled_micro_usd: cost_micro_usd,
        forfeited_micro_usd: 0,
        overrun_micro_usd: 0,
        queue_wait_ms: 0,
        reasoning_chunks: 0,
        reasoning_chars: 0,
        streamed: streamed,
        error: error
    ))
}

priv fn ta_tool_line(tool: str, duration_ms: i64, ok: bool, rejection_reason: str) -> str {
    return json_encode(ToolCallEvent(
        event: "tool_call",
        run_id: "run_a",
        task_id: "t1",
        span_id: "span_2",
        ts_ms: 1200,
        start_ms: 1200,
        end_ms: 1200 + duration_ms,
        outcome: if ok { "ok" } else { "error" },
        worker_id: "worker-1",
        turn: 1,
        tool: tool,
        category: "exec",
        duration_ms: duration_ms,
        queue_wait_ms: 0,
        exit_code: if ok { 0 } else { 1 },
        files_scanned: 0,
        bytes_scanned: 0,
        matches: 0,
        ok: ok,
        rejection_reason: rejection_reason
    ))
}

priv fn ta_synthetic_jsonl() -> str {
    let mut lines: [str] = []
    lines.push(ta_line("llm_turn", "openrouter", "deepseek/v4.1-flash", true, 2000, 400, 1000, 800, 500, 1200, "ok", ""))
    lines.push(ta_line("llm_turn", "openrouter", "deepseek/v4.1-flash", true, 31000, 600, 2000, 1000, 12000, 3400, "ok", ""))
    lines.push("")
    lines.push(ta_line("llm_turn", "anthropic", "claude-sonnet-4-5", false, 5000, 200, 3000, 1500, 900, 2100, "ok", ""))
    lines.push(ta_line("llm_turn", "anthropic", "claude-sonnet-4-5", false, 1000, 0, 0, 0, 0, 0, "error", "http_500"))
    lines.push(ta_tool_line("run", 400, true, ""))
    lines.push(ta_tool_line("run", 100, false, "policy_denied"))
    lines.push(ta_tool_line("search", 50, false, "policy_denied"))
    lines.push(ta_tool_line("edit", 25, false, "stale_rev"))
    return str_join(lines, "\n")
}

test "trace analyzer aggregates streamed turns, slow turns, providers, and rejections" {
    let report = analyze_trace_jsonl(ta_synthetic_jsonl())
    assert report.contains("LLM turns: 4 (streamed: 2 / 50%, errors: 1)")
    assert report.contains("Time split: LLM 39000 ms (98%) | Tools 575 ms (1%)")
    assert report.contains("Tokens: prompt=6000 cached=3300 (55% hit) output=13400 | cost=$0.0067")
    assert report.contains("Slow turns (>=30s): 1 (31000 ms, 79% of LLM time) | >=10k out: 1")
    assert report.contains("  anthropic: turns=2 avg_tps=150 avg_ms=3000 max_ms=5000")
    assert report.contains("  openrouter: turns=2 avg_tps=378 avg_ms=16500 max_ms=31000")
    assert report.contains("  policy_denied: 2")
    assert report.contains("  stale_rev: 1")
    assert not report.contains("http_500:")
}

test "trace analyzer handles empty input and tool only traces" {
    let empty_report = analyze_trace_jsonl("")
    assert empty_report.contains("LLM turns: 0 (streamed: 0 / 0%, errors: 0)")
    assert empty_report.contains("Time split: LLM 0 ms (0%) | Tools 0 ms (0%)")
    assert empty_report.contains("Tokens: prompt=0 cached=0 (0% hit) output=0 | cost=$0.0000")
    assert empty_report.contains("Slow turns (>=30s): 0 (0 ms, 0% of LLM time) | >=10k out: 0")
    assert empty_report.contains("  (none)")

    let mut lines: [str] = []
    lines.push(ta_tool_line("run", 700, true, ""))
    lines.push(ta_tool_line("run", 300, false, "policy_denied"))
    let tool_report = analyze_trace_jsonl(str_join(lines, "\n"))
    assert tool_report.contains("LLM turns: 0 (streamed: 0 / 0%, errors: 0)")
    assert tool_report.contains("Time split: LLM 0 ms (0%) | Tools 1000 ms (100%)")
    assert tool_report.contains("  policy_denied: 1")
}

test "trace analyzer reports outcome, merge failures, tools, truncations, and wall clock TPS" {
    let body = r#"
{"event":"llm_turn","provider":"local","output_tokens":150,"total_ms":1000,"decode_ms":500,"finish_reason":"length"}
{"event":"llm_turn","provider":"local","output_tokens":50,"total_ms":1000,"decode_ms":0,"finish_reason":"stop"}
{"event":"tool_call","tool":"run","ok":true}
{"event":"tool_call","tool":"run","ok":false}
{"event":"tool_call","tool":"write","ok":true}
{"event":"refinery_merge","ok":true}
{"event":"refinery_merge","ok":false,"failure_phase":"verify_failed"}
{"event":"refinery_merge","ok":false,"outcome":"hard_timeout"}
{"event":"run_summary","outcome":"failed","merges_ok":2,"merges_failed":2}
"#
    let report = analyze_trace_jsonl(body)
    assert report.contains("Run outcome: failed | merges_ok=2 merges_failed=2")
    assert report.contains("  verify_failed: 1")
    assert report.contains("  hard_timeout: 1")
    assert report.contains("  run: ok=1 err=1")
    assert report.contains("  write: ok=1 err=0")
    assert report.contains("Length truncations: 1 | wall_tps=100")
    assert report.contains("local: turns=2 avg_tps=300 avg_ms=1000 max_ms=1000 wall_tps=100")
    assert analyze_trace_jsonl(r#"{"event":"refinery_merge","ok":true}"#).contains("merges_ok=1 merges_failed=0")
}

test "trace CLI accepts both help flags and both analyzer forms" with fs, exec, env, rand {
    let path = f"/tmp/mage_trace_cli_{rand_u64()}.jsonl"
    defer fs_remove(path)
    fs_write_text(path, r#"{"event":"run_summary","outcome":"failed","merges_ok":0,"merges_failed":1}"#)?
    let magic = resolve_magic_bin()
    for flag in ["--help", "-h"] {
        let (rc, out, _) = exec_run(magic, ["run", "src/main.mg", "--", "trace", flag], "", 12000)?
        assert rc == 0
        assert out.trim() == "usage: mage trace [analyze] <path.jsonl>"
    }
    let (rc, out, _) = exec_run(magic, ["run", "src/main.mg", "--", "trace", "analyze", path], "", 12000)?
    let (legacy_rc, legacy_out, _) = exec_run(magic, ["run", "src/main.mg", "--", "trace", path], "", 12000)?
    assert rc == 0 and legacy_rc == 0
    assert out.contains("Run outcome: failed | merges_ok=0 merges_failed=1")
    assert out == legacy_out
}

test "trace analyzer reads trace files written by the trace writer" with fs, rand, fake_clock(1000) {
    let path = f"/tmp/mage_trace_analyze_{rand_u64()}.jsonl"
    let h = trace_new_with_run_id(path, "run_an", 1000)?
    trace_emit_llm_turn_ex(h, "t1", "worker-1", 1, 1, "deepseek/v4.1-flash", "openrouter", 200, "stop", 0, 2048, 1800, 1000, 400, 250, 40, 1000, 1000 + 2000, 100, 1900, 2000, 500, 900, 900, 900, 0, 0, 0, 0, 0, true, "ok", "")
    trace_emit_tool_call_ex(h, "t1", "worker-1", 1, "run", "exec", 3000, 3400, 400, 0, 0, 0, 0, 0, true, "")
    let _ = trace_flush(h)
    let report = analyze_trace_file(path)?
    assert report.contains("LLM turns: 1 (streamed: 1 / 100%, errors: 0)")
    assert report.contains("Time split: LLM 2000 ms (83%) | Tools 400 ms (16%)")
    assert report.contains("  openrouter: turns=1 avg_tps=131 avg_ms=2000 max_ms=2000")
    let _ = fs_remove(path)
}

priv fn ta_emit_alert_n(h: TraceHandle, n: i64) needs { fs, clock } {
    let mut i: i64 = 0
    while i < n {
        trace_emit_watchdog_alert(h, "t1", "w1", "heartbeat", "tick")
        i += 1
    }
}

test "trace writer flushes immediately on trace_flush and records last_flush_ms" with fs, rand, fake_clock(1000) {
    let path = f"/tmp/mage_trace_flush_ts_{rand_u64()}.jsonl"
    let h = trace_new_with_run_id(path, "run_flush", 1000)?
    assert trace_last_flush_ms(h) == 1000
    ta_emit_alert_n(h, 3)
    assert trace_pending_count(h) == 3
    assert trace_flush_count(h) == 0
    advance_clock(500)
    let wrote = trace_flush(h)
    assert wrote == 3
    assert trace_flush_count(h) == 1
    assert trace_pending_count(h) == 0
    assert trace_last_flush_ms(h) == 1500
    let body = fs_read_text(path)?
    assert body.lines().len() == 3
    let _ = fs_remove(path)
}

test "trace writer flushes buffer to disk once one second elapses" with fs, rand, fake_clock(2000) {
    let path = f"/tmp/mage_trace_time_flush_{rand_u64()}.jsonl"
    let h = trace_new_with_run_id(path, "run_time", 2000)?
    ta_emit_alert_n(h, 5)
    assert trace_pending_count(h) == 5
    assert trace_flush_count(h) == 0
    let before = fs_read_text(path)?
    assert before.lines().len() == 0
    advance_clock(999)
    ta_emit_alert_n(h, 1)
    assert trace_flush_count(h) == 0
    assert trace_pending_count(h) == 6
    advance_clock(1)
    ta_emit_alert_n(h, 1)
    assert trace_flush_count(h) == 1
    assert trace_pending_count(h) == 0
    assert trace_last_flush_ms(h) == 3000
    let after = fs_read_text(path)?
    assert after.lines().len() == 7
    let _ = fs_remove(path)
}

test "trace writer flushes early once sixteen buffered lines accumulate" with fs, rand, fake_clock(5000) {
    let path = f"/tmp/mage_trace_batch16_{rand_u64()}.jsonl"
    let h = trace_new_with_run_id(path, "run_batch", 5000)?
    ta_emit_alert_n(h, 15)
    assert trace_flush_count(h) == 0
    assert trace_pending_count(h) == 15
    ta_emit_alert_n(h, 1)
    assert trace_flush_count(h) == 1
    assert trace_pending_count(h) == 0
    ta_emit_alert_n(h, 16)
    assert trace_flush_count(h) == 2
    assert trace_pending_count(h) == 0
    assert trace_write_errors(h) == 0
    let body = fs_read_text(path)?
    assert body.lines().len() == 32
    let _ = fs_remove(path)
}

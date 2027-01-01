import ../src/adapters
import ../src/billing
import ../src/budget
import ../src/config
import ../src/coordinator
import ../src/jobs
import ../src/loop_guard
import ../src/lsp
import ../src/main
import ../src/mcp
import ../src/oracle
import ../src/plugins
import ../src/provider
import ../src/refinery
import ../src/review
import ../src/session
import ../src/tools
import ../src/trace
import ../src/tui
import ../src/wal
import ../src/watchdog
import ./support/promotion
import std/http as http

test "structured waterfall trace emits all spans, concurrency_factor, and run_summary" with fs, fake_clock(1000), rand {
    let path = f"/tmp/mage_test_trace_{rand_u64()}.jsonl"
    let t0 = now_ms()
    let handle = trace_new_with_run_id(path, "run_test_1", t0)?
    trace_emit_worktree_op(handle, "t1", "worker-1", "worktree_add", t0, t0 + 12, 12, true, "mage/1/t1")
    trace_emit_llm_turn(handle, "t1", "worker-1", 1, 1, "deepseek/v4.1-flash", "DeepSeek", 200, "tool_calls", 0, 2048, 1800, 1000, 800, 120, 80, t0 + 12, t0 + 422, 110, 300, 410, 400, 500, 4500, 500, 0, 0, 5, true, "ok", "")
    trace_emit_tool_call(handle, "t1", "worker-1", 1, "run", "exec", t0 + 422, t0 + 430, 8, 2, 1, 0, 0, 0, false)
    trace_emit_refinery_merge(handle, "worker-1", "t1", t0 + 430, t0 + 473, 2, 3, 25, 18, 0, 0, "", "", "", true)
    trace_record_worker_wall(handle, 473)
    let sum = trace_emit_summary(handle, 2)
    assert sum.total_turns == 1
    assert sum.avg_cache_hit_pct == 80
    assert sum.avg_decode_tps == 400
    assert sum.total_cost_micro_usd == 500
    assert sum.merges_ok == 1

    let raw = fs_read_text(path)?
    let lines = raw.lines()
    assert lines.len() == 5
    assert json_valid(lines[0]) and lines[0].contains("\"event\":\"worktree_op\"") and lines[0].contains("\"phase\":\"worktree_add\"")
    assert json_valid(lines[1]) and lines[1].contains("\"event\":\"llm_turn\"") and lines[1].contains("\"run_id\":\"run_test_1\"") and lines[1].contains("\"http_status\":200")
    assert json_valid(lines[2]) and lines[2].contains("\"event\":\"tool_call\"") and lines[2].contains("\"exit_code\":1") and lines[2].contains("\"ok\":false")
    assert json_valid(lines[3]) and lines[3].contains("\"event\":\"refinery_merge\"") and lines[3].contains("\"rollback_ms\":0")
    assert json_valid(lines[4]) and lines[4].contains("\"event\":\"run_summary\"") and lines[4].contains("\"concurrency_factor\":") and not lines[4].contains("parallel_speedup")
    let _ = fs_remove(path)
}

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
        let (rc, out, _) = exec_run(magic, ["run", "src/main.mg", "--", "trace", flag], "", 45000)?
        assert rc == 0
        assert out.trim() == "usage: mage trace [analyze] <path.jsonl>"
    }
    let (rc, out, _) = exec_run(magic, ["run", "src/main.mg", "--", "trace", "analyze", path], "", 45000)?
    let (legacy_rc, legacy_out, _) = exec_run(magic, ["run", "src/main.mg", "--", "trace", path], "", 45000)?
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

test "failed single worker summary records failure without merge events" with fs, rand, fake_clock(1000) {
    let path = f"/tmp/mage_trace_failed_{rand_u64()}.jsonl"
    defer fs_remove(path)
    let handle = trace_new_with_run_id(path, "failed_session", now_ms())?
    let summary = trace_emit_summary_outcome(handle, 1, "failed")
    assert summary.outcome == "failed"
    assert summary.merges_ok == 0 and summary.merges_failed == 0
    let line = fs_read_text(path)?.trim()
    assert json_get_str(line, "event")? == "run_summary"
    assert json_get_str(line, "outcome")? == "failed"
}

priv fn tt_emit(
    h: TraceHandle,
    turn: i64,
    provider: str,
    output_tokens: i64,
    decode_ms: i64,
    total_ms: i64,
    decode_tps: i64
) needs { fs, clock } {
    trace_emit_llm_turn(
        h,
        "t1",
        "worker-1",
        turn,
        1,
        "deepseek/v4.1-flash",
        provider,
        200,
        "stop",
        0,
        1024,
        512,
        1000,
        200,
        output_tokens,
        20,
        1000,
        1000 + total_ms,
        10,
        decode_ms,
        total_ms,
        decode_tps,
        100,
        100,
        100,
        0,
        0,
        0,
        true,
        "ok",
        ""
    )
}

test "trace writer appends across sessions instead of truncating prior history" with fs, rand, fake_clock(1000) {
    let path = f"/tmp/mage_trace_append_{rand_u64()}.jsonl"
    let h1 = trace_new_with_run_id(path, "run_first", 1000)?
    tt_emit(h1, 1, "openrouter", 500, 1000, 1200, 500)
    tt_emit(h1, 2, "openrouter", 600, 1200, 1400, 500)
    let wrote1 = trace_flush(h1)
    assert wrote1 == 2
    let after_first = fs_read_text(path)?
    assert after_first.lines().len() == 2

    let h2 = trace_new_with_run_id(path, "run_second", 5000)?
    tt_emit(h2, 1, "anthropic", 700, 1400, 1600, 500)
    let wrote2 = trace_flush(h2)
    assert wrote2 == 1
    let after_second = fs_read_text(path)?
    let lines = after_second.lines()
    assert lines.len() == 3
    assert after_second.contains("run_first")
    assert after_second.contains("run_second")
    assert lines[0].contains("run_first") and lines[1].contains("run_first")
    assert lines[2].contains("run_second")
    let _ = fs_remove(path)
}

test "trace flush retries retained lines without carrying forward the error result" with fs, exec, rand, fake_clock(1000) {
    let path = f"/tmp/mage_trace_retry_{rand_u64()}.jsonl"
    let h = trace_new_with_run_id(path, "run_retry", 1000)?
    tt_emit(h, 1, "openrouter", 500, 1000, 1200, 500)
    tt_emit(h, 2, "openrouter", 600, 1200, 1400, 500)
    assert fs_remove(path) == 0
    fs_mkdir_all(path)?
    assert trace_flush(h) == -1
    assert trace_pending_count(h) == 2
    assert trace_write_errors(h) == 1
    let (exit_code, _, _) = exec_run("rmdir", [path], "/tmp", 1000)?
    assert exit_code == 0
    assert trace_flush(h) == 2
    assert trace_pending_count(h) == 0
    assert trace_flush(h) == 0
    assert trace_write_errors(h) == 1
    let lines = fs_read_text(path)?.lines()
    assert lines.len() == 2
    assert lines[0].contains("run_retry") and lines[1].contains("run_retry")
    let _ = fs_remove(path)
}

test "trace summary computes weighted tps ignoring 1ms burst spikes" with fs, rand, fake_clock(2000) {
    let path = f"/tmp/mage_trace_weighted_tps_{rand_u64()}.jsonl"
    let h = trace_new_with_run_id(path, "run_tps", 2000)?
    tt_emit(h, 1, "openrouter", 1, 1, 2, 585000)
    tt_emit(h, 2, "openrouter", 2000, 4000, 4200, 500)
    tt_emit(h, 3, "openrouter", 99999, 0, 5, 999999)
    let sum = trace_emit_summary(h, 1)
    assert sum.total_turns == 3
    assert sum.avg_decode_tps == 500

    let content = fs_read_text(path)?
    let report = analyze_trace_jsonl(content)
    assert report.contains("openrouter: turns=3 avg_tps=500")
    let _ = fs_remove(path)
}

test "claude-haiku-5.5 pricing lookup and charge math" {
    let p = lookup_model_price("anthropic", "claude-haiku-5.5")?
    assert p.provider == "anthropic"
    assert p.model_prefix == "claude-haiku-5.5"
    assert p.input_nano_per_tok == 100
    assert p.output_nano_per_tok == 500
    let p_prefixed = lookup_model_price("anthropic", "anthropic/claude-haiku-5.5-20260101")?
    assert p_prefixed.model_prefix == "claude-haiku-5.5"
    let p_dated = lookup_model_price("", "CLAUDE-HAIKU-5.5")?
    assert p_dated.output_nano_per_tok == 500
    let rec = compute_turn_charge(BillingMode.ApiMetered, "anthropic", "claude-haiku-5.5", 1000000, 1000000, 0, 0)
    assert rec.pricing_known
    assert rec.cost_micro_usd == 600000
    let unknown = lookup_model_price("anthropic", "claude-haiku-5.5-unknown-prefix-x")
    assert unknown.is_some()
    let none = lookup_model_price_in([], "anthropic", "claude-haiku-5.5")
    assert none.is_none()
}

test "openrouter live pricing parse, cache ttl, and static fallback" {
    let body = r#"{"data":[{"id":"anthropic/claude-haiku-5.5","pricing":{"prompt":"0.0000001","completion":"0.0000005","input_cache_read":"0.00000001","input_cache_write":"0.000000125"}},{"id":"openai/gpt-5","pricing":{"prompt":"0.00000125","completion":"0.00001"}},{"id":"broken/row","pricing":{"prompt":"0","completion":"0"}}]}"#
    let rows = parse_openrouter_pricing_json(body)
    assert rows.len() == 2
    assert lookup_model_price_in(rows, "anthropic", "claude-haiku-5.5").is_some()
    let live_haiku = lookup_model_price_in(rows, "anthropic", "claude-haiku-5.5")?
    assert live_haiku.price_version == "openrouter-live-v1"
    assert live_haiku.input_nano_per_tok == 100
    assert live_haiku.output_nano_per_tok == 500
    assert live_haiku.cache_read_nano_per_tok == 10
    assert live_haiku.cache_write_nano_per_tok == 125
    let live_gpt5 = lookup_model_price_in(rows, "openai", "gpt-5")?
    assert live_gpt5.input_nano_per_tok == 1250
    assert live_gpt5.output_nano_per_tok == 10000

    assert parse_openrouter_pricing_json("").len() == 0
    assert parse_openrouter_pricing_json("not json at all").len() == 0
    assert parse_openrouter_pricing_json(r#"{"data":[]}"#).len() == 0

    let encoded = openrouter_cache_encode(5000, body)
    let (fetched_at, raw) = openrouter_cache_decode(encoded)
    assert fetched_at == 5000
    assert parse_openrouter_pricing_json(raw).len() == 2
    assert openrouter_cache_decode("garbage").0 == 0
    assert openrouter_cache_is_fresh(5000, 5000 + 86400000)
    assert not openrouter_cache_is_fresh(5000, 5000 + 86400001)
    assert not openrouter_cache_is_fresh(0, 1000)
    assert not openrouter_cache_is_fresh(9000, 5000)

    assert openrouter_usd_per_token_to_nano("0.00000125") == 1250
    assert openrouter_usd_per_token_to_nano("") == 0
    assert openrouter_usd_per_token_to_nano("-1.0") == 0
}

test "provider reported usage cost wins when non-negative and falls back when missing" {
    let rec = compute_turn_charge(BillingMode.ApiMetered, "anthropic", "claude-haiku-5.5", 1000000, 1000000, 0, 0)
    assert rec.cost_micro_usd == 600000
    let reported = apply_reported_usage_cost(rec, 4321)
    assert reported.cost_micro_usd == 4321
    assert reported.pricing_known
    assert reported.note == "provider_reported_cost"
    let zero = apply_reported_usage_cost(rec, 0)
    assert zero.cost_micro_usd == 0
    assert zero.pricing_known
    assert zero.note == "provider_reported_cost"
    let negative = apply_reported_usage_cost(rec, -1)
    assert negative.cost_micro_usd == 600000
    assert negative.note == "metered"
    assert resolve_usage_cost_micro_usd(4321, 600000) == 4321
    assert resolve_usage_cost_micro_usd(0, 600000) == 0
    assert resolve_usage_cost_micro_usd(-1, 600000) == 600000
    assert resolve_usage_cost_micro_usd(-1, -5) == 0
}

test "trace span attribution records actual non-zero duration_ms and total_ms on peer_review and refinery_merge" with fs, fake_clock(70000), rand {
    let path = f"/tmp/mage_workflow_trace_{rand_u64()}.jsonl"
    let handle = trace_new_with_run_id(path, "run_span_workflow", 70000)?
    trace_emit_peer_review(handle, "t1", "rev-1", 1, "approve", "looks clean", 0, 70100, 70375, 0, 150, "gpt-4.1", "openai")
    trace_emit_refinery_merge(handle, "w1", "t1", 70400, 70820, 5, 10, 120, 280, 0, 0, "", "", "", true)
    let _ = trace_flush(handle)

    let raw = fs_read_text(path)?
    let lines = raw.lines()
    assert lines.len() == 2
    assert json_valid(lines[0])
    assert json_get_str(lines[0], "event")? == "peer_review"
    assert json_get_i64(lines[0], "duration_ms")? == 275
    assert json_get_i64(lines[0], "total_ms")? == 275
    assert json_get_i64(lines[0], "latency_ms")? == 275

    assert json_valid(lines[1])
    assert json_get_str(lines[1], "event")? == "refinery_merge"
    assert json_get_i64(lines[1], "duration_ms")? == 420
    assert json_get_i64(lines[1], "total_ms")? == 420
    let _ = fs_remove(path)
}

test "trace_flush returns -1 and retains pending batch when destination is unwritable" with fs, exec, fake_clock(1000), rand {
    let tag = f"{rand_u64()}"
    let bad_dir = f"/tmp/mage_ro_trace_{tag}"
    fs_mkdir_all(bad_dir)?
    let th = trace_new_with_run_id(bad_dir, "r_bad", 1000)?
    trace_emit_watchdog_alert(th, "t1", "w1", "probe", "detail")
    let rc = trace_flush(th)
    assert rc < 0
    let _ = exec_run("rm", ["-r", "--", bad_dir], "/tmp", 5000)
}

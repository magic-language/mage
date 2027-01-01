import "../src/trace"
import "../src/billing"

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

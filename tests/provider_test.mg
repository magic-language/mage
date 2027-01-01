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
import ./support/worker
import ./support/workflow
import std/http as http

test "provider HTTP error classification, Retry-After parsing, and OpenAI cache_hit_pct" {
    assert is_openai_endpoint("http://127.0.0.1:8080/v1/chat/completions")
    assert not is_openai_endpoint("https://api.anthropic.com/v1/messages")

    let e429 = classify_http_error(429, "2", "rate limited", 100, 10, 20)
    assert e429.kind == "retryable_rate_limit" and e429.confirmed_pre_gen and e429.retry_after_ms == 2000
    let e503 = classify_http_error(503, "0.2", "overloaded", 100, 10, 20)
    assert e503.kind == "retryable_server" and e503.confirmed_pre_gen and e503.retry_after_ms == 200
    let e401 = classify_http_error(401, "", "unauthorized", 100, 10, 20)
    assert e401.kind == "auth_fatal" and e401.confirmed_pre_gen
    let e400 = classify_http_error(400, "", "bad json", 100, 10, 20)
    assert e400.kind == "bad_request" and e400.confirmed_pre_gen

    assert compute_openai_cache_hit_pct(500, 300) == 60
    assert compute_openai_cache_hit_pct(1000, 1000) == 100
    assert compute_openai_cache_hit_pct(1000, 1200) == 100
    assert compute_openai_cache_hit_pct(0, 0) == 0
    assert compute_anthropic_cache_hit_pct(100, 800, 100) == 80

    let oa_resp = "{\"provider\":\"DeepSeek\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"Running search\",\"tool_calls\":[{\"id\":\"call_1\",\"type\":\"function\",\"function\":{\"name\":\"search\",\"arguments\":\"{\\\"pattern\\\":\\\"Budget\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":500,\"completion_tokens\":30,\"prompt_tokens_details\":{\"cached_tokens\":300}}}"
    let parsed = parse_openai_response(oa_resp)?
    assert parsed.stop_reason == "tool_calls"
    assert parsed.provider_name == "DeepSeek"
    assert parsed.cache_hit_pct == 60
    assert parsed.tool_calls.len() == 1
    assert parsed.tool_calls[0].name == "search"
    assert parsed.usage.input_tokens == 500
    assert parsed.usage.cache_read_tokens == 300
}

test "Legacy provider parsers reject failure markers before exposing tool calls" {
    let chat = r#"{"error":null,"choices":[{"message":{"tool_calls":[{"id":"c","function":{"name":"sample","arguments":{}}}]},"finish_reason":"tool_calls"}]}"#
    let anth = r#"{"error":null,"content":[{"type":"tool_use","id":"c","name":"sample","input":{}}],"stop_reason":"tool_use"}"#
    assert parse_openai_response(chat)?.tool_calls.len() == 1
    assert parse_anthropic_response(anth)?.tool_calls.len() == 1
    for kind in ["response.failed", "response.timed_out", "response.in_progress", "response.queued"] {
        let marker = f"\"type\":\"{kind}\""
        assert parse_openai_response(chat.replace("\"error\":null", marker)).is_err()
        assert parse_anthropic_response(anth.replace("\"error\":null", marker)).is_err()
    }
    for marker in [r#""error":false"#, r#""response":{"ok":false}"#, r#""response":{"error":{}}"#] {
        assert parse_openai_response(chat.replace("\"error\":null", marker)).is_err()
        assert parse_anthropic_response(anth.replace("\"error\":null", marker)).is_err()
    }
    let mut cs = openai_stream_acc_new()
    let mut as = anthropic_stream_acc_new()
    assert openai_stream_acc_feed_event(mut cs, "response.timed_out", "{}").is_err()
    assert anthropic_stream_acc_feed(mut as, "response.failed", "{}").is_err()
}

test "OpenAI SSE streaming parser enforces terminal marker, rejects malformed/error/truncated chunks" {
    let mut acc = openai_stream_acc_new()
    let c1 = r#"{"provider":"DeepSeek","choices":[{"index":0,"delta":{"role":"assistant","content":"Checking "}}]}"#
    let c2 = r#"{"choices":[{"index":0,"delta":{"content":"files."}}]}"#
    let c3 = r#"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_a","type":"function","function":{"name":"read","arguments":"{\"path\":"}},{"index":1,"id":"call_b","type":"function","function":{"name":"search","arguments":"{\"pat"}}]}}]}"#
    let c4 = r#"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.mg\"}"}},{"index":1,"function":{"arguments":"tern\":\"fn\"}"}}]},"finish_reason":"tool_calls"}]}"#
    let c5 = r#"{"choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":80,"prompt_tokens_details":{"cached_tokens":750}}}"#

    assert openai_stream_acc_feed(mut acc, c1)?
    assert openai_stream_acc_feed(mut acc, c2)?
    assert openai_stream_acc_feed(mut acc, c3)?
    assert openai_stream_acc_feed(mut acc, c4)?
    assert not openai_stream_acc_feed(mut acc, c5)?
    assert not openai_stream_acc_feed(mut acc, "[DONE]")?

    let resp = openai_stream_acc_finish(acc, 120, 400, 520)?
    assert resp.was_streamed
    assert resp.provider_name == "DeepSeek"
    assert resp.assistant_text == "Checking files."
    assert resp.stop_reason == "tool_calls"
    assert resp.ttft_ms == 120
    assert resp.decode_ms == 400
    assert resp.decode_tps == 200
    assert resp.cache_hit_pct == 75
    assert resp.tool_calls.len() == 2
    assert resp.tool_calls[0].id == "call_a"
    assert resp.tool_calls[0].name == "read"
    assert resp.tool_calls[0].input_json == r#"{"path":"a.mg"}"#
    assert resp.tool_calls[1].id == "call_b"
    assert resp.tool_calls[1].name == "search"
    assert resp.tool_calls[1].input_json == r#"{"pattern":"fn"}"#
    assert json_valid(resp.raw_content_json)

    let mut trunc_acc = openai_stream_acc_new()
    let _ = openai_stream_acc_feed(mut trunc_acc, c1)?
    assert openai_stream_acc_finish(trunc_acc, 50, 50, 100).is_err()

    let mut bad_acc = openai_stream_acc_new()
    assert openai_stream_acc_feed(mut bad_acc, r#"{not valid json"#).is_err()
    assert openai_stream_acc_feed(mut bad_acc, r#"{"error":{"message":"upstream failure"}}"#).is_err()
}

test "Anthropic SSE streaming parser reassembles blocks and rejects truncated/error streams" {
    let mut acc = anthropic_stream_acc_new()
    let e1 = r#"{"type":"message_start","message":{"usage":{"input_tokens":200,"cache_read_input_tokens":800,"cache_creation_input_tokens":0}}}"#
    let e2 = r#"{"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#
    let e3 = r#"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi!"}}"#
    let e4 = r#"{"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"tu_9","name":"read","input":{}}}"#
    let e5 = r#"{"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"path\":\"x.mg\"}"}}"#
    let e6 = r#"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":50}}"#
    let e7 = r#"{"type":"message_stop"}"#

    assert not anthropic_stream_acc_feed(mut acc, "message_start", e1)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_start", e2)?
    assert anthropic_stream_acc_feed(mut acc, "content_block_delta", e3)?
    assert anthropic_stream_acc_feed(mut acc, "content_block_start", e4)?
    assert anthropic_stream_acc_feed(mut acc, "content_block_delta", e5)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_stop", r#"{"index":0}"#)?
    assert not anthropic_stream_acc_feed(mut acc, "content_block_stop", r#"{"index":1}"#)?
    assert not anthropic_stream_acc_feed(mut acc, "message_delta", e6)?
    assert not anthropic_stream_acc_feed(mut acc, "message_stop", e7)?

    let resp = anthropic_stream_acc_finish(acc, 90, 250, 340)?
    assert resp.assistant_text == "Hi!"
    assert resp.stop_reason == "tool_use"
    assert resp.cache_hit_pct == 80
    assert resp.decode_tps == 200
    assert resp.tool_calls.len() == 1
    assert resp.tool_calls[0].id == "tu_9"
    assert resp.tool_calls[0].name == "read"
    assert resp.tool_calls[0].input_json == r#"{"path":"x.mg"}"#

    let mut trunc_acc = anthropic_stream_acc_new()
    assert anthropic_stream_acc_feed(mut trunc_acc, "content_block_delta", e3).is_err()
    let mut trunc_acc2 = anthropic_stream_acc_new()
    assert not anthropic_stream_acc_feed(mut trunc_acc2, "message_start", e1)?
    assert not anthropic_stream_acc_feed(mut trunc_acc2, "content_block_start", e2)?
    assert anthropic_stream_acc_feed(mut trunc_acc2, "content_block_delta", e3)?
    assert anthropic_stream_acc_finish(trunc_acc2, 20, 20, 40).is_err()
    assert anthropic_stream_acc_feed(mut trunc_acc2, "error", r#"{"type":"error","error":{"message":"boom"}}"#).is_err()
}

test "doom-loop watchdog: 0 proceed, 1 hint at 2nd, 2 escalate at 3rd" {
    let mut history: [str] = []
    let k1 = make_attempt_key("edit", "app.txt", "a1b2c3d4e5f6", "stale_revision")
    let k2 = make_attempt_key("edit", "app.txt", "ffffffffffff", "stale_revision")
    assert k1 != k2

    assert check_loop(history, k1) == 0
    assert record_failure(mut history, k1) == 0

    assert check_loop(history, k2) == 0

    assert check_loop(history, k1) == 1
    assert record_failure(mut history, k1) == 1

    assert check_loop(history, k1) == 2
    assert record_failure(mut history, k1) == 2
    assert corrective_hint("edit", "stale_revision").contains("loop_guard_hint")
}

test "provider builds valid KV-cache Anthropic payload and parses tool_use response" {
    let msgs = [make_user_text_message("hello")]
    let req = build_anthropic_request("claude-sonnet-4-20250514", 4096, msgs)
    assert json_valid(req)
    assert req.contains("cache_control")
    assert req.contains("\"ephemeral\"")
    assert json_get_str(req, "model") == Ok("claude-sonnet-4-20250514")

    let req_oa = build_openai_request_ex("deepseek/v4.1-flash", 4096, msgs, true)
    assert json_valid(req_oa)
    assert req_oa.contains("\"stream\":true")
    assert req_oa.contains("\"include_usage\":true")

    let sample_resp = "{\"id\":\"msg_x\",\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"text\",\"text\":\"Checking file\"},{\"type\":\"tool_use\",\"id\":\"tu_1\",\"name\":\"read\",\"input\":{\"path\":\"a.mg\"}}],\"usage\":{\"input_tokens\":100,\"output_tokens\":40,\"cache_read_input_tokens\":800,\"cache_creation_input_tokens\":0}}"
    let parsed = parse_anthropic_response(sample_resp)?
    assert parsed.stop_reason == "tool_use"
    assert parsed.assistant_text == "Checking file"
    assert parsed.tool_calls.len() == 1
    assert parsed.tool_calls[0].id == "tu_1"
    assert parsed.tool_calls[0].name == "read"
    assert parsed.usage.cache_read_tokens == 800
    assert parsed.usage.output_tokens == 40
    assert parsed.cache_hit_pct == 88
}

test "OpenRouter SSE delta.reasoning and reasoning_content trigger first_token_ms before tool_calls and handle length truncation" {
    let mut acc = openai_stream_acc_new()
    let t0: i64 = 1000
    let mut first_token_ms: i64 = -1

    let r1 = r#"{"provider":"DeepSeek","choices":[{"index":0,"delta":{"role":"assistant","reasoning":"Let me inspect the file first."}}]}"#
    let r2 = r#"{"choices":[{"index":0,"delta":{"reasoning":" Calling read now."}}]}"#
    let r3 = r#"{"choices":[{"index":0,"delta":{"reasoning_content":" Ready to emit tool call."}}]}"#
    let tc1 = r#"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_r1","type":"function","function":{"name":"read","arguments":"{\"path\":"}}]}}]}"#
    let tc2 = r#"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"src/main.mg\"}"}}]},"finish_reason":"tool_calls"}]}"#
    let u_chunk = r#"{"choices":[],"usage":{"prompt_tokens":2000,"completion_tokens":200,"prompt_tokens_details":{"cached_tokens":1500}}}"#

    let chunks = [r1, r2, r3, tc1, tc2, u_chunk, "[DONE]"]
    let times = [1120, 1500, 1800, 2080, 2110, 2115, 2120]
    let mut i: i64 = 0
    while i < chunks.len() {
        let got_tok = openai_stream_acc_feed(mut acc, chunks[i])?
        if i == 0 {
            assert got_tok
        }
        if got_tok and first_token_ms < 0 {
            first_token_ms = times[i]
        }
        i += 1
    }

    assert first_token_ms == 1120
    let end_ms: i64 = 2120
    let ttft_ms = first_token_ms - t0
    let decode_ms = end_ms - first_token_ms
    let total_ms = end_ms - t0
    let resp = openai_stream_acc_finish(acc, ttft_ms, decode_ms, total_ms)?
    assert resp.ttft_ms == 120
    assert resp.decode_ms == 1000
    assert resp.decode_tps == 200
    assert resp.reasoning_chunks == 3
    assert resp.reasoning_chars == 73
    assert resp.tool_calls.len() == 1
    assert resp.tool_calls[0].name == "read"
    assert resp.tool_calls[0].input_json == r#"{"path":"src/main.mg"}"#

    let mut len_acc = openai_stream_acc_new()
    let lr1 = r#"{"choices":[{"index":0,"delta":{"reasoning":"Thinking deeply..."}}]}"#
    let ltc = r#"{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_trunc","type":"function","function":{"name":"write","arguments":"{\"path\":\"a.mg\",\"content\":\"fn broken("}}]},"finish_reason":"length"}]}"#
    assert openai_stream_acc_feed(mut len_acc, lr1)?
    assert openai_stream_acc_feed(mut len_acc, ltc)?
    assert not openai_stream_acc_feed(mut len_acc, "[DONE]")?
    let len_resp = openai_stream_acc_finish(len_acc, 100, 900, 1000)?
    assert len_resp.stop_reason == "length"
    assert len_resp.tool_calls.len() == 0
    assert len_resp.reasoning_chunks == 1
    assert json_valid(len_resp.raw_content_json)
}

priv fn mock_length_recovery_server(srv: i64, fail_count: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_nudge = false
    let mut saw_16384 = false
    let mut reqs: i64 = 0
    let mut turn: i64 = 1
    while turn <= fail_count + 1 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"shutdown\":true}")
            break
        }
        let body = http_req_body(conn)
        reqs += 1
        if body.contains("\"max_tokens\":16384") {
            saw_16384 = true
        }
        if body.contains("Your previous response hit max_tokens and was truncated before completing the tool call.") {
            saw_nudge = true
        }
        if turn <= fail_count {
            let trunc_resp = "{\"provider\":\"DeepSeek\",\"choices\":[{\"finish_reason\":\"length\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_t\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"a.mg\\\",\\\"content\\\":\\\"broken\"}}]}}],\"usage\":{\"prompt_tokens\":400,\"completion_tokens\":16384,\"prompt_tokens_details\":{\"cached_tokens\":200}}}"
            let _ = http_respond(conn, 200, "application/json", trunc_resp)
        } else {
            let write_args = json_escape(r#"{"path":"recovered.txt","content":"Recovered\n"}"#)
            let write_call = r#"{"id":"call_w","type":"function","function":{"name":"write","arguments":"# + write_args + "}}"
            let submit_call = r#"{"id":"call_s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Recovered after length truncation.\"}"}}"#
            let ok_resp = r#"{"provider":"DeepSeek","choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":["# + write_call + "," + submit_call + r#"]}}],"usage":{"prompt_tokens":500,"completion_tokens":40,"prompt_tokens_details":{"cached_tokens":300}}}"#
            let _ = http_respond(conn, 200, "application/json", ok_resp)
        }
        turn += 1
    }
    send(report_ch, f"reqs={reqs} saw_16384={saw_16384} saw_nudge={saw_nudge}")
}

test "length finish_reason recovery nudge succeeds and 3 consecutive length stops terminate cleanly" with fs, net, exec, env, fake_clock(1000), async, rand {
    let dir1 = f"/tmp/mage_test_len_ok_{rand_u64()}"
    fs_mkdir_all(dir1)?
    let trace1 = f"{dir1}/.mage/trace.jsonl"
    let srv1 = http_listen("127.0.0.1:0")?
    defer http_close(srv1)
    let port1 = http_local_port(srv1)?
    let url1 = f"http://127.0.0.1:{port1}/v1/chat/completions"
    let ch1: chan<str> = chan(1)

    let mut res1: Result<RunResult, str> = Err("uninit")
    scope {
        spawn mock_length_recovery_server(srv1, 1, ch1)
        res1 = run_agent_loop_with_trace(url1, "k", "deepseek/deepseek-v4.1-flash-1214", dir1, "Do task", 200, 6, trace1)
        match res1 {
            Ok(r) {
                if r.turns < 2 {
                    let _ = http_get(f"http://127.0.0.1:{port1}/shutdown")
                }
            }
            Err(_) {
                let _ = http_get(f"http://127.0.0.1:{port1}/shutdown")
            }
        }
    }
    let rep1 = recv(ch1)
    let r1 = res1?
    assert r1.status == "submitted"
    assert r1.turns == 2
    assert fs_read_text(f"{dir1}/recovered.txt")? == "Recovered\n"
    assert not fs_exists(f"{dir1}/a.mg")?
    assert rep1.contains("saw_16384=true")
    assert rep1.contains("saw_nudge=true")
    let cp1 = load_checkpoint(r1.checkpoint_path)?
    assert cp1.failed_attempts.len() == 1
    assert cp1.failed_attempts[0].contains("incomplete_stop:length")
    let tr1 = fs_read_text(trace1)?
    assert tr1.contains("\"finish_reason\":\"length\"")
    assert tr1.contains("\"finish_reason\":\"tool_calls\"")

    let dir2 = f"/tmp/mage_test_len_fail_{rand_u64()}"
    fs_mkdir_all(dir2)?
    let srv2 = http_listen("127.0.0.1:0")?
    defer http_close(srv2)
    let port2 = http_local_port(srv2)?
    let url2 = f"http://127.0.0.1:{port2}/v1/chat/completions"
    let ch2: chan<str> = chan(1)

    let mut res2: Result<RunResult, str> = Err("uninit")
    scope {
        spawn mock_length_recovery_server(srv2, 3, ch2)
        res2 = run_agent_loop_with_trace(url2, "k", "deepseek/deepseek-v4.1-flash-1214", dir2, "Do task", 200, 8, "")
        let _ = http_get(f"http://127.0.0.1:{port2}/shutdown")
    }
    let rep2 = recv(ch2)
    let r2 = res2?
    assert r2.status == "incomplete_turn: length"
    assert r2.turns == 3
    assert rep2.contains("reqs=3")
    assert rep2.contains("saw_nudge=true")
    let cp2 = load_checkpoint(r2.checkpoint_path)?
    assert cp2.failed_attempts.len() == 3
}

test "watchdog does not flag an idle integration waiter but detects an active stall" {
    let wd = watchdog_new(1000, 2, [], 90000, 180000)
    watchdog_update_worker(wd, "waiting", "t1", "idle", 2, 1, 100, 1000)
    watchdog_update_worker(wd, "integrating", "t2", "refinery", 2, 1, 100, 1000)
    let snap = watchdog_tick_scan(wd, 92000, 200)
    assert snap.new_alerts.len() == 1
    assert snap.new_alerts[0].alert_type == "worker_stalled"
    assert snap.new_alerts[0].worker_id == "integrating"
}

test "watchdog circuit breaker tripping, cooldown expiry, non-empty fallback cap, and provider.ignore JSON" {
    assert is_slow_provider_turn(100, 179)
    assert not is_slow_provider_turn(99, 50)
    assert not is_slow_provider_turn(200, 180)
    assert should_trip_circuit_breaker(2, 2, 0, 0)
    assert should_trip_circuit_breaker(3, 0, 3, 0)
    assert should_trip_circuit_breaker(3, 0, 0, 3)
    assert not should_trip_circuit_breaker(2, 1, 2, 2)
    assert target_excluded_limit(1, 4) == 4
    assert target_excluded_limit(2, 4) == 1
    assert target_excluded_limit(3, 4) == 2
    assert target_excluded_limit(6, 4) == 4

    let wd = watchdog_new(1000, 4, ["RecipeIgnored"], 90000, 5000)

    assert watchdog_record_provider_err(wd, "Pareto Inference", "sse_incomplete: malformed tool_call", 1100) == None
    let trip1 = watchdog_record_provider_err(wd, "Pareto Inference", "sse_malformed_json: {", 1200)
    assert trip1.is_some()
    let ig1 = watchdog_get_ignored_providers(wd, 1250)
    assert ig1.len() == 2
    assert ig1[0] == "RecipeIgnored"
    assert ig1[1] == "Pareto Inference"

    let req_with_ig = build_openai_request_with_ignore("deepseek/v4.1-flash", 4096, [make_user_text_message("hi")], true, ig1)
    assert json_valid(req_with_ig)
    assert req_with_ig.contains("\"provider\":{\"ignore\":[\"RecipeIgnored\",\"Pareto Inference\"]}")

    let req_no_ig = build_openai_request_with_ignore("deepseek/v4.1-flash", 4096, [make_user_text_message("hi")], true, [])
    assert json_valid(req_no_ig)
    assert not req_no_ig.contains("\"provider\":")

    assert watchdog_record_provider_ok(wd, "SlowProv", 300, 120, 150, 1300) == None
    assert watchdog_record_provider_ok(wd, "SlowProv", 300, 110, 140, 1400) == None
    let trip_slow = watchdog_record_provider_ok(wd, "SlowProv", 300, 90, 130, 1500)
    assert trip_slow.is_some()
    let ig_two_known = watchdog_get_ignored_providers(wd, 1550)
    assert ig_two_known.len() == 2
    assert ig_two_known[1] == "SlowProv"

    let ig_after_cool = watchdog_get_ignored_providers(wd, 7000)
    assert ig_after_cool.len() == 1
    assert ig_after_cool[0] == "RecipeIgnored"

    let wd2 = watchdog_new(1000, 4, [], 90000, 60000)
    let provs = ["P1", "P2", "P3", "P4", "P5", "HealthyFallback"]
    let _ = watchdog_record_provider_ok(wd2, "HealthyFallback", 50, 400, 200, 1000)
    let mut pi: i64 = 0
    while pi < 5 {
        let nm = provs[pi]
        let _ = watchdog_record_provider_err(wd2, nm, "http_status_503", 1100 + pi * 100)
        let _ = watchdog_record_provider_err(wd2, nm, "http_status_503", 1110 + pi * 100)
        let _ = watchdog_record_provider_err(wd2, nm, "http_status_503", 1120 + pi * 100)
        pi += 1
    }
    let ig_capped = watchdog_get_ignored_providers(wd2, 2000)
    assert ig_capped.len() == 4
    let mut has_p1 = false
    let mut has_p5 = false
    for x in ig_capped {
        if x == "P1" { has_p1 = true }
        if x == "P5" { has_p5 = true }
    }
    assert not has_p1
    assert has_p5
}

test "watchdog stall detection, repeated error loop alert, ticker formatting, and 30s Retry-After ceiling" {
    let wd = watchdog_new(10000, 10, ["Pareto Inference"], 90000, 180000)
    watchdog_update_worker(wd, "worker-1", "t1", "llm", 3, 1, 40000, 10000)
    watchdog_update_worker(wd, "worker-2", "t2", "tools", 4, 2, 40000, 95000)

    let snap1 = watchdog_tick_scan(wd, 40000, 80000)
    assert snap1.active_workers == 2
    assert snap1.new_alerts.len() == 0
    let ticker = format_watchdog_ticker(snap1)
    assert ticker == "[watchdog] t=30s active=2 merged=0/10 cost=$0.08 excluded=[Pareto Inference] alerts=0"

    let snap_stall = watchdog_tick_scan(wd, 105000, 80000)
    assert snap_stall.new_alerts.len() == 1
    assert snap_stall.new_alerts[0].alert_type == "worker_stalled"
    assert snap_stall.new_alerts[0].worker_id == "worker-1"
    assert snap_stall.total_alerts == 1

    watchdog_record_worker_error(wd, "worker-2", "err_hash_abc", 106000)
    watchdog_record_worker_error(wd, "worker-2", "err_hash_abc", 107000)
    watchdog_record_worker_error(wd, "worker-2", "err_hash_abc", 108000)
    let snap_loop = watchdog_tick_scan(wd, 109000, 80000)
    assert snap_loop.new_alerts.len() == 1
    assert snap_loop.new_alerts[0].alert_type == "repeated_error_loop"
    assert snap_loop.new_alerts[0].worker_id == "worker-2"
    assert snap_loop.total_alerts == 2

    assert parse_retry_after_ms("25") == 25000
    assert parse_retry_after_ms("60") == 30000
    let bo_ra = deterministic_backoff_ms("worker-1", 1, 1, 25000)
    assert bo_ra >= 25000 and bo_ra <= 30000
    let bo_w1 = deterministic_backoff_ms("worker-1", 2, 3, 0)
    let bo_w2 = deterministic_backoff_ms("worker-9", 2, 3, 0)
    assert bo_w1 >= 2000 and bo_w1 < 2350
    assert bo_w2 >= 2000 and bo_w2 < 2350
    assert bo_w1 != bo_w2
}

priv fn mock_circuit_breaker_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_ignore_bad = false
    let mut reqs: i64 = 0
    while reqs < 5 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"shutdown\":true}")
            break
        }
        let body = http_req_body(conn)
        reqs += 1
        if body.contains("\"ignore\":[\"Pareto Inference\"]") {
            saw_ignore_bad = true
            let ok_resp = "{\"provider\":\"DeepSeek\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_ok\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Recovered via healthy provider after circuit breaker.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":300,\"completion_tokens\":40,\"prompt_tokens_details\":{\"cached_tokens\":100}}}"
            let _ = http_respond(conn, 200, "application/json", ok_resp)
            break
        } else {
            let bad_body = "{\"error\":{\"message\":\"upstream malformed\",\"metadata\":{\"provider_name\":\"Pareto Inference\"}}}"
            let _ = http_respond(conn, 503, "application/json", bad_body)
        }
    }
    send(report_ch, f"reqs={reqs} saw_ignore_bad={saw_ignore_bad}")
}

test "circuit breaker auto-excludes failing provider in provider.ignore during live retry loop" with fs, net, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_test_cb_{rand_u64()}"
    fs_mkdir_all(dir)?
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_cb", 1000)?
    let coord = coordinator_new(500000, 20, 1, 1, 1)?
    let wd = watchdog_new(1000, 1, [], 90000, 180000)

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<str> = chan(1)

    let mut run_res: Result<RunResult, str> = Err("uninit")
    scope {
        spawn mock_circuit_breaker_server(srv, ch)
        run_res = run_agent_worker_wd(
            "t_cb",
            "worker-1",
            url,
            "k",
            "deepseek/deepseek-v4.1-flash-1214",
            dir,
            "",
            [],
            true,
            false,
            "Submit once healthy provider responds.",
            5,
            16384,
            30000,
            true,
            coord,
            wd,
            trace_handle
        )
        match run_res {
            Ok(r) {
                if r.status != "submitted" {
                    let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
                }
            }
            Err(_) {
                let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
            }
        }
    }
    let rep = recv(ch)
    let r = run_res?
    assert r.status == "submitted"
    assert r.provider_name == "DeepSeek"
    assert rep.contains("saw_ignore_bad=true")
    let tr = fs_read_text(trace_path)?
    assert tr.contains("\"event\":\"watchdog_alert\"")
    assert tr.contains("\"alert_type\":\"provider_circuit_breaker\"")
    assert tr.contains("Pareto Inference")
}

test "watchdog trips immediately on catastrophic slow turns (high TTFT or severe low decode_tps)" {
    assert is_severe_slow_provider_turn(20191, 250, 11)
    assert is_severe_slow_provider_turn(15001, 10, 300)
    assert is_severe_slow_provider_turn(500, 100, 49)
    assert not is_severe_slow_provider_turn(15000, 100, 50)
    assert not is_severe_slow_provider_turn(500, 99, 10)
    assert not is_severe_slow_provider_turn(500, 150, 0)

    assert slow_turn_strike_weight(20191, 250, 11) == 2
    assert slow_turn_strike_weight(300, 150, 120) == 1
    assert slow_turn_strike_weight(300, 150, 250) == 0

    assert should_trip_circuit_breaker_ex(1, 0, 0, 2, true)
    assert not should_trip_circuit_breaker_ex(1, 0, 0, 1, false)
    assert should_trip_circuit_breaker_ex(2, 0, 0, 3, false)

    let wd = watchdog_new(1000, 4, [], 90000, 60000)
    assert watchdog_record_provider_ok(wd, "HealthyProv", 120, 350, 200, 1100) == None

    let trip_sail = watchdog_record_provider_ok(wd, "Sail Research", 20191, 11, 250, 1200)
    assert trip_sail.is_some()
    let ig1 = watchdog_get_ignored_providers(wd, 1250)
    assert ig1.len() == 1
    assert ig1[0] == "Sail Research"

    let tel1 = watchdog_provider_telemetry_snapshot(wd)
    let mut sail_slow: i64 = -1
    for p in tel1 {
        if p.provider_name == "Sail Research" {
            sail_slow = p.slow_count
        }
    }
    assert sail_slow == 2

    let trip_decode = watchdog_record_provider_ok(wd, "SlowDecodeProv", 800, 25, 150, 1300)
    assert trip_decode.is_some()
    let ig2 = watchdog_get_ignored_providers(wd, 1350)
    assert ig2.len() == 2
    assert ig2[0] == "Sail Research"
    assert ig2[1] == "SlowDecodeProv"
}

test "Legacy Chat and Anthropic reject effective ID collisions and native failure reasons" {
    let call = r#"{"id":"call_1","function":{"name":"write","arguments":{"path":"a"}}}"#
    let chat = r#"{"choices":[{"finish_reason":"tool_calls","native_finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":["# + call + "]}}]}"
    let accepted = parse_openai_response(chat)?
    assert accepted.tool_calls[0].input_json == r#"{"path":"a"}"#
    assert accepted.raw_content_json.contains(r#""arguments":"{\"path\":\"a\"}""#)
    assert parse_openai_response(chat.replace(call, call + "," + call.replace(r#""id":"call_1","#, ""))).is_err()
    let block = r#"{"type":"tool_use","id":"c","name":"write","input":{}}"#
    let anth = r#"{"stop_reason":"tool_use","content":["# + block + "]}"
    assert parse_anthropic_response(anth)?.tool_calls.len() == 1
    assert parse_anthropic_response(anth.replace(block, block + "," + block)).is_err()
    for reason in ["content_filter", "refusal", "max_output_tokens", "unrecognized"] {
        assert parse_openai_response(chat.replace(r#""native_finish_reason":"tool_calls""#, r#""native_finish_reason":""# + reason + "\"")).is_err()
    }
    let stream_call = r#"{"index":0,"id":"c","function":{"name":"write","arguments":"{}"}}"#
    let frame = r#"{"choices":[{"delta":{"tool_calls":["# + stream_call + r#"]},"finish_reason":"tool_calls"}]}"#
    let mut cs = openai_stream_acc_new()
    assert openai_stream_acc_feed(mut cs, frame.replace(stream_call, stream_call + "," + stream_call)).is_err()
    let mut ids = openai_stream_acc_new()
    let _ = openai_stream_acc_feed(mut ids, frame.replace(stream_call, stream_call + "," + stream_call.replace(r#""index":0"#, r#""index":1"#)))?
    let _ = openai_stream_acc_feed(mut ids, "[DONE]")?
    assert openai_stream_acc_finish(ids, 1, 1, 2).is_err()
    for reason in ["refusal", "content_filter", "response.truncated", "custom.max_tokens", "response.canceled"] {
        let mut chat_acc = openai_stream_acc_new()
        let mut anth_acc = anthropic_stream_acc_new()
        assert openai_stream_acc_feed_event(mut chat_acc, reason, "{}").is_err()
        assert anthropic_stream_acc_feed(mut anth_acc, reason, "{}").is_err()
    }
}

priv fn legacy_responses_test_server(srv: i64, body: str, streaming: bool, request: chan<str>) needs { net, async } {
    match http_accept(srv) {
        Ok(conn) {
            send(request, http_req_path(conn) + "\n" + http_req_body(conn))
            if streaming {
                let _ = http_stream_start(conn, 200, "text/event-stream")
                let _ = http_stream_write(conn, "event: response.completed\ndata: " + body + "\n\n")
                http_stream_end(conn)
            } else {
                let _ = http_respond(conn, 200, "application/json", body)
            }
        }
        Err(_) => send(request, "")
    }
}

test "Legacy provider routes Responses JSON and SSE and rejects duplicate calls" with net, async, fake_clock(4200) {
    let call = r#"{"type":"function_call","id":"i","call_id":"c","name":"write","arguments":"{}"}"#
    let complete = r#"{"status":"completed","output":["# + call + "]}"
    for streaming in [false, true] {
        for duplicate in [false, true] {
            let srv = http_listen("127.0.0.1:0")?
            let port = http_local_port(srv)?
            let url = ["http:", "", f"127.0.0.1:{port}", "custom", "responses"].join("/")
            let body = if duplicate { complete.replace(call, call + "," + call.replace(r#""id":"i""#, r#""id":"j""#)) } else { complete }
            let wire = if streaming { r#"{"type":"response.completed","response":"# + body + "}" } else { body }
            let ch: chan<str> = chan(1)
            let history = [make_user_text_message("hello"), r#"{"role":"assistant","tool_calls":[{"id":"old","function":{"name":"read","arguments":"{}"}}]}"#, make_openai_tool_result_message("old", "done")]
            scope {
                spawn legacy_responses_test_server(srv, wire, streaming, ch)
                match call_provider_ex(url, "", "model", history, 256, 15000) {
                    Ok(result) {
                        assert not duplicate
                        assert result.was_streamed == streaming
                        assert result.tool_calls.len() == 1 and result.tool_calls[0].id == "c"
                    }
                    Err(e) {
                        assert duplicate
                        assert e.message.contains("duplicate") or e.message.contains("conflicting")
                    }
                }
            }
            let request = recv(ch)
            http_close(srv)
            assert request.starts_with("/custom/responses\n")
            assert request.contains(r#""max_output_tokens":256"#)
            assert request.contains(r#""type":"function_call_output","call_id":"old","output":"done""#)
        }
    }
}

test "legacy Anthropic history replays tool use and result with matching canonical IDs" {
    for original in [r#""call_id":"alias","#, "", r#""id":null,"#, r#""id":"","#, r#""id":"explicit","#] {
        let body = r#"{"stop_reason":"tool_use","content":[{"type":"text","text":"working"},{"type":"tool_use","# + original + r#""name":"write","input":{"error":"tool data","incomplete_details":true}}]}"#
        let response = parse_anthropic_response(body)?
        let expected = if original.contains("alias") { "alias" } else if original.contains("explicit") { "explicit" } else { "call_0" }
        assert response.tool_calls[0].id == expected
        let assistant = make_assistant_message_raw(response.raw_content_json)
        let results = make_user_tool_results_message([make_tool_result_block(response.tool_calls[0].id, "ok", false)])
        let content = json_array_items(json_get_raw(assistant, "content")?)?
        assert json_get_str(content[0], "text")? == "working"
        let result_blocks = json_array_items(json_get_raw(results, "content")?)?
        assert json_get_str(content[1], "id")? == expected
        assert json_get_str(result_blocks[0], "tool_use_id")? == expected
        assert json_get_raw(content[1], "input")? == response.tool_calls[0].input_json
    }
}

test "Codex JSONL keeps MCP arguments opaque and rejects item envelope failures" {
    let start = "{\"type\":\"turn.started\"}\n"
    let finish = "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"id\":\"i\",\"text\":\"finished\"}}\n{\"type\":\"turn.completed\"}\n"
    for key in ["arguments", "input"] {
        let item = r#"{"type":"item.completed","item":{"type":"mcp_tool_call","id":"tool1","server":"local","tool":"log","status":"completed","error":null,"# + "\"" + key + r#"":{"error":"tool data","ok":false,"status":"failed","type":"response.incomplete"}}}"# + "\n"
        let parsed = parse_codex_jsonl_result("codex", "model", start + item + finish, 100)?
        assert parsed.assistant_text == "finished" and parsed.tool_calls.len() == 0
        assert parse_codex_jsonl_result("codex", "model", start + item.replace(r#""error":null"#, r#""error":"MCP failed""#) + finish, 100).is_err()
        assert parse_codex_jsonl_result("codex", "model", start + item.replace("mcp_tool_call", "command_execution") + finish, 100).is_err()
    }
}

test "Codex JSONL rejects foreign truncation before returning a completed message" {
    let start = r#"{"type":"turn.started"}"# + "\n"
    let item = r#"{"type":"item.completed","item":{"type":"agent_message","id":"a","text":"finished"}}"# + "\n"
    let complete = r#"{"type":"turn.completed"}"#
    let data = r#"{"stop_reason":"max_tokens","finish_reason":"length","finishReason":"MAX_TOKENS","refusal":{"reason":"MCP data"}}"#
    let mcp = r#"{"type":"item.completed","item":{"type":"mcp_tool_call","id":"m","arguments":"# + data + r#","input":"# + data + "}}\n"
    let parsed = parse_codex_jsonl_result("codex", "model", start + mcp + item + complete, 100)?
    assert parsed.assistant_text == "finished" and parsed.tool_calls.len() == 0
    for marker in [r#""stop_reason":"max_tokens""#, r#""finish_reason":"length""#, r#""finishReason":"MAX_TOKENS""#, r#""refusal":{"reason":"denied"}"#] {
        let record = r#","records":[{"# + marker + "}]}"
        let early = start.trim()[..start.trim().len() - 1] + record + "\n"
        let terminal = complete[..complete.len() - 1] + record
        assert parse_codex_jsonl_result("codex", "model", early + item + complete, 100).is_err()
        assert parse_codex_jsonl_result("codex", "model", start + item + terminal, 100).is_err()
    }
}

test "multi-turn provider conformance: Responses reasoning replay, Gemini tool names, Anthropic parallel tool_result, length recovery, Codex JSONL" with fs, net, exec, env, fake_clock(40000), async, rand {
    let dir = f"/tmp/mage_e2e_proto_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "hello world\n")?
    fs_write_text(f"{dir}/a.txt", "alpha\n")?
    fs_write_text(f"{dir}/b.txt", "beta\n")?

    let srv1 = http_listen("127.0.0.1:0")?
    defer http_close(srv1)
    let p1 = http_local_port(srv1)?
    let ch1: chan<str> = chan(1)
    let r1 = ModelRoute(
        name: "oai_resp",
        protocol: "openai_responses",
        provider: "openai",
        model: "gpt-5",
        base_url: f"http://127.0.0.1:{p1}/v1/responses",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 2048,
        timeout_ms: 15000
    )
    let coord1 = coordinator_new(5000000, 20, 1, 1, 1)?
    let wd1 = watchdog_new(40000, 1, [], 90000, 180000)
    let tr1 = trace_new_with_run_id("", "t_resp", 40000)?
    let mut res1: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_responses_reasoning_server(srv1, ch1)
        res1 = run_agent_worker_route("t1", "w1", r1, "k", dir, "", [], true, false, false, "", 1, "Read note.txt", [], 5, 75, coord1, wd1, tr1)
    }
    let rep1 = recv(ch1)
    let (rr1, _) = res1?
    assert rr1.status == "completed"
    assert rep1 == "reasoning=true output=true"

    let sse_body = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"reasoning\",\"id\":\"rs_sse_1\",\"summary\":[]}}\n\nevent: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"output\":[{\"type\":\"reasoning\",\"id\":\"rs_sse_1\",\"summary\":[]},{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"SSE ok\"}]}],\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}}\n"
    let sse_parsed = parse_adapter_response_body("openai_responses", "openai", "gpt-5", sse_body, 50)?
    assert sse_parsed.was_streamed
    assert sse_parsed.assistant_text == "SSE ok"
    assert sse_parsed.continuation.len() == 1
    assert sse_parsed.continuation[0].contains("rs_sse_1")

    let srv2 = http_listen("127.0.0.1:0")?
    defer http_close(srv2)
    let p2 = http_local_port(srv2)?
    let ch2: chan<str> = chan(1)
    let r2 = ModelRoute(
        name: "gem",
        protocol: "gemini",
        provider: "google",
        model: "gemini-2.5-pro",
        base_url: f"http://127.0.0.1:{p2}/v1beta/models",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 2048,
        timeout_ms: 15000
    )
    let coord2 = coordinator_new(5000000, 20, 1, 1, 1)?
    let wd2 = watchdog_new(40000, 1, [], 90000, 180000)
    let tr2 = trace_new_with_run_id("", "t_gem", 40000)?
    let mut res2: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_gemini_tool_name_server(srv2, ch2)
        res2 = run_agent_worker_route("t2", "w1", r2, "k", dir, "", [], true, false, false, "", 1, "Read note.txt", [], 5, 75, coord2, wd2, tr2)
    }
    let rep2 = recv(ch2)
    let (rr2, _) = res2?
    assert rr2.status == "completed"
    assert rep2 == "real_name=true synthetic=false"

    let srv3 = http_listen("127.0.0.1:0")?
    defer http_close(srv3)
    let p3 = http_local_port(srv3)?
    let ch3: chan<str> = chan(1)
    let r3 = ModelRoute(
        name: "anth",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-opus-4",
        base_url: f"http://127.0.0.1:{p3}/v1/messages",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 2048,
        timeout_ms: 15000
    )
    let (opus_hold, opus_known) = estimate_worst_case_route_micro_usd(r3, 1000, 2048)
    assert opus_known
    let flash_r = ModelRoute(
        name: "fl",
        protocol: "gemini",
        provider: "google",
        model: "gemini-2.5-flash",
        base_url: "https://generativelanguage.googleapis.com/v1beta/models",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 2048,
        timeout_ms: 15000
    )
    let (flash_hold, _) = estimate_worst_case_route_micro_usd(flash_r, 1000, 2048)
    assert opus_hold > flash_hold * 10
    let coord3 = coordinator_new(50000000, 20, 1, 1, 1)?
    let wd3 = watchdog_new(40000, 1, [], 90000, 180000)
    let tr3 = trace_new_with_run_id("", "t_anth", 40000)?
    let mut res3: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_anthropic_parallel_server(srv3, ch3)
        res3 = run_agent_worker_route("t3", "w1", r3, "k", dir, "", [], true, false, false, "", 1, "Read a.txt and b.txt", [], 5, 75, coord3, wd3, tr3)
    }
    let rep3 = recv(ch3)
    let (rr3, _) = res3?
    assert rr3.status == "completed"
    assert rep3 == "grouped=true"
    assert rr3.pricing_known
    assert rr3.unknown_cost_turns == 0
    assert rr3.cost_micro_usd == 13200

    let srv4 = http_listen("127.0.0.1:0")?
    defer http_close(srv4)
    let p4 = http_local_port(srv4)?
    let ch4: chan<i64> = chan(1)
    let r4 = ModelRoute(
        name: "len_test",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{p4}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 512,
        timeout_ms: 15000
    )
    let coord4 = coordinator_new(5000000, 20, 1, 1, 1)?
    let wd4 = watchdog_new(40000, 1, [], 90000, 180000)
    let tr4 = trace_new_with_run_id("", "t_len", 40000)?
    let mut res4: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_length_truncation_server(srv4, ch4)
        res4 = run_agent_worker_route("t4", "w1", r4, "k", dir, "", [], true, false, false, "", 1, "Answer", [], 5, 75, coord4, wd4, tr4)
    }
    let len_turns = recv(ch4)
    let (rr4, _) = res4?
    assert len_turns == 2
    assert rr4.turns == 2
    assert rr4.status == "completed"
    assert rr4.submission == "Complete final answer"

    let codex_dir = f"/tmp/mage_e2e_codex_{rand_u64()}"
    fs_mkdir_all(codex_dir)?
    let codex_bin = f"{codex_dir}/codex"
    fs_write_text(codex_bin, "#!/bin/sh\nprintf '%s\\n' '{\"type\":\"thread.started\",\"thread_id\":\"t1\"}'\nprintf '%s\\n' '{\"type\":\"item.completed\",\"item\":{\"id\":\"i1\",\"type\":\"agent_message\",\"text\":\"Codex final reply\"}}'\nprintf '%s\\n' '{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":250,\"output_tokens\":60,\"cached_input_tokens\":50}}'\n")?
    fs_chmod(codex_bin, 493)?
    let cx_route = ModelRoute(
        name: "cx",
        protocol: "cli_bridge",
        provider: "codex",
        model: "gpt-5",
        base_url: "",
        api_key_env: "",
        billing_mode: "subscription",
        cli_bin: codex_bin,
        max_tokens: 1024,
        timeout_ms: 5000
    )
    let cx_req = TurnRequest(
        system_prompt: "",
        messages: [CanonicalMessage(role: "user", content: "hi", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 5000,
        stream: false,
        provider_ignore: [],
        workdir: codex_dir
    )
    let cx_res = run_cli_bridge(cx_route, cx_req)?
    assert cx_res.assistant_text == "Codex final reply"
    assert cx_res.usage.input_tokens == 250
    assert cx_res.usage.output_tokens == 60
    assert cx_res.usage.cache_read_tokens == 50

    fs_write_text(codex_bin, "#!/bin/sh\necho 'not valid jsonl output'\n")?
    assert run_cli_bridge(cx_route, cx_req).is_err()

    fs_write_text(codex_bin, "#!/bin/sh\necho 'boom' >&2\nexit 2\n")?
    assert run_cli_bridge(cx_route, cx_req).is_err()
}

test "throughput routing and peer-review reasoning effort in both adapters and provider" {
    let or_route = ModelRoute(
        name: "or-fast",
        protocol: "openrouter",
        provider: "openrouter",
        model: "deepseek/deepseek-v3.2",
        base_url: "https://openrouter.ai/api/v1/chat/completions",
        api_key_env: "OPENROUTER_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 30000
    )
    let url_or_route = ModelRoute(
        name: "or-by-url",
        protocol: "openai_chat",
        provider: "openrouter",
        model: "deepseek/deepseek-v3.2",
        base_url: "https://openrouter.ai/api/v1/chat/completions",
        api_key_env: "OPENROUTER_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 30000
    )
    let req_no_ig = TurnRequest(
        system_prompt: "sys",
        messages: [CanonicalMessage(role: "user", content: "hi", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 15000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let req_with_ig = TurnRequest(
        system_prompt: "sys",
        messages: [CanonicalMessage(role: "user", content: "hi", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 15000,
        stream: false,
        provider_ignore: ["SlowA", "SlowB"],
        workdir: "."
    )

    let b1 = build_adapter_request_body(or_route, req_no_ig)?
    assert json_valid(b1)
    assert b1.contains("\"provider\":{\"sort\":\"throughput\"}")

    let b2 = build_adapter_request_body(or_route, req_with_ig)?
    assert json_valid(b2)
    assert b2.contains("\"provider\":{\"sort\":\"throughput\",\"ignore\":[\"SlowA\",\"SlowB\"]}")

    let b3 = build_adapter_request_body(url_or_route, req_no_ig)?
    assert json_valid(b3)
    assert b3.contains("\"provider\":{\"sort\":\"throughput\"}")

    let rev_body = build_peer_review_request(or_route, req_with_ig)?
    assert json_valid(rev_body)
    assert rev_body.contains("\"reasoning\":{\"effort\":\"low\"}")
    assert rev_body.contains("\"provider\":{\"sort\":\"throughput\",\"ignore\":[\"SlowA\",\"SlowB\"]}")

    let p_or_no_ig = build_openai_request_for_url("https://openrouter.ai/api/v1/chat/completions", "deepseek/v3", 4096, [make_user_text_message("hi")], true, [], "")
    assert json_valid(p_or_no_ig)
    assert p_or_no_ig.contains("\"provider\":{\"sort\":\"throughput\"}")

    let p_or_ig = build_openai_request_for_url("https://openrouter.ai/api/v1/chat/completions", "deepseek/v3", 4096, [make_user_text_message("hi")], true, ["BadProv"], "")
    assert json_valid(p_or_ig)
    assert p_or_ig.contains("\"provider\":{\"sort\":\"throughput\",\"ignore\":[\"BadProv\"]}")

    let p_rev = build_openai_raw_chat_request_for_url("https://openrouter.ai/api/v1/chat/completions", "deepseek/v3", "sys", "diff", 2048, ["BadProv"], "low")
    assert json_valid(p_rev)
    assert p_rev.contains("\"reasoning\":{\"effort\":\"low\"}")
    assert p_rev.contains("\"provider\":{\"sort\":\"throughput\",\"ignore\":[\"BadProv\"]}")
}

test "ambiguous_transport never triggers automatic POST replay while confirmed pre-gen 429 and 503 still retry" {
    let amb = ProviderError(
        kind: "ambiguous_transport",
        http_status: 0,
        retry_after_ms: 0,
        confirmed_pre_gen: false,
        request_bytes: 512,
        provider_name: "openrouter",
        start_ms: 10,
        end_ms: 20,
        message: "mid-stream reset"
    )
    assert not is_safe_retryable_provider_error(amb)

    let amb_pre = ProviderError(
        kind: "ambiguous_transport",
        http_status: 0,
        retry_after_ms: 0,
        confirmed_pre_gen: true,
        request_bytes: 512,
        provider_name: "openrouter",
        start_ms: 10,
        end_ms: 20,
        message: "ambiguous"
    )
    assert not is_safe_retryable_provider_error(amb_pre)

    let rl_ok = ProviderError(
        kind: "retryable_rate_limit",
        http_status: 429,
        retry_after_ms: 1000,
        confirmed_pre_gen: true,
        request_bytes: 512,
        provider_name: "openrouter",
        start_ms: 10,
        end_ms: 20,
        message: "rate limited"
    )
    assert is_safe_retryable_provider_error(rl_ok)

    let srv_ok = ProviderError(
        kind: "retryable_server",
        http_status: 503,
        retry_after_ms: 500,
        confirmed_pre_gen: true,
        request_bytes: 512,
        provider_name: "openrouter",
        start_ms: 10,
        end_ms: 20,
        message: "overloaded"
    )
    assert is_safe_retryable_provider_error(srv_ok)

    let srv_unconfirmed = ProviderError(
        kind: "retryable_server",
        http_status: 503,
        retry_after_ms: 500,
        confirmed_pre_gen: false,
        request_bytes: 512,
        provider_name: "openrouter",
        start_ms: 10,
        end_ms: 20,
        message: "unconfirmed"
    )
    assert not is_safe_retryable_provider_error(srv_unconfirmed)
}

priv fn respond(server: i64, script: str, counts: chan<i64>) needs { net, async } {
    let replies = script.lines()
    let mut n = 0
    while true {
        let conn = match http_accept(server) { Ok(c) => c, Err(_) => break }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            break
        }
        let body = if n < replies.len() { replies[n] } else { r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Unable to continue"}}],"usage":{"prompt_tokens":10,"completion_tokens":2}}"# }
        n += 1
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(counts, n)
}

struct Invocation {
    code: i64
    out: str
    err: str
    calls: i64
}

priv fn invoke(root: str, args: [str], replies: [str], mask: str, runner: str, seconds: str) -> Result<Invocation, str> needs { fs, exec, net, async, env } {
    let listener = http_listen("127.0.0.1:0")?
    defer http_close(listener)
    let port = http_local_port(listener)?
    let endpoint = "http:/" + f"/127.0.0.1:{port}"
    let counts: chan<i64> = chan(1)
    let mut argv = ["-i", f"HOME={root}", "PATH=/usr/local/bin:/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM=1", "PYTHONDONTWRITEBYTECODE=1", f"MAGIC_BIN={resolve_magic_bin()}", f"MAGE_HARD_TIMEOUT_S={seconds}", f"CASE_DIR={root}", "sh", "-ec", "umask " + mask + "\n" + runner, "fixture"]
    for arg in args { argv.push(arg) }
    for arg in ["--api-url", f"{endpoint}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1"] { argv.push(arg) }
    let mut proc: Result<(i64, str, str), str> = Err("process not started")
    scope {
        spawn respond(listener, str_join(replies, "\n"), counts)
        proc = exec_run_ex("env", argv, ".", {}, "", 35000)
        let _ = http_get(f"{endpoint}/stop")
    }
    let (rc, out, err) = proc?
    assert rc != 126 and rc != 127
    return Ok(Invocation(code: rc, out: out, err: err, calls: recv(counts)))
}

priv fn response_pair(protocol: str, kind: str) -> str {
    let chat = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"a","type":"function","function":{"name":"write","arguments":{"path":"note","content":"hello"}}},{"id":"b","type":"function","function":{"name":"submit","arguments":{"summary":"ready"}}}]}}],"usage":{"cost":0.012}}"#
    let responses = r#"{"status":"completed","output":[{"type":"function_call","id":"one","call_id":"a","name":"write","arguments":{"path":"note","content":"hello"}},{"type":"function_call","id":"two","call_id":"b","name":"submit","arguments":{"summary":"ready"}}]}"#
    let anth = r#"{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"a","name":"write","input":{"path":"note","content":"hello"}},{"type":"tool_use","id":"b","name":"submit","input":{"summary":"ready"}}]}"#
    let gem = r#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"id":"a","name":"write","args":{"path":"note","content":"hello"}}},{"functionCall":{"id":"b","name":"submit","args":{"summary":"ready"}}}]}}]}"#
    let body = if protocol == "anthropic_messages" { anth } else if protocol == "gemini" { gem } else if protocol == "openai_responses" { responses } else { chat }
    if kind == "duplicate" { return body.replace("\"b\"", "\"a\"") }
    if kind == "invalid" { return body.replace(r#"{"summary":"ready"}"#, "[false]") }
    if kind == "ambiguous" { return body.replace("\"summary\":\"ready\"", "\"summary\":\"ready\",\"summary\":\"\"") }
    if kind == "failed" { return "{\"success\":false," + body[1..] }
    return body
}

priv fn atomic_response(protocol: str) -> Result<void, str> {
    let valid = parse_adapter_response_body(protocol, "mock", "gpt-4.1", response_pair(protocol, "valid"), 10)?
    assert valid.tool_calls.len() == 2
    assert valid.tool_calls[0].name == "write" and valid.tool_calls[1].name == "submit"
    for kind in ["duplicate", "invalid", "failed"] {
        match parse_adapter_response_body(protocol, "mock", "gpt-4.1", response_pair(protocol, kind), 10) {
            Ok(r) { assert r.tool_calls.len() == 0 and r.stop_reason == "length" }
            Err(_) {}
        }
    }
    return Ok()
}

test "Chat and OpenRouter accept an ordered pair or reject the entire invalid response" {
    atomic_response("openai_chat")?
    atomic_response("openrouter")?
}

test "Responses accepts an ordered pair or rejects the entire invalid response" {
    atomic_response("openai_responses")?
}

test "Anthropic accepts an ordered pair or rejects the entire invalid response" {
    atomic_response("anthropic_messages")?
}

test "Gemini accepts an ordered pair or rejects the entire invalid response" {
    atomic_response("gemini")?
}

test "ambiguous submission fields cannot produce a dispatchable approval" {
    for protocol in ["openai_chat", "openai_responses", "anthropic_messages", "gemini"] {
        match parse_adapter_response_body(protocol, "mock", "gpt-4.1", response_pair(protocol, "ambiguous"), 10) {
            Ok(r) { assert r.tool_calls.len() == 0 }
            Err(_) {}
        }
    }
}

test "a Responses stream must reconcile the submitted call with its terminal snapshot" {
    let start = r#"data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"item","call_id":"s","name":"submit","arguments":"{\"summary\":\"ready\"}"}}"#
    let end = r#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"item","call_id":"s","name":"submit","arguments":"{\"summary\":\"ready\"}"}]}}"#
    let good = start + "\n\n" + end + "\n\n"
    assert parse_adapter_response_body("openai_responses", "mock", "model", good, 10)?.tool_calls.len() == 1
    for terminal in ["", end.replace("ready", "different"), end.replace("submit", "write"), end.replace("\"completed\"", "\"failed\"")] {
        let stream = start + "\n\n" + terminal + "\n\n"
        assert parse_adapter_response_body("openai_responses", "mock", "model", stream, 10).is_err()
    }
}

test "review approval requires a complete diff and one unambiguous decision" {
    let approve = r#"{"verdict":"approve","reason":"tested","issues":[]}"#
    assert parse_peer_review_verdict_strict(approve, false)?.approve
    assert parse_peer_review_verdict_strict(approve, true).is_err()
    for raw in [r#"{"verdict":"approve","verdict":"reject"}"#, r#"{"verdict":"approve","partial_review":true}"#, r#"{"verdict":"approve","issues":["required fix"]}"#] {
        match parse_peer_review_verdict_strict(raw, false) {
            Ok(v) { assert not v.approve }
            Err(_) {}
        }
    }
}

priv fn review_case(kind: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let root = f"/tmp/scenario_review_{rand_u64()}"
    defer fixture_dispose(root)
    let dir = fixture_init_fixture(root, "")?
    let mut args = fixture_worker_args(root, dir, "team", ["old.txt"], 2, "")?
    args.push("--peer-review")
    args.push("--trace")
    args.push(f"{root}/trace")
    args.push("--verify-cmd")
    args.push(f"echo ran >{root}/ran && grep -qx after old.txt")
    let approval = r#"{"verdict":"approve","reason":"checked","issues":[]}"#
    let verdict = if kind == "ambiguous" { r#"{"verdict":"approve","verdict":"reject"}"# } else if kind == "malformed" { "approve" } else if kind == "reject" { approval.replace("approve", "reject") } else { approval }
    let reason = if kind == "truncated" { "length" } else if kind == "paused" { "pause_turn" } else { "stop" }
    let review = f"{{\"choices\":[{{\"finish_reason\":\"{reason}\",\"message\":{{\"role\":\"assistant\",\"content\":{json_escape(verdict)}}}}}],\"usage\":{{\"prompt_tokens\":110,\"completion_tokens\":20,\"cost\":0.04}}}}"
    let help = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Cannot fix this review."}}],"usage":{"prompt_tokens":30,"completion_tokens":10,"cost":0.03}}"#
    let replies = [fixture_batch([fixture_run_call("change", "echo after >old.txt")]), fixture_submit_reply(), review, help]
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
    assert r.calls >= 3
    if kind == "approve" {
        assert r.code == 0 and r.calls == 3
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert fs_exists(f"{root}/ran")?
        assert json_get_i64(r.out.trim(), "total_cost_micro_usd")? == 100000
        assert json_get_i64(r.out.trim(), "remaining_budget_micro_usd")? == 1900000
    } else {
        assert r.code != 0
        fixture_unchanged(dir)?
        assert not fs_exists(f"{root}/ran")?
    }
    return Ok()
}

priv fn incomplete_case(route: str, kind: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let root = f"/tmp/scenario_incomplete_{rand_u64()}"
    defer fixture_dispose(root)
    let dir = fixture_init_fixture(root, "")?
    let owned = ["old.txt"]
    let mut args = fixture_worker_args(root, dir, route, owned, 1, "")?
    args.push("--verify-cmd")
    args.push("test -s old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let prefix = fixture_run_call("edit", f"echo dispatched >{root}/dispatched && echo after >old.txt")
    let approval = fixture_call("s", "submit", r#"{"summary":"ready"}"#)
    let pair = fixture_batch([prefix, approval])
    let payload = if kind == "bad_tail" {
        pair.replace("\"id\":\"s\"", "\"id\":\"edit\"")
    } else {
        pair.replace("\"finish_reason\":\"tool_calls\"", f"\"finish_reason\":\"{kind}\"")
    }
    let mut replies: [str] = []
    if route == "swarm" { replies.push(fixture_delegated(owned)) }
    for i in 0..12 { replies.push(payload) }
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
    assert r.calls >= (if route == "swarm" { 2 } else { 1 })
    assert r.code != 0
    assert not fs_exists(f"{root}/dispatched")?
    fixture_unchanged(dir)?
    return Ok()
}

test "team review approve reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("approve")?
}

test "team review reject reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("reject")?
}

test "team review ambiguous reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("ambiguous")?
}

test "team review truncated reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("truncated")?
}

test "team review malformed reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("malformed")?
}

test "team review paused reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("paused")?
}

test "team does not dispatch the prefix of a length response" with fs, exec, env, net, async, rand {
    incomplete_case("team", "length")?
}

test "team does not dispatch the prefix of a bad_tail response" with fs, exec, env, net, async, rand {
    incomplete_case("team", "bad_tail")?
}

test "team does not dispatch the prefix of a pause_turn response" with fs, exec, env, net, async, rand {
    incomplete_case("team", "pause_turn")?
}

test "swarm does not dispatch the prefix of a length response" with fs, exec, env, net, async, rand {
    incomplete_case("swarm", "length")?
}

test "swarm does not dispatch the prefix of a bad_tail response" with fs, exec, env, net, async, rand {
    incomplete_case("swarm", "bad_tail")?
}

test "swarm does not dispatch the prefix of a pause_turn response" with fs, exec, env, net, async, rand {
    incomplete_case("swarm", "pause_turn")?
}

test "direct does not dispatch the prefix of a length response" with fs, exec, env, net, async, rand {
    incomplete_case("direct", "length")?
}

test "direct does not dispatch the prefix of a bad_tail response" with fs, exec, env, net, async, rand {
    incomplete_case("direct", "bad_tail")?
}

test "direct does not dispatch the prefix of a pause_turn response" with fs, exec, env, net, async, rand {
    incomplete_case("direct", "pause_turn")?
}

test "interrupted Codex/Responses SSE stream before response.completed returns Err without tool calls" {
    let partial_sse = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"x\\\"}\"}}\n\n"
    let res = parse_adapter_response_body("openai_codex", "openai-codex", "gpt-6.2-sol", partial_sse, 25)
    match res {
        Ok(_) => assert false
        Err(e) => assert e.contains("response.completed")
    }
}

test "a filtered response cannot dispatch a tool call" with fs, exec, net, env, async, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_delegation_filtered_{rand_u64()}"
    fs_mkdir_all(dir)?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = "http:" + "/" + f"/127.0.0.1:{port}/v1/chat/completions"
    let mut result: Result<RunResult, str> = Err("not run")
    scope {
        spawn delegation_filtered_tool_server(srv)
        result = run_agent_loop_with_trace(url, "k", "gpt-4o-mini", dir, "Do task", 200, 1, "")
    }
    let run = result?
    if not run.status.contains("content_filter") {
        let diagnostic: Result<void, str> = Err(f"unexpected status: {run.status}")
        diagnostic?
    }
    assert not fs_exists(f"{dir}/blocked.txt")?
    let _ = exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)?
}

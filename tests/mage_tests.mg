import ../src/budget
import ../src/tools
import ../src/loop_guard
import ../src/wal
import ../src/provider
import ../src/trace
import ../src/coordinator
import ../src/watchdog
import ../src/oracle
import ../src/review
import ../src/main

test "budget conservation: reserve, settle, overrun accounting, zero-hold rejection, and rollback on error" {
    let mut b = match budget_new(100, 6) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert budget_remaining_cents(b) == 100

    assert reserve_turn(mut b, 0) == Err(5)
    assert compute_turn_hold(b, 0) == Err(5)

    assert reserve_turn(mut b, 30) == Ok(70)
    assert b.reserved_cents == 30
    assert b.turns_used == 1
    assert b.spent_cents == 0

    assert settle_turn(mut b, 30, 35).is_err()
    assert b.reserved_cents == 30
    assert b.spent_cents == 0

    assert settle_turn(mut b, 30, 12) == Ok(88)
    assert b.spent_cents == 12
    assert b.reserved_cents == 0
    assert budget_remaining_cents(b) == 88

    assert reserve_turn(mut b, 25) == Ok(63)
    assert b.turns_used == 2
    refund_turn(mut b, 25)
    assert b.reserved_cents == 0
    assert b.spent_cents == 12
    assert budget_remaining_cents(b) == 88

    assert reserve_turn(mut b, 90) == Err(2)
    assert b.turns_used == 2
    assert b.reserved_cents == 0

    assert reserve_turn(mut b, 20) == Ok(68)
    let l1 = open_turn_lease(1, 20)
    assert settle_turn_lease(move l1, mut b, 8) == Ok((80, 0))
    assert b.spent_cents == 20
    assert b.reserved_cents == 0
    assert b.turns_used == 3

    assert reserve_turn(mut b, 50) == Ok(30)
    assert compute_turn_hold(b, 40) == Err(6)
    let l2 = open_turn_lease(2, 50)
    assert settle_turn_lease(move l2, mut b, 95) == Ok((0, 15))
    assert b.spent_cents == 100
    assert b.overrun_cents == 15
    assert budget_total_spent_cents(b) == 115
    assert reserve_turn(mut b, 1) == Err(2)
    assert compute_turn_hold(b, 1) == Err(2)

    assert estimate_cost_micro_usd(true, 20000, 16000, 0, 0) == 12600
    let wc_flash = estimate_worst_case_turn_cost_micro_usd(true, 9000, 16384)
    let wc_pro = estimate_worst_case_turn_cost_micro_usd(false, 9000, 16384)
    assert wc_flash > 10000 and wc_flash < 15000
    assert wc_pro > wc_flash
    let wc_10w = estimate_worst_case_turn_cost_micro_usd(true, 60000, 16384) * 10
    assert wc_10w < 2500000
}

test "path sandbox and owned-file matcher" {
    assert safe_resolve_path("/tmp/work", "src/main.mg") == Ok("/tmp/work/src/main.mg")
    assert safe_resolve_path("/tmp/work/", "./a/b.txt") == Ok("/tmp/work/a/b.txt")
    assert safe_resolve_path("/tmp/work", "../etc/passwd").is_err()
    assert safe_resolve_path("/tmp/work", "a/../../etc/passwd").is_err()
    assert safe_resolve_path("/tmp/work", "/etc/passwd").is_err()
    assert safe_resolve_path("/tmp/work", "~/secret").is_err()
    assert safe_resolve_path("/tmp/work", "a\\b.txt").is_err()
    assert safe_resolve_path("/tmp/work", "").is_err()

    let owned = ["src/a.mg", "docs/"]
    assert path_matches_owned("src/a.mg", owned)
    assert path_matches_owned("./src/a.mg", owned)
    assert path_matches_owned("docs/readme.md", owned)
    assert not path_matches_owned("src/b.mg", owned)
    assert not path_matches_owned("../src/a.mg", owned)
}

test "Oppi 12,000-char truncation keeps exact 4,000 head + 8,000 tail" {
    let head_chunk = "H".repeat(4000)
    let mid_chunk = "M".repeat(13000)
    let tail_chunk = "T".repeat(8000)
    let raw = head_chunk + mid_chunk + tail_chunk
    assert raw.len() == 25000

    let (out, was_trunc, omitted) = truncate_oppi(raw, 12000)
    assert was_trunc
    assert omitted == 13000
    assert out.starts_with(head_chunk)
    assert out.ends_with(tail_chunk)
    assert out.contains("truncated 13000 chars; head=4000 tail=8000")
    assert not out.contains("MMMMM")

    let (short_out, short_trunc, short_omit) = truncate_oppi("hello world", 12000)
    assert not short_trunc
    assert short_omit == 0
    assert short_out == "hello world"
}

test "MVCC CAS edit, write, read, search, and artifact tools" with fs, rand, exec {
    let dir = f"/tmp/mage_test_tools_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(spill)?

    let w1 = tool_write(dir, "hello.txt", "", "alpha = 1\nbeta = 2\ngamma = 3\n")?
    assert w1.contains("ok path=hello.txt rev=")
    assert w1.contains("file_sha256=")

    assert tool_write(dir, "hello.txt", "", "overwrite").is_err()

    let r1 = tool_read(dir, "hello.txt", 1, 50)?
    let h1 = line_hash2("alpha = 1")
    let h2 = line_hash2("beta = 2")
    assert r1.contains(f"1:{h1}| alpha = 1")
    assert r1.contains(f"2:{h2}| beta = 2")
    assert r1.contains("file_sha256=")
    let rev_pos = r1.find("rev=")
    assert rev_pos >= 0
    let rev1 = r1[rev_pos + 4..rev_pos + 16]
    assert rev1.len() == 12

    let stale = tool_edit(dir, "hello.txt", "deadbeef0000", "beta = 2", "beta = 99")
    match stale {
        Ok(_) => assert false
        Err(msg) {
            assert msg.contains("stale_revision")
            assert msg.contains(rev1)
        }
    }

    let ed = tool_edit(dir, "hello.txt", rev1, "beta = 2", "beta = 42")?
    assert ed.contains("ok path=hello.txt rev=")
    assert ed.contains("-2| beta = 2")
    assert ed.contains("+2| beta = 42")

    let (sr, matches, fscan, bscan) = tool_search_ex(dir, "beta = 42", 10)?
    assert sr.contains("hello.txt:2:")
    assert sr.contains("beta = 42")
    assert matches == 1
    assert fscan >= 1
    assert bscan > 0

    let run_out = tool_run(dir, spill, 7, "sh", ["-c", "i=1; while [ $i -le 300 ]; do printf 'row_%04d: xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n' $i; i=$((i+1)); done"], 15000)?
    assert run_out.contains("exit_code=0")
    assert run_out.contains("truncated=true")
    assert run_out.contains("artifact=step_7.log")

    let (rc_a, out_a) = tool_run_ex(dir, spill, 7, 0, "echo first_cmd", [], 5000)?
    let (rc_b, out_b) = tool_run_ex(dir, spill, 7, 1, "echo second_cmd && exit 3", [], 5000)?
    assert rc_a == 0 and out_a.contains("artifact=step_7_c0.log")
    assert rc_b == 3 and out_b.contains("artifact=step_7_c1.log")
    assert fs_read_text(f"{spill}/step_7_c0.log")?.contains("first_cmd")
    assert fs_read_text(f"{spill}/step_7_c1.log")?.contains("second_cmd")

    let art = tool_artifact(spill, "step_7.log", 150, 3)?
    assert art.contains("150| row_0150:")
    assert art.contains("152| row_0152:")

    assert tool_artifact(spill, "../../etc/passwd", 1, 5).is_err()

    let rev2_pos = ed.find("rev=")
    assert rev2_pos >= 0
    let rev2 = ed[rev2_pos + 4..rev2_pos + 16]
    assert tool_edit(dir, "hello.txt", rev2, "nonexistent", "x").is_err()
    assert tool_edit(dir, "hello.txt", rev2, " = ", " == ").is_err()

    assert tool_write(dir, "hello.txt", "000000000000", "nope").is_err()
    let w2 = tool_write(dir, "hello.txt", rev2, "replaced = true\n")?
    assert w2.contains("ok path=hello.txt rev=")

    let sh_fallback = tool_run(dir, spill, 9, "echo hello_shell && echo second_line", [], 5000)?
    assert sh_fallback.contains("exit_code=0")
    assert sh_fallback.contains("hello_shell")
    assert sh_fallback.contains("second_line")

    let to_res = tool_run(dir, spill, 8, "sh", ["-c", "sleep 5"], 150)
    match to_res {
        Ok(_) => assert false
        Err(msg) => assert msg.contains("timeout")
    }
}

test "Hashline edit requires revision, rejects stale anchors and missing replacement, and runs inline magic check" with fs, rand, exec, env, fake_clock(1000), async {
    let dir = f"/tmp/mage_test_hashline_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(spill)?

    let src = "fn add_pos(a: i64, b: i64) -> i64 {\n    requires a >= 0 and a <= 1000000 and b >= 0 and b <= 1000000\n    ensures result >= a\n    return a - b\n}\n"
    let _ = tool_write(dir, "math.mg", "", src)?
    let r = tool_read(dir, "math.mg", 1, 20)?
    let h4 = line_hash2("    return a - b")
    assert r.contains(f"4:{h4}|     return a - b")
    let cur_sha = file_sha256(src)

    let (ran_bad, ok_bad, diag_bad) = run_inline_magic_check(dir, "math.mg")
    assert ran_bad
    assert not ok_bad
    assert diag_bad.contains("check_status=failed")
    assert diag_bad.contains("proof_failed")

    let no_rev = tool_edit_hashline(dir, "math.mg", f"4:{h4}", f"4:{h4}", "    return a + b", "")
    match no_rev {
        Ok(_) => assert false
        Err(msg) => assert msg.contains("missing_revision")
    }

    let wrong_hash = if h4 == "00" { "ff" } else { "00" }
    let stale_res = tool_edit_hashline(dir, "math.mg", f"4:{wrong_hash}", f"4:{wrong_hash}", "    return a + b", cur_sha)
    match stale_res {
        Ok(_) => assert false
        Err(msg) {
            assert msg.contains("stale_anchor")
            assert msg.contains(f"4:{h4}")
        }
    }

    let coord = coordinator_new(10000, 10, 2, 2, 2)?
    let bad_calls = [
        ToolCall(id: "c_missing_rep", name: "edit", input_json: f"{{\"path\":\"math.mg\",\"start_anchor\":\"4:{h4}\",\"end_anchor\":\"4:{h4}\",\"expected_sha256\":\"{cur_sha}\"}}"),
        ToolCall(id: "c_outside_owned", name: "edit", input_json: f"{{\"path\":\"other.mg\",\"start_anchor\":\"1:00\",\"replacement\":\"x\",\"expected_sha256\":\"{cur_sha}\"}}"),
        ToolCall(id: "c_fail_run", name: "run", input_json: r#"{"cmd":"sh","args":["-c","exit 7"]}"#)
    ]
    let bad_outcomes = execute_tool_batch_scoped(dir, spill, 1, bad_calls, ["math.mg"], coord)
    assert not bad_outcomes[0].ok and bad_outcomes[0].output.contains("missing required `replacement`")
    assert not bad_outcomes[1].ok and bad_outcomes[1].output.contains("owned_file_violation")
    assert not bad_outcomes[2].ok and bad_outcomes[2].exit_code == 7

    let still_unchanged = fs_read_text(f"{dir}/math.mg")?
    assert still_unchanged == src

    let ok_ed = tool_edit_hashline(dir, "math.mg", f"4:{h4}", f"4:{h4}", "    return a + b", cur_sha)?
    assert ok_ed.contains("ok path=math.mg rev=")

    let (ran_good, ok_good, diag_good) = run_inline_magic_check(dir, "math.mg")
    assert ran_good
    assert ok_good
    assert diag_good.contains("check_status=ok")
}

test "linear TurnLease refund, pre-gen retry refund, and ambiguous forfeit behavior" {
    let mut b = match budget_new(50, 5) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert reserve_turn(mut b, 20) == Ok(30)
    let lease = open_turn_lease(99, 20)
    assert refund_turn_lease(move lease, mut b) == Ok(50)
    assert b.reserved_cents == 0
    assert b.spent_cents == 0
    assert b.turns_used == 1

    assert reserve_turn(mut b, 15) == Ok(35)
    let lease_pg = open_turn_lease(101, 15)
    assert refund_turn_lease_pre_gen(move lease_pg, mut b) == Ok(50)
    assert b.turns_used == 1
    assert b.reserved_cents == 0

    assert reserve_turn(mut b, 15) == Ok(35)
    let lease2 = open_turn_lease(100, 15)
    assert forfeit_turn_lease(move lease2, mut b) == Ok(35)
    assert b.reserved_cents == 0
    assert b.spent_cents == 15
    assert b.turns_used == 2
}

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

test "P1 G5 only 429/503/529 are confirmed_pre_gen while ambiguous 5xx stay unconfirmed" {
    let g429 = classify_http_error(429, "1", "rate limited", 100, 10, 20)
    assert g429.kind == "retryable_rate_limit" and g429.confirmed_pre_gen
    let g503 = classify_http_error(503, "", "overloaded", 100, 10, 20)
    assert g503.kind == "retryable_server" and g503.confirmed_pre_gen
    let g529 = classify_http_error(529, "", "overloaded", 100, 10, 20)
    assert g529.kind == "retryable_server" and not g529.confirmed_pre_gen
    let g402_if = classify_http_error(402, "", "{\"reason\":\"in_flight_budget_exhausted\"}", 100, 10, 20)
    assert g402_if.kind == "retryable_rate_limit" and g402_if.confirmed_pre_gen
    let g500 = classify_http_error(500, "", "internal server error", 100, 10, 20)
    assert g500.kind == "retryable_server" and not g500.confirmed_pre_gen
    let g502 = classify_http_error(502, "", "bad gateway", 100, 10, 20)
    assert g502.kind == "retryable_server" and not g502.confirmed_pre_gen
    let g504 = classify_http_error(504, "", "gateway timeout", 100, 10, 20)
    assert g504.kind == "retryable_server" and not g504.confirmed_pre_gen
    let g599 = classify_http_error(599, "", "unexpected 5xx", 100, 10, 20)
    assert g599.kind == "retryable_server" and not g599.confirmed_pre_gen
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

test "Coordinator permit pool, budget exhaustion, refund, forfeit, poison flag, and recipe parsing" with fake_clock(1000), async {
    let coord = coordinator_new(50000, 10, 4, 2, 2)?
    let (l1, _) = coord_acquire_provider_turn(coord, 5000)?
    let res2 = coord_acquire_provider_turn(coord, 5000)
    match res2 {
        Err(_) {
            let _ = coord_settle_provider_turn(coord, move l1, 0, true)
            assert false
            return
        }
        Ok(pair2) {
            let (l2, _) = pair2
            let s1 = coord_snapshot(coord)
            assert s1.provider_inflight == 2
            assert s1.reserved_units == 10000
            assert s1.spent_units == 0

            let r1 = coord_settle_provider_turn(coord, move l1, 1200, false)
            let r2 = coord_settle_provider_turn(coord, move l2, 0, true)
            assert r1.is_ok()
            assert r2.is_ok()
        }
    }

    let (l3, _) = coord_acquire_provider_turn(coord, 4000)?
    let rf = coord_refund_provider_turn(coord, move l3)
    assert rf.is_ok()

    let s2 = coord_snapshot(coord)
    assert s2.provider_inflight == 0
    assert s2.reserved_units == 0
    assert s2.spent_units == 6200
    assert s2.remaining_units == 43800
    assert s2.total_ambiguous_forfeits == 1
    assert s2.total_refunds == 1

    let too_big = coord_acquire_provider_turn_ex(coord, 45000, 50)
    match too_big {
        Ok(tup) {
            let (lx, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lx)
            assert false
        }
        Err(msg) => assert msg == "budget_exhausted"
    }

    coord_mark_refinery_poisoned(coord, "simulated rollback error")
    let (is_p, p_why) = coord_is_refinery_poisoned(coord)
    assert is_p and p_why == "simulated rollback error"

    let recipe_json = r#"{"repo_dir":"/tmp/repo","max_workers":10,"max_provider_inflight":3,"max_build_permits":2,"budget_micro_usd":50000,"roles":{"default":"deepseek/v4.1-flash","smol":"deepseek/smol"},"verify_cmd":"magic check","tasks":[{"id":"t1","role":"smol","prompt":"Fix A","owned_files":["a.mg"]},{"id":"t2","prompt":"Fix B"}]}"#
    let rec = parse_team_recipe(recipe_json)?
    assert rec.tasks.len() == 2
    assert rec.max_workers == 10
    assert rec.max_provider_inflight == 3
    assert rec.max_build_permits == 2
    assert rec.max_tokens == 16384
    assert resolve_task_model(rec.roles, "smol", "cli-m") == "deepseek/smol"
    assert resolve_task_model(rec.roles, "default", "cli-m") == "deepseek/v4.1-flash"
    assert resolve_task_model(rec.roles, "unknown", "cli-m") == "deepseek/v4.1-flash"

    let custom_tok_json = r#"{"repo_dir":"/tmp/repo","max_tokens":8192,"tasks":[{"id":"t1","prompt":"Fix A"}]}"#
    let rec2 = parse_team_recipe(custom_tok_json)?
    assert rec2.max_tokens == 8192
}

test "parallel read-only tool fan-out preserves original call index order and captures individual timestamps" with fs, exec, env, fake_clock(1000), rand, async {
    let dir = f"/tmp/mage_test_par_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(spill)?
    fs_write_text(f"{dir}/f1.txt", "one = 1\n")?
    fs_write_text(f"{dir}/f2.txt", "two = 2\n")?
    fs_write_text(f"{dir}/f3.txt", "three = 3\n")?

    let coord = coordinator_new(10000, 10, 2, 2, 2)?
    let calls = [
        ToolCall(id: "c0", name: "read", input_json: r#"{"path":"f1.txt"}"#),
        ToolCall(id: "c1", name: "read", input_json: r#"{"path":"f2.txt"}"#),
        ToolCall(id: "c2", name: "read", input_json: r#"{"path":"f3.txt"}"#),
        ToolCall(id: "c3", name: "search", input_json: r#"{"pattern":"two = 2"}"#),
        ToolCall(id: "c4", name: "submit", input_json: r#"{"summary":"all read"}"#)
    ]
    let outcomes = execute_tool_batch(dir, spill, 1, calls, coord)
    assert outcomes.len() == 5
    assert outcomes[0].ok and outcomes[0].output.contains("one = 1") and outcomes[0].start_ms >= 1000
    assert outcomes[1].ok and outcomes[1].output.contains("two = 2") and outcomes[1].end_ms >= outcomes[1].start_ms
    assert outcomes[2].ok and outcomes[2].output.contains("three = 3")
    assert outcomes[3].ok and outcomes[3].output.contains("f2.txt:1:") and outcomes[3].matches == 1 and outcomes[3].files_scanned >= 3 and outcomes[3].bytes_scanned > 0
    assert outcomes[4].ok and outcomes[4].is_submit
}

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

test "WAL trajectory and handoff checkpoint round-trip" with fs, rand {
    let dir = f"/tmp/mage_test_wal_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    let cp_path = f"{dir}/checkpoint.json"

    let e1 = TrajectoryEntry(
        step: 1,
        event: "tool_call:read",
        cache_read_tokens: 0,
        cache_write_tokens: 820,
        input_tokens: 900,
        output_tokens: 70,
        cost_cents: 1,
        latency_ms: 42
    )
    let e2 = TrajectoryEntry(
        step: 2,
        event: "tool_call:edit",
        cache_read_tokens: 820,
        cache_write_tokens: 0,
        input_tokens: 150,
        output_tokens: 85,
        cost_cents: 1,
        latency_ms: 38
    )
    wal_append(wal_path, e1)?
    wal_append(wal_path, e2)?

    let loaded = wal_read_all(wal_path)?
    assert loaded.len() == 2
    assert loaded[0].step == 1
    assert loaded[0].cache_write_tokens == 820
    assert loaded[1].step == 2
    assert loaded[1].cache_read_tokens == 820
    assert loaded[1].event == "tool_call:edit"

    let cp = HandoffCheckpoint(
        task: "fix bug \"A\"",
        workdir: dir,
        turns_used: 2,
        spent_cents: 2,
        completed: ["step_1:read", "step_2:edit"],
        failed_attempts: ["step_2:stale_revision"],
        next_action: "run tests"
    )
    save_checkpoint(cp_path, cp)?
    let cp2 = load_checkpoint(cp_path)?
    assert cp2.task == "fix bug \"A\""
    assert cp2.turns_used == 2
    assert cp2.spent_cents == 2
    assert cp2.completed.len() == 2
    assert cp2.completed[1] == "step_2:edit"
    assert cp2.failed_attempts.len() == 1
    assert cp2.next_action == "run tests"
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

test "parse_porcelain_paths skips known worker runtime files and preserves user .mage/spill paths" {
    let sample = " M src/math.mg\n?? .mage/trajectory.jsonl\n?? .mage/spill/step_1_c0.log\n?? .mage/spill/user.txt\n?? src/new_file.mg\nR  old.mg -> src/renamed.mg\n"
    let paths = parse_porcelain_paths(sample)
    assert paths.len() == 5
    assert paths[0] == "src/math.mg"
    assert paths[1] == ".mage/spill/user.txt"
    assert paths[2] == "src/new_file.mg"
    assert paths[3] == "old.mg"
    assert paths[4] == "src/renamed.mg"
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
            let ok_resp = "{\"provider\":\"DeepSeek\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_s\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Recovered after length truncation.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":500,\"completion_tokens\":40,\"prompt_tokens_details\":{\"cached_tokens\":300}}}"
            let _ = http_respond(conn, 200, "application/json", ok_resp)
        }
        turn += 1
    }
    send(report_ch, f"reqs={reqs} saw_16384={saw_16384} saw_nudge={saw_nudge}")
}

test "length finish_reason recovery nudge succeeds and 3 consecutive length stops terminate cleanly" with fs, net, exec, env, fake_clock(1000), async, rand {
    let dir1 = f"/tmp/mage_test_len_ok_{rand_u64()}"
    fs_mkdir_all(dir1)?
    let trace1 = f"{dir1}/trace.jsonl"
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

test "team worker prompt includes edit-early guidance" {
    let t = QueuedTeamTask(
        id: "t6_parse_decl",
        role: "default",
        model: "deepseek/deepseek-v4.1-flash-1214",
        prompt: "Implement parser decl",
        owned_files: ["src/parse.mg"],
        allow_noop: false
    )
    let p = build_worker_task_prompt(t, "magic check src/main.mg")
    assert p.contains("Run this verification command before submitting:\nmagic check src/main.mg")
    assert p.contains("Start implementing your owned files by turn 3-4 instead of writing scratch probes in /tmp.")
    assert p.contains("Every edit/write on a .mg file automatically runs magic check --json in ~10ms and returns exact compiler errors inline.")
}

test "run tool returns short stderr and spawn diagnostics in the tool response" with fs, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_inline_run_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(spill)?
    defer exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)
    let coord = coordinator_new(10000, 10, 1, 1, 1)?
    let calls = [
        ToolCall(id: "exit", name: "run", input_json: r#"{"cmd":"sh","args":["-c","echo short-out; echo short-error >&2; exit 7"]}"#),
        ToolCall(id: "spawn", name: "run", input_json: r#"{"cmd":"mage-nonexistent-test-program"}"#)
    ]
    let outcomes = execute_tool_batch(dir, spill, 1, calls, coord)
    assert outcomes.len() == 2
    assert not outcomes[0].ok and outcomes[0].exit_code == 7
    assert outcomes[0].output.contains("short-out\n--- stderr ---\nshort-error")
    assert not outcomes[1].ok
    assert outcomes[1].output.contains("command_failed:")
    assert outcomes[1].output.contains("cmd=mage-nonexistent-test-program")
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

test "auto-tracked MVCC revisions: preload, read, write/edit without expected_rev, unread rejection, and external stale_revision" with fs, rand, exec, env, fake_clock(1000), async {
    let dir = f"/tmp/mage_test_mvcc_auto_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(spill)?

    let init_owned = "fn owned_val() -> i64 {\n    return 1\n}\n"
    let init_unread = "fn unread_val() -> i64 {\n    return 9\n}\n"
    fs_write_text(f"{dir}/owned.mg", init_owned)?
    fs_write_text(f"{dir}/unread.mg", init_unread)?

    let mut known_revs: Map<str, str> = {}
    let preloaded = preload_owned_files(dir, ["owned.mg"], mut known_revs)
    let h_line2 = line_hash2("    return 1")
    assert preloaded.contains("=== FILE: owned.mg rev=")
    assert preloaded.contains(f"2:{h_line2}|     return 1")
    assert known_revs.get("owned.mg") == Some(file_rev(init_owned))
    assert known_revs.get("unread.mg") == None

    let coord = coordinator_new(10000, 10, 2, 2, 2)?

    let write_unread = [
        ToolCall(id: "w_unread", name: "write", input_json: r#"{"path":"unread.mg","content":"fn unread_val() -> i64 {\n    return 10\n}\n"}"#)
    ]
    let out_unread = execute_tool_batch_with_state(dir, spill, 1, write_unread, [], coord, mut known_revs, false, true, 0, 0)
    assert not out_unread[0].ok
    assert out_unread[0].output.contains("file_exists:")
    assert out_unread[0].output.contains("call `read`")
    assert classify_tool_rejection_reason("write", out_unread[0].ok, out_unread[0].output) == "file_exists_unread"

    let write_preloaded = [
        ToolCall(id: "w_owned", name: "write", input_json: r#"{"path":"owned.mg","content":"fn owned_val() -> i64 {\n    return 2\n}\n"}"#)
    ]
    let out_owned = execute_tool_batch_with_state(dir, spill, 2, write_preloaded, ["owned.mg"], coord, mut known_revs, true, false, 0, 0)
    assert out_owned[0].ok
    assert out_owned[0].output.contains("ok path=owned.mg rev=")
    assert out_owned[0].output.contains("check_status=ok")
    let updated_owned = "fn owned_val() -> i64 {\n    return 2\n}\n"
    assert known_revs.get("owned.mg") == Some(file_rev(updated_owned))

    let h_new2 = line_hash2("    return 2")
    let edit_tracked = [
        ToolCall(id: "e_owned", name: "edit", input_json: f"{{\"path\":\"owned.mg\",\"start_anchor\":\"2:{h_new2}\",\"end_anchor\":\"2:{h_new2}\",\"replacement\":\"    return 3\"}}")
    ]
    let out_edit = execute_tool_batch_with_state(dir, spill, 3, edit_tracked, ["owned.mg"], coord, mut known_revs, true, false, 1, 0)
    assert out_edit[0].ok
    assert out_edit[0].output.contains("check_status=ok")
    let after_edit = fs_read_text(f"{dir}/owned.mg")?
    assert after_edit.contains("return 3")
    assert known_revs.get("owned.mg") == Some(file_rev(after_edit))

    fs_write_text(f"{dir}/owned.mg", "fn owned_val() -> i64 {\n    return 999\n}\n")?
    let write_after_ext = [
        ToolCall(id: "w_stale", name: "write", input_json: r#"{"path":"owned.mg","content":"fn owned_val() -> i64 {\n    return 4\n}\n"}"#)
    ]
    let out_stale = execute_tool_batch_with_state(dir, spill, 4, write_after_ext, ["owned.mg"], coord, mut known_revs, true, false, 2, 0)
    assert not out_stale[0].ok
    assert out_stale[0].output.contains("stale_revision:")
    assert classify_tool_rejection_reason("write", out_stale[0].ok, out_stale[0].output) == "stale_revision"

    let read_then_write = [
        ToolCall(id: "r_unr", name: "read", input_json: r#"{"path":"unread.mg"}"#),
        ToolCall(id: "w_unr2", name: "write", input_json: r#"{"path":"unread.mg","content":"fn unread_val() -> i64 {\n    return 11\n}\n"}"#)
    ]
    let out_rw = execute_tool_batch_with_state(dir, spill, 5, read_then_write, [], coord, mut known_revs, false, true, 0, 0)
    assert out_rw[0].ok
    assert out_rw[1].ok
    assert fs_read_text(f"{dir}/unread.mg")?.contains("return 11")
}

test "inline magic check forwards fn, code, message, compiler hint, and source line excerpt" with fs, rand, exec, env {
    let dir = f"/tmp/mage_test_diag_{rand_u64()}"
    fs_mkdir_all(dir)?

    let bad_type = "fn calc_bad(x: i64) -> i64 {\n    let y: str = x\n    return y\n}\n"
    fs_write_text(f"{dir}/bad_type.mg", bad_type)?
    let (ran1, ok1, diag1) = run_inline_magic_check(dir, "bad_type.mg")
    assert ran1
    assert not ok1
    assert diag1.contains("check_status=failed")
    assert diag1.contains("line 2 fn=calc_bad [type_mismatch]:")
    assert diag1.contains("hint:")
    let h2 = line_hash2("    let y: str = x")
    assert diag1.contains(f"> 2:{h2}|     let y: str = x")
    assert diag1.contains("fn calc_bad(x: i64) -> i64 {")
    assert diag1.contains("return y")

    let bad_parse = "fn broken( {\n    return 1\n}\n"
    fs_write_text(f"{dir}/bad_parse.mg", bad_parse)?
    let (ran2, ok2, diag2) = run_inline_magic_check(dir, "bad_parse.mg")
    assert ran2
    assert not ok2
    assert diag2.contains("[parse]:")
    assert diag2.contains("> 1:")
    assert diag2.contains("fn broken( {")
}

test "loop_guard normalizes artifact/spill_path and transport retry forfeit does not steal logical turns" with fake_clock(1000), async {
    let err1 = "exit_code=1 total_chars=50 truncated=false artifact=step_1_c0.log spill_path=/tmp/w/.mage/spill/step_1_c0.log\ncompile failed"
    let err2 = "exit_code=1 total_chars=50 truncated=false artifact=step_2_c3.log spill_path=/tmp/w/.mage/spill/step_2_c3.log\ncompile failed"
    assert normalize_error_sig(err1) == normalize_error_sig(err2)
    let k1 = make_attempt_key("run", r#"{"cmd":"magic check"}"#, "", err1)
    let k2 = make_attempt_key("run", r#"{"cmd":"magic check"}"#, "", err2)
    assert k1 == k2

    let mut hist: [str] = []
    assert record_failure(mut hist, k1) == 0
    assert record_failure(mut hist, k2) == 1
    assert record_failure(mut hist, k2) == 2

    assert not should_block_run_for_progress(true, false, 0, 4)
    assert should_block_run_for_progress(true, false, 0, 5)
    assert not should_block_run_for_progress(true, false, 1, 5)
    assert not should_block_run_for_progress(true, true, 0, 6)
    assert not should_block_run_for_progress(false, false, 0, 9)
    assert should_block_run_for_progress(false, false, 0, 10)

    let coord = coordinator_new(50000, 2, 2, 2, 2)?
    let (l_retry, _) = coord_acquire_provider_turn(coord, 3000)?
    let f_res = coord_forfeit_provider_retry_ex(coord, move l_retry)?
    let (_, _, forfeited) = f_res
    assert forfeited == 3000
    let snap1 = coord_snapshot(coord)
    assert snap1.spent_units == 3000
    assert snap1.reserved_units == 0
    assert snap1.turns_used == 0
    assert snap1.total_ambiguous_forfeits == 1

    let (l_t1, _) = coord_acquire_provider_turn(coord, 2000)?
    let _ = coord_settle_provider_turn(coord, move l_t1, 500, false)?
    let (l_t2, _) = coord_acquire_provider_turn(coord, 2000)?
    let _ = coord_settle_provider_turn(coord, move l_t2, 500, false)?
    let snap2 = coord_snapshot(coord)
    assert snap2.turns_used == 2
    assert snap2.spent_units == 4000
}

priv fn mock_progress_guard_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_preload = false
    let mut saw_progress_warn = false
    let mut saw_progress_block = false
    let mut saw_write_ok = false
    let mut turn: i64 = 1
    while turn <= 8 {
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
        if turn == 1 and body.contains("=== FILE: owned.mg rev=") {
            saw_preload = true
        }
        if turn == 6 and body.contains("progress_guard_warn:") {
            saw_progress_warn = true
        }
        if turn == 7 and body.contains("Start editing your owned files now; run unlocks after your first edit") {
            saw_progress_block = true
        }
        if turn == 8 and body.contains("ok path=owned.mg rev=") and body.contains("check_status=ok") {
            saw_write_ok = true
        }
        let mut resp = ""
        if turn <= 6 {
            resp = f"{{\"provider\":\"DeepSeek\",\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"call_r{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{\\\"cmd\\\":\\\"echo probe_{turn}\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":300,\"completion_tokens\":20,\"prompt_tokens_details\":{{\"cached_tokens\":100}}}}}}"
        } else if turn == 7 {
            resp = "{\"provider\":\"DeepSeek\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_w7\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"owned.mg\\\",\\\"content\\\":\\\"fn answer() -> i64 {\\\\n    return 42\\\\n}\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":350,\"completion_tokens\":40,\"prompt_tokens_details\":{\"cached_tokens\":200}}}"
        } else {
            resp = "{\"provider\":\"DeepSeek\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_s8\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Updated owned.mg to return 42.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":400,\"completion_tokens\":25,\"prompt_tokens_details\":{\"cached_tokens\":250}}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"preload={saw_preload} warn={saw_progress_warn} block={saw_progress_block} write_ok={saw_write_ok}")
}

test "progress_guard allows turns 1-5 with warn on 5, hard-blocks run on turn 6 until first edit, and preloaded write succeeds without expected_rev" with fs, net, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_test_pg_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/owned.mg", "fn answer() -> i64 {\n    return 1\n}\n")?
    let env_map: Map<str, str> = {}
    let _ = exec_run_ex("git", ["init"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["config", "user.name", "test"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["config", "user.email", "test@local"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["add", "owned.mg"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["commit", "-m", "init"], dir, env_map, "", 10000)?
    let (_, sha_out, _) = exec_run_ex("git", ["rev-parse", "HEAD"], dir, env_map, "", 10000)?
    let base_sha = sha_out.trim()

    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_pg", 1000)?
    let coord = coordinator_new(500000, 20, 1, 1, 1)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<str> = chan(1)

    let mut run_res: Result<RunResult, str> = Err("uninit")
    scope {
        spawn mock_progress_guard_server(srv, ch)
        run_res = run_agent_worker_ex(
            "t_pg",
            "worker-1",
            url,
            "k",
            "deepseek/deepseek-v4.1-flash-1214",
            dir,
            base_sha,
            ["owned.mg"],
            false,
            true,
            "Update owned.mg to return 42.",
            10,
            16384,
            true,
            coord,
            trace_handle
        )
        match run_res {
            Ok(r) {
                if r.turns < 8 {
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
    assert r.turns == 8
    assert r.first_mutation_turn == 7
    assert r.accepted_mutations == 1
    assert rep.contains("preload=true")
    assert rep.contains("warn=true")
    assert rep.contains("block=true")
    assert rep.contains("write_ok=true")
    let tr = fs_read_text(trace_path)?
    assert tr.contains("\"rejection_reason\":\"progress_guard\"")
    assert fs_read_text(f"{dir}/owned.mg")?.contains("return 42")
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

test "peer review JSON verdict parsing, markdown fence extraction, and 12KB diff bounding" {
    let v_ok = parse_peer_review_verdict(r#"{"verdict":"approve","reason":"Clean surgical fix","issues":[]}"#)?
    assert v_ok.approve and v_ok.verdict == "approve" and v_ok.issues.len() == 0

    let fenced = "Here is my review:\n```json\n{\"verdict\": \"REJECT\", \"reason\": \"Swallows errors\", \"issues\": [\"Ignores Err(_) in parse\", \"Removed assertion in test\"]}\n```\n"
    let v_rej = parse_peer_review_verdict(fenced)?
    assert not v_rej.approve
    assert v_rej.verdict == "reject"
    assert v_rej.reason == "Swallows errors"
    assert v_rej.issues.len() == 2
    assert v_rej.issues[0].contains("Ignores Err(_)")

    let fb = format_review_feedback_prompt(1, v_rej)
    assert fb.contains("REJECTED")
    assert fb.contains("1. Ignores Err(_)")
    assert fb.contains("2. Removed assertion in test")

    assert parse_peer_review_verdict("{\"verdict\":\"maybe\",\"reason\":\"dunno\",\"issues\":[]}").is_err()
    assert parse_peer_review_verdict("not json at all").is_err()

    let big_diff = "A".repeat(20000)
    let bounded = bound_diff_for_review(big_diff, 12288)
    assert bounded.len() < 12400
    assert bounded.contains("truncated at 12KB")
}

test "monotonic oracle acceptance, regression rejection, contract-owner enforcement, and checkpoint logic" with fs, rand, exec {
    assert oracle_accept_merge(1, 2, 2, 2, 0, 0, 1, 1, 1, 1, 0)
    assert not oracle_accept_merge(1, 1, 2, 2, 0, 0, 1, 1, 1, 1, 0)
    assert oracle_accept_merge(1, 1, 2, 2, 0, 1, 1, 1, 1, 1, 0)
    assert not oracle_accept_merge(1, 2, 2, 2, 0, 0, 1, 1, 1, 1, 1)
    assert not oracle_accept_merge(1, 2, 2, 2, 0, 0, 2, 1, 2, 2, 0)
    assert not oracle_accept_merge(1, 2, 4, 2, 0, 0, 1, 1, 1, 1, 0)
    assert not oracle_accept_merge(1, 2, 2, 2, 0, 0, 0, 0, 8, 0, 0)
    assert oracle_is_complete(2, 2, 1, 1)
    assert not oracle_is_complete(1, 2, 1, 1)
    assert not oracle_is_complete(2, 2, 0, 1)
    assert oracle_is_complete(2, 2, 0, 0)

    let raw_or = "running suite...\n{\"score\":1,\"total\":2,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[{\"id\":\"c1\",\"summary\":\"Fix f2\",\"files\":[\"src/types.mg\",\"src/a.mg\"],\"diff_excerpt\":\"-1\\n+2\",\"allow_contract_edit\":true},{\"id\":\"c2\",\"summary\":\"Fix f3\",\"files\":[\"src/types.mg\",\"src/b.mg\"],\"diff_excerpt\":\"\",\"allow_contract_edit\":true}]}\n"
    let rep = parse_oracle_report(raw_or)?
    assert rep.score == 1 and rep.total == 2 and rep.holdout_score == 1 and rep.clusters.len() == 2

    let enforced = enforce_single_contract_owner(rep.clusters)
    assert enforced.len() == 2
    assert enforced[0].allow_contract_edit and enforced[0].files.len() == 2
    assert not enforced[1].allow_contract_edit and enforced[1].files.len() == 1 and enforced[1].files[0] == "src/b.mg"

    let rep_reg = parse_oracle_report(r#"{"score":2,"total":2,"holdout_score":1,"holdout_total":1,"passing_fixtures":["f2","f3"]}"#)?
    assert compute_effective_regressions(rep, rep_reg) == 1

    assert parse_test_pass_count("magic test result: 17 passed, 1 failed across 1 files") == 17
    assert parse_test_pass_count("passed=5 failed=0") == 5
    assert parse_test_pass_count("no tests here") == -1

    assert is_better_checkpoint(-1, false, 0, 17, false, 1)
    assert not is_better_checkpoint(17, true, 2, 15, true, 3)
    assert is_better_checkpoint(17, false, 1, 17, true, 2)

    let dir = f"/tmp/mage_test_cp_{rand_u64()}"
    fs_mkdir_all(f"{dir}/.mage")?
    let bcp = BestCheckpoint(
        best_turn: 9,
        best_mutations: 4,
        best_test_pass_count: 17,
        best_check_ok: true,
        best_commit_sha: "abc123def456",
        updated_at_ms: 9999
    )
    save_best_checkpoint(f"{dir}/.mage/best_checkpoint.json", bcp)?
    let loaded = load_best_checkpoint(f"{dir}/.mage/best_checkpoint.json")?
    assert loaded.best_turn == 9 and loaded.best_test_pass_count == 17 and loaded.best_commit_sha == "abc123def456"

    save_checkpoint(f"{dir}/.mage/checkpoint.json", HandoffCheckpoint(
        task: "Fix inspect",
        workdir: dir,
        turns_used: 12,
        spent_cents: 5,
        completed: ["step_1:read", "step_2:edit"],
        failed_attempts: ["step_12:run:1 test failed"],
        next_action: "inspect_checkpoint_and_resume"
    ))?
    let rctx = build_resume_context(dir)
    assert rctx.contains("RESUMED WORKTREE CONTEXT")
    assert rctx.contains("tests_passed=17")
    assert rctx.contains("abc123def456")
    assert rctx.contains("Prior turns used: 12")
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

test "preload_owned_files prioritizes src/ files and enforces 32 KB total cap" with fs, rand {
    let dir = f"/tmp/mage_test_preload_cap_{rand_u64()}"
    fs_mkdir_all(f"{dir}/src")?
    fs_mkdir_all(f"{dir}/tests")?

    let line_100 = "let x = \"01234567890123456789012345678901234567890123456789012345678901234567890123456789012345678\"\n"
    let sb_test = StrBuf.new(20000)
    let mut i: i64 = 0
    while i < 180 {
        sb_test.push(line_100)
        i += 1
    }
    fs_write_text(f"{dir}/tests/huge_test.mg", sb_test.to_str())?

    let sb_alpha = StrBuf.new(16000)
    i = 0
    while i < 130 {
        sb_alpha.push(line_100)
        i += 1
    }
    fs_write_text(f"{dir}/src/alpha.mg", sb_alpha.to_str())?

    let sb_beta = StrBuf.new(16000)
    i = 0
    while i < 120 {
        sb_beta.push(line_100)
        i += 1
    }
    fs_write_text(f"{dir}/src/beta.mg", sb_beta.to_str())?

    let sb_giant = StrBuf.new(40000)
    i = 0
    while i < 360 {
        sb_giant.push(line_100)
        i += 1
    }
    fs_write_text(f"{dir}/src/giant.mg", sb_giant.to_str())?

    let owned = ["tests/huge_test.mg", "src/alpha.mg", "src/giant.mg", "src/beta.mg"]
    let mut known_revs: Map<str, str> = {}
    let out = preload_owned_files(dir, owned, mut known_revs)

    assert preload_file_priority("src/alpha.mg") == 0
    assert preload_file_priority("magic.toml") == 1
    assert preload_file_priority("tests/huge_test.mg") == 2
    assert preload_file_priority("src/foo_test.mg") == 2

    assert out.contains("=== FILE: src/alpha.mg rev=")
    assert out.contains("=== FILE: src/beta.mg rev=")
    assert not out.contains("=== FILE: src/giant.mg rev=")
    assert not out.contains("=== FILE: tests/huge_test.mg rev=")
    assert out.contains("Remaining owned files not preloaded")
    assert out.contains("- src/giant.mg (360 lines,")
    assert out.contains("- tests/huge_test.mg (180 lines,")
    assert out.len() < 34000

    assert known_revs.get("src/alpha.mg").is_some()
    assert known_revs.get("src/beta.mg").is_some()
    assert known_revs.get("src/giant.mg") == None
    assert known_revs.get("tests/huge_test.mg") == None

    assert path_matches_owned("tests/huge_test.mg", owned)
    assert path_matches_owned("src/giant.mg", owned)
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

test "max_turns checkpoint salvage eligibility, worktree restoration, and wrap-up nudge timing" with fs, exec, fake_clock(1000), rand {
    assert should_salvage_max_turns_checkpoint("max_turns", 2, "abc123", 255, true)
    assert should_salvage_max_turns_checkpoint("max_turns", 1, "abc123", 0, true)
    assert not should_salvage_max_turns_checkpoint("max_turns", 2, "abc123", 255, false)
    assert not should_salvage_max_turns_checkpoint("submitted", 2, "abc123", 255, true)
    assert not should_salvage_max_turns_checkpoint("doom_loop_escalated", 2, "abc123", 255, true)
    assert not should_salvage_max_turns_checkpoint("max_turns", 0, "abc123", 255, true)
    assert not should_salvage_max_turns_checkpoint("max_turns", 2, "", 255, true)
    assert not should_salvage_max_turns_checkpoint("max_turns", 2, "abc123", -1, true)

    assert wrap_up_nudge_remaining(24, 28, 1, false) == 0
    assert wrap_up_nudge_remaining(25, 28, 0, false) == 0
    assert wrap_up_nudge_remaining(25, 28, 1, false) == 3
    assert wrap_up_nudge_remaining(26, 28, 1, true) == 0
    assert wrap_up_nudge_remaining(3, 6, 1, false) == 0
    assert wrap_up_nudge_remaining(4, 6, 1, false) == 2
    assert wrap_up_nudge_remaining(6, 6, 1, false) == 0
    assert format_wrap_up_nudge(3) == "[mage] Only 3 turns remaining. Stop exploring unrelated files, run your final verification check/test, and call submit now if your assigned fix is ready."

    let dir = f"/tmp/mage_test_salvage_{rand_u64()}"
    fs_mkdir_all(f"{dir}/src")?
    fs_mkdir_all(f"{dir}/.mage")?
    fs_write_text(f"{dir}/src/a.mg", "fn f() -> i64 {\n    return 1\n}\n")?
    let env_map: Map<str, str> = {}
    let _ = exec_run_ex("git", ["init"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["config", "user.name", "test"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["config", "user.email", "test@local"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["add", "src/a.mg"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["commit", "-m", "base"], dir, env_map, "", 10000)?
    let (_, sha_out, _) = exec_run_ex("git", ["rev-parse", "HEAD"], dir, env_map, "", 10000)?
    let base_sha = sha_out.trim()

    fs_write_text(f"{dir}/src/a.mg", "fn f() -> i64 {\n    return 2\n}\n")?
    let best_sha = create_best_checkpoint_snapshot(dir, "w1_fix", 5, 1, 255, true, true)
    assert best_sha != ""

    fs_write_text(f"{dir}/src/a.mg", "fn f() -> i64 {\n    return 999\n}\n")?
    fs_write_text(f"{dir}/src/junk.mg", "fn junk() -> i64 { return 0 }\n")?

    let trace_handle = trace_new_with_run_id(f"{dir}/.mage/trace.jsonl", "run_salvage", 1000)?
    let (sv_ready, sv_phase, sv_err) = salvage_best_checkpoint_in_worktree(
        dir,
        base_sha,
        best_sha,
        "w1_fix",
        "worker-1",
        ["src/a.mg"],
        false,
        trace_handle
    )
    assert sv_ready
    assert sv_phase == ""
    assert sv_err == ""
    assert fs_read_text(f"{dir}/src/a.mg")?.contains("return 2")
    assert not fs_exists(f"{dir}/src/junk.mg")?
    let (rl_rc, rl_out, _) = exec_run_ex("git", ["rev-list", "--count", f"{base_sha}..HEAD"], dir, env_map, "", 10000)?
    assert rl_rc == 0
    assert rl_out.trim() == "1"
}

priv fn mock_wrap_up_nudge_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_early_nudge = false
    let mut saw_turn5_nudge = false
    let mut turn: i64 = 1
    while turn <= 6 {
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
        if turn <= 5 and body.contains("[mage] Only") {
            saw_early_nudge = true
        }
        if turn == 6 and body.contains("[mage] Only 3 turns remaining. Stop exploring unrelated files, run your final verification check/test, and call submit now if your assigned fix is ready.") {
            saw_turn5_nudge = true
        }
        let mut resp = ""
        if turn == 1 {
            resp = "{\"provider\":\"DeepSeek\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"owned.mg\\\",\\\"content\\\":\\\"fn answer() -> i64 {\\\\n    return 7\\\\n}\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":300,\"completion_tokens\":30,\"prompt_tokens_details\":{\"cached_tokens\":100}}}"
        } else if turn <= 5 {
            resp = f"{{\"provider\":\"DeepSeek\",\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"call_r{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"path\\\":\\\"owned.mg\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":350,\"completion_tokens\":20,\"prompt_tokens_details\":{{\"cached_tokens\":250}}}}}}"
        } else {
            resp = "{\"provider\":\"DeepSeek\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_s6\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Submitted after wrap-up nudge.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":400,\"completion_tokens\":20,\"prompt_tokens_details\":{\"cached_tokens\":300}}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"early={saw_early_nudge} turn5={saw_turn5_nudge}")
}

test "worker loop appends 3-turns-left wrap-up nudge only at max_turns - 3 without breaking earlier prompt cache" with fs, net, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_test_nudge_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/owned.mg", "fn answer() -> i64 {\n    return 1\n}\n")?
    let env_map: Map<str, str> = {}
    let _ = exec_run_ex("git", ["init"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["config", "user.name", "test"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["config", "user.email", "test@local"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["add", "owned.mg"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["commit", "-m", "init"], dir, env_map, "", 10000)?
    let (_, sha_out, _) = exec_run_ex("git", ["rev-parse", "HEAD"], dir, env_map, "", 10000)?
    let base_sha = sha_out.trim()

    let trace_handle = trace_new_with_run_id(f"{dir}/.mage/trace.jsonl", "run_nudge", 1000)?
    let coord = coordinator_new(500000, 20, 1, 1, 1)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<str> = chan(1)

    let mut run_res: Result<RunResult, str> = Err("uninit")
    scope {
        spawn mock_wrap_up_nudge_server(srv, ch)
        run_res = run_agent_worker_ex(
            "t_nudge",
            "worker-1",
            url,
            "k",
            "deepseek/deepseek-v4.1-flash-1214",
            dir,
            base_sha,
            ["owned.mg"],
            false,
            true,
            "Update owned.mg to return 7.",
            8,
            16384,
            true,
            coord,
            trace_handle
        )
        match run_res {
            Ok(r) {
                if r.turns < 6 {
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
    assert r.turns == 6
    assert rep.contains("early=false")
    assert rep.contains("turn5=true")
}

test "coordinator allows zero hold for subscription and local_free while enforcing positive hold for metered" with fake_clock(1000), async {
    let coord = coordinator_new(0, 4, 1, 1, 1)?
    let mut metered_rejected = false
    match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, 0, 1000) {
        Ok(tup) {
            let (l, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move l)
            assert false
        }
        Err(_) {
            metered_rejected = true
        }
    }
    assert metered_rejected

    let (sub_lease, _, sub_hold) = coord_acquire_provider_turn_for_mode(coord, BillingMode.Subscription, 0, 1000)?
    assert sub_hold == 0
    let (rem1, ov1, forf1) = coord_settle_provider_turn_ex(coord, move sub_lease, 0, false)?
    assert rem1 == 0 and ov1 == 0 and forf1 == 0

    let (loc_lease, _, loc_hold) = coord_acquire_provider_turn_for_mode(coord, BillingMode.LocalFree, 0, 1000)?
    assert loc_hold == 0
    let (rem2, ov2, forf2) = coord_settle_provider_turn_ex(coord, move loc_lease, 0, false)?
    assert rem2 == 0 and ov2 == 0 and forf2 == 0

    let snap = coord_snapshot(coord)
    assert snap.turns_used == 2
    assert snap.spent_units == 0
    assert snap.reserved_units == 0
}

test "background job tools dispatch cleanly through execute_tool_batch_with_jobs and cleanup on exit" with fs, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_test_bg_dispatch_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(spill)?
    let coord = coordinator_new(1000, 10, 1, 1, 1)?
    let mut known: Map<str, str> = {}
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")

    let start_calls = [ToolCall(id: "j1", name: "job_start", input_json: "{\"cmd\":\"echo bg_hello; sleep 30\",\"timeout_ms\":60000}")]
    let out1 = execute_tool_batch_with_jobs(dir, spill, 1, start_calls, [], true, coord, mut known, mut job_reg, false, true, 0, 0)
    assert out1.len() == 1
    assert out1[0].ok
    assert out1[0].output.contains("job_id=job_")
    assert out1[0].output.contains("status=running")
    let spawned_id = job_reg.jobs[0].id

    let _ = exec_run("/bin/sleep", ["0.05"], "", 1000)

    let inspect_calls = [
        ToolCall(id: "j2", name: "job_logs", input_json: "{\"job_id\":\"" + spawned_id + "\",\"tail_lines\":10}"),
        ToolCall(id: "j3", name: "job_list", input_json: "{}"),
        ToolCall(id: "j4", name: "job_kill", input_json: "{\"job_id\":\"" + spawned_id + "\"}")
    ]
    let out2 = execute_tool_batch_with_jobs(dir, spill, 2, inspect_calls, [], true, coord, mut known, mut job_reg, false, true, 0, 0)
    assert out2.len() == 3
    assert out2[0].ok
    assert out2[0].output.contains("bg_hello")
    assert out2[1].ok
    assert out2[1].output.contains(spawned_id)
    assert out2[2].ok
    assert out2[2].output.contains("status=killed")

    assert job_cleanup_all(mut job_reg) == 0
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

test "legacy stream accumulators do not release a valid sibling with bad tool input" {
    let valid = r#"{"index":0,"id":"a","function":{"name":"write","arguments":"{}"}}"#
    for bad in [r#", "#.trim() + r#""arguments":"[]""#, r#", "#.trim() + r#""arguments":"{""#, r#", "#.trim() + r#""arguments":null"#, ""] {
        let second = r#"{"index":1,"id":"b","function":{"name":"write""# + bad + "}}"
        let mut acc = openai_stream_acc_new()
        let frame = r#"{"choices":[{"delta":{"tool_calls":["# + valid + "," + second + r#"]},"finish_reason":"tool_calls"}]}"#
        let _ = openai_stream_acc_feed(mut acc, frame)?
        match openai_stream_acc_finish(acc, 1, 1, 2) {
            Ok(result) { assert result.stop_reason == "length" and result.tool_calls.len() == 0 }
            Err(_) {}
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

test "D1 Codex JSONL rejects foreign truncation before returning a completed message" {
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

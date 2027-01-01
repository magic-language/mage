import ../src/adapters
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
import ../src/review
import ../src/session
import ../src/tools
import ../src/trace
import ../src/tui
import ../src/wal
import ../src/watchdog
import ./support/workflow
import std/http as http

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

test "output 12,000-char truncation keeps exact 4,000 head + 8,000 tail" {
    let head_chunk = "H".repeat(4000)
    let mid_chunk = "M".repeat(13000)
    let tail_chunk = "T".repeat(8000)
    let raw = head_chunk + mid_chunk + tail_chunk
    assert raw.len() == 25000

    let (out, was_trunc, omitted) = truncate_command_output(raw, 12000)
    assert was_trunc
    assert omitted == 13000
    assert out.starts_with(head_chunk)
    assert out.ends_with(tail_chunk)
    assert out.contains("truncated 13000 chars; head=4000 tail=8000")
    assert not out.contains("MMMMM")

    let (short_out, short_trunc, short_omit) = truncate_command_output("hello world", 12000)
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

test "only 429/503/529 are confirmed_pre_gen while ambiguous 5xx stay unconfirmed" {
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

priv fn mock_progress_guard_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_preload = false
    let mut saw_progress_warn = false
    let mut saw_progress_block = false
    let mut saw_write_ok = false
    let mut turn: i64 = 1
    while true {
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
            resp = r#"{"provider":"DeepSeek","choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":[{"id":"call_w7","type":"function","function":{"name":"write","arguments":"{\"path\":\"owned.mg\",\"content\":\"fn answer() -> i64 {\\n    return 42\\n}\\n\"}"}},{"id":"retry_r6","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"echo probe_6\"}"}}]}}],"usage":{"prompt_tokens":350,"completion_tokens":40,"prompt_tokens_details":{"cached_tokens":200}}}"#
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
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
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

priv fn extract_result_sha(output: str) -> str {
    for line in output.lines() {
        let idx = line.find("file_sha256=")
        if idx >= 0 {
            let rest = line[idx + 12..]
            let mut end = rest.len()
            let mut i = 0
            while i < rest.len() {
                let b = rest.byte_at(i)
                if b == 32 or b == 10 or b == 9 {
                    end = i
                    break
                }
                i += 1
            }
            if end > 0 {
                return rest[..end]
            }
        }
    }
    return ""
}

test "soft timeout: two consecutive edits using refreshed anchors succeed without re-reading" with fs, rand, exec, env, fake_clock(1000) {
    let dir = f"/tmp/mage_soft_refresh_{rand_u64()}"
    fs_mkdir_all(dir)?
    let body = "fn f(a: i64) -> i64 {\n    let x = a\n    let y = x\n    return y\n}\n"
    let _ = tool_write(dir, "sample.mg", "", body)?
    let r = tool_read(dir, "sample.mg", 1, 20)?
    assert r.contains("2:")
    let h2_line2 = line_hash2("    let x = a")
    let h3_line3 = line_hash2("    let y = x")
    let sha0 = file_sha256(body)

    let ed1 = tool_edit_hashline(dir, "sample.mg", f"2:{h2_line2}", f"2:{h2_line2}", "    let x = a + 1", sha0)?
    assert ed1.contains("ok path=sample.mg rev=")
    assert ed1.contains("anchors_refreshed")
    let new_h2 = line_hash2("    let x = a + 1")
    assert ed1.contains(f"L2#{new_h2}|     let x = a + 1")
    assert ed1.contains(f"L3#{h3_line3}|     let y = x")
    let sha1 = extract_result_sha(ed1)
    assert sha1 != ""
    assert sha1 != sha0

    let ed2 = tool_edit_hashline(dir, "sample.mg", f"L3#{h3_line3}", f"L3#{h3_line3}", "    let y = x * 2", sha1)?
    assert ed2.contains("ok path=sample.mg rev=")
    assert not ed2.contains("stale_anchor")
    let new_h3 = line_hash2("    let y = x * 2")
    assert ed2.contains(f"L3#{new_h3}|     let y = x * 2")
    let final_text = fs_read_text(f"{dir}/sample.mg")?
    assert final_text.contains("    let x = a + 1")
    assert final_text.contains("    let y = x * 2")

    let legacy_src = "alpha = 1\nbeta = 2\ngamma = 3\n"
    let _ = tool_write(dir, "legacy.txt", "", legacy_src)?
    let leg1 = tool_edit_legacy(dir, "legacy.txt", file_sha256(legacy_src), "beta = 2", "beta = 20")?
    assert leg1.contains("anchors_refreshed")
    assert leg1.contains(f"L2#{line_hash2(\"beta = 20\")}| beta = 20")
    let leg_sha1 = extract_result_sha(leg1)
    assert leg_sha1 != ""
    let leg2 = tool_edit_legacy(dir, "legacy.txt", leg_sha1, "gamma = 3", "gamma = 30")?
    assert leg2.contains("anchors_refreshed")
    assert leg2.contains(f"L3#{line_hash2(\"gamma = 30\")}| gamma = 30")
    let legacy_final = fs_read_text(f"{dir}/legacy.txt")?
    assert legacy_final == "alpha = 1\nbeta = 20\ngamma = 30\n"
    let leg_sha2 = extract_result_sha(leg2)
    assert leg_sha2 != ""
    let wrapped = tool_edit(dir, "legacy.txt", leg_sha2, "alpha = 1", "alpha = 10")?
    assert wrapped.contains("anchors_refreshed")
}

test "soft timeout: parse_hashline_anchor and format_refreshed_anchors behavior" {
    let a = parse_hashline_anchor("12:ab")
    match a {
        Ok(t) {
            let (ln, h) = t
            assert ln == 12
            assert h == "ab"
        }
        Err(_) => assert false
    }
    let b = parse_hashline_anchor("L12#ab")
    match b {
        Ok(t) {
            let (ln, h) = t
            assert ln == 12
            assert h == "ab"
        }
        Err(_) => assert false
    }
    let c = parse_hashline_anchor("l7#A1")
    match c {
        Ok(t) {
            let (ln, h) = t
            assert ln == 7
            assert h == "a1"
        }
        Err(_) => assert false
    }
    let d = parse_hashline_anchor("L9#ff| some content")
    match d {
        Ok(t) {
            let (ln, h) = t
            assert ln == 9
            assert h == "ff"
        }
        Err(_) => assert false
    }
    assert parse_hashline_anchor("").is_err()
    assert parse_hashline_anchor("abc:12").is_err()
    assert parse_hashline_anchor("0:ab").is_err()
    assert parse_hashline_anchor("L#ab").is_err()
    assert parse_hashline_anchor("3:zzz").is_err()

    let content = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n"
    let refreshed = format_refreshed_anchors(content, 5, 5, 5)
    let rows = refreshed.lines()
    assert rows[0].contains("anchors_refreshed")
    assert refreshed.contains(f"L1#{line_hash2(\"one\")}| one")
    assert refreshed.contains(f"L5#{line_hash2(\"five\")}| five")
    assert refreshed.contains(f"L10#{line_hash2(\"ten\")}| ten")
    assert not refreshed.contains("L11#")
    let narrow = format_refreshed_anchors(content, 5, 5, 0)
    assert narrow.contains(f"L5#{line_hash2(\"five\")}| five")
    assert not narrow.contains("L4#")
    assert not narrow.contains("L6#")
    assert format_refreshed_anchors("", 1, 1, 5) == ""
}

test "soft timeout: run_command_soft returns fast command result without leaving it running" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_soft_fast_{rand_u64()}"
    let mut reg = job_registry_new(dir)
    let res = run_command_soft(mut reg, "/tmp", "echo hi", 600000, 600000)
    let tup = match res {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    let (still_running, output, exit_code, job_id) = tup
    assert not still_running
    assert exit_code == 0
    assert job_id.starts_with("job_") and job_id.ends_with("_1")
    assert output.contains("hi")
    assert not output.contains("still_running")
    let listed = job_list(mut reg)
    assert listed.len() == 1
    assert listed[0].status == JobStatus.Exited
    assert listed[0].exit_code == 0
    assert job_cleanup_all(mut reg) == 0
}

test "soft timeout: run_command_soft leaves a slow command alive, reports still_running, and job_kill cleans it up" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_soft_slow_{rand_u64()}"
    let mut reg = job_registry_new(dir)
    let res = run_command_soft(mut reg, "/tmp", "sleep 2", 150, 30000)
    let tup = match res {
        Ok(t) => t
        Err(_) => {
            assert false
            return
        }
    }
    let (still_running, output, exit_code, job_id) = tup
    assert still_running
    assert exit_code == -1
    assert job_id.starts_with("job_") and job_id.ends_with("_1")
    assert output.contains("status=still_running")
    assert output.contains(f"job_id={job_id}")
    assert output.contains("elapsed_ms=")
    assert output.contains("tail (last 30 lines):")
    assert output.contains("Process is still running. Call job_status/job_logs to check progress or job_kill to terminate if stuck.")

    let alive = match job_status(mut reg, job_id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert alive.status == JobStatus.Running
    assert alive.exit_code == -1
    assert reg.jobs.len() == 1

    let killed = match job_kill(mut reg, job_id) {
        Ok(j) => j
        Err(_) => {
            assert false
            return
        }
    }
    assert killed.status == JobStatus.Killed
    assert killed.exit_code == -9
    let after = match job_status(mut reg, job_id) {
        Ok(s) => s
        Err(_) => {
            assert false
            return
        }
    }
    assert after.status == JobStatus.Killed
    assert job_cleanup_all(mut reg) == 0

    let empty = run_command_soft(mut reg, "/tmp", "", 1000, 30000)
    assert empty.is_err()
    assert job_soft_timeout_clamp(0) == 60000
    assert job_soft_timeout_clamp(1) == 25
    assert job_hard_timeout_clamp(1) == 5000
    assert job_hard_timeout_clamp(9999999999) == 600000
}

test "soft timeout: parse_soft_check_decision parses, clamps, and defaults safely" {
    let cont = parse_soft_check_decision("{\"decision\":\"CONTINUE\",\"reason\":\"build still compiling\",\"extend_s\":120}")
    assert cont.decision == "CONTINUE"
    assert cont.reason == "build still compiling"
    assert cont.extend_s == 120

    let wrap = parse_soft_check_decision("```json\n{\"decision\":\"WRAP_UP\",\"reason\":\"tests pending\",\"extend_s\":45}\n```")
    assert wrap.decision == "WRAP_UP"
    assert wrap.reason == "tests pending"
    assert wrap.extend_s == 45

    let prose = parse_soft_check_decision("Here is my call:\n{\"decision\":\"ABORT_STUCK\",\"reason\":\"no output for 5m\",\"extend_s\":300}\nthanks")
    assert prose.decision == "ABORT_STUCK"
    assert prose.reason == "no output for 5m"
    assert prose.extend_s == 300

    let low = parse_soft_check_decision("{\"decision\":\"continue\",\"reason\":\"almost\",\"extend_s\":5}")
    assert low.decision == "CONTINUE"
    assert low.extend_s == 30

    let high = parse_soft_check_decision("{\"decision\":\"WRAP_UP\",\"reason\":\"huge\",\"extend_s\":99999}")
    assert high.decision == "WRAP_UP"
    assert high.extend_s == 300

    let negative = parse_soft_check_decision("{\"decision\":\"ABORT_STUCK\",\"reason\":\"neg\",\"extend_s\":-40}")
    assert negative.decision == "ABORT_STUCK"
    assert negative.extend_s == 30

    let malformed = parse_soft_check_decision("not json at all")
    assert malformed.decision == "CONTINUE"
    assert malformed.extend_s == 90

    let empty = parse_soft_check_decision("")
    assert empty.decision == "CONTINUE"
    assert empty.extend_s == 90
    assert empty.reason != ""

    let bad_decision = parse_soft_check_decision("{\"decision\":\"SOMETHING_ELSE\",\"reason\":\"hmm\",\"extend_s\":100}")
    assert bad_decision.decision == "CONTINUE"
    assert bad_decision.extend_s == 90

    let missing_extend = parse_soft_check_decision("{\"decision\":\"WRAP_UP\",\"reason\":\"no extend\"}")
    assert missing_extend.decision == "WRAP_UP"
    assert missing_extend.extend_s >= 30 and missing_extend.extend_s <= 300
}

test "e2e prompt-first: direct disables delegate, swarm enforces max_workers and aggregates costs, shell run triggers auto-verify, and unscoped progress_guard blocks at turn 11" with fs, net, exec, env, fake_clock(60000), async, rand {
    let it_w1 = parse_cli_intent(["--workers", "1", "fix bug"])?
    assert it_w1.workers_explicit
    assert it_w1.max_workers == 1
    assert it_w1.max_turns == 0

    let dir_direct = f"/tmp/mage_e2e_direct_{rand_u64()}"
    let _ = e2e_init_repo(dir_direct, "readme.txt", "hi\n")?
    let srv_d = http_listen("127.0.0.1:0")?
    defer http_close(srv_d)
    let pd = http_local_port(srv_d)?
    let ch_d: chan<str> = chan(1)
    let route_d = ModelRoute(
        name: "d",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{pd}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let plan_d = build_execution_plan("answer directly", [], 4, "direct", false)
    assert plan_d.mode == SessionMode.Direct
    let mut jreg_d = job_registry_new(f"{dir_direct}/.mage/jobs")
    let mut res_d: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_direct_mode_server(srv_d, ch_d)
        res_d = execute_session_prompt_ex("answer directly", dir_direct, empty_mage_config(), route_d, "k", discover_verify_plan(dir_direct, ""), false, plan_d, 4, 10, 5000000, 75, "", [], mut jreg_d, true)
    }
    let rep_d = recv(ch_d)
    let (sum_d, _, _) = res_d?
    assert sum_d.outcome == SessionOutcome.Completed
    assert rep_d == "has_delegate=false"

    let dir_del = f"/tmp/mage_e2e_del_{rand_u64()}"
    let _ = e2e_init_repo(dir_del, "base.txt", "init\n")?
    let srv_del = http_listen("127.0.0.1:0")?
    defer http_close(srv_del)
    let pdel = http_local_port(srv_del)?
    let ch_del: chan<str> = chan(1)
    let route_del = ModelRoute(
        name: "del",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{pdel}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let plan_sw = build_execution_plan("parallel swarm", ["a.txt", "b.txt", "c.txt"], 2, "swarm", false)
    assert plan_sw.mode == SessionMode.Swarm
    let mut jreg_del = job_registry_new(f"{dir_del}/.mage/jobs")
    let mut res_del: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_delegate_pool_server(srv_del, ch_del)
        res_del = execute_session_prompt_ex("delegate 3 files", dir_del, empty_mage_config(), route_del, "k", discover_verify_plan(dir_del, "true"), false, plan_sw, 2, 10, 50000000, 75, "", [], mut jreg_del, true)
        let _ = http_get(f"http://127.0.0.1:{pdel}/shutdown")
    }
    let rep_del = recv(ch_del)
    let (sum_del, rr_del, _) = res_del?
    assert rep_del.contains("del_ok=true")
    assert sum_del.outcome == SessionOutcome.Completed
    assert sum_del.tasks_total == 3
    assert sum_del.tasks_merged == 3
    assert rr_del.delegated_cost_micro_usd > 0
    assert sum_del.cost_micro_usd > rr_del.delegated_cost_micro_usd
    assert sum_del.turns_used == rr_del.turns + rr_del.delegated_turns
    assert rr_del.delegated_turns == 6
    assert fs_read_text(f"{dir_del}/a.txt")?.trim() == "AAA"
    assert fs_read_text(f"{dir_del}/b.txt")?.trim() == "BBB"
    assert fs_read_text(f"{dir_del}/c.txt")?.trim() == "CCC"

    let dir_sh = f"/tmp/mage_e2e_shell_{rand_u64()}"
    let _ = e2e_init_repo(dir_sh, "orig.txt", "orig\n")?
    let srv_sh = http_listen("127.0.0.1:0")?
    defer http_close(srv_sh)
    let psh = http_local_port(srv_sh)?
    let ch_sh: chan<i64> = chan(1)
    let route_sh = ModelRoute(
        name: "sh",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{psh}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let vplan_sh = discover_verify_plan(dir_sh, "grep -q shell_fixed shell_edited.txt")
    let plan_sh = build_execution_plan("shell edit", [], 1, "direct", false)
    let mut jreg_sh = job_registry_new(f"{dir_sh}/.mage/jobs")
    let mut res_sh: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_shell_edit_server(srv_sh, ch_sh)
        res_sh = execute_session_prompt_ex("edit via shell", dir_sh, empty_mage_config(), route_sh, "k", vplan_sh, false, plan_sh, 1, 6, 5000000, 75, "", [], mut jreg_sh, true)
        let _ = http_get(f"http://127.0.0.1:{psh}/shutdown")
    }
    let _ = recv(ch_sh)
    let (sum_sh, rr_sh, _) = res_sh?
    assert rr_sh.accepted_mutations >= 1
    assert sum_sh.verify_status == "passed"
    assert sum_sh.outcome == SessionOutcome.Completed

    let dir_pg = f"/tmp/mage_e2e_unscoped_pg_{rand_u64()}"
    let _ = e2e_init_repo(dir_pg, "app.txt", "v1\n")?
    let srv_pg = http_listen("127.0.0.1:0")?
    defer http_close(srv_pg)
    let ppg = http_local_port(srv_pg)?
    let ch_pg: chan<str> = chan(1)
    let route_pg = ModelRoute(
        name: "pg",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{ppg}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let plan_pg = build_execution_plan("unscoped probe", [], 1, "direct", false)
    let mut jreg_pg = job_registry_new(f"{dir_pg}/.mage/jobs")
    let mut res_pg: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_unscoped_progress_guard_server(srv_pg, ch_pg)
        res_pg = execute_session_prompt_ex("explore then edit", dir_pg, empty_mage_config(), route_pg, "k", discover_verify_plan(dir_pg, ""), false, plan_pg, 1, 20, 5000000, 75, "", [], mut jreg_pg, true)
        let _ = http_get(f"http://127.0.0.1:{ppg}/shutdown")
    }
    let rep_pg = recv(ch_pg)
    let (sum_pg, rr_pg, _) = res_pg?
    assert sum_pg.outcome == SessionOutcome.Completed
    assert rr_pg.turns == 14
    assert rep_pg == "warn10=true block11=true unlock13=true"
}

test "live read dispatcher defaults to 400 lines, consecutive turns without edit blocks non-verify run after 1-line edit while allowing magic check, and legacy run enforces progress_guard" with capture_io, fs, net, exec, env, fake_clock(85000), async, rand {
    let dir = f"/tmp/mage_e2e_workflow_read_dispatch_{rand_u64()}"
    fs_mkdir_all(dir)?
    let sb = StrBuf.new(8192)
    let mut ln: i64 = 1
    while ln <= 500 {
        sb.push(f"row_{ln}\n")
        ln += 1
    }
    fs_write_text(f"{dir}/big500.txt", sb.to_str())?
    let coord_r = coordinator_new(100000, 10, 1, 1, 1)?
    let batch_out = execute_tool_batch_scoped(
        dir,
        f"{dir}/.mage/spill",
        1,
        [ToolCall(id: "tc_r1", name: "read", input_json: "{\"path\":\"big500.txt\"}")],
        [],
        coord_r
    )
    assert batch_out.len() == 1
    assert batch_out[0].ok
    assert batch_out[0].output.contains("lines=1-400/500")
    assert batch_out[0].output.contains("row_400")
    assert not batch_out[0].output.contains("row_401")

    let pdir = f"/tmp/mage_e2e_workflow_post_edit_pg_{rand_u64()}"
    let _ = e2e_init_repo(pdir, "README.md", "hi\n")?
    let magic_bin = resolve_magic_bin()
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let pg_route = ModelRoute(
        name: "pg2",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let coord_pg = coordinator_new(5000000, 30, 1, 1, 1)?
    let wd_pg = watchdog_new(85000, 1, [], 90000, 180000)
    let tr_pg = trace_new_with_run_id("", "t_post_edit_pg", 85000)?
    let mut pg_res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_post_edit_guard_server(srv, magic_bin, ch)
        pg_res = run_agent_worker_route("t_pg2", "w1", pg_route, "k", pdir, "", [], false, false, false, "", 1, "Edit ok.mg and verify", [], 15, 75, coord_pg, wd_pg, tr_pg)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let pg_rep = recv(ch)
    let (rr_pg, _) = pg_res?
    assert rr_pg.status == "submitted"
    assert pg_rep == "warn9=true block10=true verify11=true"

    let ldir = f"/tmp/mage_e2e_workflow_leg_run_pg_{rand_u64()}"
    let _ = e2e_init_repo(ldir, "app.txt", "v1\n")?
    let srv_l = http_listen("127.0.0.1:0")?
    defer http_close(srv_l)
    let pl = http_local_port(srv_l)?
    let ch_l: chan<str> = chan(1)
    let mut leg_exit: Result<i64, str> = Err("uninit")
    scope {
        spawn mock_unscoped_progress_guard_server(srv_l, ch_l)
        leg_exit = cmd_run([
            "run",
            "--api-url", f"http://127.0.0.1:{pl}/v1/chat/completions",
            "--api-key", "k",
            "--model", "gpt-4o-mini",
            "--workdir", ldir,
            "--task", "explore then edit",
            "--budget-cents", "500",
            "--max-turns", "20"
        ])
        let _ = http_get(f"http://127.0.0.1:{pl}/shutdown")
    }
    let leg_rep = recv(ch_l)
    let rc_l = leg_exit?
    assert rc_l == 0
    assert leg_rep == "warn10=true block11=true unlock13=true"
}

test "non-ASCII and space filenames hashed cleanly, failed git status returns rev_error, and chunked pread hashes multi-chunk binary files" with fs, exec, rand {
    assert unquote_git_path("\"caf\\303\\251 file.txt\"") == "café file.txt"
    assert unquote_git_path("\"a \\\"b\\\" \\\\c.txt\"") == "a \"b\" \\c.txt"
    assert unquote_git_path("plain space.txt") == "plain space.txt"

    let gdir = f"/tmp/mage_e2e_workflow_p12_{rand_u64()}"
    let _ = e2e_init_repo(gdir, "README.md", "hi\n")?
    let non_ascii_name = "café notes file.txt"
    fs_write_text(f"{gdir}/{non_ascii_name}", "alpha\n")?
    let (h_a, t_a) = capture_worktree_rev(gdir, true, 0)
    assert h_a != "rev_error"
    assert not t_a.starts_with("rev_error:")
    fs_write_text(f"{gdir}/{non_ascii_name}", "beta!\n")?
    let (_, t_b) = capture_worktree_rev(gdir, true, 0)
    assert not t_b.starts_with("rev_error:")
    assert t_a != t_b

    let mut big_bytes: [u8] = []
    let mut bi: i64 = 0
    while bi < 140000 {
        big_bytes.push(u8((bi * 31 + 7) % 256))
        bi += 1
    }
    let big_path = f"{gdir}/multi_chunk.bin"
    fs_write_bytes(big_path, big_bytes)?
    let bh1 = hash_file_bytes_sha256(big_path)?
    assert bh1.len() == 64
    let (_, gt1) = capture_worktree_rev(gdir, true, 0)
    big_bytes[139999] = u8((i64(big_bytes[139999]) + 1) % 256)
    fs_write_bytes(big_path, big_bytes)?
    let bh2 = hash_file_bytes_sha256(big_path)?
    assert bh1 != bh2
    match hash_file_bytes_sha256(f"{gdir}/definitely_missing_file.bin") {
        Ok(_) { assert false }
        Err(_) {}
    }
    let (_, gt2) = capture_worktree_rev(gdir, true, 0)
    assert gt1 != gt2

    let bad_dir = f"/tmp/mage_e2e_workflow_p12_nogit_{rand_u64()}"
    fs_mkdir_all(bad_dir)?
    let (err_h, err_t) = capture_worktree_rev(bad_dir, true, 0)
    assert err_h == "rev_error"
    assert err_t.starts_with("rev_error:git_status_")
}

test "identical-content write and edit mark noop_write=true and do not reset progress_guard" with fs, net, exec, env, fake_clock(93000), async, rand {
    let dir = f"/tmp/mage_e2e_workflow_p13_{rand_u64()}"
    let _ = e2e_init_repo(dir, "note.txt", "same\n")?
    let rev0 = file_rev("same\n")
    let nw = tool_write(dir, "note.txt", rev0, "same\n")?
    assert nw.contains("changed=false noop_write=true")
    let ne = tool_edit(dir, "note.txt", rev0, "same", "same")?
    assert ne.contains("changed=false noop_write=true")

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let r = ModelRoute(
        name: "noop_g",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let coord = coordinator_new(5000000, 30, 1, 1, 1)?
    let wd = watchdog_new(93000, 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "t_noop_pg", 93000)?
    let mut res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_noop_write_guard_server(srv, ch)
        res = run_agent_worker_route("t_noop", "w1", r, "k", dir, "", [], false, false, false, "", 1, "Update note.txt", [], 15, 75, coord, wd, tr)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let (rr, _) = res?
    assert rr.status == "submitted"
    assert rr.accepted_mutations == 1
    assert rep == "noop=true warn10=true block11=true"
}

test "progress_guard never blocks polyglot verification or verify scripts" {
    assert is_verification_run_cmd("node", ["--test", "test/a.test.mjs"])
    assert is_verification_run_cmd("/tmp/verify_stage2a.sh", [])
    assert is_verification_run_cmd("bash", ["/tmp/verify_mage.sh"])
    assert is_verification_run_cmd("cargo", ["test"])
    assert is_verification_run_cmd("pytest", [])
    assert is_verification_run_cmd("go", ["test", "./..."])
    assert is_verification_run_cmd("RUSTFLAGS=-Dwarnings taskset -c 3 cargo test --release", [])
    assert is_verification_run_cmd("MAGIC_BENCH_STRICT=1 cargo build --release && git diff --check", [])
    assert is_verification_run_cmd("env FOO=1 timeout 30 magic build --release src/main.mg && git status", [])
    assert not is_verification_run_cmd("cargo test && cat src/main.mg", [])
    assert not is_verification_run_cmd("cat", ["src/main.mg"])
}

test "fast native tools: tool_search_fast, tool_find_files, tool_outline, and large-file write hint" with fs, exec, rand {
    let dir = f"/tmp/mage_workflow_tools_{rand_u64()}"
    fs_mkdir_all(f"{dir}/src")?
    fs_mkdir_all(f"{dir}/docs")?
    fs_write_text(f"{dir}/src/alpha.mg", "pub fn alpha_calc(x: i64) -> i64 {\n    return x + 1\n}\nstruct AlphaBox {\n    val: i64\n}\n")?
    fs_write_text(f"{dir}/src/beta.ts", "export interface BetaCfg {\n  name: string\n}\nexport function alpha_calc() { return 2 }\n")?
    fs_write_text(f"{dir}/docs/notes.md", "alpha_calc appears in docs too\n")?

    let (all_out, all_m, all_fs, all_bs) = tool_search_fast(dir, "alpha_calc", "", "", 50)?
    assert all_m == 3
    assert all_fs >= 3
    assert all_bs > 0
    assert all_out.contains("src/alpha.mg:1:")
    assert all_out.contains("src/beta.ts:4:")
    assert all_out.contains("docs/notes.md:1:")

    let (sub_out, sub_m, _, _) = tool_search_fast(dir, "alpha_calc", "src", "", 50)?
    assert sub_m == 2
    assert sub_out.contains("src/alpha.mg:1:")
    assert not sub_out.contains("docs/notes.md")

    let (glob_out, glob_m, _, _) = tool_search_fast(dir, "alpha_calc", "", "*.mg", 50)?
    assert glob_m == 1
    assert glob_out.contains("src/alpha.mg:1:")
    assert not glob_out.contains("beta.ts")

    let (zero_out, zero_m, _, _) = tool_search_fast(dir, "NONEXISTENT_TOKEN_999", "", "", 50)?
    assert zero_m == 0
    assert zero_out.contains("matches=0")

    assert tool_search_fast(dir, "alpha_calc", "../etc", "", 10).is_err()
    assert tool_search_fast(dir, "alpha_calc", "/etc/passwd", "", 10).is_err()

    let found_all = tool_find_files(dir, "", 100)?
    assert found_all.contains("src/alpha.mg")
    assert found_all.contains("src/beta.ts")
    assert found_all.contains("docs/notes.md")

    let found_mg = tool_find_files(dir, "*.mg", 100)?
    assert found_mg.contains("src/alpha.mg")
    assert not found_mg.contains("src/beta.ts")

    let found_sub = tool_find_files(dir, "beta", 100)?
    assert found_sub.contains("src/beta.ts")
    assert not found_sub.contains("src/alpha.mg")

    let out_mg = tool_outline(dir, "src/alpha.mg", 50)?
    assert out_mg.contains("L1: pub fn alpha_calc(x: i64) -> i64 {")
    assert out_mg.contains("L4: struct AlphaBox {")

    let out_ts = tool_outline(dir, "src/beta.ts", 50)?
    assert out_ts.contains("L1: export interface BetaCfg {")
    assert out_ts.contains("L4: export function alpha_calc() { return 2 }")

    assert tool_outline(dir, "../escape.mg", 10).is_err()

    let sb = StrBuf.new(4096)
    let mut ln: i64 = 1
    while ln <= 210 {
        sb.push(f"line_{ln}\n")
        ln += 1
    }
    let big_content = sb.to_str()
    let w1 = tool_write(dir, "big.txt", "", big_content)?
    assert not w1.contains("hint=prefer_edit_for_large_files")
    let rev1 = file_rev(big_content)
    let w_noop = tool_write(dir, "big.txt", rev1, big_content)?
    assert w_noop.contains("noop_write=true")
    assert not w_noop.contains("hint=prefer_edit_for_large_files")
    let w2 = tool_write(dir, "big.txt", rev1, big_content + "extra\n")?
    assert w2.contains("hint=prefer_edit_for_large_files")

    let small_w1 = tool_write(dir, "small.txt", "", "a\nb\n")?
    assert not small_w1.contains("hint=prefer_edit_for_large_files")
    let small_w2 = tool_write(dir, "small.txt", file_rev("a\nb\n"), "a\nc\n")?
    assert not small_w2.contains("hint=prefer_edit_for_large_files")
}

priv fn mock_readonly_nudge_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_nudge_at_7 = false
    let mut turn: i64 = 1
    while turn <= 8 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if turn == 7 and body.contains("You have spent 6 turns reading without editing owned files; write/edit now and verify with tests") {
            saw_nudge_at_7 = true
        }
        let mut resp = ""
        if turn <= 6 {
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"ro_{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"outline\",\"arguments\":\"{{\\\"path\\\":\\\"target.mg\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn == 7 {
            resp = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":[{"id":"w7","type":"function","function":{"name":"write","arguments":"{\"path\":\"target.mg\",\"content\":\"fn ok() -> i64 {\\n    return 7\\n}\\n\"}"}}]}}],"usage":{"prompt_tokens":120,"completion_tokens":20}}"#
        } else {
            resp = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":[{"id":"s8","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"done after nudge\"}"}}]}}],"usage":{"prompt_tokens":120,"completion_tokens":20}}"#
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"nudge7={saw_nudge_at_7}")
}

test "progress_guard injects turn-6 read-only nudge when owned_files non-empty and accepted_mutations == 0" with fs, net, exec, env, fake_clock(60000), async, rand {
    let dir = f"/tmp/mage_workflow_ro_nudge_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/target.mg", "fn ok() -> i64 {\n    return 1\n}\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "ro-mock",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "local_free",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_handle = trace_new_with_run_id(f"{dir}/.mage/trace.jsonl", "run_ro", 60000)?
    let coord = coordinator_new(500000, 20, 1, 1, 1)?
    let wd = watchdog_new(60000, 1, [], 90000, 180000)
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_readonly_nudge_server(srv, ch)
        res = run_agent_worker_route_with_jobs(
            "t_ro",
            "w1",
            route,
            false,
            route,
            "k",
            dir,
            "",
            ["target.mg"],
            false,
            true,
            false,
            "",
            1,
            "Update target.mg",
            [],
            10,
            75,
            coord,
            wd,
            trace_handle,
            mut job_reg,
            true
        )
        match res {
            Ok(tup) {
                if tup.0.turns < 8 {
                    let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
                }
            }
            Err(_) {
                let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
            }
        }
    }
    let rep = recv(ch)
    let (rr, _) = res?
    assert rr.status == "submitted"
    assert rr.accepted_mutations == 1
    assert rep == "nudge7=true"
}

test "read-root allowlists external directories for read search find_files outline while writes stay locked to owned_files" with fs, exec, env, fake_clock(150000), async, rand {
    let dir = f"/tmp/mage_workflow_readroot_{rand_u64()}"
    let ext = f"/tmp/mage_workflow_extrepo_{rand_u64()}"
    fs_mkdir_all(f"{dir}/src")?
    fs_mkdir_all(f"{ext}/pkg")?
    fs_write_text(f"{dir}/src/local.mg", "fn local_fn() -> i64 {\n    return 1\n}\n")?
    fs_write_text(f"{ext}/pkg/external.mg", "pub fn external_fn() -> i64 {\n    return 2\n}\n")?

    let roots = collect_read_roots([ext], [], dir)
    assert roots.len() == 1
    assert roots[0] == ext
    let saved = save_read_roots(dir, [ext])?
    assert saved == 1
    let loaded = load_read_roots(dir)
    assert loaded.len() == 1
    assert loaded[0] == ext

    let coord = coordinator_new(200000, 20, 1, 1, 1)?
    let mut revs: Map<str, str> = {}
    let read_calls: [ToolCall] = [
        ToolCall(id: "rr1", name: "read", input_json: f"{{\"path\":\"{ext}/pkg/external.mg\"}}"),
        ToolCall(id: "rr2", name: "outline", input_json: f"{{\"path\":\"{ext}/pkg/external.mg\"}}"),
        ToolCall(id: "rr3", name: "search", input_json: f"{{\"pattern\":\"external_fn\",\"path\":\"{ext}\"}}"),
        ToolCall(id: "rr4", name: "find_files", input_json: f"{{\"pattern\":\"{ext}/pkg/*.mg\"}}")
    ]
    let outs = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 1, read_calls, [], coord, mut revs, false, true, 0, 0)
    assert outs.len() == 4
    assert outs[0].ok
    assert outs[0].output.contains("external_fn")
    assert outs[1].ok
    assert outs[1].output.contains("L1:")
    assert outs[2].ok
    assert outs[2].output.contains("external_fn")
    assert outs[3].ok
    assert outs[3].output.contains("external.mg")

    let no_roots_dir = f"/tmp/mage_workflow_noroot_{rand_u64()}"
    fs_mkdir_all(f"{no_roots_dir}/src")?
    let block_calls: [ToolCall] = [
        ToolCall(id: "nb1", name: "read", input_json: f"{{\"path\":\"{ext}/pkg/external.mg\"}}")
    ]
    let mut revs2: Map<str, str> = {}
    let coord2 = coordinator_new(200000, 20, 1, 1, 1)?
    let blocked = execute_tool_batch_with_state(no_roots_dir, f"{no_roots_dir}/.mage/spill", 1, block_calls, [], coord2, mut revs2, false, true, 0, 0)
    assert blocked.len() == 1

    let mut revs3: Map<str, str> = {}
    let owned_write: [ToolCall] = [
        ToolCall(id: "ow1", name: "write", input_json: f"{{\"path\":\"{ext}/pkg/external.mg\",\"content\":\"fn x() -> i64 {{ return 9 }}\\n\"}}")
    ]
    let wout = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 2, owned_write, ["src/local.mg"], coord, mut revs3, true, false, 1, 0)
    assert wout.len() == 1
    assert not wout[0].ok
    assert wout[0].output.contains("owned_file_violation")
    assert fs_read_text(f"{ext}/pkg/external.mg")?.contains("return 2")
}

test "multi-hunk atomic edit applies sequentially on one revision check and rolls back on a bad hunk" with fs, exec, env, fake_clock(160000), async, rand {
    let dir = f"/tmp/mage_workflow_multihunk_{rand_u64()}"
    fs_mkdir_all(dir)?
    let original = "fn alpha() -> i64 {\n    return 1\n}\n\nfn beta() -> i64 {\n    return 2\n}\n"
    fs_write_text(f"{dir}/multi.mg", original)?
    let coord = coordinator_new(200000, 20, 1, 1, 1)?
    let rev = file_rev(original)

    let mut revs: Map<str, str> = {}
    let ok_calls: [ToolCall] = [
        ToolCall(
            id: "mh1",
            name: "edit",
            input_json: f"{{\"path\":\"multi.mg\",\"expected_rev\":\"{rev}\",\"edits\":[{{\"old_text\":\"return 1\",\"new_text\":\"return 11\"}},{{\"old_text\":\"return 2\",\"new_text\":\"return 22\"}}]}}"
        )
    ]
    let outs = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 1, ok_calls, ["multi.mg"], coord, mut revs, true, false, 1, 0)
    assert outs.len() == 1
    assert outs[0].ok
    assert outs[0].output.contains("hunks=2")
    let after = fs_read_text(f"{dir}/multi.mg")?
    assert after.contains("return 11")
    assert after.contains("return 22")
    assert not after.contains("return 1\n")
    assert not after.contains("return 2\n")

    let snapshot = after
    let rev2 = file_rev(snapshot)
    let mut revs2: Map<str, str> = {}
    let bad_calls: [ToolCall] = [
        ToolCall(
            id: "mh2",
            name: "edit",
            input_json: f"{{\"path\":\"multi.mg\",\"expected_rev\":\"{rev2}\",\"edits\":[{{\"old_text\":\"return 11\",\"new_text\":\"return 111\"}},{{\"old_text\":\"NO_SUCH_TEXT_999\",\"new_text\":\"nope\"}}]}}"
        )
    ]
    let bad_outs = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 2, bad_calls, ["multi.mg"], coord, mut revs2, true, false, 2, 0)
    assert bad_outs.len() == 1
    assert not bad_outs[0].ok
    assert bad_outs[0].output.contains("atomic rollback")
    assert fs_read_text(f"{dir}/multi.mg")? == snapshot
}

test "identical-call loop detector blocks only repeated identical calls while distinct reads stay allowed" with fs, exec, env, fake_clock(170000), async, rand {
    let dir = f"/tmp/mage_workflow_loopdet_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/a.txt", "alpha\n")?
    fs_write_text(f"{dir}/b.txt", "beta\n")?
    fs_write_text(f"{dir}/c.txt", "gamma\n")?

    let g0 = repeat_call_guard_new()
    let k = make_repeat_call_key("read", "{\"path\":\"a.txt\"}")
    let mut g = g0
    assert repeat_call_guard_note(mut g, k) == 1
    assert repeat_call_guard_note(mut g, k) == 2
    assert not repeat_call_is_blocked(2)
    assert repeat_call_guard_note(mut g, k) == 3
    assert repeat_call_is_blocked(3)
    assert make_repeat_call_key("read", "{\"path\":\"b.txt\"}") != k

    let coord = coordinator_new(200000, 20, 1, 1, 1)?
    let mut revs: Map<str, str> = {}
    let distinct: [ToolCall] = [
        ToolCall(id: "d1", name: "read", input_json: "{\"path\":\"a.txt\"}"),
        ToolCall(id: "d2", name: "read", input_json: "{\"path\":\"b.txt\"}"),
        ToolCall(id: "d3", name: "read", input_json: "{\"path\":\"c.txt\"}")
    ]
    let douts = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 1, distinct, [], coord, mut revs, false, true, 0, 0)
    assert douts.len() == 3
    assert douts[0].ok
    assert douts[1].ok
    assert douts[2].ok
    assert not douts[0].output.contains("identical_call_loop")

    let repeated: [ToolCall] = [
        ToolCall(id: "r1", name: "read", input_json: "{\"path\":\"a.txt\"}"),
        ToolCall(id: "r2", name: "read", input_json: "{\"path\":\"a.txt\"}"),
        ToolCall(id: "r3", name: "read", input_json: "{\"path\":\"a.txt\"}")
    ]
    let mut revs2: Map<str, str> = {}
    let routs = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 2, repeated, [], coord, mut revs2, false, true, 0, 0)
    assert routs.len() == 3
    assert routs[0].ok
    assert routs[1].ok
    assert not routs[2].ok
    assert routs[2].output.contains("identical_call_loop")
    assert repeat_call_guard_message("read", "{\"path\":\"a.txt\"}", 3).contains("identical_call_loop")
    assert read_turn_soft_hint("read").contains("advisory")
}

import std/http as http
import ../src/main
import ../src/tools
import ../src/adapters
import ../src/provider
import ../src/config
import ../src/session
import ../src/coordinator
import ../src/trace
import ../src/watchdog
import ../src/jobs
import ../src/tui
import ../src/lsp
import ../src/mcp
import ../src/plugins

test "v050 fast native tools: tool_search_fast, tool_find_files, tool_outline, and large-file write hint" with fs, exec, rand {
    let dir = f"/tmp/mage_v050_tools_{rand_u64()}"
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

test "v050 throughput routing and peer-review reasoning effort in both adapters and provider" {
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

test "v050 unlimited turns defaults and supervisor decision parser" {
    let it = parse_cli_intent(["implement feature"])?
    assert it.max_turns == 0
    assert not it.max_turns_explicit

    let it_zero = parse_cli_intent(["--max-turns", "0", "implement feature"])?
    assert it_zero.max_turns == 0
    assert it_zero.max_turns_explicit

    let rec = parse_team_recipe(r#"{"tasks":[{"id":"t1","prompt":"work"}]}"#)?
    assert rec.max_turns_per_worker == 0

    let coord = coordinator_new(100000, 0, 2, 2, 2)?
    let snap = coord_snapshot(coord)
    assert snap.cap_units == 100000

    assert not should_run_supervisor_checkin(10, 20, 20)
    assert not should_run_supervisor_checkin(0, 0, 20)
    assert not should_run_supervisor_checkin(0, 19, 20)
    assert should_run_supervisor_checkin(0, 20, 20)
    assert should_run_supervisor_checkin(0, 40, 20)

    let (a1, g1) = parse_supervisor_decision(r#"{"action":"continue","guidance":"keep editing"}"#)
    assert a1 == "continue" and g1 == "keep editing"

    let (a2, g2) = parse_supervisor_decision(r#"```json
{"action":"handover","guidance":"summarize and finish"}
```"#)
    assert a2 == "handover" and g2 == "summarize and finish"

    let (a3, g3) = parse_supervisor_decision(r#"{"action":"stop","guidance":"stuck loop"}"#)
    assert a3 == "stop" and g3 == "stuck loop"

    let (a4, g4) = parse_supervisor_decision("not valid json at all")
    assert a4 == "continue" and g4 == ""

    let (a5, g5) = parse_supervisor_decision(r#"{"action":"bogus","guidance":"ignored"}"#)
    assert a5 == "continue" and g5 == ""
}

priv fn mock_supervisor_handover_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_sup_checkin = false
    let mut saw_sup_reasoning_low = false
    let mut saw_handover_msg = false
    let mut req_no: i64 = 1
    while req_no <= 25 {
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
        if body.contains("Periodic supervisor check-in at turn 20") {
            saw_sup_checkin = true
            if body.contains("\"reasoning\":{\"effort\":\"low\"}") {
                saw_sup_reasoning_low = true
            }
            let sup_resp = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"{\"action\":\"handover\",\"guidance\":\"Compact and submit now.\"}"}}],"usage":{"prompt_tokens":80,"completion_tokens":20}}"#
            let _ = http_respond(conn, 200, "application/json", sup_resp)
        } else if req_no <= 19 {
            let r_rd = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"c_{req_no}\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"path\\\":\\\"note.txt\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
            let _ = http_respond(conn, 200, "application/json", r_rd)
        } else if req_no == 20 {
            let r_wr = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":[{"id":"c_20","type":"function","function":{"name":"write","arguments":"{\"path\":\"note.txt\",\"content\":\"updated_v050\\n\"}"}}]}}],"usage":{"prompt_tokens":120,"completion_tokens":25}}"#
            let _ = http_respond(conn, 200, "application/json", r_wr)
        } else {
            if body.contains("[supervisor handover]") and body.contains("Compact and submit now.") {
                saw_handover_msg = true
            }
            let r_sub = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","content":"","tool_calls":[{"id":"c_21","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"finished after handover\"}"}}]}}],"usage":{"prompt_tokens":90,"completion_tokens":20}}"#
            let _ = http_respond(conn, 200, "application/json", r_sub)
            break
        }
        req_no += 1
    }
    send(report_ch, f"checkin={saw_sup_checkin} reasoning_low={saw_sup_reasoning_low} handover={saw_handover_msg}")
}

test "v050 live e2e unlimited turns with mock supervisor handover compacts history and finishes cleanly" with fs, net, exec, env, fake_clock(50000), async, rand {
    let dir = f"/tmp/mage_v050_sup_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "sup-mock",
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
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_sup", 50000)?
    let coord = coordinator_new(500000, 0, 1, 1, 1)?
    let wd = watchdog_new(50000, 1, [], 90000, 180000)
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_supervisor_handover_server(srv, ch)
        res = run_agent_worker_route_with_jobs(
            "t_sup",
            "w1",
            route,
            false,
            route,
            "k",
            dir,
            "",
            [],
            true,
            false,
            false,
            "",
            1,
            "Read and update note.txt then submit.",
            [],
            0,
            75,
            coord,
            wd,
            trace_handle,
            mut job_reg,
            true
        )
        match res {
            Ok(tup) {
                if tup.0.turns < 21 {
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
    assert rr.turns == 21
    assert rr.submission == "finished after handover"
    assert rep.contains("checkin=true")
    assert rep.contains("reasoning_low=true")
    assert rep.contains("handover=true")
    assert fs_read_text(f"{dir}/note.txt")?.contains("updated_v050")
    let tr = fs_read_text(trace_path)?
    assert tr.contains("supervisor_checkin")
    assert tr.contains("action=handover")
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

test "v050 progress_guard injects turn-6 read-only nudge when owned_files non-empty and accepted_mutations == 0" with fs, net, exec, env, fake_clock(60000), async, rand {
    let dir = f"/tmp/mage_v050_ro_nudge_{rand_u64()}"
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

priv fn mock_supervisor_stop_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_checkin = false
    let mut req_no: i64 = 1
    while req_no <= 30 {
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
        if body.contains("Periodic supervisor check-in at turn 20") {
            saw_checkin = true
            let sup_resp = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"{\"action\":\"stop\",\"guidance\":\"wrap up now\"}"}}],"usage":{"prompt_tokens":80,"completion_tokens":20}}"#
            let _ = http_respond(conn, 200, "application/json", sup_resp)
            break
        }
        let r_rd = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"c_{req_no}\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"path\\\":\\\"note.txt\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        let _ = http_respond(conn, 200, "application/json", r_rd)
        req_no += 1
    }
    send(report_ch, f"checkin={saw_checkin}")
}

test "v050 supervisor checkin charges coordinator budget and increments cost and turns" with fs, net, exec, env, fake_clock(90000), async, rand {
    let dir = f"/tmp/mage_v050_supcost_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "sup-cost",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_supcost", 90000)?
    let coord = coordinator_new(500000000, 0, 1, 1, 1)?
    let wd = watchdog_new(90000, 1, [], 90000, 180000)
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_supervisor_stop_server(srv, ch)
        res = run_agent_worker_route_with_jobs(
            "t_supcost",
            "w1",
            route,
            false,
            route,
            "k",
            dir,
            "",
            [],
            true,
            false,
            false,
            "",
            1,
            "Read note.txt repeatedly.",
            [],
            0,
            75,
            coord,
            wd,
            trace_handle,
            mut job_reg,
            true
        )
        match res {
            Ok(tup) {
                if tup.0.turns < 20 {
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
    assert rr.status == "supervisor_stopped"
    assert rr.turns == 20
    assert rep == "checkin=true"
    assert rr.cost_micro_usd > 0
    assert rr.unknown_cost_turns == 0
    let snap = coord_snapshot(coord)
    assert snap.turns_used == 21
    assert snap.remaining_units < snap.cap_units
    let tr = fs_read_text(trace_path)?
    assert tr.contains("supervisor_checkin")
    assert tr.contains("action=stop")
}

test "v050 supervisor checkin stops cleanly when coordinator turn budget is exhausted" with fs, net, exec, env, fake_clock(95000), async, rand {
    let dir = f"/tmp/mage_v050_supdeny_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "sup-deny",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_handle = trace_new_with_run_id(f"{dir}/.mage/trace.jsonl", "run_supdeny", 95000)?
    let coord = coordinator_new(500000000, 20, 1, 1, 1)?
    let wd = watchdog_new(95000, 1, [], 90000, 180000)
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_supervisor_stop_server(srv, ch)
        res = run_agent_worker_route_with_jobs(
            "t_supdeny",
            "w1",
            route,
            false,
            route,
            "k",
            dir,
            "",
            [],
            true,
            false,
            false,
            "",
            1,
            "Read note.txt repeatedly.",
            [],
            0,
            75,
            coord,
            wd,
            trace_handle,
            mut job_reg,
            true
        )
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let (rr, _) = res?
    assert rr.status == "max_turns_reached"
    assert rr.turns == 20
    let _ = rep
    let snap = coord_snapshot(coord)
    assert snap.turns_used == 20
}

test "v050 unlimited max_turns zero accepted by repair validator and coordinator turn limit helper" {
    let ok_zero = repair_effective_max_turns(3, 2, 0)?
    assert ok_zero == 0
    let ok_neg = repair_effective_max_turns(3, 2, -5)?
    assert ok_neg == 0
    let ok_pos = repair_effective_max_turns(3, 2, 7)?
    assert ok_pos == 7
    assert repair_effective_max_turns(0, 2, 5).is_err()
    assert repair_effective_max_turns(3, 0, 5).is_err()

    assert repair_coord_turn_limit(3, 4, 0) == 1000000
    assert repair_coord_turn_limit(3, 4, 2) == max(3 * 4 * (2 + 6) * 2, 1)

    assert coord_turn_limit_for_max_turns(0, 2) == 1000000
    assert coord_turn_limit_for_max_turns(-3, 2) == 1000000
    assert coord_turn_limit_for_max_turns(5, 2) == 10
    assert coord_turn_limit_for_max_turns(1, 2) == 2
    assert coord_turn_limit_for_max_turns(1, 0) == 1

    let c_unlimited = coordinator_new(100000, coord_turn_limit_for_max_turns(0, 2), 1, 1, 1)?
    let snap = coord_snapshot(c_unlimited)
    assert snap.turns_used == 0
}

test "v050 extension tool schemas and tool call payloads increase preflight budget reservation" with fs, exec, env, net, fake_clock(96000), rand {
    let dir = f"/tmp/mage_v050_schema_{rand_u64()}"
    fs_mkdir_all(f"{dir}/.mage/tools")?

    let sb = StrBuf.new(65536)
    let mut i: i64 = 0
    while i < 400 {
        sb.push(f"\"field_{i}\":{{\"type\":\"string\",\"description\":\"field number {i} for the big mcp tool schema\"}},")
        i += 1
    }
    let big_schema = f"{{\"type\":\"object\",\"properties\":{{{sb.to_str()}\"last\":{{\"type\":\"string\"}}}}}}"
    assert big_schema.len() > 20000

    fs_write_text(
        f"{dir}/.mage/tools/01_big.json",
        f"{{\"name\":\"big_mcp_tool\",\"description\":\"Big MCP style plugin tool with a very large schema\",\"command\":\"/bin/echo\",\"args\":[],\"schema\":{big_schema},\"timeout_ms\":1000,\"allow_mutation\":false}}"
    )?

    let (plug_reg, mcp_servers) = load_workspace_extensions(dir)
    assert plug_reg.tools.len() == 1
    let no_srv: [McpServerConfig] = []
    let ext_tools = route_tools_with_extensions(false, plug_reg, no_srv)
    let base_tools = canonical_tool_specs()
    assert ext_tools.len() == base_tools.len() + 1

    let base_chars = canonical_tools_schema_chars(base_tools)
    let ext_chars = canonical_tools_schema_chars(ext_tools)
    assert ext_chars > base_chars + 20000

    let msgs = [CanonicalMessage(role: "user", content: "do the work", tool_call_id: "", tool_calls: [], continuation: [])]
    let sys_len = canonical_system_prompt().len()
    let payload = canonical_messages_payload_chars(msgs)
    let route = ModelRoute(
        name: "schema-route",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: "https://api.openai.com/v1/chat/completions",
        api_key_env: "OPENAI_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 30000
    )
    let (base_hold, _) = estimate_worst_case_route_micro_usd(route, sys_len + base_chars + payload, 16384)
    let (ext_hold, _) = estimate_worst_case_route_micro_usd(route, sys_len + ext_chars + payload, 16384)
    assert base_hold > 0
    assert ext_hold > base_hold

    let small_call = [CanonicalMessage(
        role: "assistant",
        content: "",
        tool_call_id: "",
        tool_calls: [ToolCall(id: "c1", name: "write", input_json: "{}")],
        continuation: []
    )]
    let big_args_sb = StrBuf.new(8192)
    let mut j: i64 = 0
    while j < 200 {
        big_args_sb.push("0123456789")
        j += 1
    }
    let big_call = [CanonicalMessage(
        role: "assistant",
        content: "",
        tool_call_id: "",
        tool_calls: [ToolCall(id: "c1", name: "write", input_json: f"{{\"content\":\"{big_args_sb.to_str()}\"}}")],
        continuation: []
    )]
    let small_payload = canonical_messages_payload_chars(small_call)
    let big_payload = canonical_messages_payload_chars(big_call)
    assert big_payload > small_payload + 1500
    let (call_hold_small, _) = estimate_worst_case_route_micro_usd(route, sys_len + base_chars + small_payload, 16384)
    let (call_hold_big, _) = estimate_worst_case_route_micro_usd(route, sys_len + base_chars + big_payload, 16384)
    assert call_hold_big > call_hold_small
    let _ = mcp_servers
}

test "v050 trace span attribution records actual non-zero duration_ms and total_ms on peer_review and refinery_merge" with fs, fake_clock(70000), rand {
    let path = f"/tmp/mage_v050_trace_{rand_u64()}.jsonl"
    let handle = trace_new_with_run_id(path, "run_span_v050", 70000)?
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

test "v050 live fail_closed pre_tool hook, plugin tool execution, lsp_info, and REPL slash commands plus TUI status bar" with fs, exec, env, fake_clock(80000), async, rand {
    let dir = f"/tmp/mage_v050_ext_{rand_u64()}"
    let spill = f"{dir}/.mage/spill"
    fs_mkdir_all(f"{dir}/.mage/tools")?
    fs_mkdir_all(f"{dir}/.mage/hooks")?
    fs_mkdir_all(spill)?
    fs_write_text(f"{dir}/demo.mg", "fn demo() -> i64 {\n    return 1\n}\n")?

    let blocker_sh = f"{dir}/block_run.sh"
    fs_write_text(blocker_sh, "#!/bin/sh\nBODY=$(cat)\ncase \"$BODY\" in\n  *'\"tool\":\"run\"'*) echo 'policy_denied_run' >&2; exit 2 ;;\nesac\nexit 0\n")?
    fs_chmod(blocker_sh, 493)?

    fs_write_text(
        f"{dir}/.mage/hooks/01_guard.json",
        f"{{\"event\":\"pre_tool\",\"name\":\"deny_run\",\"command\":\"{blocker_sh}\",\"args\":[],\"timeout_ms\":5000,\"fail_closed\":true}}"
    )?

    let echo_tool_sh = f"{dir}/plug_echo.sh"
    fs_write_text(echo_tool_sh, "#!/bin/sh\nBODY=$(cat)\nprintf 'plugin_ok:%s:%s' \"$MAGE_TOOL_NAME\" \"$BODY\"\n")?
    fs_chmod(echo_tool_sh, 493)?

    fs_write_text(
        f"{dir}/.mage/tools/01_echo.json",
        f"{{\"name\":\"custom_echo\",\"description\":\"Echo plugin tool\",\"command\":\"{echo_tool_sh}\",\"args\":[],\"schema\":{{\"type\":\"object\",\"properties\":{{\"msg\":{{\"type\":\"string\"}}}}}},\"timeout_ms\":5000,\"allow_mutation\":false}}"
    )?

    fs_write_text(
        f"{dir}/.mage/config.toml",
        "[mcp.local_srv]\ntransport = \"stdio\"\ncmd = \"/bin/cat\"\ntimeout_ms = 5000\n"
    )?

    let coord = coordinator_new(100000, 20, 2, 2, 2)?
    let calls = [
        ToolCall(id: "c_blk", name: "run", input_json: r#"{"cmd":"echo should_not_run"}"#),
        ToolCall(id: "c_plg", name: "custom_echo", input_json: r#"{"msg":"hello_v050"}"#),
        ToolCall(id: "c_lsp", name: "lsp_info", input_json: r#"{"path":"demo.mg","action":"detect"}"#),
        ToolCall(id: "c_out", name: "outline", input_json: r#"{"path":"demo.mg"}"#)
    ]
    let outs = execute_tool_batch(dir, spill, 1, calls, coord)
    assert outs.len() == 4
    assert not outs[0].ok
    assert outs[0].output.contains("hook_blocked(deny_run)")
    assert outs[0].output.contains("policy_denied_run")

    assert outs[1].ok
    assert outs[1].output.contains("plugin_ok:custom_echo:")
    assert outs[1].output.contains("hello_v050")

    assert outs[2].ok
    assert outs[2].output.contains("lang=magic")
    assert outs[2].output.contains("bin=magic")

    assert outs[3].ok
    assert outs[3].output.contains("L1: fn demo() -> i64 {")

    let env_map: Map<str, str> = {}
    let _ = exec_run_ex("git", ["init"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["config", "user.name", "test"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["config", "user.email", "test@local"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["add", "demo.mg"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["commit", "-m", "init"], dir, env_map, "", 10000)?
    fs_write_text(f"{dir}/demo.mg", "fn demo() -> i64 {\n    return 99\n}\n")?

    let (plug_reg, mcp_servers) = load_workspace_extensions(dir)
    assert plug_reg.tools.len() == 1
    assert plug_reg.hooks.len() == 1
    assert mcp_servers.len() == 1
    assert mcp_servers[0].name == "local_srv"

    let dummy_route = default_single_route("https://openrouter.ai/api/v1/chat/completions", "OPENROUTER_API_KEY", "deepseek/v3")
    let (a_diff, out_diff) = repl_handle_slash_command("/diff", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_diff == "handled"
    assert out_diff.contains("--- a/demo.mg")
    assert out_diff.contains("-    return 1")
    assert out_diff.contains("+    return 99")

    let (a_lsp, out_lsp) = repl_handle_slash_command("/lsp demo.mg", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_lsp == "handled"
    assert out_lsp.contains("lang=magic")

    let (a_mcp, out_mcp) = repl_handle_slash_command("/mcp", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_mcp == "handled"
    assert out_mcp.contains("local_srv")

    let (a_plg, out_plg) = repl_handle_slash_command("/plugins", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_plg == "handled"
    assert out_plg.contains("custom_echo")
    assert out_plg.contains("deny_run")

    let (a_cmp, out_cmp) = repl_handle_slash_command("/complete /p", dir, dummy_route, 2, 4, "completed", plug_reg, mcp_servers, false)
    assert a_cmp == "handled"
    assert out_cmp.contains("/plugins")

    let bar_plain = tui_render_status_bar(TuiStatus(
        route_name: "openrouter",
        model: "deepseek/v3",
        turns: 3,
        input_tokens: 1500,
        output_tokens: 400,
        cache_hit_pct: 60,
        cost_micro_usd: 2500,
        active_workers: 1,
        phase: "completed",
        elapsed_ms: 420,
        width: 120
    ), false)
    assert bar_plain.contains("[completed]")
    assert bar_plain.contains("openrouter/deepseek/v3")
    assert bar_plain.contains("3t")
    assert bar_plain.contains("$0.0025")
    assert tui_visible_len(bar_plain) == bar_plain.len()

    let (pwd_rc, pwd_out, _) = exec_run("pwd", [], "", 5000)?
    assert pwd_rc == 0
    let repo_root = pwd_out.trim()
    let bin = f"{repo_root}/mage"
    let mut repl_env: Map<str, str> = {}
    repl_env.set("NO_COLOR", "1")
    let (rc, rout, rerr) = if fs_exists(bin)? {
        exec_run_ex(bin, ["repl", "--dir", dir], dir, repl_env, "/diff\n/lsp demo.mg\n/mcp\n/plugins\n/complete /d\n/exit\n", 10000)?
    } else {
        exec_run_ex(resolve_magic_bin(), ["run", f"{repo_root}/src/main.mg", "--", "repl", "--dir", dir], dir, repl_env, "/diff\n/lsp demo.mg\n/mcp\n/plugins\n/complete /d\n/exit\n", 15000)?
    }
    assert rc == 0
    assert rerr == "" or not rerr.contains("panic")
    assert rout.contains("interactive session")
    assert rout.contains("+    return 99")
    assert rout.contains("lang=magic")
    assert rout.contains("local_srv")
    assert rout.contains("custom_echo")
    assert rout.contains("/diff")
    assert tui_visible_len(rout) == rout.len()
}

test "v051 ambiguous_transport never triggers automatic POST replay while confirmed pre-gen 429 and 503 still retry" {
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

test "v050 preflight ctx_chars is byte exact against the serialized adapter payload including tool result ids and json escaping" {
    let route = ModelRoute(
        name: "preflight-route",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: "https://api.openai.com/v1/chat/completions",
        api_key_env: "OPENAI_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 30000
    )
    let tools = canonical_tool_specs()
    let sys = canonical_system_prompt()

    let short_id = "c1"
    let long_id = "call_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    let short_msgs = [
        CanonicalMessage(role: "user", content: "read note.txt", tool_call_id: "", tool_calls: [], continuation: []),
        CanonicalMessage(role: "assistant", content: "", tool_call_id: "", tool_calls: [ToolCall(id: short_id, name: "read", input_json: "{\"path\":\"note.txt\"}")], continuation: []),
        CanonicalMessage(role: "tool", content: "ok", tool_call_id: short_id, tool_calls: [], continuation: [])
    ]
    let long_msgs = [
        CanonicalMessage(role: "user", content: "read note.txt", tool_call_id: "", tool_calls: [], continuation: []),
        CanonicalMessage(role: "assistant", content: "", tool_call_id: "", tool_calls: [ToolCall(id: long_id, name: "read", input_json: "{\"path\":\"note.txt\"}")], continuation: []),
        CanonicalMessage(role: "tool", content: "ok", tool_call_id: long_id, tool_calls: [], continuation: [])
    ]
    let req_short = TurnRequest(
        system_prompt: sys,
        messages: short_msgs,
        tools: tools,
        max_tokens: 4096,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let req_long = TurnRequest(
        system_prompt: sys,
        messages: long_msgs,
        tools: tools,
        max_tokens: 4096,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let p_short = build_adapter_request_body(route, req_short)?
    let p_long = build_adapter_request_body(route, req_long)?
    assert json_valid(p_short)
    assert json_valid(p_long)
    let ctx_short = preflight_ctx_chars(route, Ok(p_short), req_short)
    let ctx_long = preflight_ctx_chars(route, Ok(p_long), req_long)
    assert ctx_short == p_short.len()
    assert ctx_long == p_long.len()
    assert ctx_long > ctx_short
    assert p_long.contains(long_id)
    let short_approx = sys.len() + canonical_tools_schema_chars(tools) + canonical_messages_payload_chars(short_msgs)
    assert ctx_short > short_approx

    let quote_sb = StrBuf.new(2048)
    let mut qi: i64 = 0
    while qi < 500 {
        quote_sb.push("\"")
        qi += 1
    }
    let esc_msgs = [CanonicalMessage(role: "user", content: f"x{quote_sb.to_str()}y", tool_call_id: "", tool_calls: [], continuation: [])]
    let req_esc = TurnRequest(
        system_prompt: sys,
        messages: esc_msgs,
        tools: tools,
        max_tokens: 4096,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let p_esc = build_adapter_request_body(route, req_esc)?
    assert json_valid(p_esc)
    let ctx_esc = preflight_ctx_chars(route, Ok(p_esc), req_esc)
    assert ctx_esc == p_esc.len()
    let esc_approx = sys.len() + canonical_tools_schema_chars(tools) + canonical_messages_payload_chars(esc_msgs)
    assert ctx_esc > esc_approx + 400

    let fallback_ctx = preflight_ctx_chars(route, Err("serialize_failed"), req_short)
    let raw_chars = sys.len() + canonical_tools_raw_chars(tools) + canonical_messages_raw_chars(short_msgs)
    assert fallback_ctx == 2 * raw_chars + 1024
    assert fallback_ctx > raw_chars
}

priv fn mock_soft_timeout_check_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut calls: i64 = 0
    while calls < 5 {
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
        if body.contains("Soft-timeout health check") {
            calls += 1
            let resp = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"{\"decision\":\"WRAP_UP\",\"reason\":\"budget check\",\"extend_s\":60}"}}],"usage":{"prompt_tokens":120,"completion_tokens":40}}"#
            let _ = http_respond(conn, 200, "application/json", resp)
        } else {
            let _ = http_respond(conn, 400, "application/json", "{\"error\":\"unexpected_request\"}")
        }
    }
    send(report_ch, f"calls={calls}")
}

test "v050 soft-timeout supervisor charges coordinator budget and emits llm_turn trace" with fs, net, exec, env, fake_clock(96000), async, rand {
    let dir = f"/tmp/mage_v050_softchk_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "soft-chk",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_softchk", 96000)?
    let bmode = parse_billing_mode("api_metered")
    let check_prompt = f"Soft-timeout health check at elapsed_s=5, turns=3/0, mutations=1, cost_micro_usd=0, active_jobs=0. Decide whether the worker is making productive progress or stuck. Reply ONLY with JSON: {{\"decision\":\"CONTINUE\"|\"WRAP_UP\"|\"ABORT_STUCK\",\"reason\":\"short reason\",\"extend_s\":120}}."
    let chk_req = TurnRequest(
        system_prompt: "You are a concise supervisor deciding whether a running coding session should CONTINUE, WRAP_UP, or ABORT_STUCK. Output strict JSON only.",
        messages: [CanonicalMessage(role: "user", content: check_prompt, tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 256,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: dir
    )

    let coord = coordinator_new(500000000, 0, 1, 1, 1)?
    let coord2 = coordinator_new(500000000, 3, 1, 1, 1)?
    let mut exhausted: i64 = 0
    while exhausted < 3 {
        match coord_acquire_provider_turn_for_mode(coord2, bmode, 1, 1000) {
            Ok(tup) {
                let (l2, _, _) = tup
                match coord_settle_provider_turn_ex(coord2, move l2, 0, false) {
                    Ok(_) {
                        exhausted += 1
                    }
                    Err(_) {
                        exhausted += 3
                    }
                }
            }
            Err(_) {
                exhausted += 3
            }
        }
    }
    let mut res: Result<SoftTimeoutCheckOutcome, str> = Err("uninit")
    let mut res_denied: Result<SoftTimeoutCheckOutcome, str> = Err("uninit")
    scope {
        spawn mock_soft_timeout_check_server(srv, ch)
        res = perform_soft_timeout_supervisor_check(coord, bmode, route, "k", chk_req, 0, 5000, trace_handle, "t_soft", "w1", 3)
        res_denied = perform_soft_timeout_supervisor_check(coord2, bmode, route, "k", chk_req, 0, 5000, trace_handle, "t_soft_deny", "w2", 3)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let oc = res?
    assert rep == "calls=1"
    assert oc.ok
    assert oc.decision == "WRAP_UP"
    assert oc.reason == "budget check"
    assert oc.extend_s == 60
    assert oc.input_tokens == 120
    assert oc.output_tokens == 40
    assert oc.pricing_known
    assert oc.cost_micro_usd > 0
    assert oc.ctx_chars > 0
    let snap = coord_snapshot(coord)
    assert snap.turns_used == 1
    assert snap.remaining_units < snap.cap_units

    let denied = res_denied.is_err()
    assert denied
    match res_denied {
        Ok(_) {
            assert false
        }
        Err(reason) {
            assert reason == "max_turns_reached"
        }
    }
    let snap2 = coord_snapshot(coord2)
    assert snap2.turns_used == 3
    assert snap2.remaining_units == snap2.cap_units

    let tr = fs_read_text(trace_path)?
    assert tr.contains("\"event\":\"llm_turn\"")
    assert tr.contains("soft_timeout_check")
    assert tr.contains("\"outcome\":\"ok\"")
    assert tr.contains("soft_timeout_check_denied")
}

priv fn mock_429_any_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut calls: i64 = 0
    while calls < 5 {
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
        if body.len() > 0 {
            calls += 1
        }
        let _ = http_respond(conn, 429, "application/json", "{\"error\":{\"message\":\"rate limited\"}}")
    }
    send(report_ch, f"calls={calls}")
}

priv fn g1_hold_permit_until_release(coord: Mutex<Coordinator>, ready: chan<i64>, release: chan<i64>) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, 1000, 100) {
        Ok(tup) {
            let (lease, _, _) = tup
            send(ready, 1)
            let _ = recv(release)
            let _ = coord_refund_provider_turn(coord, move lease)
        }
        Err(_) => send(ready, 0)
    }
}

priv fn g1_hold_permit_then_release_after(coord: Mutex<Coordinator>, ready: chan<i64>, delay_ms: i64) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, 1000, 100) {
        Ok(tup) {
            let (lease, _, _) = tup
            send(ready, 1)
            sleep_ms(delay_ms)
            let _ = coord_refund_provider_turn(coord, move lease)
        }
        Err(_) => send(ready, 0)
    }
}

priv fn g1_supervisor_probe_real(
    coord: Mutex<Coordinator>,
    bmode: BillingMode,
    route: ModelRoute,
    trace_handle: TraceHandle,
    workdir: str,
    hard_ms: i64,
    done: chan<str>
) needs { net, exec, fs, clock, env, async } {
    let chk_req = TurnRequest(
        system_prompt: "You are a concise supervisor deciding whether a running coding session should CONTINUE or WRAP_UP.",
        messages: [CanonicalMessage(role: "user", content: "Soft-timeout health check at elapsed_s=0, turns=1/0, mutations=1, cost_micro_usd=0, active_jobs=0. Decide.", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 256,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: workdir
    )
    match perform_soft_timeout_supervisor_check(coord, bmode, route, "k", chk_req, hard_ms, 0, trace_handle, "t_g1_exp", "w2", 1) {
        Ok(oc) => send(done, f"ok:{oc.decision}"),
        Err(reason) => send(done, f"err:{reason}")
    }
}
test "v050 G1 soft-timeout supervisor refunds lease on confirmed pre-gen 429 and refuses to send after hard deadline expiry" with fs, net, exec, env, fake_clock(120000), async, rand {
    let dir = f"/tmp/mage_v050_g1_soft_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "g1-soft",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_g1_soft", 120000)?
    let bmode = parse_billing_mode("api_metered")
    let check_prompt = "Soft-timeout health check at elapsed_s=5, turns=1/0, mutations=1, cost_micro_usd=0, active_jobs=0. Decide."
    let chk_req = TurnRequest(
        system_prompt: "You are a concise supervisor deciding whether a running coding session should CONTINUE or WRAP_UP.",
        messages: [CanonicalMessage(role: "user", content: check_prompt, tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 256,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: dir
    )

    let coord = coordinator_new(500000000, 10, 1, 1, 1)?
    let mut res_429: Result<SoftTimeoutCheckOutcome, str> = Err("uninit")
    scope {
        spawn mock_429_any_server(srv, ch)
        res_429 = perform_soft_timeout_supervisor_check(coord, bmode, route, "k", chk_req, 0, 5000, trace_handle, "t_g1_429", "w1", 1)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    assert rep == "calls=1"
    let oc = res_429?
    assert not oc.ok
    assert oc.cost_micro_usd == 0
    assert oc.forfeited_micro_usd == 0
    let snap = coord_snapshot(coord)
    assert snap.spent_units == 0
    assert snap.total_forfeited_units == 0
    assert snap.total_refunds == 1
    assert snap.reserved_units == 0
    assert snap.provider_inflight == 0
    assert snap.turns_used == 0

    let coord_zero = coordinator_new(500000000, 10, 1, 1, 1)?
    let mut res_zero: Result<SoftTimeoutCheckOutcome, str> = Err("uninit")
    res_zero = perform_soft_timeout_supervisor_check(coord_zero, bmode, route, "k", chk_req, 500, 500, trace_handle, "t_g1_zero", "w3", 1)
    assert res_zero.is_err()
    match res_zero {
        Ok(_) {
            assert false
        }
        Err(reason) {
            assert reason == "hard_timeout"
        }
    }
    let snap_zero = coord_snapshot(coord_zero)
    assert snap_zero.turns_used == 0
    assert snap_zero.reserved_units == 0
    assert snap_zero.provider_inflight == 0

    let tr = fs_read_text(trace_path)?
    assert tr.contains("\"event\":\"llm_turn\"")
    assert tr.contains("\"outcome\":\"error\"")
    assert not tr.contains("soft_timeout_check_denied")
}

test "v050 G1 soft-timeout supervisor refuses to send when the hard deadline expires while waiting for a permit" with fs, net, exec, env, fake_clock(140000), async, rand {
    let dir = f"/tmp/mage_v050_g1_wait_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "g1-wait",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_g1_wait", 140000)?
    let sub_mode = parse_billing_mode("subscription")
    let coord_wait = coordinator_new(500000000, 10, 1, 1, 1)?
    let ready: chan<i64> = chan(1)
    let done: chan<str> = chan(1)
    let mut probe_out = ""

    scope {
        spawn mock_429_any_server(srv, ch)
        spawn g1_hold_permit_then_release_after(coord_wait, ready, 400)
        let got = recv(ready)
        assert got == 1
        spawn g1_supervisor_probe_real(coord_wait, sub_mode, route, trace_handle, dir, 100, done)
        probe_out = recv(done)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    assert rep == "calls=0"
    assert probe_out == "err:hard_timeout"
    let snap_wait = coord_snapshot(coord_wait)
    assert snap_wait.spent_units == 0
    assert snap_wait.total_refunds == 1
    assert snap_wait.total_forfeited_units == 0
    assert snap_wait.reserved_units == 0
    assert snap_wait.provider_inflight == 0
    assert snap_wait.turns_used == 0
    let tr_wait = fs_read_text(trace_path)?
    assert tr_wait.contains("soft_timeout_check_denied")
    assert tr_wait.contains("hard_timeout_after_wait")
    assert not tr_wait.contains("\"event\":\"llm_turn\"")
}

test "v050 G4 reserved preflight payload is byte identical to the transmitted wire bytes for streaming openai and anthropic" with fs, net, exec, env, fake_clock(130000), async, rand {
    let dir = f"/tmp/mage_v050_g4_wire_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_g4_wire", 130000)?
    let tools = canonical_tool_specs()
    let sys = canonical_system_prompt()
    let msgs = [CanonicalMessage(role: "user", content: "read note.txt please", tool_call_id: "", tool_calls: [], continuation: [])]
    let ignore = ["slowprov", "deadprov"]

    let or_route = ModelRoute(
        name: "g4-openrouter",
        protocol: "openrouter",
        provider: "openrouter",
        model: "deepseek/deepseek-v3.2",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 512,
        timeout_ms: 15000
    )
    let ant_route = ModelRoute(
        name: "g4-anthropic",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-sonnet-4-5",
        base_url: f"http://127.0.0.1:{port}/v1/messages",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 512,
        timeout_ms: 15000
    )
    let or_req = TurnRequest(
        system_prompt: sys,
        messages: msgs,
        tools: tools,
        max_tokens: 512,
        timeout_ms: 15000,
        stream: true,
        provider_ignore: ignore,
        workdir: dir
    )
    let or_nonstream_req = TurnRequest(
        system_prompt: sys,
        messages: msgs,
        tools: tools,
        max_tokens: 512,
        timeout_ms: 15000,
        stream: false,
        provider_ignore: [],
        workdir: dir
    )
    let or_payload = build_adapter_request_body(or_route, or_req)?
    let or_old_preflight = build_adapter_request_body(or_route, or_nonstream_req)?
    assert json_valid(or_payload)
    assert or_payload.contains("\"stream\":true")
    assert or_payload.contains("slowprov")
    assert or_payload.len() > or_old_preflight.len() + 54
    let or_ctx = preflight_ctx_chars(or_route, Ok(or_payload), or_req)
    assert or_ctx == or_payload.len()

    let ant_req = TurnRequest(
        system_prompt: sys,
        messages: msgs,
        tools: tools,
        max_tokens: 512,
        timeout_ms: 15000,
        stream: true,
        provider_ignore: ignore,
        workdir: dir
    )
    let ant_nonstream_req = TurnRequest(
        system_prompt: sys,
        messages: msgs,
        tools: tools,
        max_tokens: 512,
        timeout_ms: 15000,
        stream: false,
        provider_ignore: [],
        workdir: dir
    )
    let ant_payload = build_adapter_request_body(ant_route, ant_req)?
    let ant_old_preflight = build_adapter_request_body(ant_route, ant_nonstream_req)?
    assert json_valid(ant_payload)
    assert ant_payload.contains("\"stream\":true")
    assert ant_payload.len() == ant_old_preflight.len() + 14
    let ant_ctx = preflight_ctx_chars(ant_route, Ok(ant_payload), ant_req)
    assert ant_ctx == ant_payload.len()

    let mut r_or: Result<TurnResult, ProviderError> = Err(ProviderError(
        kind: "uninit",
        http_status: 0,
        retry_after_ms: 0,
        confirmed_pre_gen: false,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        provider_name: "",
        message: "uninit"
    ))
    let mut r_ant: Result<TurnResult, ProviderError> = Err(ProviderError(
        kind: "uninit",
        http_status: 0,
        retry_after_ms: 0,
        confirmed_pre_gen: false,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        provider_name: "",
        message: "uninit"
    ))
    scope {
        spawn mock_429_any_server(srv, ch)
        r_or = complete_route_with_payload(or_route, "k", or_req, or_payload)
        r_ant = complete_route_with_payload(ant_route, "k", ant_req, ant_payload)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    assert rep == "calls=2"
    match r_or {
        Ok(_) {
            assert false
        }
        Err(pe) {
            assert pe.http_status == 429
            assert pe.confirmed_pre_gen
            assert pe.request_bytes == or_payload.len()
            assert pe.message != "uninit"
        }
    }
    match r_ant {
        Ok(_) {
            assert false
        }
        Err(pe) {
            assert pe.http_status == 429
            assert pe.confirmed_pre_gen
            assert pe.request_bytes == ant_payload.len()
            assert pe.message != "uninit"
        }
    }
    let _ = trace_handle
}

test "v050 read-root allowlists external directories for read search find_files outline while writes stay locked to owned_files" with fs, exec, env, fake_clock(150000), async, rand {
    let dir = f"/tmp/mage_v050_readroot_{rand_u64()}"
    let ext = f"/tmp/mage_v050_extrepo_{rand_u64()}"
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

    let no_roots_dir = f"/tmp/mage_v050_noroot_{rand_u64()}"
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

test "v050 multi-hunk atomic edit applies sequentially on one revision check and rolls back on a bad hunk" with fs, exec, env, fake_clock(160000), async, rand {
    let dir = f"/tmp/mage_v050_multihunk_{rand_u64()}"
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

test "v050 identical-call loop detector blocks only repeated identical calls while distinct reads stay allowed" with fs, exec, env, fake_clock(170000), async, rand {
    let dir = f"/tmp/mage_v050_loopdet_{rand_u64()}"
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

test "v050 magic quick reference is injected only when magic.toml exists in the repo root" with fs, rand {
    let dir = f"/tmp/mage_v050_quickref_{rand_u64()}"
    fs_mkdir_all(dir)?
    assert magic_quick_reference_for_workdir(dir) == ""
    fs_write_text(f"{dir}/magic.toml", "[package]\nname = \"demo\"\n")?
    let qr = magic_quick_reference_for_workdir(dir)
    assert qr.contains("Magic Quick Reference")
    assert qr.contains("fn ")
    assert qr.contains("struct ")
    assert qr.contains("enum ")
    assert qr.contains("Result<T, str>")
    assert qr.contains("Option<T>")
    assert qr.contains("match ")
    assert qr.contains("let mut")
    assert qr.contains("f\"")
    assert qr.contains("needs { fs, exec, net, clock")
    assert qr.contains("ZERO comments")
    assert qr.contains("magic check --json")
    assert qr.contains("magic test")
    assert qr.len() < 3000
}

test "v050 tool_search_fast passes max-filesize and exclusion globs to rg" with fs, exec, rand {
    let dir = f"/tmp/mage_v050_fastrg_{rand_u64()}"
    fs_mkdir_all(f"{dir}/src")?
    fs_mkdir_all(f"{dir}/.mage")?
    fs_mkdir_all(f"{dir}/target")?
    fs_write_text(f"{dir}/src/keep.mg", "needle_token here\n")?
    fs_write_text(f"{dir}/.mage/spill.log", "needle_token hidden\n")?
    fs_write_text(f"{dir}/target/out.txt", "needle_token hidden\n")?
    let (out, m, _, _) = tool_search_fast(dir, "needle_token", "", "", 50)?
    assert m == 1
    assert out.contains("src/keep.mg:1:")
    assert not out.contains("spill.log")
    assert not out.contains("target/out.txt")
}


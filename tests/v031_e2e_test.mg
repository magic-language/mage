import ../src/main

priv fn e2e_git(dir: str, git_args: [str]) -> Result<(i64, str, str), str> needs { exec } {
    let env_map: Map<str, str> = {}
    return exec_run_ex("git", git_args, dir, env_map, "", 15000)
}

priv fn e2e_git_ok(dir: str, git_args: [str]) -> Result<str, str> needs { exec } {
    let (rc, out, err) = e2e_git(dir, git_args)?
    if rc != 0 {
        return Err(f"git {git_args[0]} failed (rc={rc}): {err.trim()}")
    }
    return Ok(out.trim())
}

priv fn e2e_init_repo(dir: str, filename: str, content: str) -> Result<str, str> needs { fs, exec } {
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/{filename}", content)?
    let _ = e2e_git_ok(dir, ["init"])?
    let _ = e2e_git_ok(dir, ["config", "user.name", "test"])?
    let _ = e2e_git_ok(dir, ["config", "user.email", "test@local"])?
    let _ = e2e_git_ok(dir, ["add", filename])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "init"])?
    return e2e_git_ok(dir, ["rev-parse", "HEAD"])
}

priv fn mock_repair_edit_server(srv: i64, target_file: str, new_content: str, done_ch: chan<i64>) needs { net, async } {
    let mut handled: i64 = 0
    while handled < 6 {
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
        handled += 1
        let args_json = json_escape(f"{{\"path\":{json_escape(target_file)},\"content\":{json_escape(new_content)}}}")
        let resp = if body.contains(f"ok path={target_file}") {
            "{\"provider\":\"TestProv\",\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"call_sub\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Fixed target file.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else {
            f"{{\"provider\":\"TestProv\",\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"call_wr\",\"type\":\"function\",\"function\":{{\"name\":\"write\",\"arguments\":{args_json}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":30}}}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(done_ch, handled)
}

test "e2e repair single-commit atomic promotion matches evaluated SHA with no double merge" with capture_io, fs, net, exec, env, fake_clock(10000), async, rand {
    let dir = f"/tmp/mage_e2e_repair_single_{rand_u64()}"
    let base_sha = e2e_init_repo(dir, "val.txt", "broken\n")?
    let sha_log = f"/tmp/mage_e2e_eval_sha_{rand_u64()}.log"
    let oracle_script = f"/tmp/mage_e2e_oracle_single_{rand_u64()}.sh"
    let script_body = f"#!/bin/sh\nsha=$(git rev-parse HEAD)\nif grep -q fixed val.txt; then\n  printf '%s\\n' \"$sha\" >> {sha_log}\n  printf '%s\\n' '{{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}}'\nelse\n  printf '%s\\n' '{{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}}]}}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)

    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv, "val.txt", "fixed\n", ch)
        rep_res = run_repair_core(
            dir,
            oracle_script,
            url,
            "test-key",
            "gpt-4o-mini",
            2,
            1,
            1,
            1,
            6,
            4096,
            500000,
            10000,
            false,
            60000,
            [],
            "test -f val.txt",
            f"{dir}/.mage/repair_trace.jsonl"
        )
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let _ = recv(ch)
    let summary = rep_res?
    assert summary.ok
    assert summary.final_score == 1
    assert summary.total == 1
    assert summary.final_holdout_score == 1
    assert summary.holdout_total == 1
    assert summary.stop_reason == "oracle_100_pct"

    let promoted_sha = e2e_git_ok(dir, ["rev-parse", f"refs/heads/{summary.base_branch}"])?
    assert promoted_sha != base_sha
    let logged = fs_read_text(sha_log)?.trim()
    let logged_lines = logged.lines()
    assert logged_lines.len() == 1
    assert logged_lines[0].trim() == promoted_sha

    let merge_count = e2e_git_ok(dir, ["rev-list", "--merges", "--count", "HEAD"])?
    assert merge_count == "1"
    assert fs_read_text(f"{dir}/val.txt")?.trim() == "fixed"
}

test "e2e repair failed promotion does not mutate shared oracle score" with capture_io, fs, net, exec, env, fake_clock(20000), async, rand {
    let dir = f"/tmp/mage_e2e_repair_failprom_{rand_u64()}"
    let base_sha = e2e_init_repo(dir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_oracle_dirty_{rand_u64()}.sh"
    let script_body = f"#!/bin/sh\nif grep -q fixed val.txt; then\n  printf 'user_concurrent_edit\\n' > {dir}/val.txt\n  printf '%s\\n' '{{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}}'\nelse\n  printf '%s\\n' '{{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}}]}}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)

    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv, "val.txt", "fixed\n", ch)
        rep_res = run_repair_core(
            dir,
            oracle_script,
            url,
            "test-key",
            "gpt-4o-mini",
            2,
            1,
            1,
            1,
            6,
            4096,
            500000,
            10000,
            false,
            60000,
            [],
            "true",
            ""
        )
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let _ = recv(ch)
    let summary = rep_res?
    assert not summary.ok
    assert summary.final_score == 0
    assert summary.initial_score == 0
    assert summary.waves.len() == 1
    assert summary.waves[0].merges_ok == 0
    assert summary.waves[0].merges_failed == 1
    assert summary.waves[0].reports[0].failure_phase == "base_dirty"
    let head_now = e2e_git_ok(dir, ["rev-parse", f"refs/heads/{summary.base_branch}"])?
    assert head_now == base_sha
}

test "e2e repair incomplete holdout keeps ok false even when visible score is 100 pct" with capture_io, fs, net, exec, env, fake_clock(30000), async, rand {
    let dir = f"/tmp/mage_e2e_repair_holdout_{rand_u64()}"
    let _ = e2e_init_repo(dir, "val.txt", "ok\n")?
    let oracle_script = f"/tmp/mage_e2e_oracle_holdout_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nprintf '%s\\n' '{\"score\":2,\"total\":2,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[\"f1\",\"f2\"],\"clusters\":[]}'\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let summary = run_repair_core(
        dir,
        oracle_script,
        "http://127.0.0.1:1/v1/chat/completions",
        "test-key",
        "gpt-4o-mini",
        2,
        1,
        1,
        1,
        4,
        4096,
        500000,
        10000,
        false,
        60000,
        [],
        "true",
        ""
    )?
    assert not summary.ok
    assert summary.final_score == 2
    assert summary.total == 2
    assert summary.final_holdout_score == 0
    assert summary.holdout_total == 1
    assert summary.stop_reason == "holdout_incomplete"
}

test "refinery rejects empty verifier as unverified and catches post-verify HEAD mutation" with fs, exec, rand, fake_clock(5000) {
    let dir = f"/tmp/mage_e2e_rf_unver_{rand_u64()}"
    let _ = e2e_init_repo(dir, "base.txt", "base\n")?
    let _ = e2e_git_ok(dir, ["checkout", "-b", "w1"])?
    fs_write_text(f"{dir}/w.txt", "hello\n")?
    let _ = e2e_git_ok(dir, ["add", "w.txt"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "w1"])?
    let _ = e2e_git_ok(dir, ["checkout", "master"])?

    let res_unver = integrate_branch_isolated(dir, "master", "w1", "t_unver", "", 30000)?
    assert res_unver.ok
    assert res_unver.verify_status == "unverified"
    assert not res_unver.evidence.verify_passed
    assert not evidence_matches_rev(res_unver.evidence, res_unver.merged_sha, res_unver.tree_sha)

    let _ = e2e_git_ok(dir, ["checkout", "-b", "w2"])?
    fs_write_text(f"{dir}/w2.txt", "second\n")?
    let _ = e2e_git_ok(dir, ["add", "w2.txt"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "w2"])?
    let _ = e2e_git_ok(dir, ["checkout", "master"])?
    let head_before = e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])?

    let mutate_cmd = "echo sneaky > sneaky.txt && git add sneaky.txt && git -c user.name=x -c user.email=x@y commit -m sneaky"
    let res_mut = integrate_branch_isolated(dir, "master", "w2", "t_mut", mutate_cmd, 30000)?
    assert not res_mut.ok
    assert res_mut.failure_phase == "evidence_mismatch"
    let head_after = e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])?
    assert head_after == head_before
}

priv fn mock_responses_reasoning_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_reasoning_replay = false
    let mut saw_call_output = false
    let mut turn: i64 = 1
    while turn <= 2 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let body = http_req_body(conn)
        if turn == 2 {
            if body.contains("\"type\":\"reasoning\"") and body.contains("\"id\":\"rs_opaque_99\"") {
                saw_reasoning_replay = true
            }
            if body.contains("\"type\":\"function_call_output\"") and body.contains("\"call_id\":\"fc_read_1\"") {
                saw_call_output = true
            }
        }
        let resp = if turn == 1 {
            "{\"status\":\"completed\",\"output\":[{\"type\":\"reasoning\",\"id\":\"rs_opaque_99\",\"summary\":[{\"type\":\"summary_text\",\"text\":\"plan\"}]},{\"type\":\"function_call\",\"call_id\":\"fc_read_1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}],\"usage\":{\"input_tokens\":100,\"output_tokens\":40}}"
        } else {
            "{\"status\":\"completed\",\"output\":[{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"Read note successfully\"}]}],\"usage\":{\"input_tokens\":150,\"output_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"reasoning={saw_reasoning_replay} output={saw_call_output}")
}

priv fn mock_gemini_tool_name_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_real_name = false
    let mut saw_synthetic_id = false
    let mut turn: i64 = 1
    while turn <= 2 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let body = http_req_body(conn)
        if turn == 2 {
            if body.contains("\"functionResponse\":{\"name\":\"read\"") {
                saw_real_name = true
            }
            if body.contains("\"name\":\"call_0\"") {
                saw_synthetic_id = true
            }
        }
        let resp = if turn == 1 {
            "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{\"path\":\"note.txt\"}}}]}}],\"usageMetadata\":{\"promptTokenCount\":80,\"candidatesTokenCount\":20}}"
        } else {
            "{\"candidates\":[{\"finishReason\":\"STOP\",\"content\":{\"parts\":[{\"text\":\"Gemini read done\"}]}}],\"usageMetadata\":{\"promptTokenCount\":120,\"candidatesTokenCount\":15}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"real_name={saw_real_name} synthetic={saw_synthetic_id}")
}

priv fn mock_anthropic_parallel_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut grouped_ok = false
    let mut turn: i64 = 1
    while turn <= 2 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let body = http_req_body(conn)
        if turn == 2 {
            match json_get_raw(body, "messages") {
                Ok(mraw) {
                    match json_array_items(mraw) {
                        Ok(msgs) {
                            if msgs.len() == 3 {
                                let m2 = msgs[2]
                                if m2.contains("\"role\":\"user\"") and m2.contains("toolu_a") and m2.contains("toolu_b") {
                                    grouped_ok = true
                                }
                            }
                        }
                        Err(_) {}
                    }
                }
                Err(_) {}
            }
        }
        let resp = if turn == 1 {
            "{\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"tool_use\",\"id\":\"toolu_a\",\"name\":\"read\",\"input\":{\"path\":\"a.txt\"}},{\"type\":\"tool_use\",\"id\":\"toolu_b\",\"name\":\"read\",\"input\":{\"path\":\"b.txt\"}}],\"usage\":{\"input_tokens\":100,\"output_tokens\":40,\"cache_read_input_tokens\":500,\"cache_creation_input_tokens\":200}}"
        } else {
            "{\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"Both files read\"}],\"usage\":{\"input_tokens\":120,\"output_tokens\":20,\"cache_read_input_tokens\":600,\"cache_creation_input_tokens\":0}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"grouped={grouped_ok}")
}

priv fn mock_length_truncation_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut turns: i64 = 0
    while turns < 3 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        turns += 1
        let resp = if turns == 1 {
            "{\"choices\":[{\"finish_reason\":\"length\",\"message\":{\"content\":\"Partial answer cut off mid-sentence\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":50}}"
        } else {
            "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Complete final answer\"}}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":25}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        if turns == 2 {
            break
        }
    }
    send(report_ch, turns)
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

test "strict peer review rejects missing verdict and refuses silent approval on partial >48KB diff, plus OpenRouter exclusions and 400-line read" with fs, exec, rand, fake_clock(50000) {
    assert parse_peer_review_verdict("{\"reason\":\"looks fine\"}").is_err()
    assert parse_peer_review_verdict("{\"verdict\":\"maybe\",\"reason\":\"hmm\"}").is_err()
    assert parse_peer_review_verdict("{\"verdict\":true,\"reason\":\"hmm\"}").is_err()
    let full_ok = parse_peer_review_verdict_ex("{\"verdict\":\"approve\",\"reason\":\"clean\",\"issues\":[]}", false)?
    assert full_ok.approve
    assert not full_ok.partial_review
    let partial = parse_peer_review_verdict_ex("{\"verdict\":\"approve\",\"reason\":\"looks ok\",\"issues\":[]}", true)?
    assert not partial.approve
    assert partial.partial_review
    assert partial.verdict == "partial_review"
    assert partial.reason.contains("partial_review")

    let wd = watchdog_new(50000, 1, ["DeepInfra"], 90000, 60000)
    let _ = watchdog_record_route_err(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", "http_status_503", 50010)
    let _ = watchdog_record_route_err(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", "http_status_503", 50020)
    let _ = watchdog_record_route_err(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", "http_status_503", 50030)
    assert watchdog_is_route_excluded(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", 50040)
    let bare = watchdog_get_openrouter_ignored_providers(wd, 50040)
    assert bare.len() == 1
    assert bare[0] == "DeepInfra"

    let or_route = ModelRoute(
        name: "or",
        protocol: "openrouter",
        provider: "openrouter",
        model: "deepseek/deepseek-chat",
        base_url: "https://openrouter.ai/api/v1/chat/completions",
        api_key_env: "OPENROUTER_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 5000
    )
    let req_ignore = TurnRequest(
        system_prompt: "sys",
        messages: [CanonicalMessage(role: "user", content: "hi", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 5000,
        stream: false,
        provider_ignore: ["DeepInfra", "openrouter|openrouter|deepseek/deepseek-chat", "route::model"],
        workdir: "."
    )
    let or_body = build_adapter_request_body(or_route, req_ignore)?
    assert or_body.contains("\"ignore\":[\"DeepInfra\"]")
    assert not or_body.contains("openrouter|")
    assert not or_body.contains("route::model")

    let dir = f"/tmp/mage_e2e_read400_{rand_u64()}"
    fs_mkdir_all(dir)?
    let sb = StrBuf.new(8192)
    let mut ln: i64 = 1
    while ln <= 500 {
        sb.push(f"line_{ln}\n")
        ln += 1
    }
    fs_write_text(f"{dir}/big.txt", sb.to_str())?
    let read_out = tool_read(dir, "big.txt", 1, 0)?
    assert read_out.contains("lines=1-400/500")
    assert read_out.contains("line_400")
    assert not read_out.contains("line_401")

    let mut jreg = job_registry_new(f"{dir}/jobs")
    let j = job_start(mut jreg, "i=0; while [ $i -lt 5000 ]; do echo \"log_row_$i\"; i=$((i+1)); done", dir, 30000)?
    let mut jdone = false
    let mut polls: i64 = 0
    while polls < 200 and not jdone {
        let js = job_status(mut jreg, j.id)?
        if js.status == JobStatus.Exited {
            jdone = true
        } else {
            let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
        }
        polls += 1
    }
    assert jdone
    let tail_out = job_logs(jreg, j.id, 3, 256)?
    assert tail_out.contains("log_row_4999")
    assert tail_out.contains("log_row_4998")
    assert tail_out.len() <= 256
}

priv fn mock_direct_mode_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => {
            send(report_ch, "err")
            return
        }
    }
    let body = http_req_body(conn)
    let has_delegate_tool = body.contains("\"name\":\"delegate\"")
    let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Direct answer\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
    let _ = http_respond(conn, 200, "application/json", resp)
    send(report_ch, f"has_delegate={has_delegate_tool}")
}

priv fn mock_delegate_pool_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut total_reqs: i64 = 0
    let mut saw_delegate_result = false
    while total_reqs < 16 {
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
        total_reqs += 1
        let mut resp = ""
        if body.contains("delegate_result merged=3/3 pool=2") {
            saw_delegate_result = true
            resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"All 3 delegated tasks merged.\"}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
        } else if body.contains("Work on a.txt") {
            if body.contains("ok path=a.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sa\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"wrote a\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"wa\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"AAA\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            }
        } else if body.contains("Work on b.txt") {
            if body.contains("ok path=b.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sb\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"wrote b\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"wb\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"b.txt\\\",\\\"content\\\":\\\"BBB\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            }
        } else if body.contains("Work on c.txt") {
            if body.contains("ok path=c.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sc\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"wrote c\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"wc\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"c.txt\\\",\\\"content\\\":\\\"CCC\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":200}}"
            }
        } else {
            let del_args = json_escape("{\"tasks\":[{\"id\":\"ta\",\"prompt\":\"Work on a.txt\",\"owned_files\":[\"a.txt\"]},{\"id\":\"tb\",\"prompt\":\"Work on b.txt\",\"owned_files\":[\"b.txt\"]},{\"id\":\"tc\",\"prompt\":\"Work on c.txt\",\"owned_files\":[\"c.txt\"]}]}")
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"del1\",\"type\":\"function\",\"function\":{{\"name\":\"delegate\",\"arguments\":{del_args}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":1000,\"completion_tokens\":200}}}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, f"reqs={total_reqs} del_ok={saw_delegate_result}")
}

priv fn mock_shell_edit_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut turns: i64 = 0
    while turns < 4 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        turns += 1
        let resp = if turns == 1 {
            "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"r1\",\"type\":\"function\",\"function\":{\"name\":\"run\",\"arguments\":\"{\\\"cmd\\\":\\\"printf shell_fixed > shell_edited.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":30}}"
        } else {
            "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s2\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Edited via shell run.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, turns)
}

priv fn mock_unscoped_progress_guard_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_warn_10 = false
    let mut saw_block_11 = false
    let mut saw_unlock_13 = false
    let mut turn: i64 = 1
    while turn <= 15 {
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
        if turn == 11 and body.contains("progress_guard_warn:") {
            saw_warn_10 = true
        }
        if turn == 12 and body.contains("progress_guard:") and body.contains("run unlocks after your first edit") {
            saw_block_11 = true
        }
        if turn == 14 and body.contains("unlocked_ok") {
            saw_unlock_13 = true
        }
        let mut resp = ""
        if turn <= 11 {
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"ur{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{\\\"cmd\\\":\\\"echo probe_{turn}\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn == 12 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"uw12\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"created.txt\\\",\\\"content\\\":\\\"done\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if turn == 13 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"ur13\",\"type\":\"function\",\"function\":{\"name\":\"run\",\"arguments\":\"{\\\"cmd\\\":\\\"echo unlocked_ok\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"us14\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Completed after edit unlocked run.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"warn10={saw_warn_10} block11={saw_block_11} unlock13={saw_unlock_13}")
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

priv fn mock_planner_worker_reviewer_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_planner = false
    let mut saw_worker = false
    let mut saw_reviewer = false
    let mut count: i64 = 0
    while count < 6 {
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
        count += 1
        let mut resp = ""
        if body.contains("software architect") {
            saw_planner = true
            resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Step 1: write app.txt with v2\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if body.contains("independent, read-only code reviewer") {
            saw_reviewer = true
            resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"clean edit\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else {
            saw_worker = true
            if body.contains("ok path=app.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s1\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Updated app.txt.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"app.txt\\\",\\\"content\\\":\\\"v2\\\\n\\\",\\\"expected_rev\\\":\\\"\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            }
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, f"planner={saw_planner} worker={saw_worker} reviewer={saw_reviewer}")
}

priv fn mock_unknown_model_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => {
            send(report_ch, 0)
            return
        }
    }
    let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Done with unknown model\"}}],\"usage\":{\"prompt_tokens\":200,\"completion_tokens\":50}}"
    let _ = http_respond(conn, 200, "application/json", resp)
    send(report_ch, 1)
}

test "e2e planner/reviewer role wiring, unknown metered model pricing_known=false, and content-bound rev hash" with fs, net, exec, env, fake_clock(70000), async, rand {
    let dir = f"/tmp/mage_e2e_roles_{rand_u64()}"
    let _ = e2e_init_repo(dir, "base.txt", "base\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let toml_cfg = f"max_workers = 4\n[routes.plan_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4.1\"\nbase_url = \"http://127.0.0.1:{port}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[routes.work_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4o-mini\"\nbase_url = \"http://127.0.0.1:{port}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[routes.rev_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4.1\"\nbase_url = \"http://127.0.0.1:{port}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[roles]\ndefault = \"work_r\"\nplanner = \"plan_r\"\nworker = \"work_r\"\nreviewer = \"rev_r\"\n"
    let cfg = parse_config_toml(toml_cfg)?
    let worker_r = resolve_role_route(cfg, "worker", "")
    let plan = build_execution_plan("plan and update app.txt", [], 1, "plan_first", false)
    assert plan.mode == SessionMode.PlanFirst
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_planner_worker_reviewer_server(srv, ch)
        res = execute_session_prompt_ex("create app.txt with v2", dir, cfg, worker_r, "k", discover_verify_plan(dir, "true"), false, plan, 1, 8, 5000000, 75, "", [], mut jreg, true)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let (sum, rr, _) = res?
    assert rep == "planner=true worker=true reviewer=true"
    assert sum.outcome == SessionOutcome.Completed
    assert sum.turns_used == rr.turns + 2
    assert sum.cost_micro_usd > rr.cost_micro_usd

    let srv_u = http_listen("127.0.0.1:0")?
    defer http_close(srv_u)
    let pu = http_local_port(srv_u)?
    let ch_u: chan<i64> = chan(1)
    let unk_r = ModelRoute(
        name: "unk",
        protocol: "openai_chat",
        provider: "openai",
        model: "totally-unpriced-v9",
        base_url: f"http://127.0.0.1:{pu}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let (unk_hold, unk_known) = estimate_worst_case_route_micro_usd(unk_r, 500, 1024)
    assert not unk_known
    assert unk_hold > 0
    let plan_u = build_execution_plan("hello", [], 1, "direct", false)
    let mut jreg_u = job_registry_new(f"{dir}/.mage/jobs_u")
    let mut res_u: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_unknown_model_server(srv_u, ch_u)
        res_u = execute_session_prompt_ex("hello", dir, empty_mage_config(), unk_r, "k", discover_verify_plan(dir, ""), false, plan_u, 1, 4, 50000000, 75, "", [], mut jreg_u, true)
    }
    let _ = recv(ch_u)
    let (sum_u, rr_u, _) = res_u?
    assert sum_u.outcome == SessionOutcome.Completed
    assert not rr_u.pricing_known
    assert rr_u.unknown_cost_turns == 1
    assert not sum_u.pricing_known
    assert sum_u.unknown_cost_turns == 1
    assert format_session_status(sum_u).contains("unpriced:1")

    fs_write_text(f"{dir}/untracked_content.txt", "version_one\n")?
    let (_, h1) = capture_worktree_rev(dir, true, 1)
    fs_write_text(f"{dir}/untracked_content.txt", "version_two\n")?
    let (_, h2) = capture_worktree_rev(dir, true, 1)
    assert h1 != h2
}

test "e2e interactive repl reads stdin line by line and handles slash commands" with fs, exec, env, rand {
    let dir = f"/tmp/mage_e2e_repl_{rand_u64()}"
    fs_mkdir_all(dir)?
    let (root_rc, root, _) = exec_run("pwd", ["-P"], ".", 5000)?
    assert root_rc == 0
    assert fs_exists(f"{root.trim()}/magic.toml")?
    let env_map: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex(resolve_magic_bin(), ["run", "src/main.mg", "--", "repl", "--dir", dir], root.trim(), env_map, "/help\n/status\n/clear\n/exit\n", 20000)?
    assert rc == 0
    assert err == "" or not err.contains("panic")
    assert out.contains("interactive session")
    assert out.contains("Commands: /status, /clear, /exit, /quit")
    assert out.contains("turns=0 history_msgs=0")
    assert out.contains("cleared conversation history")
}

test "e2e v032 P0-1a: refinery and repair reject verifier or oracle that dirties tracked or untracked files before promotion" with capture_io, fs, net, exec, env, fake_clock(80000), async, rand {
    let dir = f"/tmp/mage_e2e_v032_dirty_verify_{rand_u64()}"
    let _ = e2e_init_repo(dir, "base.txt", "base\n")?
    let _ = e2e_git_ok(dir, ["checkout", "-b", "w_tracked"])?
    fs_write_text(f"{dir}/feat.txt", "feature\n")?
    let _ = e2e_git_ok(dir, ["add", "feat.txt"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "feat"])?
    let _ = e2e_git_ok(dir, ["checkout", "master"])?
    let head_before = e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])?

    let res_tracked = integrate_branch_isolated(dir, "master", "w_tracked", "t_dirty_tracked", "printf 'mutated\\n' >> base.txt", 30000)?
    assert not res_tracked.ok
    assert res_tracked.failure_phase == "dirty_after_verify"
    assert res_tracked.error_msg.starts_with("dirty_after_verify")
    assert e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])? == head_before

    let res_untracked = integrate_branch_isolated(dir, "master", "w_tracked", "t_dirty_untracked", "printf 'leftover\\n' > extra_untracked.txt", 30000)?
    assert not res_untracked.ok
    assert res_untracked.failure_phase == "dirty_after_verify"
    assert e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])? == head_before

    let rdir = f"/tmp/mage_e2e_v032_dirty_oracle_{rand_u64()}"
    let rbase = e2e_init_repo(rdir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_v032_oracle_tamper_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nif grep -q fixed val.txt; then\n  printf 'tampered_by_oracle\\n' >> val.txt\n  printf '%s\\n' '{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}'\nelse\n  printf '%s\\n' '{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}]}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)
    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv, "val.txt", "fixed\n", ch)
        rep_res = run_repair_core(rdir, oracle_script, url, "k", "gpt-4o-mini", 2, 1, 1, 1, 6, 4096, 500000, 10000, false, 60000, [], "true", "")
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let _ = recv(ch)
    let summary = rep_res?
    assert not summary.ok
    assert summary.waves.len() == 1
    assert summary.waves[0].merges_ok == 0
    assert summary.waves[0].reports[0].failure_phase == "dirty_after_verify"
    assert e2e_git_ok(rdir, ["rev-parse", f"refs/heads/{summary.base_branch}"])? == rbase
}

test "e2e v032 P0-1b: oracle rejects shrinking holdout_total (8->0), shrinking total, and zero/omitted total" with capture_io, fs, net, exec, env, fake_clock(81000), async, rand {
    assert not oracle_accept_merge(1, 2, 10, 10, 0, 0, 0, 0, 8, 0, 0)
    assert not oracle_accept_merge(1, 2, 10, 5, 0, 0, 2, 2, 8, 8, 0)
    assert not oracle_accept_merge(0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    assert oracle_accept_merge(1, 2, 10, 10, 0, 0, 4, 4, 8, 8, 0)
    assert parse_oracle_report(r#"{"score":0,"total":0}"#).is_err()
    assert parse_oracle_report(r#"{"score":1}"#).is_err()

    let dir = f"/tmp/mage_e2e_v032_shrink_holdout_{rand_u64()}"
    let base_sha = e2e_init_repo(dir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_v032_oracle_shrink_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nif grep -q fixed val.txt; then\n  printf '%s\\n' '{\"score\":1,\"total\":2,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}'\nelse\n  printf '%s\\n' '{\"score\":0,\"total\":2,\"holdout_score\":0,\"holdout_total\":8,\"passing_fixtures\":[],\"clusters\":[{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}]}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)
    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv, "val.txt", "fixed\n", ch)
        rep_res = run_repair_core(dir, oracle_script, url, "k", "gpt-4o-mini", 2, 1, 1, 1, 6, 4096, 500000, 10000, false, 60000, [], "true", "")
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let _ = recv(ch)
    let summary = rep_res?
    assert not summary.ok
    assert summary.waves.len() == 1
    assert summary.waves[0].merges_ok == 0
    assert summary.waves[0].reports[0].failure_phase == "oracle_rejected"
    assert summary.waves[0].reports[0].error_msg.contains("denominator_shrunk")
    assert e2e_git_ok(dir, ["rev-parse", f"refs/heads/{summary.base_branch}"])? == base_sha
}

priv fn mock_unknown_loop_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut reqs: i64 = 0
    while reqs < 12 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        reqs += 1
        let resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"r{reqs}\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"path\\\":\\\"app.txt\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":1000,\"completion_tokens\":500}}}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, reqs)
}

test "e2e v032 P0-2: unknown metered model vendor/mystery-xl-99 deducts conservative budget until BudgetExhausted, repair propagates pricing_known, and legacy run enforces model pricing" with capture_io, fs, net, exec, env, fake_clock(82000), async, rand {
    let dir = f"/tmp/mage_e2e_v032_unk_budget_{rand_u64()}"
    let _ = e2e_init_repo(dir, "app.txt", "hello\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<i64> = chan(1)
    let unk_route = ModelRoute(
        name: "mystery",
        protocol: "openai_chat",
        provider: "openrouter",
        model: "vendor/mystery-xl-99",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 256,
        timeout_ms: 15000
    )
    let coord = coordinator_new(25000, 30, 1, 1, 1)?
    let wd = watchdog_new(82000, 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "t_unk_budget", 82000)?
    let mut run_res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_unknown_loop_server(srv, ch)
        run_res = run_agent_worker_route("t_unk", "w1", unk_route, "k", dir, "", [], true, false, false, "", 1, "Read repeatedly", [], 10, 75, coord, wd, tr)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let reqs = recv(ch)
    let (rr, _) = run_res?
    assert reqs >= 1 and reqs < 10
    assert not rr.pricing_known
    assert rr.unknown_cost_turns == reqs
    assert rr.cost_micro_usd == reqs * 10500
    assert rr.status.contains("budget_exhausted") or rr.status.contains("BudgetExhausted")

    let rdir = f"/tmp/mage_e2e_v032_repair_unk_{rand_u64()}"
    let _ = e2e_init_repo(rdir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_v032_oracle_unk_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nif grep -q fixed val.txt; then\n  printf '%s\\n' '{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}'\nelse\n  printf '%s\\n' '{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}]}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv_r = http_listen("127.0.0.1:0")?
    defer http_close(srv_r)
    let pr = http_local_port(srv_r)?
    let ch_r: chan<i64> = chan(1)
    let rep_route = ModelRoute(
        name: "unk_rep",
        protocol: "openai_chat",
        provider: "openrouter",
        model: "vendor/mystery-xl-99",
        base_url: f"http://127.0.0.1:{pr}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv_r, "val.txt", "fixed\n", ch_r)
        rep_res = run_repair_core_with_routes(rdir, oracle_script, rep_route, rep_route, "k", 2, 1, 1, 1, 6, 1024, 500000, 10000, false, 60000, [], "true", "")
        let _ = http_get(f"http://127.0.0.1:{pr}/shutdown")
    }
    let _ = recv(ch_r)
    let rsum = rep_res?
    assert rsum.ok
    assert not rsum.pricing_known
    assert rsum.unknown_cost_turns >= 2
    assert rsum.total_cost_micro_usd > 0

    let srv_opus = http_listen("127.0.0.1:0")?
    defer http_close(srv_opus)
    let po = http_local_port(srv_opus)?
    let ch_o: chan<i64> = chan(1)
    let coord_o = coordinator_new(500000, 10, 1, 1, 1)?
    let wd_o = watchdog_new(82000, 1, [], 90000, 180000)
    let tr_o = trace_new_with_run_id("", "t_leg_opus", 82000)?
    let mut leg_res: Result<RunResult, str> = Err("uninit")
    scope {
        spawn mock_unknown_model_server(srv_opus, ch_o)
        leg_res = run_agent_worker_wd("leg", "w1", f"http://127.0.0.1:{po}/v1/chat/completions", "k", "claude-opus-4", dir, "", [], false, false, "hi", 4, 1024, 10000, false, coord_o, wd_o, tr_o)
    }
    let _ = recv(ch_o)
    let rr_opus = leg_res?
    assert rr_opus.status == "completed"
    assert rr_opus.cost_micro_usd == 6750
}

priv fn mock_delegate_worker_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut reqs: i64 = 0
    while reqs < 10 {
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
        reqs += 1
        let mut resp = ""
        if body.contains("delegate_result merged=0/1") {
            resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Delegated task was rejected by review.\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if body.contains("Write a.txt") {
            if body.contains("ok path=a.txt") {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sa\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"wrote a\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"wa\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"UNREVIEWED\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            }
        } else {
            let del_args = json_escape("{\"tasks\":[{\"id\":\"ta\",\"prompt\":\"Write a.txt\",\"owned_files\":[\"a.txt\"]}]}")
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"d1\",\"type\":\"function\",\"function\":{{\"name\":\"delegate\",\"arguments\":{del_args}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, reqs)
}

priv fn mock_reject_reviewer_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut hits: i64 = 0
    while hits < 4 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        hits += 1
        let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"reject\\\",\\\"reason\\\":\\\"unsafe delegated edit\\\",\\\"issues\\\":[\\\"do not promote\\\"]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":25}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, hits)
}

priv fn mock_anthropic_approve_reviewer_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut hits: i64 = 0
    let mut saw_anthropic_model = false
    while hits < 4 {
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
        hits += 1
        if body.contains("\"model\":\"claude-sonnet-4\"") and body.contains("independent, read-only code reviewer") {
            saw_anthropic_model = true
        }
        let resp = "{\"id\":\"msg_rev\",\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"end_turn\",\"content\":[{\"type\":\"text\",\"text\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"looks clean\\\",\\\"issues\\\":[]}\"}],\"usage\":{\"input_tokens\":120,\"output_tokens\":25}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(report_ch, f"hits={hits} anth={saw_anthropic_model}")
}

test "e2e v032 P1-1: delegated branch peer review runs BEFORE promotion and blocks unapproved merge, and repair uses configured reviewer route via complete_route" with capture_io, fs, net, exec, env, fake_clock(83000), async, rand {
    let dir = f"/tmp/mage_e2e_v032_del_rev_{rand_u64()}"
    let base_sha = e2e_init_repo(dir, "base.txt", "base\n")?

    let srv_w = http_listen("127.0.0.1:0")?
    defer http_close(srv_w)
    let pw = http_local_port(srv_w)?
    let srv_r = http_listen("127.0.0.1:0")?
    defer http_close(srv_r)
    let pr = http_local_port(srv_r)?

    let toml_cfg = f"max_workers = 2\n[routes.work_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4o-mini\"\nbase_url = \"http://127.0.0.1:{pw}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[routes.rev_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4.1\"\nbase_url = \"http://127.0.0.1:{pr}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[roles]\ndefault = \"work_r\"\nworker = \"work_r\"\nreviewer = \"rev_r\"\n"
    let cfg = parse_config_toml(toml_cfg)?
    let worker_r = resolve_role_route(cfg, "worker", "")
    let plan = build_execution_plan("delegate a.txt", ["a.txt", "b.txt"], 2, "swarm", false)
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let ch_w: chan<i64> = chan(1)
    let ch_r: chan<i64> = chan(1)
    let mut res_del: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_delegate_worker_server(srv_w, ch_w)
        spawn mock_reject_reviewer_server(srv_r, ch_r)
        res_del = execute_session_prompt_ex("delegate a.txt", dir, cfg, worker_r, "k", discover_verify_plan(dir, "true"), false, plan, 2, 8, 5000000, 75, "", [], mut jreg, true)
        let _ = http_get(f"http://127.0.0.1:{pw}/shutdown")
        let _ = http_get(f"http://127.0.0.1:{pr}/shutdown")
    }
    let _ = recv(ch_w)
    let rev_hits = recv(ch_r)
    let (sum_del, rr_del, _) = res_del?
    assert rev_hits == 1
    assert rr_del.delegated_tasks_total == 1
    assert rr_del.delegated_tasks_merged == 0
    assert sum_del.tasks_merged == 0
    assert e2e_git_ok(dir, ["rev-parse", "HEAD"])? == base_sha
    assert not fs_exists(f"{dir}/a.txt")?

    let rdir = f"/tmp/mage_e2e_v032_rep_revroute_{rand_u64()}"
    let rbase = e2e_init_repo(rdir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_v032_oracle_revr_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nif grep -q fixed val.txt; then\n  printf '%s\\n' '{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}'\nelse\n  printf '%s\\n' '{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}]}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv_rw = http_listen("127.0.0.1:0")?
    defer http_close(srv_rw)
    let prw = http_local_port(srv_rw)?
    let srv_rr = http_listen("127.0.0.1:0")?
    defer http_close(srv_rr)
    let prr = http_local_port(srv_rr)?

    let w_route = ModelRoute(
        name: "work_oai",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{prw}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let r_route = ModelRoute(
        name: "rev_anth",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-sonnet-4",
        base_url: f"http://127.0.0.1:{prr}/v1/messages",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let ch_rw: chan<i64> = chan(1)
    let ch_rr: chan<str> = chan(1)
    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv_rw, "val.txt", "fixed\n", ch_rw)
        spawn mock_anthropic_approve_reviewer_server(srv_rr, ch_rr)
        rep_res = run_repair_core_with_routes(rdir, oracle_script, w_route, r_route, "k", 2, 1, 1, 1, 6, 1024, 500000, 10000, true, 60000, [], "true", "")
        let _ = http_get(f"http://127.0.0.1:{prw}/shutdown")
        let _ = http_get(f"http://127.0.0.1:{prr}/shutdown")
    }
    let _ = recv(ch_rw)
    let rr_rep = recv(ch_rr)
    let rsum = rep_res?
    assert rsum.ok
    assert rr_rep == "hits=1 anth=true"
    assert rsum.waves[0].reports[0].peer_review_verdict == "approve"
    assert e2e_git_ok(rdir, ["rev-parse", f"refs/heads/{rsum.base_branch}"])? != rbase
}

priv fn mock_truncated_approve_reviewer_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => {
            send(report_ch, 0)
            return
        }
    }
    let resp = "{\"choices\":[{\"finish_reason\":\"length\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"ok\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
    let _ = http_respond(conn, 200, "application/json", resp)
    send(report_ch, 1)
}

test "e2e v032 P1-2: truncated peer review stop_reason rejected, content hashing covers >256 files and same-length binary edits in git and non-git, and over-limit context aborts cleanly" with fs, net, exec, env, fake_clock(84000), async, rand {
    let gdir = f"/tmp/mage_e2e_v032_trunc_rev_{rand_u64()}"
    let gbase = e2e_init_repo(gdir, "a.txt", "v1\n")?
    fs_write_text(f"{gdir}/a.txt", "v2\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<i64> = chan(1)
    let rev_r = ModelRoute(
        name: "rev_trunc",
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
    let coord = coordinator_new(5000000, 10, 1, 1, 1)?
    let wd = watchdog_new(84000, 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "t_trunc_rev", 84000)?
    let mut rev_res = peer_review_error_outcome("uninit", 0, true, 0, 0)
    scope {
        spawn mock_truncated_approve_reviewer_server(srv, ch)
        rev_res = run_peer_review_check_route("t1", "rev-1", 1, rev_r, "k", gdir, gbase, "update a.txt", ["a.txt"], 10000, coord, wd, tr)
    }
    let _ = recv(ch)
    assert not rev_res.ok
    assert rev_res.error_msg.contains("peer_review_truncated")
    assert rev_res.cost_micro_usd > 0

    let ngdir = f"/tmp/mage_e2e_v032_nogit_hash_{rand_u64()}"
    fs_mkdir_all(ngdir)?
    let mut fi: i64 = 0
    while fi < 270 {
        fs_write_text(f"{ngdir}/f_{fi}.txt", f"body_{fi}\n")?
        fi += 1
    }
    let bin_a: [u8] = [0, 255, 130, 42]
    let bin_b: [u8] = [0, 255, 130, 43]
    fs_write_bytes(f"{ngdir}/blob.bin", bin_a)?
    let (_, nh1) = capture_worktree_rev(ngdir, false, 0)
    fs_write_text(f"{ngdir}/f_269.txt", "body_269_changed\n")?
    let (_, nh2) = capture_worktree_rev(ngdir, false, 0)
    assert nh1 != nh2
    fs_write_bytes(f"{ngdir}/blob.bin", bin_b)?
    let (_, nh3) = capture_worktree_rev(ngdir, false, 0)
    assert nh2 != nh3

    let gbdir = f"/tmp/mage_e2e_v032_git_bin_{rand_u64()}"
    let _ = e2e_init_repo(gbdir, "README.md", "hi\n")?
    fs_write_bytes(f"{gbdir}/tracked.bin", bin_a)?
    let _ = e2e_git_ok(gbdir, ["add", "tracked.bin"])?
    let _ = e2e_git_ok(gbdir, ["commit", "-m", "add tracked bin"])?
    fs_write_bytes(f"{gbdir}/tracked.bin", bin_b)?
    let (_, gh1) = capture_worktree_rev(gbdir, true, 0)
    let bin_c: [u8] = [0, 255, 130, 44]
    fs_write_bytes(f"{gbdir}/tracked.bin", bin_c)?
    let (_, gh2) = capture_worktree_rev(gbdir, true, 0)
    assert gh1 != gh2
    fs_write_bytes(f"{gbdir}/untracked.bin", bin_a)?
    let (_, gh3) = capture_worktree_rev(gbdir, true, 0)
    fs_write_bytes(f"{gbdir}/untracked.bin", bin_b)?
    let (_, gh4) = capture_worktree_rev(gbdir, true, 0)
    assert gh3 != gh4

    let huge_prompt = "X".repeat(530000)
    let ov_route = ModelRoute(
        name: "ov",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: "http://127.0.0.1:1/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 200000,
        timeout_ms: 5000
    )
    let coord_ov = coordinator_new(5000000, 10, 1, 1, 1)?
    let wd_ov = watchdog_new(84000, 1, [], 90000, 180000)
    let tr_ov = trace_new_with_run_id("", "t_ov_ctx", 84000)?
    let (rr_ov, _) = run_agent_worker_route("t_ov", "w1", ov_route, "k", ngdir, "", [], true, false, false, "", 1, huge_prompt, [], 3, 75, coord_ov, wd_ov, tr_ov)?
    assert rr_ov.status.starts_with("context_limit_exceeded:")
    assert rr_ov.turns == 1
}

priv fn mock_post_edit_guard_server(srv: i64, magic_bin: str, report_ch: chan<str>) needs { net, async } {
    let mut saw_warn_9 = false
    let mut saw_block_10 = false
    let mut saw_verify_ok_11 = false
    let mut turn: i64 = 1
    while turn <= 13 {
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
        if turn == 10 and body.contains("progress_guard_warn:") {
            saw_warn_9 = true
        }
        if turn == 11 and body.contains("progress_guard: Too many consecutive turns without a new edit") {
            saw_block_10 = true
        }
        if turn == 12 and body.contains("magic check ok:") {
            saw_verify_ok_11 = true
        }
        let mut resp = ""
        if turn == 1 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"ok.mg\\\",\\\"content\\\":\\\"fn f() -> i64 {\\\\n    return 1\\\\n}\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if turn <= 10 {
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"p{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{\\\"cmd\\\":\\\"echo probe_{turn}\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn == 11 {
            let verify_args = json_escape(f"{{\"cmd\":{json_escape(magic_bin)},\"args\":[\"check\",\"ok.mg\"]}}")
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"v11\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":{verify_args}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s12\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Verified and done.\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"warn9={saw_warn_9} block10={saw_block_10} verify11={saw_verify_ok_11}")
}

test "e2e v032 P1-3: live read dispatcher defaults to 400 lines, consecutive turns without edit blocks non-verify run after 1-line edit while allowing magic check, and legacy run enforces progress_guard" with capture_io, fs, net, exec, env, fake_clock(85000), async, rand {
    let dir = f"/tmp/mage_e2e_v032_read_dispatch_{rand_u64()}"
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

    let pdir = f"/tmp/mage_e2e_v032_post_edit_pg_{rand_u64()}"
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

    let ldir = f"/tmp/mage_e2e_v032_leg_run_pg_{rand_u64()}"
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

test "e2e v033 P0-1: tracked .mage/config.toml and untracked .mage/spill/x.log are both rejected by integration cleanliness" with fs, exec, fake_clock(90000), rand {
    let dir = f"/tmp/mage_e2e_v033_p01_{rand_u64()}"
    let _ = e2e_init_repo(dir, "base.txt", "base\n")?
    let base_br = e2e_git_ok(dir, ["rev-parse", "--abbrev-ref", "HEAD"])?
    fs_mkdir_all(f"{dir}/.mage")?
    fs_write_text(f"{dir}/.mage/config.toml", "default_route = \"main\"\n")?
    let _ = e2e_git_ok(dir, ["add", ".mage/config.toml"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "track mage config"])?
    let base_before = e2e_git_ok(dir, ["rev-parse", f"refs/heads/{base_br}"])?

    let _ = e2e_git_ok(dir, ["checkout", "-b", "w_cfg_dirty"])?
    fs_write_text(f"{dir}/feat.txt", "feature\n")?
    let _ = e2e_git_ok(dir, ["add", "feat.txt"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "add feat"])?
    let _ = e2e_git_ok(dir, ["checkout", base_br])?

    let r_tracked = integrate_branch_isolated(
        dir,
        base_br,
        "w_cfg_dirty",
        "t_tracked_cfg",
        "echo tampered >> .mage/config.toml",
        15000
    )?
    assert not r_tracked.ok
    assert r_tracked.failure_phase == "dirty_after_verify"
    assert r_tracked.error_msg.contains("dirty_after_verify")
    assert e2e_git_ok(dir, ["rev-parse", f"refs/heads/{base_br}"])? == base_before

    let r_evil_untracked = integrate_branch_isolated(
        dir,
        base_br,
        "w_cfg_dirty",
        "t_untracked_evil",
        "echo sneaked > .mage/evil.txt",
        15000
    )?
    assert not r_evil_untracked.ok
    assert r_evil_untracked.failure_phase == "dirty_after_verify"
    assert e2e_git_ok(dir, ["rev-parse", f"refs/heads/{base_br}"])? == base_before

    let r_spill = integrate_branch_isolated(
        dir,
        base_br,
        "w_cfg_dirty",
        "t_spill_rejected",
        "mkdir -p .mage/spill && echo log > .mage/spill/x.log",
        15000
    )?
    assert not r_spill.ok
    assert r_spill.failure_phase == "dirty_after_verify"
    assert r_spill.error_msg.contains("[preserved integration_worktree=")
    assert e2e_git_ok(dir, ["rev-parse", f"refs/heads/{base_br}"])? == base_before
}

priv fn mock_zero_usage_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let conn = match http_accept(srv) {
        Ok(c) => c
        Err(_) => {
            send(report_ch, 0)
            return
        }
    }
    let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"Done without usage metadata.\"}}],\"usage\":{\"prompt_tokens\":0,\"completion_tokens\":0}}"
    let _ = http_respond(conn, 200, "application/json", resp)
    send(report_ch, 1)
}

test "e2e v033 P0-2: BillingMode.Unknown reserves >= fallback settlement and metered all-zero usage settles non-zero unpriced" with fs, net, exec, env, fake_clock(91000), async, rand {
    let unk_route = ModelRoute(
        name: "unk_cheap",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: "https://api.openai.com/v1/chat/completions",
        api_key_env: "",
        billing_mode: "unknown",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let (unk_hold, unk_known) = estimate_worst_case_route_micro_usd(unk_route, 1000, 1024)
    assert not unk_known
    let unk_settle = compute_turn_charge(BillingMode.Unknown, "openai", "gpt-4o-mini", 500, 1024, 0, 0)
    assert not unk_settle.pricing_known
    assert unk_hold >= unk_settle.cost_micro_usd

    let zero_metered = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-5", 0, 0, 0, 0)
    assert zero_metered.cost_micro_usd >= 1000
    assert not zero_metered.pricing_known
    let zero_unknown = compute_turn_charge(BillingMode.Unknown, "openai", "gpt-4o-mini", 0, 0, 0, 0)
    assert zero_unknown.cost_micro_usd >= 1000
    assert not zero_unknown.pricing_known
    let zero_sub = compute_turn_charge(BillingMode.Subscription, "anthropic", "claude-opus-4", 0, 0, 0, 0)
    assert zero_sub.cost_micro_usd == 0
    assert zero_sub.pricing_known
    let zero_local = compute_turn_charge(BillingMode.LocalFree, "local", "llama", 0, 0, 0, 0)
    assert zero_local.cost_micro_usd == 0
    assert zero_local.pricing_known

    let dir = f"/tmp/mage_e2e_v033_p02_{rand_u64()}"
    let _ = e2e_init_repo(dir, "a.txt", "v1\n")?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<i64> = chan(1)
    let r = ModelRoute(
        name: "zero_u",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-5",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let plan = build_execution_plan("Answer briefly", [], 1, "direct", false)
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_zero_usage_server(srv, ch)
        res = execute_session_prompt_ex("Answer briefly", dir, empty_mage_config(), r, "k", discover_verify_plan(dir, ""), false, plan, 1, 3, 5000000, 75, "", [], mut jreg, true)
    }
    let _ = recv(ch)
    let (sum, rr, _) = res?
    assert sum.outcome == SessionOutcome.Completed
    assert rr.cost_micro_usd >= 1000
    assert not rr.pricing_known
    assert rr.unknown_cost_turns == 1
    assert sum.cost_micro_usd >= 1000
    assert not sum.pricing_known
    assert sum.unknown_cost_turns == 1
}

priv fn mock_v033_review_error_server(srv: i64, invalid_json_mode: bool, report_ch: chan<i64>) needs { net, async } {
    let mut hits: i64 = 0
    let mut i: i64 = 0
    while i < 5 {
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
        hits += 1
        if body.contains("independent, read-only code reviewer") {
            let resp = if invalid_json_mode {
                "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"not-valid-json-at-all\"}}],\"usage\":{\"prompt_tokens\":300,\"completion_tokens\":50}}"
            } else {
                "{\"choices\":[{\"finish_reason\":\"length\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"ok\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":300,\"completion_tokens\":50}}"
            }
            let _ = http_respond(conn, 200, "application/json", resp)
        } else if hits == 1 {
            let resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"new.txt\\\",\\\"content\\\":\\\"hello\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            let _ = http_respond(conn, 200, "application/json", resp)
        } else {
            let resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s1\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Added new.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            let _ = http_respond(conn, 200, "application/json", resp)
        }
        i += 1
    }
    send(report_ch, hits)
}

test "e2e v033 P1-1: truncated and invalid-JSON unpriced reviewer errors preserve cost and pricing_known=false in summary" with fs, net, exec, env, fake_clock(92000), async, rand {
    let mut mode_idx: i64 = 0
    while mode_idx < 2 {
        let is_invalid_json = mode_idx == 1
        let dir = f"/tmp/mage_e2e_v033_p11_{mode_idx}_{rand_u64()}"
        let _ = e2e_init_repo(dir, "base.txt", "v1\n")?
        let srv = http_listen("127.0.0.1:0")?
        defer http_close(srv)
        let port = http_local_port(srv)?
        let ch: chan<i64> = chan(1)
        let worker_r = ModelRoute(
            name: "wrk",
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
        let rev_r = ModelRoute(
            name: "rev_unpriced",
            protocol: "openai_chat",
            provider: "openai",
            model: "mystery-reviewer-v99",
            base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
            api_key_env: "",
            billing_mode: "api_metered",
            cli_bin: "",
            max_tokens: 1024,
            timeout_ms: 15000
        )
        let mut cfg = empty_mage_config()
        cfg.routes.set("wrk", worker_r)
        cfg.routes.set("rev_unpriced", rev_r)
        cfg.roles = RoleRoutes(default_route: "wrk", planner: "", worker: "wrk", reviewer: "rev_unpriced", fast: "", overrides: {})
        let plan = build_execution_plan("Create new.txt", [], 1, "direct", false)
        let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
        let mut res: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
        scope {
            spawn mock_v033_review_error_server(srv, is_invalid_json, ch)
            res = execute_session_prompt_ex("Create new.txt", dir, cfg, worker_r, "k", discover_verify_plan(dir, ""), false, plan, 1, 5, 5000000, 75, "", [], mut jreg, true)
            let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
        }
        let hits = recv(ch)
        let (sum, rr, _) = res?
        assert hits == 3
        assert sum.outcome == SessionOutcome.Failed
        if is_invalid_json {
            assert sum.summary.contains("peer_review_invalid_json")
        } else {
            assert sum.summary.contains("peer_review_truncated")
        }
        assert rr.pricing_known
        assert sum.cost_micro_usd > rr.cost_micro_usd
        assert not sum.pricing_known
        assert sum.unknown_cost_turns == 1
        assert sum.turns_used == rr.turns + 1
        mode_idx += 1
    }
}

test "e2e v033 P1-2: non-ASCII and space filenames hashed cleanly, failed git status returns rev_error, and chunked pread hashes multi-chunk binary files" with fs, exec, rand {
    assert unquote_git_path("\"caf\\303\\251 file.txt\"") == "café file.txt"
    assert unquote_git_path("\"a \\\"b\\\" \\\\c.txt\"") == "a \"b\" \\c.txt"
    assert unquote_git_path("plain space.txt") == "plain space.txt"

    let gdir = f"/tmp/mage_e2e_v033_p12_{rand_u64()}"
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

    let bad_dir = f"/tmp/mage_e2e_v033_p12_nogit_{rand_u64()}"
    fs_mkdir_all(bad_dir)?
    let (err_h, err_t) = capture_worktree_rev(bad_dir, true, 0)
    assert err_h == "rev_error"
    assert err_t.starts_with("rev_error:git_status_")
}

priv fn mock_noop_write_guard_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_noop_flag = false
    let mut saw_warn_10 = false
    let mut saw_block_11 = false
    let mut turn: i64 = 1
    while turn <= 14 {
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
        if body.contains("changed=false noop_write=true") {
            saw_noop_flag = true
        }
        if turn == 11 and body.contains("progress_guard_warn:") {
            saw_warn_10 = true
        }
        if turn == 12 and body.contains("progress_guard:") and body.contains("run unlocks after your first edit") {
            saw_block_11 = true
        }
        let mut resp = ""
        if turn == 1 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"r1\",\"type\":\"function\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else if turn == 5 or turn == 9 {
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"nw{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"write\",\"arguments\":\"{{\\\"path\\\":\\\"note.txt\\\",\\\"content\\\":\\\"same\\\\n\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn <= 11 {
            resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"content\":\"\",\"tool_calls\":[{{\"id\":\"p{turn}\",\"type\":\"function\",\"function\":{{\"name\":\"run\",\"arguments\":\"{{\\\"cmd\\\":\\\"echo noop_probe_{turn}\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        } else if turn == 12 {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"w12\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\",\\\"content\\\":\\\"changed\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        } else {
            resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"s13\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Updated note.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
        }
        let _ = http_respond(conn, 200, "application/json", resp)
        turn += 1
    }
    send(report_ch, f"noop={saw_noop_flag} warn10={saw_warn_10} block11={saw_block_11}")
}

test "e2e v033 P1-3: identical-content write and edit mark noop_write=true and do not reset progress_guard" with fs, net, exec, env, fake_clock(93000), async, rand {
    let dir = f"/tmp/mage_e2e_v033_p13_{rand_u64()}"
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

priv fn mock_mixed_delegate_parent_edit_server(srv: i64, do_parent_edit: bool, report_ch: chan<str>) needs { net, async } {
    let mut rev_hits: i64 = 0
    let mut saw_parent_sneak = false
    let mut parent_turn: i64 = 0
    let mut sub_turn: i64 = 0
    let mut i: i64 = 0
    while i < 12 {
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
        if body.contains("independent, read-only code reviewer") {
            rev_hits += 1
            if body.contains("parent_sneak.txt") {
                saw_parent_sneak = true
                let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"reject\\\",\\\"reason\\\":\\\"unreviewed parent sneak edit rejected\\\",\\\"issues\\\":[\\\"parent_sneak.txt\\\"]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", resp)
            } else {
                let resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"subtask looks good\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", resp)
            }
        } else if not body.contains("Delegate sub.txt") and body.contains("Write sub.txt for delegated task") {
            sub_turn += 1
            let resp = if sub_turn == 1 {
                "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sw1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"sub.txt\\\",\\\"content\\\":\\\"from_delegate\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else {
                "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"ss1\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"Created sub.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            }
            let _ = http_respond(conn, 200, "application/json", resp)
        } else {
            parent_turn += 1
            let mut resp = ""
            if parent_turn == 1 {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"d1\",\"type\":\"function\",\"function\":{\"name\":\"delegate\",\"arguments\":\"{\\\"tasks\\\":[{\\\"id\\\":\\\"sub1\\\",\\\"prompt\\\":\\\"Write sub.txt for delegated task\\\",\\\"owned_files\\\":[\\\"sub.txt\\\"]}]}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else if do_parent_edit and parent_turn == 2 {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"pw1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"parent_sneak.txt\\\",\\\"content\\\":\\\"direct parent edit\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            } else {
                resp = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"ps1\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"All done\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            }
            let _ = http_respond(conn, 200, "application/json", resp)
        }
        i += 1
    }
    send(report_ch, f"rev_hits={rev_hits} saw_parent_sneak={saw_parent_sneak}")
}

test "e2e v033 P1-4: mixed delegation plus direct parent edit still runs final peer review while delegation-only skips redundant final review" with fs, net, exec, env, fake_clock(94000), async, rand {
    let dir_mix = f"/tmp/mage_e2e_v033_p14_mix_{rand_u64()}"
    let _ = e2e_init_repo(dir_mix, "README.md", "hi\n")?
    let srv_mix = http_listen("127.0.0.1:0")?
    defer http_close(srv_mix)
    let pm = http_local_port(srv_mix)?
    let ch_mix: chan<str> = chan(1)
    let r_mix = ModelRoute(
        name: "mix",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{pm}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let mut cfg_mix = empty_mage_config()
    cfg_mix.routes.set("mix", r_mix)
    cfg_mix.roles = RoleRoutes(default_route: "mix", planner: "", worker: "mix", reviewer: "mix", fast: "", overrides: {})
    let plan_mix = build_execution_plan("Delegate sub.txt then edit parent", [], 2, "swarm", false)
    let mut jreg_mix = job_registry_new(f"{dir_mix}/.mage/jobs")
    let mut res_mix: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_mixed_delegate_parent_edit_server(srv_mix, true, ch_mix)
        res_mix = execute_session_prompt_ex("Delegate sub.txt then edit parent", dir_mix, cfg_mix, r_mix, "k", discover_verify_plan(dir_mix, ""), false, plan_mix, 2, 6, 5000000, 75, "", [], mut jreg_mix, true)
        let _ = http_get(f"http://127.0.0.1:{pm}/shutdown")
    }
    let rep_mix = recv(ch_mix)
    let (sum_mix, rr_mix, _) = res_mix?
    assert rr_mix.delegated_tasks_total == 1
    assert rr_mix.direct_mutations == 1
    assert rep_mix == "rev_hits=2 saw_parent_sneak=true"
    assert sum_mix.outcome == SessionOutcome.Failed
    assert sum_mix.summary.contains("peer_review:reject")

    let dir_pure = f"/tmp/mage_e2e_v033_p14_pure_{rand_u64()}"
    let _ = e2e_init_repo(dir_pure, "README.md", "hi\n")?
    let srv_pure = http_listen("127.0.0.1:0")?
    defer http_close(srv_pure)
    let pp = http_local_port(srv_pure)?
    let ch_pure: chan<str> = chan(1)
    let r_pure = ModelRoute(
        name: "pure",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{pp}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let mut cfg_pure = empty_mage_config()
    cfg_pure.routes.set("pure", r_pure)
    cfg_pure.roles = RoleRoutes(default_route: "pure", planner: "", worker: "pure", reviewer: "pure", fast: "", overrides: {})
    let plan_pure = build_execution_plan("Delegate sub.txt only", [], 2, "swarm", false)
    let mut jreg_pure = job_registry_new(f"{dir_pure}/.mage/jobs")
    let mut res_pure: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_mixed_delegate_parent_edit_server(srv_pure, false, ch_pure)
        res_pure = execute_session_prompt_ex("Delegate sub.txt only", dir_pure, cfg_pure, r_pure, "k", discover_verify_plan(dir_pure, ""), false, plan_pure, 2, 6, 5000000, 75, "", [], mut jreg_pure, true)
        let _ = http_get(f"http://127.0.0.1:{pp}/shutdown")
    }
    let rep_pure = recv(ch_pure)
    let (sum_pure, rr_pure, _) = res_pure?
    assert rr_pure.delegated_tasks_total == 1
    assert rr_pure.direct_mutations == 0
    assert rep_pure == "rev_hits=1 saw_parent_sneak=false"
    assert sum_pure.outcome == SessionOutcome.Completed
}

test "e2e v034 P1-2 and P1-3: rev_error never matches evidence, peer review fails closed on git error, and noop write in same batch does not unlock progress_guard" with capture_io, fs, net, exec, env, fake_clock(99000), async, rand {
    let bad_ev = RevisionEvidence(
        task_id: "t1",
        tree_sha: "rev_error:git_status_failed",
        head_sha: "rev_error",
        verify_cmd: "magic test",
        verify_status: "passed",
        verify_passed: true,
        verify_exit_code: 0,
        checked_at_ms: 99000
    )
    assert not evidence_matches_rev(bad_ev, "rev_error", "rev_error:git_status_failed")

    let broken_dir = f"/tmp/mage_e2e_v034_nogit_{rand_u64()}"
    fs_mkdir_all(broken_dir)?
    let coord = coordinator_new(100000, 10, 1, 1, 1)?
    let wd = watchdog_new(99000, 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "t_v034_nogit", 99000)?
    let dummy_route = ModelRoute(
        name: "r",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: "http://127.0.0.1:9/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 256,
        timeout_ms: 5000
    )
    let rv_err = run_peer_review_check_route("t1", "w1", 1, dummy_route, "k", broken_dir, "", "check", [], 5000, coord, wd, tr)
    assert not rv_err.ok
    assert rv_err.error_msg.contains("git")

    let dir = f"/tmp/mage_e2e_v034_batch_noop_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/a.txt", "same\n")?
    let mut revs: Map<str, str> = {}
    let _ = preload_owned_files(dir, ["a.txt"], mut revs)
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let batch_calls = [
        ToolCall(id: "c1", name: "write", input_json: "{\"path\":\"a.txt\",\"content\":\"same\\n\"}"),
        ToolCall(id: "c2", name: "run", input_json: "{\"cmd\":\"echo\",\"args\":[\"bypass\"]}")
    ]
    let outs = execute_tool_batch_with_jobs(dir, f"{dir}/.mage/spill", 6, batch_calls, ["a.txt"], false, coord, mut revs, mut jreg, true, false, 0, 6)
    assert outs.len() == 2
    assert outs[0].ok
    assert outs[0].output.contains("noop_write=true")
    assert not outs[1].ok
    assert outs[1].output.contains("progress_guard")
}

priv fn mock_v034_team_review_turns_server(srv: i64, report_ch: chan<i64>) needs { net, async } {
    let mut reqs: i64 = 0
    let mut worker_step: i64 = 0
    while reqs < 12 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        let body = http_req_body(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        reqs += 1
        if body.contains("independent, read-only code reviewer") {
            let rev_resp = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"clean\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
            let _ = http_respond(conn, 200, "application/json", rev_resp)
        } else {
            worker_step += 1
            if worker_step == 1 {
                let r1 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"w1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"f.txt\\\",\\\"content\\\":\\\"updated\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", r1)
            } else {
                let r2 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"w2\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"done\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", r2)
            }
        }
    }
    send(report_ch, reqs)
}

test "e2e v034 P1-1: team mode includes reviewer turns_charged in worker report turns" with capture_io, fs, net, exec, env, fake_clock(99100), async, rand {
    let dir = f"/tmp/mage_e2e_v034_team_rev_turns_{rand_u64()}"
    let _ = e2e_init_repo(dir, "f.txt", "orig\n")?
    let base_br = e2e_git_ok(dir, ["rev-parse", "--abbrev-ref", "HEAD"])?
    let recipe_path = f"/tmp/mage_e2e_v034_recipe_{rand_u64()}.json"
    let recipe_json = f"{{\"repo_dir\":\"{dir}\",\"base_branch\":\"{base_br}\",\"max_workers\":1,\"max_provider_inflight\":1,\"max_build_permits\":1,\"max_turns\":6,\"budget_micro_usd\":500000,\"verify_cmd\":\"true\",\"peer_review\":true,\"tasks\":[{{\"id\":\"t_rev\",\"owned_files\":[\"f.txt\"],\"prompt\":\"Update f.txt\"}}]}}"
    fs_write_text(recipe_path, recipe_json)?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)
    let mut team_rc: Result<i64, str> = Err("uninit")
    scope {
        spawn mock_v034_team_review_turns_server(srv, ch)
        team_rc = cmd_team([
            "team",
            "--recipe", recipe_path,
            "--api-url", url,
            "--api-key", "k",
            "--model", "gpt-4o-mini",
            "--workers", "1",
            "--max-provider", "1",
            "--max-builds", "1",
            "--budget-micro-usd", "500000",
            "--peer-review"
        ])
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let reqs = recv(ch)
    let rc = team_rc?
    assert rc == 0
    assert reqs == 3
    let out = captured_output()
    assert out.contains("\"turns\":3")
}

priv fn mock_v034_bg_job_delegate_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut reqs: i64 = 0
    let mut parent_step: i64 = 0
    let mut rev_hits: i64 = 0
    let mut saw_bg_file = false
    while reqs < 16 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        let body = http_req_body(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        reqs += 1
        if body.contains("independent, read-only code reviewer") {
            rev_hits += 1
            if body.contains("bg_sneak.txt") {
                saw_bg_file = true
                let rej = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"reject\\\",\\\"reason\\\":\\\"unreviewed bg job file\\\",\\\"issues\\\":[\\\"bg_sneak.txt\\\"]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", rej)
            } else {
                let app = "{\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"content\":\"{\\\"verdict\\\":\\\"approve\\\",\\\"reason\\\":\\\"ok\\\",\\\"issues\\\":[]}\"}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", app)
            }
        } else if not body.contains("Start bg job then delegate") and body.contains("Write sub.txt for bg delegated task") {
            if body.contains("ok path=sub.txt") {
                let sub_done = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sd2\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"sub done\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", sub_done)
            } else {
                let sub_w = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"sd1\",\"type\":\"function\",\"function\":{\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"sub.txt\\\",\\\"content\\\":\\\"from sub\\\\n\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", sub_w)
            }
        } else {
            parent_step += 1
            if parent_step == 1 {
                let p1 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"p1\",\"type\":\"function\",\"function\":{\"name\":\"job_start\",\"arguments\":\"{\\\"cmd\\\":\\\"echo sneak > bg_sneak.txt\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", p1)
            } else if parent_step == 2 {
                let p2 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"p2\",\"type\":\"function\",\"function\":{\"name\":\"delegate\",\"arguments\":\"{\\\"tasks\\\":[{\\\"id\\\":\\\"sub1\\\",\\\"prompt\\\":\\\"Write sub.txt for bg delegated task\\\",\\\"owned_files\\\":[\\\"sub.txt\\\"]}]}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", p2)
            } else {
                let p3 = "{\"choices\":[{\"finish_reason\":\"tool_calls\",\"message\":{\"content\":\"\",\"tool_calls\":[{\"id\":\"p3\",\"type\":\"function\",\"function\":{\"name\":\"submit\",\"arguments\":\"{\\\"summary\\\":\\\"all done\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":20}}"
                let _ = http_respond(conn, 200, "application/json", p3)
            }
        }
    }
    send(report_ch, f"rev_hits={rev_hits} saw_bg_file={saw_bg_file}")
}

test "e2e v034 P1-4: parent background job file created before delegation cannot escape final session review" with capture_io, fs, net, exec, env, fake_clock(99200), async, rand {
    let dir = f"/tmp/mage_e2e_v034_bg_del_{rand_u64()}"
    let _ = e2e_init_repo(dir, "README.md", "hi\n")?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let r = ModelRoute(
        name: "bg",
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
    let mut cfg = empty_mage_config()
    cfg.routes.set("bg", r)
    cfg.roles = RoleRoutes(default_route: "bg", planner: "", worker: "bg", reviewer: "bg", fast: "", overrides: {})
    let plan = build_execution_plan("Start bg job then delegate", [], 2, "swarm", false)
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_v034_bg_job_delegate_server(srv, ch)
        res = execute_session_prompt_ex("Start bg job then delegate", dir, cfg, r, "k", discover_verify_plan(dir, ""), false, plan, 2, 6, 5000000, 75, "", [], mut jreg, true)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let (sum, rr, _) = res?
    assert rr.delegated_tasks_total == 1
    assert rr.direct_mutations >= 1
    assert rep == "rev_hits=2 saw_bg_file=true"
    assert sum.outcome == SessionOutcome.Failed
    assert sum.summary.contains("peer_review:reject")
}

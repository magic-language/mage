import ../src/main

priv fn follow_git(dir: str, args: [str]) -> Result<void, str> needs { exec } {
    let env: Map<str, str> = {}
    let (rc, _, err) = exec_run_ex("git", args, dir, env, "", 10000)?
    if rc != 0 { return Err(err) }
    return Ok()
}

priv fn follow_server(server: i64, scenario: str, counts: chan<i64>) needs { net, async } {
    let mut calls = 0
    while true {
        let conn = match http_accept(server) {
            Ok(c) => c
            Err(_) => break
        }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            break
        }
        calls += 1
        let body = if scenario == "blocked" and calls == 1 {
            r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"new.txt\",\"content\":\"created\"}"}},{"id":"e","type":"function","function":{"name":"edit","arguments":"{\"path\":\"old.txt\",\"expected_rev\":\"000000000000\",\"old_text\":\"before\",\"new_text\":\"after\"}"}},{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Changed both\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else if scenario == "blocked" {
            r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Blocked. I could not finish old.txt. Do not merge."}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else if scenario == "inline" {
            r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"utility.mg\",\"content\":\"fn square(x: i64) -> i64 { return \\\"bad\\\" }\\n\"}"}},{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Added square\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else if calls == 1 {
            r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"r","type":"function","function":{"name":"read","arguments":"{\"path\":\"old.txt\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else if calls == 2 {
            r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"e","type":"function","function":{"name":"edit","arguments":"{\"path\":\"old.txt\",\"old_text\":\"before\",\"new_text\":\"after\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else {
            r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Changed old.txt\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        }
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(counts, calls)
}

struct FollowTeam {
    calls: i64
    success: bool
    trace: str
    old: str
    added: bool
    mode: str
}

priv fn follow_team(scenario: str) -> Result<FollowTeam, str> needs { fs, net, exec, env, clock, async, rand, io } {
    let root = f"/tmp/mage_follow_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/old.txt", "before\n")?
    if scenario == "mode" { fs_chmod(f"{dir}/old.txt", 384)? }
    if scenario == "project" {
        fs_write_text(f"{dir}/mage.toml", "default_verify_cmd = \"grep -qx before old.txt\"\n")?
        let cfg = load_mage_config_with_user(dir, "")?
        assert cfg.default_verify_cmd == "grep -qx before old.txt"
        let base = run_verify_plan(dir, discover_verify_plan(dir, cfg.default_verify_cmd))
        assert base.exit_code == 0
    }
    follow_git(dir, ["init", "-b", "main"])?
    follow_git(dir, ["config", "user.name", "Yatharth Gupta"])?
    follow_git(dir, ["config", "user.email", "95569637+Warlord-K@users.noreply.github.com"])?
    follow_git(dir, ["add", "."])?
    follow_git(dir, ["commit", "-m", "initial state"])?
    let turns = if scenario == "inline" { 1 } else if scenario == "blocked" { 2 } else { 3 }
    let verify = if scenario == "blank" { "\"verify_cmd\":\"grep -qx before old.txt\"," } else if scenario == "mode" or scenario == "blocked" { "\"verify_cmd\":\"test -s old.txt\"," } else if scenario == "inline" { "\"allow_unverified\":true," } else { "" }
    let prompt = if scenario == "inline" { "Add a square function in utility.mg" } else if scenario == "blocked" { "Create new.txt and change old.txt" } else { "Replace before with after in old.txt" }
    let recipe = f"{root}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"max_workers\":1,\"max_turns_per_worker\":{turns},{verify}\"budget_micro_usd\":1000000,\"tasks\":[{{\"id\":\"change\",\"owned_files\":[\"old.txt\",\"new.txt\",\"utility.mg\"],\"prompt\":\"{prompt}\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let counts: chan<i64> = chan(1)
    let log = f"{root}/trace"
    let mut argv = ["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--trace", log]
    if scenario == "blank" {
        argv.push("--verify-cmd")
        argv.push("  ")
    }
    let mut rc: Result<i64, str> = Err("not started")
    scope {
        spawn follow_server(server, scenario, counts)
        rc = cmd_team(argv)
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let calls = recv(counts)
    let trace = fs_read_text(log)?
    let old = fs_read_text(f"{dir}/old.txt")?
    let added = fs_exists(f"{dir}/new.txt")? or fs_exists(f"{dir}/utility.mg")?
    let env: Map<str, str> = {}
    let (stat_rc, mode, err) = exec_run_ex("stat", ["-c", "%a", "old.txt"], dir, env, "", 5000)?
    if stat_rc != 0 { return Err(err) }
    let _ = exec_run("rm", ["-r", "--", root], "/tmp", 5000)?
    return Ok(FollowTeam(calls: calls, success: rc.is_ok(), trace: trace, old: old, added: added, mode: mode.trim()))
}

test "asking for help after a rejected submit does not authorize a partial merge" with capture_io, fs, net, exec, env, fake_clock(529100), async, rand {
    let r = follow_team("blocked")?
    assert r.calls == 2
    assert r.trace.contains("stale_revision")
    assert r.old == "before\n"
    assert not r.added
    assert not r.success
}

test "a failed inline type check blocks same-turn submission of invalid Magic" with capture_io, fs, net, exec, env, fake_clock(529200), async, rand {
    let r = follow_team("inline")?
    assert r.calls == 1
    assert r.trace.contains("\"tool\":\"magic_check\"")
    assert r.trace.contains("\"exit_code\":1")
    assert not r.added
    assert not r.success
}

test "team promotion preserves a tracked private file in the original checkout" with capture_io, fs, net, exec, env, fake_clock(529300), async, rand {
    let r = follow_team("mode")?
    assert r.calls == 3
    assert r.mode == "600"
    if r.success { assert r.old == "after\n" } else { assert r.old == "before\n" }
}

test "an omitted recipe verifier respects the project default_verify_cmd" with capture_io, fs, net, exec, env, fake_clock(529400), async, rand {
    let r = follow_team("project")?
    assert r.calls == 3
    assert r.old == "before\n"
    assert not r.success
}

test "a whitespace CLI override cannot silently disable an explicit recipe verifier" with capture_io, fs, net, exec, env, fake_clock(529500), async, rand {
    let r = follow_team("blank")?
    assert r.old == "before\n"
    assert not r.success
}

priv fn follow_direct(scenario: str, turns: i64) -> Result<(str, str), str> needs { fs, net, exec, env, clock, async, rand } {
    let dir = f"/tmp/mage_follow_direct_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/old.txt", "before\n")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let counts: chan<i64> = chan(1)
    let route = default_single_route(f"http://127.0.0.1:{port}/v1/chat/completions", "", "gpt-4.1")
    let coord = coordinator_new(1000000, 4, 1, 1, 1)?
    let wd = watchdog_new(now_ms(), 1, [], 90000, 180000)
    let log = f"{dir}/trace"
    let tr = trace_new_with_run_id(log, "follow_direct", now_ms())?
    let mut result: Result<(RunResult, [CanonicalMessage]), str> = Err("not started")
    let goal = if scenario == "blocked" { "Create new.txt and update old.txt" } else { "Add a square function to utility.mg" }
    scope {
        spawn follow_server(server, scenario, counts)
        result = run_agent_worker_route("t1", "w1", route, "synthetic", dir, "", [], true, false, false, "", 1, goal, [], turns, 75, coord, wd, tr)
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let (run, history) = result?
    let mut feedback = ""
    for msg in history {
        if msg.role == "tool" { feedback += msg.content }
    }
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    return Ok((run.status, feedback))
}

test "a direct worker stays blocked when a rejected batch is followed by a request for help" with fs, net, exec, env, fake_clock(529800), async, rand {
    let (status, feedback) = follow_direct("blocked", 2)?
    assert feedback.contains("stale_revision")
    assert status != "completed" and status != "submitted"
}

test "a direct worker cannot submit a known type error in the same turn" with fs, net, exec, env, fake_clock(529900), async, rand {
    let (status, feedback) = follow_direct("inline", 1)?
    assert feedback.contains("check_status=failed")
    assert status != "completed" and status != "submitted"
}

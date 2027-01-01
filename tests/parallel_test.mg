import ../src/adapters
import ../src/billing
import ../src/budget
import ../src/config
import ../src/coordinator
import ../src/loop_guard
import ../src/main
import ../src/oracle
import ../src/provider
import ../src/refinery
import ../src/review
import ../src/tools
import ../src/trace
import ../src/wal
import ../src/watchdog
import ./support/promotion
import ./support/worker
import std/http as http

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
    follow_git(dir, ["config", "user.name", "Test User"])?
    follow_git(dir, ["config", "user.email", "test@example.com"])?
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

priv fn team_git(dir: str, args: [str]) -> Result<void, str> needs { exec } {
    let env: Map<str, str> = {}
    let (rc, _, err) = exec_run_ex("git", args, dir, env, "", 10000)?
    if rc != 0 { return Err(err) }
    return Ok()
}

priv fn team_gateway(server: i64, partial: bool, count: chan<i64>) needs { net, async } {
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
        let body = if partial {
            r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"new.txt\",\"content\":\"created\"}"}},{"id":"e","type":"function","function":{"name":"edit","arguments":"{\"path\":\"old.txt\",\"expected_rev\":\"000000000000\",\"old_text\":\"old\",\"new_text\":\"updated\"}"}},{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Both files updated\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
        } else if calls == 1 {
            r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"new.txt\",\"content\":\"created\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.04}}"#
        } else if calls == 2 {
            r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Created new.txt\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.16}}"#
        } else {
            r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"{\"verdict\":\"approve\",\"reason\":\"ok\",\"issues\":[]}"}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.05}}"#
        }
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(count, calls)
}

priv fn team_team(scenario: str) -> Result<(i64, bool, bool, str), str> needs { fs, net, exec, env, clock, async, rand, io } {
    let partial = scenario == "partial"
    let discover = scenario == "discover"
    let root = f"/tmp/mage_team_team_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/old.txt", "old\n")?
    team_git(dir, ["init", "-b", "main"])?
    team_git(dir, ["config", "user.name", "Test User"])?
    team_git(dir, ["config", "user.email", "test@example.com"])?
    if discover {
        fs_write_text(f"{dir}/requirements.txt", "# standard library only\n")?
        fs_write_text(f"{dir}/test_contract.py", "import pathlib, unittest\nclass Contract(unittest.TestCase):\n    def test_generated_file(self):\n        p = pathlib.Path('new.txt')\n        if p.exists():\n            self.assertEqual(p.read_text(), 'valid')\n")?
        fs_write_text(f"{dir}/.gitignore", "__pycache__/\n")?
        let plan = discover_verify_plan(dir, "")
        assert plan.command == "python3 -m unittest discover"
        let baseline = run_verify_plan(dir, plan)
        assert baseline.exit_code == 0
    }
    team_git(dir, ["add", "."])?
    team_git(dir, ["commit", "-m", "fixture"])?
    let turns = if partial { 1 } else { 2 }
    let recipe = f"{root}/recipe.json"
    let prompt = if partial { "Create new.txt and update old.txt" } else { "Create new.txt" }
    let review = if scenario == "budget" { "true" } else { "false" }
    let verify = if discover { "" } else { "\"verify_cmd\":\"test -s old.txt\"," }
    let budget = if scenario == "budget" { 200000 } else { 1000000 }
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"max_workers\":1,\"max_turns_per_worker\":{turns},{verify}\"peer_review\":{review},\"budget_micro_usd\":{budget},\"tasks\":[{{\"id\":\"patch\",\"owned_files\":[\"new.txt\",\"old.txt\"],\"prompt\":\"{prompt}\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let count: chan<i64> = chan(1)
    let log = f"{root}/trace.jsonl"
    let mut rc: Result<i64, str> = Err("not started")
    scope {
        spawn team_gateway(server, partial, count)
        rc = cmd_team(["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--trace", log])
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let calls = recv(count)
    let promoted = fs_exists(f"{dir}/new.txt")?
    let trace = fs_read_text(log)?
    let _ = exec_run("rm", ["-r", "--", root], "/tmp", 5000)?
    return Ok((calls, promoted, rc.is_ok(), trace))
}

test "team refuses a partial patch after a rejected edit in the submit batch" with capture_io, fs, net, exec, env, fake_clock(172000), async, rand {
    let (calls, promoted, success, trace) = team_team("partial")?
    assert calls == 1
    assert trace.contains("stale_revision")
    assert not promoted
    assert not success
}

test "keyed team gateway cannot dispatch a peer review after worker spends the cap" with capture_io, fs, net, exec, env, fake_clock(173000), async, rand {
    let (calls, promoted, success, trace) = team_team("budget")?
    assert trace.contains("\"settled_micro_usd\":40000")
    assert trace.contains("\"settled_micro_usd\":160000")
    assert calls == 2
    assert not promoted
    assert not success
}

test "a recipe omitting verify_cmd must not promote a change that breaks a discoverable passing suite" with capture_io, fs, net, exec, env, fake_clock(174000), async, rand {
    let (_, promoted, success, _) = team_team("discover")?
    assert not promoted
    assert not success
}

test "a 12000 module checkout can start an isolated task" with fs, exec, rand, fake_clock(531000) {
    let dir = f"/tmp/modules_{rand_u64()}"
    fs_mkdir_all(dir)?
    let env: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("bash", ["-ec", r#"
git init -b main
git config user.name "Test User"
git config user.email "test@example.com"
for ((i=0; i<12000; i++)); do echo "def value(): return $i" >"mod$i.py"; done
git add .
git commit -qm base
"#], dir, env, "", 15000)?
    assert rc == 0
    let path = f"{dir}/worker"
    let added = rf_add_worktree(dir, path, "worker", "HEAD", 0)
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 10000)?
    assert added.is_ok()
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

priv fn scale_turn_in_tokens(sel: i64) -> i64 {
    return 100 + sel * 40
}

priv fn scale_turn_out_tokens(sel: i64) -> i64 {
    return 20 + sel * 10
}

priv fn scale_charge(sel: i64) -> i64 {
    let rec = compute_turn_charge(
        BillingMode.ApiMetered,
        "openai",
        "gpt-4o-mini",
        scale_turn_in_tokens(sel),
        scale_turn_out_tokens(sel),
        0,
        0
    )
    return rec.cost_micro_usd
}

priv fn scale_worker_sustained(coord: Mutex<Coordinator>, wid: i64, report: chan<i64>) needs { clock, async } {
    let _ = coord_acquire_worker(coord)
    let mut settled: i64 = 0
    let mut turn: i64 = 0
    while turn < 3 {
        let sel = (wid + turn) % 4
        let hold = 2000 + sel * 2000
        let charge = scale_charge(sel)
        match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, hold, 20000) {
            Ok(tup) {
                let (lease, _, _) = tup
                match coord_settle_provider_turn_ex(coord, move lease, charge, false) {
                    Ok(triple) {
                        let (_, over, _) = triple
                        if over == 0 {
                            settled = settled + charge
                        }
                    }
                    Err(_) {}
                }
            }
            Err(_) {}
        }
        turn = turn + 1
    }
    coord_release_worker(coord)
    send(report, settled)
}

test "scale 100 sustained metered workers reconcile exact independent spend" with fake_clock(1000), async {
    let coord = coordinator_new(500000, 500, 100, 25, 8)?
    let report: chan<i64> = chan(200)
    let t0 = clock_us()
    scope {
        for i in range(100) {
            spawn scale_worker_sustained(coord, i, report)
        }
    }
    let mut total: i64 = 0
    let mut w: i64 = 0
    while w < 100 {
        total = total + recv(report)
        w = w + 1
    }
    let elapsed_ms = (clock_us() - t0) / 1000
    let snap = coord_snapshot(coord)
    assert total == snap.spent_units
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.spent_units <= snap.cap_units
    assert snap.spent_units > 0
    assert snap.turns_used == 300
    assert snap.active_workers == 0
    assert snap.provider_inflight == 0
    assert snap.build_inflight == 0
    assert snap.total_ambiguous_forfeits == 0
    assert snap.total_forfeited_units == 0
    assert elapsed_ms < 5000
}

priv fn scale_hold_for(wid: i64) -> i64 {
    let sel = wid % 3
    if sel == 0 {
        return 2500
    }
    if sel == 1 {
        return 5000
    }
    return 10000
}

priv fn scale_exhaust_charge(hold: i64) -> i64 {
    if hold == 2500 {
        return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 10000, 1500, 0, 0).cost_micro_usd
    }
    if hold == 5000 {
        return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 20000, 3000, 0, 0).cost_micro_usd
    }
    return compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 40000, 6000, 0, 0).cost_micro_usd
}

priv fn scale_worker_exhaust(
    coord: Mutex<Coordinator>,
    wid: i64,
    report: chan<(str, i64)>
) needs { clock, async } {
    let hold = scale_hold_for(wid)
    let charge = scale_exhaust_charge(hold)
    let mut settled: i64 = 0
    let mut status = "completed"
    let mut turn: i64 = 0
    while turn < 3 {
        match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, hold, 25) {
            Ok(tup) {
                let (lease, _, _) = tup
                match coord_settle_provider_turn_ex(coord, move lease, charge, false) {
                    Ok(triple) {
                        let (_, over, _) = triple
                        if over > 0 {
                            status = "overrun"
                            break
                        }
                        settled = settled + charge
                    }
                    Err(_) {
                        status = "settle_error"
                        break
                    }
                }
            }
            Err(e) {
                if e == "budget_exhausted" {
                    status = "budget_exhausted"
                } else if e == "max_turns_reached" {
                    status = "max_turns_reached"
                } else {
                    status = "other_error"
                }
                break
            }
        }
        turn = turn + 1
    }
    send(report, (status, settled))
}

test "scale 100 concurrent workers hit hard budget exhaustion without hanging" with fake_clock(2000), async {
    let coord = coordinator_new(100000, 500, 100, 25, 8)?
    let report: chan<(str, i64)> = chan(200)
    let t0 = clock_us()
    scope {
        for i in range(100) {
            spawn scale_worker_exhaust(coord, i, report)
        }
    }
    let mut total: i64 = 0
    let mut exhausted: i64 = 0
    let mut completed: i64 = 0
    let mut bad: i64 = 0
    let mut w: i64 = 0
    while w < 100 {
        let (status, settled) = recv(report)
        total = total + settled
        if status == "budget_exhausted" {
            exhausted = exhausted + 1
        } else if status == "completed" {
            completed = completed + 1
        } else {
            bad = bad + 1
        }
        w = w + 1
    }
    let elapsed_ms = (clock_us() - t0) / 1000
    let snap = coord_snapshot(coord)
    assert exhausted + completed == 100
    assert bad == 0
    assert exhausted >= 1
    assert total == snap.spent_units
    assert snap.spent_units <= 100000
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.active_workers == 0
    assert snap.provider_inflight == 0
    assert elapsed_ms < 10000
}

priv fn scale_http_request() -> TurnRequest {
    return TurnRequest(
        system_prompt: "You are Mage.",
        messages: [CanonicalMessage(role: "user", content: "ping", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 512,
        timeout_ms: 20000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
}

priv fn scale_http_route(base_url: str) -> ModelRoute {
    return ModelRoute(
        name: "scale",
        protocol: "openrouter",
        provider: "openrouter",
        model: "gpt-4o-mini",
        base_url: base_url,
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 20000
    )
}

priv fn scale_mock_openrouter_server(srv: i64, done: chan<i64>) needs { net, async } {
    let mut handled: i64 = 0
    while true {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let _body = http_req_body(conn)
        handled = handled + 1
        let resp = "{\"provider\":\"MockProv\",\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"pong\"}}],\"usage\":{\"prompt_tokens\":120,\"completion_tokens\":30}}"
        let _ = http_respond(conn, 200, "application/json", resp)
    }
    send(done, handled)
}

priv fn scale_worker_http(
    coord: Mutex<Coordinator>,
    route: ModelRoute,
    payload: str,
    report: chan<i64>
) needs { net, clock, async } {
    let mut out: i64 = -1
    match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, 2000, 30000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let t0 = now_ms()
            match call_http_adapter(route, scale_http_request(), "test-key", payload, 20000, t0) {
                Ok(r) {
                    let charge = compute_turn_charge(
                        BillingMode.ApiMetered,
                        route.provider,
                        route.model,
                        r.usage.input_tokens,
                        r.usage.output_tokens,
                        r.usage.cache_read_tokens,
                        r.usage.cache_write_tokens
                    )
                    match coord_settle_provider_turn_ex(coord, move lease, charge.cost_micro_usd, false) {
                        Ok(triple) {
                            let (_, over, _) = triple
                            if over == 0 {
                                out = charge.cost_micro_usd
                            }
                        }
                        Err(_) {}
                    }
                }
                Err(_) {
                    let _ = coord_refund_provider_turn(coord, move lease)
                }
            }
        }
        Err(_) {}
    }
    send(report, out)
}

test "scale 100 concurrent http workers throttle through 20 provider permits" with net, fake_clock(3000), async {
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let route = scale_http_route(url)
    let payload = build_adapter_request_body(route, scale_http_request())?
    let coord = coordinator_new(500000, 500, 100, 20, 8)?
    let done: chan<i64> = chan(1)
    let report: chan<i64> = chan(200)
    let mut total: i64 = 0
    let mut ok_count: i64 = 0
    scope {
        spawn scale_mock_openrouter_server(srv, done)
        for i in range(100) {
            spawn scale_worker_http(coord, route, payload, report)
        }
        let mut w: i64 = 0
        while w < 100 {
            let v = recv(report)
            if v >= 0 {
                ok_count = ok_count + 1
                total = total + v
            }
            w = w + 1
        }
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let handled = recv(done)
    let expected_one = compute_turn_charge(BillingMode.ApiMetered, "openrouter", "gpt-4o-mini", 120, 30, 0, 0).cost_micro_usd
    let snap = coord_snapshot(coord)
    assert ok_count == 100
    assert handled == 100
    assert expected_one > 0
    assert total == expected_one * 100
    assert snap.spent_units == total
    assert snap.reserved_units == 0
    assert snap.overrun_units == 0
    assert snap.turns_used == 100
    assert snap.provider_inflight == 0
    assert snap.active_workers == 0
}

priv fn d3_field_i64(text: str, key: str) -> i64 {
    let parts = text.trim().split(" ")
    let mut i: i64 = 0
    while i < parts.len() {
        let part = parts[i]
        if part.starts_with(key) {
            let digits = part.slice(key.len(), part.len())
            match digits.parse_i64() {
                Some(v) { return v }
                None { return -1 }
            }
        }
        i += 1
    }
    return -1
}

priv fn d3_c_server_source() -> str {
    return r#"
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <unistd.h>

static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_inflight = 0;
static int g_peak = 0;
static int g_total = 0;
static long long g_billed = 0;
static char g_rep[512];

static const char *OK_BODY = "{\"provider\":\"MockProv\",\"choices\":[{\"finish_reason\":\"stop\",\"message\":{\"role\":\"assistant\",\"content\":\"d3\"}}],\"usage\":{\"prompt_tokens\":200,\"completion_tokens\":50}}";

static int read_req(int c, char *buf, int cap) {
  int have = 0;
  for (;;) {
    buf[have] = 0;
    char *sep = strstr(buf, "\r\n\r\n");
    if (sep != NULL) {
      int hlen = (int)(sep - buf) + 4;
      int cl = 0;
      char *p = buf;
      while (p < sep) {
        if (strncasecmp(p, "content-length:", 15) == 0) cl = atoi(p + 15);
        char *nl = strstr(p, "\r\n");
        if (nl == NULL || nl >= sep) break;
        p = nl + 2;
      }
      while (have < hlen + cl && have < cap - 1) {
        ssize_t n = recv(c, buf + have, (size_t)(cap - 1 - have), 0);
        if (n <= 0) return 0;
        have += (int)n;
      }
      return have > 0 ? 1 : 0;
    }
    if (have >= cap - 1) return 0;
    ssize_t n = recv(c, buf + have, (size_t)(cap - 1 - have), 0);
    if (n <= 0) return 0;
    have += (int)n;
  }
}

static void *handle_conn(void *arg) {
  int c = *(int *)arg;
  free(arg);
  char buf[16384];
  if (!read_req(c, buf, (int)sizeof(buf))) { close(c); return NULL; }
  if (strstr(buf, "GET /shutdown") != NULL) {
    int total = 0;
    int peak = 0;
    long long billed = 0;
    pthread_mutex_lock(&g_mu);
    total = g_total;
    peak = g_peak;
    billed = g_billed;
    pthread_mutex_unlock(&g_mu);
    FILE *rf = fopen(g_rep, "w");
    if (rf != NULL) {
      fprintf(rf, "total_reqs=%d peak_inflight=%d server_billed=%lld", total, peak, billed);
      fclose(rf);
    }
    const char *ok_body = "{\"ok\":true}";
    char oresp[512];
    int orl = snprintf(oresp, sizeof(oresp), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", (int)strlen(ok_body), ok_body);
    if (orl > 0) send(c, oresp, (size_t)orl, 0);
    close(c);
    _exit(0);
  }
  pthread_mutex_lock(&g_mu);
  g_inflight++;
  if (g_inflight > g_peak) g_peak = g_inflight;
  pthread_mutex_unlock(&g_mu);
  usleep(8000);
  char resp[2048];
  int rl = snprintf(resp, sizeof(resp), "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", (int)strlen(OK_BODY), OK_BODY);
  if (rl > 0) send(c, resp, (size_t)rl, 0);
  long long charge = (200LL * 150LL + 50LL * 600LL + 999LL) / 1000LL;
  pthread_mutex_lock(&g_mu);
  g_total++;
  g_billed += charge;
  if (g_inflight > 0) g_inflight--;
  pthread_mutex_unlock(&g_mu);
  close(c);
  return NULL;
}

int main(int argc, char **argv) {
  if (argc < 3) return 1;
  snprintf(g_rep, sizeof(g_rep), "%s", argv[2]);
  int s = socket(AF_INET, SOCK_STREAM, 0);
  if (s < 0) return 2;
  int one = 1;
  setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
  struct sockaddr_in a;
  memset(&a, 0, sizeof(a));
  a.sin_family = AF_INET;
  a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  a.sin_port = 0;
  if (bind(s, (struct sockaddr *)&a, sizeof(a)) != 0) return 3;
  socklen_t al = sizeof(a);
  getsockname(s, (struct sockaddr *)&a, &al);
  if (listen(s, 512) != 0) return 4;
  FILE *pf = fopen(argv[1], "w");
  if (pf == NULL) return 5;
  fprintf(pf, "%d", (int)ntohs(a.sin_port));
  fclose(pf);
  for (;;) {
    int *slot = (int *)malloc(sizeof(int));
    if (slot == NULL) break;
    int c = accept(s, NULL, NULL);
    if (c < 0) { free(slot); break; }
    *slot = c;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
    pthread_t th;
    if (pthread_create(&th, &attr, handle_conn, slot) != 0) { close(c); free(slot); }
    pthread_attr_destroy(&attr);
  }
  close(s);
  return 0;
}
"#
}

priv fn d3_client_source(port: i64, mage_src_dir: str) -> str {
    return f"import {mage_src_dir}/coordinator\nimport {mage_src_dir}/billing\nimport {mage_src_dir}/budget\nimport {mage_src_dir}/adapters\nimport {mage_src_dir}/config\npriv fn d3_req() -> TurnRequest {{\n    return TurnRequest(\n        system_prompt: \"You are Mage.\",\n        messages: [CanonicalMessage(role: \"user\", content: \"ping\", tool_call_id: \"\", tool_calls: [], continuation: [])],\n        tools: [],\n        max_tokens: 512,\n        timeout_ms: 20000,\n        stream: false,\n        provider_ignore: [],\n        workdir: \".\"\n    )\n}}\npriv fn d3_worker(coord: Mutex<Coordinator>, route: ModelRoute, payload: str, report: chan<i64>) needs {{ net, clock, async }} {{\n    let mut settled: i64 = 0\n    let mut turn: i64 = 0\n    while turn < 3 {{\n        match coord_acquire_provider_turn_for_mode(coord, BillingMode.ApiMetered, 2000, 120000) {{\n            Ok(tup) {{\n                let (lease, _, _) = tup\n                let t0 = now_ms()\n                match call_http_adapter(route, d3_req(), \"test-key\", payload, 20000, t0) {{\n                    Ok(r) {{\n                        let charge = compute_turn_charge(BillingMode.ApiMetered, route.provider, route.model, r.usage.input_tokens, r.usage.output_tokens, r.usage.cache_read_tokens, r.usage.cache_write_tokens)\n                        match coord_settle_provider_turn(coord, move lease, charge.cost_micro_usd, false) {{\n                            Ok(_) {{ settled = settled + charge.cost_micro_usd }}\n                            Err(_) {{}}\n                        }}\n                    }}\n                    Err(_) {{ let _ = coord_refund_provider_turn(coord, move lease) }}\n                }}\n            }}\n            Err(_) {{}}\n        }}\n        turn = turn + 1\n    }}\n    send(report, settled)\n}}\nfn main() needs {{ net, clock, io, async }} {{\n    let coord = match coordinator_new(5000000, 1000, 20, 8, 8) {{\n        Ok(c) => c\n        Err(_) => {{ print(\"ERR:coord\")\n            return }}\n    }}\n    let route = ModelRoute(name: \"d3\", protocol: \"openai_chat\", provider: \"openai\", model: \"gpt-4o-mini\", base_url: \"http://127.0.0.1:{port}/v1/chat/completions\", api_key_env: \"\", billing_mode: \"api_metered\", cli_bin: \"\", max_tokens: 1024, timeout_ms: 20000)\n    let payload = match build_adapter_request_body(route, d3_req()) {{\n        Ok(p) => p\n        Err(_) => {{ print(\"ERR:payload\")\n            return }}\n    }}\n    let report: chan<i64> = chan(300)\n    let mut total: i64 = 0\n    scope {{\n        for i in range(100) {{\n            spawn d3_worker(coord, route, payload, report)\n        }}\n        let mut w: i64 = 0\n        while w < 100 {{\n            total = total + recv(report)\n            w += 1\n        }}\n    }}\n    let snap = coord_snapshot(coord)\n    print(f\"OK turns={{snap.turns_used}} spent={{snap.spent_units}} reserved={{snap.reserved_units}} settled={{total}}\")\n}}\n"
}

test "scale 100 sustained release-mode workers with independent server metering and peak concurrency proof" with fs, exec, rand, net, async, env {
    let tag = f"{rand_u64()}"
    let srv_c = f"/tmp/mage_d3_srv_{tag}.c"
    let srv_bin = f"/tmp/mage_d3_srv_{tag}"
    let port_file = f"/tmp/mage_d3_port_{tag}.txt"
    let rep_file = f"/tmp/mage_d3_rep_{tag}.txt"
    let scratch = f"/tmp/mage_s100_{tag}"
    fs_mkdir_all(scratch)?
    defer exec_run("rm", ["-rf", "--", scratch], "/tmp", 5000)
    let cli_mg = f"{scratch}/client.mg"
    let cli_bin = f"{scratch}/client"
    fs_write_text(srv_c, d3_c_server_source())?
    let (cc_rc, _cc_out, _cc_err) = exec_run_ex("clang", ["-O1", srv_c, "-o", srv_bin, "-lpthread"], "/tmp", {}, "", 30000)?
    assert cc_rc == 0
    let env: Map<str, str> = {}
    let h = exec_spawn(srv_bin, [port_file, rep_file], "/tmp", env, false, "")?
    let mut port: i64 = 0
    let mut tries: i64 = 0
    while port == 0 and tries < 100 {
        if fs_exists(port_file)? {
            let txt = fs_read_text(port_file)?
            if txt.trim() != "" {
                match txt.trim().parse_i64() {
                    Some(p) => port = p
                    None {}
                }
            }
        }
        if port == 0 {
            let _ = exec_run("/bin/sleep", ["0.02"], "", 2000)
        }
        tries += 1
    }
    assert port > 0
    let (copy_rc, _, _) = exec_run("cp", ["-R", "--", "src", scratch], ".", 5000)?
    assert copy_rc == 0
    fs_write_text(cli_mg, d3_client_source(port, "./src"))?
    let magic_bin = resolve_magic_bin()
    let (mb_rc, _mb_out, _mb_err) = exec_run_ex(magic_bin, ["build", "--release", "client.mg", "-o", cli_bin], scratch, {}, "", 180000)?
    assert mb_rc == 0
    let (run_rc, run_out, _run_err) = exec_run_ex(cli_bin, [], "/tmp", {}, "", 180000)?
    assert run_rc == 0
    assert run_out.contains("OK ")
    let turns = d3_field_i64(run_out, "turns=")
    let spent = d3_field_i64(run_out, "spent=")
    let reserved = d3_field_i64(run_out, "reserved=")
    let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    let mut rep = ""
    let mut waited: i64 = 0
    while not rep.contains("server_billed=") and waited < 200 {
        if fs_exists(rep_file)? {
            rep = fs_read_text(rep_file)?
        }
        if not rep.contains("server_billed=") {
            let _ = exec_run("/bin/sleep", ["0.02"], "", 2000)
        }
        waited += 1
    }
    let _ = exec_kill(h)
    let _ = exec_wait(h, 2000, 4096)
    let _ = fs_remove(srv_c)
    let _ = fs_remove(srv_bin)
    let _ = fs_remove(port_file)
    let _ = fs_remove(cli_mg)
    let _ = fs_remove(cli_bin)
    let total_reqs = d3_field_i64(rep, "total_reqs=")
    let peak_inflight = d3_field_i64(rep, "peak_inflight=")
    let server_billed = d3_field_i64(rep, "server_billed=")
    let _ = fs_remove(rep_file)
    assert total_reqs == 300
    assert peak_inflight >= 5
    assert peak_inflight <= 20
    assert server_billed > 0
    assert turns == 300
    assert spent == server_billed
    assert reserved == 0
}

priv fn build_waiter_worker(coord: Mutex<Coordinator>, id: i64, started: chan<i64>, order: chan<i64>) needs { clock, async } {
    send(started, id)
    let _ = coord_acquire_build(coord)
    send(order, id)
    coord_release_build(coord)
}

test "coordinator FIFO channel queues wake build waiters and isolate os_io lane" with fake_clock(1000), async {
    let coord = coordinator_new_with_os_io(100000, 100, 4, 4, 1, 2)?
    let _ = coord_acquire_build(coord)
    let _ = coord_acquire_os_io(coord)
    let _ = coord_acquire_os_io(coord)
    assert coord_os_io_inflight(coord) == 2
    coord_release_os_io(coord)
    coord_release_os_io(coord)
    assert coord_os_io_inflight(coord) == 0

    let started: chan<i64> = chan(4)
    let order: chan<i64> = chan(4)
    scope {
        spawn build_waiter_worker(coord, 1, started, order)
        let _ = recv(started)
        while coord_build_waiters_count(coord) < 1 {
            sleep_ms(1)
        }
        spawn build_waiter_worker(coord, 2, started, order)
        let _ = recv(started)
        while coord_build_waiters_count(coord) < 2 {
            sleep_ms(1)
        }
        coord_release_build(coord)
    }
    let first = recv(order)
    let second = recv(order)
    assert first == 1
    assert second == 2
}

priv fn provider_deadline_waiter(coord: Mutex<Coordinator>, mode: BillingMode, done: chan<(str, i64)>) needs { clock, async } {
    let t0 = now_ms()
    match coord_acquire_provider_turn_for_mode(coord, mode, 100, 10) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, ("acquired", now_ms() - t0))
        }
        Err(e) => send(done, (e, now_ms() - t0))
    }
}

test "provider permit waits honor a 10 ms deadline in both billing modes" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 1, 1)?
    for mode in [BillingMode.ApiMetered, BillingMode.Subscription] {
        let (holder, _, _) = coord_acquire_provider_turn_ex(coord, 100, 100)?
        let done: chan<(str, i64)> = chan(1)
        let mut result: Option<(str, i64)> = None
        let mut queued: i64 = -1
        scope {
            spawn provider_deadline_waiter(coord, mode, done)
            result = recv_timeout(done, 200)
            queued = coord_provider_waiters_count(coord)
            let _ = coord_refund_provider_turn(coord, move holder)
        }
        match result {
            Some(reply) {
                let (status, elapsed) = reply
                assert status == "provider_permit_timeout"
                assert elapsed >= 10 and elapsed < 40
            }
            None { assert false }
        }
        assert queued == 0
    }
    let (next, _, _) = coord_acquire_provider_turn_ex(coord, 100, 100)?
    let _ = coord_refund_provider_turn(coord, move next)
}

priv fn timed_out_budget_waiter(coord: Mutex<Coordinator>, done: chan<str>) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, 600, 10) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, "ok")
        }
        Err(e) => send(done, e)
    }
}

priv fn live_budget_waiter(coord: Mutex<Coordinator>, done: chan<str>) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, 600, 500) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, "ok")
        }
        Err(e) => send(done, e)
    }
}

test "timed-out provider waiter cancels cleanly and never strands next live waiter" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 4, 1)?
    let (lease1, _, _) = coord_acquire_provider_turn_ex(coord, 600, 100)?
    let ch1: chan<str> = chan(1)
    let ch2: chan<str> = chan(1)
    scope {
        spawn timed_out_budget_waiter(coord, ch1)
        sleep_ms(30)
        let r1 = recv(ch1)
        assert r1 == "budget_exhausted"
        spawn live_budget_waiter(coord, ch2)
        sleep_ms(20)
        let _ = coord_refund_provider_turn(coord, move lease1)
    }
    let r2 = recv(ch2)
    assert r2 == "ok"
}

priv fn zero_hold_waiter(
    coord: Mutex<Coordinator>,
    id: i64,
    ready: chan<i64>,
    done: chan<(i64, str, i64)>
) needs { clock, async } {
    send(ready, id)
    let t0 = now_ms()
    match coord_acquire_provider_turn_for_mode(coord, BillingMode.Subscription, 600, 5000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let dt = now_ms() - t0
            let _ = coord_settle_provider_turn(coord, move lease, 0, false)
            send(done, (id, "ok", dt))
        }
        Err(e) => send(done, (id, e, now_ms() - t0))
    }
}

test "zero-hold terminal rejection relays wakeup to queued subscription waiter" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 2, 4, 1, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_for_mode(coord, BillingMode.Subscription, 600, 5000)?
    let ready: chan<i64> = chan(8)
    let done: chan<(i64, str, i64)> = chan(8)
    scope {
        spawn zero_hold_waiter(coord, 1, ready, done)
        let _ = recv(ready)
        spawn zero_hold_waiter(coord, 2, ready, done)
        let _ = recv(ready)
        spawn zero_hold_waiter(coord, 3, ready, done)
        let _ = recv(ready)
        while coord_provider_waiters_count(coord) < 3 {
            sleep_ms(1)
        }
        let _ = coord_settle_provider_turn(coord, move lease_a, 0, false)?
    }
    let mut ok_count: i64 = 0
    let mut max_turns_count: i64 = 0
    let mut i = 0
    while i < 3 {
        let (_, res, dt) = recv(done)
        if res == "ok" {
            ok_count = ok_count + 1
        } else if res == "max_turns_reached" {
            max_turns_count = max_turns_count + 1
        }
        assert dt < 100
        i += 1
    }
    assert ok_count == 1
    assert max_turns_count == 2
    assert coord_provider_waiters_count(coord) == 0
}

priv fn max_turns_probe(coord: Mutex<Coordinator>, out: chan<str>, ready: chan<i64>) needs { clock, async } {
    send(ready, 1)
    match coord_acquire_provider_turn_ex(coord, 100, 50) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(out, "ok")
        }
        Err(e) => send(out, e)
    }
}

test "errored provider waiter leaves no phantom entry that steals a later wake" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 1, 4, 4, 1)?
    let (lease1, _, _) = coord_acquire_provider_turn_ex(coord, 100, 50)?
    let ready: chan<i64> = chan(2)
    let out: chan<str> = chan(2)
    scope {
        spawn max_turns_probe(coord, out, ready)
        let _ = recv(ready)
        assert recv(out) == "max_turns_reached"
        assert coord_provider_waiters_count(coord) == 0
        let _ = coord_refund_provider_turn(coord, move lease1)
    }
    assert coord_provider_waiters_count(coord) == 0
    let live: chan<str> = chan(2)
    scope {
        spawn live_budget_waiter(coord, live)
    }
    assert recv(live) == "ok"
    assert coord_provider_waiters_count(coord) == 0
}

priv fn refinery_waiter(coord: Mutex<Coordinator>, out: chan<str>) needs { clock, async } {
    match coord_acquire_refinery_ex(coord, 60) {
        Ok(_) {
            coord_release_refinery(coord, true)
            send(out, "acquired")
        }
        Err(e) => send(out, e)
    }
}

test "refinery acquire is bounded and double release is a no-op" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 4, 1)?
    let _ = coord_acquire_refinery(coord)
    let out: chan<str> = chan(1)
    scope {
        spawn refinery_waiter(coord, out)
    }
    assert recv(out) == "refinery_permit_timeout"
    coord_release_refinery(coord, false)
    coord_release_refinery(coord, false)
    let snap = coord_snapshot(coord)
    assert snap.total_merges_failed == 1
    assert snap.total_merges_ok == 0
    let mut acquired = false
    match coord_acquire_refinery_ex(coord, 50) {
        Ok(_) { acquired = true }
        Err(_) { assert false }
    }
    assert acquired
    coord_release_refinery(coord, true)
    let snap2 = coord_snapshot(coord)
    assert snap2.total_merges_ok == 1
    assert snap2.total_merges_failed == 1
}

priv fn delegate_child_permits(coord: Mutex<Coordinator>, out: chan<str>) needs { clock, async } {
    let mut i: i64 = 0
    while i < 4 {
        let got = match coord_acquire_worker_delegated(coord, 500) {
            Ok(v) => v
            Err(e) {
                send(out, e)
                return
            }
        }
        coord_release_worker_delegated(coord, got == 1)
        i += 1
    }
    send(out, "ok")
}

test "delegated sub-agents do not deadlock on permits held by the parent" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 1, 1, 1)?
    let _ = coord_acquire_worker(coord)
    assert coord_worker_permits_in_use(coord) == 1
    assert coord_free_worker_permits(coord) == 0
    let out: chan<str> = chan(1)
    scope {
        spawn delegate_child_permits(coord, out)
    }
    assert recv(out) == "ok"
    coord_release_worker(coord)
    assert coord_worker_permits_in_use(coord) == 0
    assert coord_worker_nested_count(coord) == 0
}

priv fn phase_reply(root: str, unit: str, other: str, n: i64, kind: str) -> str {
    if n == 0 {
        let body = f"pwd >{root}/{unit}.ready; i=0; while test ! -s {root}/{other}.ready && test \"$i\" -lt 400; do i=$((i+1)); sleep .02; done; test -s {root}/{other}.ready && echo {unit} >{unit}.txt && touch {root}/{unit}.done"
        return fixture_batch([fixture_run_call(unit, body)])
    }
    if kind == "blocked" and unit == "beta" {
        return r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Blocked. Please review my draft."}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.03}}"#
    }
    return fixture_submit_reply()
}

priv fn tasks_json() -> str {
    return r#"[{"id":"a","owned_files":["alpha.txt"],"prompt":"ALPHA_JOB add the alpha file"},{"id":"b","owned_files":["beta.txt"],"prompt":"BETA_JOB add the beta file"}]"#
}

priv fn respond(server: i64, script: str, counts: chan<i64>) needs { net, async } {
    let parts = script.lines()
    let mut parent = 0
    let mut alpha = 0
    let mut beta = 0
    let mut unknown = 0
    while true {
        let conn = match http_accept(server) { Ok(c) => c, Err(_) => break }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            break
        }
        let req = http_req_body(conn)
        let mut body = ""
        if req.contains("PARENT_REQUEST") {
            body = if parent == 0 { fixture_batch([fixture_call("d", "delegate", "{\"tasks\":" + tasks_json() + "}")]) } else { fixture_submit_reply() }
            parent += 1
        } else if req.contains("ALPHA_JOB") {
            body = phase_reply(parts[0], "alpha", "beta", alpha, parts[1])
            alpha += 1
        } else if req.contains("BETA_JOB") {
            body = phase_reply(parts[0], "beta", "alpha", beta, parts[1])
            beta += 1
        } else {
            unknown += 1
            body = "{}"
        }
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(counts, if unknown > 0 { -1 } else { alpha + beta + parent })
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

priv fn pair(route: str, kind: str) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/scenario_parallel_{rand_u64()}"
    defer fixture_dispose(root)
    let drift = kind == "prepared_drift"
    let setup = if drift { "chmod 0640 old.txt\n" } else { "" }
    let dir = fixture_init_fixture(root, setup)?
    let mut args: [str] = []
    if route == "team" {
        let recipe = f"{root}/recipe.json"
        let tasks = tasks_json()
        fs_write_text(recipe, f"{{\"repo_dir\":{json_escape(dir)},\"max_workers\":2,\"max_provider_inflight\":2,\"max_build_permits\":2,\"max_turns_per_worker\":2,\"budget_micro_usd\":2000000,\"tasks\":{tasks}}}")?
        args = ["team", "--recipe", recipe]
    } else {
        args = ["PARENT_REQUEST delegate both changes", "--mode", "swarm", "--workers", "2", "--dir", dir, "--budget-usd", "2", "--max-turns", "2", "--json"]
    }
    let mut verify = f"git rev-parse HEAD >>{root}/checked && test -s old.txt"
    if kind == "joint" { verify += " && (test ! -f alpha.txt || test ! -f beta.txt)" }
    if kind == "reject" { verify += " && test ! -e beta.txt" }
    if kind == "preserve" {
        verify += f" && (test \"$PWD\" = {dir} || (mkdir -p .mage && echo human >.mage/local.txt && pwd >>{root}/preserved))"
    }
    if kind == "uncertain" { verify += f" && mkdir {dir}/.git/mage-promotion-uncertain" }
    if drift {
        verify += " && test \"$(stat -c %a old.txt)\" = 640"
        let hooks = f"{root}/hooks"
        fs_mkdir_all(hooks)?
        let _ = fixture_checked(dir, f"git config core.hooksPath {hooks}")?
        let hook = f"{hooks}/reference-transaction"
        fs_write_text(hook, r#"#!/bin/sh
set -eu
if [ "$1" = prepared ] && grep -q ' refs/heads/main$'; then
    git rev-parse refs/heads/main > "$CASE_DIR/prepared"
    i=0
    while [ ! -e "$CASE_DIR/release" ] && [ "$i" -lt 400 ]; do
        i=$((i+1))
        sleep .02
    done
    test -e "$CASE_DIR/release"
    stat -c %a old.txt > "$CASE_DIR/mode-at-return"
fi
"#)?
        fs_chmod(hook, 448)?
    }
    args.push("--verify-cmd")
    args.push(verify)
    args.push("--trace")
    args.push(f"{root}/trace")
    let runner = if drift { r#"
(
    i=0
    while [ ! -s "$CASE_DIR/prepared" ] && [ "$i" -lt 400 ]; do
        i=$((i+1))
        sleep .02
    done
    test -s "$CASE_DIR/prepared"
    git -C "$CASE_DIR/repo" rev-parse refs/heads/main > "$CASE_DIR/before-change"
    chmod 0600 "$CASE_DIR/repo/old.txt"
    touch "$CASE_DIR/release"
) &
changer=$!
trap 'kill "$changer" 2>/dev/null || true; wait "$changer" 2>/dev/null || true' EXIT
./mage "$@"
"# } else { r#"exec ./mage "$@""# }
    let mask = if drift { fixture_checked(dir, "umask")? } else { "0022" }
    let r = invoke(root, args, [root, kind], mask, runner, "25")?
    let calls = r.calls
    if route == "team" {
        assert calls == 4
    } else {
        assert calls == 6 or ((kind == "uncertain" or drift) and calls == 5)
    }
    assert fs_exists(f"{root}/alpha.done")? and fs_exists(f"{root}/beta.done")?
    let a = fs_read_text(f"{root}/alpha.ready")?.trim()
    let b = fs_read_text(f"{root}/beta.ready")?.trim()
    assert a != b and a != dir and b != dir
    let all = kind == "both" or kind == "preserve"
    let merges = if all { 2 } else if kind == "uncertain" or drift { 0 } else { 1 }
    assert (r.code == 0) == all
    let summary = r.out.trim()
    assert json_get_i64(summary, "tasks_total")? == 2
    assert json_get_i64(summary, "tasks_merged")? == merges
    let cost_key = if route == "team" { "total_cost_micro_usd" } else { "cost_micro_usd" }
    assert json_get_i64(summary, cost_key)? == calls * 30000
    assert fixture_checked(dir, "git rev-list --count --first-parent base..HEAD")? == f"{merges}"
    let _ = fixture_checked(dir, "git fsck --no-dangling\ntest -z \"$(git status --porcelain)\"")?
    let alpha = fs_exists(f"{dir}/alpha.txt")?
    let beta = fs_exists(f"{dir}/beta.txt")?
    if alpha { assert fs_read_text(f"{dir}/alpha.txt")? == "alpha\n" }
    if beta { assert fs_read_text(f"{dir}/beta.txt")? == "beta\n" }
    let registrations = fixture_checked(dir, "git worktree list --porcelain")?
    if all {
        assert alpha and beta
        assert not fs_is_dir(a) and not fs_is_dir(b)
        if kind == "both" {
            assert fixture_checked(dir, "git worktree list --porcelain | grep -c '^worktree '")? == "1"
            assert fixture_checked(dir, "git branch --format='%(refname:short)'")? == "main"
        } else {
            let preserved = fs_read_text(f"{root}/preserved")?.trim().lines()
            assert preserved.len() == 2
            for path in preserved {
                assert fs_read_text(f"{path}/.mage/local.txt")? == "human\n"
                assert registrations.contains(path) and summary.contains(path)
            }
        }
    } else if kind == "uncertain" or drift {
        fixture_unchanged(dir)?
        assert fs_is_dir(f"{dir}/.git/mage-promotion-uncertain")
        assert registrations.contains(a) and registrations.contains(b)
        assert summary.contains("uncertain")
    } else {
        assert alpha != beta
        if kind != "joint" { assert alpha and not beta }
        let retained = if alpha { b } else { a }
        let merged = if alpha { a } else { b }
        let file = if alpha { "beta" } else { "alpha" }
        assert registrations.contains(retained) and not registrations.contains(merged)
        assert fs_read_text(f"{retained}/{file}.txt")? == f"{file}\n"
        assert fixture_checked(retained, "stat -c %a .")? == "700"
        assert summary.contains(retained)
    }
    if drift {
        let base = fixture_checked(dir, "git rev-parse base")?
        assert fs_read_text(f"{root}/prepared")?.trim() == base
        assert fs_read_text(f"{root}/before-change")?.trim() == base
        assert fs_read_text(f"{root}/mode-at-return")?.trim() == "600"
        assert fixture_checked(dir, "stat -c %a old.txt")? == "600"
        assert fixture_checked(dir, "git config --get core.hooksPath")? == f"{root}/hooks"
    } else if kind != "uncertain" {
        assert not fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    }
    let observed = fs_read_text(f"{root}/checked")?
    for sha in fixture_checked(dir, "git rev-list --first-parent base..HEAD")?.lines() {
        if sha != "" { assert observed.contains(sha) }
    }
    let mut records = 0
    let mut settled = 0
    let mut accepted = 0
    let mut summaries = 0
    for line in fs_read_text(f"{root}/trace")?.lines() {
        if line.trim() == "" { continue }
        let event = json_get_str(line, "event")?
        if event == "llm_turn" {
            records += 1
            settled += json_get_i64(line, "settled_micro_usd")?
        }
        if event == "refinery_merge" and json_get_bool(line, "ok")? { accepted += 1 }
        if event == "run_summary" {
            summaries += 1
            assert json_get_i64(line, "merges_ok")? == merges
            assert json_get_i64(line, "total_cost_micro_usd")? == calls * 30000
        }
    }
    assert summaries == 1 and records == calls and settled == calls * 30000
    assert accepted == merges
    return Ok()
}

test "team parallel execution merges both disjoint candidates and charges every call once" with fs, exec, env, net, async, rand {
    pair("team", "both")?
}

test "team parallel execution evaluates the second candidate against the first accepted change" with fs, exec, env, net, async, rand {
    pair("team", "joint")?
}

test "team parallel execution preserves a rejected worker without undoing its sibling" with fs, exec, env, net, async, rand {
    pair("team", "reject")?
}

test "team parallel execution cannot count a blocked worker as merged" with fs, exec, env, net, async, rand {
    pair("team", "blocked")?
}

test "team parallel execution reports and keeps ignored human files through successful integration cleanup" with fs, exec, env, net, async, rand {
    pair("team", "preserve")?
}

test "team parallel execution stops promotions after an uncertain transaction marker appears" with fs, exec, env, net, async, rand {
    pair("team", "uncertain")?
}

test "swarm parallel execution merges both disjoint candidates and charges every call once" with fs, exec, env, net, async, rand {
    pair("swarm", "both")?
}

test "swarm parallel execution evaluates the second candidate against the first accepted change" with fs, exec, env, net, async, rand {
    pair("swarm", "joint")?
}

test "swarm parallel execution preserves a rejected worker without undoing its sibling" with fs, exec, env, net, async, rand {
    pair("swarm", "reject")?
}

test "swarm parallel execution cannot count a blocked worker as merged" with fs, exec, env, net, async, rand {
    pair("swarm", "blocked")?
}

test "swarm parallel execution reports and keeps ignored human files through successful integration cleanup" with fs, exec, env, net, async, rand {
    pair("swarm", "preserve")?
}

test "swarm parallel execution stops promotions after an uncertain transaction marker appears" with fs, exec, env, net, async, rand {
    pair("swarm", "uncertain")?
}

test "team rejects a ref transaction when checkout permissions drift in prepare" with fs, exec, env, net, async, rand {
    pair("team", "prepared_drift")?
}

test "swarm rejects a ref transaction when checkout permissions drift in prepare" with fs, exec, env, net, async, rand {
    pair("swarm", "prepared_drift")?
}

test "delegation stops a slow child at the two second parent deadline" with fs, exec, net, env, async, rand {
    let _ = check_deadline_delegate(false, false)?
}

test "team spends its two second deadline on worker checkout without promoting" with fs, exec, net, env, async, rand {
    check_team_checkout("checkout_timeout")?
}

test "delegate attributes each timeout phase to its task in a two task run" with fs, exec, net, env, async, rand {
    check_delegate_timeout_tasks(2)?
}

test "delegate attributes each timeout phase to its task in a four task run" with fs, exec, net, env, async, rand {
    check_delegate_timeout_tasks(4)?
}

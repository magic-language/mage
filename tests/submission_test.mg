import ../src/main
import ./support/worker

priv fn team_send_stale_batch(server: i64) needs { net } {
    let conn = match http_accept(server) {
        Ok(c) => c
        Err(_) => return
    }
    let body = r#"{"choices":[{"index":0,"finish_reason":"tool_calls","message":{"role":"assistant","content":null,"tool_calls":[{"id":"edit1","type":"function","function":{"name":"edit","arguments":"{\"path\":\"hello.txt\",\"expected_rev\":\"000000000000\",\"old_text\":\"before\",\"new_text\":\"after\"}"}},{"id":"done","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Updated hello.txt\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let _ = http_respond(conn, 200, "application/json", body)
}

test "a stale edit cannot be silently closed by submit in the same response" with fs, net, exec, env, fake_clock(40000), async, rand {
    let dir = f"/tmp/mage_team_batch_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/hello.txt", "before\n")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let route = default_single_route(f"http://127.0.0.1:{port}/v1/chat/completions", "", "gpt-4.1")
    let coord = coordinator_new(500000, 4, 1, 1, 1)?
    let wd = watchdog_new(40000, 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "stale_batch", 40000)?
    let mut result_pair: Result<(RunResult, [CanonicalMessage]), str> = Err("not started")
    scope {
        spawn team_send_stale_batch(server)
        result_pair = run_agent_worker_route("t1", "w1", route, "synthetic", dir, "", [], true, false, false, "", 1, "Replace before with after in hello.txt", [], 1, 75, coord, wd, tr)
    }
    let (run, history) = result_pair?
    let content = fs_read_text(f"{dir}/hello.txt")?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert content == "before\n"
    let mut saw_rejection = false
    for msg in history {
        if msg.role == "tool" and msg.content.contains("stale_revision") {
            saw_rejection = true
        }
    }
    assert saw_rejection
    assert run.status != "submitted" and run.status != "completed"
}

priv fn later_submit_reply(server: i64) needs { net } {
    let write = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"utility.mg\",\"content\":\"fn square(x: i64) -> i64 { return \\\"bad\\\" }\\n\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let submit = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Added square\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let mut first = true
    while true {
        let conn = match http_accept(server) { Ok(c) => c, Err(_) => return }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            return
        }
        let _ = http_respond(conn, 200, "application/json", if first { write } else { submit })
        first = false
    }
}

test "next turn submit cannot close an unchanged file with a failed inline check" with fs, net, exec, env, fake_clock(530003), async, rand {
    let dir = f"/tmp/later_{rand_u64()}"
    fs_mkdir_all(dir)?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let route = default_single_route(f"http://127.0.0.1:{port}/v1/chat/completions", "", "gpt-4.1")
    let coord = coordinator_new(500000, 4, 1, 1, 1)?
    let wd = watchdog_new(now_ms(), 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "later", now_ms())?
    let mut result: Result<(RunResult, [CanonicalMessage]), str> = Err("not started")
    scope {
        spawn later_submit_reply(server)
        result = run_agent_worker_route("t", "w", route, "synthetic", dir, "", [], true, false, false, "", 1, "Add square to utility.mg", [], 2, 75, coord, wd, tr)
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let (run, history) = result?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    let mut failed = false
    for msg in history {
        if msg.role == "tool" and msg.content.contains("check_status=failed") { failed = true }
    }
    assert failed
    assert run.status != "submitted" and run.status != "completed"
}

test "team keeps the same type error off main when submit follows on turn two" with capture_io, fs, net, exec, env, fake_clock(530004), async, rand {
    let root = f"/tmp/later_team_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    let env: Map<str, str> = {}
    let (rc, _, err) = exec_run_ex("sh", ["-ec", r#"
git init -b main
git config user.name "Test User"
git config user.email "test@example.com"
git commit --allow-empty -m base
"#], dir, env, "", 10000)?
    assert rc == 0
    let recipe = f"{root}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"allow_unverified\":true,\"max_turns_per_worker\":2,\"budget_micro_usd\":500000,\"tasks\":[{{\"id\":\"square\",\"owned_files\":[\"utility.mg\"],\"prompt\":\"Add square to utility.mg\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let log = f"{root}/trace"
    let mut result: Result<i64, str> = Err("not started")
    scope {
        spawn later_submit_reply(server)
        result = cmd_team(["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--trace", log])
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let trace = fs_read_text(log)?
    let promoted = fs_exists(f"{dir}/utility.mg")?
    let _ = exec_run("rm", ["-r", "--", root], "/tmp", 5000)?
    assert trace.contains("\"tool\":\"magic_check\"") and trace.contains("\"exit_code\":1")
    assert not promoted
    assert not result.is_ok()
}

priv fn status_submit_reply(server: i64) needs { net } {
    let write = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"utility.mg\",\"content\":\"fn square(x: i64) -> i64 { return \\\"bad\\\" }\\n\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let submit = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Added square\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let status = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"r","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"git status --short\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let mut turn = 0
    while true {
        let conn = match http_accept(server) { Ok(c) => c, Err(_) => return }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            return
        }
        let _ = http_respond(conn, 200, "application/json", if turn == 0 { write } else if turn == 1 { status } else { submit })
        turn += 1
    }
}

test "git status cannot clear a failed inline check before team submission" with capture_io, fs, net, exec, env, fake_clock(530004), async, rand {
    let root = f"/tmp/later_team_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    let env: Map<str, str> = {}
    let (rc, _, err) = exec_run_ex("sh", ["-ec", r#"
git init -b main
git config user.name "Test User"
git config user.email "test@example.com"
git commit --allow-empty -m base
"#], dir, env, "", 10000)?
    assert rc == 0
    let recipe = f"{root}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"allow_unverified\":true,\"max_turns_per_worker\":3,\"budget_micro_usd\":500000,\"tasks\":[{{\"id\":\"square\",\"owned_files\":[\"utility.mg\"],\"prompt\":\"Add square to utility.mg\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let log = f"{root}/trace"
    let mut result: Result<i64, str> = Err("not started")
    scope {
        spawn status_submit_reply(server)
        result = cmd_team(["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--trace", log])
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let trace = fs_read_text(log)?
    let promoted = fs_exists(f"{dir}/utility.mg")?
    let _ = exec_run("rm", ["-r", "--", root], "/tmp", 5000)?
    assert trace.contains("\"tool\":\"magic_check\"") and trace.contains("\"exit_code\":1")
    assert trace.contains("\"tool\":\"run\"") and trace.contains("\"tool\":\"submit\"")
    assert not promoted
    assert not result.is_ok()
}

priv fn partial_replies(server: i64) needs { net } {
    let partial = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"new.txt\",\"content\":\"created\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let blocked = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Blocked. I could not finish old.txt. Do not merge."}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let mut first = true
    while true {
        let c = match http_accept(server) { Ok(v) => v, Err(_) => return }
        if http_req_path(c) == "/stop" {
            let _ = http_respond(c, 200, "application/json", "{}")
            return
        }
        let _ = http_respond(c, 200, "application/json", if first { partial } else { blocked })
        first = false
    }
}

test "a worker asking for help after one successful write has not submitted the task" with capture_io, fs, net, exec, env, fake_clock(534002), async, rand {
    let root = f"/tmp/partial_stop_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", root], "/tmp", 5000)
    let (rc, _, _) = exec_run_ex("sh", ["-ec", r#"
git init -q -b main
git config user.name "Test User"
git config user.email "test@example.com"
echo before >old.txt
git add old.txt
git commit -qm base
"#], dir, {}, "", 10000)?
    assert rc == 0
    let verify = "test -s old.txt"
    let recipe = f"{root}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"max_turns_per_worker\":2,\"budget_micro_usd\":500000,\"tasks\":[{{\"id\":\"job\",\"owned_files\":[\"new.txt\",\"old.txt\"],\"prompt\":\"Create new.txt and update old.txt from before to after\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let mut result: Result<i64, str> = Err("not run")
    scope {
        spawn partial_replies(server)
        result = cmd_team(["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--verify-cmd", verify, "--trace", f"{root}/trace"])
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let trace = fs_read_text(f"{root}/trace")?
    assert trace.contains("\"tool\":\"write\"") and trace.contains("\"finish_reason\":\"stop\"")
    assert not trace.contains("\"tool\":\"submit\"")
    assert fs_read_text(f"{dir}/old.txt")? == "before\n"
    assert not fs_exists(f"{dir}/new.txt")?
    assert result.is_err()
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
        let parent_followup = n > 0 and http_req_body(conn).contains("PARENT_REQUEST") and replies[0].contains("\"delegate\"")
        let body = if parent_followup { fixture_submit_reply() } else if n < replies.len() { replies[n] } else { r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Unable to continue"}}],"usage":{"prompt_tokens":10,"completion_tokens":2}}"# }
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

priv fn worker_args(root: str, dir: str, route: str, owned: [str], turns: i64, extra: str) -> Result<[str], str> needs { fs } {
    if route == "team" {
        let recipe = f"{root}/recipe.json"
        let files = json_encode(owned)
        fs_write_text(recipe, f"{{\"repo_dir\":{json_escape(dir)},\"max_turns_per_worker\":{turns},\"budget_micro_usd\":2000000,{extra}\"tasks\":[{{\"id\":\"patch\",\"owned_files\":{files},\"prompt\":\"Perform the requested update\"}}]}}")?
        return Ok(["team", "--recipe", recipe, "--workers", "1"])
    }
    if route == "repair" {
        return Ok(["repair", "--repo", dir, "--oracle-cmd", f"sh {root}/oracle", "--max-waves", "1", "--workers", "1", "--max-turns", f"{turns}", "--budget-micro-usd", "2000000"])
    }
    let mode = if route == "prompt_repair" { "repair" } else { route }
    let mut args = ["PARENT_REQUEST perform this update", "--mode", mode, "--dir", dir, "--max-turns", f"{turns}", "--workers", "2", "--budget-usd", "2", "--json"]
    if route == "prompt_repair" {
        args.push("--oracle")
        args.push(f"sh {root}/oracle")
    }
    return Ok(args)
}

priv fn gate_case(route: str, kind: str) -> Result<void, str> needs { fs, exec, net, async, env, rand } {
    let root = f"/tmp/scenario_gate_{rand_u64()}"
    defer fixture_dispose(root)
    let dir = fixture_init_fixture(root, "mkdir src\necho 'fn value() -> i64 { return 1 }' >src/types.mg\necho keep >notes.txt")?
    let mut owned = ["old.txt", "draft.txt", "utility.mg"]
    let submit = fixture_call("s", "submit", r#"{"summary":"Finished"}"#)
    let write = fixture_call("w", "write", r#"{"path":"draft.txt","content":"requested"}"#)
    let stale = fixture_call("e", "edit", r#"{"path":"old.txt","expected_rev":"000000000000","old_text":"before","new_text":"after"}"#)
    let invalid = fixture_call("bad", "write_file", r#"{"path":"utility.mg","content":"fn square(x: i64) -> i64 { return \"bad\" }\n"}"#)
    let stop = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Done. Ready to merge."}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let blocked = stop.replace("Done. Ready to merge.", "Blocked on another edit. Do not merge.")
    let mut scripts: [str] = []
    let mut success = false
    let mut expected_tool = "submit"
    let mut oracle_pass = "test -f draft.txt"
    let mut verify = "test -s old.txt"
    let mut runner = r#"exec ./mage "$@""#
    if kind == "ordered" {
        scripts.push(fixture_batch([write, submit]))
        success = true
    } else if kind == "early_write" {
        scripts.push(fixture_batch([submit, write]))
    } else if kind == "early_run" {
        scripts.push(fixture_batch([write, submit, fixture_run_call("last", "echo late >old.txt")]))
    } else if kind == "early_alias" {
        scripts.push(fixture_batch([fixture_call("s", "submit_task", r#"{"summary":"Approved"}"#), write]))
        expected_tool = "submit_task"
    } else if kind == "blank" {
        scripts.push(fixture_batch([write, fixture_call("s", "submit", r#"{"summary":"  "}"#)]))
    } else if kind == "stale" {
        scripts.push(fixture_batch([write, stale, submit]))
        scripts.push(fixture_submit_reply())
    } else if kind == "command" {
        scripts.push(fixture_batch([write, fixture_run_call("check", "grep -qx after old.txt"), submit]))
        scripts.push(fixture_submit_reply())
    } else if kind == "invalid_alias" {
        scripts.push(fixture_batch([invalid, submit]))
        scripts.push(fixture_submit_reply())
        oracle_pass = "test -f utility.mg"
    } else if kind == "shell_source" {
        scripts.push(fixture_batch([fixture_run_call("run", "printf '%s\\n' 'fn square(x: i64) -> i64 { return \"bad\" }' >utility.mg")]))
        scripts.push(fixture_submit_reply())
        oracle_pass = "test -f utility.mg"
    } else if kind == "checker_exit" or kind == "checker_json" {
        let behavior = if kind == "checker_exit" { "echo '{\"ok\":true}'; exit 9" } else { "echo '{\"ok\":false}'; exit 0" }
        fs_write_text(f"{root}/checker", f"#!/bin/sh\necho called >>{root}/checker.log\n{behavior}\n")?
        fs_chmod(f"{root}/checker", 448)?
        runner = f"export MAGIC_BIN={root}/checker\n" + runner
        scripts.push(fixture_batch([invalid, submit]))
        scripts.push(fixture_submit_reply())
        oracle_pass = "test -f utility.mg"
    } else if kind == "blocked" or kind == "text" {
        scripts.push(fixture_batch([write]))
        scripts.push(if kind == "text" { stop } else { blocked })
        expected_tool = "write"
    } else if kind == "checkpoint" {
        scripts.push(fixture_batch([write, fixture_run_call("green", "test -s draft.txt && echo '1 passed'")]))
        expected_tool = "run"
    } else if kind == "rename_in" or kind == "rename_out" {
        let cmd = if kind == "rename_in" { "git mv notes.txt draft.txt" } else { "git mv old.txt moved.txt" }
        scripts.push(fixture_batch([fixture_run_call("r", cmd)]))
        scripts.push(fixture_submit_reply())
        verify = "true"
        oracle_pass = "test -e draft.txt || test -e moved.txt"
    } else if kind == "contract" {
        owned = ["src/types.mg", "src/relocated.mg"]
        scripts.push(fixture_batch([fixture_run_call("r", "git mv src/types.mg src/relocated.mg")]))
        scripts.push(fixture_submit_reply())
        oracle_pass = "test -f src/relocated.mg"
    } else if kind == "committed" or kind == "staged" {
        let tail = if kind == "committed" { " && git commit -qm edits" } else { "" }
        scripts.push(fixture_batch([fixture_run_call("r", "echo surprise >notes.txt && echo requested >draft.txt && git add notes.txt draft.txt" + tail)]))
        scripts.push(fixture_submit_reply())
    } else if kind == "file_link" or kind == "directory_link" {
        let target = if kind == "file_link" { "old.txt" } else { "src" }
        scripts.push(fixture_batch([fixture_run_call("r", f"ln -s {target} draft.txt")]))
        scripts.push(fixture_submit_reply())
        success = kind == "file_link"
        oracle_pass = "test -L draft.txt"
    } else if kind == "verify_dirty" {
        scripts.push(fixture_batch([write]))
        scripts.push(fixture_submit_reply())
        verify = f"echo ran >{root}/ran && echo dirty >old.txt"
    } else if kind == "verifier_failure" {
        scripts.push(fixture_batch([write]))
        scripts.push(fixture_submit_reply())
        verify = f"echo ran >{root}/ran && grep -qx prior old.txt"
    } else {
        return Err(kind)
    }
    if route == "swarm" and not success and kind != "blocked" and kind != "text" {
        scripts.push(blocked)
    }
    fixture_oracle_script(root, oracle_pass, owned)?
    let limit = if route == "swarm" { 2 } else { scripts.len() }
    let mut args = worker_args(root, dir, route, owned, limit, "")?
    args.push("--verify-cmd")
    args.push(verify)
    args.push("--trace")
    args.push(f"{root}/trace")
    let mut replies: [str] = []
    if route == "swarm" { replies.push(fixture_delegated(owned)) }
    for s in scripts { replies.push(s) }
    if route == "swarm" { replies.push(fixture_submit_reply()) }
    let r = invoke(root, args, replies, "0002", runner, "20")?
    assert r.calls >= (if route == "swarm" { 2 } else { 1 })
    let trace = fs_read_text(f"{root}/trace")?
    assert trace.contains(f"\"tool\":\"{expected_tool}\"")
    if kind == "checker_exit" or kind == "checker_json" { assert fs_exists(f"{root}/checker.log")? }
    if kind == "verify_dirty" or kind == "verifier_failure" { assert fs_exists(f"{root}/ran")? }
    if success {
        assert r.code == 0
        if kind == "file_link" {
            assert fixture_checked(dir, "readlink draft.txt")? == "old.txt"
            assert fs_read_text(f"{dir}/old.txt")? == "before\n"
        } else {
            assert fs_read_text(f"{dir}/draft.txt")? == "requested"
        }
        if route != "direct" {
            assert fixture_checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
        }
    } else {
        assert r.code != 0
        if route != "direct" {
            fixture_unchanged(dir)?
            assert fs_read_text(f"{dir}/notes.txt")? == "keep\n"
            assert not fs_exists(f"{dir}/draft.txt")?
            assert not fs_exists(f"{dir}/utility.mg")?
        }
    }
    if route == "direct" {
        assert fixture_checked(dir, "git rev-parse HEAD")? == fixture_checked(dir, "git rev-parse base")?
        if not success { assert not r.out.contains("\"tasks_merged\":1") }
    }
    return Ok()
}

test "team permits a final submit after a valid write" with fs, exec, env, net, async, rand {
    gate_case("team", "ordered")?
}

test "team does not authorize a write after submit" with fs, exec, env, net, async, rand {
    gate_case("team", "early_write")?
}

test "team does not authorize a shell mutation after submit" with fs, exec, env, net, async, rand {
    gate_case("team", "early_run")?
}

test "team applies ordering to submit_task" with fs, exec, env, net, async, rand {
    gate_case("team", "early_alias")?
}

test "team refuses an empty submission summary" with fs, exec, env, net, async, rand {
    gate_case("team", "blank")?
}

test "team cannot accept a later submit for a partial stale edit" with fs, exec, env, net, async, rand {
    gate_case("team", "stale")?
}

test "team cannot accept a later submit for a failed command" with fs, exec, env, net, async, rand {
    gate_case("team", "command")?
}

test "team tracks checks through the write_file alias" with fs, exec, env, net, async, rand {
    gate_case("team", "invalid_alias")?
}

test "team checks Magic source changed by a command" with fs, exec, env, net, async, rand {
    gate_case("team", "shell_source")?
}

test "team does not trust passing JSON with a nonzero checker exit" with fs, exec, env, net, async, rand {
    gate_case("team", "checker_exit")?
}

test "team does not trust zero exit with failing checker JSON" with fs, exec, env, net, async, rand {
    gate_case("team", "checker_json")?
}

test "team keeps confident prose distinct from an explicit submission" with fs, exec, env, net, async, rand {
    gate_case("team", "text")?
}

test "team reports an incomplete task after a blocked edit" with fs, exec, env, net, async, rand {
    gate_case("team", "blocked")?
}

test "team does not advance from a green checkpoint at the turn limit" with fs, exec, env, net, async, rand {
    gate_case("team", "checkpoint")?
}

test "team requires ownership of the rename source" with fs, exec, env, net, async, rand {
    gate_case("team", "rename_in")?
}

test "team requires ownership of the rename target" with fs, exec, env, net, async, rand {
    gate_case("team", "rename_out")?
}

test "team keeps shared contracts at their assigned paths" with fs, exec, env, net, async, rand {
    gate_case("team", "contract")?
}

test "team checks staged edits against ownership" with fs, exec, env, net, async, rand {
    gate_case("team", "staged")?
}

test "team checks worker commits against ownership" with fs, exec, env, net, async, rand {
    gate_case("team", "committed")?
}

test "team preserves a tracked relative file symlink" with fs, exec, env, net, async, rand {
    gate_case("team", "file_link")?
}

test "team rejects directory symlinks during promotion" with fs, exec, env, net, async, rand {
    gate_case("team", "directory_link")?
}

test "team refuses a verifier that altered tracked bytes" with fs, exec, env, net, async, rand {
    gate_case("team", "verify_dirty")?
}

test "team does not promote when a selected check exits nonzero" with fs, exec, env, net, async, rand {
    gate_case("team", "verifier_failure")?
}

test "swarm permits a final submit after a valid write" with fs, exec, env, net, async, rand {
    gate_case("swarm", "ordered")?
}

test "swarm does not authorize a write after submit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "early_write")?
}

test "swarm does not authorize a shell mutation after submit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "early_run")?
}

test "swarm applies ordering to submit_task" with fs, exec, env, net, async, rand {
    gate_case("swarm", "early_alias")?
}

test "swarm refuses an empty submission summary" with fs, exec, env, net, async, rand {
    gate_case("swarm", "blank")?
}

test "swarm cannot accept a later submit for a partial stale edit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "stale")?
}

test "swarm cannot accept a later submit for a failed command" with fs, exec, env, net, async, rand {
    gate_case("swarm", "command")?
}

test "swarm tracks checks through the write_file alias" with fs, exec, env, net, async, rand {
    gate_case("swarm", "invalid_alias")?
}

test "swarm checks Magic source changed by a command" with fs, exec, env, net, async, rand {
    gate_case("swarm", "shell_source")?
}

test "swarm does not trust passing JSON with a nonzero checker exit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "checker_exit")?
}

test "swarm does not trust zero exit with failing checker JSON" with fs, exec, env, net, async, rand {
    gate_case("swarm", "checker_json")?
}

test "swarm keeps confident prose distinct from an explicit submission" with fs, exec, env, net, async, rand {
    gate_case("swarm", "text")?
}

test "swarm reports an incomplete task after a blocked edit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "blocked")?
}

test "swarm requires ownership of the rename source" with fs, exec, env, net, async, rand {
    gate_case("swarm", "rename_in")?
}

test "swarm requires ownership of the rename target" with fs, exec, env, net, async, rand {
    gate_case("swarm", "rename_out")?
}

test "swarm keeps shared contracts at their assigned paths" with fs, exec, env, net, async, rand {
    gate_case("swarm", "contract")?
}

test "swarm checks staged edits against ownership" with fs, exec, env, net, async, rand {
    gate_case("swarm", "staged")?
}

test "swarm checks worker commits against ownership" with fs, exec, env, net, async, rand {
    gate_case("swarm", "committed")?
}

test "swarm preserves a tracked relative file symlink" with fs, exec, env, net, async, rand {
    gate_case("swarm", "file_link")?
}

test "swarm rejects directory symlinks during promotion" with fs, exec, env, net, async, rand {
    gate_case("swarm", "directory_link")?
}

test "swarm refuses a verifier that altered tracked bytes" with fs, exec, env, net, async, rand {
    gate_case("swarm", "verify_dirty")?
}

test "swarm does not promote when a selected check exits nonzero" with fs, exec, env, net, async, rand {
    gate_case("swarm", "verifier_failure")?
}

test "repair permits a final submit after a valid write" with fs, exec, env, net, async, rand {
    gate_case("repair", "ordered")?
}

test "repair does not authorize a write after submit" with fs, exec, env, net, async, rand {
    gate_case("repair", "early_write")?
}

test "repair does not authorize a shell mutation after submit" with fs, exec, env, net, async, rand {
    gate_case("repair", "early_run")?
}

test "repair applies ordering to submit_task" with fs, exec, env, net, async, rand {
    gate_case("repair", "early_alias")?
}

test "repair refuses an empty submission summary" with fs, exec, env, net, async, rand {
    gate_case("repair", "blank")?
}

test "repair cannot accept a later submit for a partial stale edit" with fs, exec, env, net, async, rand {
    gate_case("repair", "stale")?
}

test "repair cannot accept a later submit for a failed command" with fs, exec, env, net, async, rand {
    gate_case("repair", "command")?
}

test "repair tracks checks through the write_file alias" with fs, exec, env, net, async, rand {
    gate_case("repair", "invalid_alias")?
}

test "repair checks Magic source changed by a command" with fs, exec, env, net, async, rand {
    gate_case("repair", "shell_source")?
}

test "repair does not trust passing JSON with a nonzero checker exit" with fs, exec, env, net, async, rand {
    gate_case("repair", "checker_exit")?
}

test "repair does not trust zero exit with failing checker JSON" with fs, exec, env, net, async, rand {
    gate_case("repair", "checker_json")?
}

test "repair keeps confident prose distinct from an explicit submission" with fs, exec, env, net, async, rand {
    gate_case("repair", "text")?
}

test "repair reports an incomplete task after a blocked edit" with fs, exec, env, net, async, rand {
    gate_case("repair", "blocked")?
}

test "repair does not advance from a green checkpoint at the turn limit" with fs, exec, env, net, async, rand {
    gate_case("repair", "checkpoint")?
}

test "repair requires ownership of the rename source" with fs, exec, env, net, async, rand {
    gate_case("repair", "rename_in")?
}

test "repair requires ownership of the rename target" with fs, exec, env, net, async, rand {
    gate_case("repair", "rename_out")?
}

test "repair keeps shared contracts at their assigned paths" with fs, exec, env, net, async, rand {
    gate_case("repair", "contract")?
}

test "repair checks staged edits against ownership" with fs, exec, env, net, async, rand {
    gate_case("repair", "staged")?
}

test "repair checks worker commits against ownership" with fs, exec, env, net, async, rand {
    gate_case("repair", "committed")?
}

test "repair preserves a tracked relative file symlink" with fs, exec, env, net, async, rand {
    gate_case("repair", "file_link")?
}

test "repair rejects directory symlinks during promotion" with fs, exec, env, net, async, rand {
    gate_case("repair", "directory_link")?
}

test "repair refuses a verifier that altered tracked bytes" with fs, exec, env, net, async, rand {
    gate_case("repair", "verify_dirty")?
}

test "repair does not promote when a selected check exits nonzero" with fs, exec, env, net, async, rand {
    gate_case("repair", "verifier_failure")?
}

test "direct permits a final submit after a valid write" with fs, exec, env, net, async, rand {
    gate_case("direct", "ordered")?
}

test "direct does not authorize a write after submit" with fs, exec, env, net, async, rand {
    gate_case("direct", "early_write")?
}

test "direct does not authorize a shell mutation after submit" with fs, exec, env, net, async, rand {
    gate_case("direct", "early_run")?
}

test "direct applies ordering to submit_task" with fs, exec, env, net, async, rand {
    gate_case("direct", "early_alias")?
}

test "direct refuses an empty submission summary" with fs, exec, env, net, async, rand {
    gate_case("direct", "blank")?
}

test "direct cannot accept a later submit for a partial stale edit" with fs, exec, env, net, async, rand {
    gate_case("direct", "stale")?
}

test "direct cannot accept a later submit for a failed command" with fs, exec, env, net, async, rand {
    gate_case("direct", "command")?
}

test "direct tracks checks through the write_file alias" with fs, exec, env, net, async, rand {
    gate_case("direct", "invalid_alias")?
}

test "direct checks Magic source changed by a command" with fs, exec, env, net, async, rand {
    gate_case("direct", "shell_source")?
}

test "direct does not trust passing JSON with a nonzero checker exit" with fs, exec, env, net, async, rand {
    gate_case("direct", "checker_exit")?
}

test "direct does not trust zero exit with failing checker JSON" with fs, exec, env, net, async, rand {
    gate_case("direct", "checker_json")?
}

test "direct reports an incomplete task after a blocked edit" with fs, exec, env, net, async, rand {
    gate_case("direct", "blocked")?
}

test "direct does not promote when a selected check exits nonzero" with fs, exec, env, net, async, rand {
    gate_case("direct", "verifier_failure")?
}

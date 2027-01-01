import ../src/main

priv fn cto_git(dir: str, args: [str]) -> Result<void, str> needs { exec } {
    let env: Map<str, str> = {}
    let (rc, _, err) = exec_run_ex("git", args, dir, env, "", 10000)?
    if rc != 0 { return Err(err) }
    return Ok()
}

priv fn cto_gateway(server: i64, partial: bool, count: chan<i64>) needs { net, async } {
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

priv fn cto_team(scenario: str) -> Result<(i64, bool, bool, str), str> needs { fs, net, exec, env, clock, async, rand, io } {
    let partial = scenario == "partial"
    let discover = scenario == "discover"
    let root = f"/tmp/mage_cto_team_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/old.txt", "old\n")?
    cto_git(dir, ["init", "-b", "main"])?
    cto_git(dir, ["config", "user.name", "Yatharth Gupta"])?
    cto_git(dir, ["config", "user.email", "95569637+Warlord-K@users.noreply.github.com"])?
    if discover {
        fs_write_text(f"{dir}/requirements.txt", "# standard library only\n")?
        fs_write_text(f"{dir}/test_contract.py", "import pathlib, unittest\nclass Contract(unittest.TestCase):\n    def test_generated_file(self):\n        p = pathlib.Path('new.txt')\n        if p.exists():\n            self.assertEqual(p.read_text(), 'valid')\n")?
        fs_write_text(f"{dir}/.gitignore", "__pycache__/\n")?
        let plan = discover_verify_plan(dir, "")
        assert plan.command == "python3 -m unittest discover"
        let baseline = run_verify_plan(dir, plan)
        assert baseline.exit_code == 0
    }
    cto_git(dir, ["add", "."])?
    cto_git(dir, ["commit", "-m", "fixture"])?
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
        spawn cto_gateway(server, partial, count)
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
    let (calls, promoted, success, trace) = cto_team("partial")?
    assert calls == 1
    assert trace.contains("stale_revision")
    assert not promoted
    assert not success
}

test "keyed team gateway cannot dispatch a peer review after worker spends the cap" with capture_io, fs, net, exec, env, fake_clock(173000), async, rand {
    let (calls, promoted, success, trace) = cto_team("budget")?
    assert trace.contains("\"settled_micro_usd\":40000")
    assert trace.contains("\"settled_micro_usd\":160000")
    assert calls == 2
    assert not promoted
    assert not success
}

test "a recipe omitting verify_cmd must not promote a change that breaks a discoverable passing suite" with capture_io, fs, net, exec, env, fake_clock(174000), async, rand {
    let (_, promoted, success, _) = cto_team("discover")?
    assert not promoted
    assert not success
}

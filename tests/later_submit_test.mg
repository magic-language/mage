import ../src/main

priv fn reply(server: i64) needs { net } {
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
        spawn reply(server)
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
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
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
        spawn reply(server)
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

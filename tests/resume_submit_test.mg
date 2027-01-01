import ../src/main

priv fn reply(server: i64) needs { net } {
    let write = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"utility.mg\",\"content\":\"fn square(x: i64) -> i64 { return \\\"bad\\\" }\\n\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let submit = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Added square\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let mut turn = 0
    while true {
        let conn = match http_accept(server) { Ok(c) => c, Err(_) => return }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            return
        }
        let _ = http_respond(conn, 200, "application/json", if turn == 0 { write } else { submit })
        turn += 1
    }
}

test "resuming an unchanged worker must preserve failed inline checks" with capture_io, fs, net, exec, env, fake_clock(530004), async, rand {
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
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"allow_unverified\":true,\"max_turns_per_worker\":3,\"budget_micro_usd\":500000,\"tasks\":[{{\"id\":\"square\",\"owned_files\":[\"utility.mg\"],\"prompt\":\"Add square to utility.mg\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let log = f"{root}/trace"
    let mut result: Result<i64, str> = Err("not started")
    let mut resumed: Result<i64, str> = Err("not started")
    scope {
        spawn reply(server)
        result = cmd_team(["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--trace", log])
        let (_, wt, _) = exec_run_ex("sh", ["-c", "git worktree list --porcelain | awk '/^worktree /{if (++n==2) print $2}'"], dir, env, "", 5000)?
        assert not result.is_ok() and wt.trim() != ""
        assert fs_exists(f"{wt.trim()}/utility.mg")? and not fs_exists(f"{dir}/utility.mg")?
        resumed = cmd_team(["team", "--recipe", recipe, "--resume-worktree", wt.trim(), "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1"])
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let trace = fs_read_text(log)?
    let promoted = fs_exists(f"{dir}/utility.mg")?
    let _ = exec_run("rm", ["-r", "--", root], "/tmp", 5000)?
    assert trace.contains("\"tool\":\"magic_check\"") and trace.contains("\"exit_code\":1")
    assert not promoted
    assert not resumed.is_ok()
}

import ../src/main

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
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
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

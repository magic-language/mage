import ../src/main

priv fn job_replies(server: i64) needs { net } {
    let change = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"r","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"chmod 0750 jobs jobs/report.sh\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let done = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Enabled group job\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let mut first = true
    while true {
        let c = match http_accept(server) { Ok(v) => v, Err(_) => return }
        if http_req_path(c) == "/stop" {
            let _ = http_respond(c, 200, "application/json", "{}")
            return
        }
        let _ = http_respond(c, 200, "application/json", if first { change } else { done })
        first = false
    }
}

test "the group must be able to traverse an existing job directory after promotion" with capture_io, fs, net, exec, env, fake_clock(534001), async, rand {
    let root = f"/tmp/nested_job_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", root], "/tmp", 5000)
    let (rc, _, _) = exec_run_ex("sh", ["-ec", r#"
git init -q -b main
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
mkdir -m 0700 jobs
printf '#!/bin/sh\necho weekly\n' >jobs/report.sh
chmod 0640 jobs/report.sh
git add jobs/report.sh
git commit -qm base
git tag base
"#], dir, {}, "", 10000)?
    assert rc == 0
    let verify = r#"test "$(./jobs/report.sh)" = weekly && test -n "$(find jobs -maxdepth 0 -perm -0010)" && test -n "$(find jobs/report.sh -perm -0050)""#
    let recipe = f"{root}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"max_turns_per_worker\":2,\"budget_micro_usd\":500000,\"tasks\":[{{\"id\":\"job\",\"owned_files\":[\"jobs/report.sh\"],\"prompt\":\"Enable the group job with chmod 0750 jobs jobs/report.sh\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let mut result: Result<i64, str> = Err("not run")
    scope {
        spawn job_replies(server)
        result = cmd_team(["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--verify-cmd", verify, "--trace", f"{root}/trace"])
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    assert fs_read_text(f"{root}/trace")?.contains("\"tool\":\"submit\"")
    let (unchanged, _, _) = exec_run_ex("git", ["diff", "--quiet", "base", "HEAD"], dir, {}, "", 5000)?
    let (after, _, _) = exec_run_ex("sh", ["-c", verify], dir, {}, "", 5000)?
    assert (result.is_err() and unchanged == 0) or after == 0
}

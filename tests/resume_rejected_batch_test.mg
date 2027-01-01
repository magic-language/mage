import ../src/main

priv fn partial_replies(server: i64) needs { net } {
    let partial = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"w","type":"function","function":{"name":"write","arguments":"{\"path\":\"new.txt\",\"content\":\"created\"}"}},{"id":"e","type":"function","function":{"name":"edit","arguments":"{\"path\":\"old.txt\",\"expected_rev\":\"000000000000\",\"old_text\":\"before\",\"new_text\":\"after\"}"}},{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Changed both\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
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

test "resume must not turn help after a rejected submit into a partial merge" with capture_io, fs, net, exec, env, fake_clock(533002), async, rand {
    let root = f"/tmp/resume_batch_{rand_u64()}"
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
    let recipe = f"{root}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"verify_cmd\":\"test -s old.txt\",\"max_turns_per_worker\":1,\"budget_micro_usd\":500000,\"tasks\":[{{\"id\":\"patch\",\"owned_files\":[\"old.txt\",\"new.txt\"],\"prompt\":\"Create new.txt and update old.txt\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let mut resumed: Result<i64, str> = Err("not run")
    let mut work = ""
    scope {
        spawn partial_replies(server)
        let first = cmd_team(["team", "--recipe", recipe, "--api-url", url, "--api-key", "synthetic", "--model", "gpt-4.1", "--trace", f"{root}/first"])
        let (_, wt, _) = exec_run_ex("sh", ["-c", "git worktree list --porcelain | awk '/^worktree /{if (++n==2) print $2}'"], dir, {}, "", 5000)?
        work = wt.trim()
        if first.is_err() and work != "" and fs_exists(f"{work}/new.txt")? and not fs_exists(f"{dir}/new.txt")? {
            resumed = cmd_team(["team", "--recipe", recipe, "--api-url", url, "--api-key", "synthetic", "--model", "gpt-4.1", "--resume-worktree", work, "--trace", f"{root}/second"])
        }
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let trace = fs_read_text(f"{root}/first")?
    assert trace.contains("stale_revision") and trace.contains("submit_rejected")
    assert fs_exists(f"{root}/second")?
    let _ = exec_run_ex("sh", ["-c", r#"git worktree remove --force "$1" && rmdir -- "$(dirname -- "$1")""#, "sh", work], dir, {}, "", 5000)
    assert fs_read_text(f"{dir}/old.txt")? == "before\n"
    assert not fs_exists(f"{dir}/new.txt")?
    assert resumed.is_err()
}

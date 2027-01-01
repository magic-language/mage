import ../src/main

priv fn cto_send_stale_batch(server: i64) needs { net } {
    let conn = match http_accept(server) {
        Ok(c) => c
        Err(_) => return
    }
    let body = r#"{"choices":[{"index":0,"finish_reason":"tool_calls","message":{"role":"assistant","content":null,"tool_calls":[{"id":"edit1","type":"function","function":{"name":"edit","arguments":"{\"path\":\"hello.txt\",\"expected_rev\":\"000000000000\",\"old_text\":\"before\",\"new_text\":\"after\"}"}},{"id":"done","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Updated hello.txt\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let _ = http_respond(conn, 200, "application/json", body)
}

test "a stale edit cannot be silently closed by submit in the same response" with fs, net, exec, env, fake_clock(40000), async, rand {
    let dir = f"/tmp/mage_cto_batch_{rand_u64()}"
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
        spawn cto_send_stale_batch(server)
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

import ../src/main

priv fn metered_proxy(server: i64, counts: chan<i64>) needs { net, async } {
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
        let body = if calls == 1 {
            r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Read the API contract first."}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.08}}"#
        } else {
            r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Done"}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.03}}"#
        }
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(counts, calls)
}

priv fn follow_proxy_config(port: i64) -> str {
    return f"[roles]\nplanner = \"proxy\"\nworker = \"proxy\"\ndefault = \"proxy\"\n[routes.proxy]\nmodel = \"gpt-4.1\"\nbase_url = \"http://127.0.0.1:{port}/v1/chat/completions\"\napi_key_env = \"MAGE_CTO529_TEST_KEY\"\n"
}

priv fn follow_plan(budget: i64) -> Result<(i64, SessionSummary), str> needs { fs, net, exec, env, clock, async, rand } {
    let dir = f"/tmp/mage_plan_{rand_u64()}"
    fs_mkdir_all(dir)?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let counts: chan<i64> = chan(1)
    let cfg = parse_config_toml(follow_proxy_config(port))?
    let route = resolve_role_route(cfg, "worker", "")
    let plan = build_execution_plan("Explain the API", [], 1, "plan_first", false)
    assert plan.mode == SessionMode.PlanFirst
    let mut jobs = job_registry_new(f"{dir}/.mage/jobs")
    let mut result: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("not started")
    scope {
        spawn metered_proxy(server, counts)
        result = execute_session_prompt_ex("Explain the API", dir, cfg, route, "synthetic", discover_verify_plan(dir, ""), false, plan, 1, 2, budget, 75, "", [], mut jobs, true)
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let calls = recv(counts)
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    let (summary, _, _) = result?
    return Ok((calls, summary))
}

test "a keyed planner makes no gateway call at zero budget" with fs, net, exec, env, fake_clock(529600), async, rand {
    let (calls, summary) = follow_plan(0)?
    assert calls == 0
    assert summary.outcome == SessionOutcome.BudgetExhausted
}

test "a shared keyed route settles both planner and worker usage" with fs, net, exec, env, fake_clock(529700), async, rand {
    let (calls, summary) = follow_plan(500000)?
    assert calls == 2
    assert summary.outcome == SessionOutcome.Completed
    assert summary.cost_micro_usd == 110000
}

test "a direct worker using api_key_env honors zero budget without a CLI key" with fs, net, exec, env, async, rand {
    let dir = f"/tmp/mage_env_key_{rand_u64()}"
    fs_mkdir_all(dir)?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let counts: chan<i64> = chan(1)
    fs_write_text(f"{dir}/mage.toml", follow_proxy_config(port))?
    let mut env: Map<str, str> = {}
    env.set("MAGE_CTO529_TEST_KEY", "synthetic")
    env.set("HOME", dir)
    let mut result: Result<(i64, str, str), str> = Err("not started")
    scope {
        spawn metered_proxy(server, counts)
        result = exec_run_ex(resolve_magic_bin(), ["run", "src/main.mg", "--", "Explain the API", "--dir", dir, "--mode", "direct", "--route", "proxy", "--budget-usd", "0", "--json"], ".", env, "", 60000)
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let calls = recv(counts)
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    let (rc, out, _) = result?
    assert out.contains("\"mode\":\"Direct\"")
    assert calls == 0
    assert rc != 0
    assert out.contains("BudgetExhausted")
}

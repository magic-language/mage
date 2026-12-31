import ../src/main
import ../src/adapters
import ../src/provider
import ../src/billing
import ../src/refinery
import ../src/trace
import ../src/config

test "v058 P0-1 explicit metered api_key_override keeps api_metered billing even when OAuth file exists" with fs, env, fake_clock(1000) {
    let cfg = empty_mage_config()
    let r = resolve_session_route(cfg, "anthropic_messages:claude-sonnet-4-6", "", "", "sk-ant-api03-metered-key")
    assert r.protocol == "anthropic_messages"
    assert r.billing_mode == "api_metered"
    let r_oauth = resolve_session_route(cfg, "anthropic_messages:claude-sonnet-4-6", "", "", "sk-ant-oat01-sub-key")
    assert r_oauth.billing_mode == "subscription"
}

test "v058 P0-1 a metered key overrides configured Anthropic subscription billing" with fs, env, fake_clock(1000) {
    let cfg = parse_config_toml(r#"
[routes.claude_sub]
protocol = "anthropic_messages"
model = "claude-sonnet-4-6"
billing_mode = "subscription"
"#)?
    let metered = resolve_session_route(cfg, "claude_sub", "", "", "sk-ant-api03-test-key")
    assert metered.billing_mode == "api_metered"
    let oauth = resolve_session_route(cfg, "claude_sub", "", "", "sk-ant-oat01-test-token")
    assert oauth.billing_mode == "subscription"
}

test "v058 P0-3 refinery promotion refuses to overwrite ignored local file in base checkout" with fs, exec, fake_clock(1000), rand {
    let tag = f"{rand_u64()}"
    let repo = f"/tmp/mage_p03_ignored_{tag}"
    fs_mkdir_all(repo)?
    let g1 = exec_run("git", ["-C", repo, "init", "-b", "main"], "/tmp", 10000)?
    assert g1.0 == 0
    let _ = exec_run("git", ["-C", repo, "config", "user.name", "Test"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "config", "user.email", "test@local"], "/tmp", 5000)?
    fs_write_text(f"{repo}/.gitignore", "local.secret\n")?
    fs_write_text(f"{repo}/app.txt", "base\n")?
    let _ = exec_run("git", ["-C", repo, "add", ".gitignore", "app.txt"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "commit", "-m", "init"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "checkout", "-b", "feat_ignored"], "/tmp", 5000)?
    fs_write_text(f"{repo}/local.secret", "incoming tracked\n")?
    let _ = exec_run("git", ["-C", repo, "add", "-f", "local.secret"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "commit", "-m", "add tracked ignored file"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "checkout", "main"], "/tmp", 5000)?
    fs_write_text(f"{repo}/local.secret", "precious local config\n")?

    let ir = integrate_branch_isolated_owned(repo, "main", "feat_ignored", "t_p03", "", 30000, ["local.secret"], false)?
    assert not ir.ok
    assert ir.error_msg.contains("base_ignored_or_untracked_collision")
    let kept = fs_read_text(f"{repo}/local.secret")?
    assert kept == "precious local config\n"
    let _ = exec_run("rm", ["-rf", repo], "/tmp", 10000)
}

test "v058 P1-1 interrupted Codex/Responses SSE stream before response.completed returns Err without tool calls" {
    let partial_sse = "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"write\",\"arguments\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"content\\\":\\\"x\\\"}\"}}\n\n"
    let res = parse_adapter_response_body("openai_codex", "openai-codex", "gpt-6.2-sol", partial_sse, 25)
    match res {
        Ok(_) => assert false
        Err(e) => assert e.contains("response.completed")
    }
}

test "v058 P1-2 parse_porcelain_paths preserves both source and destination on staged rename" {
    let paths = parse_porcelain_paths("R  original.txt -> renamed.txt\n")
    assert paths.len() == 2
    assert paths[0] == "original.txt"
    assert paths[1] == "renamed.txt"
}

test "v058 P1-4 OpenRouter usage.cost flows through parser and metered settlement" {
    let body = r#"{"provider":"Inferact","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":1000,"completion_tokens":100,"cost":0.01}}"#
    let tr = parse_adapter_response_body("openrouter", "openrouter", "deepseek/deepseek-v4.1-flash-1214", body, 40)?
    assert tr.reported_cost_micro_usd == 10000
    let base = compute_turn_charge(BillingMode.ApiMetered, "openrouter", "deepseek/deepseek-v4.1-flash-1214", 1000, 100, 0, 0)
    let settled = apply_reported_usage_cost(base, tr.reported_cost_micro_usd)
    assert settled.cost_micro_usd == 10000
    assert settled.pricing_known
}

test "v058 P1-5 trace_flush returns -1 and retains pending batch when destination is unwritable" with fs, exec, fake_clock(1000), rand {
    let tag = f"{rand_u64()}"
    let bad_dir = f"/tmp/mage_ro_trace_{tag}"
    fs_mkdir_all(bad_dir)?
    let th = trace_new_with_run_id(bad_dir, "r_bad", 1000)?
    trace_emit_watchdog_alert(th, "t1", "w1", "probe", "detail")
    let rc = trace_flush(th)
    assert rc < 0
    let _ = exec_run("rm", ["-rf", bad_dir], "/tmp", 5000)
}

priv fn deadline_test_git(dir: str, args: [str]) -> Result<str, str> needs { exec } {
    let vars: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex("git", args, dir, vars, "", 5000)?
    if rc != 0 {
        return Err(err)
    }
    return Ok(out.trim())
}

priv fn deadline_test_repo(dir: str) -> Result<str, str> needs { fs, exec } {
    fs_mkdir_all(dir)?
    let _ = deadline_test_git(dir, ["init", "-b", "main"])?
    let _ = deadline_test_git(dir, ["config", "user.name", "Test"])?
    let _ = deadline_test_git(dir, ["config", "user.email", "test@local"])?
    fs_write_text(f"{dir}/val.txt", "broken\n")?
    let _ = deadline_test_git(dir, ["add", "val.txt"])?
    let _ = deadline_test_git(dir, ["commit", "-m", "init"])?
    return deadline_test_git(dir, ["rev-parse", "HEAD"])
}

priv fn deadline_test_server(srv: i64, slow_cmd: str) -> Result<i64, str> needs { net } {
    let mut requests: i64 = 0
    while true {
        let conn = http_accept(srv)?
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{}")?
            return Ok(requests)
        }
        let body = http_req_body(conn)
        requests += 1
        let mut tool = "write"
        let mut args = r#"{"path":"val.txt","content":"fixed\n"}"#
        if slow_cmd != "" and requests == 1 {
            tool = "run"
            args = f"{{\"cmd\":\"sh\",\"args\":[\"-c\",{json_escape(slow_cmd)}],\"timeout_ms\":10000}}"
        } else if body.contains("ok path=val.txt") {
            tool = "submit"
            args = r#"{"summary":"fixed"}"#
        }
        let escaped = json_escape(args)
        let resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"tool_calls\":[{{\"id\":\"call_{requests}\",\"type\":\"function\",\"function\":{{\"name\":\"{tool}\",\"arguments\":{escaped}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        let _ = http_respond(conn, 200, "application/json", resp)?
    }
    return Ok(requests)
}

priv fn deadline_delegate_probe(root: str, dir: str, url: str) -> str {
    let spec = json_escape(r#"{"tasks":[{"id":"slow","prompt":"Fix val.txt","owned_files":["val.txt"]}]}"#)
    return f"import {root}/src/main as app\nimport {root}/src/config\nimport {root}/src/coordinator\nimport {root}/src/watchdog\nimport {root}/src/trace\nfn main() -> Result<i64, str> needs {{ io, fs, exec, net, env, clock, async, rand }} {{\n    let route = default_single_route({json_escape(url)}, \"\", \"gpt-4o-mini\")\n    let coord = coordinator_new(500000, 20, 1, 1, 1)?\n    let wd = watchdog_new(now_ms(), 1, [], 90000, 180000)\n    let trace = trace_new_with_run_id(\"\", \"deadline_delegate\", now_ms())?\n    let start = now_ms()\n    let summary = app.execute_delegate_tool({json_escape(dir)}, {spec}, route, false, route, \"test-key\", \"\", 1, 80, coord, wd, trace, start + 1000)?\n    print(f\"tasks_merged={{summary.tasks_merged}} {{summary.output}}\")\n    if now_ms() - start >= 4000 {{ return Err(\"child command outlived the parent deadline\") }}\n    return Ok(0)\n}}\n"
}

test "v058 P1 delegation stops a slow child at the one second parent deadline" with fs, exec, net, env, async, rand {
    let scratch = f"/tmp/mage_deadline_delegate_{rand_u64()}"
    let dir = f"{scratch}/repo"
    let base = deadline_test_repo(dir)?
    let marker = f"{scratch}/child-started"
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let host = "http:" + "/" + "/127.0.0.1"
    let root = deadline_test_git(".", ["rev-parse", "--show-toplevel"])?
    let probe = f"{scratch}/deadline_probe.mg"
    fs_write_text(probe, deadline_delegate_probe(root, dir, f"{host}:{port}/v1/chat/completions"))?
    let magic = resolve_magic_bin()
    let mut result: Result<(i64, str, str), str> = Err("not run")
    scope {
        spawn deadline_test_server(srv, f"touch {marker}; exec sleep 5")
        result = exec_run(magic, ["run", probe], root, 15000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    let checked: Result<i64, str> = if rc == 0 { Ok(rc) } else { Err(f"delegation probe failed: {out} {err}") }
    let _ = checked?
    assert fs_exists(marker)?
    assert out.contains("tasks_merged=0")
    assert out.contains("hard_timeout")
    assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
    let _ = exec_run("rm", ["-rf", scratch], "/tmp", 5000)
}

priv fn check_repair_deadline(slow_oracle: bool) -> Result<i64, str> needs { fs, exec, net, env, async, rand } {
    let scratch = f"/tmp/mage_deadline_repair_{rand_u64()}"
    let dir = f"{scratch}/repo"
    let base = deadline_test_repo(dir)?
    let oracle = f"{scratch}/oracle.sh"
    let marker = f"{scratch}/evaluation-started"
    let delay = if slow_oracle { f"touch {marker}; sleep 5; " } else { "" }
    let passing = r#"{"score":1,"total":1,"holdout_score":1,"holdout_total":1,"passing_fixtures":["f1"],"clusters":[]}"#
    let failing = r#"{"score":0,"total":1,"holdout_score":0,"holdout_total":1,"passing_fixtures":[],"clusters":[{"id":"c1","summary":"Fix val.txt","files":["val.txt"]}]}"#
    fs_write_text(oracle, f"if grep -q fixed val.txt; then {delay}printf '%s\\n' '{passing}'; else printf '%s\\n' '{failing}'; fi\n")?
    let verify_cmd = if slow_oracle { "true" } else { f"touch {marker}; exec sleep 5" }
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let host = "http:" + "/" + "/127.0.0.1"
    let url = f"{host}:{port}/v1/chat/completions"
    let root = deadline_test_git(".", ["rev-parse", "--show-toplevel"])?
    let magic = resolve_magic_bin()
    let vars: Map<str, str> = {"MAGE_HARD_TIMEOUT_S": "2"}
    let mut result: Result<(i64, str, str), str> = Err("not run")
    scope {
        spawn deadline_test_server(srv, "")
        result = exec_run_ex(magic, ["run", "src/main.mg", "--", "repair", "--repo", dir, "--oracle-cmd", f"sh {oracle}", "--api-url", url, "--api-key", "test-key", "--model", "gpt-4o-mini", "--max-waves", "1", "--workers", "1", "--verify-cmd", verify_cmd, "--watchdog-ms", "10"], root, vars, "", 18000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    if not out.contains("hard_timeout") { return Err(f"repair did not report hard_timeout: {out} {err}") }
    assert rc != 0
    assert fs_exists(marker)?
    assert out.contains("\"failure_phase\":\"hard_timeout\"")
    assert out.contains("\"merges_ok\":0")
    assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
    assert fs_read_text(f"{dir}/val.txt")? == "broken\n"
    let _ = exec_run("rm", ["-rf", scratch], "/tmp", 5000)
    return Ok(0)
}

test "v058 P1 repair never promotes after a slow verifier exceeds the hard deadline" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline(false)?
}

test "v058 P1 repair never promotes after a slow oracle exceeds the hard deadline" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline(true)?
}

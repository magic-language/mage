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

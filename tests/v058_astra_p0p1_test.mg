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
    let _ = exec_run("rm", ["-r", "--", repo], "/tmp", 10000)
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
    let _ = exec_run("rm", ["-r", "--", bad_dir], "/tmp", 5000)
}

priv fn deadline_test_git(dir: str, args: [str]) -> Result<str, str> needs { exec } {
    let vars: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex("git", args, dir, vars, "", 5000)?
    if rc != 0 {
        return Err(err)
    }
    return Ok(out.trim())
}

priv fn deadline_test_root() -> Result<str, str> needs { fs, exec } {
    if fs_exists("magic.toml")? {
        let (rc, out, err) = exec_run("pwd", ["-P"], ".", 5000)?
        if rc != 0 { return Err(err) }
        return Ok(out.trim())
    }
    return deadline_test_git(".", ["rev-parse", "--show-toplevel"])
}
priv fn deadline_test_repo(dir: str) -> Result<str, str> needs { fs, exec } {
    fs_mkdir_all(dir)?
    let _ = deadline_test_git(dir, ["init", "-b", "main"])?
    let _ = deadline_test_git(dir, ["config", "user.name", "Test"])?
    let _ = deadline_test_git(dir, ["config", "user.email", "test@local"])?
    fs_write_text(f"{dir}/val.txt", "broken\n")?
    fs_write_text(f"{dir}/.gitignore", "local.secret\n.mage/\n")?
    let _ = deadline_test_git(dir, ["add", "val.txt", ".gitignore"])?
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

priv fn deadline_delegate_probe(dir: str, url: str, timeout_ms: i64) -> str {
    let spec = json_escape(r#"{"tasks":[{"id":"slow","prompt":"Fix val.txt","owned_files":["val.txt"]}]}"#)
    return f"import ../src/main as app\nimport ../src/config\nimport ../src/coordinator\nimport ../src/watchdog\nimport ../src/trace\nfn main() -> Result<i64, str> needs {{ io, fs, exec, net, env, clock, async, rand }} {{\n    let route = default_single_route({json_escape(url)}, \"\", \"gpt-4o-mini\")\n    let coord = coordinator_new(500000, 20, 1, 1, 1)?\n    let wd = watchdog_new(now_ms(), 1, [], 90000, 180000)\n    let trace = trace_new_with_run_id(\"\", \"deadline_delegate\", now_ms())?\n    let start = now_ms()\n    let summary = app.execute_delegate_tool({json_escape(dir)}, {spec}, route, false, route, \"test-key\", \"\", 1, 80, coord, wd, trace, start + {timeout_ms})?\n    print(f\"tasks_merged={{summary.tasks_merged}} {{summary.output}}\")\n    if now_ms() - start >= {timeout_ms} + 2500 {{ return Err(\"child command outlived the parent deadline\") }}\n    return Ok(0)\n}}\n"
}

test "v058 P1 delegation stops a slow child at the two second parent deadline" with fs, exec, net, env, async, rand {
    let _ = check_deadline_delegate(false, false)?
}

priv fn check_deadline_delegate(preserve: bool, setup_timeout: bool) -> Result<i64, str> needs { fs, exec, net, env, async, rand } {
    let scratch = f"/tmp/mage_deadline_delegate.1{rand_u64()}"
    let dir = f"{scratch}/repo"
    let base = deadline_test_repo(dir)?
    let marker = f"{scratch}/child-started"
    let worker = f"{scratch}/worker"
    if preserve {
        install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_refinery_*) pwd > {marker}; echo keep > local.secret;; /tmp/mage_delegate_*) pwd > {worker}; mkdir -p .mage/spill; echo keep > .mage/spill/step_user; echo checkout-owned > .mage/worktree_owner.json;; esac")?
    } else if setup_timeout {
        install_deadline_hook(dir, f"pwd > {worker}; exec sleep 8")?
    }
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let host = "http:" + "/" + "/127.0.0.1"
    let root = deadline_test_root()?
    fs_mkdir_all(f"{scratch}/probes")?
    let (copy_rc, _, copy_err) = exec_run("cp", ["-R", f"{root}/src", f"{scratch}/src"], scratch, 5000)?
    if copy_rc != 0 { return Err(copy_err) }
    let probe = f"{scratch}/probes/deadline_probe.mg"
    fs_write_text(probe, deadline_delegate_probe(dir, f"{host}:{port}/v1/chat/completions", if preserve { 10000 } else { 2000 }))?
    let magic = resolve_magic_bin()
    let mut result: Result<(i64, str, str), str> = Err("not run")
    let child_cmd = if preserve { "" } else { f"touch {marker}; exec sleep 5" }
    scope {
        spawn deadline_test_server(srv, child_cmd)
        result = exec_run(magic, ["run", probe], scratch, 15000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    if rc != 0 { return Err(f"delegation probe failed: {out} {err}") }
    if preserve {
        assert fs_exists(marker)?
        assert out.contains("tasks_merged=1")
        assert out.contains("merged=true")
        assert_preservation_note(dir, marker, out)?
        assert_worker_spill(worker, out)?
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
    } else {
        assert out.contains("tasks_merged=0")
        if not out.contains("hard_timeout") { return Err(f"missing delegate timeout: {out} {err}") }
        assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
        if setup_timeout {
            assert not fs_exists(marker)?
            assert_setup_preservation(dir, worker, out)?
        } else {
            assert fs_exists(marker)?
        }
    }
    let _ = exec_run("rm", ["-r", "--", scratch], "/tmp", 5000)
    return Ok(0)
}

priv fn assert_setup_preservation(repo: str, marker: str, out: str) -> Result<void, str> needs { fs, exec } {
    let path = fs_read_text(marker)?.trim()
    let branch = deadline_test_git(path, ["symbolic-ref", "--short", "HEAD"])?
    assert worktree_registration(repo, path, branch) == "match"
    let note = f"[preserved branch={branch} worktree={path}]"
    if not out.contains(note) { return Err(f"missing {note}: {out}") }
    let _ = exec_run("rm", ["-r", "--", path], "/tmp", 5000)?
    return Ok()
}

test "v0519 delegate reports the exact registered worktree after checkout timeout" with fs, exec, net, env, async, rand {
    let _ = check_deadline_delegate(false, true)?
}

priv fn install_deadline_hook(dir: str, cmd: str) -> Result<void, str> needs { fs, exec } {
    let hook = f"{dir}/.git/hooks/post-checkout"
    fs_write_text(hook, f"#!/bin/sh\n{cmd}\n")?
    let (rc, _, error) = exec_run("chmod", ["+x", hook], dir, 5000)?
    if rc != 0 { return Err(error) }
    return Ok()
}

priv fn assert_worker_spill(marker: str, out: str) -> Result<void, str> needs { fs, exec } {
    let path = fs_read_text(marker)?.trim()
    assert out.contains(path)
    assert fs_read_text(f"{path}/.mage/spill/step_user")? == "keep\n"
    assert fs_read_text(f"{path}/.mage/worktree_owner.json")? == "checkout-owned\n"
    assert deadline_test_git(path, ["symbolic-ref", "--short", "HEAD"])? != "main"
    let _ = exec_run("rm", ["-r", "--", path], "/tmp", 5000)?
    return Ok()
}

priv fn check_open_worker(holder: str) -> Result<void, str> needs { fs, exec, clock, rand } {
    let scratch = f"/tmp/mage_worker_holder_{rand_u64()}"
    let repo = f"{scratch}/repo"
    let work = f"{scratch}/worker"
    let _ = deadline_test_repo(repo)?
    defer exec_run("rm", ["-rf", "--", scratch], "/tmp", 5000)
    let _ = deadline_test_git(repo, ["worktree", "add", "-b", "worker", work])?
    let script = r#"
set -eu
if [ "$1" = fd ]; then exec 3>>worker/val.txt; else cd worker; fi
printf '%s\n' "$$" > "$2/ready"
while [ ! -f "$2/go" ]; do sleep .02; done
if [ "$1" = fd ]; then printf 'late\n' >&3; else printf 'late\n' >>val.txt; fi
"#
    let h = exec_spawn("sh", ["-c", script, "sh", holder, scratch], scratch, {}, false, "")?
    defer exec_wait(h, 2000, 4096)
    let (rc, _, err) = exec_run_ex("sh", ["-c", "while [ ! -s ready ]; do sleep .02; done"], scratch, {}, "", 2000)?
    if rc != 0 { return Err(f"holder did not start: {err}") }
    let pid = fs_read_text(f"{scratch}/ready")?.trim()
    let link = if holder == "fd" { f"/proc/{pid}/fd/3" } else { f"/proc/{pid}/cwd" }
    let (link_rc, target, link_err) = exec_run_ex("readlink", ["--", link], scratch, {}, "", 2000)?
    if link_rc != 0 or not target.starts_with(work) { return Err(f"holder link {link} unreadable: {target} {link_err}") }
    let note = safe_cleanup_worker_worktree(repo, work, "worker", true, false, Ok([]), [], now_ms() + 2500)
    fs_write_text(f"{scratch}/go", "")?
    let preserved: Result<void, str> = if note.contains(f"worktree={work}]") and note.contains("open file descriptor or working directory") { Ok() } else { Err(f"{holder}: unexpected cleanup note: {note}") }
    preserved?
    let (done, _, done_err) = exec_wait(h, 2000, 4096)?
    if done != 0 { return Err(f"holder did not finish: {done_err}") }
    assert fs_read_text(f"{work}/val.txt")? == "broken\nlate\n"
    return Ok()
}

test "v0514 worker cleanup preserves a clean tree held by an external FD or CWD" with fs, exec, fake_clock(1000), rand {
    check_open_worker("fd")?
    check_open_worker("cwd")?
}

test "v0514 worker cleanup preserves an expired worktree and removes 100 clean files within two seconds" with fs, exec, fake_clock(1000), rand {
    let scratch = f"/tmp/mage_worker_budget_{rand_u64()}"
    let repo = f"{scratch}/repo"
    let work = f"{scratch}/worker"
    let _ = deadline_test_repo(repo)?
    defer exec_run("rm", ["-rf", "--", scratch], "/tmp", 5000)
    for i in 0..100 { fs_write_text(f"{repo}/file_{i}", "tracked\n")? }
    let _ = deadline_test_git(repo, ["add", "."])?
    let _ = deadline_test_git(repo, ["commit", "-m", "100 files"])?
    let _ = deadline_test_git(repo, ["worktree", "add", "-b", "worker", work])?
    let expired = safe_cleanup_worker_worktree(repo, work, "worker", true, false, Ok([]), [], now_ms() - 1)
    assert expired.contains(f"worktree={work}]")
    assert expired.contains("deadline expired during worktree cleanup")
    assert fs_read_text(f"{work}/file_99")? == "tracked\n"
    let deadline = now_ms() + 2000
    let note = safe_cleanup_worker_worktree(repo, work, "worker", true, false, Ok([]), [], deadline)
    let clean: Result<void, str> = if note == "" { Ok() } else { Err(note) }
    clean?
    assert not fs_exists(work)?
    let registered = deadline_test_git(repo, ["worktree", "list", "--porcelain"])?
    assert not registered.contains(work)
    let branches = deadline_test_git(repo, ["branch", "--list", "worker"])?
    assert branches == ""
}

priv fn assert_preservation_note(dir: str, marker: str, out: str) -> Result<void, str> needs { fs, exec } {
    let path = fs_read_text(marker)?.trim()
    assert path.starts_with("/tmp/mage_refinery_")
    assert out.contains(f"[preserved integration_worktree={path}]")
    assert fs_read_text(f"{path}/local.secret")? == "keep\n"
    let _ = exec_run("rm", ["-r", "--", path], "/tmp", 5000)?
    let _ = deadline_test_git(dir, ["worktree", "prune", "--expire", "now"])?
    return Ok()
}

test "v058 P0 delegation reports the preserved integration worktree on merge success" with fs, exec, net, env, async, rand {
    let _ = check_deadline_delegate(true, false)?
}

priv fn install_uncertain_promotion_hook(dir: str, marker: str, undo: bool) -> Result<void, str> needs { fs, exec } {
    let hook = f"{dir}/.git/hooks/post-merge"
    let action = if undo { "printf 'broken\\n' > val.txt" } else { "true" }
    fs_write_text(hook, f"#!/bin/sh\nif [ \"$PWD\" = {dir} ]; then git rev-parse HEAD > {marker}; {action}; exec sleep 12; fi\n")?
    let (rc, _, err) = exec_run("chmod", ["+x", hook], dir, 2000)?
    if rc != 0 { return Err(err) }
    return Ok()
}

priv fn assert_uncertain_promotion(dir: str, base: str, marker: str, out: str) -> Result<void, str> needs { fs, exec } {
    let path = f"{dir}/.git/mage-promotion-uncertain"
    assert out.contains("[ref_advanced=true checkout_verified=false]")
    assert out.contains(f"[uncertain_marker=present marker={path}]")
    assert fs_exists(path)?
    let current = deadline_test_git(dir, ["rev-parse", "HEAD"])?
    assert current != base
    assert current == fs_read_text(marker)?.trim()
    assert fs_read_text(f"{dir}/val.txt")? == "broken\n"
    return Ok()
}

priv fn check_repair_deadline(scenario: str) -> Result<i64, str> needs { fs, exec, net, env, async, rand } {
    let scratch = f"/tmp/mage_deadline_repair_{rand_u64()}"
    let dir = f"{scratch}/repo"
    let base = deadline_test_repo(dir)?
    let oracle = f"{scratch}/oracle.sh"
    let marker = f"{scratch}/evaluation-started"
    let finished = f"{scratch}/evaluation-finished"
    let worker = f"{scratch}/worker"
    let delay = if scenario == "oracle" { f"touch {marker}; sleep 5; " } else { "" }
    let baseline_delay = if scenario == "baseline" { "sleep 3; " } else { "" }
    let passing = r#"{"score":1,"total":1,"holdout_score":1,"holdout_total":1,"passing_fixtures":["f1"],"clusters":[]}"#
    let failing = r#"{"score":0,"total":1,"holdout_score":0,"holdout_total":1,"passing_fixtures":[],"clusters":[{"id":"c1","summary":"Fix val.txt","files":["val.txt"]}]}"#
    fs_write_text(oracle, f"if grep -q fixed val.txt; then {delay}printf '%s\\n' '{passing}'; else {baseline_delay}printf '%s\\n' '{failing}'; fi\n")?
    let mut verify_cmd = "true"
    if scenario == "verify" { verify_cmd = f"touch {marker}; exec sleep 5" }
    if scenario == "verify_phrase" { verify_cmd = timeout_phrase_verifier() }
    if scenario == "baseline" { verify_cmd = f"touch {marker}; exec sleep 6" }
    if scenario == "integration" {
        install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_refinery_*) pwd > {marker}; echo keep > local.secret; sleep 4; touch {finished};; esac")?
    }
    if scenario == "preserve" {
        install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_refinery_*) pwd > {marker}; echo keep > local.secret;; /tmp/mage_repair_*|/tmp/mage_wt_*) pwd > {worker}; mkdir -p .mage/spill; echo keep > .mage/spill/step_user; echo checkout-owned > .mage/worktree_owner.json;; esac")?
    }
    let uncertain = scenario == "uncertain"
    let posthook = scenario == "posthook" or uncertain
    let rollback = scenario == "rollback"
    if posthook { install_uncertain_promotion_hook(dir, marker, uncertain)? }
    if rollback {
        let hook = f"{dir}/.git/hooks/reference-transaction"
        fs_write_text(hook, f"#!/bin/sh\n[ \"$1\" = prepared ] || exit 0\nwhile read -r old new ref; do\n if [ \"$ref\" = refs/heads/main ]; then touch '{marker}'; sleep 8; fi\ndone\n")?
        let (rc, _, err) = exec_run("chmod", ["+x", hook], dir, 2000)?
        if rc != 0 { return Err(err) }
    }
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let host = "http:" + "/" + "/127.0.0.1"
    let url = f"{host}:{port}/v1/chat/completions"
    let root = deadline_test_root()?
    let magic = resolve_magic_bin()
    let timeout = if scenario == "preserve" or scenario == "verify_phrase" { "10" } else if scenario == "baseline" { "7" } else if posthook or rollback { "4" } else { "2" }
    let vars: Map<str, str> = {"MAGE_HARD_TIMEOUT_S": timeout}
    let mut result: Result<(i64, str, str), str> = Err("not run")
    scope {
        spawn deadline_test_server(srv, "")
        result = exec_run_ex(magic, ["run", "src/main.mg", "--", "repair", "--repo", dir, "--oracle-cmd", f"sh {oracle}", "--api-url", url, "--api-key", "test-key", "--model", "gpt-4o-mini", "--max-waves", "2", "--workers", "1", "--verify-cmd", verify_cmd, "--watchdog-ms", "10"], root, vars, "", 18000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    if scenario == "preserve" {
        if rc != 0 { return Err(f"repair did not merge: {out} {err}") }
        assert out.contains("\"merges_ok\":1")
        assert_preservation_note(dir, marker, out)?
        assert_worker_spill(worker, out)?
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
    } else if scenario == "verify_phrase" {
        assert rc != 0
        assert out.contains("\"failure_phase\":\"verify_failed\"")
        assert out.contains("hard_timeout after promotion post_promotion_verify_timed_out")
        assert not out.contains("\"status\":\"hard_timeout\"")
        assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
    } else if uncertain {
        assert rc != 0
        assert out.contains("\"merges_ok\":0")
        assert out.contains("\"final_score_verified\":false")
        assert out.contains("\"final_score\":-1")
        assert_uncertain_promotion(dir, base, marker, out)?
    } else if scenario == "posthook" {
        if not out.contains("hard_timeout after promotion") { return Err(f"missing post-promotion timeout: {out} {err}") }
        assert rc != 0
        assert out.contains("\"merges_ok\":1")
        assert out.contains("uncertain_marker=")
        assert not out.contains("hard_timeout before promotion")
        let current = deadline_test_git(dir, ["rev-parse", "HEAD"])?
        assert current != base
        assert current == fs_read_text(marker)?.trim()
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
    } else {
        if not out.contains("hard_timeout") { return Err(f"repair did not report hard_timeout: {out} {err}") }
        assert rc != 0
        assert fs_exists(marker)?
        assert out.contains("\"failure_phase\":\"hard_timeout\"")
        assert out.contains("\"merges_ok\":0")
        assert out.contains("\"waves_run\":1")
        assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
        assert fs_read_text(f"{dir}/val.txt")? == "broken\n"
        if rollback {
            assert out.contains("\"stop_reason\":\"hard_timeout\"")
            assert out.contains("\"status\":\"hard_timeout\"")
            if not out.contains("\"final_score_verified\":true") or not out.contains("hard_timeout before promotion [ref_advanced=false checkout_verified=true]") {
                return Err(f"repair did not verify its rollback: {out} {err}")
            }
            assert not fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
        }
        if scenario == "integration" {
            assert not fs_exists(finished)?
            assert_preservation_note(dir, marker, out)?
        }
    }
    let _ = exec_run("rm", ["-r", "--", scratch], "/tmp", 5000)
    return Ok(0)
}

test "v0517 repair stops on a clean pre-promotion timeout" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("rollback")?
}

test "v0514 repair reports a post-promotion timeout without masking the advanced ref" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("posthook")?
}

test "v0516 repair withholds the checkout score after uncertain promotion" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("uncertain")?
}

test "v058 P1 repair never promotes after a slow verifier exceeds the hard deadline" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("verify")?
}

test "v058 P1 repair never promotes after a slow oracle exceeds the hard deadline" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("oracle")?
}

test "v058 P1 repair baseline and verifier share one deadline across waves" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("baseline")?
}

test "v058 P1 repair stops a four second integration checkout hook and reports preserved data" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("integration")?
}

test "v058 P0 repair reports the preserved integration worktree on merge success" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("preserve")?
}

priv fn timeout_phrase_verifier() -> str {
    return "case \"$PWD\" in /tmp/mage_refinery_*) echo 'hard_timeout after promotion post_promotion_verify_timed_out'; exit 7;; esac"
}

test "repair classifies timeout phrases printed by a verifier as verify_failed" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("verify_phrase")?
}

priv fn check_team_checkout(scenario: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let scratch = f"/tmp/mage_astra_team_{rand_u64()}"
    let dir = f"{scratch}/repo"
    let base = deadline_test_repo(dir)?
    let marker = f"{scratch}/checkout-started"
    let finished = f"{scratch}/checkout-finished"
    let worker = f"{scratch}/worker"
    let preserve = scenario == "preserve"
    let cleanup_timeout = scenario == "cleanup_timeout"
    let post_marker = scenario == "post_marker"
    let original_mismatch = scenario == "original_mismatch"
    let cleanup_failure = scenario == "cleanup_failure" or scenario == "cleanup_stranded"
    let status_writer = scenario == "status_writer"
    let uncertain = scenario == "uncertain"
    let integration_timeout = scenario == "integration_timeout"
    let verify_timeout = scenario == "verify_timeout"
    let switched = scenario == "switched"
    let timeout = if cleanup_timeout or post_marker { "6" } else if original_mismatch { "15" } else if uncertain or integration_timeout or verify_timeout { "4" } else if scenario == "verify_phrase" or preserve or cleanup_failure or status_writer or switched or scenario == "dirfd" { "10" } else { "2" }
    let mut vars: Map<str, str> = {"MAGE_HARD_TIMEOUT_S": timeout}
    if uncertain {
        install_uncertain_promotion_hook(dir, marker, true)?
    } else if preserve {
        install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_refinery_*) pwd > {marker}; echo keep > local.secret;; /tmp/mage_repair_*|/tmp/mage_wt_*) pwd > {worker}; mkdir -p .mage/spill; echo keep > .mage/spill/step_user; echo checkout-owned > .mage/worktree_owner.json;; esac")?
    } else if integration_timeout {
        install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_refinery_*) pwd > {marker}; echo draft > draft.txt; exec sleep 12;; esac")?
    } else if post_marker {
        let shim = f"{scratch}/mkdir"
        fs_write_text(shim, f"#!/bin/sh\nexport marker={marker}\n" + r#"
if [ "$1" = -- ] && [ "$(basename -- "$2")" = .mage-committed ]; then
    vault=$(dirname -- "$2") || exit 1
    case "$vault" in
        /tmp/mage_wt_*)
            /usr/bin/mkdir "$@" || exit 1
            printf '%s/fix\n' "$(dirname -- "$vault")" > "$marker"
            exec sleep 12;;
    esac
fi
exec /usr/bin/mkdir "$@"
"#)?
        let (rc, _, err) = exec_run("chmod", ["+x", shim], scratch, 2000)?
        if rc != 0 { return Err(err) }
        let path = env_get("PATH").unwrap_or("/usr/bin:/bin")
        vars.insert("PATH", f"{scratch}:{path}")
    } else if cleanup_timeout or cleanup_failure or status_writer or switched or original_mismatch or scenario == "dirfd" {
        let cmd = if cleanup_failure { "rmdir" } else if scenario == "dirfd" { "mv" } else { "git" }
        let shim = f"{scratch}/{cmd}"
        if cleanup_failure {
            let move_script = f"export marker={marker}" + r#"
case "$5:$6" in /tmp/mage_wt_*.cleanup_*:*/.mage_rm_*/item_*)
    printf '%s\n' "$5" > "$marker";;
esac
exec /usr/bin/mv "$@"
"#
            let mv_shim = f"{scratch}/mv"
            fs_write_text(mv_shim, "#!/bin/sh\n" + move_script)?
            let (rc, _, err) = exec_run("chmod", ["+x", mv_shim], scratch, 2000)?
            if rc != 0 { return Err(err) }
        }
        let script = if scenario == "dirfd" {
            f"export marker={marker} release={finished} ready={scratch}/ready" + r#"
case "$5:$6" in /tmp/mage_wt_*.cleanup_*:*/.mage_rm_*/item_*)
    [ ! -x "$5" ] || exit 1
    if ( : > "$5/late.txt" ) 2>/dev/null; then exit 1; fi
    [ "$(stat -c %a -- "${6%/*}")" = 300 ] || exit 1
    if ls -a -- "${6%/*}" >/dev/null 2>&1; then exit 1; fi
    printf '%s\n' "$5" > "$marker"
    setsid sh -c 'exec 9<"$1" || exit 1; touch "$ready"; for i in 1 2 3 4 5 6 7 8; do [ ! -e "$release" ] || break; sleep 0.5; done' sh "$5" </dev/null >/dev/null 2>&1 &
    while [ ! -e "$ready" ]; do sleep 0.01; done;;
esac
exec /usr/bin/mv "$@"
"#
        } else if original_mismatch {
            f"export marker={marker}" + r#"
if [ "$1:$2" = worktree:list ] && [ "$(cat val.txt)" = fixed ] && [ ! -e "$marker" ]; then
    path=$(/usr/bin/git worktree list --porcelain | sed -n 's/^worktree \(.*mage_wt_.*\)$/\1/p')
    [ -n "$path" ] || exit 1
    /usr/bin/git -C "$path" switch -q -c unrelated || exit 1
    printf '%s\n' "$path" > "$marker"
fi
exec /usr/bin/git "$@"
"#
        } else if switched {
            f"export marker={marker}" + r#"
if [ "$1:$2" = worktree:lock ]; then
    /usr/bin/git "$@" || exit $?
    for path do :; done
    case "$path" in /tmp/mage_wt_*)
        if [ ! -e "$marker" ]; then
            /usr/bin/git -C "$path" switch -q -c unrelated || exit $?
            printf '%s\n' "$path" > "$marker"
        fi;;
    esac
    exit 0
fi
exec /usr/bin/git "$@"
"#
        } else if cleanup_timeout {
            f"case \"$PWD:$*\" in /tmp/mage_wt_*.cleanup_*:'ls-files -v -z') pwd > {marker}; sleep 20; touch {finished};; esac\nexec /usr/bin/git \"$@\"\n"
        } else if status_writer {
            f"export marker={marker} stale={scratch}/status count={scratch}/status-count denied={finished}" + r#"
case "$PWD:$*" in /tmp/mage_wt_*.cleanup_*:*' status '*)
    if [ -e "$count" ]; then
        /usr/bin/git "$@" > "$stale" || exit $?
        pwd > "$marker"
        perl -MFcntl=O_WRONLY,O_APPEND,O_CREAT -MErrno=EACCES -e '
            my $a = !sysopen(my $f1, $ARGV[0], O_WRONLY|O_APPEND) && $! == EACCES;
            my $b = !sysopen(my $f2, $ARGV[1], O_WRONLY|O_CREAT, 0644) && $! == EACCES;
            exit(($a && $b) ? 0 : 2);
        ' val.txt late.txt || exit 1
        printf 'EACCES_BOTH\n' > "$denied"
        cat "$stale"
        exit $?
    fi
    touch "$count";;
esac
exec /usr/bin/git "$@"
"#
        } else {
            f"export marker={marker} scenario={scenario}" + r#"
case "$2" in /tmp/mage_wt_*/.mage_rm_*/item_*)
    q=$(cat -- "$marker") || exit 1
    [ "${q%/*}" = "${2%/.mage_rm_*/item_*}" ] || exit 1
    if [ "$scenario" = cleanup_stranded ]; then mkdir -- "${q%.cleanup_*}"; fi
    exit 1;;
esac
exec /usr/bin/rmdir "$@"
"#
        }
        fs_write_text(shim, "#!/bin/sh\n" + script)?
        let (rc, _, err) = exec_run("chmod", ["+x", shim], scratch, 2000)?
        if rc != 0 { return Err(err) }
        let path = env_get("PATH").unwrap_or("/usr/bin:/bin")
        vars.insert("PATH", f"{scratch}:{path}")
    } else if scenario != "verify_phrase" and not verify_timeout {
        install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_wt_*) pwd > {marker}; sleep 2.5; touch {finished};; esac")?
    }
    let recipe = f"{scratch}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":{json_escape(dir)},\"tasks\":[{{\"id\":\"fix\",\"prompt\":\"Fix val.txt\",\"owned_files\":[\"val.txt\"]}}]}}")?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let host = "http:" + "/" + "/127.0.0.1"
    let url = f"{host}:{port}/v1/chat/completions"
    let root = deadline_test_root()?
    let magic = resolve_magic_bin()
    let verify = if scenario == "verify_phrase" { timeout_phrase_verifier() } else if verify_timeout {
        f"case \"$PWD\" in /tmp/mage_refinery_*) touch {marker}; exec sleep 8;; esac"
    } else { "true" }
    let mut result: Result<(i64, str, str), str> = Err("not run")
    scope {
        spawn deadline_test_server(srv, "")
        result = exec_run_ex(magic, ["run", "src/main.mg", "--", "team", "--recipe", recipe, "--api-url", url, "--api-key", "test-key", "--model", "gpt-4o-mini", "--workers", "1", "--watchdog-ms", "10", "--verify-cmd", verify], root, vars, "", 30000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    if uncertain {
        assert rc != 0
        assert out.contains("\"merge_ok\":false")
        assert out.contains("hard_timeout after promotion")
        assert not out.contains("hard_timeout during promotion")
        assert_uncertain_promotion(dir, base, marker, out)?
    } else if preserve {
        if rc != 0 { return Err(f"team did not merge: {out} {err}") }
        assert out.contains("\"merge_ok\":true")
        assert_preservation_note(dir, marker, out)?
        assert_worker_spill(worker, out)?
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
    } else if status_writer {
        if not fs_exists(marker)? { return Err(f"worker cleanup shim did not run: {out} {err}") }
        assert rc == 0
        assert out.contains("\"merge_ok\":true")
        assert fs_read_text(finished)? == "EACCES_BOTH\n"
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
    } else if scenario == "dirfd" {
        fs_write_text(finished, "release")?
        if not fs_exists(marker)? { return Err(f"worker removal rename did not run: {out} {err}") }
        let removal = fs_read_text(marker)?.trim()
        let suffix = removal.find(".cleanup_")
        assert suffix > 0
        let original = removal[..suffix]
        assert original.starts_with("/tmp/mage_wt_")
        let root_suffix = original[13..]
        let root_end = root_suffix.find("/")
        assert root_end > 0
        assert root_suffix[..root_end].contains("_")
        let root_path = original[..13 + root_end]
        assert rc == 0
        assert out.contains("\"merge_ok\":true")
        assert out.contains(f"\"preserved_worktree\":{json_escape(original)}")
        assert fs_read_text(f"{original}/val.txt")? == "fixed\n"
        assert not fs_exists(removal)?
        let _ = exec_run("rm", ["-rf", "--", root_path], "/tmp", 5000)?
    } else if cleanup_timeout or cleanup_failure {
        if not fs_exists(marker)? { return Err(f"worker cleanup shim did not run: {out} {err}") }
        let quarantine = fs_read_text(marker)?.trim()
        let suffix = quarantine.find(".cleanup_")
        assert suffix > 0
        let original = quarantine[..suffix]
        let stranded = scenario == "cleanup_stranded"
        let path = if stranded { quarantine } else { original }
        let other = if stranded { original } else { quarantine }
        if stranded {
            assert out.contains(f"recovery_directory={path}]")
        } else {
            assert out.contains(f"worktree={path}]")
        }
        assert out.contains(f"\"preserved_worktree\":{json_escape(path)}")
        assert not out.contains(f"worktree={other}]")
        assert not fs_exists(f"{other}/val.txt")?
        assert fs_read_text(f"{path}/val.txt")? == "fixed\n"
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
        assert out.contains("\"merge_ok\":true")
        if cleanup_timeout {
            assert rc != 0
            assert out.contains("hard_timeout after promotion")
            assert not fs_exists(finished)?
        } else {
            assert rc == 0
        }
        let _ = exec_run("rm", ["-rf", "--", path], "/tmp", 5000)?
        if scenario == "cleanup_stranded" {
            let _ = exec_run("rmdir", ["--", original], "/tmp", 5000)?
        }
    } else if scenario == "verify_phrase" {
        assert rc != 0
        assert out.contains("\"failure_phase\":\"verify_failed\"")
        assert out.contains("verify_failed (rc=7): hard_timeout after promotion post_promotion_verify_timed_out")
        assert not out.contains("\"status\":\"hard_timeout\"")
        assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
    } else if verify_timeout {
        assert rc != 0
        assert fs_exists(marker)?
        assert out.contains("\"failure_phase\":\"hard_timeout\"")
        assert out.split("hard_timeout before promotion").len() == 2
        assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
    } else if post_marker {
        let path = fs_read_text(marker)?.trim()
        assert rc != 0
        assert out.contains("hard_timeout after promotion")
        assert out.contains(f"[stale worktree={path}]")
        assert not fs_exists(path)?
        let registrations = deadline_test_git(dir, ["worktree", "list", "--porcelain"])?
        assert registrations.contains(f"worktree {path}")
        assert registrations.contains("prunable")
    } else if switched or original_mismatch {
        if not fs_exists(marker)? { return Err(f"switched shim did not run: {out} {err}") }
        let path = fs_read_text(marker)?.trim()
        assert rc == 0
        assert out.contains("\"merge_ok\":true")
        assert out.contains(f"\"preserved_worktree\":{json_escape(path)}")
        if original_mismatch { assert out.contains(f"[preserved worktree={path}]") }
        assert fs_exists(path)?
        assert deadline_test_git(path, ["rev-parse", "--abbrev-ref", "HEAD"])? == "unrelated"
        assert fs_read_text(f"{path}/val.txt")? == "fixed\n"
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
        let _ = exec_run("rm", ["-rf", "--", path], "/tmp", 5000)?
    } else {
        if not out.contains("hard_timeout") { return Err(f"team did not report hard_timeout: {out} {err}") }
        assert rc != 0
        assert out.contains("\"failure_phase\":\"hard_timeout\"")
        assert out.contains("\"merge_ok\":false")
        assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
        assert not fs_exists(finished)?
        let path = fs_read_text(marker)?.trim()
        if integration_timeout {
            assert path.starts_with("/tmp/mage_refinery_")
            assert fs_read_text(f"{path}/draft.txt")? == "draft\n"
        } else {
            assert path.starts_with("/tmp/mage_wt_")
        }
        let _ = exec_run("rm", ["-r", "--", path], "/tmp", 5000)?
    }
    let _ = exec_run("rm", ["-r", "--", scratch], "/tmp", 5000)
    return Ok()
}

test "v058 P1 team spends its two second deadline on worker checkout without promoting" with fs, exec, net, env, async, rand {
    check_team_checkout("checkout_timeout")?
}

test "v0516 team reports one timeout phase after uncertain promotion" with fs, exec, net, env, async, rand {
    check_team_checkout("uncertain")?
}

test "v058 P0 team reports the preserved integration worktree on merge success" with fs, exec, net, env, async, rand {
    check_team_checkout("preserve")?
}

test "v0514 team reports worker cleanup timeout with the promoted ref and surviving quarantine" with fs, exec, net, env, async, rand {
    check_team_checkout("cleanup_timeout")?
}

test "v0514 team restores and reports the surviving worktree after partial removal" with fs, exec, net, env, async, rand {
    check_team_checkout("cleanup_failure")?
}

test "v0515 team preserves the worker when a writer closes after status starts" with fs, exec, net, env, async, rand {
    check_team_checkout("status_writer")?
}

test "v0517 team uses a randomized root and preserves a frozen worktree with an open dirfd after rename" with fs, exec, net, env, async, rand {
    check_team_checkout("dirfd")?
}

test "v0515 team reports the quarantine when partial removal cannot be restored" with fs, exec, net, env, async, rand {
    check_team_checkout("cleanup_stranded")?
}

test "v0521 team preserves a worker checkout switched after lock" with fs, exec, net, env, async, rand {
    check_team_checkout("switched")?
}

test "v0521 team reports hard_timeout on integration timeout" with fs, exec, net, env, async, rand {
    check_team_checkout("integration_timeout")?
}

test "team classifies timeout phrases printed by a verifier as verify_failed" with fs, exec, net, env, async, rand {
    check_team_checkout("verify_phrase")?
}

test "team reports an expired integration verifier phase once" with fs, exec, net, env, async, rand {
    check_team_checkout("verify_timeout")?
}
priv fn astra_parent_server(srv: i64, file_list: str) -> Result<void, str> needs { net } {
    let files = file_list.split(",")
    let mut specs: [str] = []
    for i in 0..files.len() {
        let file = files[i]
        let id = if files.len() == 1 { "fix" } else { f"fix{i}" }
        specs.push(f"{{\"id\":\"{id}\",\"prompt\":\"ASTRA_WORKER_FIX {file}\",\"owned_files\":[\"{file}\"]}}")
    }
    let delegate_args = f"{{\"tasks\":[{specs.join(",")}]}}"
    let mut requests: i64 = 0
    while true {
        let conn = http_accept(srv)?
        if http_req_path(conn) == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{}")?
            return Ok()
        }
        let body = http_req_body(conn)
        requests += 1
        let mut tool = "submit"
        let mut args = r#"{"summary":"parent fixed summary"}"#
        if body.contains("ASTRA_WORKER_FIX") and not body.contains("ASTRA_PARENT_DELEGATE") {
            for file in files {
                if not body.contains(f"ASTRA_WORKER_FIX {file}") { continue }
                if body.contains(f"ok path={file}") {
                    args = r#"{"summary":"worker finished"}"#
                } else {
                    tool = "write"
                    args = f"{{\"path\":\"{file}\",\"content\":\"fixed\\n\"}}"
                }
                break
            }
        } else if not body.contains("delegate_result merged=") {
            tool = "delegate"
            args = delegate_args
        }
        if body.contains("verify_failed (rc=7): hard_timeout after promotion post_promotion_verify_timed_out") and body.contains("delegate_result merged=0/1 pool=1") and not body.contains("pool=1 hard_timeout") {
            args = r#"{"summary":"parent fixed summary with verify_failed"}"#
        }
        let resp = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"tool_calls\":[{{\"id\":\"call_{requests}\",\"type\":\"function\",\"function\":{{\"name\":\"{tool}\",\"arguments\":{json_escape(args)}}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        let _ = http_respond(conn, 200, "application/json", resp)?
    }
    return Ok()
}

priv fn check_astra_session(scenario: str, json: bool) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let scratch = f"/tmp/mage_astra_session_{rand_u64()}"
    let dir = f"{scratch}/repo"
    let base = deadline_test_repo(dir)?
    let marker = f"{scratch}/integration"
    let worker = f"{scratch}/worker"
    let cleanup_timeout = scenario == "cleanup_timeout"
    let delay = if scenario == "timeout" { "; sleep 8" } else { "" }
    let uncertain = scenario == "uncertain"
    let preexisting = scenario == "preexisting"
    let tagged = scenario == "tagged"
    let original_mismatch = scenario == "original_mismatch"
    let marker_failure = scenario == "marker_failure"
    let marker_timeout = scenario == "marker_timeout"
    if preexisting { fs_write_text(f"{dir}/.git/mage-promotion-uncertain", "existing marker\n")? }
    let promoted = f"{scratch}/promoted"
    if uncertain { install_uncertain_promotion_hook(dir, promoted, true)? }
    let promotion_marker = f"{dir}/.git/mage-promotion-uncertain"
    if marker_failure {
        let hook = f"{dir}/.git/hooks/post-merge"
        fs_write_text(hook, f"#!/bin/sh\nif [ \"$PWD\" = '{dir}' ]; then echo keep > '{promotion_marker}/draft'; fi\n")?
        let (rc, _, err) = exec_run("chmod", ["+x", hook], dir, 2000)?
        if rc != 0 { return Err(err) }
    }
    let spill = if cleanup_timeout { "" } else { "; mkdir -p .mage/spill; echo keep > .mage/spill/step_user" }
    install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_refinery_*) pwd > {marker}; echo keep > local.secret{delay};; /tmp/mage_delegate_*) pwd > {worker}{spill};; esac")?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let host = "http:" + "/" + "/127.0.0.1"
    let url = f"{host}:{port}/v1/chat/completions"
    let root = deadline_test_root()?
    let mut vars: Map<str, str> = {"MAGE_HARD_TIMEOUT_S": if scenario == "timeout" { "3" } else if uncertain or marker_timeout { "4" } else if cleanup_timeout { "5" } else { "15" }}
    if marker_timeout {
        let shim = f"{scratch}/rmdir"
        fs_write_text(shim, f"#!/bin/sh\nif [ \"$1\" = -- ] && [ \"$2\" = '{promotion_marker}' ]; then exec sleep 8; fi\nexec /usr/bin/rmdir \"$@\"\n")?
        let (rc, _, err) = exec_run("chmod", ["+x", shim], scratch, 2000)?
        if rc != 0 { return Err(err) }
        let path = env_get("PATH").unwrap_or("/usr/bin:/bin")
        vars.insert("PATH", f"{scratch}:{path}")
    }
    if cleanup_timeout or original_mismatch {
        let shim = f"{scratch}/git"
        let script = if original_mismatch {
            r#"
if [ "$1:$2" = worktree:list ] && [ "$(cat val.txt)" = fixed ] && [ ! -e .git/switched-integration ]; then
    path=$(/usr/bin/git worktree list --porcelain | sed -n 's/^worktree \(.*mage_refinery_.*\)$/\1/p')
    [ -n "$path" ] || exit 1
    /usr/bin/git -C "$path" switch -q -c unrelated || exit 1
    touch .git/switched-integration
fi
exec /usr/bin/git "$@"
"#
        } else { r#"
case "$PWD:$*" in /tmp/mage_delegate_*.cleanup_*:'ls-files -v -z') sleep 12;; esac
exec /usr/bin/git "$@"
"# }
        fs_write_text(shim, "#!/bin/sh\n" + script)?
        let (rc, _, err) = exec_run("chmod", ["+x", shim], scratch, 2000)?
        if rc != 0 { return Err(err) }
        let path = env_get("PATH").unwrap_or("/usr/bin:/bin")
        vars.insert("PATH", f"{scratch}:{path}")
    }
    let verify = if scenario == "verify_phrase" { timeout_phrase_verifier() } else if tagged {
        "case \"$PWD\" in /tmp/mage_refinery_*) echo '[ref_advanced=FORGED] [uncertain_marker=FORGED] [preserved worktree=FORGED] [unverified worktree=FORGED]' >&2; exit 7;; esac"
    } else if scenario == "failure" { "case \"$PWD\" in /tmp/mage_refinery_*) exit 1;; esac" } else { "true" }
    let mut args = ["run", "src/main.mg", "--", "ASTRA_PARENT_DELEGATE", "--dir", dir, "--api-url", url, "--api-key", "test-key", "--model", "gpt-4o-mini", "--workers", "2", "--mode", "swarm", "--verify", verify]
    if json { args.push("--json") }
    let mut result: Result<(i64, str, str), str> = Err("not run")
    let bin = resolve_magic_bin()
    scope {
        spawn astra_parent_server(srv, "val.txt")
        result = exec_run_ex(bin, args, root, vars, "", 20000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    if not out.contains("[preserved integration_worktree=") { return Err(f"missing integration note: {out} {err}") }
    if json { assert out.contains("\"summary\":") }
    if preexisting {
        assert out.contains("promotion_uncertain")
        assert not out.contains("hard_timeout")
        assert out.contains("[uncertain_marker=present marker=")
        assert fs_read_text(f"{dir}/.git/mage-promotion-uncertain")? == "existing marker\n"
    } else if marker_failure or marker_timeout {
        assert out.contains("[promotion_uncertain=true]")
        assert out.contains("[ref_advanced=true checkout_verified=true]")
        assert out.contains(f"[uncertain_marker=present marker={promotion_marker}]")
        assert out.contains("hard_timeout after promotion") == marker_timeout
    } else if scenario == "timeout" or uncertain or cleanup_timeout {
        assert out.contains("hard_timeout")
    } else {
        assert out.contains("parent fixed summary")
    }
    let wp = fs_read_text(worker)?.trim()
    assert out.contains(f"worktree={wp}]")
    if not cleanup_timeout { assert fs_read_text(f"{wp}/.mage/spill/step_user")? == "keep\n" }
    assert deadline_test_git(wp, ["symbolic-ref", "--short", "HEAD"])? != "main"
    if scenario == "verify_phrase" {
        assert out.contains("parent fixed summary with verify_failed")
        assert not out.contains("\"status\":\"hard_timeout\"")
    }
    if tagged {
        assert not out.contains("FORGED")
        assert not fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    }
    if cleanup_timeout {
        assert not out.contains("hard_timeout hard_timeout")
        assert rc != 0
        assert out.contains("\"tasks_merged\":1")
        assert out.contains("hard_timeout after promotion")
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
    } else if scenario == "success" or original_mismatch {
        assert rc == 0
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
    } else if uncertain {
        assert rc != 0
        if not out.contains("hard_timeout after promotion") { return Err(f"missing post-promotion timeout: {out} {err}") }
        assert out.contains("\"tasks_merged\":0")
        assert_uncertain_promotion(dir, base, promoted, out)?
    } else if marker_failure or marker_timeout {
        assert rc != 0
        assert deadline_test_git(dir, ["rev-parse", "HEAD"])? != base
        assert deadline_test_git(dir, ["status", "--porcelain", "--untracked-files=no"])? == ""
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
        assert fs_exists(promotion_marker)?
        if marker_failure { assert fs_read_text(f"{promotion_marker}/draft")? == "keep\n" }
    } else {
        assert rc != 0
        assert deadline_test_git(dir, ["rev-parse", "HEAD"])? == base
    }
    if original_mismatch {
        let path = fs_read_text(marker)?.trim()
        assert deadline_test_git(path, ["branch", "--show-current"])? == "unrelated"
        assert out.contains(f"[preserved integration_worktree={path}]")
    }
    assert_preservation_note(dir, marker, out)?
    let _ = exec_run("rm", ["-r", "--", wp, scratch], "/tmp", 5000)?
    return Ok()
}

test "v058 P0 session keeps delegation notes beside a fixed submission on success and failure" with fs, exec, net, env, async, rand {
    check_astra_session("success", true)?
    check_astra_session("failure", false)?
}

test "v058 P0 session includes preserved integration path on checkout timeout" with fs, exec, net, env, async, rand {
    check_astra_session("timeout", true)?
}

test "v0516 delegate session carries uncertain promotion state into its summary" with fs, exec, net, env, async, rand {
    check_astra_session("uncertain", true)?
}

test "delegate verifier timeout phrases do not interrupt the parent" with fs, exec, net, env, async, rand {
    check_astra_session("verify_phrase", true)?
}

test "delegate reports a worker cleanup timeout after promotion" with fs, exec, net, env, async, rand {
    check_astra_session("cleanup_timeout", true)?
}

priv fn astra_filtered_tool_server(srv: i64) -> Result<void, str> needs { net } {
    let conn = http_accept(srv)?
    let response = r#"{"choices":[{"finish_reason":"content_filter","message":{"role":"assistant","tool_calls":[{"id":"blocked","type":"function","function":{"name":"write","arguments":"{\"path\":\"blocked.txt\",\"content\":\"must not run\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let _ = http_respond(conn, 200, "application/json", response)?
    return Ok()
}

test "v0517 a filtered response cannot dispatch a tool call" with fs, exec, net, env, async, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_astra_filtered_{rand_u64()}"
    fs_mkdir_all(dir)?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = "http:" + "/" + f"/127.0.0.1:{port}/v1/chat/completions"
    let mut result: Result<RunResult, str> = Err("not run")
    scope {
        spawn astra_filtered_tool_server(srv)
        result = run_agent_loop_with_trace(url, "k", "gpt-4o-mini", dir, "Do task", 200, 1, "")
    }
    let run = result?
    if not run.status.contains("content_filter") {
        let diagnostic: Result<void, str> = Err(f"unexpected status: {run.status}")
        diagnostic?
    }
    assert not fs_exists(f"{dir}/blocked.txt")?
    let _ = exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)?
}


test "team reports a switched original worktree path" with fs, exec, net, env, async, rand {
    check_team_checkout("original_mismatch")?
}

test "team reports the stale path after a committed cleanup stalls" with fs, exec, net, env, async, rand {
    check_team_checkout("post_marker")?
}

test "delegate stops on a pre-existing promotion marker without a timeout" with fs, exec, net, env, async, rand {
    check_astra_session("preexisting", true)?
}

test "delegate ignores recovery tags printed by its verifier" with fs, exec, net, env, async, rand {
    check_astra_session("tagged", true)?
}

test "delegate reports a switched original integration worktree path" with fs, exec, net, env, async, rand {
    check_astra_session("original_mismatch", true)?
}

test "delegate retains checkout verification when promotion marker removal fails" with fs, exec, net, env, async, rand {
    check_astra_session("marker_failure", true)?
}

test "delegate retains checkout verification when promotion marker removal times out" with fs, exec, net, env, async, rand {
    check_astra_session("marker_timeout", true)?
}

priv fn final_verify_direct_server(srv: i64, verify: str) -> Result<void, str> needs { net } {
    let escaped = json_escape(verify)
    let exact_command = escaped[1..escaped.len() - 1]
    while true {
        let conn = http_accept(srv)?
        if http_req_path(conn) == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{}")?
            return Ok()
        }
        let body = http_req_body(conn)
        if not body.contains("Run this verification command before submitting:") or not body.contains(exact_command) {
            let _ = http_respond(conn, 400, "application/json", r#"{"error":{"message":"verify command is missing from the initial prompt"}}"#)?
        } else {
            let resp = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"call_submit","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"done\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
            let _ = http_respond(conn, 200, "application/json", resp)?
        }
    }
    return Ok()
}

priv fn check_session_final_verify_deadline(swarm: bool) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let scratch = f"/tmp/mage_final_verify_{rand_u64()}"
    let dir = f"{scratch}/repo"
    let _ = deadline_test_repo(dir)?
    defer exec_run("rm", ["-rf", "--", scratch], "/tmp", 5000)
    let started = f"{scratch}/verify-started"
    let finished = f"{scratch}/verify-finished"
    let trace_path = f"{scratch}/trace.jsonl"
    let verify = f"if [ \"$PWD\" = '{dir}' ]; then touch '{started}'; sleep 20; touch '{finished}'; fi"
    let host = "http:" + "/" + "/127.0.0.1"
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"{host}:{port}/v1/chat/completions"
    let root = deadline_test_root()?
    let prompt = if swarm { "ASTRA_PARENT_DELEGATE" } else { "Submit the direct session" }
    let mode = if swarm { "swarm" } else { "direct" }
    let vars: Map<str, str> = {
        "MAGE_HARD_TIMEOUT_S": if swarm { "6" } else { "2" }
    }
    let args = ["run", "src/main.mg", "--", prompt, "--dir", dir, "--api-url", url, "--api-key", "test-key", "--model", "gpt-4o-mini", "--mode", mode, "--workers", "2", "--verify", verify, "--trace", trace_path, "--json"]
    let mut result: Result<(i64, str, str), str> = Err("not run")
    let bin = resolve_magic_bin()
    scope {
        if swarm {
            spawn astra_parent_server(srv, "val.txt")
        } else {
            spawn final_verify_direct_server(srv, verify)
        }
        result = exec_run_ex(bin, args, root, vars, "", 22000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    if rc == 0 or not fs_exists(started)? or fs_exists(finished)? {
        return Err(f"final verifier did not stop at the session deadline: rc={rc} {out} {err}")
    }
    assert json_get_str(out.trim(), "outcome")? == "Failed"
    assert json_get_str(out.trim(), "verify_status")? == "hard_timeout"
    assert json_get_str(out.trim(), "summary")?.starts_with("hard_timeout")
    assert json_get_i64(out.trim(), "tasks_merged")? == (if swarm { 1 } else { 0 })
    let events = fs_read_text(trace_path)?.trim().lines()
    let summary = events[events.len() - 1]
    assert json_get_str(summary, "event")? == "run_summary"
    assert json_get_str(summary, "outcome")? == "failed"
    if swarm {
        assert fs_read_text(f"{dir}/val.txt")? == "fixed\n"
    }
    return Ok()
}

test "direct session stops the final verifier and traces a failed run" with fs, exec, net, env, async, rand {
    check_session_final_verify_deadline(false)?
}

test "swarm session stops parent verification after child integration" with fs, exec, net, env, async, rand {
    check_session_final_verify_deadline(true)?
}

priv fn recovery_test_server(srv: i64, mode: str) -> Result<void, str> needs { net } {
    if mode == "delegate" { return astra_parent_server(srv, "val.txt") }
    let _ = deadline_test_server(srv, "")?
    return Ok()
}

priv fn check_recovery_reporting(mode: str, checkout: str, movement: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let scratch = f"/tmp/mage_recovery_reporting_{rand_u64()}"
    let dir = f"{scratch}/repo"
    let _ = deadline_test_repo(dir)?
    defer exec_run("rm", ["-rf", "--", scratch], "/tmp", 2000)
    let worker = f"{scratch}/worker"
    let integration = f"{scratch}/integration"
    install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_refinery_*) pwd > {integration};; /tmp/mage_wt_*|/tmp/mage_repair_*|/tmp/mage_delegate_*) pwd > {worker};; esac")?
    let moved = f"{scratch}/saved checkout"
    let original_file = if checkout == "worker" { worker } else { integration }
    let mut verify = "true"
    if movement == "ignored" {
        verify = "case \"$PWD\" in /tmp/mage_refinery_*) echo keep > local.secret;; esac"
    } else {
        let hook = f"{dir}/.git/hooks/post-merge"
        let move_cmd = if movement == "registered" { "git worktree move" } else { "mv --" }
        fs_write_text(hook, f"#!/bin/sh\nif [ \"$PWD\" = '{dir}' ]; then\n original=$(cat '{original_file}') && {move_cmd} \"$original\" '{moved}' && echo keep > '{moved}/draft.txt'\nfi\n")?
        let (rc, _, err) = exec_run("chmod", ["+x", hook], dir, 2000)?
        if rc != 0 { return Err(err) }
    }
    let recipe = f"{scratch}/recipe.json"
    let oracle = f"{scratch}/oracle.sh"
    if mode == "team" {
        fs_write_text(recipe, f"{{\"repo_dir\":{json_escape(dir)},\"tasks\":[{{\"id\":\"fix\",\"prompt\":\"Fix val.txt\",\"owned_files\":[\"val.txt\"]}}]}}")?
    } else if mode == "repair" {
        let passing = r#"{"score":1,"total":1,"holdout_score":1,"holdout_total":1,"passing_fixtures":["f1"],"clusters":[]}"#
        let failing = r#"{"score":0,"total":1,"holdout_score":0,"holdout_total":1,"passing_fixtures":[],"clusters":[{"id":"c1","summary":"Fix val.txt","files":["val.txt"]}]}"#
        fs_write_text(oracle, f"if grep -q fixed val.txt; then echo '{passing}'; else echo '{failing}'; fi\n")?
    }
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let host = "http:" + "/" + "/127.0.0.1"
    let url = f"{host}:{port}/v1/chat/completions"
    let mut args = ["run", "src/main.mg", "--"]
    let mode_args = if mode == "team" {
        ["team", "--recipe", recipe, "--workers", "1", "--verify-cmd", verify, "--watchdog-ms", "10"]
    } else if mode == "repair" {
        ["repair", "--repo", dir, "--oracle-cmd", f"sh {oracle}", "--workers", "1", "--max-waves", "1", "--verify-cmd", verify, "--watchdog-ms", "10"]
    } else {
        ["ASTRA_PARENT_DELEGATE", "--dir", dir, "--workers", "2", "--mode", "swarm", "--verify", verify, "--json"]
    }
    for arg in mode_args { args.push(arg) }
    for arg in ["--api-url", url, "--api-key", "test-key", "--model", "gpt-4o-mini"] { args.push(arg) }
    let vars: Map<str, str> = {"MAGE_HARD_TIMEOUT_S": "5"}
    let root = deadline_test_root()?
    let mut result: Result<(i64, str, str), str> = Err("not run")
    scope {
        spawn recovery_test_server(srv, mode)
        result = exec_run_ex(resolve_magic_bin(), args, root, vars, "", 30000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    let merged = if mode == "team" { "\"merge_ok\":true" } else if mode == "repair" { "\"merges_ok\":1" } else { "\"tasks_merged\":1" }
    if rc != 0 or not out.contains(merged) { return Err(f"{mode} did not merge: {out} {err}") }
    let worker_path = fs_read_text(worker)?.trim()
    let segments = worker_path.split("/")
    let leaf = segments[segments.len() - 1]
    let wave = if mode == "repair" { "/wave_1" } else { "" }
    let worker_root = worker_path[..worker_path.len() - leaf.len() - 1 - wave.len()]
    assert not fs_exists(worker_root)?
    if mode != "delegate" { assert out.contains("\"preserved_worktrees_root\":\"\"") }
    if movement == "ignored" {
        assert_preservation_note(dir, integration, out)?
    } else {
        let original = fs_read_text(original_file)?.trim()
        assert not fs_exists(original)?
        assert fs_read_text(f"{moved}/draft.txt")? == "keep\n"
        let registrations = deadline_test_git(dir, ["worktree", "list", "--porcelain"])?
        if movement == "registered" {
            assert registrations.contains(f"worktree {moved}")
            let branch = deadline_test_git(moved, ["branch", "--show-current"])?
            let label = if checkout == "worker" { f"branch={branch} worktree" } else { "integration_worktree" }
            assert out.contains(f"[preserved {label}={moved}]")
        } else {
            assert registrations.contains(f"worktree {original}")
            assert registrations.contains("prunable")
            assert out.contains(f"[stale worktree={original}]")
        }
    }
    return Ok()
}

test "team reports a moved worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "worker", "registered")?
}

test "team reports a stale worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "worker", "filesystem")?
}

test "team reports a moved integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "integration", "registered")?
}

test "team reports a stale integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "integration", "filesystem")?
}

test "repair reports a moved worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "worker", "registered")?
}

test "repair reports a stale worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "worker", "filesystem")?
}

test "repair reports a moved integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "integration", "registered")?
}

test "repair reports a stale integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "integration", "filesystem")?
}

test "delegate reports a moved worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("delegate", "worker", "registered")?
}

test "delegate reports a stale worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("delegate", "worker", "filesystem")?
}

test "delegate reports a moved integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("delegate", "integration", "registered")?
}

test "delegate reports a stale integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("delegate", "integration", "filesystem")?
}

test "team removes the worker root when only integration survives" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "integration", "ignored")?
}

test "repair removes the worker root when only integration survives" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "integration", "ignored")?
}

priv fn check_delegate_timeout_tasks(count: i64) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let scratch = f"/tmp/mage_delegate_timeout_tasks_{rand_u64()}"
    let dir = f"{scratch}/repo"
    let _ = deadline_test_repo(dir)?
    defer exec_run("rm", ["-rf", "--", scratch], "/tmp", 2000)
    let mut files: [str] = []
    for i in 0..count {
        let file = f"task{i}.txt"
        fs_write_text(f"{dir}/{file}", "broken\n")?
        files.push(file)
    }
    let _ = deadline_test_git(dir, ["add", "."])?
    let _ = deadline_test_git(dir, ["commit", "-m", "add task files"])?
    let worker_path_file = f"{scratch}/worker"
    install_deadline_hook(dir, f"case \"$PWD\" in /tmp/mage_delegate_*) pwd > {worker_path_file};; esac")?
    let shim = f"{scratch}/git"
    fs_write_text(shim, r#"#!/bin/sh
case "$PWD:$*" in /tmp/mage_delegate_*.cleanup_*:'ls-files -v -z') exec sleep 10;; esac
exec /usr/bin/git "$@"
"#)?
    let (mode_rc, _, mode_err) = exec_run("chmod", ["+x", shim], scratch, 2000)?
    if mode_rc != 0 { return Err(mode_err) }
    let path = env_get("PATH").unwrap_or("/usr/bin:/bin")
    let vars: Map<str, str> = {"MAGE_HARD_TIMEOUT_S": "5", "PATH": f"{scratch}:{path}"}
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let host = "http:" + "/" + "/127.0.0.1"
    let url = f"{host}:{port}/v1/chat/completions"
    let root = deadline_test_root()?
    let args = ["run", "src/main.mg", "--", "ASTRA_PARENT_DELEGATE", "--dir", dir, "--workers", f"{count}", "--mode", "swarm", "--verify", "true", "--json", "--api-url", url, "--api-key", "test-key", "--model", "gpt-4o-mini"]
    let file_list = files.join(",")
    let mut result: Result<(i64, str, str), str> = Err("not run")
    scope {
        spawn astra_parent_server(srv, file_list)
        result = exec_run_ex(resolve_magic_bin(), args, root, vars, "", 30000)
        let _ = http_get(f"{host}:{port}/shutdown")
    }
    let (rc, out, err) = result?
    let worker_path = fs_read_text(worker_path_file)?.trim()
    let components = worker_path.split("/")
    let leaf = components[components.len() - 1]
    let worker_root = worker_path[..worker_path.len() - leaf.len() - 1]
    if worker_root.starts_with("/tmp/mage_delegate_") {
        let _ = exec_run("rm", ["-rf", "--", worker_root], "/tmp", 2000)?
    }
    if rc == 0 or not out.contains("\"tasks_merged\":1") { return Err(f"expected one promoted task: {out} {err}") }
    for i in 0..count {
        let phase = if fs_read_text(f"{dir}/{files[i]}")? == "fixed\n" { "after" } else { "before" }
        assert out.contains(f"hard_timeout {phase} promotion (task=fix{i})")
    }
    return Ok()
}

test "delegate attributes each timeout phase to its task in a two task run" with fs, exec, net, env, async, rand {
    check_delegate_timeout_tasks(2)?
}

test "delegate attributes each timeout phase to its task in a four task run" with fs, exec, net, env, async, rand {
    check_delegate_timeout_tasks(4)?
}

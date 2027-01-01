import ../src/budget
import ../src/coordinator
import ../src/loop_guard
import ../src/main
import ../src/oracle
import ../src/provider
import ../src/review
import ../src/tools
import ../src/trace
import ../src/wal
import ../src/watchdog
import ./support/worker

test "WAL trajectory and handoff checkpoint round-trip" with fs, rand {
    let dir = f"/tmp/mage_test_wal_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    let cp_path = f"{dir}/checkpoint.json"

    let e1 = TrajectoryEntry(
        step: 1,
        event: "tool_call:read",
        cache_read_tokens: 0,
        cache_write_tokens: 820,
        input_tokens: 900,
        output_tokens: 70,
        cost_cents: 1,
        latency_ms: 42
    )
    let e2 = TrajectoryEntry(
        step: 2,
        event: "tool_call:edit",
        cache_read_tokens: 820,
        cache_write_tokens: 0,
        input_tokens: 150,
        output_tokens: 85,
        cost_cents: 1,
        latency_ms: 38
    )
    wal_append(wal_path, e1)?
    wal_append(wal_path, e2)?

    let loaded = wal_read_all(wal_path)?
    assert loaded.len() == 2
    assert loaded[0].step == 1
    assert loaded[0].cache_write_tokens == 820
    assert loaded[1].step == 2
    assert loaded[1].cache_read_tokens == 820
    assert loaded[1].event == "tool_call:edit"

    let cp = HandoffCheckpoint(
        task: "fix bug \"A\"",
        workdir: dir,
        turns_used: 2,
        spent_cents: 2,
        completed: ["step_1:read", "step_2:edit"],
        failed_attempts: ["step_2:stale_revision"],
        next_action: "run tests"
    )
    save_checkpoint(cp_path, cp)?
    let cp2 = load_checkpoint(cp_path)?
    assert cp2.task == "fix bug \"A\""
    assert cp2.turns_used == 2
    assert cp2.spent_cents == 2
    assert cp2.completed.len() == 2
    assert cp2.completed[1] == "step_2:edit"
    assert cp2.failed_attempts.len() == 1
    assert cp2.next_action == "run tests"
}

test "max_turns checkpoint salvage eligibility, worktree restoration, and wrap-up nudge timing" with fs, exec, fake_clock(1000), rand {
    assert should_salvage_max_turns_checkpoint("max_turns", 2, "abc123", 255, true)
    assert should_salvage_max_turns_checkpoint("max_turns", 1, "abc123", 0, true)
    assert not should_salvage_max_turns_checkpoint("max_turns", 2, "abc123", 255, false)
    assert not should_salvage_max_turns_checkpoint("submitted", 2, "abc123", 255, true)
    assert not should_salvage_max_turns_checkpoint("doom_loop_escalated", 2, "abc123", 255, true)
    assert not should_salvage_max_turns_checkpoint("max_turns", 0, "abc123", 255, true)
    assert not should_salvage_max_turns_checkpoint("max_turns", 2, "", 255, true)
    assert not should_salvage_max_turns_checkpoint("max_turns", 2, "abc123", -1, true)

    assert wrap_up_nudge_remaining(24, 28, 1, false) == 0
    assert wrap_up_nudge_remaining(25, 28, 0, false) == 0
    assert wrap_up_nudge_remaining(25, 28, 1, false) == 3
    assert wrap_up_nudge_remaining(26, 28, 1, true) == 0
    assert wrap_up_nudge_remaining(3, 6, 1, false) == 0
    assert wrap_up_nudge_remaining(4, 6, 1, false) == 2
    assert wrap_up_nudge_remaining(6, 6, 1, false) == 0
    assert format_wrap_up_nudge(3) == "[mage] Only 3 turns remaining. Stop exploring unrelated files, run your final verification check/test, and call submit now if your assigned fix is ready."

    let dir = f"/tmp/mage_test_salvage_{rand_u64()}"
    fs_mkdir_all(f"{dir}/src")?
    fs_mkdir_all(f"{dir}/.mage")?
    fs_write_text(f"{dir}/src/a.mg", "fn f() -> i64 {\n    return 1\n}\n")?
    let env_map: Map<str, str> = {}
    let _ = exec_run_ex("git", ["init"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["config", "user.name", "test"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["config", "user.email", "test@local"], dir, env_map, "", 5000)?
    let _ = exec_run_ex("git", ["add", "src/a.mg"], dir, env_map, "", 10000)?
    let _ = exec_run_ex("git", ["commit", "-m", "base"], dir, env_map, "", 10000)?
    let (_, sha_out, _) = exec_run_ex("git", ["rev-parse", "HEAD"], dir, env_map, "", 10000)?
    let base_sha = sha_out.trim()

    fs_write_text(f"{dir}/src/a.mg", "fn f() -> i64 {\n    return 2\n}\n")?
    let best_sha = create_best_checkpoint_snapshot(dir, "w1_fix", 5, 1, 255, true, true)
    assert best_sha != ""

    fs_write_text(f"{dir}/src/a.mg", "fn f() -> i64 {\n    return 999\n}\n")?
    fs_write_text(f"{dir}/src/junk.mg", "fn junk() -> i64 { return 0 }\n")?

    let trace_handle = trace_new_with_run_id(f"{dir}/.mage/trace.jsonl", "run_salvage", 1000)?
    let (sv_ready, sv_phase, sv_err) = salvage_best_checkpoint_in_worktree(
        dir,
        base_sha,
        best_sha,
        "w1_fix",
        "worker-1",
        ["src/a.mg"],
        false,
        trace_handle
    )
    assert sv_ready
    assert sv_phase == ""
    assert sv_err == ""
    assert fs_read_text(f"{dir}/src/a.mg")?.contains("return 2")
    assert not fs_exists(f"{dir}/src/junk.mg")?
    let (rl_rc, rl_out, _) = exec_run_ex("git", ["rev-list", "--count", f"{base_sha}..HEAD"], dir, env_map, "", 10000)?
    assert rl_rc == 0
    assert rl_out.trim() == "1"
}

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
git config user.name "Test User"
git config user.email "test@example.com"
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
git config user.name "Test User"
git config user.email "test@example.com"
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

priv fn respond(server: i64, script: str, counts: chan<i64>) needs { net, async } {
    let replies = script.lines()
    let mut n = 0
    while true {
        let conn = match http_accept(server) { Ok(c) => c, Err(_) => break }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            break
        }
        let body = if n < replies.len() { replies[n] } else { r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Unable to continue"}}],"usage":{"prompt_tokens":10,"completion_tokens":2}}"# }
        n += 1
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(counts, n)
}

struct Invocation {
    code: i64
    out: str
    err: str
    calls: i64
}

priv fn invoke(root: str, args: [str], replies: [str], mask: str, runner: str, seconds: str) -> Result<Invocation, str> needs { fs, exec, net, async, env } {
    let listener = http_listen("127.0.0.1:0")?
    defer http_close(listener)
    let port = http_local_port(listener)?
    let endpoint = "http:/" + f"/127.0.0.1:{port}"
    let counts: chan<i64> = chan(1)
    let mut argv = ["-i", f"HOME={root}", "PATH=/usr/local/bin:/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM=1", "PYTHONDONTWRITEBYTECODE=1", f"MAGIC_BIN={resolve_magic_bin()}", f"MAGE_HARD_TIMEOUT_S={seconds}", f"CASE_DIR={root}", "sh", "-ec", "umask " + mask + "\n" + runner, "fixture"]
    for arg in args { argv.push(arg) }
    for arg in ["--api-url", f"{endpoint}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1"] { argv.push(arg) }
    let mut proc: Result<(i64, str, str), str> = Err("process not started")
    scope {
        spawn respond(listener, str_join(replies, "\n"), counts)
        proc = exec_run_ex("env", argv, ".", {}, "", 35000)
        let _ = http_get(f"{endpoint}/stop")
    }
    let (rc, out, err) = proc?
    assert rc != 126 and rc != 127
    return Ok(Invocation(code: rc, out: out, err: err, calls: recv(counts)))
}

priv fn write_source(id: str, name: str, before: str, content: str) -> str {
    let rev = if before == "" { "" } else { file_rev(before) }
    return fixture_call(id, "write", f"{{\"path\":{json_escape(name)},\"expected_rev\":{json_escape(rev)},\"content\":{json_escape(content)}}}")
}

priv fn kill_at_barrier() -> str {
    return r#"
exec python3 - "$@" <<'ENDPY'
import os, pathlib, signal, subprocess, sys, time
root = pathlib.Path(os.environ['CASE_DIR'])
barrier = root / 'reached'
child = subprocess.Popen(['./mage', *sys.argv[1:]], start_new_session=True)
try:
    end = time.monotonic() + 12
    while time.monotonic() < end and child.poll() is None:
        if barrier.exists() and barrier.read_bytes().endswith(b'\n'):
            child.kill()
            if child.wait(timeout=5) == -signal.SIGKILL:
                sys.exit(137)
            break
        time.sleep(.01)
    sys.exit(98)
finally:
    (root / 'release').touch()
    if child.poll() is None:
        child.kill()
        child.wait(timeout=5)
ENDPY
"#
}

priv fn one_step(root: str, work: str, route: str, owned: [str], replies: [str], label: str, no_plan: bool) -> Result<Invocation, str> needs { fs, exec, net, env, async } {
    let dir = f"{root}/repo"
    let resume_route = if route == "direct" { "direct" } else { "team" }
    let extra = if no_plan { "\"allow_unverified\":true," } else { "" }
    let mut args = fixture_worker_args(root, dir, resume_route, owned, replies.len(), extra)?
    if route == "repair" {
        let recipe = f"{root}/recipe.json"
        let raw = fs_read_text(recipe)?
        fs_write_text(recipe, raw.replace("\"id\":\"patch\"", "\"id\":\"w1_patch\""))?
    }
    if resume_route == "team" {
        args.push("--resume-worktree")
        args.push(work)
    }
    if not no_plan {
        args.push("--verify-cmd")
        args.push("test -s old.txt")
    }
    args.push("--trace")
    args.push(f"{root}/{label}.jsonl")
    let mask = fixture_checked(work, "umask")?
    let r = invoke(root, args, replies, mask, r#"exec ./mage "$@""#, "20")?
    assert r.calls == replies.len()
    if label != "text" and label != "fix" {
        assert fs_read_text(f"{root}/{label}.jsonl")?.contains("\"tool\":\"submit\"")
    }
    return Ok(r)
}

priv fn check_file(work: str, name: str, expected: i64) -> Result<void, str> needs { fs, exec, env } {
    let (rc, out, err) = exec_run_ex(resolve_magic_bin(), ["check", name], work, {}, "", 10000)?
    assert rc == expected
    if expected == 1 {
        let detail = (out + err).to_lower()
        assert detail.contains("type") or detail.contains("expected") or detail.contains("mismatch")
    }
    return Ok()
}

priv fn interruption(route: str, fault: str, stop: str, recovery: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let root = f"/tmp/scenario_resume_{rand_u64()}"
    defer fixture_dispose(root)
    let good = "fn square(x: i64) -> i64 { return x * x }\n"
    let bad = "fn square(x: i64) -> i64 { return \"bad\" }\n"
    let seed = if fault == "edit" { f"printf '%s' '{good}' >utility.mg" } else { "" }
    let dir = fixture_init_fixture(root, seed)?
    let owned = ["utility.mg", "other.mg", "old.txt", "draft.txt"]
    let mut calls: [str] = []
    let inline = fault != "stale" and fault != "command" and fault != "valid"
    if fault == "stale" or fault == "command" or fault == "valid" {
        calls.push(fixture_call("draft", "write", r#"{"path":"draft.txt","content":"retained"}"#))
        if fault == "stale" {
            calls.push(fixture_call("stale", "edit", r#"{"path":"old.txt","expected_rev":"000000000000","old_text":"before","new_text":"after"}"#))
        }
        if fault == "command" {
            calls.push(fixture_run_call("failed", f"echo failed >{root}/failed && grep -qx after old.txt"))
        }
    } else if fault == "edit" {
        calls.push(fixture_call("e", "edit", f"{{\"path\":\"utility.mg\",\"expected_rev\":\"{file_rev(good)}\",\"old_text\":\"x * x\",\"new_text\":\"\\\"bad\\\"\"}}"))
    } else {
        calls.push(write_source("bad", "utility.mg", "", bad))
        if fault == "two" { calls.push(write_source("second", "other.mg", "", bad)) }
        if fault == "alias" { calls.push(fixture_run_call("rename", "mv utility.mg other.mg")) }
    }
    let wait = f"pwd >{root}/reached; i=0; while test ! -f {root}/release && test \"$i\" -lt 250; do sleep .04; i=$((i+1)); done"
    if stop != "turn" and stop != "checking" { calls.push(fixture_run_call("slow", wait)) }
    let no_plan = recovery == "no_plan"
    let extra = if no_plan { "\"allow_unverified\":true," } else { "" }
    let mut args = fixture_worker_args(root, dir, route, owned, 1, extra)?
    if not no_plan {
        args.push("--verify-cmd")
        args.push("test -s old.txt")
    }
    args.push("--trace")
    args.push(f"{root}/initial.jsonl")
    fixture_oracle_script(root, "test -e utility.mg", owned)?
    let mut replies: [str] = []
    if route == "swarm" { replies.push(fixture_delegated(owned)) }
    replies.push(fixture_batch(calls))
    if stop == "turn" and route == "swarm" {
        replies.push(r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Blocked on type error."}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#)
    }
    let mut runner = r#"exec ./mage "$@""#
    if stop == "kill" { runner = kill_at_barrier() }
    if stop == "checking" {
        fs_write_text(f"{root}/checker", "#!/bin/sh\n" + wait + "\nexit 1\n")?
        fs_chmod(f"{root}/checker", 448)?
        runner = f"export MAGIC_BIN={root}/checker\n" + kill_at_barrier()
    }
    let timeout = if stop == "timeout" { "2" } else { "20" }
    let mask = fixture_checked(dir, "umask")?
    let initial = invoke(root, args, replies, mask, runner, timeout)?
    assert initial.calls == replies.len()
    if stop == "kill" or stop == "checking" {
        assert initial.code == 137
    } else if stop == "timeout" {
        assert initial.code != 0 and (initial.out + initial.err).contains("hard_timeout")
    } else {
        assert initial.code != 0
        assert fs_read_text(f"{root}/initial.jsonl")?.contains("\"tool\":\"magic_check\"")
    }
    let mut work = dir
    if route != "direct" {
        fixture_unchanged(dir)?
        work = fixture_checked(dir, "git worktree list --porcelain | awk '/^worktree /{if (++n==2) print $2}'")?
        assert work != "" and work != dir
        assert fixture_checked(work, "git rev-parse --show-toplevel")? == work
        assert fixture_checked(work, "stat -c %a .")? == "700"
    }
    if stop != "turn" { assert fs_read_text(f"{root}/reached")?.trim() == work }
    if fault == "command" { assert fs_read_text(f"{root}/failed")? == "failed\n" }
    let target = if fault == "alias" { "other.mg" } else { "utility.mg" }
    if inline {
        assert fs_read_text(f"{work}/{target}")? == bad
        check_file(work, target, 1)?
    } else {
        assert fs_read_text(f"{work}/draft.txt")? == "retained"
        assert fs_read_text(f"{work}/old.txt")? == "before\n"
    }
    let unresolved = f"{work}/.mage/unresolved_checks.txt"
    let pending = f"{work}/.mage/pending_rejection.txt"
    let before_checks = fs_read_text(unresolved).unwrap_or("")
    let before_pending = fs_read_text(pending).unwrap_or("")
    if recovery == "unreadable" {
        let _ = fs_remove(unresolved)
        fs_mkdir_all(unresolved)?
        let mut blocked_args = fixture_worker_args(root, dir, "team", owned, 1, "")?
        blocked_args.push("--resume-worktree")
        blocked_args.push(work)
        blocked_args.push("--verify-cmd")
        blocked_args.push("test -s old.txt")
        blocked_args.push("--trace")
        blocked_args.push(f"{root}/refusal")
        let denied = invoke(root, blocked_args, [fixture_submit_reply()], "0022", r#"exec ./mage "$@""#, "20")?
        assert denied.code != 0 and denied.calls <= 1
        assert (denied.err + denied.out).trim() != ""
        fixture_unchanged(dir)?
        check_file(work, target, 1)?
        return Ok()
    }
    if recovery == "missing" or recovery == "empty" {
        let _ = fs_remove(unresolved)
        let _ = fs_remove(pending)
        if recovery == "empty" {
            fs_write_text(unresolved, "")?
            fs_write_text(pending, "")?
        }
    }
    if recovery == "text" or fault == "valid" {
        let blocked = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Blocked. Please help. Do not merge."}}],"usage":{"prompt_tokens":10,"completion_tokens":2}}"#
        let text_only = one_step(root, work, route, owned, [blocked], "text", no_plan)?
        assert text_only.code != 0
        if route != "direct" { fixture_unchanged(dir)? }
    }
    if fault == "valid" {
        let rejected = one_step(root, work, route, owned, [fixture_submit_reply()], "unfixed", no_plan)?
        assert rejected.code != 0
        fixture_unchanged(dir)?
        let repaired = fixture_batch([fixture_run_call("repair", "echo after >old.txt && grep -qx after old.txt")])
        let accepted = one_step(root, work, route, owned, [repaired, fixture_submit_reply()], "valid", no_plan)?
        assert accepted.code == 0
        assert fs_read_text(f"{dir}/draft.txt")? == "retained"
        return Ok()
    }
    if recovery != "fix_only" {
        let rejected = one_step(root, work, route, owned, [fixture_submit_reply()], "unfixed", no_plan)?
        assert rejected.code != 0
        if route != "direct" { fixture_unchanged(dir)? }
        assert fs_is_dir(work)
        if inline { check_file(work, target, 1)? }
    }
    if recovery == "journal" {
        if inline { assert before_checks.contains(target) }
        assert before_pending.trim() != ""
    }
    if (recovery == "missing" or recovery == "empty") and fault == "command" {
        assert before_pending.contains("run:")
        assert fs_read_text(pending)?.contains("recovery_required")
        let no_repair = one_step(root, work, route, owned, [fixture_batch([fixture_run_call("noop", "true")]), fixture_submit_reply()], "noop", no_plan)?
        assert no_repair.code != 0
        fixture_unchanged(dir)?
        assert fs_read_text(f"{work}/old.txt")? == "before\n"
    } else if recovery == "missing" or recovery == "empty" or recovery == "no_plan" {
        return Ok()
    }
    if recovery == "unrelated" {
        let unrelated = fixture_batch([fixture_call("w", "write", r#"{"path":"draft.txt","content":"unrelated"}"#)])
        let again = one_step(root, work, route, owned, [unrelated, fixture_submit_reply()], "unrelated", no_plan)?
        assert again.code != 0
        check_file(work, target, 1)?
        if route != "direct" { fixture_unchanged(dir)? }
    }
    if fault == "two" {
        let partial = fixture_batch([write_source("one", "other.mg", bad, good)])
        let again = one_step(root, work, route, owned, [partial, fixture_submit_reply()], "partial", no_plan)?
        assert again.code != 0
        fixture_unchanged(dir)?
        check_file(work, "other.mg", 0)?
        check_file(work, "utility.mg", 1)?
    }
    let mut fixes: [str] = []
    if inline {
        fixes.push(write_source("fix", target, bad, good))
    } else {
        fixes.push(write_source("fix", "old.txt", "before\n", "after\n"))
        if fault == "command" { fixes.push(fixture_run_call("retry", f"echo failed >{root}/failed && grep -qx after old.txt")) }
    }
    let fixed = one_step(root, work, route, owned, [fixture_batch(fixes)], "fix", no_plan)?
    assert fixed.code != 0
    if route != "direct" { fixture_unchanged(dir)? }
    if inline { check_file(work, target, 0)? }
    assert fs_read_text(pending)?.trim() != ""
    let done = one_step(root, work, route, owned, [fixture_submit_reply()], "accepted", no_plan)?
    assert done.code == 0
    if route != "direct" {
        assert fixture_checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
    } else {
        assert fixture_checked(dir, "git rev-parse HEAD")? == fixture_checked(dir, "git rev-parse base")?
    }
    if inline {
        assert fs_read_text(f"{dir}/{target}")? == good
        check_file(dir, target, 0)?
    } else {
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert fs_read_text(f"{dir}/draft.txt")? == "retained"
    }
    if fs_is_dir(work) {
        assert not fs_exists(pending)?
        assert not fs_exists(unresolved)?
    }
    return Ok()
}

test "team kill preserves a failed inline write across text and explicit resubmission" with fs, exec, env, net, async, rand {
    interruption("team", "write", "kill", "text")?
}

test "team kill records a failed command before starting the next tool" with fs, exec, env, net, async, rand {
    interruption("team", "command", "kill", "journal")?
}

test "team kill records a stale edit following a successful write" with fs, exec, env, net, async, rand {
    interruption("team", "stale", "kill", "journal")?
}

test "team timeout preserves a failed inline write across text and explicit resubmission" with fs, exec, env, net, async, rand {
    interruption("team", "write", "timeout", "text")?
}

test "team timeout records a failed command before starting the next tool" with fs, exec, env, net, async, rand {
    interruption("team", "command", "timeout", "journal")?
}

test "team timeout records a stale edit following a successful write" with fs, exec, env, net, async, rand {
    interruption("team", "stale", "timeout", "journal")?
}

test "team checking interruption after a mutation before the checker returns" with fs, exec, env, net, async, rand {
    interruption("team", "write", "checking", "normal")?
}

test "team kill persists failed checks before the later command returns" with fs, exec, env, net, async, rand {
    interruption("team", "write", "kill", "journal")?
}

test "team kill requires an explicit submit after a successful repair" with fs, exec, env, net, async, rand {
    interruption("team", "write", "kill", "fix_only")?
}

test "team kill cannot clear a failed edit with an unrelated write" with fs, exec, env, net, async, rand {
    interruption("team", "edit", "kill", "unrelated")?
}

test "team kill retains one failed path when a second is fixed" with fs, exec, env, net, async, rand {
    interruption("team", "two", "kill", "normal")?
}

test "team kill follows invalid source renamed before interruption" with fs, exec, env, net, async, rand {
    interruption("team", "alias", "kill", "normal")?
}

test "team kill requires submission but recovers a valid retained mutation" with fs, exec, env, net, async, rand {
    interruption("team", "valid", "kill", "normal")?
}

test "team turn rechecks retained source when the state files are empty" with fs, exec, env, net, async, rand {
    interruption("team", "write", "turn", "empty")?
}

test "team turn rechecks retained source when state is absent" with fs, exec, env, net, async, rand {
    interruption("team", "write", "turn", "missing")?
}

test "swarm kill preserves a failed inline write across text and explicit resubmission" with fs, exec, env, net, async, rand {
    interruption("swarm", "write", "kill", "text")?
}

test "swarm kill records a failed command before starting the next tool" with fs, exec, env, net, async, rand {
    interruption("swarm", "command", "kill", "journal")?
}

test "swarm kill records a stale edit following a successful write" with fs, exec, env, net, async, rand {
    interruption("swarm", "stale", "kill", "journal")?
}

test "swarm timeout preserves a failed inline write across text and explicit resubmission" with fs, exec, env, net, async, rand {
    interruption("swarm", "write", "timeout", "text")?
}

test "swarm timeout records a failed command before starting the next tool" with fs, exec, env, net, async, rand {
    interruption("swarm", "command", "timeout", "journal")?
}

test "swarm timeout records a stale edit following a successful write" with fs, exec, env, net, async, rand {
    interruption("swarm", "stale", "timeout", "journal")?
}

test "swarm checking interruption after a mutation before the checker returns" with fs, exec, env, net, async, rand {
    interruption("swarm", "write", "checking", "normal")?
}

test "swarm kill persists failed checks before the later command returns" with fs, exec, env, net, async, rand {
    interruption("swarm", "write", "kill", "journal")?
}

test "swarm kill requires an explicit submit after a successful repair" with fs, exec, env, net, async, rand {
    interruption("swarm", "write", "kill", "fix_only")?
}

test "swarm kill cannot clear a failed edit with an unrelated write" with fs, exec, env, net, async, rand {
    interruption("swarm", "edit", "kill", "unrelated")?
}

test "swarm kill retains one failed path when a second is fixed" with fs, exec, env, net, async, rand {
    interruption("swarm", "two", "kill", "normal")?
}

test "swarm kill follows invalid source renamed before interruption" with fs, exec, env, net, async, rand {
    interruption("swarm", "alias", "kill", "normal")?
}

test "swarm kill requires submission but recovers a valid retained mutation" with fs, exec, env, net, async, rand {
    interruption("swarm", "valid", "kill", "normal")?
}

test "swarm turn rechecks retained source when the state files are empty" with fs, exec, env, net, async, rand {
    interruption("swarm", "write", "turn", "empty")?
}

test "swarm turn rechecks retained source when state is absent" with fs, exec, env, net, async, rand {
    interruption("swarm", "write", "turn", "missing")?
}

test "direct kill preserves a failed inline write across text and explicit resubmission" with fs, exec, env, net, async, rand {
    interruption("direct", "write", "kill", "text")?
}

test "direct kill records a failed command before starting the next tool" with fs, exec, env, net, async, rand {
    interruption("direct", "command", "kill", "journal")?
}

test "direct kill records a stale edit following a successful write" with fs, exec, env, net, async, rand {
    interruption("direct", "stale", "kill", "journal")?
}

test "direct timeout preserves a failed inline write across text and explicit resubmission" with fs, exec, env, net, async, rand {
    interruption("direct", "write", "timeout", "text")?
}

test "direct timeout records a failed command before starting the next tool" with fs, exec, env, net, async, rand {
    interruption("direct", "command", "timeout", "journal")?
}

test "direct timeout records a stale edit following a successful write" with fs, exec, env, net, async, rand {
    interruption("direct", "stale", "timeout", "journal")?
}

test "direct checking interruption after a mutation before the checker returns" with fs, exec, env, net, async, rand {
    interruption("direct", "write", "checking", "normal")?
}

test "repair kill preserves a failed inline write across text and explicit resubmission" with fs, exec, env, net, async, rand {
    interruption("repair", "write", "kill", "text")?
}

test "repair kill records a failed command before starting the next tool" with fs, exec, env, net, async, rand {
    interruption("repair", "command", "kill", "journal")?
}

test "repair kill records a stale edit following a successful write" with fs, exec, env, net, async, rand {
    interruption("repair", "stale", "kill", "journal")?
}

test "repair timeout preserves a failed inline write across text and explicit resubmission" with fs, exec, env, net, async, rand {
    interruption("repair", "write", "timeout", "text")?
}

test "repair timeout records a failed command before starting the next tool" with fs, exec, env, net, async, rand {
    interruption("repair", "command", "timeout", "journal")?
}

test "repair timeout records a stale edit following a successful write" with fs, exec, env, net, async, rand {
    interruption("repair", "stale", "timeout", "journal")?
}

test "repair checking interruption after a mutation before the checker returns" with fs, exec, env, net, async, rand {
    interruption("repair", "write", "checking", "normal")?
}

test "team timeout in the next tool preserves a failed inline check without a project verifier" with fs, exec, env, net, async, rand {
    interruption("team", "write", "timeout", "no_plan")?
}

priv fn bad_resume(kind: str) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/scenario_invalid_resume_{rand_u64()}"
    defer fixture_dispose(root)
    let dir = fixture_init_fixture(root, "")?
    let mut path = f"{root}/missing"
    if kind == "base" { path = dir }
    if kind == "detached" {
        path = f"{root}/detached"
        let _ = fixture_checked(dir, f"git worktree add -q --detach {path} HEAD")?
    }
    if kind == "other" {
        path = fixture_init_fixture(f"{root}/second", "")?
    }
    if kind == "mismatch" {
        path = f"{root}/held"
        let _ = fixture_checked(dir, f"git worktree add -q -b held {path} HEAD")?
        fs_mkdir_all(f"{path}/.mage")?
        fs_write_text(f"{path}/.mage/worktree_owner.json", f"{{\"owner\":\"mage\",\"repo\":{json_escape(dir)},\"task_id\":\"another\",\"branch\":\"held\"}}")?
    }
    let mut args = fixture_worker_args(root, dir, "team", ["old.txt"], 2, "")?
    args.push("--resume-worktree")
    args.push(path)
    args.push("--verify-cmd")
    args.push("test -s old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let r = invoke(root, args, [fixture_batch([fixture_run_call("r", "echo after >old.txt")]), fixture_submit_reply()], "0022", r#"exec ./mage "$@""#, "15")?
    assert r.calls == 0 and r.code != 0
    fixture_unchanged(dir)?
    if kind != "missing" { fixture_unchanged(path)? }
    return Ok()
}

test "team resume refuses the target checkout itself before dispatch" with fs, exec, env, net, async, rand {
    bad_resume("base")?
}

test "team resume refuses a missing explicit worktree before dispatch" with fs, exec, env, net, async, rand {
    bad_resume("missing")?
}

test "team resume refuses another repository before dispatch" with fs, exec, env, net, async, rand {
    bad_resume("other")?
}

test "team resume refuses an explicitly different task owner before dispatch" with fs, exec, env, net, async, rand {
    bad_resume("mismatch")?
}

test "team resume refuses a detached worker before dispatch" with fs, exec, env, net, async, rand {
    bad_resume("detached")?
}

test "team rejects an unreadable check journal on resume" with fs, exec, env, net, async, rand {
    interruption("team", "write", "turn", "unreadable")?
}

test "swarm rejects an unreadable check journal on resume" with fs, exec, env, net, async, rand {
    interruption("swarm", "write", "turn", "unreadable")?
}

test "team requires repair when a killed worker loses its rejection journal" with fs, exec, env, net, async, rand {
    interruption("team", "command", "kill", "missing")?
}

test "team requires repair when a killed worker has an empty rejection journal" with fs, exec, env, net, async, rand {
    interruption("team", "command", "kill", "empty")?
}

priv fn entry_line(step: i64, event: str) -> str {
    let sb = StrBuf.new(128)
    sb.push("{\"step\":")
    sb.push_i64(step)
    sb.push(",\"event\":")
    sb.push(json_escape(event))
    sb.push(",\"cache_read_tokens\":0,\"cache_write_tokens\":0,\"input_tokens\":0,\"output_tokens\":0,\"cost_cents\":0,\"latency_ms\":0}")
    return sb.to_str()
}

priv fn tet_entry(step: i64, event: str) -> TrajectoryEntry {
    return TrajectoryEntry(
        step: step,
        event: event,
        cache_read_tokens: 0,
        cache_write_tokens: 0,
        input_tokens: 0,
        output_tokens: 0,
        cost_cents: 0,
        latency_ms: 0
    )
}

test "wal recovers truncated tail and appends on a clean newline boundary" with fs, rand {
    let dir = f"/tmp/wal_test_trunc_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    let _ = wal_append(wal_path, tet_entry(1, "tool_call:read"))?
    let _ = wal_append(wal_path, tet_entry(2, "tool_call:edit"))?

    let partial = "{\"step\":3,\"event\":\"tool_call:ver"
    let _ = fs_append_text(wal_path, partial)?

    let loaded = wal_read_all(wal_path)?
    assert loaded.len() == 2
    assert loaded[0].step == 1
    assert loaded[1].step == 2
    assert loaded[1].event == "tool_call:edit"

    let repaired = fs_read_text(wal_path)?
    assert not repaired.contains("tool_call:ver")
    assert repaired.ends_with("\n")
    let quarantined = fs_read_text(wal_path + ".quarantine")?
    assert quarantined.contains("\"step\":3")

    let _ = wal_append(wal_path, tet_entry(4, "tool_call:verify"))?
    let after = wal_read_all(wal_path)?
    assert after.len() == 3
    assert after[2].step == 4
    assert after[2].event == "tool_call:verify"

    let raw = fs_read_text(wal_path)?
    assert raw.contains("{\"step\":1,")
    assert raw.contains("{\"step\":4,")
    let mut good_lines: i64 = 0
    for line in raw.lines() {
        let t = line.trim()
        if t != "" {
            assert json_valid(t)
            good_lines += 1
        }
    }
    assert good_lines == 3
}

test "wal read keeps valid prefix when tail is truncated mid-line" with fs, rand {
    let dir = f"/tmp/wal_test_prefix_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    fs_mkdir_all(dir)?
    let body = entry_line(1, "run_started") + "\n" + entry_line(2, "tool_call:read") + "\n" + "{\"step\":3,\"event\":\"tool_ca"
    let _ = fs_write_text(wal_path, body)?

    let loaded = wal_read_all(wal_path)?
    assert loaded.len() == 2
    assert loaded[0].event == "run_started"
    assert loaded[1].event == "tool_call:read"

    let valid_bytes = wal_recover_valid_prefix(wal_path)?
    let repaired = fs_read_text(wal_path)?
    assert valid_bytes == repaired.len()
    assert repaired.ends_with("\n")
    let again = wal_read_all(wal_path)?
    assert again.len() == 2
}

test "wal appends newline before next entry when last valid line lacks one" with fs, rand {
    let dir = f"/tmp/wal_test_noeol_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    fs_mkdir_all(dir)?
    let _ = fs_write_text(wal_path, entry_line(1, "run_started"))?

    let loaded = wal_read_all(wal_path)?
    assert loaded.len() == 1

    let _ = wal_append(wal_path, tet_entry(2, "tool_call:edit"))?
    let after = wal_read_all(wal_path)?
    assert after.len() == 2
    assert after[0].event == "run_started"
    assert after[1].step == 2
}

test "wal still errors on interior corruption" with fs, rand {
    let dir = f"/tmp/wal_test_corrupt_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"
    fs_mkdir_all(dir)?
    let body = entry_line(1, "run_started") + "\n" + "{\"step\":2,\"event\":\"trunc" + "\n" + entry_line(3, "run_submitted") + "\n"
    let _ = fs_write_text(wal_path, body)?

    match wal_read_all(wal_path) {
        Ok(_) => assert false,
        Err(e) => assert e.contains("corrupt wal line")
    }

    let unchanged = fs_read_text(wal_path)?
    assert unchanged.len() == body.len()
    assert unchanged.contains("{\"step\":2,\"event\":\"trunc")

    match wal_recover_valid_prefix(wal_path) {
        Ok(_) => assert false,
        Err(e) => assert e.contains("corrupt wal line")
    }

    match wal_append(wal_path, tet_entry(4, "tool_call:verify")) {
        Ok(_) => assert false,
        Err(e) => assert e.contains("corrupt wal line")
    }
}

test "wal tool started and completed events replay for interrupted batches" with fs, rand {
    let dir = f"/tmp/wal_test_events_{rand_u64()}"
    let wal_path = f"{dir}/trajectory.jsonl"

    let _ = wal_append_tool_started(wal_path, "run-1", "call-a", "edit", "aaaa1111", 1)?
    let _ = wal_append_tool_started(wal_path, "run-1", "call-b", "verify", "bbbb2222", 2)?
    let _ = wal_append_tool_completed(wal_path, "run-1", "call-b", "verify", "bbbb2222", "ok", 2)?
    let _ = fs_append_text(wal_path, "{\"step\":3,\"event\":\"tool_compl")?

    let events = wal_read_events(wal_path)?
    assert events.len() == 3
    assert events[0].run_id == "run-1"
    assert events[0].tool_call_id == "call-a"
    assert events[0].phase == "started"
    assert events[0].rev_hash == "aaaa1111"
    assert events[0].status == "pending"
    assert events[1].tool == "verify"
    assert events[2].phase == "completed"
    assert events[2].status == "ok"
    assert events[2].rev_hash == "bbbb2222"

    let completed = wal_completed_tool_calls(events)
    assert completed.len() == 1
    assert completed[0] == "call-b"
    let pending = wal_pending_tool_calls(events)
    assert pending.len() == 1
    assert pending[0] == "call-a"

    let entries = wal_read_all(wal_path)?
    assert entries.len() == 3
    assert entries[0].event == "tool_started"
    assert entries[2].event == "tool_completed"

    let _ = wal_append_tool_completed(wal_path, "run-1", "call-a", "edit", "aaaa1111", "ok", 3)?
    let replay = wal_read_events(wal_path)?
    assert replay.len() == 4
    assert wal_long_pending_len(replay) == 0
}

priv fn wal_long_pending_len(events: [WalEvent]) -> i64 {
    return wal_pending_tool_calls(events).len()
}

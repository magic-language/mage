import ../src/main

priv fn checked(dir: str, script: str) -> Result<str, str> needs { exec } {
    let (code, out, err) = exec_run_ex("sh", ["-ec", script], dir, {}, "", 15000)?
    if code != 0 { return Err(f"fixture exit {code}: {script}\n{out}\n{err}") }
    return Ok(out.trim())
}

priv fn init_fixture(root: str, setup: str) -> Result<str, str> needs { fs, exec } {
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    fs_chmod(root, 448)?
    let _ = checked(dir, r#"
git init -qb main
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
git config core.filemode true
git config commit.gpgsign false
printf '.mage/\n__pycache__/\n' > .gitignore
echo before >old.txt
"# + setup + r#"
git add -A
git commit -qm base
git tag base
"#)?
    return Ok(dir)
}

priv fn dispose(root: str) needs { exec } {
    let _ = exec_run("sh", ["-c", r#"
if cd "$1/repo"; then
    git worktree list --porcelain | awk '/^worktree /{print substr($0,10)}' | while IFS= read -r w; do
        case "$w" in
            /tmp/mage_wt_*|/tmp/mage_delegate_*|/tmp/mage_repair_*|/tmp/mage_refinery_*)
                git worktree remove --force -- "$w" 2>/dev/null || continue
                parent=$(dirname -- "$w")
                case "$parent" in
                    /tmp/mage_wt_*|/tmp/mage_delegate_*|/tmp/mage_repair_*) rmdir -- "$parent" 2>/dev/null || true ;;
                esac
                case "$parent" in
                    /tmp/mage_repair_*) rmdir -- "$(dirname -- "$parent")" 2>/dev/null || true ;;
                esac
                ;;
        esac
    done
fi
cd /tmp && rm -rf -- "$1"
"#, "cleanup", root], "/tmp", 15000)
}

priv fn unchanged(dir: str) -> Result<void, str> needs { exec } {
    let _ = checked(dir, r#"
test "$(git rev-parse HEAD)" = "$(git rev-parse base)"
git diff --quiet base --
git diff --cached --quiet base --
test -z "$(git ls-files -o --exclude-standard)"
"#)?
    return Ok()
}

priv fn call(id: str, name: str, input: str) -> str {
    return f"{{\"id\":{json_escape(id)},\"type\":\"function\",\"function\":{{\"name\":{json_escape(name)},\"arguments\":{json_escape(input)}}}}}"
}

priv fn run_call(id: str, cmd: str) -> str {
    return call(id, "run", f"{{\"cmd\":{json_escape(cmd)}}}")
}

priv fn batch(calls: [str]) -> str {
    let joined = str_join(calls, ",")
    return r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":["# + joined + r#"]}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.03}}"#
}

priv fn submit_reply() -> str {
    return batch([call("s", "submit", r#"{"summary":"Completed the requested update"}"#)])
}

priv fn delegated(owned: [str]) -> str {
    let files = json_encode(owned)
    return batch([call("d", "delegate", f"{{\"tasks\":[{{\"id\":\"patch\",\"prompt\":\"Perform the requested update\",\"owned_files\":{files}}}]}}")])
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

priv fn worker_args(root: str, dir: str, route: str, owned: [str], turns: i64, extra: str) -> Result<[str], str> needs { fs } {
    if route == "team" {
        let recipe = f"{root}/recipe.json"
        let files = json_encode(owned)
        fs_write_text(recipe, f"{{\"repo_dir\":{json_escape(dir)},\"max_turns_per_worker\":{turns},\"budget_micro_usd\":2000000,{extra}\"tasks\":[{{\"id\":\"patch\",\"owned_files\":{files},\"prompt\":\"Perform the requested update\"}}]}}")?
        return Ok(["team", "--recipe", recipe, "--workers", "1"])
    }
    if route == "repair" {
        return Ok(["repair", "--repo", dir, "--oracle-cmd", f"sh {root}/oracle", "--max-waves", "1", "--workers", "1", "--max-turns", f"{turns}", "--budget-micro-usd", "2000000"])
    }
    let mode = if route == "prompt_repair" { "repair" } else { route }
    let mut args = ["Perform the requested update", "--mode", mode, "--dir", dir, "--max-turns", f"{turns}", "--workers", "2", "--budget-usd", "2", "--json"]
    if route == "prompt_repair" {
        args.push("--oracle")
        args.push(f"sh {root}/oracle")
    }
    return Ok(args)
}

priv fn oracle_script(root: str, predicate: str, owned: [str]) -> Result<void, str> needs { fs } {
    let files = json_encode(owned)
    let base = f"{{\"score\":0,\"total\":1,\"clusters\":[{{\"id\":\"patch\",\"summary\":\"Perform the requested update\",\"files\":{files}}}]}}"
    let passed = r#"{"score":1,"total":1,"passing_fixtures":["patch"],"clusters":[]}"#
    fs_write_text(f"{root}/oracle", f"echo \"$PWD\" >> {root}/oracle.log\nif {predicate}\nthen echo '{passed}'\nelse echo '{base}'\nfi\n")?
    return Ok()
}

priv fn write_source(id: str, name: str, before: str, content: str) -> str {
    let rev = if before == "" { "" } else { file_rev(before) }
    return call(id, "write", f"{{\"path\":{json_escape(name)},\"expected_rev\":{json_escape(rev)},\"content\":{json_escape(content)}}}")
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
    let mut args = worker_args(root, dir, resume_route, owned, replies.len(), extra)?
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
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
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
    let root = f"/tmp/v536_resume_{rand_u64()}"
    defer dispose(root)
    let good = "fn square(x: i64) -> i64 { return x * x }\n"
    let bad = "fn square(x: i64) -> i64 { return \"bad\" }\n"
    let seed = if fault == "edit" { f"printf '%s' '{good}' >utility.mg" } else { "" }
    let dir = init_fixture(root, seed)?
    let owned = ["utility.mg", "other.mg", "old.txt", "draft.txt"]
    let mut calls: [str] = []
    let inline = fault != "stale" and fault != "command" and fault != "valid"
    if fault == "stale" or fault == "command" or fault == "valid" {
        calls.push(call("draft", "write", r#"{"path":"draft.txt","content":"retained"}"#))
        if fault == "stale" {
            calls.push(call("stale", "edit", r#"{"path":"old.txt","expected_rev":"000000000000","old_text":"before","new_text":"after"}"#))
        }
        if fault == "command" {
            calls.push(run_call("failed", f"echo failed >{root}/failed && grep -qx after old.txt"))
        }
    } else if fault == "edit" {
        calls.push(call("e", "edit", f"{{\"path\":\"utility.mg\",\"expected_rev\":\"{file_rev(good)}\",\"old_text\":\"x * x\",\"new_text\":\"\\\"bad\\\"\"}}"))
    } else {
        calls.push(write_source("bad", "utility.mg", "", bad))
        if fault == "two" { calls.push(write_source("second", "other.mg", "", bad)) }
        if fault == "alias" { calls.push(run_call("rename", "mv utility.mg other.mg")) }
    }
    let wait = f"pwd >{root}/reached; i=0; while test ! -f {root}/release && test \"$i\" -lt 250; do sleep .04; i=$((i+1)); done"
    if stop != "turn" and stop != "checking" { calls.push(run_call("slow", wait)) }
    let no_plan = recovery == "no_plan"
    let extra = if no_plan { "\"allow_unverified\":true," } else { "" }
    let mut args = worker_args(root, dir, route, owned, 1, extra)?
    if not no_plan {
        args.push("--verify-cmd")
        args.push("test -s old.txt")
    }
    args.push("--trace")
    args.push(f"{root}/initial.jsonl")
    oracle_script(root, "test -e utility.mg", owned)?
    let mut replies: [str] = []
    if route == "swarm" { replies.push(delegated(owned)) }
    replies.push(batch(calls))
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
    let initial = invoke(root, args, replies, "0022", runner, timeout)?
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
        unchanged(dir)?
        work = checked(dir, "git worktree list --porcelain | awk '/^worktree /{if (++n==2) print $2}'")?
        assert work != "" and work != dir
        assert checked(work, "git rev-parse --show-toplevel")? == work
        assert checked(work, "stat -c %a .")? == "700"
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
        let mut blocked_args = worker_args(root, dir, "team", owned, 1, "")?
        blocked_args.push("--resume-worktree")
        blocked_args.push(work)
        blocked_args.push("--verify-cmd")
        blocked_args.push("test -s old.txt")
        blocked_args.push("--trace")
        blocked_args.push(f"{root}/refusal")
        let denied = invoke(root, blocked_args, [submit_reply()], "0022", r#"exec ./mage "$@""#, "20")?
        assert denied.code != 0 and denied.calls <= 1
        assert (denied.err + denied.out).trim() != ""
        unchanged(dir)?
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
        if route != "direct" { unchanged(dir)? }
    }
    if fault == "valid" {
        let accepted = one_step(root, work, route, owned, [submit_reply()], "valid", no_plan)?
        assert accepted.code == 0
        assert fs_read_text(f"{dir}/draft.txt")? == "retained"
        return Ok()
    }
    if recovery != "fix_only" {
        let rejected = one_step(root, work, route, owned, [submit_reply()], "unfixed", no_plan)?
        assert rejected.code != 0
        if route != "direct" { unchanged(dir)? }
        assert fs_is_dir(work)
        if inline { check_file(work, target, 1)? }
    }
    if recovery == "journal" {
        if inline { assert before_checks.contains(target) }
        assert before_pending.trim() != ""
    }
    if recovery == "missing" or recovery == "empty" or recovery == "no_plan" { return Ok() }
    if recovery == "unrelated" {
        let unrelated = batch([call("w", "write", r#"{"path":"draft.txt","content":"unrelated"}"#)])
        let again = one_step(root, work, route, owned, [unrelated, submit_reply()], "unrelated", no_plan)?
        assert again.code != 0
        check_file(work, target, 1)?
        if route != "direct" { unchanged(dir)? }
    }
    if fault == "two" {
        let partial = batch([write_source("one", "other.mg", bad, good)])
        let again = one_step(root, work, route, owned, [partial, submit_reply()], "partial", no_plan)?
        assert again.code != 0
        unchanged(dir)?
        check_file(work, "other.mg", 0)?
        check_file(work, "utility.mg", 1)?
    }
    let mut fixes: [str] = []
    if inline {
        fixes.push(write_source("fix", target, bad, good))
    } else {
        fixes.push(write_source("fix", "old.txt", "before\n", "after\n"))
        if fault == "command" { fixes.push(run_call("retry", f"echo failed >{root}/failed && grep -qx after old.txt")) }
    }
    let fixed = one_step(root, work, route, owned, [batch(fixes)], "fix", no_plan)?
    assert fixed.code != 0
    if route != "direct" { unchanged(dir)? }
    if inline { check_file(work, target, 0)? }
    assert fs_read_text(pending)?.trim() != ""
    let done = one_step(root, work, route, owned, [submit_reply()], "accepted", no_plan)?
    assert done.code == 0
    if route != "direct" {
        assert checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
    } else {
        assert checked(dir, "git rev-parse HEAD")? == checked(dir, "git rev-parse base")?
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
    let root = f"/tmp/v536_invalid_resume_{rand_u64()}"
    defer dispose(root)
    let dir = init_fixture(root, "")?
    let mut path = f"{root}/missing"
    if kind == "base" { path = dir }
    if kind == "detached" {
        path = f"{root}/detached"
        let _ = checked(dir, f"git worktree add -q --detach {path} HEAD")?
    }
    if kind == "other" {
        path = init_fixture(f"{root}/second", "")?
    }
    if kind == "mismatch" {
        path = f"{root}/held"
        let _ = checked(dir, f"git worktree add -q -b held {path} HEAD")?
        fs_mkdir_all(f"{path}/.mage")?
        fs_write_text(f"{path}/.mage/worktree_owner.json", f"{{\"owner\":\"mage\",\"repo\":{json_escape(dir)},\"task_id\":\"another\",\"branch\":\"held\"}}")?
    }
    let mut args = worker_args(root, dir, "team", ["old.txt"], 2, "")?
    args.push("--resume-worktree")
    args.push(path)
    args.push("--verify-cmd")
    args.push("test -s old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let r = invoke(root, args, [batch([run_call("r", "echo after >old.txt")]), submit_reply()], "0022", r#"exec ./mage "$@""#, "15")?
    assert r.calls == 0 and r.code != 0
    unchanged(dir)?
    if kind != "missing" { unchanged(path)? }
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

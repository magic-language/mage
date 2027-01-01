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
        let parent_followup = n > 0 and http_req_body(conn).contains("PARENT_REQUEST") and replies[0].contains("\"delegate\"")
        let body = if parent_followup { submit_reply() } else if n < replies.len() { replies[n] } else { r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Unable to continue"}}],"usage":{"prompt_tokens":10,"completion_tokens":2}}"# }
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
    let mut args = ["PARENT_REQUEST perform this update", "--mode", mode, "--dir", dir, "--max-turns", f"{turns}", "--workers", "2", "--budget-usd", "2", "--json"]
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

priv fn gate_case(route: str, kind: str) -> Result<void, str> needs { fs, exec, net, async, env, rand } {
    let root = f"/tmp/v536_gate_{rand_u64()}"
    defer dispose(root)
    let dir = init_fixture(root, "mkdir src\necho 'fn value() -> i64 { return 1 }' >src/types.mg\necho keep >notes.txt")?
    let mut owned = ["old.txt", "draft.txt", "utility.mg"]
    let submit = call("s", "submit", r#"{"summary":"Finished"}"#)
    let write = call("w", "write", r#"{"path":"draft.txt","content":"requested"}"#)
    let stale = call("e", "edit", r#"{"path":"old.txt","expected_rev":"000000000000","old_text":"before","new_text":"after"}"#)
    let invalid = call("bad", "write_file", r#"{"path":"utility.mg","content":"fn square(x: i64) -> i64 { return \"bad\" }\n"}"#)
    let stop = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Done. Ready to merge."}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let blocked = stop.replace("Done. Ready to merge.", "Blocked on another edit. Do not merge.")
    let mut scripts: [str] = []
    let mut success = false
    let mut expected_tool = "submit"
    let mut oracle_pass = "test -f draft.txt"
    let mut verify = "test -s old.txt"
    let mut runner = r#"exec ./mage "$@""#
    if kind == "ordered" {
        scripts.push(batch([write, submit]))
        success = true
    } else if kind == "early_write" {
        scripts.push(batch([submit, write]))
    } else if kind == "early_run" {
        scripts.push(batch([write, submit, run_call("last", "echo late >old.txt")]))
    } else if kind == "early_alias" {
        scripts.push(batch([call("s", "submit_task", r#"{"summary":"Approved"}"#), write]))
        expected_tool = "submit_task"
    } else if kind == "blank" {
        scripts.push(batch([write, call("s", "submit", r#"{"summary":"  "}"#)]))
    } else if kind == "stale" {
        scripts.push(batch([write, stale, submit]))
        scripts.push(submit_reply())
    } else if kind == "command" {
        scripts.push(batch([write, run_call("check", "grep -qx after old.txt"), submit]))
        scripts.push(submit_reply())
    } else if kind == "invalid_alias" {
        scripts.push(batch([invalid, submit]))
        scripts.push(submit_reply())
        oracle_pass = "test -f utility.mg"
    } else if kind == "shell_source" {
        scripts.push(batch([run_call("run", "printf '%s\\n' 'fn square(x: i64) -> i64 { return \"bad\" }' >utility.mg")]))
        scripts.push(submit_reply())
        oracle_pass = "test -f utility.mg"
    } else if kind == "checker_exit" or kind == "checker_json" {
        let behavior = if kind == "checker_exit" { "echo '{\"ok\":true}'; exit 9" } else { "echo '{\"ok\":false}'; exit 0" }
        fs_write_text(f"{root}/checker", f"#!/bin/sh\necho called >>{root}/checker.log\n{behavior}\n")?
        fs_chmod(f"{root}/checker", 448)?
        runner = f"export MAGIC_BIN={root}/checker\n" + runner
        scripts.push(batch([invalid, submit]))
        scripts.push(submit_reply())
        oracle_pass = "test -f utility.mg"
    } else if kind == "blocked" or kind == "text" {
        scripts.push(batch([write]))
        scripts.push(if kind == "text" { stop } else { blocked })
        expected_tool = "write"
    } else if kind == "checkpoint" {
        scripts.push(batch([write, run_call("green", "test -s draft.txt && echo '1 passed'")]))
        expected_tool = "run"
    } else if kind == "rename_in" or kind == "rename_out" {
        let cmd = if kind == "rename_in" { "git mv notes.txt draft.txt" } else { "git mv old.txt moved.txt" }
        scripts.push(batch([run_call("r", cmd)]))
        scripts.push(submit_reply())
        verify = "true"
        oracle_pass = "test -e draft.txt || test -e moved.txt"
    } else if kind == "contract" {
        owned = ["src/types.mg", "src/relocated.mg"]
        scripts.push(batch([run_call("r", "git mv src/types.mg src/relocated.mg")]))
        scripts.push(submit_reply())
        oracle_pass = "test -f src/relocated.mg"
    } else if kind == "committed" or kind == "staged" {
        let tail = if kind == "committed" { " && git commit -qm edits" } else { "" }
        scripts.push(batch([run_call("r", "echo surprise >notes.txt && echo requested >draft.txt && git add notes.txt draft.txt" + tail)]))
        scripts.push(submit_reply())
    } else if kind == "file_link" or kind == "directory_link" {
        let target = if kind == "file_link" { "old.txt" } else { "src" }
        scripts.push(batch([run_call("r", f"ln -s {target} draft.txt")]))
        scripts.push(submit_reply())
        success = kind == "file_link"
        oracle_pass = "test -L draft.txt"
    } else if kind == "verify_dirty" {
        scripts.push(batch([write]))
        scripts.push(submit_reply())
        verify = f"echo ran >{root}/ran && echo dirty >old.txt"
    } else if kind == "verifier_failure" {
        scripts.push(batch([write]))
        scripts.push(submit_reply())
        verify = f"echo ran >{root}/ran && grep -qx prior old.txt"
    } else {
        return Err(kind)
    }
    if route == "swarm" and not success and kind != "blocked" and kind != "text" {
        scripts.push(blocked)
    }
    oracle_script(root, oracle_pass, owned)?
    let limit = if route == "swarm" { 2 } else { scripts.len() }
    let mut args = worker_args(root, dir, route, owned, limit, "")?
    args.push("--verify-cmd")
    args.push(verify)
    args.push("--trace")
    args.push(f"{root}/trace")
    let mut replies: [str] = []
    if route == "swarm" { replies.push(delegated(owned)) }
    for s in scripts { replies.push(s) }
    if route == "swarm" { replies.push(submit_reply()) }
    let r = invoke(root, args, replies, "0002", runner, "20")?
    assert r.calls >= (if route == "swarm" { 2 } else { 1 })
    let trace = fs_read_text(f"{root}/trace")?
    assert trace.contains(f"\"tool\":\"{expected_tool}\"")
    if kind == "checker_exit" or kind == "checker_json" { assert fs_exists(f"{root}/checker.log")? }
    if kind == "verify_dirty" or kind == "verifier_failure" { assert fs_exists(f"{root}/ran")? }
    if success {
        assert r.code == 0
        if kind == "file_link" {
            assert checked(dir, "readlink draft.txt")? == "old.txt"
            assert fs_read_text(f"{dir}/old.txt")? == "before\n"
        } else {
            assert fs_read_text(f"{dir}/draft.txt")? == "requested"
        }
        if route != "direct" {
            assert checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
        }
    } else {
        assert r.code != 0
        if route != "direct" {
            unchanged(dir)?
            assert fs_read_text(f"{dir}/notes.txt")? == "keep\n"
            assert not fs_exists(f"{dir}/draft.txt")?
            assert not fs_exists(f"{dir}/utility.mg")?
        }
    }
    if route == "direct" {
        assert checked(dir, "git rev-parse HEAD")? == checked(dir, "git rev-parse base")?
        if not success { assert not r.out.contains("\"tasks_merged\":1") }
    }
    return Ok()
}

test "team permits a final submit after a valid write" with fs, exec, env, net, async, rand {
    gate_case("team", "ordered")?
}

test "team does not authorize a write after submit" with fs, exec, env, net, async, rand {
    gate_case("team", "early_write")?
}

test "team does not authorize a shell mutation after submit" with fs, exec, env, net, async, rand {
    gate_case("team", "early_run")?
}

test "team applies ordering to submit_task" with fs, exec, env, net, async, rand {
    gate_case("team", "early_alias")?
}

test "team refuses an empty submission summary" with fs, exec, env, net, async, rand {
    gate_case("team", "blank")?
}

test "team cannot accept a later submit for a partial stale edit" with fs, exec, env, net, async, rand {
    gate_case("team", "stale")?
}

test "team cannot accept a later submit for a failed command" with fs, exec, env, net, async, rand {
    gate_case("team", "command")?
}

test "team tracks checks through the write_file alias" with fs, exec, env, net, async, rand {
    gate_case("team", "invalid_alias")?
}

test "team checks Magic source changed by a command" with fs, exec, env, net, async, rand {
    gate_case("team", "shell_source")?
}

test "team does not trust passing JSON with a nonzero checker exit" with fs, exec, env, net, async, rand {
    gate_case("team", "checker_exit")?
}

test "team does not trust zero exit with failing checker JSON" with fs, exec, env, net, async, rand {
    gate_case("team", "checker_json")?
}

test "team keeps confident prose distinct from an explicit submission" with fs, exec, env, net, async, rand {
    gate_case("team", "text")?
}

test "team reports an incomplete task after a blocked edit" with fs, exec, env, net, async, rand {
    gate_case("team", "blocked")?
}

test "team does not advance from a green checkpoint at the turn limit" with fs, exec, env, net, async, rand {
    gate_case("team", "checkpoint")?
}

test "team requires ownership of the rename source" with fs, exec, env, net, async, rand {
    gate_case("team", "rename_in")?
}

test "team requires ownership of the rename target" with fs, exec, env, net, async, rand {
    gate_case("team", "rename_out")?
}

test "team keeps shared contracts at their assigned paths" with fs, exec, env, net, async, rand {
    gate_case("team", "contract")?
}

test "team checks staged edits against ownership" with fs, exec, env, net, async, rand {
    gate_case("team", "staged")?
}

test "team checks worker commits against ownership" with fs, exec, env, net, async, rand {
    gate_case("team", "committed")?
}

test "team preserves a tracked relative file symlink" with fs, exec, env, net, async, rand {
    gate_case("team", "file_link")?
}

test "team rejects directory symlinks during promotion" with fs, exec, env, net, async, rand {
    gate_case("team", "directory_link")?
}

test "team refuses a verifier that altered tracked bytes" with fs, exec, env, net, async, rand {
    gate_case("team", "verify_dirty")?
}

test "team does not promote when a selected check exits nonzero" with fs, exec, env, net, async, rand {
    gate_case("team", "verifier_failure")?
}

test "swarm permits a final submit after a valid write" with fs, exec, env, net, async, rand {
    gate_case("swarm", "ordered")?
}

test "swarm does not authorize a write after submit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "early_write")?
}

test "swarm does not authorize a shell mutation after submit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "early_run")?
}

test "swarm applies ordering to submit_task" with fs, exec, env, net, async, rand {
    gate_case("swarm", "early_alias")?
}

test "swarm refuses an empty submission summary" with fs, exec, env, net, async, rand {
    gate_case("swarm", "blank")?
}

test "swarm cannot accept a later submit for a partial stale edit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "stale")?
}

test "swarm cannot accept a later submit for a failed command" with fs, exec, env, net, async, rand {
    gate_case("swarm", "command")?
}

test "swarm tracks checks through the write_file alias" with fs, exec, env, net, async, rand {
    gate_case("swarm", "invalid_alias")?
}

test "swarm checks Magic source changed by a command" with fs, exec, env, net, async, rand {
    gate_case("swarm", "shell_source")?
}

test "swarm does not trust passing JSON with a nonzero checker exit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "checker_exit")?
}

test "swarm does not trust zero exit with failing checker JSON" with fs, exec, env, net, async, rand {
    gate_case("swarm", "checker_json")?
}

test "swarm keeps confident prose distinct from an explicit submission" with fs, exec, env, net, async, rand {
    gate_case("swarm", "text")?
}

test "swarm reports an incomplete task after a blocked edit" with fs, exec, env, net, async, rand {
    gate_case("swarm", "blocked")?
}

test "swarm requires ownership of the rename source" with fs, exec, env, net, async, rand {
    gate_case("swarm", "rename_in")?
}

test "swarm requires ownership of the rename target" with fs, exec, env, net, async, rand {
    gate_case("swarm", "rename_out")?
}

test "swarm keeps shared contracts at their assigned paths" with fs, exec, env, net, async, rand {
    gate_case("swarm", "contract")?
}

test "swarm checks staged edits against ownership" with fs, exec, env, net, async, rand {
    gate_case("swarm", "staged")?
}

test "swarm checks worker commits against ownership" with fs, exec, env, net, async, rand {
    gate_case("swarm", "committed")?
}

test "swarm preserves a tracked relative file symlink" with fs, exec, env, net, async, rand {
    gate_case("swarm", "file_link")?
}

test "swarm rejects directory symlinks during promotion" with fs, exec, env, net, async, rand {
    gate_case("swarm", "directory_link")?
}

test "swarm refuses a verifier that altered tracked bytes" with fs, exec, env, net, async, rand {
    gate_case("swarm", "verify_dirty")?
}

test "swarm does not promote when a selected check exits nonzero" with fs, exec, env, net, async, rand {
    gate_case("swarm", "verifier_failure")?
}

test "repair permits a final submit after a valid write" with fs, exec, env, net, async, rand {
    gate_case("repair", "ordered")?
}

test "repair does not authorize a write after submit" with fs, exec, env, net, async, rand {
    gate_case("repair", "early_write")?
}

test "repair does not authorize a shell mutation after submit" with fs, exec, env, net, async, rand {
    gate_case("repair", "early_run")?
}

test "repair applies ordering to submit_task" with fs, exec, env, net, async, rand {
    gate_case("repair", "early_alias")?
}

test "repair refuses an empty submission summary" with fs, exec, env, net, async, rand {
    gate_case("repair", "blank")?
}

test "repair cannot accept a later submit for a partial stale edit" with fs, exec, env, net, async, rand {
    gate_case("repair", "stale")?
}

test "repair cannot accept a later submit for a failed command" with fs, exec, env, net, async, rand {
    gate_case("repair", "command")?
}

test "repair tracks checks through the write_file alias" with fs, exec, env, net, async, rand {
    gate_case("repair", "invalid_alias")?
}

test "repair checks Magic source changed by a command" with fs, exec, env, net, async, rand {
    gate_case("repair", "shell_source")?
}

test "repair does not trust passing JSON with a nonzero checker exit" with fs, exec, env, net, async, rand {
    gate_case("repair", "checker_exit")?
}

test "repair does not trust zero exit with failing checker JSON" with fs, exec, env, net, async, rand {
    gate_case("repair", "checker_json")?
}

test "repair keeps confident prose distinct from an explicit submission" with fs, exec, env, net, async, rand {
    gate_case("repair", "text")?
}

test "repair reports an incomplete task after a blocked edit" with fs, exec, env, net, async, rand {
    gate_case("repair", "blocked")?
}

test "repair does not advance from a green checkpoint at the turn limit" with fs, exec, env, net, async, rand {
    gate_case("repair", "checkpoint")?
}

test "repair requires ownership of the rename source" with fs, exec, env, net, async, rand {
    gate_case("repair", "rename_in")?
}

test "repair requires ownership of the rename target" with fs, exec, env, net, async, rand {
    gate_case("repair", "rename_out")?
}

test "repair keeps shared contracts at their assigned paths" with fs, exec, env, net, async, rand {
    gate_case("repair", "contract")?
}

test "repair checks staged edits against ownership" with fs, exec, env, net, async, rand {
    gate_case("repair", "staged")?
}

test "repair checks worker commits against ownership" with fs, exec, env, net, async, rand {
    gate_case("repair", "committed")?
}

test "repair preserves a tracked relative file symlink" with fs, exec, env, net, async, rand {
    gate_case("repair", "file_link")?
}

test "repair rejects directory symlinks during promotion" with fs, exec, env, net, async, rand {
    gate_case("repair", "directory_link")?
}

test "repair refuses a verifier that altered tracked bytes" with fs, exec, env, net, async, rand {
    gate_case("repair", "verify_dirty")?
}

test "repair does not promote when a selected check exits nonzero" with fs, exec, env, net, async, rand {
    gate_case("repair", "verifier_failure")?
}

test "direct permits a final submit after a valid write" with fs, exec, env, net, async, rand {
    gate_case("direct", "ordered")?
}

test "direct does not authorize a write after submit" with fs, exec, env, net, async, rand {
    gate_case("direct", "early_write")?
}

test "direct does not authorize a shell mutation after submit" with fs, exec, env, net, async, rand {
    gate_case("direct", "early_run")?
}

test "direct applies ordering to submit_task" with fs, exec, env, net, async, rand {
    gate_case("direct", "early_alias")?
}

test "direct refuses an empty submission summary" with fs, exec, env, net, async, rand {
    gate_case("direct", "blank")?
}

test "direct cannot accept a later submit for a partial stale edit" with fs, exec, env, net, async, rand {
    gate_case("direct", "stale")?
}

test "direct cannot accept a later submit for a failed command" with fs, exec, env, net, async, rand {
    gate_case("direct", "command")?
}

test "direct tracks checks through the write_file alias" with fs, exec, env, net, async, rand {
    gate_case("direct", "invalid_alias")?
}

test "direct checks Magic source changed by a command" with fs, exec, env, net, async, rand {
    gate_case("direct", "shell_source")?
}

test "direct does not trust passing JSON with a nonzero checker exit" with fs, exec, env, net, async, rand {
    gate_case("direct", "checker_exit")?
}

test "direct does not trust zero exit with failing checker JSON" with fs, exec, env, net, async, rand {
    gate_case("direct", "checker_json")?
}

test "direct reports an incomplete task after a blocked edit" with fs, exec, env, net, async, rand {
    gate_case("direct", "blocked")?
}

test "direct does not promote when a selected check exits nonzero" with fs, exec, env, net, async, rand {
    gate_case("direct", "verifier_failure")?
}

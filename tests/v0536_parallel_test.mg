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

priv fn phase_reply(root: str, unit: str, other: str, n: i64, kind: str) -> str {
    if n == 0 {
        let body = f"pwd >{root}/{unit}.ready; i=0; while test ! -s {root}/{other}.ready && test \"$i\" -lt 400; do i=$((i+1)); sleep .02; done; test -s {root}/{other}.ready && echo {unit} >{unit}.txt && touch {root}/{unit}.done"
        return batch([run_call(unit, body)])
    }
    if kind == "blocked" and unit == "beta" {
        return r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Blocked. Please review my draft."}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.03}}"#
    }
    return submit_reply()
}

priv fn tasks_json() -> str {
    return r#"[{"id":"a","owned_files":["alpha.txt"],"prompt":"ALPHA_JOB add the alpha file"},{"id":"b","owned_files":["beta.txt"],"prompt":"BETA_JOB add the beta file"}]"#
}

priv fn respond(server: i64, script: str, counts: chan<i64>) needs { net, async } {
    let parts = script.lines()
    let mut parent = 0
    let mut alpha = 0
    let mut beta = 0
    let mut unknown = 0
    while true {
        let conn = match http_accept(server) { Ok(c) => c, Err(_) => break }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            break
        }
        let req = http_req_body(conn)
        let mut body = ""
        if req.contains("PARENT_REQUEST") {
            body = if parent == 0 { batch([call("d", "delegate", "{\"tasks\":" + tasks_json() + "}")]) } else { submit_reply() }
            parent += 1
        } else if req.contains("ALPHA_JOB") {
            body = phase_reply(parts[0], "alpha", "beta", alpha, parts[1])
            alpha += 1
        } else if req.contains("BETA_JOB") {
            body = phase_reply(parts[0], "beta", "alpha", beta, parts[1])
            beta += 1
        } else {
            unknown += 1
            body = "{}"
        }
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(counts, if unknown > 0 { -1 } else { alpha + beta + parent })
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

priv fn pair(route: str, kind: str) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/v536_parallel_{rand_u64()}"
    defer dispose(root)
    let dir = init_fixture(root, "")?
    let mut args: [str] = []
    if route == "team" {
        let recipe = f"{root}/recipe.json"
        let tasks = tasks_json()
        fs_write_text(recipe, f"{{\"repo_dir\":{json_escape(dir)},\"max_workers\":2,\"max_provider_inflight\":2,\"max_build_permits\":2,\"max_turns_per_worker\":2,\"budget_micro_usd\":2000000,\"tasks\":{tasks}}}")?
        args = ["team", "--recipe", recipe]
    } else {
        args = ["PARENT_REQUEST delegate both changes", "--mode", "swarm", "--workers", "2", "--dir", dir, "--budget-usd", "2", "--max-turns", "2", "--json"]
    }
    let mut verify = f"git rev-parse HEAD >>{root}/checked && test -s old.txt"
    if kind == "joint" { verify += " && (test ! -f alpha.txt || test ! -f beta.txt)" }
    if kind == "reject" { verify += " && test ! -e beta.txt" }
    if kind == "preserve" {
        verify += f" && (test \"$PWD\" = {dir} || (mkdir -p .mage && echo human >.mage/local.txt && pwd >>{root}/preserved))"
    }
    if kind == "uncertain" { verify += f" && mkdir {dir}/.git/mage-promotion-uncertain" }
    args.push("--verify-cmd")
    args.push(verify)
    args.push("--trace")
    args.push(f"{root}/trace")
    let r = invoke(root, args, [root, kind], "0022", r#"exec ./mage "$@""#, "25")?
    let calls = r.calls
    if route == "team" {
        assert calls == 4
    } else {
        assert calls == 6 or (kind == "uncertain" and calls == 5)
    }
    assert fs_exists(f"{root}/alpha.done")? and fs_exists(f"{root}/beta.done")?
    let a = fs_read_text(f"{root}/alpha.ready")?.trim()
    let b = fs_read_text(f"{root}/beta.ready")?.trim()
    assert a != b and a != dir and b != dir
    let all = kind == "both" or kind == "preserve"
    let merges = if all { 2 } else if kind == "uncertain" { 0 } else { 1 }
    assert (r.code == 0) == all
    let summary = r.out.trim()
    assert json_get_i64(summary, "tasks_total")? == 2
    assert json_get_i64(summary, "tasks_merged")? == merges
    let cost_key = if route == "team" { "total_cost_micro_usd" } else { "cost_micro_usd" }
    assert json_get_i64(summary, cost_key)? == calls * 30000
    assert checked(dir, "git rev-list --count --first-parent base..HEAD")? == f"{merges}"
    let _ = checked(dir, "git fsck --no-dangling\ntest -z \"$(git status --porcelain)\"")?
    let alpha = fs_exists(f"{dir}/alpha.txt")?
    let beta = fs_exists(f"{dir}/beta.txt")?
    if alpha { assert fs_read_text(f"{dir}/alpha.txt")? == "alpha\n" }
    if beta { assert fs_read_text(f"{dir}/beta.txt")? == "beta\n" }
    let registrations = checked(dir, "git worktree list --porcelain")?
    if all {
        assert alpha and beta
        assert not fs_is_dir(a) and not fs_is_dir(b)
        if kind == "both" {
            assert checked(dir, "git worktree list --porcelain | grep -c '^worktree '")? == "1"
            assert checked(dir, "git branch --format='%(refname:short)'")? == "main"
        } else {
            let preserved = fs_read_text(f"{root}/preserved")?.trim().lines()
            assert preserved.len() == 2
            for path in preserved {
                assert fs_read_text(f"{path}/.mage/local.txt")? == "human\n"
                assert registrations.contains(path) and summary.contains(path)
            }
        }
    } else if kind == "uncertain" {
        unchanged(dir)?
        assert fs_is_dir(f"{dir}/.git/mage-promotion-uncertain")
        assert registrations.contains(a) and registrations.contains(b)
        assert summary.contains("uncertain")
    } else {
        assert alpha != beta
        if kind != "joint" { assert alpha and not beta }
        let retained = if alpha { b } else { a }
        let merged = if alpha { a } else { b }
        let file = if alpha { "beta" } else { "alpha" }
        assert registrations.contains(retained) and not registrations.contains(merged)
        assert fs_read_text(f"{retained}/{file}.txt")? == f"{file}\n"
        assert checked(retained, "stat -c %a .")? == "700"
        assert summary.contains(retained)
    }
    if kind != "uncertain" { assert not fs_exists(f"{dir}/.git/mage-promotion-uncertain")? }
    let observed = fs_read_text(f"{root}/checked")?
    for sha in checked(dir, "git rev-list --first-parent base..HEAD")?.lines() {
        if sha != "" { assert observed.contains(sha) }
    }
    let mut records = 0
    let mut settled = 0
    let mut accepted = 0
    let mut summaries = 0
    for line in fs_read_text(f"{root}/trace")?.lines() {
        if line.trim() == "" { continue }
        let event = json_get_str(line, "event")?
        if event == "llm_turn" {
            records += 1
            settled += json_get_i64(line, "settled_micro_usd")?
        }
        if event == "refinery_merge" and json_get_bool(line, "ok")? { accepted += 1 }
        if event == "run_summary" {
            summaries += 1
            assert json_get_i64(line, "merges_ok")? == merges
            assert json_get_i64(line, "total_cost_micro_usd")? == calls * 30000
        }
    }
    assert summaries == 1 and records == calls and settled == calls * 30000
    assert accepted == merges
    return Ok()
}

test "team parallel execution merges both disjoint candidates and charges every call once" with fs, exec, env, net, async, rand {
    pair("team", "both")?
}

test "team parallel execution evaluates the second candidate against the first accepted change" with fs, exec, env, net, async, rand {
    pair("team", "joint")?
}

test "team parallel execution preserves a rejected worker without undoing its sibling" with fs, exec, env, net, async, rand {
    pair("team", "reject")?
}

test "team parallel execution cannot count a blocked worker as merged" with fs, exec, env, net, async, rand {
    pair("team", "blocked")?
}

test "team parallel execution reports and keeps ignored human files through successful integration cleanup" with fs, exec, env, net, async, rand {
    pair("team", "preserve")?
}

test "team parallel execution stops promotions after an uncertain transaction marker appears" with fs, exec, env, net, async, rand {
    pair("team", "uncertain")?
}

test "swarm parallel execution merges both disjoint candidates and charges every call once" with fs, exec, env, net, async, rand {
    pair("swarm", "both")?
}

test "swarm parallel execution evaluates the second candidate against the first accepted change" with fs, exec, env, net, async, rand {
    pair("swarm", "joint")?
}

test "swarm parallel execution preserves a rejected worker without undoing its sibling" with fs, exec, env, net, async, rand {
    pair("swarm", "reject")?
}

test "swarm parallel execution cannot count a blocked worker as merged" with fs, exec, env, net, async, rand {
    pair("swarm", "blocked")?
}

test "swarm parallel execution reports and keeps ignored human files through successful integration cleanup" with fs, exec, env, net, async, rand {
    pair("swarm", "preserve")?
}

test "swarm parallel execution stops promotions after an uncertain transaction marker appears" with fs, exec, env, net, async, rand {
    pair("swarm", "uncertain")?
}

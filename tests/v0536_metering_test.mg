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

priv fn metered_case(route: str, kind: str) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/v536_meter_{rand_u64()}"
    defer dispose(root)
    let dir = init_fixture(root, "")?
    let owned = ["old.txt"]
    oracle_script(root, "grep -qx after old.txt", owned)?
    let initial = worker_args(root, dir, route, owned, 2, "")?
    let mut args: [str] = []
    let mut skip = false
    for arg in initial {
        if skip {
            skip = false
            continue
        }
        if arg == "--budget-usd" or arg == "--budget-micro-usd" {
            skip = true
            continue
        }
        args.push(arg)
    }
    let mut budget = "0.50"
    if kind == "zero" { budget = "0" }
    if kind == "micro" { budget = "0.000001" }
    if kind == "negative" {
        args.push("--budget-micro-usd")
        args.push("-1")
    } else {
        args.push("--budget-usd")
        args.push(budget)
    }
    if kind == "review" { args.push("--peer-review") }
    args.push("--verify-cmd")
    args.push("grep -qx after old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let mut replies: [str] = []
    if route == "swarm" { replies.push(delegated(owned)) }
    replies.push(batch([run_call("r", "echo after >old.txt")]))
    replies.push(submit_reply())
    if route == "swarm" { replies.push(submit_reply()) }
    if kind == "exact" or kind == "over" {
        let price = if kind == "exact" { "0.50" } else { "0.65" }
        replies[0] = replies[0].replace("0.03", price)
    }
    if kind == "review" {
        replies[0] = replies[0].replace("0.03", "0.20")
        replies[1] = replies[1].replace("0.03", "0.30")
    }
    if kind == "reported_zero" {
        replies[0] = replies[0].replace("0.03", "0")
    }
    if kind == "round" {
        replies[0] = replies[0].replace("0.03", "1e-8")
    }
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
    let preflight = kind == "zero" or kind == "micro" or kind == "negative"
    let accepted = kind == "normal" or kind == "reported_zero" or kind == "round"
    let calls = if preflight { 0 } else if accepted { replies.len() } else if kind == "review" { 2 } else { 1 }
    assert r.calls == calls
    assert (r.code == 0) == accepted
    if route == "direct" {
        assert checked(dir, "git rev-parse HEAD")? == checked(dir, "git rev-parse base")?
        if preflight { unchanged(dir)? }
    } else if accepted {
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
    } else {
        unchanged(dir)?
    }
    if preflight {
        assert (r.out + r.err).to_lower().contains("budget")
        return Ok()
    }
    let total = if kind == "exact" or kind == "review" { 500000 } else if kind == "over" { 650000 } else if kind == "reported_zero" { (calls - 1) * 30000 } else if kind == "round" { (calls - 1) * 30000 + 1 } else { calls * 30000 }
    let cap = 500000
    let ledger = r.out.trim()
    if route == "team" or route == "repair" {
        assert json_get_i64(ledger, "total_cost_micro_usd")? == total
        assert json_get_i64(ledger, "remaining_budget_micro_usd")? == max(0, cap - total)
        assert json_get_i64(ledger, "overrun_micro_usd")? == max(0, total - cap)
        assert json_get_i64(ledger, "forfeited_micro_usd")? == 0
    } else {
        assert json_get_i64(ledger, "cost_micro_usd")? == total
    }
    let mut n = 0
    let mut sum = 0
    let mut summaries = 0
    for line in fs_read_text(f"{root}/trace")?.lines() {
        if line.trim() == "" { continue }
        if json_get_str(line, "event")? == "llm_turn" {
            assert json_get_i64(line, "reserved_micro_usd")? > 0
            sum += json_get_i64(line, "settled_micro_usd")?
            n += 1
        }
        if json_get_str(line, "event")? == "run_summary" {
            assert json_get_i64(line, "total_cost_micro_usd")? == total
            summaries += 1
        }
    }
    assert n == calls and total == sum and summaries == 1
    return Ok()
}

test "team sends no metered request at a zero cap" with fs, exec, env, net, async, rand {
    metered_case("team", "zero")?
}

test "team refuses a reservation that exceeds a one microdollar cap" with fs, exec, env, net, async, rand {
    metered_case("team", "micro")?
}

test "team stops at the exact reported cap" with fs, exec, env, net, async, rand {
    metered_case("team", "exact")?
}

test "team charges an oversized response once and blocks redispatch" with fs, exec, env, net, async, rand {
    metered_case("team", "over")?
}

test "team reconciles successful usage across summary and trace" with fs, exec, env, net, async, rand {
    metered_case("team", "normal")?
}

test "team rounds a submicrodollar charge up exactly once" with fs, exec, env, net, async, rand {
    metered_case("team", "round")?
}

test "team keeps an explicit zero cost distinct from missing usage" with fs, exec, env, net, async, rand {
    metered_case("team", "reported_zero")?
}

test "team cannot dispatch a reviewer after consuming the cap" with fs, exec, env, net, async, rand {
    metered_case("team", "review")?
}

test "team rejects an explicit negative cap instead of using a default" with fs, exec, env, net, async, rand {
    metered_case("team", "negative")?
}

test "swarm sends no metered request at a zero cap" with fs, exec, env, net, async, rand {
    metered_case("swarm", "zero")?
}

test "swarm refuses a reservation that exceeds a one microdollar cap" with fs, exec, env, net, async, rand {
    metered_case("swarm", "micro")?
}

test "swarm stops at the exact reported cap" with fs, exec, env, net, async, rand {
    metered_case("swarm", "exact")?
}

test "swarm charges an oversized response once and blocks redispatch" with fs, exec, env, net, async, rand {
    metered_case("swarm", "over")?
}

test "swarm reconciles successful usage across summary and trace" with fs, exec, env, net, async, rand {
    metered_case("swarm", "normal")?
}

test "swarm rounds a submicrodollar charge up exactly once" with fs, exec, env, net, async, rand {
    metered_case("swarm", "round")?
}

test "swarm keeps an explicit zero cost distinct from missing usage" with fs, exec, env, net, async, rand {
    metered_case("swarm", "reported_zero")?
}

test "direct sends no metered request at a zero cap" with fs, exec, env, net, async, rand {
    metered_case("direct", "zero")?
}

test "direct refuses a reservation that exceeds a one microdollar cap" with fs, exec, env, net, async, rand {
    metered_case("direct", "micro")?
}

test "direct stops at the exact reported cap" with fs, exec, env, net, async, rand {
    metered_case("direct", "exact")?
}

test "direct charges an oversized response once and blocks redispatch" with fs, exec, env, net, async, rand {
    metered_case("direct", "over")?
}

test "direct reconciles successful usage across summary and trace" with fs, exec, env, net, async, rand {
    metered_case("direct", "normal")?
}

test "direct rounds a submicrodollar charge up exactly once" with fs, exec, env, net, async, rand {
    metered_case("direct", "round")?
}

test "direct keeps an explicit zero cost distinct from missing usage" with fs, exec, env, net, async, rand {
    metered_case("direct", "reported_zero")?
}

test "repair sends no metered request at a zero cap" with fs, exec, env, net, async, rand {
    metered_case("repair", "zero")?
}

test "repair refuses a reservation that exceeds a one microdollar cap" with fs, exec, env, net, async, rand {
    metered_case("repair", "micro")?
}

test "repair stops at the exact reported cap" with fs, exec, env, net, async, rand {
    metered_case("repair", "exact")?
}

test "repair charges an oversized response once and blocks redispatch" with fs, exec, env, net, async, rand {
    metered_case("repair", "over")?
}

test "repair reconciles successful usage across summary and trace" with fs, exec, env, net, async, rand {
    metered_case("repair", "normal")?
}

test "repair rounds a submicrodollar charge up exactly once" with fs, exec, env, net, async, rand {
    metered_case("repair", "round")?
}

test "repair keeps an explicit zero cost distinct from missing usage" with fs, exec, env, net, async, rand {
    metered_case("repair", "reported_zero")?
}

test "repair cannot dispatch a reviewer after consuming the cap" with fs, exec, env, net, async, rand {
    metered_case("repair", "review")?
}

test "repair rejects an explicit negative cap instead of using a default" with fs, exec, env, net, async, rand {
    metered_case("repair", "negative")?
}

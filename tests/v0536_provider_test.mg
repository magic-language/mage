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

priv fn response_pair(protocol: str, kind: str) -> str {
    let chat = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"a","type":"function","function":{"name":"write","arguments":{"path":"note","content":"hello"}}},{"id":"b","type":"function","function":{"name":"submit","arguments":{"summary":"ready"}}}]}}],"usage":{"cost":0.012}}"#
    let responses = r#"{"status":"completed","output":[{"type":"function_call","id":"one","call_id":"a","name":"write","arguments":{"path":"note","content":"hello"}},{"type":"function_call","id":"two","call_id":"b","name":"submit","arguments":{"summary":"ready"}}]}"#
    let anth = r#"{"stop_reason":"tool_use","content":[{"type":"tool_use","id":"a","name":"write","input":{"path":"note","content":"hello"}},{"type":"tool_use","id":"b","name":"submit","input":{"summary":"ready"}}]}"#
    let gem = r#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"id":"a","name":"write","args":{"path":"note","content":"hello"}}},{"functionCall":{"id":"b","name":"submit","args":{"summary":"ready"}}}]}}]}"#
    let body = if protocol == "anthropic_messages" { anth } else if protocol == "gemini" { gem } else if protocol == "openai_responses" { responses } else { chat }
    if kind == "duplicate" { return body.replace("\"b\"", "\"a\"") }
    if kind == "invalid" { return body.replace(r#"{"summary":"ready"}"#, "[false]") }
    if kind == "ambiguous" { return body.replace("\"summary\":\"ready\"", "\"summary\":\"ready\",\"summary\":\"\"") }
    if kind == "failed" { return "{\"success\":false," + body[1..] }
    return body
}

priv fn atomic_response(protocol: str) -> Result<void, str> {
    let valid = parse_adapter_response_body(protocol, "mock", "gpt-4.1", response_pair(protocol, "valid"), 10)?
    assert valid.tool_calls.len() == 2
    assert valid.tool_calls[0].name == "write" and valid.tool_calls[1].name == "submit"
    for kind in ["duplicate", "invalid", "failed"] {
        match parse_adapter_response_body(protocol, "mock", "gpt-4.1", response_pair(protocol, kind), 10) {
            Ok(r) { assert r.tool_calls.len() == 0 and r.stop_reason == "length" }
            Err(_) {}
        }
    }
    return Ok()
}

test "Chat and OpenRouter accept an ordered pair or reject the entire invalid response" {
    atomic_response("openai_chat")?
    atomic_response("openrouter")?
}

test "Responses accepts an ordered pair or rejects the entire invalid response" {
    atomic_response("openai_responses")?
}

test "Anthropic accepts an ordered pair or rejects the entire invalid response" {
    atomic_response("anthropic_messages")?
}

test "Gemini accepts an ordered pair or rejects the entire invalid response" {
    atomic_response("gemini")?
}

test "ambiguous submission fields cannot produce a dispatchable approval" {
    for protocol in ["openai_chat", "openai_responses", "anthropic_messages", "gemini"] {
        match parse_adapter_response_body(protocol, "mock", "gpt-4.1", response_pair(protocol, "ambiguous"), 10) {
            Ok(r) { assert r.tool_calls.len() == 0 }
            Err(_) {}
        }
    }
}

test "a Responses stream must reconcile the submitted call with its terminal snapshot" {
    let start = r#"data: {"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"item","call_id":"s","name":"submit","arguments":"{\"summary\":\"ready\"}"}}"#
    let end = r#"data: {"type":"response.completed","response":{"status":"completed","output":[{"type":"function_call","id":"item","call_id":"s","name":"submit","arguments":"{\"summary\":\"ready\"}"}]}}"#
    let good = start + "\n\n" + end + "\n\n"
    assert parse_adapter_response_body("openai_responses", "mock", "model", good, 10)?.tool_calls.len() == 1
    for terminal in ["", end.replace("ready", "different"), end.replace("submit", "write"), end.replace("\"completed\"", "\"failed\"")] {
        let stream = start + "\n\n" + terminal + "\n\n"
        assert parse_adapter_response_body("openai_responses", "mock", "model", stream, 10).is_err()
    }
}

test "review approval requires a complete diff and one unambiguous decision" {
    let approve = r#"{"verdict":"approve","reason":"tested","issues":[]}"#
    assert parse_peer_review_verdict_strict(approve, false)?.approve
    assert parse_peer_review_verdict_strict(approve, true).is_err()
    for raw in [r#"{"verdict":"approve","verdict":"reject"}"#, r#"{"verdict":"approve","partial_review":true}"#, r#"{"verdict":"approve","issues":["required fix"]}"#] {
        match parse_peer_review_verdict_strict(raw, false) {
            Ok(v) { assert not v.approve }
            Err(_) {}
        }
    }
}

priv fn review_case(kind: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let root = f"/tmp/v536_review_{rand_u64()}"
    defer dispose(root)
    let dir = init_fixture(root, "")?
    let mut args = worker_args(root, dir, "team", ["old.txt"], 2, "")?
    args.push("--peer-review")
    args.push("--trace")
    args.push(f"{root}/trace")
    args.push("--verify-cmd")
    args.push(f"echo ran >{root}/ran && grep -qx after old.txt")
    let approval = r#"{"verdict":"approve","reason":"checked","issues":[]}"#
    let verdict = if kind == "ambiguous" { r#"{"verdict":"approve","verdict":"reject"}"# } else if kind == "malformed" { "approve" } else if kind == "reject" { approval.replace("approve", "reject") } else { approval }
    let reason = if kind == "truncated" { "length" } else if kind == "paused" { "pause_turn" } else { "stop" }
    let review = f"{{\"choices\":[{{\"finish_reason\":\"{reason}\",\"message\":{{\"role\":\"assistant\",\"content\":{json_escape(verdict)}}}}}],\"usage\":{{\"prompt_tokens\":110,\"completion_tokens\":20,\"cost\":0.04}}}}"
    let help = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Cannot fix this review."}}],"usage":{"prompt_tokens":30,"completion_tokens":10,"cost":0.03}}"#
    let replies = [batch([run_call("change", "echo after >old.txt")]), submit_reply(), review, help]
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
    assert r.calls >= 3
    if kind == "approve" {
        assert r.code == 0 and r.calls == 3
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert fs_exists(f"{root}/ran")?
        assert json_get_i64(r.out.trim(), "total_cost_micro_usd")? == 100000
        assert json_get_i64(r.out.trim(), "remaining_budget_micro_usd")? == 1900000
    } else {
        assert r.code != 0
        unchanged(dir)?
        assert not fs_exists(f"{root}/ran")?
    }
    return Ok()
}

priv fn incomplete_case(route: str, kind: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let root = f"/tmp/v536_incomplete_{rand_u64()}"
    defer dispose(root)
    let dir = init_fixture(root, "")?
    let owned = ["old.txt"]
    let mut args = worker_args(root, dir, route, owned, 1, "")?
    args.push("--verify-cmd")
    args.push("test -s old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let prefix = run_call("edit", f"echo dispatched >{root}/dispatched && echo after >old.txt")
    let approval = call("s", "submit", r#"{"summary":"ready"}"#)
    let pair = batch([prefix, approval])
    let payload = if kind == "bad_tail" {
        pair.replace("\"id\":\"s\"", "\"id\":\"edit\"")
    } else {
        pair.replace("\"finish_reason\":\"tool_calls\"", f"\"finish_reason\":\"{kind}\"")
    }
    let mut replies: [str] = []
    if route == "swarm" { replies.push(delegated(owned)) }
    for i in 0..12 { replies.push(payload) }
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
    assert r.calls >= (if route == "swarm" { 2 } else { 1 })
    assert r.code != 0
    assert not fs_exists(f"{root}/dispatched")?
    unchanged(dir)?
    return Ok()
}

test "team review approve reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("approve")?
}

test "team review reject reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("reject")?
}

test "team review ambiguous reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("ambiguous")?
}

test "team review truncated reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("truncated")?
}

test "team review malformed reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("malformed")?
}

test "team review paused reconciles the decision with base advancement" with fs, exec, env, net, async, rand {
    review_case("paused")?
}

test "team does not dispatch the prefix of a length response" with fs, exec, env, net, async, rand {
    incomplete_case("team", "length")?
}

test "team does not dispatch the prefix of a bad_tail response" with fs, exec, env, net, async, rand {
    incomplete_case("team", "bad_tail")?
}

test "team does not dispatch the prefix of a pause_turn response" with fs, exec, env, net, async, rand {
    incomplete_case("team", "pause_turn")?
}

test "swarm does not dispatch the prefix of a length response" with fs, exec, env, net, async, rand {
    incomplete_case("swarm", "length")?
}

test "swarm does not dispatch the prefix of a bad_tail response" with fs, exec, env, net, async, rand {
    incomplete_case("swarm", "bad_tail")?
}

test "swarm does not dispatch the prefix of a pause_turn response" with fs, exec, env, net, async, rand {
    incomplete_case("swarm", "pause_turn")?
}

test "direct does not dispatch the prefix of a length response" with fs, exec, env, net, async, rand {
    incomplete_case("direct", "length")?
}

test "direct does not dispatch the prefix of a bad_tail response" with fs, exec, env, net, async, rand {
    incomplete_case("direct", "bad_tail")?
}

test "direct does not dispatch the prefix of a pause_turn response" with fs, exec, env, net, async, rand {
    incomplete_case("direct", "pause_turn")?
}

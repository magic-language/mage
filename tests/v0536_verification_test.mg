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

priv fn config_case(route: str, kind: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let root = f"/tmp/v536_verify_{rand_u64()}"
    defer dispose(root)
    let owned = ["old.txt"]
    let mut setup = ""
    let mut recipe = "\"allow_unverified\":false,"
    let mut cli = ""
    let mut selected = "project"
    let mut passes = false
    let mut invalid = false
    let mut automatic = true
    let mut opted_out = false
    let project = "echo project >> " + root + "/log && grep -qx before old.txt"
    let mut config = f"default_verify_cmd = \"{project}\"\n"
    let weak = f"echo weak >> {root}/log && test -s old.txt"
    let strong = f"echo strong >> {root}/log && grep -qx before old.txt"
    if kind == "invalid_limit" or kind == "broken_override" or kind == "broken_optout" {
        config += "max_workers = 0\n"
        invalid = true
        automatic = kind != "invalid_limit"
        if kind == "broken_override" { cli = weak }
        if kind == "broken_optout" { recipe = "\"allow_unverified\":true," }
    } else if kind == "malformed" {
        config += "[roles\n"
        invalid = true
    } else if kind == "unterminated" {
        config = "default_verify_cmd = \"grep before old.txt\n"
        invalid = true
    } else if kind == "blank" {
        config = "[defaults]\ndefault_verify_cmd = '   '\n"
        invalid = true
    } else if kind == "boolean" {
        config = "default_verify_cmd = true\n"
        invalid = true
    } else if kind == "duplicate" {
        config += f"default_verify_cmd = \"{weak}\"\n"
        invalid = true
    } else if kind == "unreadable" or kind == "directory" or kind == "preferred_bad" {
        invalid = true
    } else if kind == "project" {
        automatic = false
    } else if kind == "nested" {
        selected = "nested"
    } else if kind == "cli" {
        cli = weak
        selected = "weak"
        passes = true
        if route == "team" { recipe += f"\"verify_cmd\":{json_escape(strong)}," }
    } else if kind == "cli_reject" {
        cli = strong
        selected = "strong"
        config = f"default_verify_cmd = \"{weak}\"\n"
        if route == "team" { recipe += f"\"verify_cmd\":{json_escape(weak)}," }
    } else if kind == "recipe" {
        recipe += f"\"verify_cmd\":{json_escape(weak)},"
        selected = "weak"
        passes = true
    } else if kind == "recipe_reject" or kind == "blank_cli" {
        config = f"default_verify_cmd = \"{weak}\"\n"
        recipe += f"\"verify_cmd\":{json_escape(strong)},"
        if kind == "blank_cli" { cli = "  " }
        selected = "strong"
    } else if kind == "auto" or kind == "auto_pass" {
        config = ""
        selected = "auto"
        passes = kind == "auto_pass"
    } else if kind == "optout_project" {
        recipe = "\"allow_unverified\":true,"
        automatic = false
    } else if kind == "no_plan" or kind == "opt_in" or kind == "no_direct" or kind == "only_oracle" {
        config = ""
        automatic = false
        selected = ""
        opted_out = kind == "opt_in"
        passes = opted_out or kind == "no_direct" or kind == "only_oracle"
        if opted_out { recipe = "\"allow_unverified\":true," }
    } else if kind == "missing_tool" {
        config = f"default_verify_cmd = \"echo missing >> {root}/log && v536_missing_command\"\n"
        selected = "missing"
    } else if kind == "explicit_optout" {
        recipe = f"\"allow_unverified\":true,\"verify_cmd\":{json_escape(strong)},"
        selected = "strong"
    } else if kind == "missing_config" {
        config = ""
        invalid = true
    } else if kind == "user_project" {
        automatic = false
    } else if kind == "user" {
        config = ""
        selected = "strong"
    } else if kind == "project_over_auto" {
        config = f"[mage]\ndefault_verify_cmd = '{project}'\n"
    } else {
        return Err(kind)
    }
    if kind == "directory" {
        setup = "mkdir mage.toml\n"
    } else if config != "" {
        setup = "cat >mage.toml <<'ENDCFG'\n" + config + "ENDCFG\n"
    }
    if kind == "nested" or kind == "preferred_bad" {
        let value = if kind == "nested" { f"default_verify_cmd = \"echo nested >> {root}/log && grep -qx before old.txt\"" } else { "[routes.bad" }
        setup += f"mkdir -p .mage\nprintf '%s\\n' '{value}' >.mage/config.toml\ngit add -f .mage/config.toml\n"
    }
    if automatic {
        let wanted = if kind == "auto" { "before" } else { "after" }
        setup += f"touch setup.py\ncat >test_policy.py <<'ENDPY'\nimport unittest\nfrom pathlib import Path\nclass Policy(unittest.TestCase):\n    def test_value(self):\n        with open('{root}/log','a') as log:\n            print('auto',file=log)\n        self.assertEqual(Path('old.txt').read_text().strip(),'{wanted}')\nENDPY\n"
    }
    let dir = init_fixture(root, setup)?
    if kind == "unreadable" {
        fs_chmod(f"{dir}/mage.toml", 0)?
        assert fs_read_text(f"{dir}/mage.toml").is_err()
    }
    if kind == "invalid_limit" {
        assert load_mage_config_with_user(dir, "").is_err()
        let _ = checked(dir, "grep -qx before old.txt")?
    }
    oracle_script(root, "grep -qx after old.txt", owned)?
    let mut args = worker_args(root, dir, route, owned, 2, recipe)?
    if cli != "" {
        args.push("--verify-cmd")
        args.push(cli)
    }
    if kind == "user" or kind == "user_project" or kind == "missing_config" {
        let path = f"{root}/user.toml"
        if kind != "missing_config" {
            let command = if kind == "user" { strong } else { weak }
            fs_write_text(path, f"default_verify_cmd = \"{command}\"\n")?
        }
        args.push("--config")
        args.push(path)
    }
    args.push("--trace")
    args.push(f"{root}/trace")
    let mut replies: [str] = []
    if route == "swarm" { replies.push(delegated(owned)) }
    replies.push(batch([run_call("r", "echo after >old.txt")]))
    replies.push(submit_reply())
    if route == "swarm" { replies.push(submit_reply()) }
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
    if kind == "unreadable" { fs_chmod(f"{dir}/mage.toml", 384)? }
    if invalid or kind == "no_plan" {
        assert r.code != 0
        assert r.calls == 0 or (kind == "no_plan" and route == "swarm" and r.calls == 1)
        let why = (r.err + r.out).to_lower()
        assert why.contains("config") or why.contains("toml") or why.contains("verif") or why.contains("max_workers")
        assert not fs_exists(f"{root}/log")?
        assert not fs_exists(f"{root}/oracle.log")?
        assert checked(dir, "git worktree list --porcelain | grep -c '^worktree '")? == "1"
        unchanged(dir)?
        return Ok()
    }
    assert r.calls >= 2
    assert fs_read_text(f"{root}/trace")?.contains("\"tool\":\"submit\"")
    if selected == "" {
        if kind == "no_direct" { assert json_get_str(r.out.trim(), "verify_status")? == "no_verifier" }
        if kind == "only_oracle" { assert fs_read_text(f"{root}/oracle.log")?.trim().lines().len() >= 2 }
        assert not fs_exists(f"{root}/log")?
    } else {
        let log = fs_read_text(f"{root}/log")?.trim()
        assert log != ""
        for entry in log.lines() { assert entry == selected }
    }
    assert (r.code == 0) == passes
    if route == "direct" {
        assert checked(dir, "git rev-parse HEAD")? == checked(dir, "git rev-parse base")?
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        if not passes { assert not r.out.contains("\"outcome\":\"Completed\"") }
    } else if passes {
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
    } else {
        unchanged(dir)?
        assert fs_read_text(f"{dir}/old.txt")? == "before\n"
    }
    return Ok()
}

test "team stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("team", "invalid_limit")?
}

test "team rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("team", "malformed")?
    config_case("team", "unterminated")?
}

test "team rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("team", "boolean")?
    config_case("team", "blank")?
    config_case("team", "duplicate")?
}

test "team distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("team", "unreadable")?
    config_case("team", "directory")?
}

test "team respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("team", "nested")?
    config_case("team", "preferred_bad")?
}

test "team runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("team", "project")?
    config_case("team", "project_over_auto")?
}

test "team uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("team", "cli")?
    config_case("team", "cli_reject")?
}

test "team runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("team", "auto")?
    config_case("team", "auto_pass")?
}

test "team cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("team", "missing_tool")?
}

test "team validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("team", "broken_override")?
}

test "team orders recipe before project including a blank CLI value" with fs, exec, env, net, async, rand {
    config_case("team", "recipe")?
    config_case("team", "recipe_reject")?
    config_case("team", "blank_cli")?
}

test "team distinguishes explicit opt in from an absent gate" with fs, exec, env, net, async, rand {
    config_case("team", "no_plan")?
    config_case("team", "opt_in")?
}

test "team never treats opt in as permission to ignore invalid settings or an explicit verifier" with fs, exec, env, net, async, rand {
    config_case("team", "broken_optout")?
    config_case("team", "explicit_optout")?
}

test "swarm stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("swarm", "invalid_limit")?
}

test "swarm rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("swarm", "malformed")?
    config_case("swarm", "unterminated")?
}

test "swarm rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("swarm", "boolean")?
    config_case("swarm", "blank")?
    config_case("swarm", "duplicate")?
}

test "swarm distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("swarm", "unreadable")?
    config_case("swarm", "directory")?
}

test "swarm respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("swarm", "nested")?
    config_case("swarm", "preferred_bad")?
}

test "swarm runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("swarm", "project")?
    config_case("swarm", "project_over_auto")?
}

test "swarm uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("swarm", "cli")?
    config_case("swarm", "cli_reject")?
}

test "swarm runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("swarm", "auto")?
    config_case("swarm", "auto_pass")?
}

test "swarm cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("swarm", "missing_tool")?
}

test "swarm validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("swarm", "broken_override")?
}

test "swarm resolves user config before discovery and after project" with fs, exec, env, net, async, rand {
    config_case("swarm", "user")?
    config_case("swarm", "user_project")?
}

test "swarm rejects an explicitly named missing config" with fs, exec, env, net, async, rand {
    config_case("swarm", "missing_config")?
}

test "direct stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("direct", "invalid_limit")?
}

test "direct rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("direct", "malformed")?
    config_case("direct", "unterminated")?
}

test "direct rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("direct", "boolean")?
    config_case("direct", "blank")?
    config_case("direct", "duplicate")?
}

test "direct distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("direct", "unreadable")?
    config_case("direct", "directory")?
}

test "direct respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("direct", "nested")?
    config_case("direct", "preferred_bad")?
}

test "direct runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("direct", "project")?
    config_case("direct", "project_over_auto")?
}

test "direct uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("direct", "cli")?
    config_case("direct", "cli_reject")?
}

test "direct runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("direct", "auto")?
    config_case("direct", "auto_pass")?
}

test "direct cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("direct", "missing_tool")?
}

test "direct validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("direct", "broken_override")?
}

test "direct resolves user config before discovery and after project" with fs, exec, env, net, async, rand {
    config_case("direct", "user")?
    config_case("direct", "user_project")?
}

test "direct rejects an explicitly named missing config" with fs, exec, env, net, async, rand {
    config_case("direct", "missing_config")?
}

test "repair stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("repair", "invalid_limit")?
}

test "repair rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("repair", "malformed")?
    config_case("repair", "unterminated")?
}

test "repair rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("repair", "boolean")?
    config_case("repair", "blank")?
    config_case("repair", "duplicate")?
}

test "repair distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("repair", "unreadable")?
    config_case("repair", "directory")?
}

test "repair respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("repair", "nested")?
    config_case("repair", "preferred_bad")?
}

test "repair runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("repair", "project")?
    config_case("repair", "project_over_auto")?
}

test "repair uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("repair", "cli")?
    config_case("repair", "cli_reject")?
}

test "repair runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("repair", "auto")?
    config_case("repair", "auto_pass")?
}

test "repair cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("repair", "missing_tool")?
}

test "repair validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("repair", "broken_override")?
}

test "prompt repair stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "invalid_limit")?
}

test "prompt repair rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "malformed")?
    config_case("prompt_repair", "unterminated")?
}

test "prompt repair rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "boolean")?
    config_case("prompt_repair", "blank")?
    config_case("prompt_repair", "duplicate")?
}

test "prompt repair distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "unreadable")?
    config_case("prompt_repair", "directory")?
}

test "prompt repair respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "nested")?
    config_case("prompt_repair", "preferred_bad")?
}

test "prompt repair runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "project")?
    config_case("prompt_repair", "project_over_auto")?
}

test "prompt repair uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "cli")?
    config_case("prompt_repair", "cli_reject")?
}

test "prompt repair runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "auto")?
    config_case("prompt_repair", "auto_pass")?
}

test "prompt repair cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "missing_tool")?
}

test "prompt repair validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "broken_override")?
}

test "prompt repair resolves user config before discovery and after project" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "user")?
    config_case("prompt_repair", "user_project")?
}

test "prompt repair rejects an explicitly named missing config" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "missing_config")?
}

test "swarm cannot integrate without an effective verifier" with fs, exec, env, net, async, rand {
    config_case("swarm", "no_plan")?
}

test "a direct session without a plan explicitly reports that verification was absent" with fs, exec, env, net, async, rand {
    config_case("direct", "no_direct")?
}

test "repair can use its scoring oracle when there is no separate verifier" with fs, exec, env, net, async, rand {
    config_case("repair", "only_oracle")?
}

test "opt in to missing verification does not suppress an applicable project command" with fs, exec, env, net, async, rand {
    config_case("team", "optout_project")?
}

priv fn scoring(kind: str) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/v536_score_{rand_u64()}"
    defer dispose(root)
    let dir = init_fixture(root, "")?
    let baseline = r#"{"score":1,"total":3,"holdout_score":1,"holdout_total":1,"passing_fixtures":["keep"],"clusters":[{"id":"patch","summary":"Update old","files":["old.txt"]}]}"#
    let good = r#"{"score":3,"total":3,"holdout_score":1,"holdout_total":1,"passing_fixtures":["keep","two","three"]}"#
    let mut candidate = good
    let mut extra = ""
    if kind == "lost" { candidate = good.replace("\"keep\"", "\"different\"") }
    if kind == "holdout" { candidate = good.replace("\"holdout_score\":1", "\"holdout_score\":0") }
    if kind == "total" { candidate = r#"{"score":2,"total":2,"holdout_score":1,"holdout_total":1,"passing_fixtures":["keep","two"]}"# }
    if kind == "reported" { candidate = good.replace("\"score\":3", "\"score\":3,\"regressed_count\":1") }
    if kind == "equal" { candidate = baseline }
    if kind == "bad_json" { candidate = "{\"score\":3" }
    if kind == "nonzero" { extra = "exit 7" }
    if kind == "dirty" { extra = "echo mutated >old.txt" }
    let script = f"if grep -qx after old.txt; then\npwd >>{root}/scored\necho '{candidate}'\n{extra}\nelse\necho '{baseline}'\nfi\n"
    fs_write_text(f"{root}/oracle", script)?
    let mut args = worker_args(root, dir, "repair", ["old.txt"], 2, "")?
    args.push("--verify-cmd")
    args.push(f"pwd >{root}/verified && grep -qx after old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let r = invoke(root, args, [batch([run_call("r", "echo after >old.txt")]), submit_reply()], "0022", r#"exec ./mage "$@""#, "20")?
    assert r.calls == 2
    let evaluated = fs_read_text(f"{root}/verified")?.trim()
    assert evaluated != "" and evaluated != dir
    assert fs_read_text(f"{root}/scored")?.lines()[0] == evaluated
    if kind == "good" {
        assert r.code == 0
        assert json_get_bool(r.out.trim(), "final_score_verified")?
        assert json_get_i64(r.out.trim(), "final_score")? == 3
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
    } else {
        assert r.code != 0
        unchanged(dir)?
        assert fs_read_text(f"{dir}/old.txt")? == "before\n"
        assert not r.out.contains("\"final_score\":3")
    }
    return Ok()
}

priv fn supervised(passes: bool) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/v536_supervised_{rand_u64()}"
    defer dispose(root)
    let dir = init_fixture(root, "echo committed >draft.txt")?
    let _ = checked(dir, "chmod 0640 old.txt\necho staged >draft.txt\ngit add draft.txt\necho human >draft.txt\necho scratch >loose.txt")?
    let index = checked(dir, "git write-tree")?
    let mut args = worker_args(root, dir, "direct", [], 3, "")?
    args.push("--verify")
    args.push(f"pwd >{root}/checked && grep -qx after old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let replacement = if passes { "after" } else { "incorrect" }
    let read = batch([call("r", "read", r#"{"path":"old.txt"}"#)])
    let edit = batch([call("e", "edit", f"{{\"path\":\"old.txt\",\"old_text\":\"before\",\"new_text\":\"{replacement}\"}}")])
    let r = invoke(root, args, [read, edit, submit_reply()], "0002", r#"exec ./mage "$@""#, "20")?
    assert r.calls == 3 and (r.code == 0) == passes
    assert fs_read_text(f"{root}/checked")?.trim() == dir
    let status = if passes { "passed" } else { "failed" }
    assert json_get_str(r.out.trim(), "verify_status")? == status
    assert checked(dir, "git rev-parse HEAD")? == checked(dir, "git rev-parse base")?
    assert checked(dir, "git write-tree")? == index
    assert checked(dir, "stat -c %a old.txt")? == "640"
    assert fs_read_text(f"{dir}/old.txt")? == replacement + "\n"
    assert fs_read_text(f"{dir}/draft.txt")? == "human\n"
    assert fs_read_text(f"{dir}/loose.txt")? == "scratch\n"
    return Ok()
}

test "supervised success preserves local drafts the index and file mode" with fs, exec, env, net, async, rand {
    supervised(true)?
}

test "supervised verification failure retains the edit without disturbing human work" with fs, exec, env, net, async, rand {
    supervised(false)?
}

test "repair accepts complete verified improvement" with fs, exec, env, net, async, rand {
    scoring("good")?
}

test "repair rejects a higher score missing a previously passing fixture" with fs, exec, env, net, async, rand {
    scoring("lost")?
}

test "repair rejects a higher score with a holdout regression" with fs, exec, env, net, async, rand {
    scoring("holdout")?
}

test "repair rejects a shrinking visible population" with fs, exec, env, net, async, rand {
    scoring("total")?
}

test "repair rejects an explicit regression despite a perfect score" with fs, exec, env, net, async, rand {
    scoring("reported")?
}

test "repair rejects a score tie without zero loss improvement" with fs, exec, env, net, async, rand {
    scoring("equal")?
}

test "repair rejects malformed scoring output" with fs, exec, env, net, async, rand {
    scoring("bad_json")?
}

test "repair rejects perfect output from a failing oracle" with fs, exec, env, net, async, rand {
    scoring("nonzero")?
}

test "repair does not promote after a scoring command modifies evaluated bytes" with fs, exec, env, net, async, rand {
    scoring("dirty")?
}

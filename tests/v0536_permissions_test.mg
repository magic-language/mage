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

priv fn permission_case(route: str, kind: str, mode: str, mask: str, linked: bool) -> Result<void, str> needs { fs, net, exec, env, async, rand } {
    let root = f"/tmp/v536_modes_{rand_u64()}"
    defer dispose(root)
    let mut setup = "mkdir -p reports inbox\n"
    if kind == "nested" {
        setup += "mkdir reports/inner\necho weekly >reports/inner/old.txt\n"
    } else if kind == "back" {
        setup += "echo weekly >inbox/old.txt\n"
    } else {
        setup += "echo weekly >reports/old.txt\n"
    }
    if kind == "sibling" { setup += "echo keep >reports/keep.txt\n" }
    if kind == "moveout" { setup += "echo keep >inbox/keep.txt\n" }
    if kind == "mixed" { setup += "echo local >settings\n" }
    if kind == "unexec" { setup += "chmod 0750 reports/old.txt\n" }
    let primary = init_fixture(root, setup)?
    let mut dir = primary
    if linked {
        dir = f"{root}/linked"
        let _ = checked(primary, f"git switch -qc parked\ngit worktree add -q {dir} main")?
    }
    let _ = checked(dir, f"mkdir -p reports\nchmod {mode} reports")?
    let mut owned = ["reports/old.txt", "reports/new.txt"]
    let mut cmd = "git mv reports/old.txt reports/new.txt"
    let mut predicate = "test ! -e reports/old.txt && grep -qx weekly reports/new.txt"
    let mut modes = f"test \"$(stat -c %a reports)\" = {mode}"
    let mut added = "reports/new.txt"
    if kind == "replace" {
        cmd = "rm reports/old.txt && echo monthly >reports/new.txt"
        predicate = "test ! -e reports/old.txt && grep -qx monthly reports/new.txt"
    } else if kind == "recreate" {
        cmd = "rm reports/old.txt && rmdir reports && mkdir reports && echo monthly >reports/new.txt"
        predicate = "test ! -e reports/old.txt && grep -qx monthly reports/new.txt"
    } else if kind == "nested" {
        let _ = checked(dir, "chmod 0710 reports/inner")?
        cmd = "git mv reports/inner/old.txt reports/inner/new.txt"
        owned = ["reports/inner/old.txt", "reports/inner/new.txt"]
        predicate = "test ! -e reports/inner/old.txt && grep -qx weekly reports/inner/new.txt"
        modes += " && test \"$(stat -c %a reports/inner)\" = 710"
        added = "reports/inner/new.txt"
    } else if kind == "moveout" {
        let _ = checked(dir, "chmod 0710 inbox")?
        cmd = "git mv reports/old.txt inbox/new.txt"
        owned = ["reports/old.txt", "inbox/new.txt"]
        predicate = "test ! -e reports/old.txt && grep -qx weekly inbox/new.txt"
        modes = f"test \"$(stat -c %a inbox)\" = 710 && (test ! -e reports || test \"$(stat -c %a reports)\" = {mode})"
        added = "inbox/new.txt"
    } else if kind == "back" {
        cmd = "mkdir -p reports && git mv inbox/old.txt reports/new.txt"
        owned = ["inbox/old.txt", "reports/new.txt"]
        predicate = "test ! -e inbox/old.txt && grep -qx weekly reports/new.txt"
    } else if kind == "new" {
        cmd = "mkdir reports/daily && echo weekly >reports/daily/new.txt && chmod +x reports/daily/new.txt"
        owned = ["reports/daily/new.txt"]
        predicate = "grep -qx weekly reports/old.txt && grep -qx weekly reports/daily/new.txt"
        modes += " && test \"$(stat -c %a reports/daily)\" = \"$dm\" && test \"$(stat -c %a reports/daily/new.txt)\" = \"$dm\""
        added = ""
    } else if kind == "mixed" {
        let _ = checked(dir, "chmod 0640 settings")?
        cmd += " && echo changed >settings && chmod +x settings"
        owned.push("settings")
        modes += " && test \"$(stat -c %a settings)\" = 750 && grep -qx changed settings"
    } else if kind == "sibling" {
        modes += " && grep -qx keep reports/keep.txt"
    } else if kind == "unexec" {
        let _ = checked(dir, "chmod 0750 reports/old.txt")?
        cmd = "chmod a-x reports/old.txt"
        owned = ["reports/old.txt"]
        predicate = "test ! -x reports/old.txt && grep -qx weekly reports/old.txt"
        modes += " && test \"$(stat -c %a reports/old.txt)\" = 640"
        added = ""
    } else if kind == "add" {
        cmd = "echo weekly >reports/new.txt"
        owned = ["reports/new.txt"]
        predicate = "grep -qx weekly reports/new.txt && grep -qx weekly reports/old.txt"
    } else if kind == "untouched" {
        let _ = checked(dir, "chmod 0600 reports/old.txt")?
        cmd = "echo weekly >reports/new.txt"
        predicate = "grep -qx weekly reports/new.txt"
        owned = ["reports/new.txt"]
        modes += " && test \"$(stat -c %a reports/old.txt)\" = 600"
    } else if kind == "deny" {
        modes = "test -n \"$(find reports -maxdepth 0 -perm -0010)\""
    }
    if added != "" { modes += f" && test \"$(stat -c %a {added})\" = \"$fm\"" }
    let defaults = r#"u=$(umask); fm=$(printf '%o' $((0666 & ~$u))); dm=$(printf '%o' $((0777 & ~$u)))"#
    let verify = f"{defaults}; echo \"$PWD\" >> {root}/checked; {predicate} && {modes}"
    oracle_script(root, predicate, owned)?
    let mut args = worker_args(root, dir, route, owned, 2, "")?
    args.push("--verify-cmd")
    args.push(verify)
    args.push("--trace")
    args.push(f"{root}/trace")
    let mut replies: [str] = []
    if route == "swarm" { replies.push(delegated(owned)) }
    replies.push(batch([run_call("r", cmd)]))
    replies.push(submit_reply())
    if route == "swarm" { replies.push(submit_reply()) }
    let r = invoke(root, args, replies, mask, r#"exec ./mage "$@""#, "20")?
    assert r.calls == replies.len()
    assert fs_read_text(f"{root}/trace")?.contains("\"tool\":\"submit\"")
    let observed = fs_read_text(f"{root}/checked")?.lines()
    assert observed.len() > 0 and observed[0] != dir
    if kind == "deny" {
        assert r.code != 0
        unchanged(dir)?
        assert checked(dir, "stat -c %a reports")? == mode
    } else {
        assert r.code == 0
        let _ = checked(dir, f"umask {mask}\n{defaults}\n{predicate} && {modes} || exit 1")?
        let _ = checked(dir, r#"
test "$(git rev-list --count --first-parent base..HEAD)" = 1
test "$(git rev-parse HEAD^1)" = "$(git rev-parse base)"
test -z "$(git status --porcelain)"
test ! -e "$(git rev-parse --git-common-dir)/mage-promotion-uncertain"
"#)?
    }
    if linked { unchanged(primary)? }
    return Ok()
}

test "team permissions when workers rename the last file" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "rename", "700", mask, false)?
        permission_case("team", "rename", "750", mask, false)?
    }
}

test "team permissions when workers replace the last file with unrelated bytes" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "replace", "700", mask, false)?
        permission_case("team", "replace", "750", mask, false)?
    }
}

test "team permissions when workers remove and recreate the directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "recreate", "700", mask, false)?
        permission_case("team", "recreate", "750", mask, false)?
    }
}

test "team permissions when workers rename through two private ancestors" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "nested", "700", mask, false)?
        permission_case("team", "nested", "750", mask, false)?
    }
}

test "team permissions when workers move the last file to a second private directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "moveout", "700", mask, false)?
        permission_case("team", "moveout", "750", mask, false)?
    }
}

test "team permissions when workers move a file back into an empty private directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "back", "700", mask, false)?
        permission_case("team", "back", "750", mask, false)?
    }
}

test "team permissions when workers add a fresh subdirectory and executable" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "new", "700", mask, false)?
        permission_case("team", "new", "750", mask, false)?
    }
}

test "team permissions when workers combine a rename with a restrictive executable change" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "mixed", "700", mask, false)?
        permission_case("team", "mixed", "750", mask, false)?
    }
}

test "team permissions when workers leave a tracked sibling in place" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "sibling", "700", mask, false)?
        permission_case("team", "sibling", "750", mask, false)?
    }
}

test "team permissions when workers check a private unchanged sibling" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "untouched", "700", mask, false)?
        permission_case("team", "untouched", "750", mask, false)?
    }
}

test "team permissions when workers reject missing group traversal before advancement" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "deny", "700", mask, false)?
    }
}

test "team uses the linked base owner for permissions" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "nested", "700", mask, true)?
        permission_case("team", "mixed", "750", mask, true)?
    }
}

test "swarm permissions when workers rename the last file" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "rename", "700", mask, false)?
        permission_case("swarm", "rename", "750", mask, false)?
    }
}

test "swarm permissions when workers replace the last file with unrelated bytes" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "replace", "700", mask, false)?
        permission_case("swarm", "replace", "750", mask, false)?
    }
}

test "swarm permissions when workers remove and recreate the directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "recreate", "700", mask, false)?
        permission_case("swarm", "recreate", "750", mask, false)?
    }
}

test "swarm permissions when workers rename through two private ancestors" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "nested", "700", mask, false)?
        permission_case("swarm", "nested", "750", mask, false)?
    }
}

test "swarm permissions when workers move the last file to a second private directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "moveout", "700", mask, false)?
        permission_case("swarm", "moveout", "750", mask, false)?
    }
}

test "swarm permissions when workers move a file back into an empty private directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "back", "700", mask, false)?
        permission_case("swarm", "back", "750", mask, false)?
    }
}

test "swarm permissions when workers add a fresh subdirectory and executable" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "new", "700", mask, false)?
        permission_case("swarm", "new", "750", mask, false)?
    }
}

test "swarm permissions when workers combine a rename with a restrictive executable change" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "mixed", "700", mask, false)?
        permission_case("swarm", "mixed", "750", mask, false)?
    }
}

test "swarm permissions when workers leave a tracked sibling in place" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "sibling", "700", mask, false)?
        permission_case("swarm", "sibling", "750", mask, false)?
    }
}

test "swarm permissions when workers check a private unchanged sibling" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "untouched", "700", mask, false)?
        permission_case("swarm", "untouched", "750", mask, false)?
    }
}

test "swarm permissions when workers reject missing group traversal before advancement" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "deny", "700", mask, false)?
    }
}

test "swarm uses the linked base owner for permissions" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "nested", "700", mask, true)?
        permission_case("swarm", "mixed", "750", mask, true)?
    }
}

test "repair permissions when workers rename the last file" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "rename", "700", mask, false)?
        permission_case("repair", "rename", "750", mask, false)?
    }
}

test "repair permissions when workers replace the last file with unrelated bytes" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "replace", "700", mask, false)?
        permission_case("repair", "replace", "750", mask, false)?
    }
}

test "repair permissions when workers remove and recreate the directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "recreate", "700", mask, false)?
        permission_case("repair", "recreate", "750", mask, false)?
    }
}

test "repair permissions when workers rename through two private ancestors" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "nested", "700", mask, false)?
        permission_case("repair", "nested", "750", mask, false)?
    }
}

test "repair permissions when workers move the last file to a second private directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "moveout", "700", mask, false)?
        permission_case("repair", "moveout", "750", mask, false)?
    }
}

test "repair permissions when workers move a file back into an empty private directory" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "back", "700", mask, false)?
        permission_case("repair", "back", "750", mask, false)?
    }
}

test "repair permissions when workers add a fresh subdirectory and executable" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "new", "700", mask, false)?
        permission_case("repair", "new", "750", mask, false)?
    }
}

test "repair permissions when workers combine a rename with a restrictive executable change" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "mixed", "700", mask, false)?
        permission_case("repair", "mixed", "750", mask, false)?
    }
}

test "repair permissions when workers leave a tracked sibling in place" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "sibling", "700", mask, false)?
        permission_case("repair", "sibling", "750", mask, false)?
    }
}

test "repair permissions when workers check a private unchanged sibling" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "untouched", "700", mask, false)?
        permission_case("repair", "untouched", "750", mask, false)?
    }
}

test "repair permissions when workers reject missing group traversal before advancement" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "deny", "700", mask, false)?
    }
}

test "repair uses the linked base owner for permissions" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "nested", "700", mask, true)?
        permission_case("repair", "mixed", "750", mask, true)?
    }
}

test "team checks new regular files with the active mask inside a private parent" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "add", "700", mask, false)?
        permission_case("team", "add", "750", mask, false)?
    }
}

test "team removes execute bits without erasing the preexisting read policy" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("team", "unexec", "700", mask, false)?
        permission_case("team", "unexec", "750", mask, false)?
    }
}

test "swarm checks new regular files with the active mask inside a private parent" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "add", "700", mask, false)?
        permission_case("swarm", "add", "750", mask, false)?
    }
}

test "swarm removes execute bits without erasing the preexisting read policy" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("swarm", "unexec", "700", mask, false)?
        permission_case("swarm", "unexec", "750", mask, false)?
    }
}

test "repair checks new regular files with the active mask inside a private parent" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "add", "700", mask, false)?
        permission_case("repair", "add", "750", mask, false)?
    }
}

test "repair removes execute bits without erasing the preexisting read policy" with fs, exec, env, net, async, rand {
    for mask in ["0002", "0022"] {
        permission_case("repair", "unexec", "700", mask, false)?
        permission_case("repair", "unexec", "750", mask, false)?
    }
}

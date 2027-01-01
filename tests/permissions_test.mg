import ../src/adapters
import ../src/billing
import ../src/budget
import ../src/config
import ../src/coordinator
import ../src/loop_guard
import ../src/main
import ../src/oracle
import ../src/provider
import ../src/refinery
import ../src/review
import ../src/tools
import ../src/trace
import ../src/wal
import ../src/watchdog
import ./support/promotion
import ./support/worker

test "adding public docs alongside a 0640 config keeps the verified modes" with fs, exec, rand, fake_clock(531000) {
    let dir = f"/tmp/newdocs_{rand_u64()}"
    fs_mkdir_all(dir)?
    let env: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("sh", ["-ec", r#"
git init -b main
git config user.name "Test User"
git config user.email "test@example.com"
echo limit=1 >service.conf
git add .
git commit -m base
git switch -c docs
echo limit=2 >service.conf
mkdir public
echo limit=2 >public/readme.md
git add .
git commit -m update
git switch main
chmod 0640 service.conf
"#], dir, env, "", 10000)?
    assert rc == 0
    let verify = r#"u=$(umask); fm=$(printf '%o' $((0666 & ~$u))); dm=$(printf '%o' $((0777 & ~$u))); grep -qx limit=2 service.conf && grep -qx limit=2 public/readme.md && test "$(stat -c %a public/readme.md)" = "$fm" && test "$(stat -c %a public)" = "$dm""#
    let res = integrate_branch_isolated(dir, "main", "docs", "docs", verify, 10000)?
    let (after, _, _) = exec_run_ex("sh", ["-c", verify], dir, env, "", 10000)?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert res.ok and res.verify_exit_code == 0
    assert after == 0
}

priv fn team_file_mode(dir: str) -> Result<str, str> needs { exec } {
    let env: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex("stat", ["-c", "%a", "check.sh"], dir, env, "", 5000)?
    if rc != 0 { return Err(err) }
    return Ok(out.trim())
}

test "editing an executable preserves its mode" with fs, exec, rand {
    let dir = f"/tmp/mage_team_script_{rand_u64()}"
    fs_mkdir_all(dir)?
    let path = f"{dir}/check.sh"
    let original = "#!/bin/sh\nexit 1\n"
    fs_write_text(path, original)?
    fs_chmod(path, 493)?
    let before = team_file_mode(dir)?
    let _ = tool_edit(dir, "check.sh", file_rev(original), "exit 1", "exit 0")?
    let edited = fs_read_text(path)?
    let after = team_file_mode(dir)?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert before == "755"
    assert edited == "#!/bin/sh\nexit 0\n"
    assert after == "755"
}

test "replacing an existing private file does not broaden read access" with fs, exec, rand {
    let dir = f"/tmp/mage_team_private_{rand_u64()}"
    fs_mkdir_all(dir)?
    let path = f"{dir}/check.sh"
    fs_write_text(path, "echo v1\n")?
    fs_chmod(path, 384)?
    let before = team_file_mode(dir)?
    let _ = tool_write(dir, "check.sh", file_rev("echo v1\n"), "echo v2\n")?
    let after = team_file_mode(dir)?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert before == "600"
    assert after == "600"
}

test "a successful promotion must satisfy the verified group job permissions" with fs, exec, rand, fake_clock(532001) {
    let dir = f"/tmp/group_job_{rand_u64()}"
    fs_mkdir_all(dir)?
    let env: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("sh", ["-ec", r#"
git init -b main
git config user.name "Test User"
git config user.email "test@example.com"
printf '#!/bin/sh\necho weekly\n' >report.sh
git add report.sh
git commit -m base
git switch -c job
chmod 0750 report.sh
git commit -am 'enable group job'
git switch main
chmod 0600 report.sh
"#], dir, env, "", 10000)?
    assert rc == 0
    let verify = r#"test "$(./report.sh)" = weekly && test -n "$(find report.sh -perm -0050)""#
    let res = integrate_branch_isolated(dir, "main", "job", "job", verify, 10000)?
    let (after, _, _) = exec_run_ex("sh", ["-c", verify], dir, env, "", 10000)?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert not res.ok or after == 0
}

test "parse_porcelain_paths skips known worker runtime files and preserves user .mage/spill paths" {
    let sample = " M src/math.mg\n?? .mage/trajectory.jsonl\n?? .mage/spill/step_1_c0.log\n?? .mage/spill/user.txt\n?? src/new_file.mg\nR  old.mg -> src/renamed.mg\n"
    let paths = parse_porcelain_paths(sample)
    assert paths.len() == 5
    assert paths[0] == "src/math.mg"
    assert paths[1] == ".mage/spill/user.txt"
    assert paths[2] == "src/new_file.mg"
    assert paths[3] == "old.mg"
    assert paths[4] == "src/renamed.mg"
}

priv fn team_group_executable_job_replies(server: i64) needs { net } {
    let change = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"r","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"chmod 0750 report.sh\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let done = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Enabled group job\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let mut first = true
    while true {
        let c = match http_accept(server) { Ok(v) => v, Err(_) => return }
        if http_req_path(c) == "/stop" {
            let _ = http_respond(c, 200, "application/json", "{}")
            return
        }
        let _ = http_respond(c, 200, "application/json", if first { change } else { done })
        first = false
    }
}

test "team must not promote a group job that fails its own verifier on main" with capture_io, fs, net, exec, env, fake_clock(533001), async, rand {
    let root = f"/tmp/team_job_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", root], "/tmp", 5000)
    let (rc, _, _) = exec_run_ex("sh", ["-ec", r#"
git init -q -b main
git config user.name "Test User"
git config user.email "test@example.com"
printf '#!/bin/sh\necho weekly\n' >report.sh
chmod 0600 report.sh
git add report.sh
git commit -qm base
git tag base
"#], dir, {}, "", 10000)?
    assert rc == 0
    let verify = r#"test "$(./report.sh)" = weekly && test -n "$(find report.sh -perm -0050)""#
    let recipe = f"{root}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"max_turns_per_worker\":2,\"budget_micro_usd\":500000,\"tasks\":[{{\"id\":\"job\",\"owned_files\":[\"report.sh\"],\"prompt\":\"Enable the group job with chmod 0750 report.sh\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let mut result: Result<i64, str> = Err("not run")
    scope {
        spawn team_group_executable_job_replies(server)
        result = cmd_team(["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--verify-cmd", verify, "--trace", f"{root}/trace"])
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    assert fs_read_text(f"{root}/trace")?.contains("\"tool\":\"submit\"")
    let (unchanged, _, _) = exec_run_ex("git", ["diff", "--quiet", "base", "HEAD"], dir, {}, "", 5000)?
    let (after, _, _) = exec_run_ex("sh", ["-c", verify], dir, {}, "", 5000)?
    assert (result.is_err() and unchanged == 0) or after == 0
}

priv fn team_parent_directory_job_replies(server: i64) needs { net } {
    let change = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"r","type":"function","function":{"name":"run","arguments":"{\"cmd\":\"chmod 0750 jobs jobs/report.sh\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let done = r#"{"choices":[{"finish_reason":"tool_calls","message":{"role":"assistant","tool_calls":[{"id":"s","type":"function","function":{"name":"submit","arguments":"{\"summary\":\"Enabled group job\"}"}}]}}],"usage":{"prompt_tokens":100,"completion_tokens":20}}"#
    let mut first = true
    while true {
        let c = match http_accept(server) { Ok(v) => v, Err(_) => return }
        if http_req_path(c) == "/stop" {
            let _ = http_respond(c, 200, "application/json", "{}")
            return
        }
        let _ = http_respond(c, 200, "application/json", if first { change } else { done })
        first = false
    }
}

test "the group must be able to traverse an existing job directory after promotion" with capture_io, fs, net, exec, env, fake_clock(534001), async, rand {
    let root = f"/tmp/nested_job_{rand_u64()}"
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", root], "/tmp", 5000)
    let (rc, _, _) = exec_run_ex("sh", ["-ec", r#"
git init -q -b main
git config user.name "Test User"
git config user.email "test@example.com"
mkdir -m 0700 jobs
printf '#!/bin/sh\necho weekly\n' >jobs/report.sh
chmod 0640 jobs/report.sh
git add jobs/report.sh
git commit -qm base
git tag base
"#], dir, {}, "", 10000)?
    assert rc == 0
    let verify = r#"test "$(./jobs/report.sh)" = weekly && test -n "$(find jobs -maxdepth 0 -perm -0010)" && test -n "$(find jobs/report.sh -perm -0050)""#
    let recipe = f"{root}/recipe.json"
    fs_write_text(recipe, f"{{\"repo_dir\":\"{dir}\",\"max_turns_per_worker\":2,\"budget_micro_usd\":500000,\"tasks\":[{{\"id\":\"job\",\"owned_files\":[\"jobs/report.sh\"],\"prompt\":\"Enable the group job with chmod 0750 jobs jobs/report.sh\"}}]}}")?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let mut result: Result<i64, str> = Err("not run")
    scope {
        spawn team_parent_directory_job_replies(server)
        result = cmd_team(["team", "--recipe", recipe, "--api-url", f"http://127.0.0.1:{port}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1", "--verify-cmd", verify, "--trace", f"{root}/trace"])
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    assert fs_read_text(f"{root}/trace")?.contains("\"tool\":\"submit\"")
    let (unchanged, _, _) = exec_run_ex("git", ["diff", "--quiet", "base", "HEAD"], dir, {}, "", 5000)?
    let (after, _, _) = exec_run_ex("sh", ["-c", verify], dir, {}, "", 5000)?
    assert (result.is_err() and unchanged == 0) or after == 0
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

priv fn permission_case(route: str, kind: str, mode: str, mask: str, linked: bool) -> Result<void, str> needs { fs, net, exec, env, async, rand } {
    let root = f"/tmp/scenario_modes_{rand_u64()}"
    defer fixture_dispose(root)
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
    let primary = fixture_init_fixture(root, setup)?
    let mut dir = primary
    if linked {
        dir = f"{root}/linked"
        let _ = fixture_checked(primary, f"git switch -qc parked\ngit worktree add -q {dir} main")?
    }
    let _ = fixture_checked(dir, f"mkdir -p reports\nchmod {mode} reports")?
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
        let _ = fixture_checked(dir, "chmod 0710 reports/inner")?
        cmd = "git mv reports/inner/old.txt reports/inner/new.txt"
        owned = ["reports/inner/old.txt", "reports/inner/new.txt"]
        predicate = "test ! -e reports/inner/old.txt && grep -qx weekly reports/inner/new.txt"
        modes += " && test \"$(stat -c %a reports/inner)\" = 710"
        added = "reports/inner/new.txt"
    } else if kind == "moveout" {
        let _ = fixture_checked(dir, "chmod 0710 inbox")?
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
        let _ = fixture_checked(dir, "chmod 0640 settings")?
        cmd += " && echo changed >settings && chmod +x settings"
        owned.push("settings")
        modes += " && test \"$(stat -c %a settings)\" = 750 && grep -qx changed settings"
    } else if kind == "sibling" {
        modes += " && grep -qx keep reports/keep.txt"
    } else if kind == "unexec" {
        let _ = fixture_checked(dir, "chmod 0750 reports/old.txt")?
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
        let _ = fixture_checked(dir, "chmod 0600 reports/old.txt")?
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
    fixture_oracle_script(root, predicate, owned)?
    let mut args = fixture_worker_args(root, dir, route, owned, 2, "")?
    args.push("--verify-cmd")
    args.push(verify)
    args.push("--trace")
    args.push(f"{root}/trace")
    let mut replies: [str] = []
    if route == "swarm" { replies.push(fixture_delegated(owned)) }
    replies.push(fixture_batch([fixture_run_call("r", cmd)]))
    replies.push(fixture_submit_reply())
    if route == "swarm" { replies.push(fixture_submit_reply()) }
    let r = invoke(root, args, replies, mask, r#"exec ./mage "$@""#, "20")?
    assert r.calls == replies.len()
    assert fs_read_text(f"{root}/trace")?.contains("\"tool\":\"submit\"")
    let observed = fs_read_text(f"{root}/checked")?.lines()
    assert observed.len() > 0 and observed[0] != dir
    if kind == "deny" {
        assert r.code != 0
        fixture_unchanged(dir)?
        assert fixture_checked(dir, "stat -c %a reports")? == mode
    } else {
        assert r.code == 0
        let _ = fixture_checked(dir, f"umask {mask}\n{defaults}\n{predicate} && {modes} || exit 1")?
        let _ = fixture_checked(dir, r#"
test "$(git rev-list --count --first-parent base..HEAD)" = 1
test "$(git rev-parse HEAD^1)" = "$(git rev-parse base)"
test -z "$(git status --porcelain)"
test ! -e "$(git rev-parse --git-common-dir)/mage-promotion-uncertain"
"#)?
    }
    if linked { fixture_unchanged(primary)? }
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

test "parse_porcelain_paths preserves both source and destination on staged rename" {
    let paths = parse_porcelain_paths("R  original.txt -> renamed.txt\n")
    assert paths.len() == 2
    assert paths[0] == "original.txt"
    assert paths[1] == "renamed.txt"
}

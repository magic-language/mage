import ../src/plugins

test "plugins scaffold compiles" {
    let reg = plugin_registry_empty()
    assert reg.tools.len() == 0
    assert reg.hooks.len() == 0
}

fn mk_repo(tag: str) -> str needs { fs } {
    let base = "/tmp/mage_plugins_test_" + tag
    let _ = fs_mkdir_all(base + "/.mage/tools")
    let _ = fs_mkdir_all(base + "/.mage/hooks")
    return base
}

fn write_file(path: str, text: str) needs { fs } {
    match fs_write_text(path, text) {
        Ok(x) => {
            let _ = x
        }
        Err(e) => {
            assert false
            let _ = e
        }
    }
}

test "load valid tool json and defaults" with fs {
    let repo = mk_repo("t1")
    write_file(repo + "/.mage/tools/b_tool.json", "{\"name\":\"echo_tool\",\"command\":\"/bin/echo\"}")
    write_file(repo + "/.mage/tools/a_tool.json", "{\"name\":\"alpha-tool\",\"description\":\"first\",\"command\":\"/bin/echo\",\"args\":[\"hi\"],\"timeout_ms\":50000,\"allow_mutation\":true}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 2
    assert reg.tools[0].name == "alpha-tool"
    assert reg.tools[1].name == "echo_tool"
    assert reg.tools[0].description == "first"
    assert reg.tools[0].args.len() == 1
    assert reg.tools[0].args[0] == "hi"
    assert reg.tools[0].timeout_ms == 50000
    assert reg.tools[0].allow_mutation
    assert reg.tools[1].timeout_ms == 15000
    assert not reg.tools[1].allow_mutation
    assert reg.tools[1].schema_json == "{\"type\":\"object\",\"properties\":{}}"
    assert reg.tools[1].source_path.ends_with("b_tool.json")
}

test "timeout clamped both ways" with fs {
    let repo = mk_repo("t2")
    write_file(repo + "/.mage/tools/low.json", "{\"name\":\"low\",\"command\":\"/bin/true\",\"timeout_ms\":5}")
    write_file(repo + "/.mage/tools/high.json", "{\"name\":\"high\",\"command\":\"/bin/true\",\"timeout_ms\":999999}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools[0].name == "high"
    assert reg.tools[0].timeout_ms == 120000
    assert reg.tools[1].name == "low"
    assert reg.tools[1].timeout_ms == 100
}

test "missing dirs load empty cleanly" with fs {
    let repo = "/tmp/mage_plugins_missing_t3"
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 0
    assert reg.hooks.len() == 0
}

test "reserved tool name rejected" with fs {
    let repo = mk_repo("t4")
    write_file(repo + "/.mage/tools/read.json", "{\"name\":\"read\",\"command\":\"/bin/true\"}")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "invalid tool name rejected" with fs {
    let repo = mk_repo("t5")
    write_file(repo + "/.mage/tools/bad.json", "{\"name\":\"bad name!\",\"command\":\"/bin/true\"}")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "malformed json rejected" with fs {
    let repo = mk_repo("t6")
    write_file(repo + "/.mage/tools/broken.json", "{\"name\":\"x\",")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "duplicate tool name rejected" with fs {
    let repo = mk_repo("t7")
    write_file(repo + "/.mage/tools/a.json", "{\"name\":\"dup\",\"command\":\"/bin/true\"}")
    write_file(repo + "/.mage/tools/b.json", "{\"name\":\"dup\",\"command\":\"/bin/true\"}")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "empty command rejected" with fs {
    let repo = mk_repo("t8")
    write_file(repo + "/.mage/tools/a.json", "{\"name\":\"nocmd\",\"command\":\"   \"}")
    let res = plugins_load_dir(repo)
    assert res.is_err()
}

test "valid hook load and invalid event rejected" with fs {
    let repo = mk_repo("t9")
    write_file(repo + "/.mage/hooks/h.json", "{\"event\":\"pre_tool\",\"name\":\"guard\",\"command\":\"/bin/true\",\"fail_closed\":true}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.hooks.len() == 1
    assert reg.hooks[0].name == "guard"
    assert reg.hooks[0].fail_closed
    let repo2 = mk_repo("t10")
    write_file(repo2 + "/.mage/hooks/bad.json", "{\"event\":\"unknown\",\"name\":\"x\",\"command\":\"/bin/true\"}")
    assert plugins_load_dir(repo2).is_err()
}

test "find tool and schema json" with fs {
    let repo = mk_repo("t11")
    write_file(repo + "/.mage/tools/a.json", "{\"name\":\"alpha\",\"description\":\"desc\",\"command\":\"/bin/echo\",\"schema\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let t = match plugins_find_tool(reg, "alpha") {
        Ok(x) => {
            x
        }
        Err(e) => {
            let _ = e
            assert false
            reg.tools[0]
        }
    }
    assert t.name == "alpha"
    assert plugins_find_tool(reg, "nope").is_err()
    let schema = plugins_tool_to_schema_json(t)
    assert json_valid(schema)
    assert schema.contains("\"type\":\"function\"")
    assert schema.contains("\"name\":\"alpha\"")
    assert schema.contains("\"description\":\"desc\"")
    assert schema.contains("\"parameters\":{\"type\":\"object\",\"properties\":{\"q\":{\"type\":\"string\"}}}}")
}

test "exec tool passes stdin and env" with fs, exec {
    let repo = mk_repo("t12")
    write_file(repo + "/.mage/tools/cat.json", "{\"name\":\"cat_tool\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"cat; echo; echo $MAGE_TOOL_NAME; echo $MAGE_REPO_DIR\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let t = match plugins_find_tool(reg, "cat_tool") {
        Ok(x) => {
            x
        }
        Err(e) => {
            let _ = e
            assert false
            reg.tools[0]
        }
    }
    let res = match plugins_exec_tool(t, "{\"x\":1}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            (false, e)
        }
    }
    assert res.0
    assert res.1.contains("{\"x\":1}")
    assert res.1.contains("cat_tool")
    assert res.1.contains(repo)
}

test "exec tool failure returns false" with fs, exec {
    let repo = mk_repo("t13")
    write_file(repo + "/.mage/tools/fail.json", "{\"name\":\"fail_tool\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo oops >&2; exit 3\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let t = reg.tools[0]
    let res = match plugins_exec_tool(t, "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            (true, e)
        }
    }
    assert not res.0
    assert res.1.contains("oops")
}

test "exec tool truncates large output" with fs, exec {
    let repo = mk_repo("t14")
    write_file(repo + "/.mage/tools/noisy.json", "{\"name\":\"noisy\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"i=0; while [ $i -lt 4000 ]; do printf 'abcdefghij'; i=$((i+1)); done\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let t = reg.tools[0]
    let res = match plugins_exec_tool(t, "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            (false, e)
        }
    }
    assert res.0
    assert res.1.ends_with("... (truncated)")
    assert res.1.len() <= 16400
    assert res.1.len() > 16300
}

test "hooks filter by event and report output" with fs, exec {
    let repo = mk_repo("t15")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"h1\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"cat; echo; echo $MAGE_HOOK_EVENT; echo $MAGE_HOOK_NAME\"]}")
    write_file(repo + "/.mage/hooks/b.json", "{\"event\":\"on_done\",\"name\":\"other\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo done\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "pre_tool", "{\"a\":2}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].hook_name == "h1"
    assert out[0].ok
    assert not out[0].blocked
    assert out[0].exit_code == 0
    assert out[0].stdout.contains("{\"a\":2}")
    assert out[0].stdout.contains("pre_tool")
    assert out[0].stdout.contains("h1")
    assert plugins_run_hooks(reg, "bogus", "{}", repo).is_err()
}

test "fail_closed hook blocks and stops remaining hooks" with fs, exec {
    let repo = mk_repo("t16")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"blocker\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo nope >&2; exit 7\"],\"fail_closed\":true}")
    write_file(repo + "/.mage/hooks/b.json", "{\"event\":\"pre_tool\",\"name\":\"after\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo after\"]}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].hook_name == "blocker"
    assert not out[0].ok
    assert out[0].blocked
    assert out[0].exit_code == 7
    assert out[0].stderr.contains("nope")
}

test "non fail_closed hook does not block" with fs, exec {
    let repo = mk_repo("t17")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"post_edit\",\"name\":\"warn\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"exit 2\"]}")
    write_file(repo + "/.mage/hooks/b.json", "{\"event\":\"post_edit\",\"name\":\"second\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "post_edit", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 2
    assert not out[0].ok
    assert not out[0].blocked
    assert out[1].ok
    assert out[1].hook_name == "second"
}

test "malformed tool does not drop valid tools or hooks" with fs, exec {
    let repo = mk_repo("t18")
    write_file(repo + "/.mage/tools/a_good.json", "{\"name\":\"good_tool\",\"command\":\"/bin/true\"}")
    write_file(repo + "/.mage/tools/b_broken.json", "{ not json at all")
    write_file(repo + "/.mage/tools/c_badname.json", "{\"name\":\"bad name!\",\"command\":\"/bin/true\"}")
    write_file(repo + "/.mage/tools/d_good.json", "{\"name\":\"second_tool\",\"command\":\"/bin/true\"}")
    write_file(repo + "/.mage/hooks/a_guard.json", "{\"event\":\"pre_tool\",\"name\":\"guard\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"echo no >&2; exit 5\"],\"fail_closed\":true}")
    write_file(repo + "/.mage/hooks/b_broken.json", "{\"event\":\"nope\",\"name\":\"x\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 2
    assert reg.tools[0].name == "good_tool"
    assert reg.tools[1].name == "second_tool"
    assert reg.hooks.len() == 1
    assert reg.hooks[0].name == "guard"
    assert reg.hooks[0].fail_closed
    let errs = plugins_registry_errors(reg)
    assert errs.len() == 3
    let joined = plugins_join_errors(errs)
    assert joined.contains("tools/b_broken.json")
    assert joined.contains("tools/c_badname.json")
    assert joined.contains("hooks/b_broken.json")
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].blocked
    assert out[0].exit_code == 5
    assert plugins_load_dir_strict(repo).is_err()
}

test "strict loader accepts clean repo and rejects dirty repo" with fs {
    let repo = mk_repo("t19")
    write_file(repo + "/.mage/tools/a.json", "{\"name\":\"clean_tool\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir_strict(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 1
    assert reg.errors.len() == 0
    let repo2 = mk_repo("t20")
    write_file(repo2 + "/.mage/tools/a.json", "{\"name\":\"clean_tool\",\"command\":\"/bin/true\"}")
    write_file(repo2 + "/.mage/tools/b.json", "{\"name\":\"clean_tool\",\"command\":\"/bin/true\"}")
    assert plugins_load_dir(repo2).is_err()
    write_file(repo2 + "/.mage/tools/b.json", "{\"name\":\"broken\",")
    assert plugins_load_dir_strict(repo2).is_err()
    let loose = match plugins_load_dir(repo2) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert loose.tools.len() == 1
    assert loose.errors.len() == 1
}

test "fail_closed hook blocks when the command cannot be executed" with fs, exec {
    let repo = mk_repo("t21")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"missing_bin\",\"command\":\"/nonexistent/mage_hook_binary_xyz\",\"fail_closed\":true}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.hooks.len() == 1
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].hook_name == "missing_bin"
    assert out[0].blocked
    assert not out[0].ok
    assert not out[0].ran
    assert out[0].err_msg.len() > 0
    assert out[0].stderr.len() > 0
    assert plugins_hook_block_reason(out[0]).contains("exec failed")
    assert plugins_hooks_have_fail_closed(reg, "pre_tool")
}

test "fail_closed hook blocks on timeout and reports it" with fs, exec {
    let repo = mk_repo("t22")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"slow_gate\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"sleep 3\"],\"timeout_ms\":100,\"fail_closed\":true}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].blocked
    assert not out[0].ok
    assert out[0].timed_out
    assert out[0].err_msg.contains("timed out")
    assert plugins_hook_block_reason(out[0]).contains("timed out")
}

test "exec failure without fail_closed never reports passed" with fs, exec {
    let repo = mk_repo("t23")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"post_edit\",\"name\":\"ghost\",\"command\":\"/nonexistent/mage_hook_binary_xyz\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let out = match plugins_run_hooks(reg, "post_edit", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert not out[0].ok
    assert not out[0].ran
    assert not out[0].blocked
    assert out[0].err_msg.len() > 0
}

test "malformed hook file never disables the remaining hook set" with fs, exec {
    let repo = mk_repo("t24")
    write_file(repo + "/.mage/hooks/a_broken.json", "{\"event\":\"pre_tool\",")
    write_file(repo + "/.mage/hooks/b_badtimeout.json", "{\"event\":\"pre_tool\",\"name\":\"badto\",\"command\":\"/bin/true\",\"timeout_ms\":\"soon\"}")
    write_file(repo + "/.mage/hooks/c_guard.json", "{\"event\":\"pre_tool\",\"name\":\"guard\",\"command\":\"/bin/sh\",\"args\":[\"-c\",\"exit 9\"],\"fail_closed\":true}")
    write_file(repo + "/.mage/hooks/d_badevent.json", "{\"event\":\"nope\",\"name\":\"x\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.hooks.len() == 1
    assert reg.hooks[0].name == "guard"
    assert reg.errors.len() >= 3
    let out = match plugins_run_hooks(reg, "pre_tool", "{}", repo) {
        Ok(v) => {
            v
        }
        Err(e) => {
            let _ = e
            assert false
            []
        }
    }
    assert out.len() == 1
    assert out[0].hook_name == "guard"
    assert out[0].blocked
    assert out[0].ran
    assert out[0].exit_code == 9
}

test "gate error reason blocks only when a fail_closed hook exists" with fs {
    let repo = mk_repo("t25")
    write_file(repo + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"open_gate\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert not plugins_hooks_have_fail_closed(reg, "pre_tool")
    assert plugins_gate_error_reason(reg, "pre_tool", "boom") == ""
    let repo2 = mk_repo("t26")
    write_file(repo2 + "/.mage/hooks/a.json", "{\"event\":\"pre_tool\",\"name\":\"closed_gate\",\"command\":\"/bin/true\",\"fail_closed\":true}")
    let reg2 = match plugins_load_dir(repo2) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    let reason = plugins_gate_error_reason(reg2, "pre_tool", "boom")
    assert reason.contains("hook_gate_error")
    assert reason.contains("boom")
}

test "plugin tool names colliding with builtins are rejected individually" with fs {
    let names = ["find_files", "outline", "lsp_info", "artifact", "list_dir", "job_start", "job_status", "job_logs", "job_kill", "job_list", "magic_check", "shell_open", "mcp__srv__tool"]
    let mut i = 0
    while i < names.len() {
        let n = names[i]
        assert plugins_is_reserved(n)
        assert plugins_name_collides_with_builtin(n)
        i = i + 1
    }
    assert not plugins_is_reserved("my_custom_tool")
    assert not plugins_name_collides_with_builtin("my_custom_tool")
    let repo = mk_repo("t27")
    let mut k = 0
    while k < names.len() {
        write_file(repo + "/.mage/tools/collide_" + f"{k}" + ".json", "{\"name\":\"" + names[k] + "\",\"command\":\"/bin/true\"}")
        k = k + 1
    }
    write_file(repo + "/.mage/tools/ok_tool.json", "{\"name\":\"ok_tool\",\"command\":\"/bin/true\"}")
    let reg = match plugins_load_dir(repo) {
        Ok(r) => {
            r
        }
        Err(e) => {
            let _ = e
            assert false
            plugin_registry_empty()
        }
    }
    assert reg.tools.len() == 1
    assert reg.tools[0].name == "ok_tool"
    assert reg.errors.len() == names.len()
    let mut m = 0
    while m < reg.errors.len() {
        assert reg.errors[m].contains("is reserved")
        m = m + 1
    }
    assert plugins_find_tool(reg, "outline").is_err()
    assert plugins_find_tool(reg, "job_start").is_err()
    assert plugins_load_dir_strict(repo).is_err()
}

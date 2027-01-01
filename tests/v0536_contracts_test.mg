import ../src/main

priv fn dispose(root: str) needs { exec } {
    let _ = exec_run("rm", ["-rf", "--", root], "/tmp", 5000)
}

priv fn evidence(code: i64, approved: bool, status: str) -> RevisionEvidence {
    return RevisionEvidence(task_id: "job", head_sha: "head", tree_sha: "tree", verify_cmd: "test -s src", verify_status: status, verify_passed: approved, verify_exit_code: code, checked_at_ms: 100)
}

test "verification evidence requires a zero process exit even when flags say passed" {
    assert evidence_matches_rev(evidence(0, true, "passed"), "head", "tree")
    for rc in [-1, 1, 124, 127, 137] {
        assert not evidence_matches_rev(evidence(rc, true, "passed"), "head", "tree")
    }
}

test "verification evidence cannot be reused across a ref or tree change" {
    let good = evidence(0, true, "passed")
    assert not evidence_matches_rev(good, "new-head", "tree")
    assert not evidence_matches_rev(good, "head", "new-tree")
    assert not evidence_matches_rev(good, "rev_error", "tree")
    assert not evidence_matches_rev(evidence(0, false, "passed"), "head", "tree")
    assert not evidence_matches_rev(evidence(0, true, "skipped"), "head", "tree")
}

test "a passed compiler envelope cannot contain a failed proof" {
    let bad = r#"{"ok":true,"proofs":[{"fn":"a","passed":true,"obligations":1},{"fn":"b","passed":false,"obligations":1}]}"#
    let (ok, _) = format_magic_check_json_with_source(bad, "", "")
    assert not ok
}

test "missing and broken compiler JSON cannot count as success" {
    for raw in ["", "{}", "{\"ok\":1}", "{\"ok\":true", "not JSON"] {
        let (ok, _) = format_magic_check_json_with_source(raw, "", "")
        assert not ok
    }
}

test "invalid verifier settings are distinguished from an absent setting" {
    assert parse_config_toml("").is_ok()
    for value in ["true", "false", "1", "[]", "{}", "\"\"", "'   '", "\"x\" \"y\"", "\"bad\\q\""] {
        assert parse_config_toml("default_verify_cmd = " + value).is_err()
    }
}

test "a quoted verifier preserves hash marks and shell punctuation through project overrides" with fs, exec, env, rand {
    let root = f"/tmp/v536_layers_{rand_u64()}"
    fs_mkdir_all(root)?
    defer dispose(root)
    let user = f"{root}/user"
    fs_write_text(user, "default_verify_cmd = 'false'\nmax_workers = 3\n")?
    fs_write_text(f"{root}/mage.toml", "[defaults]\ndefault_verify_cmd = 'test \"#\" = \"#\" && true'\n")?
    let cfg = load_mage_config_with_user(root, user)?
    assert cfg.default_verify_cmd == "test \"#\" = \"#\" && true" and cfg.max_workers == 3
    fs_write_text(f"{root}/mage.toml", "max_workers = 1\n")?
    assert load_mage_config_with_user(root, user)?.default_verify_cmd == "false"
}

test "a malformed selected project file never exposes a lower priority valid plan" with fs, env, exec, rand {
    let root = f"/tmp/v536_layers_{rand_u64()}"
    fs_mkdir_all(f"{root}/.mage")?
    defer dispose(root)
    fs_write_text(f"{root}/mage.toml", "default_verify_cmd = 'true'\n")?
    fs_write_text(f"{root}/.mage/config.toml", "default_verify_cmd = 'false'\n[routes.local]\ntimeout_ms = 0\n")?
    assert load_mage_config_with_user(root, "").is_err()
}

test "duplicate policy keys and integer overflow fail parsing without a wrapped limit" {
    assert parse_config_toml("default_verify_cmd = 'false'\ndefault_verify_cmd = 'true'\n").is_err()
    assert parse_config_toml("budget_micro_usd = 18446744073709551617\n").is_err()
    assert parse_config_toml("[mage]\nmax_workers = 18446744073709551617\n").is_err()
}

test "discovery reads scripts test from the scripts object only" with fs, exec, rand {
    let root = f"/tmp/v536_package_{rand_u64()}"
    fs_mkdir_all(root)?
    defer dispose(root)
    let path = f"{root}/package.json"
    fs_write_text(path, r#"{"metadata":{"test":"no test specified"},"scripts":{"test":"node unit.js"}}"#)?
    assert discover_verify_plan(root, "").command == "npm test"
    fs_write_text(path, r#"{"metadata":{"test":"node fake.js"},"scripts":{"build":"node build.js"}}"#)?
    assert not discover_verify_plan(root, "").has_verifier
    fs_write_text(path, r#"{"scripts":{"test":"node unit.js""#)?
    assert not discover_verify_plan(root, "").has_verifier
}

test "a failed verifier and a deadline cannot be represented as no plan" with fs, exec, env, rand, fake_clock(536016) {
    let root = f"/tmp/v536_verify_{rand_u64()}"
    fs_mkdir_all(root)?
    defer dispose(root)
    let plan = discover_verify_plan(root, "exit 13")
    assert run_verify_plan(root, plan).outcome == VerifyOutcome.Failed
    assert run_verify_plan_deadline(root, plan, now_ms()).outcome == VerifyOutcome.HardTimeout
    assert run_verify_plan(root, discover_verify_plan(root, "v536_nonexistent_verifier")).outcome == VerifyOutcome.ToolMissing
    assert run_verify_plan(root, discover_verify_plan(root, "")).outcome == VerifyOutcome.NoVerifier
}

priv fn spec(id: str, path: str) -> DelegateSpec {
    return DelegateSpec(task_id: id, role: "worker", prompt: "update", owned_files: [path], depends_on: [])
}

test "the planner and execution use identical normalization before testing ownership overlap" {
    let a = spec("a", "lib/x.txt")
    assert validate_disjoint_delegates([a, spec("b", "lib/x.txt.bak")]).is_ok()
    for path in ["./lib/x.txt", "lib/./x.txt", "lib/", "lib/./"] {
        assert is_path_owned_strict("lib/x.txt", [path], false)
        assert validate_disjoint_delegates([a, spec("b", path)]).is_err()
    }
}

test "delegated task ids cannot share a sanitized worktree name" {
    assert validate_disjoint_delegates([spec("job.1", "one"), spec("job_1", "two")]).is_err()
    assert validate_disjoint_delegates([spec("job", "one"), spec("job ", "two")]).is_err()
}

test "an empty or unresolvable assignment is refused before any worker launch" {
    for path in ["", "  ", ".", "lib/../file", "/absolute"] {
        assert validate_disjoint_delegates([spec("job", path)]).is_err()
    }
}

test "parallel team recipes reject two owners of the same effective path" {
    let raw = r#"{"max_workers":2,"tasks":[{"id":"a","prompt":"one","owned_files":["lib/"]},{"id":"b","prompt":"two","owned_files":["lib/./code.mg"]}]}"#
    assert parse_team_recipe(raw).is_err()
    assert parse_team_recipe(raw.replace("lib/./code.mg", "library/code.mg")).is_ok()
}

test "ownership decoding fails closed for incomplete name status records" {
    for record in ["R100\tnew.txt\n", "M\n", "R099\told.txt\t\n", "C080\told.txt\n", "invalid"] {
        assert verify_diff_name_status_ownership(record, ["old.txt", "new.txt"], false).is_err()
    }
}

test "a rename requires both endpoints including spaces and non ASCII names" {
    let record = "R100\tlib/before file.txt\tlib/après file.txt\n"
    assert verify_diff_name_status_ownership(record, ["lib/before file.txt"], false).is_err()
    assert verify_diff_name_status_ownership(record, ["lib/après file.txt"], false).is_err()
    assert verify_diff_name_status_ownership(record, ["lib/"], false).is_ok()
    assert verify_rename_contract_scope("R100\tlib/file.mg\tlib/types.mg\n").is_err()
    assert verify_rename_contract_scope("R100\tlib/contract.mg\tlib/file.mg\n").is_err()
}

test "relative file links are resolved against their actual directory" {
    assert not symlink_target_escapes_repo("src/link", "../README")
    assert not symlink_target_escapes_repo("src/nested/link", "../../README")
    assert symlink_target_escapes_repo("src/link", "../../README")
    assert symlink_target_escapes_repo("link", "/absolute")
}

test "direct stale revisions preserve the human edit and its mode across retries" with fs, exec, rand {
    let root = f"/tmp/v536_direct_{rand_u64()}"
    fs_mkdir_all(root)?
    defer dispose(root)
    let p = f"{root}/file"
    fs_write_text(p, "first\n")?
    fs_chmod(p, 416)?
    let rev = file_rev("first\n")
    fs_write_text(p, "human\n")?
    assert tool_edit(root, "file", rev, "first", "stale").is_err()
    assert tool_write(root, "file", rev, "stale\n").is_err()
    assert fs_read_text(p)? == "human\n"
    let _ = tool_edit(root, "file", file_rev("human\n"), "human", "accepted")?
    assert fs_read_text(p)? == "accepted\n"
    let (rc, mode, _) = exec_run_ex("stat", ["-c", "%a", p], root, {}, "", 5000)?
    assert rc == 0 and mode.trim() == "640"
}

test "a complete oracle score cannot conceal a negative regression count" {
    assert validate_oracle_exec_and_parse(0, r#"{"score":2,"total":2,"regressed_count":-1}"#, "").is_err()
}

test "an oracle may not double count passing fixtures or exceed its population" {
    for report in [r#"{"score":2,"total":2,"passing_fixtures":["a","a"]}"#, r#"{"score":1,"total":1,"passing_fixtures":["a","b"]}"#, r#"{"score":3,"total":2}"#, r#"{"score":1,"total":1,"holdout_score":2,"holdout_total":1}"#] {
        assert validate_oracle_exec_and_parse(0, report, "").is_err()
    }
}

test "a higher score cannot hide lost passing fixtures or holdout regressions" {
    let a = parse_oracle_report(r#"{"score":1,"total":3,"passing_fixtures":["a"],"holdout_score":1,"holdout_total":2}"#)?
    let b = parse_oracle_report(r#"{"score":2,"total":3,"passing_fixtures":["b","c"],"holdout_score":1,"holdout_total":2}"#)?
    let count = compute_effective_regressions(a, b)
    assert count >= 1
    assert not oracle_accept_merge(1, 2, 3, 3, 0, 0, 1, 1, 2, 2, count)
    assert not oracle_accept_merge(1, 2, 3, 3, 0, 0, 1, 0, 2, 2, 0)
    assert not oracle_accept_merge(1, 2, 3, 3, 0, 0, 1, 1, 2, 1, 0)
}

priv fn replay_collision(kind: str) -> Result<void, str> needs { fs, exec, rand } {
    let root = f"/tmp/v536_replay_{rand_u64()}"
    fs_mkdir_all(root)?
    defer dispose(root)
    let wal = f"{root}/events"
    let _ = wal_append_tool_started(wal, "one", "t", "write", "rev1", 1)?
    if kind == "run" or kind == "later" {
        let _ = wal_append_tool_completed(wal, "one", "t", "write", "rev1", "ok", 2)?
        let run = if kind == "run" { "two" } else { "one" }
        let _ = wal_append_tool_started(wal, run, "t", "write", "rev2", 3)?
    } else if kind == "wrong" {
        let _ = wal_append_tool_completed(wal, "one", "t", "read", "rev1", "ok", 2)?
    } else {
        let _ = fs_append_text(wal, "{\"phase\":\"completed\"")?
    }
    let pending = wal_pending_tool_calls(wal_read_events(wal)?)
    assert pending.len() == 1 and pending[0] == "t"
    return Ok()
}

test "a prior run cannot complete a new call with a reused id" with fs, exec, rand {
    replay_collision("run")?
}

test "a later start reopens the call even if its id was used earlier in the same run" with fs, exec, rand {
    replay_collision("later")?
}

test "a different tool completion cannot close an outstanding write" with fs, exec, rand {
    replay_collision("wrong")?
}

test "a torn completion leaves the pending start intact" with fs, exec, rand {
    replay_collision("torn")?
}

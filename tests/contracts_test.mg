import ../src/loop_guard
import ../src/main
import ../src/oracle
import ../src/review

test "safety checks load" {
    assert progress_guard_action(false, false, 0, 0, true) == "none"
    let bd = bound_diff_for_review_ex("hello", 49152)
    assert not bd.truncated
    assert is_path_owned_strict("src/a.mg", [], true)
}

test "is_path_owned_strict denies by default on empty owned_files unless unrestricted" {
    assert not is_path_owned_strict("src/a.mg", [], false)
    assert not is_path_owned_strict("src/a.mg", [], false)
    assert is_path_owned_strict("src/a.mg", [], true)
    assert is_path_owned_strict("src/deep/a.mg", [], true)
    assert not is_path_owned_strict("", [], true)
    assert not is_path_owned_strict("", [], false)
    assert not is_path_owned_strict("   ", [], true)
}

test "is_path_owned_strict rejects absolute, traversal, backslash, and NUL paths" {
    let owned = ["src/a.mg", "src/lib/"]
    assert not is_path_owned_strict("/etc/passwd", owned, false)
    assert not is_path_owned_strict("/etc/passwd", owned, true)
    assert not is_path_owned_strict("/src/a.mg", owned, true)
    assert not is_path_owned_strict("~/src/a.mg", owned, true)
    assert not is_path_owned_strict("src/../etc/passwd", owned, false)
    assert not is_path_owned_strict("src/../etc/passwd", owned, true)
    assert not is_path_owned_strict("../src/a.mg", owned, true)
    assert not is_path_owned_strict("src/..", owned, true)
    assert not is_path_owned_strict("src\\a.mg", owned, true)
    assert not is_path_owned_strict("src\\a.mg", [], true)
    let nul_path = json_get_str(r#"{"v":"src/a\u0000.mg"}"#, "v")?
    assert nul_path.len() == 9
    assert nul_path.byte_at(5) == 0
    assert not is_path_owned_strict(nul_path, [], true)
    assert not is_path_owned_strict(nul_path, owned, true)
}

test "is_path_owned_strict normalizes leading ./ and supports directory prefixes" {
    let owned = ["src/a.mg", "src/lib/"]
    assert is_path_owned_strict("src/a.mg", owned, false)
    assert is_path_owned_strict("./src/a.mg", owned, false)
    assert is_path_owned_strict("././src/a.mg", owned, false)
    assert is_path_owned_strict("src/lib/x.mg", owned, false)
    assert is_path_owned_strict("src/lib/deep/x.mg", owned, false)
    assert is_path_owned_strict("./src/lib/x.mg", owned, false)
    assert not is_path_owned_strict("src/b.mg", owned, false)
    assert not is_path_owned_strict("src/ab.mg", owned, false)
    assert not is_path_owned_strict("src/libextra/x.mg", owned, false)
    assert not is_path_owned_strict("src/lib", owned, false)
    assert not is_path_owned_strict("src/a.mg", [], false)
    assert not is_path_owned_strict("src/lib/x.mg", [], false)
    assert not is_path_owned_strict("src/a.mg", ["../evil.mg"], true)
}

test "filter_valid_clusters drops clusters emptied by contract-owner enforcement" {
    let only_contract = OracleCluster(
        id: "c1",
        summary: "touch contract only",
        files: ["src/types.mg"],
        diff_excerpt: "",
        allow_contract_edit: false
    )
    let mixed = OracleCluster(
        id: "c2",
        summary: "real work",
        files: ["src/types.mg", "src/a.mg"],
        diff_excerpt: "",
        allow_contract_edit: true
    )
    let second_contract = OracleCluster(
        id: "c3",
        summary: "second contract asker",
        files: ["src/types.mg", "src/b.mg"],
        diff_excerpt: "",
        allow_contract_edit: true
    )
    let strict = filter_valid_clusters([only_contract, mixed, second_contract], false)
    assert strict.len() == 2
    assert strict[0].id == "c2"
    assert strict[0].files.len() == 2
    assert strict[0].allow_contract_edit
    assert strict[1].id == "c3"
    assert not strict[1].allow_contract_edit
    assert strict[1].files.len() == 1
    assert strict[1].files[0] == "src/b.mg"

    let all_contract = filter_valid_clusters([only_contract], false)
    assert all_contract.len() == 0

    let relaxed = filter_valid_clusters([only_contract], true)
    assert relaxed.len() == 1
    assert relaxed[0].id == "c1"
    assert relaxed[0].files.len() == 0

    let two_contract_only = OracleCluster(
        id: "c4",
        summary: "second contract only",
        files: ["magic.toml"],
        diff_excerpt: "",
        allow_contract_edit: true
    )
    let dropped_second = filter_valid_clusters([only_contract, two_contract_only], false)
    assert dropped_second.len() == 1
    assert dropped_second[0].id == "c4"
    assert dropped_second[0].files.len() == 1
    assert dropped_second[0].files[0] == "magic.toml"
    let dropped_first = filter_valid_clusters([two_contract_only, only_contract], false)
    assert dropped_first.len() == 1
    assert dropped_first[0].id == "c4"
    let both_contract_only = filter_valid_clusters([two_contract_only, two_contract_only], false)
    assert both_contract_only.len() == 1
    assert both_contract_only[0].id == "c4"
}

test "validate_oracle_exec_and_parse rejects non-zero exit codes with snippet" {
    let ok_json = r#"{"score":2,"total":2,"holdout_score":1,"holdout_total":1,"passing_fixtures":["f1"]}"#
    let good = validate_oracle_exec_and_parse(0, ok_json, "")
    assert good.is_ok()
    let rep = good?
    assert rep.score == 2 and rep.total == 2

    let failed = validate_oracle_exec_and_parse(1, ok_json, "  boom: command not found  ")
    assert failed.is_err()
    match failed {
        Err(msg) {
            assert msg.contains("exit code 1")
            assert msg.contains("boom: command not found")
            assert not msg.contains("  boom")
        }
        Ok(_) {
            assert false
        }
    }

    let failed2 = validate_oracle_exec_and_parse(127, "stdout noise here", "")
    assert failed2.is_err()
    match failed2 {
        Err(msg2) {
            assert msg2.contains("exit code 127")
            assert msg2.contains("stdout noise here")
        }
        Ok(_) {
            assert false
        }
    }
    assert validate_oracle_exec_and_parse(2, ok_json, "err").is_err()
}

test "validate_oracle_exec_and_parse rejects inconsistent scores" {
    assert validate_oracle_exec_and_parse(0, r#"{"score":3,"total":2,"holdout_score":1,"holdout_total":1}"#, "").is_err()
    assert validate_oracle_exec_and_parse(0, r#"{"score":2,"total":2,"holdout_score":5,"holdout_total":2}"#, "").is_err()
    assert validate_oracle_exec_and_parse(0, r#"{"score":2,"total":2,"holdout_score":2,"holdout_total":2}"#, "").is_ok()
    assert validate_oracle_exec_and_parse(0, r#"{"score":0,"total":0,"holdout_score":0,"holdout_total":0}"#, "").is_err()
    assert validate_oracle_exec_and_parse(0, r#"{"score":5,"total":0,"holdout_score":0,"holdout_total":0}"#, "").is_err()
    assert validate_oracle_exec_and_parse(0, r#"{"score":1,"total":1,"holdout_score":4,"holdout_total":0}"#, "").is_err()
    assert validate_oracle_exec_and_parse(0, r#"{"score":1}"#, "").is_err()
    assert validate_oracle_exec_and_parse(0, "not a json report at all", "").is_err()
    assert validate_oracle_exec_and_parse(0, r#"{"score":-1,"total":2}"#, "").is_err()
}

test "bound_diff_for_review_ex reports accurate byte accounting" {
    let small = "diff --git a/x b/x\n+hello\n"
    let bd_small = bound_diff_for_review_ex(small, 49152)
    assert not bd_small.truncated
    assert not bd_small.partial_review
    assert bd_small.original_bytes == small.len()
    assert bd_small.kept_bytes == small.len()
    assert bd_small.omitted_bytes == 0
    assert bd_small.text == small

    let exact = "B".repeat(1000)
    let bd_exact = bound_diff_for_review_ex(exact, 1000)
    assert not bd_exact.truncated
    assert bd_exact.kept_bytes == 1000

    let big = "A".repeat(20000)
    let bd = bound_diff_for_review_ex(big, 12288)
    assert bd.truncated
    assert bd.partial_review
    assert bd.original_bytes == 20000
    assert bd.kept_bytes == 12288
    assert bd.omitted_bytes == 7712
    assert bd.kept_bytes + bd.omitted_bytes == bd.original_bytes
    assert bd.text.contains("truncated at 12KB")
    assert bd.text.len() < 12400

    let tiny_cap = bound_diff_for_review_ex(big, 10)
    assert tiny_cap.truncated
    assert tiny_cap.kept_bytes == 512
    assert tiny_cap.omitted_bytes == 20000 - 512
}

test "bound_diff_for_review keeps 12KB backward compatibility" {
    let big_diff = "A".repeat(20000)
    let bounded = bound_diff_for_review(big_diff, 12288)
    assert bounded.len() < 12400
    assert bounded.contains("truncated at 12KB")
    let unchanged = bound_diff_for_review("small diff", 12288)
    assert unchanged == "small diff"
}

test "build_peer_review_user_prompt_ex uses 48KB cap and warns on partial review" {
    let huge = "C".repeat(90000)
    let res = build_peer_review_user_prompt_ex("Fix the oracle", ["src/oracle.mg"], huge)
    let prompt = res.0
    let partial = res.1
    assert partial
    assert prompt.contains("[PARTIAL_REVIEW_WARNING]")
    assert prompt.contains("truncated at 48KB")
    assert prompt.contains("40848 bytes were omitted")
    assert prompt.contains("Fix the oracle")
    assert prompt.contains("src/oracle.mg")
    assert prompt.len() > 49152
    assert prompt.len() < 50000

    let small = build_peer_review_user_prompt_ex("Small task", ["src/loop_guard.mg"], "short diff body")
    assert not small.1
    assert not small.0.contains("[PARTIAL_REVIEW_WARNING]")
    assert small.0.contains("short diff body")
    assert small.0.contains("src/loop_guard.mg")

    let unrestricted = build_peer_review_user_prompt_ex("Task", [], "body")
    assert unrestricted.0.contains("(unrestricted)")
    assert not unrestricted.1

    let defaulted = build_peer_review_user_prompt("Task", ["src/review.mg"], huge)
    assert defaulted.contains("[PARTIAL_REVIEW_WARNING]")
    assert defaulted.contains("truncated at 48KB")
    assert defaulted.len() > 49152

    let mid = build_peer_review_user_prompt_ex("Task", ["src/review.mg"], "D".repeat(20000))
    assert not mid.1
    assert mid.0.contains("D".repeat(20000))
}

test "progress guard distinguishes soft_warn, hard_block, and none" {
    assert progress_guard_action(false, false, 0, 8, false) == "none"
    assert progress_guard_action(false, false, 0, 9, false) == "soft_warn"
    assert progress_guard_action(false, false, 0, 9, true) == "soft_warn"
    assert progress_guard_action(false, false, 0, 10, false) == "hard_block"
    assert progress_guard_action(false, false, 0, 10, true) == "soft_warn"
    assert progress_guard_action(true, true, 0, 9, false) == "none"
    assert progress_guard_action(true, true, 0, 9, true) == "none"
    assert progress_guard_action(true, false, 3, 6, false) == "none"
    assert progress_guard_action(true, false, 3, 7, false) == "soft_warn"
    assert progress_guard_action(true, false, 3, 8, false) == "hard_block"
    assert progress_guard_action(true, false, 3, 9, false) == "hard_block"
    assert progress_guard_action(true, false, 3, 9, true) == "soft_warn"
    assert progress_guard_action(true, false, 0, 0, true) == "none"
    assert progress_guard_action(true, false, 0, 3, false) == "none"
    assert progress_guard_action(true, false, 0, 4, false) == "soft_warn"
    assert progress_guard_action(true, false, 0, 4, true) == "soft_warn"
    assert progress_guard_action(true, false, 0, 5, false) == "hard_block"
    assert progress_guard_action(true, false, 0, 5, true) == "soft_warn"
    assert progress_guard_action(true, false, 0, 8, true) == "soft_warn"
    assert progress_guard_action(true, false, 0, 8, false) == "hard_block"

    assert should_soft_warn_progress(true, false, 0, 4)
    assert not should_soft_warn_progress(true, false, 0, 3)
    assert not should_soft_warn_progress(true, false, 0, 5)
    assert should_block_run_for_progress(true, false, 0, 5)
    assert not should_block_run_for_progress(true, false, 0, 4)
    assert should_soft_warn_progress(false, false, 0, 9)
    assert should_block_run_for_progress(false, false, 0, 10)
    assert not should_block_run_for_progress(false, false, 0, 9)
    assert not should_soft_warn_progress(true, true, 0, 4)
    assert not should_soft_warn_progress(true, false, 1, 4)
    assert should_soft_warn_progress(true, false, 1, 7)
    assert should_block_run_for_progress(true, false, 1, 8)
    assert not should_block_run_for_progress(true, false, 1, 7)

    assert is_verification_run_cmd("magic test", [])
    assert is_verification_run_cmd("timeout 30 magic test", [])
    assert is_verification_run_cmd("/usr/local/bin/cargo", ["test", "--all"])
    assert is_verification_run_cmd("pytest", ["-q"])
    assert is_verification_run_cmd("go test ./...", [])
    assert not is_verification_run_cmd("echo probe", [])
    assert not is_verification_run_cmd("magic test && echo sneaky", [])
    assert not is_verification_run_cmd("pytest; rm -rf /tmp/x", [])

    let warn = soft_progress_warn_message(4)
    assert warn.contains("progress_guard_warn")
    assert warn.contains("4 turns")
    assert warn.contains("advisory")
    assert warn.contains("not a block")
    assert progress_guard_message().contains("progress_guard:")
    assert progress_guard_message().contains("Start editing your owned files now; run unlocks after your first edit")
}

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
    let root = f"/tmp/scenario_layers_{rand_u64()}"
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
    let root = f"/tmp/scenario_layers_{rand_u64()}"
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
    let root = f"/tmp/scenario_package_{rand_u64()}"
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
    let root = f"/tmp/scenario_verify_{rand_u64()}"
    fs_mkdir_all(root)?
    defer dispose(root)
    let plan = discover_verify_plan(root, "exit 13")
    assert run_verify_plan(root, plan).outcome == VerifyOutcome.Failed
    assert run_verify_plan_deadline(root, plan, now_ms()).outcome == VerifyOutcome.HardTimeout
    assert run_verify_plan(root, discover_verify_plan(root, "scenario_nonexistent_verifier")).outcome == VerifyOutcome.ToolMissing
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
    let root = f"/tmp/scenario_direct_{rand_u64()}"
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
    let root = f"/tmp/scenario_replay_{rand_u64()}"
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

import ../src/adapters
import ../src/billing
import ../src/config
import ../src/main
import ../src/provider
import ../src/refinery
import ../src/tools
import ../src/trace
import ./support/promotion

test "clean merged worker removes its own ignored run log and checkout" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_owned_log_{rand_u64()}"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)
    let setup = r#"
set -eu
git init -q -b main repo
cd repo
git config user.name "Test User"
git config user.email "test@example.com"
echo .mage/ > .gitignore
git add .gitignore
git commit -qm base
git worktree add -q -b worker ../work
"#
    let (rc, _, err) = exec_run_ex("sh", ["-c", setup], dir, {}, "", 5000)?
    assert rc == 0
    let work = dir + "/work"
    let log = ".mage/spill/step_3_c0.log"
    let (code, _) = tool_run_ex(work, work + "/.mage/spill", 3, 0, "echo", ["passed"], 5000)?
    assert code == 0
    assert fs_read_text(work + "/" + log)?.contains("passed")
    let note = safe_cleanup_worker_worktree(dir + "/repo", work, "worker", true, false, Ok([]), [log], 0)
    let cleaned: Result<void, str> = if note == "" { Ok() } else { Err(note) }
    cleaned?
    assert not fs_exists(work)?
}

test "cleanup removes hash-verified run log but preserves tampered, pre-existing, and user spill files" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_owned_hash_{rand_u64()}"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)
    let setup = r#"
set -eu
git init -q -b main repo
cd repo
git config user.name "Test User"
git config user.email "test@example.com"
echo .mage/ > .gitignore
git add .gitignore
git commit -qm base
git worktree add -q -b w_clean ../w_clean
git worktree add -q -b w_tampered ../w_tampered
git worktree add -q -b w_pre ../w_pre
git worktree add -q -b w_user ../w_user
"#
    let (rc, _, _) = exec_run_ex("sh", ["-c", setup], dir, {}, "", 5000)?
    assert rc == 0

    let log = ".mage/spill/step_3_c0.log"

    let w_clean = dir + "/w_clean"
    let (c1, _) = tool_run_ex(w_clean, w_clean + "/.mage/spill", 3, 0, "echo", ["ok"], 5000)?
    assert c1 == 0
    let h1 = hash_file_bytes_sha256(w_clean + "/" + log)?
    let n1 = safe_cleanup_worker_worktree(dir + "/repo", w_clean, "w_clean", true, false, Ok([]), [f"{log}\n{h1}"], 0)
    assert n1 == ""
    assert not fs_exists(w_clean)?

    let w_tampered = dir + "/w_tampered"
    let (c2, _) = tool_run_ex(w_tampered, w_tampered + "/.mage/spill", 3, 0, "echo", ["ok"], 5000)?
    assert c2 == 0
    let h2 = hash_file_bytes_sha256(w_tampered + "/" + log)?
    fs_write_text(w_tampered + "/" + log, "user note\n")?
    let n2 = safe_cleanup_worker_worktree(dir + "/repo", w_tampered, "w_tampered", true, false, Ok([]), [f"{log}\n{h2}"], 0)
    assert n2.contains("additional data")
    assert fs_exists(w_tampered)?

    let w_pre = dir + "/w_pre"
    let (c3, _) = tool_run_ex(w_pre, w_pre + "/.mage/spill", 3, 0, "echo", ["ok"], 5000)?
    assert c3 == 0
    let h3 = hash_file_bytes_sha256(w_pre + "/" + log)?
    let n3 = safe_cleanup_worker_worktree(dir + "/repo", w_pre, "w_pre", true, false, Ok([log]), [f"{log}\n{h3}"], 0)
    assert n3.contains("additional data")
    assert fs_exists(w_pre)?

    let w_user = dir + "/w_user"
    fs_mkdir_all(w_user + "/.mage/spill")?
    fs_write_text(w_user + "/.mage/spill/notes.txt", "keep me\n")?
    let n4 = safe_cleanup_worker_worktree(dir + "/repo", w_user, "w_user", true, false, Ok([]), [".mage/spill/notes.txt"], 0)
    assert n4.contains("additional data")
    assert fs_exists(w_user)?
}

test "run preserves existing bytes at the next spill path" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_collision_{rand_u64()}"
    let spill = dir + "/.mage/spill"
    fs_mkdir_all(spill)?
    defer exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)
    let path = spill + "/step_3_c0.log"
    fs_write_text(path, "local diagnostic with my notes\n")?
    let (rc, out) = tool_run_ex(dir, spill, 3, 0, "echo", ["passed"], 5000)?
    assert rc == 0
    assert fs_read_text(path)? == "local diagnostic with my notes\n"
    assert out.contains("artifact=step_3_c0_n1.log")
    assert fs_read_text(spill + "/step_3_c0_n1.log")?.contains("passed")
    let err_res = tool_run_ex(dir, spill, 3, 0, "/nonexistent_mage_cmd_xyz", [], 5000)
    assert err_res.is_err()
    assert fs_read_text(path)? == "local diagnostic with my notes\n"
    assert fs_read_text(spill + "/step_3_c0_n1.log")?.contains("passed")
    assert fs_read_text(spill + "/step_3_c0_n2.log")?.contains("command_failed")
}

test "cleanup removes collision-suffixed owned log while preserving pre-existing spill log" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_collision_clean_{rand_u64()}"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)
    let setup = r#"
set -eu
git init -q -b main repo
cd repo
git config user.name "Test User"
git config user.email "test@example.com"
echo .mage/ > .gitignore
git add .gitignore
git commit -qm base
git worktree add -q -b w_col ../w_col
git worktree add -q -b w_col_only ../w_col_only
"#
    let (rc, _, _) = exec_run_ex("sh", ["-c", setup], dir, {}, "", 5000)?
    assert rc == 0

    let w_col = dir + "/w_col"
    fs_mkdir_all(w_col + "/.mage/spill")?
    let orig = w_col + "/.mage/spill/step_3_c0.log"
    fs_write_text(orig, "user annotation\n")?
    let (c1, out1) = tool_run_ex(w_col, w_col + "/.mage/spill", 3, 0, "echo", ["ok"], 5000)?
    assert c1 == 0
    assert fs_read_text(orig)? == "user annotation\n"
    assert out1.contains("artifact=step_3_c0_n1.log")
    let h1 = hash_file_bytes_sha256(w_col + "/.mage/spill/step_3_c0_n1.log")?
    let n1 = safe_cleanup_worker_worktree(dir + "/repo", w_col, "w_col", true, false, Ok([".mage/spill/step_3_c0.log"]), [f".mage/spill/step_3_c0_n1.log\n{h1}"], 0)
    assert n1.contains("additional data")
    assert fs_exists(w_col)?
    assert fs_read_text(orig)? == "user annotation\n"

    let w_col_only = dir + "/w_col_only"
    let (c2, _) = tool_run_ex(w_col_only, w_col_only + "/.mage/spill", 3, 0, "echo", ["first"], 5000)?
    assert c2 == 0
    let (c3, out3) = tool_run_ex(w_col_only, w_col_only + "/.mage/spill", 3, 0, "echo", ["second"], 5000)?
    assert c3 == 0
    assert out3.contains("artifact=step_3_c0_n1.log")
    let h2a = hash_file_bytes_sha256(w_col_only + "/.mage/spill/step_3_c0.log")?
    let h2b = hash_file_bytes_sha256(w_col_only + "/.mage/spill/step_3_c0_n1.log")?
    let n2 = safe_cleanup_worker_worktree(dir + "/repo", w_col_only, "w_col_only", true, false, Ok([]), [f".mage/spill/step_3_c0.log\n{h2a}", f".mage/spill/step_3_c0_n1.log\n{h2b}"], 0)
    assert n2 == ""
    assert not fs_exists(w_col_only)?
}

test "run returns command output when the spill directory is relative" with fs, exec, rand, fake_clock(1000) {
    let dir = f"./mage_relative_spill_{rand_u64()}"
    let spill = dir + "/.mage/spill"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", dir], ".", 5000)

    let (rc, out) = tool_run_ex(dir, spill, 3, 0, "echo", ["passed"], 5000)?
    assert rc == 0
    assert out.contains("artifact=step_3_c0.log")
    assert fs_read_text(spill + "/step_3_c0.log")? == "passed\n"
}

test "evidence_matches_rev rejects rev_error sentinels on both sides" {
    let err_ev = RevisionEvidence(
        task_id: "t1",
        tree_sha: "rev_error:hash_failed:foo.mg",
        head_sha: "rev_error",
        verify_cmd: "magic test",
        verify_status: "passed",
        verify_passed: true,
        verify_exit_code: 0,
        checked_at_ms: 100
    )
    assert not evidence_matches_rev(err_ev, "rev_error", "rev_error:hash_failed:foo.mg")
    assert not evidence_matches_rev(err_ev, "abc123", "tree123")
    let good_ev = RevisionEvidence(
        task_id: "t1",
        tree_sha: "tree123",
        head_sha: "abc123",
        verify_cmd: "magic test",
        verify_status: "passed",
        verify_passed: true,
        verify_exit_code: 0,
        checked_at_ms: 100
    )
    assert evidence_matches_rev(good_ev, "abc123", "tree123")
    assert not evidence_matches_rev(good_ev, "rev_error", "rev_error:hash_failed:foo.mg")
}

test "openai_stream_acc reassembles fragmented tool call args linearly" {
    let mut acc = openai_stream_acc_new()
    let c1 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"\"}}]}}]}"
    let c2 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"src/main.mg\\\",\\\"start\\\":1\"}}]}}]}"
    let c3 = "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\",\\\"end\\\":20}\"}}]},\"finish_reason\":\"tool_calls\"}]}"
    let _ = openai_stream_acc_feed(mut acc, c1)
    let _ = openai_stream_acc_feed(mut acc, c2)
    let _ = openai_stream_acc_feed(mut acc, c3)
    let _ = openai_stream_acc_feed(mut acc, "[DONE]")
    match openai_stream_acc_finish(acc, 10, 20, 30) {
        Ok(resp) {
            assert resp.tool_calls.len() == 1
            assert resp.tool_calls[0].id == "call_1"
            assert resp.tool_calls[0].name == "read"
            assert resp.tool_calls[0].input_json == "{\"path\":\"src/main.mg\",\"start\":1,\"end\":20}"
        }
        Err(_) {
            assert false
        }
    }
}

test "delegate reports the exact registered worktree after checkout timeout" with fs, exec, net, env, async, rand {
    let _ = check_deadline_delegate(false, true)?
}

test "worker cleanup preserves a clean tree held by an external FD or CWD" with fs, exec, fake_clock(1000), rand {
    check_open_worker("fd")?
    check_open_worker("cwd")?
}

test "worker cleanup preserves an expired worktree and removes 100 clean files within two seconds" with fs, exec, fake_clock(1000), rand {
    let scratch = f"/tmp/mage_worker_budget_{rand_u64()}"
    let repo = f"{scratch}/repo"
    let work = f"{scratch}/worker"
    let _ = deadline_test_repo(repo)?
    defer exec_run("rm", ["-rf", "--", scratch], "/tmp", 5000)
    for i in 0..100 { fs_write_text(f"{repo}/file_{i}", "tracked\n")? }
    let _ = deadline_test_git(repo, ["add", "."])?
    let _ = deadline_test_git(repo, ["commit", "-m", "100 files"])?
    let _ = deadline_test_git(repo, ["worktree", "add", "-b", "worker", work])?
    let expired = safe_cleanup_worker_worktree(repo, work, "worker", true, false, Ok([]), [], now_ms() - 1)
    assert expired.contains(f"worktree={work}]")
    assert expired.contains("deadline expired during worktree cleanup")
    assert fs_read_text(f"{work}/file_99")? == "tracked\n"
    let deadline = now_ms() + 2000
    let note = safe_cleanup_worker_worktree(repo, work, "worker", true, false, Ok([]), [], deadline)
    let clean: Result<void, str> = if note == "" { Ok() } else { Err(note) }
    clean?
    assert not fs_exists(work)?
    let registered = deadline_test_git(repo, ["worktree", "list", "--porcelain"])?
    assert not registered.contains(work)
    let branches = deadline_test_git(repo, ["branch", "--list", "worker"])?
    assert branches == ""
}

test "delegation reports the preserved integration worktree on merge success" with fs, exec, net, env, async, rand {
    let _ = check_deadline_delegate(true, false)?
}

test "repair reports the preserved integration worktree on merge success" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("preserve")?
}

test "team reports the preserved integration worktree on merge success" with fs, exec, net, env, async, rand {
    check_team_checkout("preserve")?
}

test "team reports worker cleanup timeout with the promoted ref and surviving quarantine" with fs, exec, net, env, async, rand {
    check_team_checkout("cleanup_timeout")?
}

test "team reports the quarantine when partial removal cannot be restored" with fs, exec, net, env, async, rand {
    check_team_checkout("cleanup_stranded")?
}

test "session includes preserved integration path on checkout timeout" with fs, exec, net, env, async, rand {
    check_delegation_session("timeout", true)?
}

test "delegate reports a worker cleanup timeout after promotion" with fs, exec, net, env, async, rand {
    check_delegation_session("cleanup_timeout", true)?
}

test "team reports a switched original worktree path" with fs, exec, net, env, async, rand {
    check_team_checkout("original_mismatch")?
}

test "team reports the stale path after a committed cleanup stalls" with fs, exec, net, env, async, rand {
    check_team_checkout("post_marker")?
}

test "delegate reports a switched original integration worktree path" with fs, exec, net, env, async, rand {
    check_delegation_session("original_mismatch", true)?
}

test "team reports a moved worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "worker", "registered")?
}

test "team reports a stale worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "worker", "filesystem")?
}

test "team reports a moved integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "integration", "registered")?
}

test "team reports a stale integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "integration", "filesystem")?
}

test "repair reports a moved worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "worker", "registered")?
}

test "repair reports a stale worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "worker", "filesystem")?
}

test "repair reports a moved integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "integration", "registered")?
}

test "repair reports a stale integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "integration", "filesystem")?
}

test "delegate reports a moved worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("delegate", "worker", "registered")?
}

test "delegate reports a stale worker registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("delegate", "worker", "filesystem")?
}

test "delegate reports a moved integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("delegate", "integration", "registered")?
}

test "delegate reports a stale integration registration" with fs, exec, net, env, async, rand {
    check_recovery_reporting("delegate", "integration", "filesystem")?
}

test "team removes the worker root when only integration survives" with fs, exec, net, env, async, rand {
    check_recovery_reporting("team", "integration", "ignored")?
}

test "repair removes the worker root when only integration survives" with fs, exec, net, env, async, rand {
    check_recovery_reporting("repair", "integration", "ignored")?
}

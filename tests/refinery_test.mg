import ../src/refinery
import ../src/oracle

priv fn tgit(dir: str, git_args: [str], timeout_ms: i64) -> Result<(i64, str, str), str> needs { exec } {
    let env_map: Map<str, str> = {}
    return exec_run_ex("git", git_args, dir, env_map, "", timeout_ms)
}

priv fn tgit_ok(dir: str, git_args: [str], timeout_ms: i64) -> Result<str, str> needs { exec } {
    let (rc, out, err) = tgit(dir, git_args, timeout_ms)?
    if rc != 0 {
        return Err(f"git {git_args[0]} failed (rc={rc}): {err.trim()}")
    }
    return Ok(out.trim())
}

priv fn init_test_repo(dir: str) -> Result<void, str> needs { fs, exec } {
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/base.txt", "base\n")?
    let _ = tgit(dir, ["init"], 15000)?
    let _ = tgit(dir, ["config", "user.name", "test"], 10000)?
    let _ = tgit(dir, ["config", "user.email", "test@local"], 10000)?
    let _ = tgit(dir, ["add", "base.txt"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "base"], 15000)?
    let _ = tgit(dir, ["checkout", "-b", "worker"], 15000)?
    fs_write_text(f"{dir}/worker.txt", "worker change\n")?
    let _ = tgit(dir, ["add", "worker.txt"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "worker commit"], 15000)?
    let _ = tgit(dir, ["checkout", "master"], 15000)?
    return Ok()
}

test "refinery scaffold compiles" {
    let ev = RevisionEvidence(
        task_id: "t1",
        tree_sha: "tree123",
        head_sha: "head123",
        verify_cmd: "true",
        verify_status: "passed",
        verify_passed: true,
        verify_exit_code: 0,
        checked_at_ms: 1000
    )
    assert evidence_matches_rev(ev, "head123", "tree123")
    assert not evidence_matches_rev(ev, "other", "tree123")
    assert not evidence_matches_rev(ev, "head123", "othertree")
    let ev_bad = RevisionEvidence(
        task_id: "t1",
        tree_sha: "tree123",
        head_sha: "head123",
        verify_cmd: "false",
        verify_status: "failed",
        verify_passed: false,
        verify_exit_code: 1,
        checked_at_ms: 1000
    )
    assert not evidence_matches_rev(ev_bad, "head123", "tree123")
    let ev_unverified = RevisionEvidence(
        task_id: "t1",
        tree_sha: "tree123",
        head_sha: "head123",
        verify_cmd: "",
        verify_status: "unverified",
        verify_passed: false,
        verify_exit_code: -1,
        checked_at_ms: 1000
    )
    assert not evidence_matches_rev(ev_unverified, "head123", "tree123")
}

test "isolated merge succeeds, verifies, advances base branch and cleans up" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_ok_{rand_u64()}"
    init_test_repo(dir)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    let worker_sha = tgit_ok(dir, ["rev-parse", "refs/heads/worker"], 10000)?
    assert worker_sha != head_before

    let res = integrate_branch_isolated(dir, "master", "worker", "task_ok", "test -f worker.txt", 60000)?
    assert res.ok
    assert res.failure_phase == ""
    assert res.error_msg == ""
    assert res.conflicts == 0
    assert res.verify_exit_code == 0
    assert res.merged_sha != ""
    assert res.tree_sha != ""
    assert res.merged_sha != head_before
    assert res.evidence.verify_passed
    assert res.evidence.task_id == "task_ok"
    assert res.evidence.head_sha == res.merged_sha
    assert res.evidence.tree_sha == res.tree_sha
    assert evidence_matches_rev(res.evidence, res.merged_sha, res.tree_sha)
    assert res.verify_output == ""

    let head_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert head_after == res.merged_sha
    assert head_after != head_before
    let tree_now = tgit_ok(dir, ["rev-parse", "refs/heads/master^{tree}"], 10000)?
    assert tree_now == res.tree_sha
    assert evidence_matches_rev(res.evidence, head_after, tree_now)
    assert fs_exists(f"{dir}/worker.txt")?

    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "failing verify leaves base branch untouched and cleans up" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_verify_{rand_u64()}"
    init_test_repo(dir)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?

    let res = integrate_branch_isolated(dir, "master", "worker", "task_vfail", "exit 3", 60000)?
    assert not res.ok
    assert res.failure_phase == "verify_failed"
    assert res.verify_exit_code == 3
    assert res.conflicts == 0
    assert res.merged_sha != ""
    assert not res.evidence.verify_passed
    assert res.evidence.verify_exit_code == 3
    assert not evidence_matches_rev(res.evidence, res.merged_sha, res.tree_sha)

    let head_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert head_after == head_before
    assert fs_exists(f"{dir}/worker.txt")? == false
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "merge conflict reports conflicted files and leaves base branch untouched" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_conflict_{rand_u64()}"
    init_test_repo(dir)?
    let _ = tgit(dir, ["checkout", "-b", "conflict_worker"], 15000)?
    fs_write_text(f"{dir}/base.txt", "conflicting content\n")?
    let _ = tgit(dir, ["add", "base.txt"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "conflict side"], 15000)?
    let _ = tgit(dir, ["checkout", "master"], 15000)?
    fs_write_text(f"{dir}/base.txt", "master side content\n")?
    let _ = tgit(dir, ["add", "base.txt"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "master side"], 15000)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?

    let res = integrate_branch_isolated(dir, "master", "conflict_worker", "task_conflict", "true", 60000)?
    assert not res.ok
    assert res.failure_phase == "merge_conflict"
    assert res.conflicts >= 1
    assert res.error_msg.starts_with("merge_conflict")
    assert not res.evidence.verify_passed
    assert res.merged_sha == ""

    let head_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert head_after == head_before
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "integration worktree create and cleanup are isolated and idempotent" with fs, exec, rand {
    let dir = f"/tmp/mage_test_rf_wt_{rand_u64()}"
    init_test_repo(dir)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    let iw = create_integration_worktree(dir, "master", "run_iso")?
    assert iw.repo_dir == dir
    assert iw.base_branch == "master"
    assert iw.base_sha == head_before
    assert iw.worktree_path.starts_with("/tmp/mage_refinery_run_iso_")
    assert iw.temp_branch.starts_with("mage/integrate/run_iso_")
    assert fs_exists(iw.worktree_path)?
    assert fs_exists(f"{iw.worktree_path}/base.txt")?
    let wt_head = tgit_ok(iw.worktree_path, ["rev-parse", "HEAD"], 10000)?
    assert wt_head == head_before
    let repo_head = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    assert repo_head == head_before
    let repo_status = tgit_ok(dir, ["status", "--porcelain"], 10000)?
    assert repo_status == ""

    fs_write_text(f"{iw.worktree_path}/scratch.txt", "isolated\n")?
    assert not fs_exists(f"{dir}/scratch.txt")?

    cleanup_integration_worktree(iw)?
    assert not fs_exists(iw.worktree_path)?
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
    cleanup_integration_worktree(iw)?
    assert not fs_exists(iw.worktree_path)?
    let repo_head_after = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    assert repo_head_after == head_before
    assert repo_head_after == head_before
}

test "dirty base working tree is refused without clobbering user edits" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_dirty_{rand_u64()}"
    init_test_repo(dir)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    fs_write_text(f"{dir}/base.txt", "user uncommitted edit\n")?

    let res = integrate_branch_isolated(dir, "master", "worker", "task_dirty", "true", 60000)?
    assert not res.ok
    assert res.failure_phase == "base_dirty"
    assert res.merged_sha != ""
    assert res.error_msg.starts_with("base_dirty")

    let head_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert head_after == head_before
    let content = fs_read_text(f"{dir}/base.txt")?
    assert content.contains("user uncommitted edit")
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "base branch advances via update-ref when another branch is checked out" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_other_{rand_u64()}"
    init_test_repo(dir)?
    let _ = tgit(dir, ["checkout", "-b", "user_feature"], 15000)?
    fs_write_text(f"{dir}/feature.txt", "feature work\n")?
    let _ = tgit(dir, ["add", "feature.txt"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "feature commit"], 15000)?
    let feature_head = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    let base_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?

    let res = integrate_branch_isolated(dir, "master", "worker", "task_other", "test -f worker.txt", 60000)?
    assert res.ok
    assert res.failure_phase == ""
    assert res.merged_sha != base_before

    let base_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert base_after == res.merged_sha
    let feature_head_after = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    assert feature_head_after == feature_head
    let current_ref = tgit_ok(dir, ["symbolic-ref", "--short", "HEAD"], 10000)?
    assert current_ref == "user_feature"
    assert fs_exists(f"{dir}/feature.txt")?
    assert not fs_exists(f"{dir}/worker.txt")?
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "clean linked worktree owning base branch is fast-forwarded on promotion" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_lwt_clean_{rand_u64()}"
    init_test_repo(dir)?
    let owner = f"/tmp/mage_test_rf_owner_clean_{rand_u64()}"
    let _ = tgit_ok(dir, ["checkout", "-b", "dev_main"], 15000)?
    let _ = tgit_ok(dir, ["worktree", "add", owner, "master"], 30000)?
    let base_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    let owner_head_before = tgit_ok(owner, ["rev-parse", "HEAD"], 10000)?
    assert owner_head_before == base_before
    let current_ref = tgit_ok(dir, ["symbolic-ref", "--short", "HEAD"], 10000)?
    assert current_ref == "dev_main"
    let dev_head_before = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    assert dev_head_before == base_before

    let res = integrate_branch_isolated(dir, "master", "worker", "task_lwt_clean", "test -f worker.txt", 60000)?
    assert res.ok
    assert res.failure_phase == ""
    assert res.error_msg == ""
    assert res.merged_sha != base_before

    let base_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert base_after == res.merged_sha
    let owner_head_after = tgit_ok(owner, ["rev-parse", "HEAD"], 10000)?
    assert owner_head_after == res.merged_sha
    assert fs_exists(f"{owner}/worker.txt")?
    let owner_status = tgit_ok(owner, ["status", "--porcelain"], 10000)?
    assert owner_status == ""

    let dev_ref_after = tgit_ok(dir, ["symbolic-ref", "--short", "HEAD"], 10000)?
    assert dev_ref_after == "dev_main"
    let dev_head_after = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    assert dev_head_after == dev_head_before
    assert not fs_exists(f"{dir}/worker.txt")?

    let _ = tgit(dir, ["worktree", "remove", "--force", owner], 30000)?
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "dirty linked worktree owning base branch rejects promotion" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_lwt_dirty_{rand_u64()}"
    init_test_repo(dir)?
    let owner = f"/tmp/mage_test_rf_owner_dirty_{rand_u64()}"
    let _ = tgit_ok(dir, ["checkout", "-b", "dev_dirty"], 15000)?
    let _ = tgit_ok(dir, ["worktree", "add", owner, "master"], 30000)?
    let base_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    fs_write_text(f"{owner}/base.txt", "owner uncommitted edit\n")?

    let res = integrate_branch_isolated(dir, "master", "worker", "task_lwt_dirty", "true", 60000)?
    assert not res.ok
    assert res.failure_phase == "base_dirty"
    assert res.error_msg.starts_with("base_dirty")
    assert res.merged_sha != ""
    assert res.conflicts == 0

    let base_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert base_after == base_before
    let owner_head_after = tgit_ok(owner, ["rev-parse", "HEAD"], 10000)?
    assert owner_head_after == base_before
    let owner_content = fs_read_text(f"{owner}/base.txt")?
    assert owner_content.contains("owner uncommitted edit")
    assert not fs_exists(f"{owner}/worker.txt")?
    let dev_ref_after = tgit_ok(dir, ["symbolic-ref", "--short", "HEAD"], 10000)?
    assert dev_ref_after == "dev_dirty"

    let _ = tgit(dir, ["worktree", "remove", "--force", owner], 30000)?
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "unmodified baseline and failed test runs cannot replace a verified checkpoint" {
    assert checkpoint_is_verified(17, true, 4)
    assert not checkpoint_is_verified(0, false, 0)
    assert not checkpoint_is_verified(-1, false, 3)
    assert checkpoint_is_verified(-1, true, 3)
    assert not checkpoint_is_verified(17, true, 0)

    assert not should_replace_best(17, true, 4, 17, true, 0)
    assert not should_replace_best(17, true, 4, 0, false, 0)
    assert not should_replace_best(17, true, 4, -1, false, 0)
    assert should_replace_best(-1, false, 0, 17, false, 1)
    assert should_replace_best(17, true, 4, 18, true, 4)
    assert not should_replace_best(17, true, 4, 12, false, 6)
    assert partial_progress_beats(0, false, 1, 0, true, 1)
    assert reflect_checkpoint_score(1, true, 1) > reflect_checkpoint_score(1, false, 1)

    assert not is_better_checkpoint(17, true, 4, 17, true, 0)
    assert not is_better_checkpoint(17, true, 4, 0, false, 0)
    assert is_better_checkpoint(17, true, 4, 18, false, 4)

    let verified = BestCheckpoint(
        best_turn: 4,
        best_mutations: 4,
        best_test_pass_count: 17,
        best_check_ok: true,
        best_commit_sha: "sha_good",
        updated_at_ms: 100
    )
    let baseline = BestCheckpoint(
        best_turn: 1,
        best_mutations: 0,
        best_test_pass_count: 0,
        best_check_ok: true,
        best_commit_sha: "",
        updated_at_ms: 50
    )
    let failed_run = BestCheckpoint(
        best_turn: 6,
        best_mutations: 5,
        best_test_pass_count: 0,
        best_check_ok: false,
        best_commit_sha: "sha_bad",
        updated_at_ms: 200
    )
    assert checkpoint_is_eligible(verified)
    assert not checkpoint_is_eligible(baseline)
    assert not checkpoint_is_eligible(failed_run)
    assert not should_replace_best_checkpoint(verified, baseline)
    assert not should_replace_best_checkpoint(verified, failed_run)
    assert should_replace_best_checkpoint(baseline, verified)
    assert should_replace_best_checkpoint(failed_run, verified)
}

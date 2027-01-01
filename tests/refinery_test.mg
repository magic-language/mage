import ../src/adapters
import ../src/billing
import ../src/config
import ../src/main
import ../src/oracle
import ../src/provider
import ../src/refinery
import ../src/tools
import ../src/trace
import ./support/promotion
import ./support/worker
import ./support/workflow

priv fn checked(dir: str, cmd: str) -> Result<str, str> needs { exec } {
    let env: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex("sh", ["-ec", cmd], dir, env, "", 10000)?
    if rc != 0 { return Err(err) }
    return Ok(out.trim())
}

priv fn fixture(mode: i64) -> Result<IntegrationWorktree, str> needs { fs, exec, clock, rand } {
    let dir = f"/tmp/service_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/service.conf", "limit=1\n")?
    fs_chmod(f"{dir}/service.conf", mode)?
    let _ = checked(dir, r#"
git init -b main
git config user.name "Test User"
git config user.email "test@example.com"
git add service.conf
git commit -m base
"#)?
    return create_integration_worktree(dir, "main", "service")
}

priv fn finish(iw: IntegrationWorktree) -> Result<void, str> needs { fs, exec, rand } {
    let _ = cleanup_integration_worktree(iw)?
    let _ = exec_run("rm", ["-r", "--", iw.repo_dir], "/tmp", 5000)?
    return Ok()
}

test "promoting a config change retains group read on a 0640 file" with fs, exec, rand, fake_clock(530001) {
    let iw = fixture(416)?
    let before = checked(iw.repo_dir, "stat -c %a service.conf")?
    let _ = checked(iw.worktree_path, "echo limit=2 >service.conf && git commit -am update")?
    let head = checked(iw.worktree_path, "git rev-parse HEAD")?
    let tree = checked(iw.worktree_path, "git rev-parse HEAD^{tree}")?
    promote_integration_commit(iw, head, tree)?
    let content = fs_read_text(f"{iw.repo_dir}/service.conf")?
    let after = checked(iw.repo_dir, "stat -c %a service.conf")?
    finish(iw)?
    assert before == "640" and content == "limit=2\n"
    assert after == "640"
}

test "a temporary integration checkout keeps a private file private" with fs, exec, rand, fake_clock(530002) {
    let iw = fixture(384)?
    let before = checked(iw.repo_dir, "stat -c %a service.conf")?
    let privacy = checked(iw.worktree_path, r#"
if [ -n "$(find . -maxdepth 0 -perm -001)" ] && [ -n "$(find service.conf -perm -004)" ]
then echo public
else echo private
fi
"#)?
    finish(iw)?
    assert before == "600"
    assert privacy == "private"
}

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

test "integration worktree create and cleanup are isolated and idempotent" with fs, exec, rand, fake_clock(2000) {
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

    let scratch = f"{iw.worktree_path}/scratch.txt"
    fs_write_text(scratch, "isolated\n")?
    assert not fs_exists(f"{dir}/scratch.txt")?
    let preserved = cleanup_integration_worktree(iw)?
    assert preserved.contains(f"[preserved integration_worktree={iw.worktree_path}]")
    assert fs_read_text(scratch)? == "isolated\n"
    assert tgit_ok(dir, ["rev-parse", iw.temp_branch], 10000)? == wt_head

    assert fs_remove(scratch) == 0
    let checkpoint = f"{iw.worktree_path}/.mage/checkpoint.json"
    fs_mkdir_all(f"{iw.worktree_path}/.mage")?
    fs_write_text(checkpoint, "{}")?
    assert cleanup_integration_worktree(iw)?.contains(f"[preserved integration_worktree={iw.worktree_path}]")
    assert fs_read_text(checkpoint)? == "{}"
    assert fs_remove(checkpoint) == 0
    assert cleanup_integration_worktree(iw)? == ""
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

priv fn assert_ignored_path_collision(dir: str, local_is_file: bool, linked: bool) -> Result<void, str> needs { fs, exec, clock, rand } {
    init_test_repo(dir)?
    let _ = tgit_ok(dir, ["checkout", "worker"], 15000)?
    let incoming = if local_is_file { "cache/file" } else { "cache" }
    let local = if local_is_file { "cache" } else { "cache/file" }
    if local_is_file {
        fs_mkdir_all(f"{dir}/cache")?
    }
    fs_write_text(f"{dir}/{incoming}", "incoming content\n")?
    let _ = tgit_ok(dir, ["add", "--", incoming], 10000)?
    let _ = tgit_ok(dir, ["commit", "-m", "add incoming cache path"], 15000)?

    let mut owner = dir
    if linked {
        owner = f"{dir}_owner"
        let _ = tgit_ok(dir, ["worktree", "add", owner, "master"], 30000)?
    } else {
        let _ = tgit_ok(dir, ["checkout", "master"], 15000)?
    }
    let base_before = tgit_ok(owner, ["rev-parse", "HEAD"], 10000)?
    fs_write_text(f"{dir}/.git/info/exclude", f"/{local}\n")?
    if not local_is_file {
        fs_mkdir_all(f"{owner}/cache")?
    }
    fs_write_text(f"{owner}/{local}", "local ignored content\n")?
    assert tgit_ok(owner, ["check-ignore", "--", local], 10000)? == local

    let res = integrate_branch_isolated(dir, "master", "worker", "task_path_collision", "true", 60000)?
    assert not res.ok
    assert res.failure_phase == "base_advance"
    assert res.error_msg.starts_with("base_ignored_or_untracked_collision:")
    assert res.error_msg.contains(f"files in {owner}: {local}")
    assert tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)? == base_before
    assert tgit_ok(owner, ["rev-parse", "HEAD"], 10000)? == base_before
    assert fs_read_text(f"{owner}/{local}")? == "local ignored content\n"
    assert not fs_exists(f"{owner}/worker.txt")?
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    assert tgit_ok(dir, ["branch", "--list", "mage/integrate/*"], 15000)? == ""
    if linked {
        let _ = tgit_ok(dir, ["worktree", "remove", "--force", owner], 30000)?
    }
    return Ok()
}

test "path collision predicate requires a complete path component" {
    assert rf_paths_collide("cache", "cache")
    assert rf_paths_collide("cache", "cache/file")
    assert rf_paths_collide("cache/file", "cache")
    assert not rf_paths_collide("cache", "cache-old/file")
    assert not rf_paths_collide("cache/local", "cache/incoming")
}

test "ignored cache file blocks promotion of a tracked cache directory" with fs, exec, rand, fake_clock(2000) {
    assert_ignored_path_collision(f"/tmp/mage_test_rf_local_file_{rand_u64()}", true, false)?
    assert_ignored_path_collision(f"/tmp/mage_test_rf_linked_file_{rand_u64()}", true, true)?
}

test "ignored file in cache directory blocks promotion of a tracked cache file" with fs, exec, rand, fake_clock(2000) {
    assert_ignored_path_collision(f"/tmp/mage_test_rf_local_dir_{rand_u64()}", false, false)?
    assert_ignored_path_collision(f"/tmp/mage_test_rf_linked_dir_{rand_u64()}", false, true)?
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

priv fn make_symlink(link_path: str, target: str) -> Result<void, str> needs { exec } {
    let env_map: Map<str, str> = {}
    let (rc, _, err) = exec_run_ex("ln", ["-s", target, link_path], "/tmp", env_map, "", 10000)?
    if rc != 0 {
        return Err(f"ln -s failed (rc={rc}): {err.trim()}")
    }
    return Ok()
}

test "owned path predicate rejects escapes and accepts in-scope paths" {
    let owned = ["src/", "docs/readme.md"]
    assert is_path_owned_strict("src/a.mg", owned, false)
    assert is_path_owned_strict("src/deep/b.mg", owned, false)
    assert is_path_owned_strict("docs/readme.md", owned, false)
    assert not is_path_owned_strict("docs/other.md", owned, false)
    assert not is_path_owned_strict("src", owned, false)
    assert not is_path_owned_strict("../src/a.mg", owned, false)
    assert not is_path_owned_strict("/src/a.mg", owned, false)
    assert not is_path_owned_strict("src\\a.mg", owned, false)

    assert symlink_target_escapes_repo("src/link", "/tmp/outside")
    assert symlink_target_escapes_repo("src/link", "../../outside")
    assert symlink_target_escapes_repo("link", "../outside")
    assert symlink_target_escapes_repo("src/link", "../..")
    assert not symlink_target_escapes_repo("src/link", "..")
    assert symlink_target_escapes_repo("src/link", "")
    assert not symlink_target_escapes_repo("src/link", "sub/../../outside")
    assert symlink_target_escapes_repo("src/link", "sub/../../../outside")
    assert not symlink_target_escapes_repo("src/link", "target.mg")
    assert not symlink_target_escapes_repo("src/link", "./target.mg")
    assert not symlink_target_escapes_repo("src/link", "../other/target.mg")
    assert not symlink_target_escapes_repo("src/deep/link", "../../target.mg")
}

test "rename name-status ownership check validates source and destination paths" {
    let owned = ["src/"]
    let bad = "R100\tdocs/design.md\tsrc/stolen.mg\n"
    assert verify_diff_name_status_ownership(bad, owned, false).is_err()
    assert verify_rename_contract_scope(bad).is_ok()

    let good = "R100\tsrc/old.mg\tsrc/new.mg\n"
    assert verify_diff_name_status_ownership(good, owned, false).is_ok()

    let mixed = "M\tsrc/ok.mg\nR100\tdocs/design.md\tsrc/stolen.mg\nD\tREADME.md\n"
    let paths = parse_git_name_status_paths(mixed)
    assert paths.len() == 4
    assert verify_diff_name_status_ownership(mixed, owned, false).is_err()

    let contract = "R100\tsrc/magic.toml\tsrc/sub/magic.toml\n"
    assert verify_rename_contract_scope(contract).is_err()
    let contract_dst = "R100\tdocs/notes.md\tsrc/types.mg\n"
    assert verify_rename_contract_scope(contract_dst).is_err()

    let renames = parse_git_name_status_renames(mixed)
    assert renames.len() == 1
    assert renames[0][0] == "docs/design.md"
    assert renames[0][1] == "src/stolen.mg"
}

test "committed directory symlink pointing outside the repo is rejected" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_symdir_{rand_u64()}"
    let outside = f"/tmp/mage_test_rf_outside_dir_{rand_u64()}"
    init_test_repo(dir)?
    fs_mkdir_all(outside)?
    let _ = tgit(dir, ["checkout", "-b", "sym_worker"], 15000)?
    make_symlink(f"{dir}/out", outside)?
    let _ = tgit(dir, ["add", "-A"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "add escaping dir symlink"], 15000)?
    let _ = tgit(dir, ["checkout", "master"], 15000)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?

    let res = integrate_branch_isolated_owned(dir, "master", "sym_worker", "task_symdir", "true", 60000, ["out", "out/leaked.txt"], false)?
    assert not res.ok
    assert res.failure_phase == "symlink_escape"
    assert res.error_msg.starts_with("symlink_escape")
    assert res.error_msg.contains("out")

    let head_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert head_after == head_before
    assert fs_exists(f"{dir}/out")? == false
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "committed file symlink pointing outside the repo is rejected" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_symfile_{rand_u64()}"
    let outside_file = f"/tmp/mage_test_rf_outside_file_{rand_u64()}.txt"
    init_test_repo(dir)?
    fs_write_text(outside_file, "outside payload\n")?
    let _ = tgit(dir, ["checkout", "-b", "symf_worker"], 15000)?
    make_symlink(f"{dir}/owned_link.mg", outside_file)?
    let _ = tgit(dir, ["add", "-A"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "add escaping file symlink"], 15000)?
    let _ = tgit(dir, ["checkout", "master"], 15000)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?

    let res = integrate_branch_isolated_owned(dir, "master", "symf_worker", "task_symfile", "true", 60000, ["owned_link.mg"], false)?
    assert not res.ok
    assert res.failure_phase == "symlink_escape"
    assert res.error_msg.contains("owned_link.mg")

    let head_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert head_after == head_before
    let outside_now = fs_read_text(outside_file)?
    assert outside_now.contains("outside payload")
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "in-scope relative symlink in the change set is still accepted" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_symok_{rand_u64()}"
    init_test_repo(dir)?
    let _ = tgit(dir, ["checkout", "-b", "symok_worker"], 15000)?
    fs_mkdir_all(f"{dir}/src")?
    fs_write_text(f"{dir}/src/target.mg", "fn ok() -> i64 { return 1 }\n")?
    make_symlink(f"{dir}/src/alias.mg", "target.mg")?
    let _ = tgit(dir, ["add", "-A"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "add relative symlink"], 15000)?
    let _ = tgit(dir, ["checkout", "master"], 15000)?

    let res = integrate_branch_isolated_owned(dir, "master", "symok_worker", "task_symok", "true", 60000, ["src/"], false)?
    assert res.ok
    assert res.failure_phase == ""
    assert fs_exists(f"{dir}/src/alias.mg")?
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "rename laundering out-of-scope content into an owned path is rejected" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_rename_{rand_u64()}"
    init_test_repo(dir)?
    fs_mkdir_all(f"{dir}/docs")?
    fs_mkdir_all(f"{dir}/src")?
    fs_write_text(f"{dir}/docs/design.md", "secret design notes\n")?
    fs_write_text(f"{dir}/src/keep.mg", "fn keep() -> i64 { return 1 }\n")?
    let _ = tgit(dir, ["add", "-A"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "docs and src baseline"], 15000)?
    let _ = tgit(dir, ["checkout", "-b", "rename_worker"], 15000)?
    let _ = tgit(dir, ["mv", "docs/design.md", "src/simple.txt"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "rename out of scope into owned scope"], 15000)?
    let _ = tgit(dir, ["checkout", "master"], 15000)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?

    let res = integrate_branch_isolated_owned(dir, "master", "rename_worker", "task_rename", "true", 60000, ["src/"], false)?
    assert not res.ok
    assert res.failure_phase == "rename_ownership_violation"
    assert res.error_msg.contains("docs/design.md")

    let head_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert head_after == head_before
    assert fs_exists(f"{dir}/docs/design.md")?
    assert fs_exists(f"{dir}/src/simple.txt")? == false
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "rename within owned scope is accepted and promoted" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_rename_ok_{rand_u64()}"
    init_test_repo(dir)?
    fs_mkdir_all(f"{dir}/src")?
    fs_write_text(f"{dir}/src/old.mg", "fn moved() -> i64 { return 7 }\n")?
    let _ = tgit(dir, ["add", "-A"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "src baseline"], 15000)?
    let _ = tgit(dir, ["checkout", "-b", "rename_ok_worker"], 15000)?
    let _ = tgit(dir, ["mv", "src/old.mg", "src/new.mg"], 10000)?
    let _ = tgit(dir, ["commit", "-m", "rename inside owned scope"], 15000)?
    let _ = tgit(dir, ["checkout", "master"], 15000)?
    let head_before = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?

    let res = integrate_branch_isolated_owned(dir, "master", "rename_ok_worker", "task_rename_ok", "true", 60000, ["src/"], false)?
    assert res.ok
    assert res.failure_phase == ""
    let head_after = tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)?
    assert head_after == res.merged_sha
    assert head_after != head_before
    assert fs_exists(f"{dir}/src/new.mg")?
    assert fs_exists(f"{dir}/src/old.mg")? == false
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

test "cleanup reports failures instead of silently ignoring them" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_cleanup_{rand_u64()}"
    init_test_repo(dir)?
    let iw = create_integration_worktree(dir, "master", "run_cleanup")?
    let wt_head = tgit_ok(iw.worktree_path, ["rev-parse", "HEAD"], 10000)?
    let _ = tgit(dir, ["checkout", "-b", "cleanup_side", wt_head], 15000)?
    let _ = tgit(dir, ["branch", "-D", iw.temp_branch], 15000)?
    cleanup_integration_worktree(iw)?
    assert fs_exists(iw.worktree_path)? == false
    let _ = tgit(dir, ["branch", "-D", "cleanup_side"], 15000)?

    let iw2 = create_integration_worktree(dir, "master", "run_cleanup_again")?
    assert iw2.worktree_path != iw.worktree_path
    cleanup_integration_worktree(iw2)?
    assert fs_exists(iw2.worktree_path)? == false
    let wt_list = tgit_ok(dir, ["worktree", "list", "--porcelain"], 15000)?
    assert not wt_list.contains("mage_refinery_")
    let (br_rc, br_out, _) = tgit(dir, ["branch", "--list", "mage/integrate/*"], 15000)?
    assert br_rc == 0
    assert br_out.trim() == ""
}

priv fn assert_preserved_refinery_note(dir: str, res: IsolatedMergeResult, name: str, contents: str) -> Result<void, str> needs { fs, exec } {
    let marker = "[preserved integration_worktree="
    let start = res.error_msg.find(marker)
    if start < 0 {
        return Err(f"missing preservation message: {res.error_msg}")
    }
    let tail = res.error_msg[start + marker.len()..]
    let end = tail.find("]")
    if end < 0 {
        return Err(f"invalid preservation message: {res.error_msg}")
    }
    let wp = tail[..end]
    let note = f"{wp}/{name}"
    if fs_read_text(note)? != contents {
        return Err(f"note content changed: {note}")
    }
    let branch = tgit_ok(wp, ["symbolic-ref", "HEAD"], 10000)?
    if not branch.starts_with("refs/heads/mage/integrate/") or tgit_ok(dir, ["rev-parse", branch], 10000)? != res.merged_sha {
        return Err(f"integration branch not preserved: {branch}")
    }
    let _ = fs_remove(note)
    let _ = tgit_ok(dir, ["worktree", "remove", wp], 10000)?
    let _ = tgit_ok(dir, ["branch", "-D", branch[11..]], 10000)?
    return Ok()
}

priv fn assert_ignored_spill_preserved(verify_ok: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let dir = f"/tmp/mage_test_rf_spill_{rand_u64()}"
    init_test_repo(dir)?
    fs_write_text(f"{dir}/.git/info/exclude", "/.mage/spill/\n")?
    let before = tgit_ok(dir, ["rev-parse", "master"], 10000)?
    let mut cmd = "mkdir -p .mage/spill && echo ignored-note > .mage/spill/user.txt && git check-ignore -q .mage/spill/user.txt"
    if not verify_ok {
        cmd = cmd + " && exit 3"
    }
    let res = integrate_branch_isolated(dir, "master", "worker", "ignored_spill", cmd, 10000)?
    assert res.evidence.verify_passed == verify_ok
    if verify_ok {
        assert res.ok
        assert tgit_ok(dir, ["rev-parse", "master"], 10000)? != before
    } else {
        assert not res.ok
        assert res.failure_phase == "verify_failed"
        assert res.verify_exit_code == 3
        assert tgit_ok(dir, ["rev-parse", "master"], 10000)? == before
    }
    assert_preserved_refinery_note(dir, res, ".mage/spill/user.txt", "ignored-note\n")?
    return Ok()
}

test "successful verifier promotes and preserves an ignored user spill file" with fs, exec, rand, fake_clock(2000) {
    assert_ignored_spill_preserved(true)?
}

test "failed verifier preserves and reports an ignored user spill file" with fs, exec, rand, fake_clock(2000) {
    assert_ignored_spill_preserved(false)?
}

test "rejected promotion preserves an untracked note created during verification" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_untracked_note_{rand_u64()}"
    init_test_repo(dir)?
    let before = tgit_ok(dir, ["rev-parse", "master"], 10000)?

    let res = integrate_branch_isolated(dir, "master", "worker", "untracked_note", "echo untracked-note > local-note.txt; exit 3", 10000)?
    assert not res.ok
    assert res.failure_phase == "verify_failed"
    assert res.verify_exit_code == 3
    assert tgit_ok(dir, ["rev-parse", "master"], 10000)? == before
    assert_preserved_refinery_note(dir, res, "local-note.txt", "untracked-note\n")?
}

test "expired refinery deadline prevents worktree creation" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_expired_{rand_u64()}"
    init_test_repo(dir)?
    let before = tgit_ok(dir, ["rev-parse", "master"], 10000)?

    let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "expired", "true", 10000, [], true, now_ms())?
    assert not res.ok
    assert res.failure_phase == "hard_timeout"
    assert res.error_msg == "hard_timeout before promotion"
    assert tgit_ok(dir, ["rev-parse", "master"], 10000)? == before
    assert not tgit_ok(dir, ["worktree", "list", "--porcelain"], 10000)?.contains("mage_refinery_expired_")
    assert not tgit_ok(dir, ["branch", "--list"], 10000)?.contains("mage/integrate/")
}

priv fn t_assert_pre_promotion_timeout(dir: str, detail: str) -> Result<void, str> needs { fs, exec } {
    if detail == "hard_timeout before promotion" {
        let worktrees = tgit_ok(dir, ["worktree", "list", "--porcelain"], 10000)?
        if worktrees.contains("/tmp/mage_refinery_") {
            return Err("timed-out integration worktree was not reported")
        }
        return Ok()
    }
    let prefix = "hard_timeout before promotion; [preserved integration_worktree="
    if not detail.starts_with(prefix) {
        return Err(f"unexpected pre-promotion timeout report: {detail}")
    }
    let path = detail[prefix.len()..].split("]")[0]
    if not fs_exists(path)? {
        return Err(f"reported integration worktree does not exist: {path}")
    }
    return Ok()
}

test "slow verifier hits the hard deadline without promoting" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_slow_verify_{rand_u64()}"
    init_test_repo(dir)?
    let before = tgit_ok(dir, ["rev-parse", "master"], 10000)?
    let verify = f"touch '{dir}/.git/verify-started'; sleep 3; touch '{dir}/.git/verify-finished'"
    let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "slow_verify", verify, 10000, [], true, now_ms() + 2000)?
    assert not res.ok
    assert res.failure_phase == "hard_timeout"
    t_assert_pre_promotion_timeout(dir, res.error_msg)?
    assert fs_exists(f"{dir}/.git/verify-started")?
    assert not fs_exists(f"{dir}/.git/verify-finished")?
    assert tgit_ok(dir, ["rev-parse", "master"], 10000)? == before
    assert not fs_exists(f"{dir}/worker.txt")?
}

test "slow integration merge hook hits the hard deadline without promoting" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_slow_merge_{rand_u64()}"
    init_test_repo(dir)?
    let before = tgit_ok(dir, ["rev-parse", "master"], 10000)?
    let hook = f"{dir}/.git/hooks/post-merge"
    fs_write_text(hook, f"#!/bin/sh\ntouch '{dir}/.git/merge-started'\nsleep 3\ntouch '{dir}/.git/merge-finished'\n")?
    let env_map: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("chmod", ["+x", hook], dir, env_map, "", 10000)?
    assert rc == 0

    let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "slow_merge", "true", 10000, [], true, now_ms() + 2000)?
    assert not res.ok
    assert res.failure_phase == "hard_timeout"
    t_assert_pre_promotion_timeout(dir, res.error_msg)?
    assert fs_exists(f"{dir}/.git/merge-started")?
    assert not fs_exists(f"{dir}/.git/merge-finished")?
    assert tgit_ok(dir, ["rev-parse", "master"], 10000)? == before
    assert not fs_exists(f"{dir}/worker.txt")?
}

priv fn assert_interrupted_promotion_recovers(linked: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let dir = f"/tmp/mage_test_rf_transaction_{rand_u64()}"
    init_test_repo(dir)?
    fs_write_text(f"{dir}/removed.txt", "original deleted file\n")?
    let _ = tgit_ok(dir, ["add", "removed.txt"], 10000)?
    let _ = tgit_ok(dir, ["commit", "-m", "track a file to remove"], 10000)?
    let _ = tgit_ok(dir, ["checkout", "worker"], 10000)?
    let _ = tgit_ok(dir, ["merge", "--no-edit", "master"], 10000)?
    let _ = tgit_ok(dir, ["rm", "removed.txt"], 10000)?
    fs_write_text(f"{dir}/base.txt", "updated\n")?
    fs_mkdir_all(f"{dir}/existing")?
    fs_mkdir_all(f"{dir}/new-dir/nested")?
    fs_write_text(f"{dir}/existing/new.txt", "new\n")?
    fs_write_text(f"{dir}/new-dir/nested/[new].txt", "new\n")?
    let _ = tgit_ok(dir, ["add", "-A"], 10000)?
    let _ = tgit_ok(dir, ["commit", "-m", "add, modify, and remove files"], 10000)?
    let mut base = dir
    if linked {
        base = f"{dir}_owner"
        let _ = tgit_ok(dir, ["worktree", "add", base, "master"], 10000)?
    } else {
        let _ = tgit_ok(dir, ["checkout", "master"], 10000)?
    }
    let before = tgit_ok(base, ["rev-parse", "HEAD"], 10000)?
    fs_mkdir_all(f"{base}/existing")?
    fs_write_text(f"{dir}/.git/info/exclude", "/ignored.txt\n")?
    fs_write_text(f"{base}/ignored.txt", "ignored content\n")?
    fs_write_text(f"{base}/untracked.txt", "untracked content\n")?
    let hook = f"{dir}/.git/hooks/reference-transaction"
    fs_write_text(hook, f"#!/bin/sh\n[ \"$1\" = prepared ] || exit 0\nwhile read -r old new ref; do\n    if [ \"$ref\" = refs/heads/master ]; then\n        touch '{dir}/.git/transaction-started'\n        sleep 4\n        touch '{dir}/.git/transaction-finished'\n    fi\ndone\n")?
    let env_map: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("chmod", ["+x", hook], dir, env_map, "", 10000)?
    assert rc == 0

    let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "interrupted_promotion", "true", 10000, [], true, now_ms() + 2000)?
    if res.failure_phase != "hard_timeout" {
        return Err(res.error_msg)
    }
    assert not res.ok
    assert fs_exists(f"{dir}/.git/transaction-started")?
    assert not fs_exists(f"{dir}/.git/transaction-finished")?
    assert tgit_ok(dir, ["rev-parse", "refs/heads/master"], 10000)? == before
    assert tgit_ok(base, ["rev-parse", "HEAD"], 10000)? == before
    assert tgit_ok(base, ["diff", "--cached", "--name-only"], 10000)? == ""
    assert tgit_ok(base, ["status", "--porcelain", "--untracked-files=no"], 10000)? == ""
    assert fs_read_text(f"{base}/base.txt")? == "base\n"
    assert fs_read_text(f"{base}/removed.txt")? == "original deleted file\n"
    assert not fs_exists(f"{base}/worker.txt")?
    assert fs_exists(f"{base}/existing")?
    assert not fs_exists(f"{base}/existing/new.txt")?
    assert not fs_exists(f"{base}/new-dir")?
    assert fs_read_text(f"{base}/ignored.txt")? == "ignored content\n"
    assert fs_read_text(f"{base}/untracked.txt")? == "untracked content\n"
    let git_dir = tgit_ok(base, ["rev-parse", "--absolute-git-dir"], 10000)?
    assert not fs_exists(f"{git_dir}/HEAD.lock")?
    assert not fs_exists(f"{git_dir}/index.lock")?
    assert not fs_exists(f"{dir}/.git/refs/heads/master.lock")?
    assert not fs_exists(f"{dir}/.git/packed-refs.lock")?
    assert not fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    return Ok()
}

test "prepared transaction timeout rolls back the primary base checkout" with fs, exec, rand, fake_clock(2000) {
    assert_interrupted_promotion_recovers(false)?
}

test "prepared transaction timeout rolls back the linked base checkout" with fs, exec, rand, fake_clock(2000) {
    assert_interrupted_promotion_recovers(true)?
}

test "promotion preserves preexisting locks and honors the uncertain marker" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_existing_lock_{rand_u64()}"
    init_test_repo(dir)?
    let head = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    for name in ["HEAD.lock", "index.lock", "refs/heads/master.lock", "packed-refs.lock", "mage-promotion-uncertain"] {
        let lock = f"{dir}/.git/{name}"
        fs_write_text(lock, "leave me intact\n")?
        let res = integrate_branch_isolated(dir, "master", "worker", "existing_lock", "true", 10000)?
        assert not res.ok
        if name == "mage-promotion-uncertain" {
            assert res.error_msg.starts_with("promotion_uncertain:")
        } else {
            assert res.error_msg.starts_with("promotion_blocked_lock_exists:")
        }
        assert res.error_msg.contains(lock)
        assert fs_read_text(lock)? == "leave me intact\n"
        assert tgit_ok(dir, ["rev-parse", "HEAD"], 10000)? == head
        assert fs_remove(lock) == 0
    }
}

test "cleanup blocks new ignored writes in quarantine and preserves pre-existing ignored writes" with fs, exec, rand, env, fake_clock(2000) {
    let name = "cleanup blocks new ignored writes in quarantine and preserves pre-existing ignored writes"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", "case $PWD in\n  *.cleanup_*) case \" $* \" in *' status '*) if mkdir .mage_late_dir 2>/dev/null; then exit 99; fi;; esac;;\nesac")?
    } else {
        let dir = f"/tmp/mage_test_rf_quarantined_write_{rand_u64()}"
        init_test_repo(dir)?
        fs_write_text(f"{dir}/.git/info/exclude", "/.mage/spill/\n")?
        let iw = create_integration_worktree_deadline(dir, "master", "late_write", now_ms() + 10000)?
        fs_mkdir_all(f"{iw.worktree_path}/.mage/spill")?
        fs_write_text(f"{iw.worktree_path}/.mage/spill/user.txt", "late\n")?
        let note = cleanup_integration_worktree(iw)?
        assert note.contains(f"[preserved integration_worktree={iw.worktree_path}]")
        assert fs_read_text(f"{iw.worktree_path}/.mage/spill/user.txt")? == "late\n"
        let _ = t_shell(iw.worktree_path, "test -w . && test -w .mage/spill && printf 'ok\\n' >> .mage/spill/user.txt", [])?
        assert tgit_ok(dir, ["rev-parse", iw.temp_branch], 10000)? == iw.base_sha
    }
}

test "cleanup blocks new file creation during quarantine status check" with fs, exec, rand, env, fake_clock(2000) {
    let name = "cleanup blocks new file creation during quarantine status check"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", r#"
case $PWD in
  *.cleanup_*) case " $* " in *' status '*)
    status=$("$MAGE_REFINERY_REAL_COMMAND" "$@") || exit $?
    perl -MFcntl=O_WRONLY,O_CREAT -MErrno=EACCES -e 'exit(sysopen(my $fd, $ARGV[0], O_WRONLY|O_CREAT, 0644) ? 1 : ($! == EACCES ? 0 : 2))' late.txt || exit 1
    [ -z "$status" ] || printf '%s\n' "$status"
    exit 0;;
  esac;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_rf_status_writer_{rand_u64()}"
        init_test_repo(dir)?
        let iw = create_integration_worktree(dir, "master", "status_writer")?
        let parts = iw.temp_branch.split("/")
        let q = f"{iw.worktree_path}.cleanup_{parts[parts.len() - 1]}"
        let note = cleanup_integration_worktree(iw)?
        assert note == ""
        assert not fs_exists(q)?
        assert not fs_exists(iw.worktree_path)?
        let _ = t_shell("/tmp", "rm -rf -- \"$1\"", [dir])?
    }
}

priv fn t_run_refinery_shim(test_name: str, command: str, script: str) -> Result<void, str> needs { fs, exec, rand, env } {
    let dir = f"/tmp/mage_refinery_shim_{rand_u64()}"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", dir], "", 2000)
    let mut env_map: Map<str, str> = {}
    let (which_rc, real, which_err) = exec_run_ex("sh", ["-c", "command -v \"$1\"", "sh", command], "", env_map, "", 1000)?
    if which_rc != 0 {
        return Err(which_err)
    }
    fs_write_text(f"{dir}/{command}", f"#!/bin/sh\n{script}\nexec \"$MAGE_REFINERY_REAL_COMMAND\" \"$@\"\n")?
    let (chmod_rc, _, chmod_err) = exec_run_ex("chmod", ["+x", f"{dir}/{command}"], "", env_map, "", 1000)?
    if chmod_rc != 0 {
        return Err(chmod_err)
    }
    let path = env_get("PATH").unwrap_or("/usr/bin:/bin")
    env_map.set("PATH", f"{dir}:{path}")
    env_map.set("MAGE_REFINERY_REAL_COMMAND", real.trim())
    env_map.set("MAGE_REFINERY_TEST_SHIM", test_name)
    let (rc, out, err) = exec_run_ex(resolve_magic_bin(), ["test", "tests/refinery_test.mg", "-k", test_name], "", env_map, "", 30000)?
    if rc != 0 or not out.contains("1 passed, 0 failed") {
        return Err(f"shim regression failed(rc={rc}): {out} {err}")
    }
    return Ok()
}

priv fn t_commit_cleanup_files(dir: str) -> Result<void, str> needs { fs, exec } {
    fs_mkdir_all(f"{dir}/nested/deep")?
    fs_write_text(f"{dir}/val.txt", "original\n")?
    fs_write_text(f"{dir}/nested/deep/other.txt", "nested data\n")?
    let _ = tgit_ok(dir, ["add", "val.txt", "nested"], 10000)?
    let _ = tgit_ok(dir, ["commit", "-m", "track cleanup fixtures"], 10000)?
    return Ok()
}

test "quarantine blocks append and create opens during hash verification and restores owner writes" with fs, exec, rand, env, fake_clock(2000) {
    let name = "quarantine blocks append and create opens during hash verification and restores owner writes"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", r#"
case $PWD:$1 in
  *.cleanup_*:hash-object)
    "$MAGE_REFINERY_REAL_COMMAND" "$@" || exit $?
    perl -MFcntl=O_WRONLY,O_APPEND,O_CREAT -MErrno=EACCES -e '
      my $a = !sysopen(my $f1, $ARGV[0], O_WRONLY|O_APPEND) && $! == EACCES;
      my $b = !sysopen(my $f2, $ARGV[1], O_WRONLY|O_CREAT, 0644) && $! == EACCES;
      exit(($a && $b) ? 0 : 2);
    ' val.txt late-create.txt || exit 1
    exit 42;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_test_rf_tracked_late_{rand_u64()}"
        init_test_repo(dir)?
        t_commit_cleanup_files(dir)?
        let iw = create_integration_worktree(dir, "master", "tracked_late")?
        let note = cleanup_integration_worktree(iw)?
        assert note == f"[preserved integration_worktree={iw.worktree_path}] modified_tracked_file_detected"
        assert not fs_exists(f"{iw.worktree_path}/late-create.txt")?
        assert fs_read_text(f"{iw.worktree_path}/val.txt")? == "original\n"
        let _ = t_shell(iw.worktree_path, "printf 'editable\\n' >> val.txt && printf 'new\\n' > created.txt && test -w nested/deep/other.txt && test -w nested/deep && test -w .git", [])?
        assert fs_read_text(f"{iw.worktree_path}/val.txt")? == "original\neditable\n"
        let _ = t_shell("/tmp", "rm -rf -- \"$@\"", [iw.worktree_path, dir])?
    }
}

test "vault rmdir failure restores a late draft at its original path" with fs, exec, rand, env, fake_clock(2000) {
    let name = "vault rmdir failure restores a late draft at its original path"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "chmod", r#"
if [ "$1" = u+w ]; then
    root=
    for arg do
        case "$arg" in
            /tmp/.mage_rm_*/item_*)
                case ${arg%/*} in */.mage_rm_*/item_*) ;; *) root=$arg;; esac;;
        esac
    done
    if [ -n "$root" ]; then
        "$MAGE_REFINERY_REAL_COMMAND" "$@" || exit $?
        printf 'saved from local editor\n' > "$root/draft.txt" || exit $?
        exit 0
    fi
fi
"#)?
    } else {
        let dir = f"/tmp/mage_test_rf_rmdir_late_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        t_commit_cleanup_files(dir)?
        let iw = create_integration_worktree(dir, "master", "rmdir_late")?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [iw.worktree_path])
        let note = cleanup_integration_worktree(iw)?
        assert note.contains(f"[preserved integration_worktree={iw.worktree_path}]")
        assert fs_read_text(f"{iw.worktree_path}/val.txt")? == "original\n"
        assert fs_read_text(f"{iw.worktree_path}/nested/deep/other.txt")? == "nested data\n"
        assert note.contains("quarantine_rmdir_failed")
        assert note.contains("Directory not empty")
        let draft = "draft.txt"
        assert fs_read_text(f"{iw.worktree_path}/{draft}")? == "saved from local editor\n"
        let _ = t_shell(iw.worktree_path, "test \"$(stat -c %h -- \"$1\")\" = 1 && test -w \"$1\" && test -w nested/deep && test -w . && test -w .git", [draft])?
        assert tgit_ok(iw.worktree_path, ["rev-parse", "HEAD"], 10000)? == iw.base_sha
    }
}

test "vault cleanup refuses a replaced manifest inode" with fs, exec, rand, env, fake_clock(2000) {
    let name = "vault cleanup refuses a replaced manifest inode"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "chmod", r#"
case "$1:$3" in
  u+w:/tmp/.mage_rm_*/item_*/nested/deep)
    "$MAGE_REFINERY_REAL_COMMAND" "$@" || exit $?
    mv -- "$3/other.txt" "$3/old.txt" && printf 'replacement\n' > "$3/other.txt"
    exit $?;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_test_rf_inode_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        t_commit_cleanup_files(dir)?
        let iw = create_integration_worktree(dir, "master", "inode_swap")?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [iw.worktree_path])
        let note = cleanup_integration_worktree(iw)?
        assert note.contains(f"[preserved integration_worktree={iw.worktree_path}]")
        assert note.contains("quarantine_entry_inode_mismatch")
        assert fs_read_text(f"{iw.worktree_path}/nested/deep/other.txt")? == "replacement\n"
        assert fs_read_text(f"{iw.worktree_path}/nested/deep/old.txt")? == "nested data\n"
    }
}

test "integration add failure leaves a different registered branch untouched" with fs, exec, rand, env, fake_clock(2000) {
    let name = "integration add failure leaves a different registered branch untouched"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", r#"
case "$1:$2:$4" in
  worktree:add:mage/integrate/*)
    "$MAGE_REFINERY_REAL_COMMAND" worktree add -b unrelated "$5" "$6" || exit $?
    printf '%s\n' "$5" > .git/collision;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_test_rf_foreign_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        let result = create_integration_worktree(dir, "master", "foreign")
        let path = fs_read_text(f"{dir}/.git/collision")?.trim()
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [path])
        let detail = match result { Ok(_) => "unexpected success"; Err(e) => e }
        assert detail.contains("git worktree add failed")
        assert detail.contains("manual repair required")
        assert not detail.contains("[preserved")
        assert worktree_registration(dir, path, "unrelated") == "match"
        assert worktree_registration(dir, path, "master") == "mismatch"
        assert tgit_ok(path, ["symbolic-ref", "--short", "HEAD"], 1000)? == "unrelated"
        assert fs_read_text(f"{path}/base.txt")? == "base\n"
    }
}

test "promotion refuses a foreign index lock created at merge entry" with fs, exec, rand, env, fake_clock(2000) {
    let name = "promotion refuses a foreign index lock created at merge entry"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", "if [ \"$1\" = merge ] && [ \"$2\" = --ff-only ]; then (set -C; printf 'foreign lock\\n' > .git/index.lock) || exit 1; fi")?
    } else {
        let dir = f"/tmp/mage_test_rf_foreign_index_{rand_u64()}"
        init_test_repo(dir)?
        let before = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
        let res = integrate_branch_isolated(dir, "master", "worker", "foreign_index", "true", 10000)?
        assert not res.ok
        assert res.error_msg.starts_with("promotion_blocked_lock_exists:")
        assert fs_read_text(f"{dir}/.git/index.lock")? == "foreign lock\n"
        assert tgit_ok(dir, ["rev-parse", "HEAD"], 10000)? == before
        assert tgit_ok(dir, ["--no-optional-locks", "status", "--porcelain", "--untracked-files=no"], 10000)? == ""
        assert not fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    }
}

test "promotion timeout preserves an edit made during the prepared transaction" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_test_rf_concurrent_transaction_{rand_u64()}"
    init_test_repo(dir)?
    t_commit_cleanup_files(dir)?
    let _ = tgit_ok(dir, ["checkout", "worker"], 10000)?
    let _ = tgit_ok(dir, ["merge", "--no-edit", "master"], 10000)?
    fs_write_text(f"{dir}/val.txt", "worker version\n")?
    let _ = tgit_ok(dir, ["commit", "-am", "modify val"], 10000)?
    let _ = tgit_ok(dir, ["checkout", "master"], 10000)?
    let before = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    let hook = f"{dir}/.git/hooks/reference-transaction"
    fs_write_text(hook, f"#!/bin/sh\n[ \"$1\" = prepared ] || exit 0\nwhile read -r old new ref; do\n  [ \"$ref\" = refs/heads/master ] || continue\n  [ \"$(cat '{dir}/val.txt')\" = 'worker version' ] || exit 1\n  printf 'concurrent\\n' > '{dir}/val.txt'\n  touch '{dir}/.git/transaction-started'\n  sleep 4\n  touch '{dir}/.git/transaction-finished'\ndone\n")?
    let env_map: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("chmod", ["+x", hook], dir, env_map, "", 1000)?
    assert rc == 0
    let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "concurrent_transaction", "true", 10000, [], true, now_ms() + 2000)?
    assert not res.ok
    assert res.error_msg.starts_with("promotion_uncertain: concurrent_base_edit_preserved")
    assert fs_exists(f"{dir}/.git/transaction-started")?
    assert not fs_exists(f"{dir}/.git/transaction-finished")?
    assert fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    assert fs_read_text(f"{dir}/val.txt")? == "concurrent\n"
    assert tgit_ok(dir, ["rev-parse", "HEAD"], 10000)? == before
}

test "post promotion rev parse is bounded by the hard deadline" with fs, exec, rand, env, fake_clock(2000) {
    let name = "post promotion rev parse is bounded by the hard deadline"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", "if [ \"$1\" = merge ] && [ \"$2\" = --ff-only ]; then\n  \"$MAGE_REFINERY_REAL_COMMAND\" \"$@\" || exit $?\n  touch .git/promotion-finished\n  exit 0\nfi\nif [ \"$1\" = rev-parse ] && [ -f .git/promotion-finished ]; then\n  touch .git/post-verify-started\n  sleep 4\n  touch .git/post-verify-finished\nfi")?
    } else {
        let dir = f"/tmp/mage_test_rf_slow_post_verify_{rand_u64()}"
        init_test_repo(dir)?
        let start = now_ms()
        let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "slow_post_verify", "true", 10000, [], true, start + 2000)?
        assert not res.ok
        assert res.failure_phase == "hard_timeout"
        assert res.error_msg.starts_with("hard_timeout after promotion")
        assert res.error_msg.contains("marker retained:")
        assert now_ms() - start < 3200
        assert fs_exists(f"{dir}/.git/promotion-finished")?
        assert fs_exists(f"{dir}/.git/post-verify-started")?
        assert not fs_exists(f"{dir}/.git/post-verify-finished")?
        assert fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    }
}

priv fn t_shell(dir: str, script: str, args: [str]) -> Result<str, str> needs { exec } {
    let mut cmd = ["-c", script, "sh"]
    for arg in args {
        cmd.push(arg)
    }
    let env_map: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex("sh", cmd, dir, env_map, "", 2000)?
    if rc != 0 {
        return Err(f"fixture shell failed: {rc}: {out} {err}")
    }
    return Ok(out.trim())
}

test "cleanup preserves an externally held tracked file across quarantine" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_rf_cleanup_fd_{rand_u64()}"
    init_test_repo(dir)?
    let iw = create_integration_worktree(dir, "master", "cleanup_fd")?
    let ready = f"{dir}/ready"
    let release = f"{dir}/release"
    let done = f"{dir}/done"
    let _ = t_shell(dir, "sh -c 'exec 9>>\"$1\"; touch \"$2\"; for i in 1 2 3 4 5 6 7 8 9 10; do [ ! -e \"$3\" ] || break; sleep 0.5; done; printf \"held edit\\n\" >&9; exec 9>&-; touch \"$4\"' sh \"$@\" </dev/null >/dev/null 2>&1 & while [ ! -e \"$2\" ]; do sleep 0.01; done", [f"{iw.worktree_path}/base.txt", ready, release, done])?
    let note = cleanup_integration_worktree_deadline(iw, now_ms() + 2000)?
    fs_write_text(release, "")?
    let _ = t_shell(dir, "while [ ! -e \"$1\" ]; do sleep 0.01; done", [done])?
    if not note.contains("open_fd_or_cwd") or not note.contains(f"[preserved integration_worktree={iw.worktree_path}]") {
        let failure: Result<void, str> = Err(f"unexpected cleanup report: {note}")
        failure?
    }
    assert fs_read_text(f"{iw.worktree_path}/base.txt")? == "base\nheld edit\n"
}

priv fn t_make_promotion_fixture(dir: str) -> Result<void, str> needs { fs, exec } {
    init_test_repo(dir)?
    let _ = tgit_ok(dir, ["checkout", "worker"], 10000)?
    fs_write_text(f"{dir}/base.txt", "promoted\n")?
    let _ = tgit_ok(dir, ["commit", "-am", "modify tracked base file"], 10000)?
    let _ = tgit_ok(dir, ["checkout", "master"], 10000)?
    return Ok()
}

test "timeout recovery preserves an externally held parked file" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_rf_recovery_fd_{rand_u64()}"
    t_make_promotion_fixture(dir)?
    let hook = f"{dir}/.git/hooks/reference-transaction"
    fs_write_text(hook, "#!/bin/sh\n[ \"$1\" = prepared ] || exit 0\nwhile read -r old new ref; do\n [ \"$ref\" = refs/heads/master ] || continue\n setsid sh -c 'exec 9>>base.txt; touch .git/holder-ready; for i in 1 2 3 4 5 6 7 8 9 10; do [ ! -e .git/holder-release ] || break; sleep 0.5; done; printf \"held edit\\n\" >&9; exec 9>&-; touch .git/holder-done' </dev/null >/dev/null 2>&1 &\n while [ ! -e .git/holder-ready ]; do sleep 0.01; done\n sleep 4\ndone\n")?
    let _ = t_shell(dir, "chmod +x \"$1\"", [hook])?
    let before = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "recovery_fd", "true", 10000, [], true, now_ms() + 2000)?
    fs_write_text(f"{dir}/.git/holder-release", "")?
    let parked = t_shell(dir, "while [ ! -e .git/holder-done ]; do sleep 0.01; done; for p in .mage-promotion-recovery_*/parked/base.txt; do [ -f \"$p\" ] || exit 1; printf '%s' \"$p\"; done", [])?
    assert not res.ok
    assert res.error_msg.contains("open_fd_or_cwd")
    assert res.error_msg.contains(f"[preserved recovery_files={dir}/{parked[..parked.find("/parked/")]}]")
    assert fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    assert tgit_ok(dir, ["rev-parse", "HEAD"], 10000)? == before
    assert fs_read_text(f"{dir}/base.txt")? == "base\n"
    assert fs_read_text(f"{dir}/{parked}")? == "promoted\nheld edit\n"
}

test "final parked hash blocks append opens and an abort restores owner writes" with fs, exec, rand, env, fake_clock(2000) {
    let name = "final parked hash blocks append opens and an abort restores owner writes"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", r#"
case "$3:$5:$6" in hash-object:--:*.mage-promotion-recovery_*/parked/base.txt)
    count=0
    if [ -f "$2/.git/parked-count" ]; then read -r count < "$2/.git/parked-count"; fi
    count=$((count + 1))
    printf '%s\n' "$count" > "$2/.git/parked-count"
    if [ "$count" -eq 3 ]; then
        "$MAGE_REFINERY_REAL_COMMAND" "$@" || exit $?
        perl -MFcntl=O_WRONLY,O_APPEND -MErrno=EACCES -e 'exit(sysopen(my $fd, $ARGV[0], O_WRONLY|O_APPEND) ? 1 : ($! == EACCES ? 0 : 2))' "$6" || exit 1
        printf 'EACCES\n' > "$2/.git/parked-append-denied"
        exit 1
    fi;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_rf_parked_writer_{rand_u64()}"
        t_make_promotion_fixture(dir)?
        let hook = f"{dir}/.git/hooks/reference-transaction"
        fs_write_text(hook, "#!/bin/sh\n[ \"$1\" = prepared ] || exit 0\nwhile read -r old new ref; do\n [ \"$ref\" != refs/heads/master ] || sleep 4\ndone\n")?
        let _ = t_shell(dir, "chmod +x \"$1\"", [hook])?
        let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "parked_writer", "true", 10000, [], true, now_ms() + 2000)?
        assert not res.ok
        assert fs_read_text(f"{dir}/.git/parked-append-denied")? == "EACCES\n"
        let parked = t_shell(dir, "for p in .mage-promotion-recovery_*/parked/base.txt; do [ -f \"$p\" ] || exit 1; printf '%s' \"$p\"; done", [])?
        assert res.error_msg.contains("marker retained:")
        assert fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
        assert fs_read_text(f"{dir}/{parked}")? == "promoted\n"
        let _ = t_shell(dir, "printf 'editable\\n' >> \"$1\"", [parked])?
        assert fs_read_text(f"{dir}/{parked}")? == "promoted\neditable\n"
        assert fs_read_text(f"{dir}/base.txt")? == "base\n"
        let _ = t_shell("/tmp", "rm -rf -- \"$1\"", [dir])?
    }
}

priv fn t_post_merge_timeout(revert: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let dir = f"/tmp/mage_rf_after_promotion_{rand_u64()}"
    t_make_promotion_fixture(dir)?
    let hook = f"{dir}/.git/hooks/post-merge"
    let action = if revert { "printf 'base\\n' > base.txt" } else { "true" }
    fs_write_text(hook, f"#!/bin/sh\n[ -d .git ] || exit 0\ngit rev-parse HEAD > .git/advanced-head\n{action}\nsleep 4\n")?
    let _ = t_shell(dir, "chmod +x \"$1\"", [hook])?
    let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "after_promotion", "true", 10000, [], true, now_ms() + 2000)?
    assert not res.ok
    assert res.failure_phase == "hard_timeout"
    assert res.error_msg.starts_with("hard_timeout after promotion (base branch already advanced)")
    assert tgit_ok(dir, ["rev-parse", "HEAD"], 10000)? == fs_read_text(f"{dir}/.git/advanced-head")?.trim()
    if revert {
        assert fs_read_text(f"{dir}/base.txt")? == "base\n"
        assert res.error_msg.contains("concurrent_base_edit_preserved")
        assert res.error_msg.contains("marker retained:")
        assert fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    } else {
        assert fs_read_text(f"{dir}/base.txt")? == "promoted\n"
        assert res.error_msg.contains("uncertain marker cleared")
        assert not fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    }
    return Ok()
}

test "promotion timeout preserves an intentional revert to the old blob" with fs, exec, rand, fake_clock(2000) {
    t_post_merge_timeout(true)?
}

test "a timed out post-merge hook is reported after promotion" with fs, exec, rand, fake_clock(2000) {
    t_post_merge_timeout(false)?
}

test "clean quarantine with 100 tracked files completes inside two seconds" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_rf_bulk_cleanup_{rand_u64()}"
    init_test_repo(dir)?
    fs_mkdir_all(f"{dir}/bulk")?
    for i in 0..100 {
        fs_write_text(f"{dir}/bulk/{i}.txt", f"fixture {i}\n")?
    }
    let _ = tgit_ok(dir, ["add", "bulk"], 10000)?
    let _ = tgit_ok(dir, ["commit", "-m", "bulk cleanup fixture"], 10000)?
    let iw = create_integration_worktree(dir, "master", "bulk_cleanup")?
    let start = now_ms()
    let note = cleanup_integration_worktree_deadline(iw, start + 2000)?
    if note != "" {
        let diagnostic: Result<void, str> = Err(note)
        diagnostic?
    }
    assert now_ms() - start < 2000
    assert not fs_exists(iw.worktree_path)?
}

test "expired integration cleanup preserves the original checkout" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_rf_expired_cleanup_{rand_u64()}"
    init_test_repo(dir)?
    let iw = create_integration_worktree(dir, "master", "expired_cleanup")?
    let note = cleanup_integration_worktree_deadline(iw, now_ms())?
    assert note.contains(f"[preserved integration_worktree={iw.worktree_path}]")
    assert note.contains("hard_timeout during worktree cleanup")
    assert fs_read_text(f"{iw.worktree_path}/base.txt")? == "base\n"
    assert tgit_ok(iw.worktree_path, ["rev-parse", "HEAD"], 10000)? == iw.base_sha
}

test "integration cleanup preserves a directory held as an external CWD" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_rf_cleanup_cwd_{rand_u64()}"
    init_test_repo(dir)?
    let iw = create_integration_worktree(dir, "master", "cleanup_cwd")?
    let ready = f"{dir}/ready"
    let release = f"{dir}/release"
    let done = f"{dir}/done"
    let _ = t_shell(dir, "sh -c 'cd -- \"$1\" || exit 1; touch \"$2\"; for i in 1 2 3 4 5 6 7 8 9 10; do [ ! -e \"$3\" ] || break; sleep 0.5; done; cd /; touch \"$4\"' sh \"$@\" </dev/null >/dev/null 2>&1 & while [ ! -e \"$2\" ]; do sleep 0.01; done", [iw.worktree_path, ready, release, done])?
    let note = cleanup_integration_worktree_deadline(iw, now_ms() + 2000)?
    fs_write_text(release, "")?
    let _ = t_shell(dir, "while [ ! -e \"$1\" ]; do sleep 0.01; done", [done])?
    assert note.contains("open_fd_or_cwd")
    assert note.contains(f"[preserved integration_worktree={iw.worktree_path}]")
    assert fs_read_text(f"{iw.worktree_path}/base.txt")? == "base\n"
    assert cleanup_integration_worktree_deadline(iw, now_ms() + 2000)? == ""
}

test "refinery sees a frozen directory descriptor after the removal rename" with fs, exec, rand, env, fake_clock(2000) {
    let name = "refinery sees a frozen directory descriptor after the removal rename"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "mv", r#"
case "$5:$6" in
    *.cleanup_*:*/.mage_rm_*/item_*)
        [ ! -x "$5" ] || exit 1
        if ( : > "$5/late.txt" ) 2>/dev/null; then exit 1; fi
        [ "$(stat -c %a -- "${6%/*}")" = 300 ] || exit 1
        if ls -a -- "${6%/*}" >/dev/null 2>&1; then exit 1; fi
        setsid sh -c 'exec 9<"$1" || exit 1; touch "$1.ready"; for i in 1 2 3 4 5 6 7 8; do [ ! -e "$1.release" ] || break; sleep 0.5; done' sh "$5" </dev/null >/dev/null 2>&1 &
        while [ ! -e "$5.ready" ]; do sleep 0.01; done;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_rf_remove_dirfd_{rand_u64()}"
        init_test_repo(dir)?
        let iw = create_integration_worktree(dir, "master", "remove_dirfd")?
        let note = cleanup_integration_worktree_deadline(iw, now_ms() + 3000)?
        let _ = t_shell(dir, "for p in \"$1\".cleanup_*.ready; do [ -f \"$p\" ] || exit 1; touch \"${p%.ready}.release\"; done", [iw.worktree_path])?
        assert note.contains("open_fd_or_cwd")
        assert note.contains(f"[preserved integration_worktree={iw.worktree_path}]")
        assert fs_read_text(f"{iw.worktree_path}/base.txt")? == "base\n"
        fs_write_text(f"{iw.worktree_path}/base.txt", "editable\n")?
        fs_write_text(f"{iw.worktree_path}/new.txt", "editable\n")?
    }
}

test "vault prevents listing and live proc enumeration detects a late dirfd" with fs, exec, rand, env {
    let name = "vault prevents listing and live proc enumeration detects a late dirfd"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "find", r#"
case "$1" in
    /proc)
        [ "$(stat -c %a -- .mage_rm_fixture)" = 300 ] || exit 2
        if ls -a -- .mage_rm_fixture >/dev/null 2>&1; then exit 2; fi
        exec 9<.mage_rm_fixture/item_fixture || exit 2;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_rf_live_scan_{rand_u64()}"
        fs_mkdir_all(f"{dir}/source")?
        fs_write_text(f"{dir}/source/data", "keep\n")?
        let vault = f"{dir}/.mage_rm_fixture"
        let item = f"{vault}/item_fixture"
        let _ = t_shell(dir, rf_stage_cleanup_vault_script(), [f"{dir}/source", vault, item])?
        let vars: Map<str, str> = {}
        let (rc, out, _) = exec_run_ex("sh", ["-c", rf_remove_in_vault_script(), "sh", vault, item, rf_open_paths_script()], dir, vars, "", 3000)?
        assert rc != 0
        assert out == "open_fd_or_cwd"
        rf_recover_cleanup_vault(dir, vault, item, f"{dir}/source", "")?
        assert not fs_exists(vault)?
        assert fs_read_text(f"{dir}/source/data")? == "keep\n"
        let _ = t_shell("/tmp", "rm -rf -- \"$1\"", [dir])?
    }
}

priv fn t_unexpected_parked_entry(extra: str) -> Result<void, str> needs { fs, exec, rand, clock } {
    let dir = f"/tmp/mage_rf_parked_inventory_{rand_u64()}"
    t_make_promotion_fixture(dir)?
    let hook = f"{dir}/.git/hooks/reference-transaction"
    fs_write_text(hook, "#!/bin/sh\n[ \"$1\" = prepared ] || exit 0\nwhile read -r old new ref; do\n [ \"$ref\" != refs/heads/master ] || sleep 6\ndone\n")?
    let _ = t_shell(dir, "chmod +x \"$1\"", [hook])?
    let before = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
    let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "parked_inventory", "true", 10000, [], true, now_ms() + 3000)?
    assert not res.ok
    assert res.error_msg.contains("concurrent_base_edit_preserved: unexpected parked entry:")
    assert res.error_msg.contains(f"/parked/{extra}")
    assert fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    assert tgit_ok(dir, ["rev-parse", "HEAD"], 10000)? == before
    assert fs_read_text(f"{dir}/base.txt")? == "base\n"
    let parked = t_shell(dir, "for p in .mage-promotion-recovery_*/parked; do [ -d \"$p\" ] || exit 1; printf '%s' \"$p\"; done", [])?
    if extra == "new.txt" {
        assert fs_read_text(f"{dir}/{parked}/{extra}")? == "concurrent\n"
    } else {
        assert fs_is_dir(f"{dir}/{parked}/{extra}")
    }
    assert fs_read_text(f"{dir}/{parked}/base.txt")? == "promoted\n"
    let _ = t_shell(dir, "test -z \"$(find \"$1\" ! -perm -200 -print -quit)\"", [parked])?
    return Ok()
}

test "recovery preserves a file created during the first parked hash" with fs, exec, rand, env, fake_clock(2000) {
    let name = "recovery preserves a file created during the first parked hash"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", r#"
case "$3:$5:$6" in hash-object:--:*.mage-promotion-recovery_*/parked/base.txt)
    if [ ! -e "$2/.git/extra-injected" ]; then
        printf 'concurrent\n' > "${6%/base.txt}/new.txt" || exit 1
        touch "$2/.git/extra-injected"
    fi;;
esac
"#)?
    } else {
        t_unexpected_parked_entry("new.txt")?
    }
}

test "recovery preserves an unexpected empty parked directory" with fs, exec, rand, env, fake_clock(2000) {
    let name = "recovery preserves an unexpected empty parked directory"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", r#"
case "$3:$5:$6" in hash-object:--:*.mage-promotion-recovery_*/parked/base.txt)
    if [ ! -e "$2/.git/extra-injected" ]; then
        mkdir "${6%/base.txt}/extra" || exit 1
        touch "$2/.git/extra-injected"
    fi;;
esac
"#)?
    } else {
        t_unexpected_parked_entry("extra")?
    }
}

test "recovery keeps parked bytes when the removal rename carries an open dirfd" with fs, exec, rand, env, fake_clock(2000) {
    let name = "recovery keeps parked bytes when the removal rename carries an open dirfd"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "mv", r#"
case "$5:$6" in
    *.mage-promotion-recovery_*/parked:*/.mage_rm_*/item_*)
        [ ! -x "$5" ] || exit 1
        if ( : > "$5/late.txt" ) 2>/dev/null; then exit 1; fi
        [ "$(stat -c %a -- "${6%/*}")" = 300 ] || exit 1
        if ls -a -- "${6%/*}" >/dev/null 2>&1; then exit 1; fi
        setsid sh -c 'exec 9<"$1" || exit 1; touch "$1.ready"; for i in 1 2 3 4 5 6 7 8; do [ ! -e "$1.release" ] || break; sleep 0.5; done' sh "$5" </dev/null >/dev/null 2>&1 &
        while [ ! -e "$5.ready" ]; do sleep 0.01; done;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_rf_parked_dirfd_{rand_u64()}"
        t_make_promotion_fixture(dir)?
        let hook = f"{dir}/.git/hooks/reference-transaction"
        fs_write_text(hook, "#!/bin/sh\n[ \"$1\" = prepared ] || exit 0\nwhile read -r old new ref; do\n [ \"$ref\" != refs/heads/master ] || sleep 6\ndone\n")?
        let _ = t_shell(dir, "chmod +x \"$1\"", [hook])?
        let before = tgit_ok(dir, ["rev-parse", "HEAD"], 10000)?
        let res = integrate_branch_isolated_owned_deadline(dir, "master", "worker", "parked_dirfd", "true", 10000, [], true, now_ms() + 3000)?
        let parked = t_shell(dir, "for p in .mage-promotion-recovery_*/parked.ready; do [ -f \"$p\" ] || exit 1; touch \"${p%.ready}.release\"; printf '%s' \"${p%.ready}\"; done", [])?
        assert not res.ok
        assert res.error_msg.contains("open_fd_or_cwd")
        assert fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
        assert tgit_ok(dir, ["rev-parse", "HEAD"], 10000)? == before
        assert fs_read_text(f"{dir}/base.txt")? == "base\n"
        assert fs_read_text(f"{dir}/{parked}/base.txt")? == "promoted\n"
        fs_write_text(f"{dir}/{parked}/base.txt", "editable\n")?
        fs_write_text(f"{dir}/{parked}/new.txt", "editable\n")?
        let _ = t_shell("/tmp", "rm -rf -- \"$1\"", [dir])?
    }
}

test "vault restores the exact replacement installed after the first stat" with fs, exec, rand, env, fake_clock(2000) {
    let name = "vault restores the exact replacement installed after the first stat"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "stat", r#"
case "$4" in /tmp/.mage_rm_*/item_*/val.txt)
    "$MAGE_REFINERY_REAL_COMMAND" "$@" || exit $?
    printf 'atomic save\n' > "$4.tmp" || exit $?
    mv -T -- "$4.tmp" "$4" || exit $?
    "$MAGE_REFINERY_REAL_COMMAND" -c '%D:%i:%h' -- "$4" > .git/saved-inode || exit $?
    printf '%s\n' "$4" > .git/vault-entry
    exit 0;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_rf_post_stat_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        t_commit_cleanup_files(dir)?
        let iw = create_integration_worktree(dir, "master", "post_stat")?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [iw.worktree_path])
        let note = cleanup_integration_worktree(iw)?
        assert note.contains("quarantine_entry_inode_mismatch_after_move")
        assert note.contains(iw.worktree_path)
        assert not note.contains("quarantine_rollback_incomplete")
        let restored = t_shell(iw.worktree_path, "stat -c '%D:%i:%h' -- val.txt", [])?
        assert restored.trim() == fs_read_text(f"{dir}/.git/saved-inode")?.trim()
        assert restored.trim().ends_with(":1")
        assert fs_read_text(f"{iw.worktree_path}/val.txt")? == "atomic save\n"
        assert fs_read_text(f"{iw.worktree_path}/nested/deep/other.txt")? == "nested data\n"
        assert tgit_ok(iw.worktree_path, ["rev-parse", "HEAD"], 1000)? == iw.base_sha
        let saved = fs_read_text(f"{dir}/.git/vault-entry")?.trim()
        let item = saved[..saved.len() - 8]
        assert not fs_exists(item)?
        let _ = t_shell(dir, "test ! -e \"${1%/*}\"", [item])?
    }
}

test "registration timeout reports exact candidate paths without ownership" with fs, exec, rand, env, fake_clock(2000) {
    let name = "registration timeout reports exact candidate paths without ownership"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", r#"
if [ "$1:$2" = worktree:list ] && [ -f .git/delay-list ]; then
    sleep 1
fi
"#)?
    } else {
        let dir = f"/tmp/mage_rf_registration_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        let iw = create_integration_worktree(dir, "master", "slow_registration")?
        let path = iw.worktree_path
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [path])
        assert worktree_registration(dir, path, iw.temp_branch) == "match"
        assert worktree_registration(dir, path, "master") == "mismatch"
        fs_write_text(f"{dir}/.git/delay-list", "delay")?
        assert worktree_registration(dir, path, iw.temp_branch) == "inconclusive"
        let expected = f"[unverified integration_worktree={path}] (registration inconclusive)"
        assert cleanup_integration_worktree(iw)? == expected
        assert tgit_ok(path, ["rev-parse", "HEAD"], 1000)? == iw.base_sha
        assert fs_read_text(f"{path}/base.txt")? == "base\n"
    }
}

test "worktree setup recovers interrupted indexes and reports branch-only leftovers" with fs, exec, rand, env, fake_clock(2000) {
    let name = "worktree setup recovers interrupted indexes and reports branch-only leftovers"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "git", r#"
if [ "$1:$2:$3" = worktree:add:-b ]; then
    case "$4" in
      mage/floor) touch .git/checkout-was-started; exit 2;;
      mage/branch-only) "$MAGE_REFINERY_REAL_COMMAND" branch "$4" "$6" || exit $?; exit 2;;
      mage/initializing|mage/no-lock|mage/user-edits)
        "$MAGE_REFINERY_REAL_COMMAND" "$@" || exit $?
        admin=$("$MAGE_REFINERY_REAL_COMMAND" -C "$5" rev-parse --absolute-git-dir) || exit $?
        mv "$admin/index" "$admin/index.lock" || exit $?
        case "$4" in
          mage/initializing)
            printf 'initializing' > "$admin/locked"
            rm -- "$5/nested/deep/other.txt"
            exec sleep 5;;
          mage/no-lock) exit 2;;
          mage/user-edits)
            printf 'initializing' > "$admin/locked"
            printf 'user edits\n' > "$5/base.txt"
            printf 'user notes\n' > "$5/ignored.txt"
            exit 2;;
        esac;;
    esac
fi
"#)?
    } else {
        check_interrupted_setup_worktree()?
    }
}

priv fn check_interrupted_setup_worktree() -> Result<void, str> needs { fs, exec, rand, clock } {
    let dir = f"/tmp/mage_rf_partial_setup_{rand_u64()}"
    let repo = f"{dir}/repo"
    init_test_repo(repo)?
    defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
    t_commit_cleanup_files(repo)?
    fs_write_text(f"{repo}/.git/info/exclude", "ignored.txt\n")?
    let base = tgit_ok(repo, ["rev-parse", "HEAD"], 1000)?
    let floor = match rf_add_worktree(repo, f"{dir}/floor", "mage/floor", base, now_ms() + 1000) {
        Ok(_) => return Err("started below the worktree setup floor")
        Err(e) => e
    }
    assert floor.detail.starts_with("hard_timeout")
    assert not fs_exists(f"{repo}/.git/checkout-was-started")?
    for kind in ["initializing", "no-lock", "branch-only", "user-edits"] {
        let path = f"{dir}/{kind}"
        let branch = f"mage/{kind}"
        let failure = match rf_add_worktree(repo, path, branch, base, now_ms() + 2000) {
            Ok(_) => return Err(f"unexpected setup success: {kind}")
            Err(e) => e
        }
        let note = rf_setup_note(failure, false)
        if kind == "initializing" or kind == "no-lock" {
            if note != "" { return Err(f"{kind} setup was left behind: {note}") }
            if kind == "initializing" { assert failure.detail.starts_with("hard_timeout") }
            assert not fs_exists(path)?
            assert not fs_exists(f"{repo}/.git/worktrees/{kind}")?
            assert (tgit(repo, ["show-ref", "--verify", "--quiet", f"refs/heads/{branch}"], 1000)?).0 != 0
        } else if kind == "branch-only" {
            assert failure.branch == branch and failure.worktree == ""
            assert note.contains(f"[preserved branch={branch}]")
            assert tgit_ok(repo, ["rev-parse", branch], 1000)? == base
            assert not fs_exists(path)?
        } else {
            assert failure.branch == branch and failure.worktree == path
            assert note.contains("manual repair required")
            assert fs_read_text(f"{path}/base.txt")? == "user edits\n"
            assert fs_read_text(f"{path}/ignored.txt")? == "user notes\n"
            assert fs_exists(f"{repo}/.git/worktrees/{kind}/index.lock")?
        }
    }
    return Ok()
}

test "marker creation blocks a checkout switch while HEAD is frozen" with fs, exec, rand, env, fake_clock(2000) {
    let name = "marker creation blocks a checkout switch while HEAD is frozen"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "mkdir", r#"
case "$2" in /tmp/.mage_rm_*/.mage-committed)
    vault=$(dirname -- "$2") || exit 1
    chmod u+r -- "$vault" || exit 1
    for trash in "$vault"/.mage-trash.*; do
        admin=$(git -C "$trash" rev-parse --absolute-git-dir) || exit 1
        [ ! -w "$admin" ] && [ ! -w "$admin/HEAD" ] || exit 1
        if git -C "$trash" switch -q -c unrelated > .git/switch-error 2>&1; then exit 1; fi
        grep -F HEAD.lock .git/switch-error >/dev/null || exit 1
        [ ! -e "$admin/HEAD.lock" ] || exit 1
        touch .git/marker-switch-blocked
    done;;
esac
"#)?
    } else {
        let dir = f"/tmp/mage_rf_marker_switch_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        let iw = create_integration_worktree(dir, "master", "marker_switch")?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [iw.worktree_path])
        let note = cleanup_integration_worktree(iw)?
        if note != "" {
            let detail = fs_read_text(f"{dir}/.git/switch-error").unwrap_or("")
            let failure: Result<void, str> = Err(f"{note} {detail}")
            failure?
        }
        assert fs_exists(f"{dir}/.git/marker-switch-blocked")?
        assert not fs_exists(iw.worktree_path)?
        assert not tgit_ok(dir, ["worktree", "list", "--porcelain"], 1000)?.contains(iw.worktree_path)
    }
}

test "rollback restores staged files into a late read-only checkout" with fs, exec, rand, env, fake_clock(2000) {
    let name = "rollback restores staged files into a late read-only checkout"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "rmdir", r#"
for path do
    case "$(basename -- "$path")" in item_*)
        printf 'late draft\n' > "$path/draft.txt" || exit 1
        chmod 0555 -- "$path" "$path/nested" "$path/nested/deep" || exit 1;;
    esac
done
"#)?
    } else {
        let dir = f"/tmp/mage_rf_readonly_rollback_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        t_commit_cleanup_files(dir)?
        let iw = create_integration_worktree(dir, "master", "readonly_rollback")?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [iw.worktree_path])
        let note = cleanup_integration_worktree(iw)?
        assert note.contains("quarantine_rmdir_failed")
        assert note.contains(iw.worktree_path)
        assert not note.contains("quarantine_rollback_incomplete")
        assert fs_read_text(f"{iw.worktree_path}/draft.txt")? == "late draft\n"
        assert fs_read_text(f"{iw.worktree_path}/nested/deep/other.txt")? == "nested data\n"
        assert tgit_ok(iw.worktree_path, ["rev-parse", "HEAD"], 1000)? == iw.base_sha
        let _ = t_shell(iw.worktree_path, "test -w . && test -w nested && test -w nested/deep", [])?
    }
}

test "promotion retries a transient packed refs lock at the second check" with fs, exec, rand, env, fake_clock(2000) {
    let name = "promotion retries a transient packed refs lock at the second check"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "sh", r#"
if [ "$1" = -c ] && [ -d .git/mage-promotion-uncertain ] && [ ! -e .git/saw-packed-lock ]; then
    for lock do
        case "$lock" in */packed-refs.lock)
            (set -C; printf 'fixture\n' > "$lock") || exit 1
            "$MAGE_REFINERY_REAL_COMMAND" "$@"
            rc=$?
            rm -- "$lock" || exit 1
            touch .git/saw-packed-lock
            exit "$rc";;
        esac
    done
fi
"#)?
    } else {
        let dir = f"/tmp/mage_rf_second_lock_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        let res = integrate_branch_isolated(dir, "master", "worker", "second_lock", "true", 10000)?
        if not res.ok {
            let failure: Result<void, str> = Err(res.error_msg)
            failure?
        }
        assert fs_exists(f"{dir}/.git/saw-packed-lock")?
        assert not fs_exists(f"{dir}/.git/packed-refs.lock")?
        assert not fs_exists(f"{dir}/.git/mage-promotion-uncertain")?
    }
}

test "checkout switched before the freeze survives cleanup registered and writable" with fs, exec, rand, env, fake_clock(2000) {
    let name = "checkout switched before the freeze survives cleanup registered and writable"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "rmdir", r#"
for path do
    case "$(basename -- "$path")" in item_*)
        vault=$(dirname -- "$path") || exit 1
        chmod u+r -- "$vault" || exit 1
        for trash in "$vault"/.mage-trash.*; do
            git -C "$trash" switch -q -c unrelated || exit 1
        done;;
    esac
done
"#)?
    } else {
        let dir = f"/tmp/mage_rf_before_freeze_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        t_commit_cleanup_files(dir)?
        let iw = create_integration_worktree(dir, "master", "before_freeze")?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [iw.worktree_path])
        let note = cleanup_integration_worktree(iw)?
        assert note.contains("worktree_ownership_changed")
        assert note.contains(iw.worktree_path)
        assert worktree_registration(dir, iw.worktree_path, "unrelated") == "match"
        assert fs_read_text(f"{iw.worktree_path}/nested/deep/other.txt")? == "nested data\n"
        let admin = tgit_ok(iw.worktree_path, ["rev-parse", "--absolute-git-dir"], 1000)?
        let _ = t_shell(iw.worktree_path, "test -w . && test -w \"$1\" && test -w \"$1/HEAD\" && test ! -e \"$1/locked\"", [admin])?
    }
}

test "worktree purge runs with frozen admin and abort restores exact modes" with fs, exec, rand, env, fake_clock(2000) {
    let name = "worktree purge runs with frozen admin and abort restores exact modes"
    if env_get("MAGE_REFINERY_TEST_SHIM").unwrap_or("") != name {
        t_run_refinery_shim(name, "chmod", r#"
if [ -f .git/admin-probe ]; then
    admin=$(cat .git/admin-probe)
    case "$1" in
        -R)
            case "$(basename -- "$4")" in
                .mage-trash.*)
                    [ "$(stat -c %a -- "$admin")" = 555 ] || exit 1
                    [ "$(stat -c %a -- "$admin/HEAD")" = 444 ] || exit 1
                    printf '%s\n' "$4" > .git/purge-probe;;
            esac;;
        a-w)
            if [ "$3" = "$admin" ] && [ -e .git/abort-freeze ]; then
                "$MAGE_REFINERY_REAL_COMMAND" "$@" || exit 1
                exit 1
            fi;;
        =775)
            if [ "$3" = "$admin" ] && [ ! -e .git/abort-freeze ]; then
                [ -s .git/purge-probe ] && [ ! -e "$(cat .git/purge-probe)" ] || exit 1
                [ "$(stat -c %a -- "$admin/HEAD")" = 664 ] || exit 1
                touch .git/thaw-probe
            fi;;
    esac
fi
"#)?
    } else {
        let dir = f"/tmp/mage_rf_admin_modes_{rand_u64()}"
        init_test_repo(dir)?
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
        let iw = create_integration_worktree(dir, "master", "admin_modes")?
        let path = iw.worktree_path
        defer t_shell("/tmp", "rm -rf -- \"$1\"", [path])
        let admin = tgit_ok(path, ["rev-parse", "--absolute-git-dir"], 1000)?
        let _ = t_shell(dir, "chmod 0775 -- \"$1\" && chmod 0664 -- \"$1/HEAD\"", [admin])?
        fs_write_text(f"{dir}/.git/admin-probe", admin)?
        fs_write_text(f"{dir}/.git/abort-freeze", "yes")?
        let note = cleanup_integration_worktree(iw)?
        assert note.contains("worktree_admin_freeze_failed")
        assert t_shell(dir, "stat -c %a -- \"$1\" \"$1/HEAD\"", [admin])? == "775\n664"
        assert not fs_exists(f"{admin}/locked")?
        assert fs_read_text(f"{path}/base.txt")? == "base\n"
        let _ = t_shell(dir, "rm -- .git/abort-freeze", [])?
        assert cleanup_integration_worktree(iw)? == ""
        assert fs_exists(f"{dir}/.git/thaw-probe")?
        assert not fs_exists(path)?
    }
}

test "committed cleanup recovery purges trash and restores exact admin modes" with fs, exec, rand {
    let dir = f"/tmp/mage_rf_recover_modes_{rand_u64()}"
    let admin = f"{dir}/admin"
    let vault = f"{dir}/vault"
    let trash = f"{vault}/.mage-trash.fixture"
    let dest = f"{dir}/checkout"
    fs_mkdir_all(admin)?
    defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
    fs_mkdir_all(trash)?
    fs_mkdir_all(f"{vault}/.mage-committed")?
    fs_write_text(f"{trash}/tracked.txt", "discard\n")?
    fs_write_text(f"{admin}/HEAD", "ref: refs/heads/worker\n")?
    fs_write_text(f"{vault}/.mage-admin-modes", "775 664\n")?
    let _ = t_shell(dir, "chmod 0555 -- \"$1\" && chmod 0444 -- \"$1/HEAD\" && chmod 0300 -- \"$2\"", [admin, vault])?
    rf_recover_cleanup_vault(dir, vault, f"{vault}/item_fixture", dest, admin)?
    assert not fs_exists(vault)?
    assert not fs_exists(dest)?
    assert t_shell(dir, "stat -c %a -- \"$1\" \"$1/HEAD\"", [admin])? == "775\n664"
}

test "integration cleanup reports moved and stale registrations for missing paths" with fs, exec, rand, fake_clock(2000) {
    let dir = f"/tmp/mage_rf_missing_{rand_u64()}"
    let moved = f"{dir}/saved checkout"
    init_test_repo(dir)?
    defer t_shell("/tmp", "rm -rf -- \"$1\"", [dir])
    let iw = create_integration_worktree(dir, "master", "moved_checkout")?
    let original = iw.worktree_path
    defer t_shell("/tmp", "rm -rf -- \"$1\"", [original])
    let _ = tgit_ok(dir, ["worktree", "move", original, moved], 1000)?
    fs_write_text(f"{moved}/draft.txt", "draft\n")?
    assert not fs_exists(original)?
    assert cleanup_integration_worktree(iw)?.contains(f"[preserved integration_worktree={moved}]")
    assert fs_read_text(f"{moved}/draft.txt")? == "draft\n"
    let _ = tgit_ok(dir, ["worktree", "move", moved, original], 1000)?
    let _ = t_shell(dir, "mv -- \"$1\" \"$2\"", [original, moved])?
    assert cleanup_integration_worktree(iw)? == f"[stale worktree={original}]"
    assert fs_read_text(f"{moved}/draft.txt")? == "draft\n"
    let _ = tgit_ok(dir, ["worktree", "prune", "--expire", "now"], 1000)?
    assert cleanup_integration_worktree(iw)? == ""
}

test "e2e repair single-commit atomic promotion matches evaluated SHA with no double merge" with capture_io, fs, net, exec, env, fake_clock(10000), async, rand {
    let dir = f"/tmp/mage_e2e_repair_single_{rand_u64()}"
    let base_sha = e2e_init_repo(dir, "val.txt", "broken\n")?
    let sha_log = f"/tmp/mage_e2e_eval_sha_{rand_u64()}.log"
    let oracle_script = f"/tmp/mage_e2e_oracle_single_{rand_u64()}.sh"
    let script_body = f"#!/bin/sh\nsha=$(git rev-parse HEAD)\nif grep -q fixed val.txt; then\n  printf '%s\\n' \"$sha\" >> {sha_log}\n  printf '%s\\n' '{{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}}'\nelse\n  printf '%s\\n' '{{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}}]}}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)

    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv, "val.txt", "fixed\n", ch)
        rep_res = run_repair_core(
            dir,
            oracle_script,
            url,
            "test-key",
            "gpt-4o-mini",
            2,
            1,
            1,
            1,
            6,
            4096,
            500000,
            10000,
            false,
            60000,
            [],
            "test -f val.txt",
            f"{dir}/.mage/repair_trace.jsonl"
        )
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let _ = recv(ch)
    let summary = rep_res?
    assert summary.ok
    assert summary.final_score == 1
    assert summary.total == 1
    assert summary.final_holdout_score == 1
    assert summary.holdout_total == 1
    assert summary.stop_reason == "oracle_100_pct"

    let promoted_sha = e2e_git_ok(dir, ["rev-parse", f"refs/heads/{summary.base_branch}"])?
    assert promoted_sha != base_sha
    let logged = fs_read_text(sha_log)?.trim()
    let logged_lines = logged.lines()
    assert logged_lines.len() == 1
    assert logged_lines[0].trim() == promoted_sha

    let merge_count = e2e_git_ok(dir, ["rev-list", "--merges", "--count", "HEAD"])?
    assert merge_count == "1"
    assert fs_read_text(f"{dir}/val.txt")?.trim() == "fixed"
}

test "e2e repair failed promotion does not mutate shared oracle score" with capture_io, fs, net, exec, env, fake_clock(20000), async, rand {
    let dir = f"/tmp/mage_e2e_repair_failprom_{rand_u64()}"
    let base_sha = e2e_init_repo(dir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_oracle_dirty_{rand_u64()}.sh"
    let script_body = f"#!/bin/sh\nif grep -q fixed val.txt; then\n  printf 'user_concurrent_edit\\n' > {dir}/val.txt\n  printf '%s\\n' '{{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}}'\nelse\n  printf '%s\\n' '{{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}}]}}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)

    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv, "val.txt", "fixed\n", ch)
        rep_res = run_repair_core(
            dir,
            oracle_script,
            url,
            "test-key",
            "gpt-4o-mini",
            2,
            1,
            1,
            1,
            6,
            4096,
            500000,
            10000,
            false,
            60000,
            [],
            "true",
            ""
        )
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let _ = recv(ch)
    let summary = rep_res?
    assert not summary.ok
    assert summary.final_score == 0
    assert summary.initial_score == 0
    assert summary.waves.len() == 1
    assert summary.waves[0].merges_ok == 0
    assert summary.waves[0].merges_failed == 1
    assert summary.waves[0].reports[0].failure_phase == "base_dirty"
    let head_now = e2e_git_ok(dir, ["rev-parse", f"refs/heads/{summary.base_branch}"])?
    assert head_now == base_sha
}

test "refinery rejects empty verifier as unverified and catches post-verify HEAD mutation" with fs, exec, rand, fake_clock(5000) {
    let dir = f"/tmp/mage_e2e_rf_unver_{rand_u64()}"
    let _ = e2e_init_repo(dir, "base.txt", "base\n")?
    let _ = e2e_git_ok(dir, ["checkout", "-b", "w1"])?
    fs_write_text(f"{dir}/w.txt", "hello\n")?
    let _ = e2e_git_ok(dir, ["add", "w.txt"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "w1"])?
    let _ = e2e_git_ok(dir, ["checkout", "master"])?

    let res_unver = integrate_branch_isolated(dir, "master", "w1", "t_unver", "", 30000)?
    assert res_unver.ok
    assert res_unver.verify_status == "unverified"
    assert not res_unver.evidence.verify_passed
    assert not evidence_matches_rev(res_unver.evidence, res_unver.merged_sha, res_unver.tree_sha)

    let _ = e2e_git_ok(dir, ["checkout", "-b", "w2"])?
    fs_write_text(f"{dir}/w2.txt", "second\n")?
    let _ = e2e_git_ok(dir, ["add", "w2.txt"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "w2"])?
    let _ = e2e_git_ok(dir, ["checkout", "master"])?
    let head_before = e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])?

    let mutate_cmd = "echo sneaky > sneaky.txt && git add sneaky.txt && git -c user.name=x -c user.email=x@y commit -m sneaky"
    let res_mut = integrate_branch_isolated(dir, "master", "w2", "t_mut", mutate_cmd, 30000)?
    assert not res_mut.ok
    assert res_mut.failure_phase == "evidence_mismatch"
    let head_after = e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])?
    assert head_after == head_before
}

test "refinery and repair reject verifier or oracle that dirties tracked or untracked files before promotion" with capture_io, fs, net, exec, env, fake_clock(80000), async, rand {
    let dir = f"/tmp/mage_e2e_workflow_dirty_verify_{rand_u64()}"
    let _ = e2e_init_repo(dir, "base.txt", "base\n")?
    let _ = e2e_git_ok(dir, ["checkout", "-b", "w_tracked"])?
    fs_write_text(f"{dir}/feat.txt", "feature\n")?
    let _ = e2e_git_ok(dir, ["add", "feat.txt"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "feat"])?
    let _ = e2e_git_ok(dir, ["checkout", "master"])?
    let head_before = e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])?

    let res_tracked = integrate_branch_isolated(dir, "master", "w_tracked", "t_dirty_tracked", "printf 'mutated\\n' >> base.txt", 30000)?
    assert not res_tracked.ok
    assert res_tracked.failure_phase == "dirty_after_verify"
    assert res_tracked.error_msg.starts_with("dirty_after_verify")
    assert e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])? == head_before

    let res_untracked = integrate_branch_isolated(dir, "master", "w_tracked", "t_dirty_untracked", "printf 'leftover\\n' > extra_untracked.txt", 30000)?
    assert not res_untracked.ok
    assert res_untracked.failure_phase == "dirty_after_verify"
    assert e2e_git_ok(dir, ["rev-parse", "refs/heads/master"])? == head_before

    let rdir = f"/tmp/mage_e2e_workflow_dirty_oracle_{rand_u64()}"
    let rbase = e2e_init_repo(rdir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_workflow_oracle_tamper_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nif grep -q fixed val.txt; then\n  printf 'tampered_by_oracle\\n' >> val.txt\n  printf '%s\\n' '{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}'\nelse\n  printf '%s\\n' '{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}]}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)
    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv, "val.txt", "fixed\n", ch)
        rep_res = run_repair_core(rdir, oracle_script, url, "k", "gpt-4o-mini", 2, 1, 1, 1, 6, 4096, 500000, 10000, false, 60000, [], "true", "")
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let _ = recv(ch)
    let summary = rep_res?
    assert not summary.ok
    assert summary.waves.len() == 1
    assert summary.waves[0].merges_ok == 0
    assert summary.waves[0].reports[0].failure_phase == "dirty_after_verify"
    assert e2e_git_ok(rdir, ["rev-parse", f"refs/heads/{summary.base_branch}"])? == rbase
}

test "tracked .mage/config.toml and untracked .mage/spill/x.log are both rejected by integration cleanliness" with fs, exec, fake_clock(90000), rand {
    let dir = f"/tmp/mage_e2e_workflow_p01_{rand_u64()}"
    let _ = e2e_init_repo(dir, "base.txt", "base\n")?
    let base_br = e2e_git_ok(dir, ["rev-parse", "--abbrev-ref", "HEAD"])?
    fs_mkdir_all(f"{dir}/.mage")?
    fs_write_text(f"{dir}/.mage/config.toml", "default_route = \"main\"\n")?
    let _ = e2e_git_ok(dir, ["add", ".mage/config.toml"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "track mage config"])?
    let base_before = e2e_git_ok(dir, ["rev-parse", f"refs/heads/{base_br}"])?

    let _ = e2e_git_ok(dir, ["checkout", "-b", "w_cfg_dirty"])?
    fs_write_text(f"{dir}/feat.txt", "feature\n")?
    let _ = e2e_git_ok(dir, ["add", "feat.txt"])?
    let _ = e2e_git_ok(dir, ["commit", "-m", "add feat"])?
    let _ = e2e_git_ok(dir, ["checkout", base_br])?

    let r_tracked = integrate_branch_isolated(
        dir,
        base_br,
        "w_cfg_dirty",
        "t_tracked_cfg",
        "echo tampered >> .mage/config.toml",
        15000
    )?
    assert not r_tracked.ok
    assert r_tracked.failure_phase == "dirty_after_verify"
    assert r_tracked.error_msg.contains("dirty_after_verify")
    assert e2e_git_ok(dir, ["rev-parse", f"refs/heads/{base_br}"])? == base_before

    let r_evil_untracked = integrate_branch_isolated(
        dir,
        base_br,
        "w_cfg_dirty",
        "t_untracked_evil",
        "echo sneaked > .mage/evil.txt",
        15000
    )?
    assert not r_evil_untracked.ok
    assert r_evil_untracked.failure_phase == "dirty_after_verify"
    assert e2e_git_ok(dir, ["rev-parse", f"refs/heads/{base_br}"])? == base_before

    let r_spill = integrate_branch_isolated(
        dir,
        base_br,
        "w_cfg_dirty",
        "t_spill_rejected",
        "mkdir -p .mage/spill && echo log > .mage/spill/x.log",
        15000
    )?
    assert not r_spill.ok
    assert r_spill.failure_phase == "dirty_after_verify"
    assert r_spill.error_msg.contains("[preserved integration_worktree=")
    assert e2e_git_ok(dir, ["rev-parse", f"refs/heads/{base_br}"])? == base_before
}

priv fn candidate(root: str, linked: bool) -> Result<(str, str), str> needs { fs, exec } {
    let repo = fixture_init_fixture(root, "mkdir reports\necho weekly >reports/old.txt\nchmod 0644 reports/old.txt")?
    let _ = fixture_checked(repo, r#"
git switch -qc rename
git mv reports/old.txt reports/new.txt
git commit -qm rename
git switch -q main
"#)?
    let mut base = repo
    if linked {
        base = f"{root}/owner"
        let _ = fixture_checked(repo, f"git switch -qc parked\ngit worktree add -q {base} main")?
    }
    let _ = fixture_checked(base, "chmod 0700 reports\nchmod 0644 reports/old.txt")?
    return Ok((repo, base))
}

priv fn renamed() -> str {
    return r#"grep -qx weekly reports/new.txt && test ! -e reports/old.txt && test "$(stat -c %a reports)" = 700"#
}

priv fn rename_check(linked: bool, transaction: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let root = f"/tmp/scenario_rename_{rand_u64()}"
    defer fixture_dispose(root)
    let (repo, base) = candidate(root, linked)?
    if transaction {
        let hook = f"{repo}/.git/hooks/reference-transaction"
        fs_write_text(hook, f"#!/bin/sh\nif test \"$1\" = prepared && grep -q ' refs/heads/main$'; then stat -c %a {base}/reports >{root}/during; fi\n")?
        fs_chmod(hook, 448)?
    }
    let res = integrate_branch_isolated(repo, "main", "rename", "reports", renamed(), 10000)?
    assert res.ok and res.verify_exit_code == 0
    let head = fixture_checked(base, "git rev-parse HEAD")?
    let tree = fixture_checked(base, "git rev-parse 'HEAD^{tree}'")?
    assert res.merged_sha == head and res.tree_sha == tree
    assert evidence_matches_rev(res.evidence, head, tree)
    let _ = fixture_checked(base, renamed())?
    assert fixture_checked(base, "git status --porcelain")? == ""
    if transaction { assert fs_read_text(f"{root}/during")?.trim() == "700" }
    if linked { fixture_unchanged(repo)? }
    return Ok()
}

priv fn mid_verify(kind: str, linked: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let root = f"/tmp/scenario_drift_{rand_u64()}"
    defer fixture_dispose(root)
    let (repo, base) = candidate(root, linked)?
    let mut change = ""
    if kind == "base_mode" {
        change = f"chmod 0710 {base}/reports"
    } else if kind == "base_file_mode" {
        change = f"chmod 0600 {base}/reports/old.txt"
    } else if kind == "base_head" {
        change = f"git -C {base} commit -qm concurrent --allow-empty"
    } else if kind == "base_index" {
        change = f"echo human >{base}/old.txt && git -C {base} add old.txt"
    } else if kind == "base_draft" {
        change = f"echo draft >{base}/reports/old.txt"
    } else if kind == "ignored" {
        change = f"echo /reports/new.txt >>{repo}/.git/info/exclude && echo local >{base}/reports/new.txt"
    } else if kind == "marker" {
        change = f"mkdir {repo}/.git/mage-promotion-uncertain && echo inspect >{repo}/.git/mage-promotion-uncertain/owner"
    } else if kind == "verify_mode" {
        change = "chmod 0755 reports"
    } else if kind == "verify_file_mode" {
        change = "chmod 0600 reports/new.txt"
    } else if kind == "verify_head" {
        change = "git commit --allow-empty -qm later"
    } else if kind == "verify_bytes" {
        change = "echo untested >reports/new.txt"
    } else {
        return Err(kind)
    }
    let cmd = renamed() + f" && ({change}) && echo reached >{root}/gate"
    let res = integrate_branch_isolated(repo, "main", "rename", "drift", cmd, 10000)?
    assert fs_read_text(f"{root}/gate")? == "reached\n"
    assert not res.ok and res.verify_exit_code == 0
    if kind == "base_head" {
        assert fixture_checked(base, "git log -1 --format=%s")? == "concurrent"
        assert fixture_checked(base, "git rev-parse HEAD^")? == fixture_checked(base, "git rev-parse base")?
    } else {
        assert fixture_checked(base, "git rev-parse HEAD")? == fixture_checked(base, "git rev-parse base")?
    }
    if kind == "base_index" {
        assert fixture_checked(base, "git show :old.txt")? == "human"
        assert fs_read_text(f"{base}/old.txt")? == "human\n"
    }
    if kind == "ignored" {
        assert fs_read_text(f"{base}/reports/new.txt")? == "local\n"
    } else {
        assert not fs_exists(f"{base}/reports/new.txt")?
    }
    let expected_dir = if kind == "base_mode" { "710" } else { "700" }
    let expected_file = if kind == "base_file_mode" { "600" } else { "644" }
    let expected_text = if kind == "base_draft" { "draft\n" } else { "weekly\n" }
    assert fixture_checked(base, "stat -c %a reports")? == expected_dir
    assert fixture_checked(base, "stat -c %a reports/old.txt")? == expected_file
    assert fs_read_text(f"{base}/reports/old.txt")? == expected_text
    if kind == "marker" {
        assert fs_read_text(f"{repo}/.git/mage-promotion-uncertain/owner")? == "inspect\n"
    }
    if linked { fixture_unchanged(repo)? }
    return Ok()
}

priv fn interrupted_transaction(linked: bool, phase: str) -> Result<void, str> needs { fs, exec, rand, clock } {
    let root = f"/tmp/scenario_transaction_{rand_u64()}"
    defer fixture_dispose(root)
    let (repo, base) = candidate(root, linked)?
    let _ = fixture_checked(base, "chmod 0600 reports/old.txt")?
    let hook = f"{repo}/.git/hooks/reference-transaction"
    fs_write_text(hook, f"#!/bin/sh\nif test \"$1\" = {phase} && grep -q ' refs/heads/main$'; then touch {root}/entered; sleep 6; touch {root}/late; fi\n")?
    fs_chmod(hook, 448)?
    let res = integrate_branch_isolated_owned_deadline(repo, "main", "rename", "timeout", renamed(), 10000, ["reports/old.txt", "reports/new.txt"], false, now_ms() + 2500)?
    assert fs_exists(f"{root}/entered")? and not fs_exists(f"{root}/late")?
    assert not res.ok
    let marker = f"{repo}/.git/mage-promotion-uncertain"
    if phase == "prepared" {
        fixture_unchanged(base)?
        assert fs_read_text(f"{base}/reports/old.txt")? == "weekly\n"
        assert fixture_checked(base, "stat -c %a reports/old.txt")? == "600"
        assert not fs_exists(f"{base}/reports/new.txt")?
        assert not fs_exists(marker)?
    } else {
        assert fixture_checked(base, "git rev-parse HEAD")? == res.merged_sha
        assert res.error_msg.contains("advanced") or res.error_msg.contains("uncertain")
        if fs_exists(marker)? {
            let blocked = integrate_branch_isolated(repo, "main", "rename", "blocked", "true", 10000)?
            assert not blocked.ok
            assert fs_exists(marker)?
        } else {
            let _ = fixture_checked(base, renamed())?
            assert fixture_checked(base, "git status --porcelain")? == ""
        }
    }
    assert fixture_checked(base, "stat -c %a reports")? == "700"
    if not fs_exists(marker)? {
        let _ = fixture_checked(base, r#"
test ! -e "$(git rev-parse --absolute-git-dir)/index.lock"
test ! -e "$(git rev-parse --absolute-git-dir)/HEAD.lock"
test ! -e "$(git rev-parse --git-common-dir)/refs/heads/main.lock"
"#)?
    }
    return Ok()
}

priv fn two_candidates(linked: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let root = f"/tmp/scenario_parallel_{rand_u64()}"
    defer fixture_dispose(root)
    let (repo, base) = candidate(root, linked)?
    let a = create_integration_worktree(repo, "main", "first")?
    let b = create_integration_worktree(repo, "main", "second")?
    assert a.base_sha == b.base_sha
    let ha = fixture_checked(a.worktree_path, "echo first >a\ngit add a\ngit commit -qm first\ngit rev-parse HEAD")?
    let hb = fixture_checked(b.worktree_path, "echo second >b\ngit add b\ngit commit -qm second\ngit rev-parse HEAD")?
    let ta = fixture_checked(a.worktree_path, "git rev-parse 'HEAD^{tree}'")?
    let tb = fixture_checked(b.worktree_path, "git rev-parse 'HEAD^{tree}'")?
    promote_integration_commit(a, ha, ta)?
    assert promote_integration_commit(b, hb, tb).is_err()
    assert fixture_checked(base, "git rev-parse HEAD")? == ha
    assert fs_read_text(f"{base}/a")? == "first\n"
    assert not fs_exists(f"{base}/b")?
    assert fs_read_text(f"{b.worktree_path}/b")? == "second\n"
    assert fixture_checked(base, "git status --porcelain")? == ""
    assert not fs_exists(f"{repo}/.git/mage-promotion-uncertain")?
    let _ = cleanup_integration_worktree(a)?
    let _ = cleanup_integration_worktree(b)?
    return Ok()
}

test "renaming the only file in a private directory keeps its verified mode on main" with fs, exec, rand, fake_clock(536001) {
    rename_check(false, false)?
}

test "linked base owns its own directory policy" with fs, exec, rand, fake_clock(536001) {
    rename_check(true, false)?
}

test "no transient directory widening during a prepared promotion" with fs, exec, rand, fake_clock(536001) {
    rename_check(false, true)?
    rename_check(true, true)?
}

test "reject stale evidence when directory policy changed in the owning checkout" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_mode", false)?
    mid_verify("base_mode", true)?
}

test "reject stale evidence when source file permissions changed in the owning checkout" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_file_mode", false)?
    mid_verify("base_file_mode", true)?
}

test "reject stale evidence when another writer advanced the branch with identical tree bytes" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_head", false)?
    mid_verify("base_head", true)?
}

test "reject stale evidence when a human staged an independent edit" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_index", false)?
    mid_verify("base_index", true)?
}

test "reject stale evidence when the source gained unstaged draft contents" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_draft", false)?
    mid_verify("base_draft", true)?
}

test "reject stale evidence when an ignored draft appeared at the rename destination" with fs, exec, rand, fake_clock(536001) {
    mid_verify("ignored", false)?
    mid_verify("ignored", true)?
}

test "reject stale evidence when another transaction acquired the common marker" with fs, exec, rand, fake_clock(536001) {
    mid_verify("marker", false)?
    mid_verify("marker", true)?
}

test "reject stale evidence when verification changed directory permissions" with fs, exec, rand, fake_clock(536001) {
    mid_verify("verify_mode", false)?
    mid_verify("verify_mode", true)?
}

test "reject stale evidence when verification changed file permissions without changing Git mode" with fs, exec, rand, fake_clock(536001) {
    mid_verify("verify_file_mode", false)?
    mid_verify("verify_file_mode", true)?
}

test "reject stale evidence when verification committed an identical tree" with fs, exec, rand, fake_clock(536001) {
    mid_verify("verify_head", false)?
    mid_verify("verify_head", true)?
}

test "reject stale evidence when verification rewrote tracked content" with fs, exec, rand, fake_clock(536001) {
    mid_verify("verify_bytes", false)?
    mid_verify("verify_bytes", true)?
}

test "primary prepared timeout restores private source and ancestor modes" with fs, exec, rand, fake_clock(536001) {
    interrupted_transaction(false, "prepared")?
}

test "primary committed timeout requires a verified checkout or persistent uncertainty" with fs, exec, rand, fake_clock(536001) {
    interrupted_transaction(false, "committed")?
}

test "primary stale parallel candidate cannot replace a just promoted sibling" with fs, exec, rand, fake_clock(536001) {
    two_candidates(false)?
}

test "linked prepared timeout restores private source and ancestor modes" with fs, exec, rand, fake_clock(536001) {
    interrupted_transaction(true, "prepared")?
}

test "linked committed timeout requires a verified checkout or persistent uncertainty" with fs, exec, rand, fake_clock(536001) {
    interrupted_transaction(true, "committed")?
}

test "linked stale parallel candidate cannot replace a just promoted sibling" with fs, exec, rand, fake_clock(536001) {
    two_candidates(true)?
}

test "refinery promotion refuses to overwrite ignored local file in base checkout" with fs, exec, fake_clock(1000), rand {
    let tag = f"{rand_u64()}"
    let repo = f"/tmp/mage_p03_ignored_{tag}"
    fs_mkdir_all(repo)?
    let g1 = exec_run("git", ["-C", repo, "init", "-b", "main"], "/tmp", 10000)?
    assert g1.0 == 0
    let _ = exec_run("git", ["-C", repo, "config", "user.name", "Test"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "config", "user.email", "test@local"], "/tmp", 5000)?
    fs_write_text(f"{repo}/.gitignore", "local.secret\n")?
    fs_write_text(f"{repo}/app.txt", "base\n")?
    let _ = exec_run("git", ["-C", repo, "add", ".gitignore", "app.txt"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "commit", "-m", "init"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "checkout", "-b", "feat_ignored"], "/tmp", 5000)?
    fs_write_text(f"{repo}/local.secret", "incoming tracked\n")?
    let _ = exec_run("git", ["-C", repo, "add", "-f", "local.secret"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "commit", "-m", "add tracked ignored file"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "checkout", "main"], "/tmp", 5000)?
    fs_write_text(f"{repo}/local.secret", "precious local config\n")?

    let ir = integrate_branch_isolated_owned(repo, "main", "feat_ignored", "t_p03", "", 30000, ["local.secret"], false)?
    assert not ir.ok
    assert ir.error_msg.contains("base_ignored_or_untracked_collision")
    let kept = fs_read_text(f"{repo}/local.secret")?
    assert kept == "precious local config\n"
    let _ = exec_run("rm", ["-r", "--", repo], "/tmp", 10000)
}

test "repair stops on a clean pre-promotion timeout" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("rollback")?
}

test "repair reports a post-promotion timeout without masking the advanced ref" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("posthook")?
}

test "repair withholds the checkout score after uncertain promotion" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("uncertain")?
}

test "repair stops a four second integration checkout hook and reports preserved data" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("integration")?
}

test "team reports one timeout phase after uncertain promotion" with fs, exec, net, env, async, rand {
    check_team_checkout("uncertain")?
}

test "team restores and reports the surviving worktree after partial removal" with fs, exec, net, env, async, rand {
    check_team_checkout("cleanup_failure")?
}

test "team preserves the worker when a writer closes after status starts" with fs, exec, net, env, async, rand {
    check_team_checkout("status_writer")?
}

test "team uses a randomized root and preserves a frozen worktree with an open dirfd after rename" with fs, exec, net, env, async, rand {
    check_team_checkout("dirfd")?
}

test "team preserves a worker checkout switched after lock" with fs, exec, net, env, async, rand {
    check_team_checkout("switched")?
}

test "team reports hard_timeout on integration timeout" with fs, exec, net, env, async, rand {
    check_team_checkout("integration_timeout")?
}

test "session keeps delegation notes beside a fixed submission on success and failure" with fs, exec, net, env, async, rand {
    check_delegation_session("success", true)?
    check_delegation_session("failure", false)?
}

test "delegate session carries uncertain promotion state into its summary" with fs, exec, net, env, async, rand {
    check_delegation_session("uncertain", true)?
}

test "delegate stops on a pre-existing promotion marker without a timeout" with fs, exec, net, env, async, rand {
    check_delegation_session("preexisting", true)?
}

test "delegate retains checkout verification when promotion marker removal fails" with fs, exec, net, env, async, rand {
    check_delegation_session("marker_failure", true)?
}

test "delegate retains checkout verification when promotion marker removal times out" with fs, exec, net, env, async, rand {
    check_delegation_session("marker_timeout", true)?
}

test "swarm session stops parent verification after child integration" with fs, exec, net, env, async, rand {
    check_session_final_verify_deadline(true)?
}

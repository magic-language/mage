struct IntegrationWorktree {
    repo_dir: str
    worktree_path: str
    temp_branch: str
    base_branch: str
    base_sha: str
}

struct RevisionEvidence {
    task_id: str
    tree_sha: str
    head_sha: str
    verify_cmd: str
    verify_passed: bool
    verify_exit_code: i64
    checked_at_ms: i64
}

struct IsolatedMergeResult {
    ok: bool
    merged_sha: str
    tree_sha: str
    failure_phase: str
    conflicts: i64
    verify_exit_code: i64
    verify_output: str
    error_msg: str
    evidence: RevisionEvidence
}

fn evidence_matches_rev(ev: RevisionEvidence, current_head_sha: str, current_tree_sha: str) -> bool {
    if not ev.verify_passed {
        return false
    }
    let ch = current_head_sha.trim()
    let ct = current_tree_sha.trim()
    if ch == "" or ct == "" {
        return false
    }
    return ev.head_sha == ch and ev.tree_sha == ct
}

fn create_integration_worktree(
    repo_dir: str,
    base_branch: str,
    run_id: str
) -> Result<IntegrationWorktree, str> needs { fs, exec, rand } {
    let _ = fs_exists(repo_dir)
    let _ = rand_u64()
    if false {
        let _ = exec_run("true", [], "", 100)
    }
    let _ = base_branch
    let _ = run_id
    return Err("refinery: create_integration_worktree not implemented")
}

fn cleanup_integration_worktree(iw: IntegrationWorktree) -> Result<void, str> needs { fs, exec } {
    let _ = fs_exists(iw.worktree_path)
    if false {
        let _ = exec_run("true", [], "", 100)
    }
    return Ok()
}

fn integrate_branch_isolated(
    repo_dir: str,
    base_branch: str,
    worker_branch: str,
    task_id: str,
    verify_cmd: str,
    verify_timeout_ms: i64
) -> Result<IsolatedMergeResult, str> needs { fs, exec, clock, rand } {
    let _ = now_ms()
    let _ = fs_exists(repo_dir)
    let _ = rand_u64()
    if false {
        let _ = exec_run("true", [], "", 100)
    }
    let _ = base_branch
    let _ = worker_branch
    let _ = task_id
    let _ = verify_cmd
    let _ = verify_timeout_ms
    return Err("refinery: integrate_branch_isolated not implemented")
}

import ../src/refinery

test "refinery scaffold compiles" {
    let ev = RevisionEvidence(
        task_id: "t1",
        tree_sha: "tree123",
        head_sha: "head123",
        verify_cmd: "true",
        verify_passed: true,
        verify_exit_code: 0,
        checked_at_ms: 1000
    )
    assert evidence_matches_rev(ev, "head123", "tree123")
    assert not evidence_matches_rev(ev, "other", "tree123")
}

import ../src/verify

test "verify scaffold compiles" {
    assert repo_kind_str(RepoKind.Magic) == "magic"
    assert verify_outcome_str(VerifyOutcome.Passed) == "passed"
    assert not verify_outcome_blocks_merge(VerifyOutcome.Passed)
    assert verify_outcome_blocks_merge(VerifyOutcome.Failed)
}

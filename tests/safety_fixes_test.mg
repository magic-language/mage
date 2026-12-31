import ../src/oracle
import ../src/review
import ../src/loop_guard

test "safety_fixes scaffold compiles" {
    assert progress_guard_action(false, false, 0, 0, true) == "none"
    let bd = bound_diff_for_review_ex("hello", 49152)
    assert not bd.truncated
    assert is_path_owned_strict("src/a.mg", [], true)
}

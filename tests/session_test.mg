import ../src/planner
import ../src/session

test "session scaffold compiles" {
    assert session_mode_str(SessionMode.Direct) == "direct"
    assert session_exit_code(SessionOutcome.Completed) == 0
    assert session_exit_code(SessionOutcome.Interrupted) == 130
    let s = SessionSummary(
        session_id: "s1",
        mode: SessionMode.Direct,
        outcome: SessionOutcome.Completed,
        turns_used: 1,
        tasks_total: 1,
        tasks_merged: 1,
        cost_micro_usd: 0,
        verify_status: "passed",
        summary: "ok"
    )
    assert format_session_status(s).contains("session=s1")
}

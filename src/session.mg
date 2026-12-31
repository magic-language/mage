import planner

enum SessionOutcome {
    Completed
    Failed
    Blocked
    BudgetExhausted
    Interrupted
    UsageError
}

struct CliIntent {
    subcommand: str
    prompt: str
    repo_dir: str
    mode_hint: str
    route_override: str
    recipe_path: str
    oracle_cmd: str
    verify_cmd: str
    max_workers: i64
    max_turns: i64
    budget_micro_usd: i64
    json_output: bool
    help_requested: bool
}

struct SessionSummary {
    session_id: str
    mode: SessionMode
    outcome: SessionOutcome
    turns_used: i64
    tasks_total: i64
    tasks_merged: i64
    cost_micro_usd: i64
    verify_status: str
    summary: str
}

fn session_outcome_str(outcome: SessionOutcome) -> str {
    return match outcome {
        SessionOutcome.Completed => "completed"
        SessionOutcome.Failed => "failed"
        SessionOutcome.Blocked => "blocked"
        SessionOutcome.BudgetExhausted => "budget_exhausted"
        SessionOutcome.Interrupted => "interrupted"
        SessionOutcome.UsageError => "usage_error"
    }
}

fn session_exit_code(outcome: SessionOutcome) -> i64 {
    ensures result >= 0 and result <= 130
    return match outcome {
        SessionOutcome.Completed => 0
        SessionOutcome.Failed => 1
        SessionOutcome.Blocked => 3
        SessionOutcome.BudgetExhausted => 4
        SessionOutcome.Interrupted => 130
        SessionOutcome.UsageError => 2
    }
}

fn parse_cli_intent(args: [str]) -> Result<CliIntent, str> {
    let _ = args.len()
    return Ok(CliIntent(
        subcommand: "session",
        prompt: "",
        repo_dir: ".",
        mode_hint: "",
        route_override: "",
        recipe_path: "",
        oracle_cmd: "",
        verify_cmd: "",
        max_workers: 1,
        max_turns: 20,
        budget_micro_usd: 500000,
        json_output: false,
        help_requested: true
    ))
}

fn format_session_status(s: SessionSummary) -> str {
    let mode_s = session_mode_str(s.mode)
    let out_s = session_outcome_str(s.outcome)
    return f"[mage] session={s.session_id} mode={mode_s} outcome={out_s} turns={s.turns_used} merged={s.tasks_merged}/{s.tasks_total} verify={s.verify_status}"
}

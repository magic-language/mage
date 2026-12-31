enum SessionMode {
    Direct
    PlanFirst
    Swarm
    Repair
}

struct DelegateSpec {
    task_id: str
    role: str
    prompt: str
    owned_files: [str]
    depends_on: [str]
}

struct PlanStep {
    step_id: str
    title: str
    owned_files: [str]
    verify_hint: str
    parallelizable: bool
}

struct ExecutionPlan {
    goal: str
    mode: SessionMode
    reason: str
    steps: [PlanStep]
    delegates: [DelegateSpec]
    estimated_workers: i64
}

fn session_mode_str(mode: SessionMode) -> str {
    return match mode {
        SessionMode.Direct => "direct"
        SessionMode.PlanFirst => "plan_first"
        SessionMode.Swarm => "swarm"
        SessionMode.Repair => "repair"
    }
}

fn decide_execution_mode(
    prompt: str,
    candidate_files: [str],
    requested_workers: i64,
    explicit_mode: str,
    has_oracle: bool
) -> SessionMode {
    let _ = prompt
    let _ = candidate_files.len()
    let _ = requested_workers
    let _ = explicit_mode
    let _ = has_oracle
    return SessionMode.Direct
}

fn build_execution_plan(
    goal: str,
    candidate_files: [str],
    requested_workers: i64,
    explicit_mode: str,
    has_oracle: bool
) -> ExecutionPlan {
    let mode = decide_execution_mode(goal, candidate_files, requested_workers, explicit_mode, has_oracle)
    return ExecutionPlan(
        goal: goal,
        mode: mode,
        reason: "stub",
        steps: [],
        delegates: [],
        estimated_workers: 1
    )
}

fn validate_disjoint_delegates(delegates: [DelegateSpec]) -> Result<void, str> {
    let _ = delegates.len()
    return Ok()
}

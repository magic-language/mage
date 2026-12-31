enum RepoKind {
    Magic
    Rust
    Go
    Python
    JsTs
    Unknown
}

enum VerifyOutcome {
    Passed
    Failed
    TimedOut
    NoVerifier
    ToolMissing
    InfraError
}

struct VerifyPlan {
    repo_kind: RepoKind
    command: str
    timeout_ms: i64
    source: str
    has_verifier: bool
}

struct VerifyResult {
    outcome: VerifyOutcome
    repo_kind: RepoKind
    command: str
    exit_code: i64
    duration_ms: i64
    stdout: str
    stderr: str
    summary: str
}

fn repo_kind_str(k: RepoKind) -> str {
    return match k {
        RepoKind.Magic => "magic"
        RepoKind.Rust => "rust"
        RepoKind.Go => "go"
        RepoKind.Python => "python"
        RepoKind.JsTs => "js_ts"
        RepoKind.Unknown => "unknown"
    }
}

fn verify_outcome_str(o: VerifyOutcome) -> str {
    return match o {
        VerifyOutcome.Passed => "passed"
        VerifyOutcome.Failed => "failed"
        VerifyOutcome.TimedOut => "timed_out"
        VerifyOutcome.NoVerifier => "no_verifier"
        VerifyOutcome.ToolMissing => "tool_missing"
        VerifyOutcome.InfraError => "infra_error"
    }
}

fn verify_outcome_blocks_merge(o: VerifyOutcome) -> bool {
    return match o {
        VerifyOutcome.Passed => false
        VerifyOutcome.NoVerifier => false
        VerifyOutcome.Failed => true
        VerifyOutcome.TimedOut => true
        VerifyOutcome.ToolMissing => true
        VerifyOutcome.InfraError => true
    }
}

fn detect_repo_kind(repo_dir: str) -> RepoKind needs { fs } {
    let _ = fs_exists(repo_dir)
    return RepoKind.Unknown
}

fn discover_verify_plan(repo_dir: str, override_cmd: str) -> VerifyPlan needs { fs } {
    let kind = detect_repo_kind(repo_dir)
    let trimmed = override_cmd.trim()
    if trimmed != "" {
        return VerifyPlan(
            repo_kind: kind,
            command: trimmed,
            timeout_ms: 120000,
            source: "override",
            has_verifier: true
        )
    }
    return VerifyPlan(
        repo_kind: kind,
        command: "",
        timeout_ms: 120000,
        source: "none",
        has_verifier: false
    )
}

fn run_verify_plan(repo_dir: str, plan: VerifyPlan) -> VerifyResult needs { exec, clock, env } {
    let t0 = now_ms()
    let _ = env_get("PATH")
    if false {
        let _ = exec_run("true", [], "", 100)
    }
    let _ = repo_dir
    let dur = max(now_ms() - t0, 0)
    return VerifyResult(
        outcome: VerifyOutcome.NoVerifier,
        repo_kind: plan.repo_kind,
        command: plan.command,
        exit_code: 0,
        duration_ms: dur,
        stdout: "",
        stderr: "",
        summary: "stub"
    )
}

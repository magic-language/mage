import oracle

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

priv fn planner_normalize_mode_hint(raw: str) -> str {
    let low = raw.trim().to_lower()
    if low == "direct" or low == "single" or low == "solo" {
        return "direct"
    }
    if low == "plan" or low == "plan_first" or low == "plan-first" or low == "planfirst" {
        return "plan_first"
    }
    if low == "swarm" or low == "team" or low == "parallel" {
        return "swarm"
    }
    if low == "repair" or low == "fix" {
        return "repair"
    }
    return ""
}

priv fn planner_prompt_has_any(prompt: str, needles: [str]) -> bool {
    let low = prompt.to_lower()
    for n in needles {
        if low.contains(n) {
            return true
        }
    }
    return false
}

priv fn planner_list_has(xs: [str], target: str) -> bool {
    for x in xs {
        if x == target {
            return true
        }
    }
    return false
}

priv fn planner_normalize_rel_path(raw: str) -> str {
    let path = raw.trim()
    let directory = path.ends_with("/")
    let probe = if directory { path + "owned-path-probe" } else { path }
    if not is_path_owned_strict(probe, [path], false) {
        return ""
    }
    let mut parts: [str] = []
    for component in path.split("/") {
        if component != "" and component != "." {
            parts.push(component)
        }
    }
    return str_join(parts, "/") + (if directory { "/" } else { "" })
}

priv fn planner_dedupe_paths(files: [str]) -> [str] {
    let mut out: [str] = []
    for f in files {
        let norm = planner_normalize_rel_path(f)
        if norm != "" and not planner_list_has(out, norm) {
            out.push(norm)
        }
    }
    return out
}

priv fn planner_paths_overlap(a: str, b: str) -> bool {
    let left = planner_normalize_rel_path(a)
    let right = planner_normalize_rel_path(b)
    let left_file = if left.ends_with("/") { left[..left.len() - 1] } else { left }
    let right_file = if right.ends_with("/") { right[..right.len() - 1] } else { right }
    return left_file == right_file or is_path_owned_strict(left_file, [right], false) or is_path_owned_strict(right_file, [left], false)
}

priv fn planner_worker_count(file_count: i64, cap: i64) -> i64 {
    let safe_cap = if cap < 1 { 1 } else { cap }
    if file_count < 1 {
        return 1
    }
    if file_count < safe_cap {
        return file_count
    }
    return safe_cap
}

priv fn planner_build_swarm_delegates(goal: str, files: [str], workers: i64) -> [DelegateSpec] {
    let mut out: [DelegateSpec] = []
    let w = if workers < 1 { 1 } else { workers }
    let mut k: i64 = 0
    while k < w {
        let mut owned: [str] = []
        let mut idx: i64 = 0
        for f in files {
            if idx % w == k {
                owned.push(f)
            }
            idx += 1
        }
        if owned.len() > 0 {
            out.push(DelegateSpec(
                task_id: f"task_{k + 1}",
                role: "worker",
                prompt: f"Work only on the owned files for this goal: {goal}",
                owned_files: owned,
                depends_on: []
            ))
        }
        k += 1
    }
    return out
}

priv fn planner_single_root() -> [str] {
    let mut root: [str] = []
    root.push(".")
    return root
}

fn decide_execution_mode(
    prompt: str,
    candidate_files: [str],
    requested_workers: i64,
    explicit_mode: str,
    has_oracle: bool
) -> SessionMode {
    let hint = planner_normalize_mode_hint(explicit_mode)
    if hint == "direct" {
        return SessionMode.Direct
    }
    if hint == "plan_first" {
        return SessionMode.PlanFirst
    }
    if hint == "swarm" {
        return SessionMode.Swarm
    }
    if hint == "repair" {
        return SessionMode.Repair
    }
    if has_oracle {
        return SessionMode.Repair
    }
    let nfiles = candidate_files.len()
    if requested_workers > 1 and nfiles >= 2 {
        return SessionMode.Swarm
    }
    if nfiles >= 4 {
        return SessionMode.Swarm
    }
    let parallel_signal = planner_prompt_has_any(prompt, ["parallel", "across", "refactor", "all modules"])
    if parallel_signal and nfiles >= 3 {
        return SessionMode.Swarm
    }
    if nfiles >= 2 {
        return SessionMode.PlanFirst
    }
    if planner_prompt_has_any(prompt, ["design", "plan", "migrate"]) {
        return SessionMode.PlanFirst
    }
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
    let files = planner_dedupe_paths(candidate_files)
    let nfiles = files.len()
    let cap = if requested_workers > 2 { requested_workers } else { 2 }
    let mut steps: [PlanStep] = []
    let mut delegates: [DelegateSpec] = []
    let mut reason = ""
    let mut estimated: i64 = 1
    if mode == SessionMode.Swarm {
        let worker_count = planner_worker_count(nfiles, cap)
        delegates = planner_build_swarm_delegates(goal, files, worker_count)
        match validate_disjoint_delegates(delegates) {
            Ok(_) => {}
            Err(_) => {
                delegates = planner_build_swarm_delegates(goal, files, 1)
            }
        }
        let mut idx: i64 = 0
        for d in delegates {
            idx += 1
            steps.push(PlanStep(
                step_id: f"step_{idx}",
                title: f"Worker {d.task_id}: {goal}",
                owned_files: d.owned_files,
                verify_hint: "run verify after merging worker output",
                parallelizable: true
            ))
        }
        estimated = delegates.len()
        reason = f"swarm: {nfiles} candidate files partitioned across {estimated} disjoint workers"
    } else if mode == SessionMode.Repair {
        let repair_files = if nfiles > 0 { files } else { planner_single_root() }
        delegates = [
            DelegateSpec(
                task_id: "repair_1",
                role: "repair",
                prompt: f"Repair the failing oracle before new work: {goal}",
                owned_files: repair_files,
                depends_on: []
            )
        ]
        steps = [
            PlanStep(
                step_id: "step_1",
                title: f"Repair failing oracle: {goal}",
                owned_files: repair_files,
                verify_hint: "re-run the oracle command until it passes",
                parallelizable: false
            )
        ]
        estimated = delegates.len()
        reason = "repair: oracle command supplied, fix the failing check before new work"
    } else if mode == SessionMode.PlanFirst {
        steps = [
            PlanStep(
                step_id: "step_1",
                title: f"Draft plan for: {goal}",
                owned_files: files,
                verify_hint: "confirm the plan covers every candidate file",
                parallelizable: false
            ),
            PlanStep(
                step_id: "step_2",
                title: f"Implement plan for: {goal}",
                owned_files: files,
                verify_hint: "run verify after implementation",
                parallelizable: false
            )
        ]
        estimated = 1
        reason = f"plan_first: {nfiles} candidate files or architecture intent need a plan before edits"
    } else {
        steps = [
            PlanStep(
                step_id: "step_1",
                title: f"Apply change directly: {goal}",
                owned_files: files,
                verify_hint: "run verify after the edit",
                parallelizable: false
            )
        ]
        estimated = 1
        reason = "direct: single-scope change handled in one pass"
    }
    return ExecutionPlan(
        goal: goal,
        mode: mode,
        reason: reason,
        steps: steps,
        delegates: delegates,
        estimated_workers: estimated
    )
}

priv fn sanitize_task_id(id: str) -> str {
    let safe = StrBuf.new(id.len())
    for i in range(0, id.len()) {
        let b = id.byte_at(i)
        let allowed = (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 45 or b == 95
        safe.push(if allowed { id[i..i + 1] } else { "_" })
    }
    return safe.to_str()
}

fn effective_task_id(raw: str) -> str {
    return sanitize_task_id(raw.trim())
}

fn validate_task_assignments(tasks: [DelegateSpec], parallel: bool) -> Result<void, str> {
    let mut seen_ids: Set<str> = Set.new()
    let mut seen_worktrees: Set<str> = Set.new()
    let mut seen: [DelegateSpec] = []
    for task in tasks {
        let id = effective_task_id(task.task_id)
        if id == "" {
            return Err("task id cannot be empty")
        }
        if not seen_ids.insert(id) or not seen_worktrees.insert(sanitize_task_id(task.task_id)) {
            return Err(f"duplicate effective task id: {task.task_id}")
        }
        if parallel and task.owned_files.len() == 0 {
            return Err(f"task {task.task_id} has empty owned_files")
        }
        for path in task.owned_files {
            if planner_normalize_rel_path(path) == "" {
                return Err(f"task {task.task_id} has invalid assigned path: {path}")
            }
        }
        if parallel {
            for prev in seen {
                for path in task.owned_files {
                    for prior_path in prev.owned_files {
                        if planner_paths_overlap(path, prior_path) {
                            return Err(f"task {task.task_id} overlaps task {prev.task_id} on {planner_normalize_rel_path(path)}")
                        }
                    }
                }
            }
            seen.push(task)
        }
    }
    return Ok()
}

fn validate_disjoint_delegates(delegates: [DelegateSpec]) -> Result<void, str> {
    return validate_task_assignments(delegates, true)
}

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
    workers_explicit: bool
    max_turns: i64
    max_turns_explicit: bool
    budget_micro_usd: i64
    budget_explicit: bool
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
    pricing_known: bool
    unknown_cost_turns: i64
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

priv fn session_is_subcommand(word: str) -> bool {
    let w = word.trim().to_lower()
    if w == "team" or w == "repair" or w == "run" or w == "check" {
        return true
    }
    if w == "config" or w == "status" or w == "help" {
        return true
    }
    return false
}

priv fn session_parse_i64(raw: str, flag: str) -> Result<i64, str> {
    match raw.trim().parse_i64() {
        Some(v) => {
            if v < 0 {
                return Err(f"invalid {flag} value: {raw}")
            }
            return Ok(v)
        }
        None => return Err(f"invalid {flag} value: {raw}")
    }
}

priv fn session_parse_budget(raw: str) -> Result<i64, str> {
    let tr = raw.trim()
    if tr == "" {
        return Err("missing value for flag: --budget")
    }
    match tr.parse_f64() {
        Some(v) => {
            if v < 0.0 {
                return Err(f"invalid --budget value: {raw}")
            }
            return Ok(i64(v * 1000000.0 + 0.5))
        }
        None => return Err(f"invalid --budget value: {raw}")
    }
}

priv fn session_join_words(parts: [str]) -> str {
    let sb = StrBuf.new(64)
    let mut first = true
    for p in parts {
        if p == "" {
            continue
        }
        if not first {
            sb.push(" ")
        }
        sb.push(p)
        first = false
    }
    return sb.to_str()
}

priv fn session_pad4(n: i64) -> str {
    let v = if n < 0 { 0 } else { n }
    let d1 = (v / 1000) % 10
    let d2 = (v / 100) % 10
    let d3 = (v / 10) % 10
    let d4 = v % 10
    return f"{d1}{d2}{d3}{d4}"
}

priv fn session_format_usd(micro: i64) -> str {
    let v = if micro < 0 { 0 } else { micro }
    let dollars = v / 1000000
    let frac = (v % 1000000) / 100
    return f"${dollars}.{session_pad4(frac)}"
}

priv fn session_truncate(text: str, limit: i64) -> str {
    let clean = text.trim()
    if limit < 4 {
        return clean
    }
    if clean.len() <= limit {
        return clean
    }
    let cut = limit - 3
    return f"{clean[..cut]}..."
}

fn parse_cli_intent(args: [str]) -> Result<CliIntent, str> {
    let mut subcommand = "session"
    let mut sub_explicit = false
    let mut prompt_parts: [str] = []
    let mut repo_dir = "."
    let mut mode_hint = ""
    let mut route_override = ""
    let mut recipe_path = ""
    let mut oracle_cmd = ""
    let mut verify_cmd = ""
    let mut max_workers: i64 = 1
    let mut workers_explicit = false
    let mut max_turns: i64 = 0
    let mut max_turns_explicit = false
    let mut budget_micro_usd: i64 = 500000
    let mut budget_explicit = false
    let mut json_output = false
    let mut help_requested = false
    let mut i: i64 = 0
    while i < args.len() {
        let raw = args[i]
        let mut arg = raw
        let mut inline_val = ""
        let mut has_inline = false
        if raw.starts_with("--") and raw.contains("=") {
            let eq = raw.find("=")
            if eq > 2 {
                arg = raw[..eq]
                inline_val = raw[eq + 1..]
                has_inline = true
            }
        }
        if arg == "-h" or arg == "--help" {
            help_requested = true
            i += 1
            continue
        }
        if arg == "--json" {
            json_output = true
            i += 1
            continue
        }
        if arg == "--repo" or arg == "--mode" or arg == "--model" or arg == "--route" {
            let mut val = inline_val
            if has_inline {
                i += 1
            } else {
                if i + 1 >= args.len() {
                    return Err(f"missing value for flag: {arg}")
                }
                val = args[i + 1]
                i += 2
            }
            if val.trim() == "" {
                return Err(f"missing value for flag: {arg}")
            }
            if arg == "--repo" {
                repo_dir = val
            } else if arg == "--mode" {
                mode_hint = val
            } else {
                route_override = val
            }
            continue
        }
        if arg == "--recipe" or arg == "--oracle" or arg == "--oracle-cmd" or arg == "--verify" or arg == "--verify-cmd" {
            let mut val = inline_val
            if has_inline {
                i += 1
            } else {
                if i + 1 >= args.len() {
                    return Err(f"missing value for flag: {arg}")
                }
                val = args[i + 1]
                i += 2
            }
            if val.trim() == "" {
                return Err(f"missing value for flag: {arg}")
            }
            if arg == "--recipe" {
                recipe_path = val
            } else if arg == "--oracle" or arg == "--oracle-cmd" {
                oracle_cmd = val
            } else {
                verify_cmd = val
            }
            continue
        }
        if arg == "--workers" or arg == "--max-turns" or arg == "--budget" {
            let mut val = inline_val
            if has_inline {
                i += 1
            } else {
                if i + 1 >= args.len() {
                    return Err(f"missing value for flag: {arg}")
                }
                val = args[i + 1]
                i += 2
            }
            if arg == "--workers" {
                let n = session_parse_i64(val, "--workers")?
                if n < 1 {
                    return Err("invalid --workers value: must be >= 1")
                }
                max_workers = n
                workers_explicit = true
            } else if arg == "--max-turns" {
                let n = session_parse_i64(val, "--max-turns")?
                max_turns = n
                max_turns_explicit = true
            } else {
                budget_micro_usd = session_parse_budget(val)?
                budget_explicit = true
            }
            continue
        }
        if arg.starts_with("-") {
            return Err(f"unknown flag: {arg}")
        }
        if not sub_explicit and prompt_parts.len() == 0 and session_is_subcommand(arg) {
            let low = arg.trim().to_lower()
            subcommand = low
            sub_explicit = true
            if low == "help" {
                help_requested = true
            }
            i += 1
            continue
        }
        prompt_parts.push(arg)
        i += 1
    }
    let prompt = session_join_words(prompt_parts)
    if prompt == "" and not sub_explicit {
        help_requested = true
    }
    return Ok(CliIntent(
        subcommand: subcommand,
        prompt: prompt,
        repo_dir: repo_dir,
        mode_hint: mode_hint,
        route_override: route_override,
        recipe_path: recipe_path,
        oracle_cmd: oracle_cmd,
        verify_cmd: verify_cmd,
        max_workers: max_workers,
        workers_explicit: workers_explicit,
        max_turns: max_turns,
        max_turns_explicit: max_turns_explicit,
        budget_micro_usd: budget_micro_usd,
        budget_explicit: budget_explicit,
        json_output: json_output,
        help_requested: help_requested
    ))
}

fn format_session_status(s: SessionSummary) -> str {
    let mode_s = session_mode_str(s.mode)
    let out_s = session_outcome_str(s.outcome)
    let cost_s = if not s.pricing_known or s.unknown_cost_turns > 0 {
        f"{session_format_usd(s.cost_micro_usd)}(unpriced:{s.unknown_cost_turns})"
    } else {
        session_format_usd(s.cost_micro_usd)
    }
    let note_s = session_truncate(s.summary, 60)
    let verify_s = if s.verify_status == "" { "unknown" } else { s.verify_status }
    return f"[mage] session={s.session_id} mode={mode_s} outcome={out_s} turns={s.turns_used} merged={s.tasks_merged}/{s.tasks_total} cost={cost_s} verify={verify_s} summary={note_s}"
}

fn should_run_supervisor_checkin(max_turns: i64, turns_done: i64, interval: i64) -> bool {
    if max_turns > 0 or turns_done <= 0 or interval <= 0 {
        return false
    }
    return turns_done % interval == 0
}

priv fn session_extract_json_obj(raw: str) -> str {
    let trimmed = raw.trim()
    if trimmed.starts_with("{") and json_valid(trimmed) {
        return trimmed
    }
    let start = raw.find("{")
    if start < 0 {
        return ""
    }
    let mut depth: i64 = 0
    let mut in_str = false
    let mut escaped = false
    let mut i = start
    while i < raw.len() {
        let b = raw.byte_at(i)
        if in_str {
            if escaped {
                escaped = false
            } else if b == 92 {
                escaped = true
            } else if b == 34 {
                in_str = false
            }
        } else {
            if b == 34 {
                in_str = true
            } else if b == 123 {
                depth += 1
            } else if b == 125 {
                depth -= 1
                if depth == 0 {
                    return raw[start..i + 1]
                }
            }
        }
        i += 1
    }
    return ""
}

fn parse_supervisor_decision(raw: str) -> (str, str) {
    let obj = session_extract_json_obj(raw)
    if obj == "" or not json_valid(obj) {
        return ("continue", "")
    }
    let raw_act = match json_get_str(obj, "action") {
        Ok(s) => s.trim().to_lower()
        Err(_) => match json_get_str(obj, "decision") {
            Ok(s) => s.trim().to_lower()
            Err(_) => ""
        }
    }
    let mut action = "continue"
    if raw_act == "continue" {
        action = "continue"
    } else if raw_act == "handover" or raw_act == "handoff" {
        action = "handover"
    } else if raw_act == "stop" {
        action = "stop"
    } else {
        return ("continue", "")
    }
    let guidance = match json_get_str(obj, "guidance") {
        Ok(s) => s.trim()
        Err(_) => match json_get_str(obj, "reason") {
            Ok(s) => s.trim()
            Err(_) => match json_get_str(obj, "summary") {
                Ok(s) => s.trim()
                Err(_) => ""
            }
        }
    }
    return (action, guidance)
}

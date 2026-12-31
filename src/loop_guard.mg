priv fn strip_kv_token(text: str, prefix: str) -> str {
    let plen = prefix.len()
    if plen == 0 or not text.contains(prefix) {
        return text
    }
    let sb = StrBuf.new(text.len())
    let mut pos: i64 = 0
    let n = text.len()
    while pos < n {
        let rest = text[pos..]
        let idx = rest.find(prefix)
        if idx < 0 {
            sb.push(rest)
            break
        }
        let abs_idx = pos + idx
        sb.push(text[pos..abs_idx])
        sb.push(prefix)
        sb.push("<norm>")
        let mut end = abs_idx + plen
        while end < n {
            let b = text.byte_at(end)
            if b == 32 or b == 10 or b == 13 or b == 9 {
                break
            }
            end += 1
        }
        pos = end
    }
    return sb.to_str()
}

fn normalize_error_sig(error_sig: str) -> str {
    let s1 = strip_kv_token(error_sig, "artifact=")
    return strip_kv_token(s1, "spill_path=")
}

fn make_attempt_key(tool_name: str, args_sig: str, file_rev: str, error_sig: str) -> str {
    let norm_err = normalize_error_sig(error_sig)
    let raw = f"{tool_name}|{args_sig}|{file_rev}|{norm_err}"
    let digest = sha256_hex(raw)
    return digest[..16]
}

fn should_block_run_for_progress(
    is_team_mode: bool,
    allow_noop: bool,
    accepted_mutations: i64,
    turns_since_mutation: i64
) -> bool {
    requires accepted_mutations >= 0
    requires turns_since_mutation >= 0
    ensures allow_noop => not result
    ensures accepted_mutations > 0 => not result
    if allow_noop or accepted_mutations > 0 {
        return false
    }
    if is_team_mode {
        return turns_since_mutation >= 5
    }
    return turns_since_mutation >= 10
}

fn progress_guard_message() -> str {
    return "progress_guard: Start editing your owned files now; run unlocks after your first edit"
}

fn progress_guard_message_for_mode(is_team_mode: bool) -> str {
    if is_team_mode {
        return "progress_guard: Start editing your owned files now; run unlocks after your first edit"
    }
    return "progress_guard: Start editing your target files now; run unlocks after your first edit"
}

fn should_soft_warn_progress(
    is_team_mode: bool,
    allow_noop: bool,
    accepted_mutations: i64,
    turns_since_mutation: i64
) -> bool {
    requires accepted_mutations >= 0
    requires turns_since_mutation >= 0
    ensures allow_noop => not result
    ensures accepted_mutations > 0 => not result
    if allow_noop or accepted_mutations > 0 {
        return false
    }
    if is_team_mode {
        return turns_since_mutation == 4
    }
    return turns_since_mutation == 9
}

fn progress_guard_calibrated_action(
    is_team_mode: bool,
    allow_noop: bool,
    accepted_mutations: i64,
    turns_since_mutation: i64
) -> str {
    requires accepted_mutations >= 0
    requires turns_since_mutation >= 0
    if allow_noop or accepted_mutations > 0 {
        return "none"
    }
    if is_team_mode {
        if turns_since_mutation >= 5 {
            return "hard_block"
        }
        if turns_since_mutation == 4 {
            return "soft_warn"
        }
        return "none"
    }
    if turns_since_mutation >= 10 {
        return "hard_block"
    }
    if turns_since_mutation == 9 {
        return "soft_warn"
    }
    return "none"
}

fn progress_guard_action(
    is_team_mode: bool,
    allow_noop: bool,
    accepted_mutations: i64,
    turns_since_mutation: i64,
    soft_warn_only: bool
) -> str {
    requires accepted_mutations >= 0
    requires turns_since_mutation >= 0
    if should_block_run_for_progress(is_team_mode, allow_noop, accepted_mutations, turns_since_mutation) {
        if soft_warn_only {
            return "soft_warn"
        }
        return "hard_block"
    }
    if should_soft_warn_progress(is_team_mode, allow_noop, accepted_mutations, turns_since_mutation) {
        return "soft_warn"
    }
    return "none"
}

fn soft_progress_warn_message(turns_since_mutation: i64) -> str {
    requires turns_since_mutation >= 0
    return f"progress_guard_warn: {turns_since_mutation} turns without an edit to owned files. This is an advisory warning only, not a block: next zero-mutation turn will block `run` until your first edit, so land a concrete edit soon."
}

fn classify_repeat_count(prior_matches: i64) -> i64 {
    requires prior_matches >= 0
    ensures result >= 0 and result <= 2
    ensures prior_matches == 0 => result == 0
    ensures prior_matches == 1 => result == 1
    ensures prior_matches >= 2 => result == 2
    if prior_matches == 0 {
        return 0
    }
    if prior_matches == 1 {
        return 1
    }
    return 2
}

fn check_loop(history: [str], key: str) -> i64 {
    let mut prior: i64 = 0
    for item in history {
        if item == key {
            prior += 1
        }
    }
    return classify_repeat_count(prior)
}

fn record_failure(mut history: [str], key: str) -> i64 {
    let verdict = check_loop(history, key)
    history.push(key)
    return verdict
}

fn corrective_hint(tool_name: str, error_sig: str) -> str {
    return f"[loop_guard_hint] Repeated identical failure on tool `{tool_name}` ({error_sig}). Re-read the file or inspect the error output and change your approach before retrying."
}

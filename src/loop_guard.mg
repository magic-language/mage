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
    ensures (not allow_noop and accepted_mutations > 0 and turns_since_mutation >= 8) => result
    ensures (not allow_noop and accepted_mutations > 0 and turns_since_mutation < 8) => not result
    if allow_noop {
        return false
    }
    if accepted_mutations > 0 {
        return turns_since_mutation >= 8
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

fn progress_guard_message_for_state(is_team_mode: bool, accepted_mutations: i64) -> str {
    if accepted_mutations > 0 {
        return "progress_guard: Too many consecutive turns without a new edit; edit your target files, run final verification tests, or call submit"
    }
    return progress_guard_message_for_mode(is_team_mode)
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
    ensures (not allow_noop and accepted_mutations > 0 and turns_since_mutation == 7) => result
    if allow_noop {
        return false
    }
    if accepted_mutations > 0 {
        return turns_since_mutation == 7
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
    if allow_noop {
        return "none"
    }
    if accepted_mutations > 0 {
        if turns_since_mutation >= 8 {
            return "hard_block"
        }
        if turns_since_mutation == 7 {
            return "soft_warn"
        }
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

fn soft_progress_warn_message_for_state(turns_since_mutation: i64, accepted_mutations: i64) -> str {
    requires turns_since_mutation >= 0
    if accepted_mutations > 0 {
        return f"progress_guard_warn: {turns_since_mutation} consecutive turns without a new edit. This is an advisory warning only, not a block: next turn without an edit will block non-verification `run` commands until you edit or submit."
    }
    return soft_progress_warn_message(turns_since_mutation)
}

priv fn lg_has_shell_chaining(s: str) -> bool {
    if s.contains(";") or s.contains("&&") or s.contains("||") or s.contains("|") {
        return true
    }
    if s.contains("`") or s.contains("$(") or s.contains(">") or s.contains("<") {
        return true
    }
    if s.contains("\n") or s.contains("\r") {
        return true
    }
    return false
}

priv fn lg_basename(path: str) -> str {
    let mut last: i64 = -1
    let mut i: i64 = 0
    while i < path.len() {
        if path.byte_at(i) == 47 {
            last = i
        }
        i += 1
    }
    if last >= 0 and last + 1 < path.len() {
        return path[last + 1..]
    }
    return path
}

priv fn lg_split_ws(s: str) -> [str] {
    let mut out: [str] = []
    let mut cur = StrBuf.new(32)
    let mut i: i64 = 0
    while i < s.len() {
        let b = s.byte_at(i)
        if b == 32 or b == 9 {
            if cur.len() > 0 {
                out.push(cur.to_str())
                cur = StrBuf.new(32)
            }
        } else {
            cur.push(s[i..i + 1])
        }
        i += 1
    }
    if cur.len() > 0 {
        out.push(cur.to_str())
    }
    return out
}

priv fn lg_is_env_assign(tok: str) -> bool {
    let eq = tok.find("=")
    if eq <= 0 {
        return false
    }
    let mut i: i64 = 0
    while i < eq {
        let b = tok.byte_at(i)
        let ok = (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or (b >= 48 and b <= 57) or b == 95
        if not ok {
            return false
        }
        i += 1
    }
    return true
}

priv fn lg_is_single_verify_cmd(raw_seg: str) -> bool {
    let seg = raw_seg.trim()
    if seg == "" or lg_has_shell_chaining(seg) {
        return false
    }
    let toks = lg_split_ws(seg)
    if toks.len() == 0 {
        return false
    }
    let mut idx: i64 = 0
    while idx < toks.len() {
        let base = lg_basename(toks[idx]).to_lower()
        if lg_is_env_assign(toks[idx]) {
            idx += 1
            continue
        }
        if base == "env" {
            idx += 1
            continue
        }
        if base == "timeout" {
            idx += 1
            while idx < toks.len() and toks[idx].starts_with("-") {
                idx += 1
            }
            if idx < toks.len() {
                idx += 1
            }
            continue
        }
        if base == "taskset" {
            idx += 1
            if idx < toks.len() and toks[idx] == "-c" {
                idx += 2
            } else if idx < toks.len() {
                idx += 1
            }
            continue
        }
        break
    }
    if idx >= toks.len() {
        return false
    }
    let exe = lg_basename(toks[idx]).to_lower()
    let sub1 = if idx + 1 < toks.len() { toks[idx + 1].to_lower() } else { "" }
    let sub2 = if idx + 2 < toks.len() { toks[idx + 2].to_lower() } else { "" }
    if exe == "magic" {
        return sub1 == "test" or sub1 == "check" or sub1 == "sim" or sub1 == "build" or sub1 == "fmt"
    }
    if exe == "cargo" {
        return sub1 == "test" or sub1 == "check" or sub1 == "clippy" or sub1 == "build"
    }
    if exe == "git" {
        return sub1 == "status" or sub1 == "diff" or sub1 == "log" or sub1 == "show"
    }
    if exe == "pytest" or exe == "vitest" or exe == "jest" or exe == "ctest" {
        return true
    }
    if exe == "python" or exe == "python3" {
        return sub1 == "-m" and (sub2 == "pytest" or sub2 == "unittest")
    }
    if exe == "go" {
        return sub1 == "test" or sub1 == "vet" or sub1 == "build"
    }
    if exe == "npm" or exe == "pnpm" or exe == "yarn" or exe == "bun" {
        return sub1 == "test"
    }
    if exe == "node" {
        return sub1 == "--test"
    }
    if exe.starts_with("verify") and exe.ends_with(".sh") {
        return true
    }
    if (exe == "sh" or exe == "bash") and lg_basename(sub1).to_lower().starts_with("verify") {
        return true
    }
    return false
}

fn is_verification_run_cmd(cmd: str, args: [str]) -> bool {
    let raw_cmd = cmd.trim()
    if raw_cmd == "" {
        return false
    }
    if args.len() > 0 {
        if lg_has_shell_chaining(raw_cmd) {
            return false
        }
        let mut sb = StrBuf.new(raw_cmd.len() + 32)
        sb.push(raw_cmd)
        for a in args {
            if lg_has_shell_chaining(a) {
                return false
            }
            let ta = a.trim()
            if ta != "" {
                sb.push(" ")
                sb.push(ta)
            }
        }
        return lg_is_single_verify_cmd(sb.to_str())
    }
    if not raw_cmd.contains("&&") {
        return lg_is_single_verify_cmd(raw_cmd)
    }
    let parts = raw_cmd.split("&&")
    if parts.len() == 0 {
        return false
    }
    for p in parts {
        if not lg_is_single_verify_cmd(p) {
            return false
        }
    }
    return true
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

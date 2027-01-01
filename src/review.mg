import adapters

struct PeerReviewVerdict {
    verdict: str
    approve: bool
    partial_review: bool
    reason: str
    issues: [str]
}

struct PeerReviewOutcome {
    ok: bool
    verdict: PeerReviewVerdict
    error_msg: str
    cost_micro_usd: i64
    pricing_known: bool
    turns_charged: i64
    unknown_cost_turns: i64
}

fn peer_review_error_outcome(
    error_msg: str,
    cost_micro_usd: i64,
    pricing_known: bool,
    turns_charged: i64,
    unknown_cost_turns: i64
) -> PeerReviewOutcome {
    return PeerReviewOutcome(
        ok: false,
        verdict: PeerReviewVerdict(
            verdict: "error",
            approve: false,
            partial_review: false,
            reason: error_msg,
            issues: []
        ),
        error_msg: error_msg,
        cost_micro_usd: cost_micro_usd,
        pricing_known: pricing_known,
        turns_charged: turns_charged,
        unknown_cost_turns: unknown_cost_turns
    )
}

struct BoundedReviewDiff {
    text: str
    truncated: bool
    partial_review: bool
    original_bytes: i64
    kept_bytes: i64
    omitted_bytes: i64
}

priv fn review_safe_cut_index(text: str, limit: i64) -> i64 {
    if limit >= text.len() {
        return text.len()
    }
    if limit <= 0 {
        return 0
    }
    let mut cut = limit
    while cut > 0 {
        let b = text.byte_at(cut)
        if b < 128 or b >= 192 {
            return cut
        }
        cut -= 1
    }
    return 0
}

fn bound_diff_for_review_ex(diff_text: str, max_bytes: i64) -> BoundedReviewDiff {
    let limit = if max_bytes < 512 { 512 } else { max_bytes }
    let orig = diff_text.len()
    if orig <= limit {
        return BoundedReviewDiff(
            text: diff_text,
            truncated: false,
            partial_review: false,
            original_bytes: orig,
            kept_bytes: orig,
            omitted_bytes: 0
        )
    }
    let cut = review_safe_cut_index(diff_text, limit)
    let kb = limit / 1024
    let bounded = diff_text[..cut] + f"\n... [diff truncated at {kb}KB]"
    return BoundedReviewDiff(
        text: bounded,
        truncated: true,
        partial_review: true,
        original_bytes: orig,
        kept_bytes: cut,
        omitted_bytes: orig - cut
    )
}

fn bound_diff_for_review(diff_text: str, max_bytes: i64) -> str {
    let res = bound_diff_for_review_ex(diff_text, max_bytes)
    return res.text
}

fn build_peer_review_user_prompt_ex(task_summary: str, owned_files: [str], diff_text: str) -> (str, bool) {
    let bd = bound_diff_for_review_ex(diff_text, 49152)
    let scope_str = if owned_files.len() > 0 { str_join(owned_files, ", ") } else { "(unrestricted)" }
    let sb = StrBuf.new(bd.text.len() + task_summary.len() + 640)
    sb.push("Task / Contract Summary:\n")
    sb.push(task_summary)
    sb.push("\n\nAllowed Owned Files:\n")
    sb.push(scope_str)
    if bd.partial_review {
        let omitted = bd.omitted_bytes
        let cap_kb = 48
        sb.push(f"\n\n[PARTIAL_REVIEW_WARNING] The diff was truncated at {cap_kb}KB; {omitted} bytes were omitted. You are reviewing a PARTIAL diff only and must not assume omitted changes are safe.\n")
    }
    sb.push("\n\nGit Diff (base..HEAD):\n")
    sb.push(bd.text)
    sb.push("\n\nReturn ONLY the JSON verdict object.")
    return (sb.to_str(), bd.partial_review)
}

fn peer_review_system_prompt() -> str {
    return "You are an independent, read-only code reviewer gating a git merge. Act adversarially and inspect ONLY the provided diff and task contract. Actively hunt for these 8 high-severity defect classes:\n1. Silent error swallowing, ignored exit codes/diagnostics, or dropped inputs.\n2. Weakened/deleted tests OR confirmation-only tests that check shapes/keys/step-counts instead of proving the real observable side effect (call eliminated, connection reused, counter incremented, prompt wake under contention).\n3. Violating frozen contracts, out-of-scope edits, or patching one execution path while leaving a duplicate/legacy twin path unfixed.\n4. Boundary & width bugs: 0, 1, >=64 bitshifts, integer overflow, buffer/arena limits, or unclosed resources at process exit.\n5. Locking & concurrency hazards: mutex re-entry during cleanup/teardown, blocking I/O or TLS teardown under a global lock, or stranded waiters when a woken waiter hits a timeout or terminal error without relaying the wakeup.\n6. Non-idempotent side-effect replays: silently retrying POST/PATCH or billing mutations after request bytes may have been sent.\n7. Hidden asymptotic regressions: O(B*C) nested scans, linear free-slot scans in hot loops, memmove queues, or full-history re-serialization inside loops.\n8. Semantics drift between dev (-O0) and release (-O3) builds (e.g. re-evaluating mutable index/place expressions).\nRespond with STRICT JSON ONLY (no markdown prose outside JSON): {\"verdict\": \"approve\" | \"reject\", \"reason\": \"concise explanation\", \"issues\": [\"specific file/behavior issue 1\", \"...\"]}. If approving, set issues to []."
}

fn build_peer_review_user_prompt(task_summary: str, owned_files: [str], diff_text: str) -> str {
    let res = build_peer_review_user_prompt_ex(task_summary, owned_files, diff_text)
    return res.0
}

fn extract_review_json_object(raw: str) -> str {
    let trimmed = raw.trim()
    if trimmed.starts_with("{") and json_valid(trimmed) {
        return trimmed
    }
    let start = raw.find("{")
    if start < 0 {
        return trimmed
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
    return raw[start..]
}

fn parse_peer_review_verdict(raw_text: str) -> Result<PeerReviewVerdict, str> {
    let obj = extract_review_json_object(raw_text)
    let keys = unique_json_object_keys(obj)?
    for key in keys {
        if not ["verdict", "reason", "issues", "partial_review"].contains(key) {
            return Err(f"peer_review: unexpected verdict field: {key}")
        }
    }
    let verdict = json_get_str(obj, "verdict")?.trim().to_lower()
    if verdict != "approve" and verdict != "reject" {
        return Err(f"peer_review: invalid verdict {verdict}")
    }
    if verdict == "approve" and obj != raw_text.trim() {
        return Err("peer_review: approval must consist of one complete JSON verdict")
    }
    let reason = json_get_str(obj, "reason")?.trim()
    if reason == "" {
        return Err("peer_review: missing verdict reason")
    }
    let partial_token = json_get_raw(obj, "partial_review").unwrap_or("false")
    if partial_token != "true" and partial_token != "false" {
        return Err("peer_review: partial_review must be boolean")
    }
    let partial = partial_token == "true"
    let mut issues: [str] = []
    for item in json_array_items(json_get_raw(obj, "issues")?)? {
        let issue = json_parse_str(item)?.trim()
        issues.push(issue)
    }
    return Ok(PeerReviewVerdict(
        verdict: if verdict == "approve" and (partial or issues.len() > 0) { "reject" } else { verdict },
        approve: verdict == "approve" and not partial and issues.len() == 0,
        partial_review: partial,
        reason: reason,
        issues: issues
    ))
}

fn peer_review_turn_is_complete(stop_reason: str, tool_calls: [ToolCall]) -> bool {
    return tool_calls.len() == 0 and ["stop", "end_turn", "stop_sequence"].contains(stop_reason.trim().to_lower())
}

fn peer_review_default_max_tokens() -> i64 {
    return 16384
}

fn peer_review_empty_diff_reason() -> str {
    return "peer_review_empty_diff: no reviewable change in diff (no tracked or untracked changes); refusing to auto-approve an empty review"
}

fn peer_review_empty_diff_outcome() -> PeerReviewOutcome {
    return peer_review_error_outcome(peer_review_empty_diff_reason(), 0, true, 0, 0)
}

fn peer_review_diff_is_empty(diff_text: str) -> bool {
    if diff_text.trim() == "" {
        return true
    }
    return false
}

fn peer_review_diff_touches_ignore_rules(diff_text: str) -> bool {
    for line in diff_text.lines() {
        let l = line.trim()
        if not l.starts_with("diff --git ") {
            continue
        }
        if l.contains(".gitignore") or l.contains(".git/info/exclude") or l.contains(".gitattributes") {
            return true
        }
    }
    return false
}

fn peer_review_diff_guard(diff_text: str) -> Result<bool, str> {
    if peer_review_diff_is_empty(diff_text) {
        return Err(peer_review_empty_diff_reason())
    }
    if peer_review_diff_touches_ignore_rules(diff_text) {
        return Err("peer_review_ignore_rules_touched: diff modifies git ignore/attribute rules; refusing to review a self-shielded change")
    }
    return Ok(true)
}

fn peer_review_partial_blocks_merge(v: PeerReviewVerdict, is_partial: bool) -> bool {
    if not is_partial {
        return false
    }
    if v.verdict == "reject" {
        return false
    }
    return true
}

fn apply_partial_review_policy(v: PeerReviewVerdict, is_partial: bool) -> PeerReviewVerdict {
    if not is_partial {
        return v
    }
    let warn = "diff exceeded 48KB review cap (partial_review=true); cannot silently treat truncated diff review as full approval"
    let mut next_issues: [str] = []
    for iss in v.issues {
        next_issues.push(iss)
    }
    next_issues.push(warn)
    let next_reason = if v.reason.trim() != "" {
        f"{v.reason.trim()} [partial_review: {warn}]"
    } else {
        f"[partial_review] {warn}"
    }
    let next_verdict = if v.verdict == "reject" { "reject" } else { "partial_review" }
    return PeerReviewVerdict(
        verdict: next_verdict,
        approve: false,
        partial_review: true,
        reason: next_reason,
        issues: next_issues
    )
}

fn peer_review_partial_block_reason(v: PeerReviewVerdict, is_partial: bool) -> str {
    if not peer_review_partial_blocks_merge(v, is_partial) {
        return ""
    }
    let r = v.reason.trim()
    if r == "" {
        return "peer_review_partial_diff: diff exceeded the 48KB review cap and the truncated review cannot approve a merge"
    }
    return f"peer_review_partial_diff: {r}"
}

fn peer_review_merge_blocked(v: PeerReviewVerdict, is_partial: bool) -> bool {
    if not v.approve {
        return true
    }
    if is_partial {
        return true
    }
    if v.partial_review {
        return true
    }
    return peer_review_partial_blocks_merge(v, is_partial)
}

fn parse_peer_review_verdict_ex(raw_text: str, is_partial: bool) -> Result<PeerReviewVerdict, str> {
    let raw = raw_text.trim()
    if not tool_arguments_are_object(raw) {
        return Err("peer_review: expected one complete JSON verdict")
    }
    let base = parse_peer_review_verdict(raw_text.trim())?
    return Ok(apply_partial_review_policy(base, is_partial))
}

fn parse_peer_review_verdict_strict(raw_text: str, is_partial: bool) -> Result<PeerReviewVerdict, str> {
    let raw = raw_text.trim()
    if not tool_arguments_are_object(raw) {
        return Err("peer_review: expected one complete JSON verdict")
    }
    let base = parse_peer_review_verdict(raw_text)?
    let applied = apply_partial_review_policy(base, is_partial)
    if peer_review_partial_blocks_merge(base, is_partial) {
        return Err(peer_review_partial_block_reason(applied, is_partial))
    }
    return Ok(applied)
}

fn format_review_feedback_prompt(cycle: i64, v: PeerReviewVerdict) -> str {
    let sb = StrBuf.new(512)
    sb.push(f"Independent peer review (cycle {cycle}) REJECTED your changes before merge.\n")
    if v.reason != "" {
        sb.push(f"Reason: {v.reason}\n")
    }
    if v.issues.len() > 0 {
        sb.push("Specific issues to fix:\n")
        let mut idx: i64 = 1
        for iss in v.issues {
            sb.push(f"{idx}. {iss}\n")
            idx += 1
        }
    }
    sb.push("Fix every issue above cleanly without weakening tests or violating contracts, re-verify, and call `submit`.")
    return sb.to_str()
}

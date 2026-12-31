struct PeerReviewVerdict {
    verdict: str
    approve: bool
    reason: str
    issues: [str]
}

struct BoundedReviewDiff {
    text: str
    truncated: bool
    partial_review: bool
    original_bytes: i64
    kept_bytes: i64
    omitted_bytes: i64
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
    let kb = limit / 1024
    let bounded = diff_text[..limit] + f"\n... [diff truncated at {kb}KB]"
    return BoundedReviewDiff(
        text: bounded,
        truncated: true,
        partial_review: true,
        original_bytes: orig,
        kept_bytes: limit,
        omitted_bytes: orig - limit
    )
}

fn bound_diff_for_review(diff_text: str, max_bytes: i64) -> str {
    let res = bound_diff_for_review_ex(diff_text, max_bytes)
    return res.text
}

fn build_peer_review_user_prompt_ex(task_summary: str, owned_files: [str], diff_text: str) -> (str, bool) {
    let prompt = build_peer_review_user_prompt(task_summary, owned_files, diff_text)
    let _ = diff_text.len()
    return (prompt, false)
}

fn peer_review_system_prompt() -> str {
    return "You are an independent, read-only code reviewer gating a git merge. Inspect ONLY the provided diff and task contract. Check specifically for:\n1. Silent error swallowing, ignoring diagnostics, or dropping inputs.\n2. Gaming, deleting, or weakening tests to match broken code.\n3. Violating frozen contracts or making out-of-scope edits.\nRespond with STRICT JSON ONLY (no markdown prose outside JSON): {\"verdict\": \"approve\" | \"reject\", \"reason\": \"concise explanation\", \"issues\": [\"specific issue 1\", \"...\"]}. If approving, set issues to []."
}

fn build_peer_review_user_prompt(task_summary: str, owned_files: [str], diff_text: str) -> str {
    let bounded = bound_diff_for_review(diff_text, 12288)
    let scope_str = if owned_files.len() > 0 { str_join(owned_files, ", ") } else { "(unrestricted)" }
    let sb = StrBuf.new(bounded.len() + task_summary.len() + 512)
    sb.push("Task / Contract Summary:\n")
    sb.push(task_summary)
    sb.push("\n\nAllowed Owned Files:\n")
    sb.push(scope_str)
    sb.push("\n\nGit Diff (base..HEAD):\n")
    sb.push(bounded)
    sb.push("\n\nReturn ONLY the JSON verdict object.")
    return sb.to_str()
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
    if not json_valid(obj) {
        let clip = if raw_text.len() > 200 { raw_text[..200] } else { raw_text }
        return Err(f"peer_review: invalid JSON response: {clip}")
    }
    let raw_verdict = json_get_str(obj, "verdict")?.trim().to_lower()
    if raw_verdict != "approve" and raw_verdict != "reject" {
        return Err(f"peer_review: invalid verdict `{raw_verdict}` (expected approve or reject)")
    }
    let reason = match json_get_str(obj, "reason") {
        Ok(r) => r.trim()
        Err(_) => ""
    }
    let mut issues: [str] = []
    match json_get_raw(obj, "issues") {
        Ok(arr_raw) {
            match json_array_items(arr_raw) {
                Ok(items) {
                    for item in items {
                        let wrapped = f"{{\"v\":{item}}}"
                        match json_get_str(wrapped, "v") {
                            Ok(s) {
                                let clean = s.trim()
                                if clean != "" {
                                    issues.push(clean)
                                }
                            }
                            Err(_) {}
                        }
                    }
                }
                Err(_) {}
            }
        }
        Err(_) {}
    }
    return Ok(PeerReviewVerdict(
        verdict: raw_verdict,
        approve: raw_verdict == "approve",
        reason: reason,
        issues: issues
    ))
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

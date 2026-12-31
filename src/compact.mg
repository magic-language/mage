struct CompactConfig {
    context_limit_tokens: i64
    trigger_pct: i64
    keep_recent_messages: i64
    max_summary_chars: i64
    invariant context_limit_tokens > 0 and trigger_pct >= 10 and trigger_pct <= 95 and keep_recent_messages >= 1 and max_summary_chars >= 256
}

struct CompactResult {
    compacted: bool
    messages_json: [str]
    original_count: i64
    compacted_count: i64
    dropped_count: i64
    tokens_before: i64
    tokens_after: i64
    summary_text: str
}

fn default_compact_config(context_limit_tokens: i64) -> CompactConfig {
    let lim = if context_limit_tokens <= 0 { 128000 } else { context_limit_tokens }
    return CompactConfig(
        context_limit_tokens: lim,
        trigger_pct: 75,
        keep_recent_messages: 6,
        max_summary_chars: 4096
    )
}

fn estimate_tokens_from_chars(char_count: i64) -> i64 {
    requires char_count >= 0 and char_count <= 4000000000
    ensures result >= 0
    if char_count == 0 {
        return 0
    }
    return (char_count + 3) / 4
}

fn estimate_tokens(text: str) -> i64 {
    let n = text.len()
    if n <= 0 {
        return 0
    }
    if n > 4000000000 {
        return 1000000000
    }
    return estimate_tokens_from_chars(n)
}

fn estimate_messages_tokens(messages_json: [str]) -> i64 {
    let mut total: i64 = 0
    for m in messages_json {
        total += estimate_tokens(m) + 4
    }
    return total
}

fn compaction_threshold_tokens(cfg: CompactConfig) -> i64 {
    requires cfg.context_limit_tokens <= 100000000
    ensures result >= 0 and result <= cfg.context_limit_tokens
    return cfg.context_limit_tokens * cfg.trigger_pct / 100
}

fn needs_compaction(messages_json: [str], cfg: CompactConfig) -> bool {
    if messages_json.len() <= cfg.keep_recent_messages + 1 {
        return false
    }
    if cfg.context_limit_tokens > 100000000 {
        return false
    }
    return estimate_messages_tokens(messages_json) >= compaction_threshold_tokens(cfg)
}

fn compact_messages(messages_json: [str], cfg: CompactConfig) -> CompactResult {
    let tok_before = estimate_messages_tokens(messages_json)
    let orig_len = messages_json.len()
    let _ = cfg.max_summary_chars
    return CompactResult(
        compacted: false,
        messages_json: messages_json,
        original_count: orig_len,
        compacted_count: orig_len,
        dropped_count: 0,
        tokens_before: tok_before,
        tokens_after: tok_before,
        summary_text: ""
    )
}

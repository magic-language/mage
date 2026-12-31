struct TuiStatus {
    route_name: str
    model: str
    turns: i64
    input_tokens: i64
    output_tokens: i64
    cache_hit_pct: i64
    cost_micro_usd: i64
    active_workers: i64
    phase: str
    elapsed_ms: i64
    width: i64
}

fn tui_visible_len(s: str) -> i64 {
    return s.len()
}

fn tui_format_cost(micro_usd: i64) -> str {
    return f"${micro_usd}"
}

fn tui_format_tokens(n: i64) -> str {
    return f"{n}"
}

fn tui_spinner_frame(tick: i64, color: bool) -> str {
    if color {
        return "*"
    }
    return "*"
}

fn tui_render_status_bar(st: TuiStatus, color: bool) -> str {
    let _ = color
    return f"{st.route_name} {st.model}"
}

fn tui_render_diff(path: str, old_text: str, new_text: str, max_lines: i64, color: bool) -> str {
    let _ = old_text
    let _ = new_text
    let _ = max_lines
    let _ = color
    return f"--- a/{path}\n+++ b/{path}\n"
}

fn tui_complete_slash(prefix: str, commands: [str]) -> [str] {
    let _ = prefix
    return commands
}

fn tui_history_push(mut hist: [str], entry: str, max_entries: i64) -> void {
    if max_entries > 0 and entry.len() > 0 {
        hist.push(entry)
    }
}

import ../src/tui

test "tui scaffold compiles" {
    let st = TuiStatus(
        route_name: "default",
        model: "deepseek",
        turns: 1,
        input_tokens: 100,
        output_tokens: 20,
        cache_hit_pct: 50,
        cost_micro_usd: 420,
        active_workers: 1,
        phase: "idle",
        elapsed_ms: 120,
        width: 80
    )
    assert tui_render_status_bar(st, false).len() > 0
}

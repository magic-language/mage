import ../src/adapters
import ../src/billing
import ../src/budget
import ../src/config

test "Gemini 2.5 settles candidate and thought tokens exactly once" {
    let body = r#"{"candidates":[{"content":{"parts":[{"text":"Done"}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":1500,"candidatesTokenCount":25,"thoughtsTokenCount":850,"totalTokenCount":2375}}"#
    for metadata in [body, body.replace("thoughtsTokenCount", "thinkingTokenCount"), body.replace(r#""thoughtsTokenCount":850"#, r#""thoughtsTokenCount":850,"thinkingTokenCount":850"#)] {
        for model in ["gemini-2.5-pro", "gemini-2.5-flash"] {
            let turn = parse_adapter_response_body("gemini", "google", model, metadata, 250)?
            assert turn.usage.input_tokens == 1500
            assert turn.usage.output_tokens == 875
            assert turn.usage.input_tokens + turn.usage.output_tokens == 2375
            let charge = compute_turn_charge(BillingMode.ApiMetered, "google", model, turn.usage.input_tokens, turn.usage.output_tokens, 0, 0)
            assert charge.pricing_known
            assert charge.output_tokens == 875
            assert charge.cost_micro_usd == if model == "gemini-2.5-pro" { 10625 } else { 2638 }
        }
    }
}

test "Gemini generated token hold and settlement enforce the budget cap" {
    let route = ModelRoute(name: "gemini", protocol: "gemini", provider: "google", model: "gemini-2.5-pro", base_url: "", api_key_env: "", billing_mode: "api_metered", cli_bin: "", max_tokens: 1024, timeout_ms: 1000)
    let turn = parse_adapter_response_body("gemini", route.provider, route.model, r#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Done"}]}}],"usageMetadata":{"promptTokenCount":1500,"candidatesTokenCount":25,"thoughtsTokenCount":850,"totalTokenCount":2375}}"#, 250)?
    let charge = compute_turn_charge(BillingMode.ApiMetered, route.provider, route.model, turn.usage.input_tokens, turn.usage.output_tokens, 0, 0)
    let (hold, known) = estimate_worst_case_route_micro_usd(route, 3732, route.max_tokens)
    assert known
    assert hold == 12115
    assert charge.cost_micro_usd == 10625
    let mut budget = budget_new(50000, 10)?
    for _ in range(4) {
        let remaining = reserve_turn(mut budget, hold)?
        assert remaining >= 0
        let (_, overrun) = settle_turn_actual(mut budget, hold, charge.cost_micro_usd)?
        assert overrun == 0
    }
    assert budget_remaining_cents(budget) == 7500
    assert reserve_turn(mut budget, hold) == Err(2)
    assert budget_total_spent_cents(budget) == 42500
}

import ../src/adapters
import ../src/billing
import ../src/budget
import ../src/config
import ../src/coordinator
import ../src/jobs
import ../src/loop_guard
import ../src/lsp
import ../src/main
import ../src/mcp
import ../src/oracle
import ../src/plugins
import ../src/provider
import ../src/refinery
import ../src/review
import ../src/session
import ../src/tools
import ../src/trace
import ../src/tui
import ../src/wal
import ../src/watchdog
import ./support/promotion
import ./support/worker
import ./support/workflow
import std/http as http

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

test "billing and watchdog scaffold compiles" {
    assert allows_zero_hold(BillingMode.Subscription)
    assert allows_zero_hold(BillingMode.LocalFree)
    assert not allows_zero_hold(BillingMode.ApiMetered)
    assert watchdog_route_key("openai_responses", "openai", "gpt-5") == "openai_responses|openai|gpt-5"
}

test "billing mode parsing, rendering, and zero-hold policy" {
    assert billing_mode_str(parse_billing_mode("api_metered")) == "api_metered"
    assert billing_mode_str(parse_billing_mode("  METERED  ")) == "api_metered"
    assert billing_mode_str(parse_billing_mode("API")) == "api_metered"
    assert billing_mode_str(parse_billing_mode("subscription")) == "subscription"
    assert billing_mode_str(parse_billing_mode("cli_subscription")) == "subscription"
    assert billing_mode_str(parse_billing_mode("plan")) == "subscription"
    assert billing_mode_str(parse_billing_mode("local_free")) == "local_free"
    assert billing_mode_str(parse_billing_mode("local")) == "local_free"
    assert billing_mode_str(parse_billing_mode("free")) == "local_free"
    assert billing_mode_str(parse_billing_mode("mystery-plan")) == "unknown"
    assert billing_mode_str(parse_billing_mode("")) == "unknown"

    assert allows_zero_hold(BillingMode.Subscription)
    assert allows_zero_hold(BillingMode.LocalFree)
    assert not allows_zero_hold(BillingMode.ApiMetered)
    assert not allows_zero_hold(BillingMode.Unknown)
}

test "lookup_model_price covers major providers with longest-prefix matching" {
    let gpt5 = lookup_model_price("openai", "gpt-5")
    assert gpt5.is_some()
    let p_gpt5 = gpt5?
    assert p_gpt5.provider == "openai"
    assert p_gpt5.price_version == "2026-04-v1"
    assert p_gpt5.input_nano_per_tok == 1250
    assert p_gpt5.output_nano_per_tok == 10000
    assert p_gpt5.cache_read_nano_per_tok == 125
    assert p_gpt5.cache_write_nano_per_tok == 0

    let p_gpt5_mini = lookup_model_price("openai", "gpt-5-mini-2026-01")?
    assert p_gpt5_mini.model_prefix == "gpt-5"

    let p_41 = lookup_model_price("openai", "gpt-4.1")?
    assert p_41.input_nano_per_tok == 2000
    assert p_41.output_nano_per_tok == 8000
    assert p_41.cache_read_nano_per_tok == 500

    let p_4omini = lookup_model_price("openai", "gpt-4o-mini")?
    assert p_4omini.input_nano_per_tok == 150
    assert p_4omini.output_nano_per_tok == 600

    let p_o3 = lookup_model_price("openai", "o3")?
    assert p_o3.output_nano_per_tok == 40000
    let p_o4mini = lookup_model_price("openai", "o4-mini")?
    assert p_o4mini.input_nano_per_tok == 1100
    assert p_o4mini.output_nano_per_tok == 4400

    let p_opus = lookup_model_price("anthropic", "claude-opus-4-20260101")?
    assert p_opus.provider == "anthropic"
    assert p_opus.input_nano_per_tok == 15000
    assert p_opus.output_nano_per_tok == 75000
    assert p_opus.cache_write_nano_per_tok == 18750

    let p_sonnet = lookup_model_price("anthropic", "claude-sonnet-4")?
    assert p_sonnet.input_nano_per_tok == 3000
    assert p_sonnet.output_nano_per_tok == 15000
    assert p_sonnet.cache_write_nano_per_tok == 3750

    let p_haiku = lookup_model_price("anthropic", "claude-haiku-4")?
    assert p_haiku.input_nano_per_tok == 800
    assert p_haiku.output_nano_per_tok == 4000
    assert p_haiku.cache_write_nano_per_tok == 1000

    let p_gempro = lookup_model_price("google", "gemini-2.5-pro")?
    assert p_gempro.provider == "google"
    assert p_gempro.input_nano_per_tok == 1250
    assert p_gempro.output_nano_per_tok == 10000
    assert p_gempro.cache_read_nano_per_tok == 312

    let p_gemflash = lookup_model_price("google", "gemini-2.5-flash")?
    assert p_gemflash.input_nano_per_tok == 300
    assert p_gemflash.output_nano_per_tok == 2500
    assert p_gemflash.cache_read_nano_per_tok == 75

    let p_dsflash = lookup_model_price("deepseek", "deepseek-v4.1-flash")?
    assert p_dsflash.provider == "deepseek"
    assert p_dsflash.input_nano_per_tok == 140
    assert p_dsflash.output_nano_per_tok == 280
    assert p_dsflash.cache_read_nano_per_tok == 14

    let p_dschat = lookup_model_price("openrouter", "deepseek/deepseek-chat")?
    assert p_dschat.model_prefix == "deepseek-chat"
    assert p_dschat.input_nano_per_tok == 270
    assert p_dschat.output_nano_per_tok == 1100

    let p_dsreason = lookup_model_price("openrouter", "deepseek/deepseek-reasoner")?
    assert p_dsreason.input_nano_per_tok == 550
    assert p_dsreason.output_nano_per_tok == 2190
    assert p_dsreason.cache_read_nano_per_tok == 140
}

test "lookup_model_price normalizes provider prefixes and rejects unknown models" {
    let a = lookup_model_price("openai", "openai/gpt-5")?
    assert a.model_prefix == "gpt-5"
    let b = lookup_model_price("openai", "  OpenAI/GPT-5  ")?
    assert b.model_prefix == "gpt-5"
    let c = lookup_model_price("anthropic", "anthropic/claude-sonnet-4")?
    assert c.model_prefix == "claude-sonnet-4"
    let d = lookup_model_price("", "gpt-5")?
    assert d.provider == "openai"

    assert lookup_model_price("openai", "totally-unknown-model-x").is_none()
    assert lookup_model_price("", "").is_none()
    assert lookup_model_price("openai", "   ").is_none()
    assert lookup_model_price("openai", "claude-opus-4").is_some()
    assert lookup_model_price("anthropic", "gpt-5").is_some()
}

test "compute_turn_charge metered math is exact micro-USD with cache tokens" {
    let r1 = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-5", 1000, 500, 200, 0)
    assert r1.pricing_known
    assert r1.note == "metered"
    assert r1.price_version == "2026-04-v1"
    assert r1.input_tokens == 1000
    assert r1.output_tokens == 500
    assert r1.cache_read_tokens == 200
    assert r1.cache_write_tokens == 0
    assert r1.cost_micro_usd == 6025

    let r2 = compute_turn_charge(BillingMode.ApiMetered, "anthropic", "claude-sonnet-4", 2000, 300, 500, 400)
    assert r2.pricing_known
    assert r2.note == "metered"
    assert r2.price_version == "2026-04-v1"
    assert r2.cost_micro_usd == 12150

    let r3 = compute_turn_charge(BillingMode.ApiMetered, "deepseek", "deepseek-v4.1-flash", 10000, 1000, 0, 0)
    assert r3.cost_micro_usd == 1680

    let r4 = compute_turn_charge(BillingMode.ApiMetered, "google", "gemini-2.5-flash", 4000, 800, 1000, 0)
    assert r4.price_version == "2026-04-v1"
    assert r4.cost_micro_usd == 2975

    let r_round = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 1, 1, 0, 0)
    assert r_round.cost_micro_usd == 1

    let r_zero = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-5", 0, 0, 0, 0)
    assert r_zero.cost_micro_usd >= 1000
    assert not r_zero.pricing_known
    assert r_zero.note == "missing_usage_fallback"

    let r_clamp = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4.1", 100, 0, 300, 0)
    assert r_clamp.cost_micro_usd == 150

    let r_neg = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-5", -5, -1, -9, -3)
    assert r_neg.input_tokens == 0
    assert r_neg.output_tokens == 0
    assert r_neg.cache_read_tokens == 0
    assert r_neg.cache_write_tokens == 0
    assert r_neg.cost_micro_usd >= 1000
    assert not r_neg.pricing_known
}

test "compute_turn_charge charges conservative fallback for unknown models while keeping pricing_known false" {
    let r = compute_turn_charge(BillingMode.ApiMetered, "openai", "mystery-model-9", 100000, 50000, 0, 0)
    assert not r.pricing_known
    assert r.cost_micro_usd == 1050000
    assert r.price_version == "unpriced"
    assert r.note == "unknown_model_price"
    assert r.billing_mode == BillingMode.ApiMetered
    assert r.provider == "openai"
    assert r.model == "mystery-model-9"
    assert r.input_tokens == 100000
    assert r.output_tokens == 50000

    let r_empty = compute_turn_charge(BillingMode.ApiMetered, "openai", "", 1000, 1000, 0, 0)
    assert not r_empty.pricing_known
    assert r_empty.cost_micro_usd == 18000
    assert r_empty.note == "unknown_model_price"

    let r_zero_tok = compute_turn_charge(BillingMode.ApiMetered, "openai", "vendor/mystery-xl-99", 0, 0, 0, 0)
    assert not r_zero_tok.pricing_known
    assert r_zero_tok.cost_micro_usd >= 1
}

test "compute_turn_charge subscription, local_free, and unknown modes are honest" {
    let sub = compute_turn_charge(BillingMode.Subscription, "anthropic", "claude-opus-4", 999999, 888888, 100, 200)
    assert sub.pricing_known
    assert sub.cost_micro_usd == 0
    assert sub.price_version == "subscription"
    assert sub.note == "subscription_included"
    assert sub.billing_mode == BillingMode.Subscription
    assert sub.input_tokens == 999999
    assert sub.output_tokens == 888888

    let loc = compute_turn_charge(BillingMode.LocalFree, "local", "llama-3-70b", 5000, 4000, 0, 0)
    assert loc.pricing_known
    assert loc.cost_micro_usd == 0
    assert loc.price_version == "local"
    assert loc.note == "local_free"

    let unk = compute_turn_charge(BillingMode.Unknown, "openai", "gpt-5", 5000, 4000, 0, 0)
    assert not unk.pricing_known
    assert unk.cost_micro_usd == 75000
    assert unk.price_version == "unpriced"
    assert unk.note == "unknown_billing_mode"
}

test "watchdog route keys normalize case, whitespace, and empty segments" {
    assert watchdog_route_key("openai_responses", "openai", "gpt-5") == "openai_responses|openai|gpt-5"
    assert watchdog_route_key("  OpenAI_Responses ", " OpenAI ", " GPT-5 ") == "openai_responses|openai|gpt-5"
    assert watchdog_route_key("openai_chat", "openai", "") == "openai_chat|openai|_"
    assert watchdog_route_key("", "", "gpt-5") == "_|_|gpt-5"
    assert watchdog_route_key("", "", "") == ""
    assert watchdog_route_key("openai_chat", "openai", "gpt-4.1") != watchdog_route_key("openai_responses", "openai", "gpt-5")
    assert watchdog_route_key("openai_chat", "openai", "gpt-4.1") != watchdog_route_key("openai_chat", "openai", "gpt-5")
}

test "watchdog route circuit breaker trips and stays isolated per route" {
    let wd = watchdog_new(1000, 4, [], 90000, 5000)
    let t0 = 2000

    assert watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", t0) == None
    assert watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", t0 + 10) == None
    assert not watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", t0 + 20)

    let trip = watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", t0 + 30)
    assert trip.is_some()
    assert watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", t0 + 40)

    assert not watchdog_is_route_excluded(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", t0 + 40)
    assert not watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-4.1", t0 + 40)
    assert not watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-4.1", t0 + 40)
    assert not watchdog_is_route_excluded(wd, "openai_responses", "anthropic", "gpt-5", t0 + 40)

    let trip_ts = t0 + 30
    assert watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", trip_ts + 4999)
    assert not watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", trip_ts + 5000)

    assert watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", trip_ts + 5100) == None
    assert watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", trip_ts + 5110) == None
    assert watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", trip_ts + 5120).is_some()
    assert watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", trip_ts + 5130)
}

test "watchdog route counters are independent across routes and malformed strikes trip at two" {
    let wd = watchdog_new(1000, 4, [], 90000, 60000)
    let a_ok = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_500", 3000)
    let b_ok = watchdog_record_route_err(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", "http_status_500", 3010)
    assert a_ok == None
    assert b_ok == None
    assert watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_500", 3020) == None
    assert watchdog_record_route_err(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", "http_status_500", 3030) == None
    assert not watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-4.1", 3040)
    assert not watchdog_is_route_excluded(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", 3040)

    let a_trip = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_500", 3050)
    assert a_trip.is_some()
    assert watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-4.1", 3060)
    assert not watchdog_is_route_excluded(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", 3060)

    let wd2 = watchdog_new(1000, 4, [], 90000, 60000)
    assert watchdog_record_route_err(wd2, "openai_responses", "openai", "o3", "sse_incomplete: truncated", 4000) == None
    let mal_trip = watchdog_record_route_err(wd2, "openai_responses", "openai", "o3", "sse_malformed_json: {", 4010)
    assert mal_trip.is_some()
    assert watchdog_is_route_excluded(wd2, "openai_responses", "openai", "o3", 4020)
    assert not watchdog_is_route_excluded(wd2, "openai_responses", "openai", "o4-mini", 4020)

    let wd3 = watchdog_new(1000, 4, [], 90000, 60000)
    assert watchdog_record_route_ok(wd3, "openai_responses", "openai", "gpt-5", 500, 400, 200, 5000) == None
    let slow_trip = watchdog_record_route_ok(wd3, "openai_responses", "openai", "gpt-5", 20000, 40, 200, 5100)
    assert slow_trip.is_some()
    assert watchdog_is_route_excluded(wd3, "openai_responses", "openai", "gpt-5", 5200)
    assert not watchdog_is_route_excluded(wd3, "openai_chat", "openai", "gpt-5", 5200)
    assert watchdog_record_route_ok(wd3, "openai_chat", "openai", "gpt-5", 500, 400, 200, 5300) == None
    assert not watchdog_is_route_excluded(wd3, "openai_chat", "openai", "gpt-5", 5400)
}

test "watchdog route recording ignores empty keys and exposes excluded route list" {
    let wd = watchdog_new(1000, 4, [], 90000, 4000)
    assert watchdog_record_route_ok(wd, "", "", "", 500, 400, 200, 2000) == None
    assert watchdog_record_route_err(wd, "", "", "", "http_status_503", 2000) == None
    assert not watchdog_is_route_excluded(wd, "", "", "", 2000)

    let _ = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-5", "http_status_503", 2100)
    let _ = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-5", "http_status_503", 2110)
    let _ = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-5", "http_status_503", 2120)
    let ignored = watchdog_get_ignored_providers(wd, 2130)
    assert ignored.len() == 1
    assert ignored[0] == "openai_chat|openai|gpt-5"
    assert watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-5", 2130)
    assert not watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-5", 7000)
}

test "billing charge records preserve request identity and clamp negatives per mode" {
    let sub_neg = compute_turn_charge(BillingMode.Subscription, "anthropic", "claude-opus-4", -10, -20, -30, -40)
    assert sub_neg.input_tokens == 0
    assert sub_neg.output_tokens == 0
    assert sub_neg.cache_read_tokens == 0
    assert sub_neg.cache_write_tokens == 0
    assert sub_neg.cost_micro_usd == 0
    assert sub_neg.pricing_known
    assert sub_neg.note == "subscription_included"

    let loc_neg = compute_turn_charge(BillingMode.LocalFree, "local", "", -1, -1, -1, -1)
    assert loc_neg.cost_micro_usd == 0
    assert loc_neg.price_version == "local"
    assert loc_neg.note == "local_free"
    assert loc_neg.model == ""

    let unk_neg = compute_turn_charge(BillingMode.Unknown, "", "", -5, -5, -5, -5)
    assert not unk_neg.pricing_known
    assert unk_neg.cost_micro_usd >= 1000
    assert unk_neg.price_version == "unpriced"
    assert unk_neg.note == "unknown_billing_mode"
    assert unk_neg.billing_mode == BillingMode.Unknown
}

test "metered charge math scales linearly and rounds up to whole micro-USD" {
    let one = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 1, 0, 0, 0)
    assert one.cost_micro_usd == 1
    let two = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 2, 0, 0, 0)
    assert two.cost_micro_usd == 1
    let seven = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4o-mini", 7, 0, 0, 0)
    assert seven.cost_micro_usd == 2

    let big = compute_turn_charge(BillingMode.ApiMetered, "anthropic", "claude-opus-4", 100000, 20000, 50000, 10000)
    assert big.cost_micro_usd == 3262500
    assert big.pricing_known
    assert big.price_version == "2026-04-v1"

    let all_cache = compute_turn_charge(BillingMode.ApiMetered, "anthropic", "claude-sonnet-4", 900, 0, 900, 0)
    assert all_cache.cost_micro_usd == 2970
    assert all_cache.pricing_known

    let cache_only = compute_turn_charge(BillingMode.ApiMetered, "anthropic", "claude-sonnet-4", 0, 0, 1000, 1000)
    assert cache_only.cost_micro_usd == 4050
}

test "lookup_model_price resolves openrouter and deepseek aliases with provider hints" {
    let ds_via_openrouter = lookup_model_price("openrouter", "deepseek/deepseek-v4.1-flash")?
    assert ds_via_openrouter.model_prefix == "deepseek-v4.1-flash"
    assert ds_via_openrouter.provider == "deepseek"
    assert ds_via_openrouter.price_version == "2026-04-v1"

    let ds_reasoner_upper = lookup_model_price("DeepSeek", "  DeepSeek/DeepSeek-Reasoner  ")?
    assert ds_reasoner_upper.model_prefix == "deepseek-reasoner"
    assert ds_reasoner_upper.output_nano_per_tok == 2190

    let gpt5_nested = lookup_model_price("openrouter", "openai/gpt-5-mini")?
    assert gpt5_nested.provider == "openai"
    assert gpt5_nested.model_prefix == "gpt-5"

    let gemini = lookup_model_price("google_ai", "models/gemini-2.5-pro-001")?
    assert gemini.provider == "google"
    assert gemini.model_prefix == "gemini-2.5-pro"

    assert lookup_model_price("openai", "gpt-5x").is_none()
    assert lookup_model_price("openai", "o").is_none()
    assert lookup_model_price("openai", "gpt-4").is_none()
}

test "watchdog route keys isolate model-only and protocol-only segments" {
    assert watchdog_route_key("", "openai", "gpt-5") == "_|openai|gpt-5"
    assert watchdog_route_key("openai_chat", "", "gpt-5") == "openai_chat|_|gpt-5"
    assert watchdog_route_key("openai_chat", "openai", "   ") == "openai_chat|openai|_"
    assert watchdog_route_key("openai_chat", "openai", "gpt-5") == watchdog_route_key("OpenAI_Chat", "OpenAI", "GPT-5")
    assert watchdog_route_key("openai_chat", "openai", "gpt-5") != watchdog_route_key("openai_chat", "openrouter", "gpt-5")
}

test "watchdog route cooldown expiry restores eligibility and re-trips on fresh strikes" {
    let wd = watchdog_new(1000, 4, [], 90000, 3000)
    let _ = watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", 1000)
    let _ = watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", 1010)
    let trip = watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", 1020)
    assert trip.is_some()
    assert watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", 1020)
    assert watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", 4019)
    assert not watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", 4020)

    let ignored_after = watchdog_get_ignored_providers(wd, 4020)
    assert ignored_after.len() == 0

    assert watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", 4030) == None
    assert watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", 4040) == None
    let retrip = watchdog_record_route_err(wd, "openai_responses", "openai", "gpt-5", "http_status_503", 4050)
    assert retrip.is_some()
    assert watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-5", 4060)
    assert not watchdog_is_route_excluded(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", 4060)
}

test "watchdog route ok resets accumulated error strikes on the same route only" {
    let wd = watchdog_new(1000, 4, [], 90000, 60000)
    assert watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_500", 2000) == None
    assert watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_500", 2010) == None
    assert watchdog_record_route_ok(wd, "openai_chat", "openai", "gpt-4.1", 400, 500, 150, 2020) == None
    assert watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_500", 2030) == None
    assert watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_500", 2040) == None
    assert not watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-4.1", 2050)
    let trip = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_500", 2060)
    assert trip.is_some()
    assert watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-4.1", 2070)
}

test "watchdog route list exposes every excluded route independently" {
    let wd = watchdog_new(1000, 4, [], 90000, 60000)
    let _ = watchdog_record_route_ok(wd, "gemini", "google", "gemini-2.5-pro", 300, 400, 200, 2990)
    let _ = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_503", 3000)
    let _ = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_503", 3010)
    let _ = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_503", 3020)
    let _ = watchdog_record_route_err(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", "http_status_503", 3030)
    let _ = watchdog_record_route_err(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", "http_status_503", 3040)
    let _ = watchdog_record_route_err(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", "http_status_503", 3050)
    let ignored = watchdog_get_ignored_providers(wd, 3060)
    assert ignored.len() == 2
    assert watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-4.1", 3060)
    assert watchdog_is_route_excluded(wd, "anthropic_messages", "anthropic", "claude-sonnet-4", 3060)
    assert not watchdog_is_route_excluded(wd, "gemini", "google", "gemini-2.5-pro", 3060)
    assert not watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-5", 3060)
    assert not watchdog_is_route_excluded(wd, "openai_responses", "openai", "gpt-4.1", 3060)
}

test "watchdog exclusions recorded as bare provider names are enforced by route lookups" {
    let wd = watchdog_new(1000, 4, [], 90000, 60000)
    let _ = watchdog_record_provider_err(wd, "SlowVendor", "http_status_503", 2000)
    let _ = watchdog_record_provider_err(wd, "SlowVendor", "http_status_503", 2010)
    let trip = watchdog_record_provider_err(wd, "SlowVendor", "http_status_503", 2020)
    assert trip.is_some()

    assert watchdog_is_route_excluded(wd, "anthropic_messages", "SlowVendor", "claude-sonnet-4", 2030)
    assert watchdog_is_route_excluded(wd, "openai_chat", "SlowVendor", "gpt-4.1", 2030)
    assert watchdog_route_exclusion_keys("anthropic_messages", "SlowVendor", "claude-sonnet-4").len() == 2

    assert not watchdog_is_route_excluded(wd, "anthropic_messages", "other", "claude-sonnet-4", 2030)
    assert not watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-4.1", 2030)
}

test "watchdog openrouter vendor prefix exclusion matches the dispatched route" {
    let wd = watchdog_new(1000, 4, [], 90000, 60000)
    let _ = watchdog_record_provider_err(wd, "deepseek", "http_status_503", 3000)
    let _ = watchdog_record_provider_err(wd, "deepseek", "http_status_503", 3010)
    let trip = watchdog_record_provider_err(wd, "deepseek", "http_status_503", 3020)
    assert trip.is_some()

    assert watchdog_is_route_excluded(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", 3030)
    assert watchdog_is_route_excluded(wd, "openrouter", "openrouter", "deepseek/deepseek-reasoner", 3030)
    assert not watchdog_is_route_excluded(wd, "openrouter", "openrouter", "openai/gpt-5", 3030)
    assert not watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-5", 3030)
}

test "watchdog route exclusion keys are symmetric between record and lookup" {
    let wd = watchdog_new(1000, 4, [], 90000, 60000)
    let _ = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_503", 4000)
    let _ = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_503", 4010)
    let trip = watchdog_record_route_err(wd, "openai_chat", "openai", "gpt-4.1", "http_status_503", 4020)
    assert trip.is_some()
    assert watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-4.1", 4030)
    assert not watchdog_is_route_excluded(wd, "openai_chat", "openai", "gpt-5", 4030)
    let keys = watchdog_route_exclusion_keys("openai_chat", "OpenAI", " GPT-4.1 ")
    assert keys.len() == 2
    assert keys[0] == "openai_chat|openai|gpt-4.1"
    assert keys[1] == "openai"
    assert watchdog_route_exclusion_keys("", "", "").len() == 0
}

test "non-streaming turns reporting decode_tps zero never trip the circuit breaker" {
    assert not is_slow_provider_turn(150, 0)
    assert not is_slow_provider_turn(500, 0)
    assert is_slow_provider_turn(100, 179)
    assert provider_tps_sample_valid(0, 0)
    assert not provider_tps_sample_valid(0, 150)
    assert provider_tps_sample_valid(120, 150)

    let wd = watchdog_new(1000, 4, [], 90000, 60000)
    let r1 = watchdog_record_provider_ok(wd, "NoStreamProv", 500, 0, 150, 2000)
    assert r1 == None
    let r2 = watchdog_record_provider_ok(wd, "NoStreamProv", 800, 0, 400, 2100)
    assert r2 == None
    let r3 = watchdog_record_provider_ok(wd, "NoStreamProv", 900, 0, 400, 2200)
    assert r3 == None
    assert not watchdog_is_route_excluded(wd, "openai_chat", "NoStreamProv", "gpt-4.1", 2300)
    let tel = watchdog_provider_telemetry_snapshot(wd)
    let mut found = false
    for p in tel {
        if p.provider_name == "NoStreamProv" {
            found = true
            assert not p.excluded
            assert p.slow_count == 0
        }
    }
    assert found
}

test "empty and truncated diffs can never be approved as a full code review" {
    assert peer_review_diff_is_empty("")
    assert peer_review_diff_is_empty("   \n\t\n ")
    assert not peer_review_diff_is_empty("diff --git a/x.mg b/x.mg\n+a\n")
    assert peer_review_diff_guard("").is_err()
    let empty_err = peer_review_diff_guard("   ")
    assert empty_err.is_err()
    let empty_outcome = peer_review_empty_diff_outcome()
    assert not empty_outcome.ok
    assert not empty_outcome.verdict.approve
    assert empty_outcome.verdict.verdict == "error"
    assert empty_outcome.error_msg.contains("peer_review_empty_diff")
    assert empty_outcome.error_msg == peer_review_empty_diff_reason()

    let ignore_diff = "diff --git a/.gitignore b/.gitignore\n+node_modules\n"
    assert peer_review_diff_touches_ignore_rules(ignore_diff)
    assert peer_review_diff_guard(ignore_diff).is_err()
    let real_diff = "diff --git a/src/x.mg b/src/x.mg\n+let a = 1\n"
    assert not peer_review_diff_touches_ignore_rules(real_diff)
    assert peer_review_diff_guard(real_diff).is_ok()

    let approve_json = "{\"verdict\":\"approve\",\"reason\":\"looks fine\",\"issues\":[]}"
    let full = parse_peer_review_verdict_strict(approve_json, false)?
    assert full.approve
    assert not peer_review_merge_blocked(full, false)

    assert parse_peer_review_verdict_strict(approve_json, true).is_err()
    let truncated = parse_peer_review_verdict_ex(approve_json, true)?
    assert not truncated.approve
    assert truncated.partial_review
    assert peer_review_merge_blocked(truncated, true)
    assert peer_review_partial_blocks_merge(full, true)

    let reject_json = "{\"verdict\":\"reject\",\"reason\":\"swallows errors\",\"issues\":[\"x\"]}"
    let partial_reject = parse_peer_review_verdict_strict(reject_json, true)?
    assert not partial_reject.approve
    assert partial_reject.verdict == "reject"

    assert peer_review_default_max_tokens() == 16384
}

priv fn metered_proxy(server: i64, counts: chan<i64>) needs { net, async } {
    let mut calls = 0
    while true {
        let conn = match http_accept(server) {
            Ok(c) => c
            Err(_) => break
        }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            break
        }
        calls += 1
        let body = if calls == 1 {
            r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Read the API contract first."}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.08}}"#
        } else {
            r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Done"}}],"usage":{"prompt_tokens":100,"completion_tokens":20,"cost":0.03}}"#
        }
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(counts, calls)
}

priv fn follow_proxy_config(port: i64) -> str {
    return f"[roles]\nplanner = \"proxy\"\nworker = \"proxy\"\ndefault = \"proxy\"\n[routes.proxy]\nmodel = \"gpt-4.1\"\nbase_url = \"http://127.0.0.1:{port}/v1/chat/completions\"\napi_key_env = \"MAGE_RECIPE_TEST_KEY\"\n"
}

priv fn follow_plan(budget: i64) -> Result<(i64, SessionSummary), str> needs { fs, net, exec, env, clock, async, rand } {
    let dir = f"/tmp/mage_plan_{rand_u64()}"
    fs_mkdir_all(dir)?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let counts: chan<i64> = chan(1)
    let cfg = parse_config_toml(follow_proxy_config(port))?
    let route = resolve_role_route(cfg, "worker", "")
    let plan = build_execution_plan("Explain the API", [], 1, "plan_first", false)
    assert plan.mode == SessionMode.PlanFirst
    let mut jobs = job_registry_new(f"{dir}/.mage/jobs")
    let mut result: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("not started")
    scope {
        spawn metered_proxy(server, counts)
        result = execute_session_prompt_ex("Explain the API", dir, cfg, route, "synthetic", discover_verify_plan(dir, ""), false, plan, 1, 2, budget, 75, "", [], mut jobs, true)
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let calls = recv(counts)
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    let (summary, _, _) = result?
    return Ok((calls, summary))
}

test "a keyed planner makes no gateway call at zero budget" with fs, net, exec, env, fake_clock(529600), async, rand {
    let (calls, summary) = follow_plan(0)?
    assert calls == 0
    assert summary.outcome == SessionOutcome.BudgetExhausted
}

test "a shared keyed route settles both planner and worker usage" with fs, net, exec, env, fake_clock(529700), async, rand {
    let (calls, summary) = follow_plan(500000)?
    assert calls == 2
    assert summary.outcome == SessionOutcome.Completed
    assert summary.cost_micro_usd == 110000
}

test "a direct worker using api_key_env honors zero budget without a CLI key" with fs, net, exec, env, async, rand {
    let dir = f"/tmp/mage_env_key_{rand_u64()}"
    fs_mkdir_all(dir)?
    let server = http_listen("127.0.0.1:0")?
    defer http_close(server)
    let port = http_local_port(server)?
    let counts: chan<i64> = chan(1)
    fs_write_text(f"{dir}/mage.toml", follow_proxy_config(port))?
    let mut env: Map<str, str> = {}
    env.set("MAGE_RECIPE_TEST_KEY", "synthetic")
    env.set("HOME", dir)
    let mut result: Result<(i64, str, str), str> = Err("not started")
    scope {
        spawn metered_proxy(server, counts)
        result = exec_run_ex(resolve_magic_bin(), ["run", "src/main.mg", "--", "Explain the API", "--dir", dir, "--mode", "direct", "--route", "proxy", "--budget-usd", "0", "--json"], ".", env, "", 60000)
        let _ = http_get(f"http://127.0.0.1:{port}/stop")
    }
    let calls = recv(counts)
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    let (rc, out, _) = result?
    assert out.contains("\"mode\":\"Direct\"")
    assert calls == 0
    assert rc != 0
    assert out.contains("BudgetExhausted")
}

test "budget conservation: reserve, settle, overrun accounting, zero-hold rejection, and rollback on error" {
    let mut b = match budget_new(100, 6) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert budget_remaining_cents(b) == 100

    assert reserve_turn(mut b, 0) == Err(5)
    assert compute_turn_hold(b, 0) == Err(5)

    assert reserve_turn(mut b, 30) == Ok(70)
    assert b.reserved_cents == 30
    assert b.turns_used == 1
    assert b.spent_cents == 0

    assert settle_turn(mut b, 30, 35).is_err()
    assert b.reserved_cents == 30
    assert b.spent_cents == 0

    assert settle_turn(mut b, 30, 12) == Ok(88)
    assert b.spent_cents == 12
    assert b.reserved_cents == 0
    assert budget_remaining_cents(b) == 88

    assert reserve_turn(mut b, 25) == Ok(63)
    assert b.turns_used == 2
    refund_turn(mut b, 25)
    assert b.reserved_cents == 0
    assert b.spent_cents == 12
    assert budget_remaining_cents(b) == 88

    assert reserve_turn(mut b, 90) == Err(2)
    assert b.turns_used == 2
    assert b.reserved_cents == 0

    assert reserve_turn(mut b, 20) == Ok(68)
    let l1 = open_turn_lease(1, 20)
    assert settle_turn_lease(move l1, mut b, 8) == Ok((80, 0))
    assert b.spent_cents == 20
    assert b.reserved_cents == 0
    assert b.turns_used == 3

    assert reserve_turn(mut b, 50) == Ok(30)
    assert compute_turn_hold(b, 40) == Err(6)
    let l2 = open_turn_lease(2, 50)
    assert settle_turn_lease(move l2, mut b, 95) == Ok((0, 15))
    assert b.spent_cents == 100
    assert b.overrun_cents == 15
    assert budget_total_spent_cents(b) == 115
    assert reserve_turn(mut b, 1) == Err(2)
    assert compute_turn_hold(b, 1) == Err(2)

    assert estimate_cost_micro_usd(true, 20000, 16000, 0, 0) == 12600
    let wc_flash = estimate_worst_case_turn_cost_micro_usd(true, 9000, 16384)
    let wc_pro = estimate_worst_case_turn_cost_micro_usd(false, 9000, 16384)
    assert wc_flash > 10000 and wc_flash < 15000
    assert wc_pro > wc_flash
    let wc_10w = estimate_worst_case_turn_cost_micro_usd(true, 60000, 16384) * 10
    assert wc_10w < 2500000
}

test "linear TurnLease refund, pre-gen retry refund, and ambiguous forfeit behavior" {
    let mut b = match budget_new(50, 5) {
        Ok(v) => v
        Err(_) => {
            assert false
            return
        }
    }
    assert reserve_turn(mut b, 20) == Ok(30)
    let lease = open_turn_lease(99, 20)
    assert refund_turn_lease(move lease, mut b) == Ok(50)
    assert b.reserved_cents == 0
    assert b.spent_cents == 0
    assert b.turns_used == 1

    assert reserve_turn(mut b, 15) == Ok(35)
    let lease_pg = open_turn_lease(101, 15)
    assert refund_turn_lease_pre_gen(move lease_pg, mut b) == Ok(50)
    assert b.turns_used == 1
    assert b.reserved_cents == 0

    assert reserve_turn(mut b, 15) == Ok(35)
    let lease2 = open_turn_lease(100, 15)
    assert forfeit_turn_lease(move lease2, mut b) == Ok(35)
    assert b.reserved_cents == 0
    assert b.spent_cents == 15
    assert b.turns_used == 2
}

test "Coordinator permit pool, budget exhaustion, refund, forfeit, poison flag, and recipe parsing" with fake_clock(1000), async {
    let coord = coordinator_new(50000, 10, 4, 2, 2)?
    let (l1, _) = coord_acquire_provider_turn(coord, 5000)?
    let res2 = coord_acquire_provider_turn(coord, 5000)
    match res2 {
        Err(_) {
            let _ = coord_settle_provider_turn(coord, move l1, 0, true)
            assert false
            return
        }
        Ok(pair2) {
            let (l2, _) = pair2
            let s1 = coord_snapshot(coord)
            assert s1.provider_inflight == 2
            assert s1.reserved_units == 10000
            assert s1.spent_units == 0

            let r1 = coord_settle_provider_turn(coord, move l1, 1200, false)
            let r2 = coord_settle_provider_turn(coord, move l2, 0, true)
            assert r1.is_ok()
            assert r2.is_ok()
        }
    }

    let (l3, _) = coord_acquire_provider_turn(coord, 4000)?
    let rf = coord_refund_provider_turn(coord, move l3)
    assert rf.is_ok()

    let s2 = coord_snapshot(coord)
    assert s2.provider_inflight == 0
    assert s2.reserved_units == 0
    assert s2.spent_units == 6200
    assert s2.remaining_units == 43800
    assert s2.total_ambiguous_forfeits == 1
    assert s2.total_refunds == 1

    let too_big = coord_acquire_provider_turn_ex(coord, 45000, 50)
    match too_big {
        Ok(tup) {
            let (lx, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lx)
            assert false
        }
        Err(msg) => assert msg == "budget_exhausted"
    }

    coord_mark_refinery_poisoned(coord, "simulated rollback error")
    let (is_p, p_why) = coord_is_refinery_poisoned(coord)
    assert is_p and p_why == "simulated rollback error"

    let recipe_json = r#"{"repo_dir":"/tmp/repo","max_workers":10,"max_provider_inflight":3,"max_build_permits":2,"budget_micro_usd":50000,"roles":{"default":"deepseek/v4.1-flash","smol":"deepseek/smol"},"verify_cmd":"magic check","tasks":[{"id":"t1","role":"smol","prompt":"Fix A","owned_files":["a.mg"]},{"id":"t2","prompt":"Fix B","owned_files":["b.mg"]}]}"#
    let rec = parse_team_recipe(recipe_json)?
    assert rec.tasks.len() == 2
    assert rec.max_workers == 10
    assert rec.max_provider_inflight == 3
    assert rec.max_build_permits == 2
    assert rec.max_tokens == 16384
    assert resolve_task_model(rec.roles, "smol", "cli-m") == "deepseek/smol"
    assert resolve_task_model(rec.roles, "default", "cli-m") == "deepseek/v4.1-flash"
    assert resolve_task_model(rec.roles, "unknown", "cli-m") == "deepseek/v4.1-flash"

    let custom_tok_json = r#"{"repo_dir":"/tmp/repo","max_tokens":8192,"tasks":[{"id":"t1","prompt":"Fix A","owned_files":["a.mg"]}]}"#
    let rec2 = parse_team_recipe(custom_tok_json)?
    assert rec2.max_tokens == 8192
}

test "loop_guard normalizes artifact/spill_path and transport retry forfeit does not steal logical turns" with fake_clock(1000), async {
    let err1 = "exit_code=1 total_chars=50 truncated=false artifact=step_1_c0.log spill_path=/tmp/w/.mage/spill/step_1_c0.log\ncompile failed"
    let err2 = "exit_code=1 total_chars=50 truncated=false artifact=step_2_c3.log spill_path=/tmp/w/.mage/spill/step_2_c3.log\ncompile failed"
    assert normalize_error_sig(err1) == normalize_error_sig(err2)
    let k1 = make_attempt_key("run", r#"{"cmd":"magic check"}"#, "", err1)
    let k2 = make_attempt_key("run", r#"{"cmd":"magic check"}"#, "", err2)
    assert k1 == k2

    let mut hist: [str] = []
    assert record_failure(mut hist, k1) == 0
    assert record_failure(mut hist, k2) == 1
    assert record_failure(mut hist, k2) == 2

    assert not should_block_run_for_progress(true, false, 0, 4)
    assert should_block_run_for_progress(true, false, 0, 5)
    assert not should_block_run_for_progress(true, false, 1, 5)
    assert not should_block_run_for_progress(true, true, 0, 6)
    assert not should_block_run_for_progress(false, false, 0, 9)
    assert should_block_run_for_progress(false, false, 0, 10)

    let coord = coordinator_new(50000, 2, 2, 2, 2)?
    let (l_retry, _) = coord_acquire_provider_turn(coord, 3000)?
    let f_res = coord_forfeit_provider_retry_ex(coord, move l_retry)?
    let (_, _, forfeited) = f_res
    assert forfeited == 3000
    let snap1 = coord_snapshot(coord)
    assert snap1.spent_units == 3000
    assert snap1.reserved_units == 0
    assert snap1.turns_used == 0
    assert snap1.total_ambiguous_forfeits == 1

    let (l_t1, _) = coord_acquire_provider_turn(coord, 2000)?
    let _ = coord_settle_provider_turn(coord, move l_t1, 500, false)?
    let (l_t2, _) = coord_acquire_provider_turn(coord, 2000)?
    let _ = coord_settle_provider_turn(coord, move l_t2, 500, false)?
    let snap2 = coord_snapshot(coord)
    assert snap2.turns_used == 2
    assert snap2.spent_units == 4000
}

test "e2e planner/reviewer role wiring, unknown metered model pricing_known=false, and content-bound rev hash" with fs, net, exec, env, fake_clock(70000), async, rand {
    let dir = f"/tmp/mage_e2e_roles_{rand_u64()}"
    let _ = e2e_init_repo(dir, "base.txt", "base\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let toml_cfg = f"max_workers = 4\n[routes.plan_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4.1\"\nbase_url = \"http://127.0.0.1:{port}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[routes.work_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4o-mini\"\nbase_url = \"http://127.0.0.1:{port}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[routes.rev_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4.1\"\nbase_url = \"http://127.0.0.1:{port}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[roles]\ndefault = \"work_r\"\nplanner = \"plan_r\"\nworker = \"work_r\"\nreviewer = \"rev_r\"\n"
    let cfg = parse_config_toml(toml_cfg)?
    let worker_r = resolve_role_route(cfg, "worker", "")
    let plan = build_execution_plan("plan and update app.txt", [], 1, "plan_first", false)
    assert plan.mode == SessionMode.PlanFirst
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_planner_worker_reviewer_server(srv, ch)
        res = execute_session_prompt_ex("create app.txt with v2", dir, cfg, worker_r, "k", discover_verify_plan(dir, "true"), false, plan, 1, 8, 5000000, 75, "", [], mut jreg, true)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let (sum, rr, _) = res?
    assert rep == "planner=true worker=true reviewer=true"
    assert sum.outcome == SessionOutcome.Completed
    assert sum.turns_used == rr.turns + 2
    assert sum.cost_micro_usd > rr.cost_micro_usd

    let srv_u = http_listen("127.0.0.1:0")?
    defer http_close(srv_u)
    let pu = http_local_port(srv_u)?
    let ch_u: chan<i64> = chan(1)
    let unk_r = ModelRoute(
        name: "unk",
        protocol: "openai_chat",
        provider: "openai",
        model: "totally-unpriced-v9",
        base_url: f"http://127.0.0.1:{pu}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let (unk_hold, unk_known) = estimate_worst_case_route_micro_usd(unk_r, 500, 1024)
    assert not unk_known
    assert unk_hold > 0
    let plan_u = build_execution_plan("hello", [], 1, "direct", false)
    let mut jreg_u = job_registry_new(f"{dir}/.mage/jobs_u")
    let mut res_u: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_unknown_model_server(srv_u, ch_u)
        res_u = execute_session_prompt_ex("hello", dir, empty_mage_config(), unk_r, "k", discover_verify_plan(dir, ""), false, plan_u, 1, 4, 50000000, 75, "", [], mut jreg_u, true)
    }
    let _ = recv(ch_u)
    let (sum_u, rr_u, _) = res_u?
    assert sum_u.outcome == SessionOutcome.Completed
    assert not rr_u.pricing_known
    assert rr_u.unknown_cost_turns == 1
    assert not sum_u.pricing_known
    assert sum_u.unknown_cost_turns == 1
    assert format_session_status(sum_u).contains("unpriced:1")

    fs_write_text(f"{dir}/untracked_content.txt", "version_one\n")?
    let (_, h1) = capture_worktree_rev(dir, true, 1)
    fs_write_text(f"{dir}/untracked_content.txt", "version_two\n")?
    let (_, h2) = capture_worktree_rev(dir, true, 1)
    assert h1 != h2
}

test "unknown metered model vendor/mystery-xl-99 deducts conservative budget until BudgetExhausted, repair propagates pricing_known, and legacy run enforces model pricing" with capture_io, fs, net, exec, env, fake_clock(82000), async, rand {
    let dir = f"/tmp/mage_e2e_workflow_unk_budget_{rand_u64()}"
    let _ = e2e_init_repo(dir, "app.txt", "hello\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<i64> = chan(1)
    let unk_route = ModelRoute(
        name: "mystery",
        protocol: "openai_chat",
        provider: "openrouter",
        model: "vendor/mystery-xl-99",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 256,
        timeout_ms: 15000
    )
    let coord = coordinator_new(25000, 30, 1, 1, 1)?
    let wd = watchdog_new(82000, 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "t_unk_budget", 82000)?
    let mut run_res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_unknown_loop_server(srv, ch)
        run_res = run_agent_worker_route("t_unk", "w1", unk_route, "k", dir, "", [], true, false, false, "", 1, "Read repeatedly", [], 10, 75, coord, wd, tr)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let reqs = recv(ch)
    let (rr, _) = run_res?
    assert reqs >= 1 and reqs < 10
    assert not rr.pricing_known
    assert rr.unknown_cost_turns == reqs
    assert rr.cost_micro_usd == reqs * 10500
    assert rr.status.contains("budget_exhausted") or rr.status.contains("BudgetExhausted")

    let rdir = f"/tmp/mage_e2e_workflow_repair_unk_{rand_u64()}"
    let _ = e2e_init_repo(rdir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_workflow_oracle_unk_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nif grep -q fixed val.txt; then\n  printf '%s\\n' '{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}'\nelse\n  printf '%s\\n' '{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}]}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv_r = http_listen("127.0.0.1:0")?
    defer http_close(srv_r)
    let pr = http_local_port(srv_r)?
    let ch_r: chan<i64> = chan(1)
    let rep_route = ModelRoute(
        name: "unk_rep",
        protocol: "openai_chat",
        provider: "openrouter",
        model: "vendor/mystery-xl-99",
        base_url: f"http://127.0.0.1:{pr}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv_r, "val.txt", "fixed\n", ch_r)
        rep_res = run_repair_core_with_routes(rdir, oracle_script, rep_route, rep_route, "k", 2, 1, 1, 1, 6, 1024, 500000, 10000, false, 60000, [], "true", "")
        let _ = http_get(f"http://127.0.0.1:{pr}/shutdown")
    }
    let _ = recv(ch_r)
    let rsum = rep_res?
    assert rsum.ok
    assert not rsum.pricing_known
    assert rsum.unknown_cost_turns >= 2
    assert rsum.total_cost_micro_usd > 0

    let srv_opus = http_listen("127.0.0.1:0")?
    defer http_close(srv_opus)
    let po = http_local_port(srv_opus)?
    let ch_o: chan<i64> = chan(1)
    let coord_o = coordinator_new(500000, 10, 1, 1, 1)?
    let wd_o = watchdog_new(82000, 1, [], 90000, 180000)
    let tr_o = trace_new_with_run_id("", "t_leg_opus", 82000)?
    let mut leg_res: Result<RunResult, str> = Err("uninit")
    scope {
        spawn mock_unknown_model_server(srv_opus, ch_o)
        leg_res = run_agent_worker_wd("leg", "w1", f"http://127.0.0.1:{po}/v1/chat/completions", "k", "claude-opus-4", dir, "", [], false, false, "hi", 4, 1024, 10000, false, coord_o, wd_o, tr_o)
    }
    let _ = recv(ch_o)
    let rr_opus = leg_res?
    assert rr_opus.status == "completed"
    assert rr_opus.cost_micro_usd == 6750
}

test "BillingMode.Unknown reserves >= fallback settlement and metered all-zero usage settles non-zero unpriced" with fs, net, exec, env, fake_clock(91000), async, rand {
    let unk_route = ModelRoute(
        name: "unk_cheap",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: "https://api.openai.com/v1/chat/completions",
        api_key_env: "",
        billing_mode: "unknown",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let (unk_hold, unk_known) = estimate_worst_case_route_micro_usd(unk_route, 1000, 1024)
    assert not unk_known
    let unk_settle = compute_turn_charge(BillingMode.Unknown, "openai", "gpt-4o-mini", 500, 1024, 0, 0)
    assert not unk_settle.pricing_known
    assert unk_hold >= unk_settle.cost_micro_usd

    let zero_metered = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-5", 0, 0, 0, 0)
    assert zero_metered.cost_micro_usd >= 1000
    assert not zero_metered.pricing_known
    let zero_unknown = compute_turn_charge(BillingMode.Unknown, "openai", "gpt-4o-mini", 0, 0, 0, 0)
    assert zero_unknown.cost_micro_usd >= 1000
    assert not zero_unknown.pricing_known
    let zero_sub = compute_turn_charge(BillingMode.Subscription, "anthropic", "claude-opus-4", 0, 0, 0, 0)
    assert zero_sub.cost_micro_usd == 0
    assert zero_sub.pricing_known
    let zero_local = compute_turn_charge(BillingMode.LocalFree, "local", "llama", 0, 0, 0, 0)
    assert zero_local.cost_micro_usd == 0
    assert zero_local.pricing_known

    let dir = f"/tmp/mage_e2e_workflow_p02_{rand_u64()}"
    let _ = e2e_init_repo(dir, "a.txt", "v1\n")?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<i64> = chan(1)
    let r = ModelRoute(
        name: "zero_u",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-5",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let plan = build_execution_plan("Answer briefly", [], 1, "direct", false)
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_zero_usage_server(srv, ch)
        res = execute_session_prompt_ex("Answer briefly", dir, empty_mage_config(), r, "k", discover_verify_plan(dir, ""), false, plan, 1, 3, 5000000, 75, "", [], mut jreg, true)
    }
    let _ = recv(ch)
    let (sum, rr, _) = res?
    assert sum.outcome == SessionOutcome.Completed
    assert rr.cost_micro_usd >= 1000
    assert not rr.pricing_known
    assert rr.unknown_cost_turns == 1
    assert sum.cost_micro_usd >= 1000
    assert not sum.pricing_known
    assert sum.unknown_cost_turns == 1
}

test "truncated and invalid-JSON unpriced reviewer errors preserve cost and pricing_known=false in summary" with fs, net, exec, env, fake_clock(92000), async, rand {
    let mut mode_idx: i64 = 0
    while mode_idx < 2 {
        let is_invalid_json = mode_idx == 1
        let dir = f"/tmp/mage_e2e_workflow_p11_{mode_idx}_{rand_u64()}"
        let _ = e2e_init_repo(dir, "base.txt", "v1\n")?
        let srv = http_listen("127.0.0.1:0")?
        defer http_close(srv)
        let port = http_local_port(srv)?
        let ch: chan<i64> = chan(1)
        let worker_r = ModelRoute(
            name: "wrk",
            protocol: "openai_chat",
            provider: "openai",
            model: "gpt-4o-mini",
            base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
            api_key_env: "",
            billing_mode: "api_metered",
            cli_bin: "",
            max_tokens: 1024,
            timeout_ms: 15000
        )
        let rev_r = ModelRoute(
            name: "rev_unpriced",
            protocol: "openai_chat",
            provider: "openai",
            model: "mystery-reviewer-v99",
            base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
            api_key_env: "",
            billing_mode: "api_metered",
            cli_bin: "",
            max_tokens: 1024,
            timeout_ms: 15000
        )
        let mut cfg = empty_mage_config()
        cfg.routes.set("wrk", worker_r)
        cfg.routes.set("rev_unpriced", rev_r)
        cfg.roles = RoleRoutes(default_route: "wrk", planner: "", worker: "wrk", reviewer: "rev_unpriced", fast: "", overrides: {})
        let plan = build_execution_plan("Create new.txt", [], 1, "direct", false)
        let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
        let mut res: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
        scope {
            spawn mock_workflow_review_error_server(srv, is_invalid_json, ch)
            res = execute_session_prompt_ex("Create new.txt", dir, cfg, worker_r, "k", discover_verify_plan(dir, ""), false, plan, 1, 5, 5000000, 75, "", [], mut jreg, true)
            let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
        }
        let hits = recv(ch)
        let (sum, rr, _) = res?
        assert hits == 3
        assert sum.outcome == SessionOutcome.Failed
        if is_invalid_json {
            assert sum.summary.contains("peer_review_invalid_json")
        } else {
            assert sum.summary.contains("peer_review_truncated")
        }
        assert rr.pricing_known
        assert sum.cost_micro_usd > rr.cost_micro_usd
        assert not sum.pricing_known
        assert sum.unknown_cost_turns == 1
        assert sum.turns_used == rr.turns + 1
        mode_idx += 1
    }
}

test "team mode includes reviewer turns_charged in worker report turns" with capture_io, fs, net, exec, env, fake_clock(99100), async, rand {
    let dir = f"/tmp/mage_e2e_workflow_team_rev_turns_{rand_u64()}"
    let _ = e2e_init_repo(dir, "f.txt", "orig\n")?
    let base_br = e2e_git_ok(dir, ["rev-parse", "--abbrev-ref", "HEAD"])?
    let recipe_path = f"/tmp/mage_e2e_workflow_recipe_{rand_u64()}.json"
    let recipe_json = f"{{\"repo_dir\":\"{dir}\",\"base_branch\":\"{base_br}\",\"max_workers\":1,\"max_provider_inflight\":1,\"max_build_permits\":1,\"max_turns\":6,\"budget_micro_usd\":500000,\"verify_cmd\":\"true\",\"peer_review\":true,\"tasks\":[{{\"id\":\"t_rev\",\"owned_files\":[\"f.txt\"],\"prompt\":\"Update f.txt\"}}]}}"
    fs_write_text(recipe_path, recipe_json)?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)
    let mut team_rc: Result<i64, str> = Err("uninit")
    scope {
        spawn mock_workflow_team_review_turns_server(srv, ch)
        team_rc = cmd_team([
            "team",
            "--recipe", recipe_path,
            "--api-url", url,
            "--api-key", "k",
            "--model", "gpt-4o-mini",
            "--workers", "1",
            "--max-provider", "1",
            "--max-builds", "1",
            "--budget-micro-usd", "500000",
            "--peer-review"
        ])
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let reqs = recv(ch)
    let rc = team_rc?
    assert rc == 0
    assert reqs == 3
    let out = captured_output()
    assert out.contains("\"turns\":3")
}

priv fn mixed_waiter_b(coord: Mutex<Coordinator>, ready: chan<i64>, done: chan<str>) needs { clock, async } {
    send(ready, 1)
    match coord_acquire_provider_turn_ex(coord, 600, 500) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, "ok")
        }
        Err(e) => send(done, e)
    }
}

priv fn mixed_waiter_c(coord: Mutex<Coordinator>, ready: chan<i64>, done: chan<(str, i64)>) needs { clock, async } {
    send(ready, 2)
    let t0 = now_ms()
    match coord_acquire_provider_turn_ex(coord, 100, 500) {
        Ok(tup) {
            let (lease, _, _) = tup
            let dt = now_ms() - t0
            let _ = coord_refund_provider_turn(coord, move lease)
            send(done, ("ok", dt))
        }
        Err(e) => send(done, (e, now_ms() - t0))
    }
}

test "terminal budget rejection relays wakeup to queued smaller-hold permit waiter" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 1, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_ex(coord, 600, 100)?
    let ready: chan<i64> = chan(4)
    let done_b: chan<str> = chan(1)
    let done_c: chan<(str, i64)> = chan(1)
    scope {
        spawn mixed_waiter_b(coord, ready, done_b)
        let _ = recv(ready)
        sleep_ms(10)
        spawn mixed_waiter_c(coord, ready, done_c)
        let _ = recv(ready)
        sleep_ms(10)
        let _ = coord_settle_provider_turn(coord, move lease_a, 500, false)?
    }
    let rb = recv(done_b)
    let (rc, c_dt) = recv(done_c)
    assert rb == "budget_exhausted"
    assert rc == "ok"
    assert c_dt < 100
}

priv fn big_hold_budget_waiter(coord: Mutex<Coordinator>, ready: chan<i64>, out: chan<str>) needs { clock, async } {
    send(ready, 1)
    match coord_acquire_provider_turn_ex(coord, 700, 400) {
        Ok(tup) {
            let (lease, _, _) = tup
            let _ = coord_refund_provider_turn(coord, move lease)
            send(out, "ok")
        }
        Err(e) => send(out, e)
    }
}

priv fn small_hold_permit_waiter(coord: Mutex<Coordinator>, ready: chan<i64>, out: chan<(str, i64)>) needs { clock, async } {
    send(ready, 2)
    let t0 = now_ms()
    match coord_acquire_provider_turn_for_mode(coord, BillingMode.Subscription, 50, 5000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let dt = now_ms() - t0
            let _ = coord_settle_provider_turn(coord, move lease, 0, false)
            send(out, ("ok", dt))
        }
        Err(e) => send(out, (e, now_ms() - t0))
    }
}

test "released permit wakes permit waiters while budget queue stays stalled" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 1, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_ex(coord, 600, 100)?
    let ready: chan<i64> = chan(4)
    let out_b: chan<str> = chan(1)
    let out_p: chan<(str, i64)> = chan(1)
    scope {
        spawn big_hold_budget_waiter(coord, ready, out_b)
        let _ = recv(ready)
        while coord_provider_waiters_count(coord) < 1 {
            sleep_ms(1)
        }
        spawn small_hold_permit_waiter(coord, ready, out_p)
        let _ = recv(ready)
        while coord_provider_waiters_count(coord) < 2 {
            sleep_ms(1)
        }
        let _ = coord_refund_provider_turn(coord, move lease_a)
    }
    let (pres, pdt) = recv(out_p)
    assert pres == "ok"
    assert pdt < 200
    assert recv(out_b) == "ok"
}

priv fn mixed_budget_provider_worker(coord: Mutex<Coordinator>, hold: i64, done: chan<bool>) needs { clock, async } {
    match coord_acquire_provider_turn_ex(coord, hold, 5000) {
        Ok(tup) {
            let (lease, _, _) = tup
            let settled = coord_settle_provider_turn(coord, move lease, hold, false)
            send(done, settled.is_ok())
        }
        Err(_) => send(done, false)
    }
}

test "mixed budget waiter relays the single provider wake to all smaller holds" with fake_clock(1000), async {
    let small_count = 20
    let coord = coordinator_new(130, 100, 100, 2, 1)?
    let (held, _, _) = coord_acquire_provider_turn_ex(coord, 60, 100)?
    let (released, _, _) = match coord_acquire_provider_turn_ex(coord, 10, 100) {
        Ok(tup) => tup
        Err(_) {
            let _ = coord_refund_provider_turn(coord, move held)
            assert false
            return
        }
    }
    let large_done: chan<bool> = chan(1)
    let small_done: chan<bool> = chan(small_count)
    let poll: chan<bool> = chan(1)
    scope {
        spawn mixed_budget_provider_worker(coord, 60, large_done)
        let large_queue_deadline = clock_us() + 200000
        while coord_provider_waiters_count(coord) < 1 and clock_us() < large_queue_deadline {
            let _ = recv_timeout(poll, 1)
        }
        assert coord_provider_waiters_count(coord) == 1
        for i in range(small_count) {
            spawn mixed_budget_provider_worker(coord, 1, small_done)
        }
        let small_queue_deadline = clock_us() + 200000
        while coord_provider_waiters_count(coord) < small_count + 1 and clock_us() < small_queue_deadline {
            let _ = recv_timeout(poll, 1)
        }
        assert coord_provider_waiters_count(coord) == small_count + 1
        assert coord_budget_waiters_count(coord) == 0
        let available = coord_settle_provider_turn(coord, move released, 40, false)
        match available {
            Ok(units) { assert units == 30 }
            Err(_) { assert false }
        }
        for i in range(small_count) {
            assert recv(small_done)
        }
        let snap = coord_snapshot(coord)
        assert snap.provider_inflight == 1
        assert snap.spent_units == 60
        assert snap.reserved_units == 60
        let repark_deadline = clock_us() + 200000
        while coord_budget_waiters_count(coord) == 0 and clock_us() < repark_deadline {
            let _ = recv_timeout(poll, 1)
        }
        assert coord_budget_waiters_count(coord) == 1
        assert coord_provider_waiters_count(coord) == 1
        let _ = coord_refund_provider_turn(coord, move held)?
    }
    assert recv(large_done)
    assert coord_provider_waiters_count(coord) == 0
}

test "failed lease settle restores the reserved budget instead of leaking it" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 4, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_ex(coord, 400, 100)?
    let snap_full = coord_snapshot(coord)
    assert snap_full.reserved_units == 400
    match coord_settle_provider_turn_ex(coord, move lease_a, 0, false) {
        Ok(_) {}
        Err(e) {
            assert false
        }
    }
    let snap_mid = coord_snapshot(coord)
    assert snap_mid.reserved_units == 0
    assert snap_mid.provider_inflight == 0
    let (lease_c, _, _) = coord_acquire_provider_turn_ex(coord, 400, 100)?
    match coord_settle_provider_turn_ex(coord, move lease_c, 400, false) {
        Ok(_) {}
        Err(e) {
            assert false
        }
    }
    let snap = coord_snapshot(coord)
    assert snap.reserved_units == 0
    assert snap.provider_inflight == 0
    assert snap.spent_units == 400
    assert snap.remaining_units == 600
}

test "forfeit accounting is not double counted when the lease cannot be forfeited" with fake_clock(1000), async {
    let coord = coordinator_new(1000, 10, 4, 4, 1)?
    let (lease_a, _, _) = coord_acquire_provider_turn_ex(coord, 500, 100)?
    let snap_before = coord_snapshot(coord)
    assert snap_before.reserved_units == 500
    match coord_forfeit_provider_retry_ex(coord, move lease_a) {
        Ok(_) {}
        Err(e) {
            assert false
        }
    }
    let snap = coord_snapshot(coord)
    assert snap.reserved_units == 0
    assert snap.provider_inflight == 0
    assert snap.total_forfeited_units == 500
    assert snap.total_ambiguous_forfeits == 1
}

priv fn mock_supervisor_stop_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut saw_checkin = false
    let mut req_no: i64 = 1
    while req_no <= 30 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if body.contains("Periodic supervisor check-in at turn 20") {
            saw_checkin = true
            let sup_resp = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"{\"action\":\"stop\",\"guidance\":\"wrap up now\"}"}}],"usage":{"prompt_tokens":80,"completion_tokens":20}}"#
            let _ = http_respond(conn, 200, "application/json", sup_resp)
            break
        }
        let r_rd = f"{{\"choices\":[{{\"finish_reason\":\"tool_calls\",\"message\":{{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{{\"id\":\"c_{req_no}\",\"type\":\"function\",\"function\":{{\"name\":\"read\",\"arguments\":\"{{\\\"path\\\":\\\"note.txt\\\"}}\"}}}}]}}}}],\"usage\":{{\"prompt_tokens\":100,\"completion_tokens\":20}}}}"
        let _ = http_respond(conn, 200, "application/json", r_rd)
        req_no += 1
    }
    send(report_ch, f"checkin={saw_checkin}")
}

test "supervisor checkin charges coordinator budget and increments cost and turns" with fs, net, exec, env, fake_clock(90000), async, rand {
    let dir = f"/tmp/mage_workflow_supcost_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "sup-cost",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_supcost", 90000)?
    let coord = coordinator_new(500000000, 0, 1, 1, 1)?
    let wd = watchdog_new(90000, 1, [], 90000, 180000)
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_supervisor_stop_server(srv, ch)
        res = run_agent_worker_route_with_jobs(
            "t_supcost",
            "w1",
            route,
            false,
            route,
            "k",
            dir,
            "",
            [],
            true,
            false,
            false,
            "",
            1,
            "Read note.txt repeatedly.",
            [],
            0,
            75,
            coord,
            wd,
            trace_handle,
            mut job_reg,
            true
        )
        match res {
            Ok(tup) {
                if tup.0.turns < 20 {
                    let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
                }
            }
            Err(_) {
                let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
            }
        }
    }
    let rep = recv(ch)
    let (rr, _) = res?
    assert rr.status == "supervisor_stopped"
    assert rr.turns == 20
    assert rep == "checkin=true"
    assert rr.cost_micro_usd > 0
    assert rr.unknown_cost_turns == 0
    let snap = coord_snapshot(coord)
    assert snap.turns_used == 21
    assert snap.remaining_units < snap.cap_units
    let tr = fs_read_text(trace_path)?
    assert tr.contains("supervisor_checkin")
    assert tr.contains("action=stop")
}

test "supervisor checkin stops cleanly when coordinator turn budget is exhausted" with fs, net, exec, env, fake_clock(95000), async, rand {
    let dir = f"/tmp/mage_workflow_supdeny_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "sup-deny",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_handle = trace_new_with_run_id(f"{dir}/.mage/trace.jsonl", "run_supdeny", 95000)?
    let coord = coordinator_new(500000000, 20, 1, 1, 1)?
    let wd = watchdog_new(95000, 1, [], 90000, 180000)
    let mut job_reg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_supervisor_stop_server(srv, ch)
        res = run_agent_worker_route_with_jobs(
            "t_supdeny",
            "w1",
            route,
            false,
            route,
            "k",
            dir,
            "",
            [],
            true,
            false,
            false,
            "",
            1,
            "Read note.txt repeatedly.",
            [],
            0,
            75,
            coord,
            wd,
            trace_handle,
            mut job_reg,
            true
        )
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let (rr, _) = res?
    assert rr.status == "max_turns_reached"
    assert rr.turns == 20
    let _ = rep
    let snap = coord_snapshot(coord)
    assert snap.turns_used == 20
}

test "extension tool schemas and tool call payloads increase preflight budget reservation" with fs, exec, env, net, fake_clock(96000), rand {
    let dir = f"/tmp/mage_workflow_schema_{rand_u64()}"
    fs_mkdir_all(f"{dir}/.mage/tools")?

    let sb = StrBuf.new(65536)
    let mut i: i64 = 0
    while i < 400 {
        sb.push(f"\"field_{i}\":{{\"type\":\"string\",\"description\":\"field number {i} for the big mcp tool schema\"}},")
        i += 1
    }
    let big_schema = f"{{\"type\":\"object\",\"properties\":{{{sb.to_str()}\"last\":{{\"type\":\"string\"}}}}}}"
    assert big_schema.len() > 20000

    fs_write_text(
        f"{dir}/.mage/tools/01_big.json",
        f"{{\"name\":\"big_mcp_tool\",\"description\":\"Big MCP style plugin tool with a very large schema\",\"command\":\"/bin/echo\",\"args\":[],\"schema\":{big_schema},\"timeout_ms\":1000,\"allow_mutation\":false}}"
    )?

    let (plug_reg, mcp_servers) = load_workspace_extensions(dir)
    assert plug_reg.tools.len() == 1
    let no_srv: [McpServerConfig] = []
    let ext_tools = route_tools_with_extensions(false, plug_reg, no_srv)
    let base_tools = canonical_tool_specs()
    assert ext_tools.len() == base_tools.len() + 1

    let base_chars = canonical_tools_schema_chars(base_tools)
    let ext_chars = canonical_tools_schema_chars(ext_tools)
    assert ext_chars > base_chars + 20000

    let msgs = [CanonicalMessage(role: "user", content: "do the work", tool_call_id: "", tool_calls: [], continuation: [])]
    let sys_len = canonical_system_prompt().len()
    let payload = canonical_messages_payload_chars(msgs)
    let route = ModelRoute(
        name: "schema-route",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: "https://api.openai.com/v1/chat/completions",
        api_key_env: "OPENAI_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 30000
    )
    let (base_hold, _) = estimate_worst_case_route_micro_usd(route, sys_len + base_chars + payload, 16384)
    let (ext_hold, _) = estimate_worst_case_route_micro_usd(route, sys_len + ext_chars + payload, 16384)
    assert base_hold > 0
    assert ext_hold > base_hold

    let small_call = [CanonicalMessage(
        role: "assistant",
        content: "",
        tool_call_id: "",
        tool_calls: [ToolCall(id: "c1", name: "write", input_json: "{}")],
        continuation: []
    )]
    let big_args_sb = StrBuf.new(8192)
    let mut j: i64 = 0
    while j < 200 {
        big_args_sb.push("0123456789")
        j += 1
    }
    let big_call = [CanonicalMessage(
        role: "assistant",
        content: "",
        tool_call_id: "",
        tool_calls: [ToolCall(id: "c1", name: "write", input_json: f"{{\"content\":\"{big_args_sb.to_str()}\"}}")],
        continuation: []
    )]
    let small_payload = canonical_messages_payload_chars(small_call)
    let big_payload = canonical_messages_payload_chars(big_call)
    assert big_payload > small_payload + 1500
    let (call_hold_small, _) = estimate_worst_case_route_micro_usd(route, sys_len + base_chars + small_payload, 16384)
    let (call_hold_big, _) = estimate_worst_case_route_micro_usd(route, sys_len + base_chars + big_payload, 16384)
    assert call_hold_big > call_hold_small
    let _ = mcp_servers
}

test "preflight ctx_chars is byte exact against the serialized adapter payload including tool result ids and json escaping" {
    let route = ModelRoute(
        name: "preflight-route",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: "https://api.openai.com/v1/chat/completions",
        api_key_env: "OPENAI_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 4096,
        timeout_ms: 30000
    )
    let tools = canonical_tool_specs()
    let sys = canonical_system_prompt()

    let short_id = "c1"
    let long_id = "call_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
    let short_msgs = [
        CanonicalMessage(role: "user", content: "read note.txt", tool_call_id: "", tool_calls: [], continuation: []),
        CanonicalMessage(role: "assistant", content: "", tool_call_id: "", tool_calls: [ToolCall(id: short_id, name: "read", input_json: "{\"path\":\"note.txt\"}")], continuation: []),
        CanonicalMessage(role: "tool", content: "ok", tool_call_id: short_id, tool_calls: [], continuation: [])
    ]
    let long_msgs = [
        CanonicalMessage(role: "user", content: "read note.txt", tool_call_id: "", tool_calls: [], continuation: []),
        CanonicalMessage(role: "assistant", content: "", tool_call_id: "", tool_calls: [ToolCall(id: long_id, name: "read", input_json: "{\"path\":\"note.txt\"}")], continuation: []),
        CanonicalMessage(role: "tool", content: "ok", tool_call_id: long_id, tool_calls: [], continuation: [])
    ]
    let req_short = TurnRequest(
        system_prompt: sys,
        messages: short_msgs,
        tools: tools,
        max_tokens: 4096,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let req_long = TurnRequest(
        system_prompt: sys,
        messages: long_msgs,
        tools: tools,
        max_tokens: 4096,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let p_short = build_adapter_request_body(route, req_short)?
    let p_long = build_adapter_request_body(route, req_long)?
    assert json_valid(p_short)
    assert json_valid(p_long)
    let ctx_short = preflight_ctx_chars(route, Ok(p_short), req_short)
    let ctx_long = preflight_ctx_chars(route, Ok(p_long), req_long)
    assert ctx_short == p_short.len()
    assert ctx_long == p_long.len()
    assert ctx_long > ctx_short
    assert p_long.contains(long_id)
    let short_approx = sys.len() + canonical_tools_schema_chars(tools) + canonical_messages_payload_chars(short_msgs)
    assert ctx_short > short_approx

    let quote_sb = StrBuf.new(2048)
    let mut qi: i64 = 0
    while qi < 500 {
        quote_sb.push("\"")
        qi += 1
    }
    let esc_msgs = [CanonicalMessage(role: "user", content: f"x{quote_sb.to_str()}y", tool_call_id: "", tool_calls: [], continuation: [])]
    let req_esc = TurnRequest(
        system_prompt: sys,
        messages: esc_msgs,
        tools: tools,
        max_tokens: 4096,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: "."
    )
    let p_esc = build_adapter_request_body(route, req_esc)?
    assert json_valid(p_esc)
    let ctx_esc = preflight_ctx_chars(route, Ok(p_esc), req_esc)
    assert ctx_esc == p_esc.len()
    let esc_approx = sys.len() + canonical_tools_schema_chars(tools) + canonical_messages_payload_chars(esc_msgs)
    assert ctx_esc > esc_approx + 400

    let fallback_ctx = preflight_ctx_chars(route, Err("serialize_failed"), req_short)
    let raw_chars = sys.len() + canonical_tools_raw_chars(tools) + canonical_messages_raw_chars(short_msgs)
    assert fallback_ctx == 2 * raw_chars + 1024
    assert fallback_ctx > raw_chars
}

priv fn mock_soft_timeout_check_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut calls: i64 = 0
    while calls < 5 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if body.contains("Soft-timeout health check") {
            calls += 1
            let resp = r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"{\"decision\":\"WRAP_UP\",\"reason\":\"budget check\",\"extend_s\":60}"}}],"usage":{"prompt_tokens":120,"completion_tokens":40}}"#
            let _ = http_respond(conn, 200, "application/json", resp)
        } else {
            let _ = http_respond(conn, 400, "application/json", "{\"error\":\"unexpected_request\"}")
        }
    }
    send(report_ch, f"calls={calls}")
}

test "soft-timeout supervisor charges coordinator budget and emits llm_turn trace" with fs, net, exec, env, fake_clock(96000), async, rand {
    let dir = f"/tmp/mage_workflow_softchk_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "soft-chk",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_softchk", 96000)?
    let bmode = parse_billing_mode("api_metered")
    let check_prompt = f"Soft-timeout health check at elapsed_s=5, turns=3/0, mutations=1, cost_micro_usd=0, active_jobs=0. Decide whether the worker is making productive progress or stuck. Reply ONLY with JSON: {{\"decision\":\"CONTINUE\"|\"WRAP_UP\"|\"ABORT_STUCK\",\"reason\":\"short reason\",\"extend_s\":120}}."
    let chk_req = TurnRequest(
        system_prompt: "You are a concise supervisor deciding whether a running coding session should CONTINUE, WRAP_UP, or ABORT_STUCK. Output strict JSON only.",
        messages: [CanonicalMessage(role: "user", content: check_prompt, tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 256,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: dir
    )

    let coord = coordinator_new(500000000, 0, 1, 1, 1)?
    let coord2 = coordinator_new(500000000, 3, 1, 1, 1)?
    let mut exhausted: i64 = 0
    while exhausted < 3 {
        match coord_acquire_provider_turn_for_mode(coord2, bmode, 1, 1000) {
            Ok(tup) {
                let (l2, _, _) = tup
                match coord_settle_provider_turn_ex(coord2, move l2, 0, false) {
                    Ok(_) {
                        exhausted += 1
                    }
                    Err(_) {
                        exhausted += 3
                    }
                }
            }
            Err(_) {
                exhausted += 3
            }
        }
    }
    let mut res: Result<SoftTimeoutCheckOutcome, str> = Err("uninit")
    let mut res_denied: Result<SoftTimeoutCheckOutcome, str> = Err("uninit")
    scope {
        spawn mock_soft_timeout_check_server(srv, ch)
        res = perform_soft_timeout_supervisor_check(coord, bmode, route, "k", chk_req, 0, 5000, trace_handle, "t_soft", "w1", 3)
        res_denied = perform_soft_timeout_supervisor_check(coord2, bmode, route, "k", chk_req, 0, 5000, trace_handle, "t_soft_deny", "w2", 3)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let oc = res?
    assert rep == "calls=1"
    assert oc.ok
    assert oc.decision == "WRAP_UP"
    assert oc.reason == "budget check"
    assert oc.extend_s == 60
    assert oc.input_tokens == 120
    assert oc.output_tokens == 40
    assert oc.pricing_known
    assert oc.cost_micro_usd > 0
    assert oc.ctx_chars > 0
    let snap = coord_snapshot(coord)
    assert snap.turns_used == 1
    assert snap.remaining_units < snap.cap_units

    let denied = res_denied.is_err()
    assert denied
    match res_denied {
        Ok(_) {
            assert false
        }
        Err(reason) {
            assert reason == "max_turns_reached"
        }
    }
    let snap2 = coord_snapshot(coord2)
    assert snap2.turns_used == 3
    assert snap2.remaining_units == snap2.cap_units

    let tr = fs_read_text(trace_path)?
    assert tr.contains("\"event\":\"llm_turn\"")
    assert tr.contains("soft_timeout_check")
    assert tr.contains("\"outcome\":\"ok\"")
    assert tr.contains("soft_timeout_check_denied")
}

priv fn mock_429_any_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut calls: i64 = 0
    while calls < 5 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"ok\":true}")
            break
        }
        let body = http_req_body(conn)
        if body.len() > 0 {
            calls += 1
        }
        let _ = http_respond(conn, 429, "application/json", "{\"error\":{\"message\":\"rate limited\"}}")
    }
    send(report_ch, f"calls={calls}")
}

test "soft-timeout supervisor refunds lease on confirmed pre-gen 429 and refuses to send after hard deadline expiry" with fs, net, exec, env, fake_clock(120000), async, rand {
    let dir = f"/tmp/mage_workflow_g1_soft_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let route = ModelRoute(
        name: "g1-soft",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4.1",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_g1_soft", 120000)?
    let bmode = parse_billing_mode("api_metered")
    let check_prompt = "Soft-timeout health check at elapsed_s=5, turns=1/0, mutations=1, cost_micro_usd=0, active_jobs=0. Decide."
    let chk_req = TurnRequest(
        system_prompt: "You are a concise supervisor deciding whether a running coding session should CONTINUE or WRAP_UP.",
        messages: [CanonicalMessage(role: "user", content: check_prompt, tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 256,
        timeout_ms: 30000,
        stream: false,
        provider_ignore: [],
        workdir: dir
    )

    let coord = coordinator_new(500000000, 10, 1, 1, 1)?
    let mut res_429: Result<SoftTimeoutCheckOutcome, str> = Err("uninit")
    scope {
        spawn mock_429_any_server(srv, ch)
        res_429 = perform_soft_timeout_supervisor_check(coord, bmode, route, "k", chk_req, 0, 5000, trace_handle, "t_g1_429", "w1", 1)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    assert rep == "calls=1"
    let oc = res_429?
    assert not oc.ok
    assert oc.cost_micro_usd == 0
    assert oc.forfeited_micro_usd == 0
    let snap = coord_snapshot(coord)
    assert snap.spent_units == 0
    assert snap.total_forfeited_units == 0
    assert snap.total_refunds == 1
    assert snap.reserved_units == 0
    assert snap.provider_inflight == 0
    assert snap.turns_used == 0

    let coord_zero = coordinator_new(500000000, 10, 1, 1, 1)?
    let mut res_zero: Result<SoftTimeoutCheckOutcome, str> = Err("uninit")
    res_zero = perform_soft_timeout_supervisor_check(coord_zero, bmode, route, "k", chk_req, 500, 500, trace_handle, "t_g1_zero", "w3", 1)
    assert res_zero.is_err()
    match res_zero {
        Ok(_) {
            assert false
        }
        Err(reason) {
            assert reason == "hard_timeout"
        }
    }
    let snap_zero = coord_snapshot(coord_zero)
    assert snap_zero.turns_used == 0
    assert snap_zero.reserved_units == 0
    assert snap_zero.provider_inflight == 0

    let tr = fs_read_text(trace_path)?
    assert tr.contains("\"event\":\"llm_turn\"")
    assert tr.contains("\"outcome\":\"error\"")
    assert not tr.contains("soft_timeout_check_denied")
}

test "reserved preflight payload is byte identical to the transmitted wire bytes for streaming openai and anthropic" with fs, net, exec, env, fake_clock(130000), async, rand {
    let dir = f"/tmp/mage_workflow_g4_wire_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/note.txt", "initial\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let trace_path = f"{dir}/.mage/trace.jsonl"
    let trace_handle = trace_new_with_run_id(trace_path, "run_g4_wire", 130000)?
    let tools = canonical_tool_specs()
    let sys = canonical_system_prompt()
    let msgs = [CanonicalMessage(role: "user", content: "read note.txt please", tool_call_id: "", tool_calls: [], continuation: [])]
    let ignore = ["slowprov", "deadprov"]

    let or_route = ModelRoute(
        name: "g4-openrouter",
        protocol: "openrouter",
        provider: "openrouter",
        model: "deepseek/deepseek-v3.2",
        base_url: f"http://127.0.0.1:{port}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 512,
        timeout_ms: 15000
    )
    let ant_route = ModelRoute(
        name: "g4-anthropic",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-sonnet-4-5",
        base_url: f"http://127.0.0.1:{port}/v1/messages",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 512,
        timeout_ms: 15000
    )
    let or_req = TurnRequest(
        system_prompt: sys,
        messages: msgs,
        tools: tools,
        max_tokens: 512,
        timeout_ms: 15000,
        stream: true,
        provider_ignore: ignore,
        workdir: dir
    )
    let or_nonstream_req = TurnRequest(
        system_prompt: sys,
        messages: msgs,
        tools: tools,
        max_tokens: 512,
        timeout_ms: 15000,
        stream: false,
        provider_ignore: [],
        workdir: dir
    )
    let or_payload = build_adapter_request_body(or_route, or_req)?
    let or_old_preflight = build_adapter_request_body(or_route, or_nonstream_req)?
    assert json_valid(or_payload)
    assert or_payload.contains("\"stream\":true")
    assert or_payload.contains("slowprov")
    assert or_payload.len() > or_old_preflight.len() + 54
    let or_ctx = preflight_ctx_chars(or_route, Ok(or_payload), or_req)
    assert or_ctx == or_payload.len()

    let ant_req = TurnRequest(
        system_prompt: sys,
        messages: msgs,
        tools: tools,
        max_tokens: 512,
        timeout_ms: 15000,
        stream: true,
        provider_ignore: ignore,
        workdir: dir
    )
    let ant_nonstream_req = TurnRequest(
        system_prompt: sys,
        messages: msgs,
        tools: tools,
        max_tokens: 512,
        timeout_ms: 15000,
        stream: false,
        provider_ignore: [],
        workdir: dir
    )
    let ant_payload = build_adapter_request_body(ant_route, ant_req)?
    let ant_old_preflight = build_adapter_request_body(ant_route, ant_nonstream_req)?
    assert json_valid(ant_payload)
    assert ant_payload.contains("\"stream\":true")
    assert ant_payload.len() == ant_old_preflight.len() + 14
    let ant_ctx = preflight_ctx_chars(ant_route, Ok(ant_payload), ant_req)
    assert ant_ctx == ant_payload.len()

    let mut r_or: Result<TurnResult, ProviderError> = Err(ProviderError(
        kind: "uninit",
        http_status: 0,
        retry_after_ms: 0,
        confirmed_pre_gen: false,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        provider_name: "",
        message: "uninit"
    ))
    let mut r_ant: Result<TurnResult, ProviderError> = Err(ProviderError(
        kind: "uninit",
        http_status: 0,
        retry_after_ms: 0,
        confirmed_pre_gen: false,
        request_bytes: 0,
        start_ms: 0,
        end_ms: 0,
        provider_name: "",
        message: "uninit"
    ))
    scope {
        spawn mock_429_any_server(srv, ch)
        r_or = complete_route_with_payload(or_route, "k", or_req, or_payload)
        r_ant = complete_route_with_payload(ant_route, "k", ant_req, ant_payload)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    assert rep == "calls=2"
    match r_or {
        Ok(_) {
            assert false
        }
        Err(pe) {
            assert pe.http_status == 429
            assert pe.confirmed_pre_gen
            assert pe.request_bytes == or_payload.len()
            assert pe.message != "uninit"
        }
    }
    match r_ant {
        Ok(_) {
            assert false
        }
        Err(pe) {
            assert pe.http_status == 429
            assert pe.confirmed_pre_gen
            assert pe.request_bytes == ant_payload.len()
            assert pe.message != "uninit"
        }
    }
    let _ = trace_handle
}

priv fn denied(coord: Mutex<Coordinator>, amount: i64) -> bool needs { async, clock } {
    match coord_acquire_provider_turn_ex(coord, amount, 100) {
        Ok(t) {
            let (lease, _, _) = t
            let _ = coord_refund_provider_turn(coord, move lease)
            return false
        }
        Err(e) => return e.contains("budget") or e.contains("max_turns")
    }
}

test "settlement order changes neither the final bill nor the spendable cap" with async, fake_clock(536010) {
    for first in [true, false] {
        let coord = coordinator_new(1000, 8, 2, 2, 1)?
        let (a, _) = coord_acquire_provider_turn(coord, 500)?
        match coord_acquire_provider_turn(coord, 500) {
            Err(_) {
                let _ = coord_refund_provider_turn(coord, move a)
                assert false
            }
            Ok(pair) {
                let (b, _) = pair
                let start = coord_snapshot(coord)
                assert start.reserved_units == 1000 and start.provider_inflight == 2
                let one = if first { 800 } else { 100 }
                let two = if first { 100 } else { 800 }
                let result_a = coord_settle_provider_turn(coord, move a, one, false)
                let middle = coord_snapshot(coord)
                assert middle.reserved_units == 500 and middle.total_spent_units == one
                assert middle.provider_inflight == 1
                let result_b = coord_settle_provider_turn(coord, move b, two, false)
                assert result_a.is_ok() and result_b.is_ok()
            }
        }
        let done = coord_snapshot(coord)
        assert done.total_spent_units == 900
        assert done.overrun_units == 0 and done.remaining_units == 100
        assert done.reserved_units == 0 and done.provider_inflight == 0
        assert denied(coord, 101)
        let (last, _) = coord_acquire_provider_turn(coord, 100)?
        let _ = coord_settle_provider_turn(coord, move last, 100, false)?
        assert denied(coord, 1)
    }
}

test "an outstanding reservation cannot mask a true overrun or leave phantom funds" with async, fake_clock(536011) {
    let coord = coordinator_new(1000, 8, 2, 2, 1)?
    let (a, _) = coord_acquire_provider_turn(coord, 600)?
    match coord_acquire_provider_turn(coord, 400) {
        Err(_) {
            let _ = coord_refund_provider_turn(coord, move a)
            assert false
        }
        Ok(pair) {
            let (b, _) = pair
            let result_a = coord_settle_provider_turn(coord, move a, 1100, false)
            let result_b = coord_settle_provider_turn(coord, move b, 150, false)
            assert result_a.is_ok() and result_b.is_ok()
        }
    }
    let snap = coord_snapshot(coord)
    assert snap.spent_units == 1000 and snap.overrun_units == 250
    assert snap.total_spent_units == 1250 and snap.remaining_units == 0
    assert snap.provider_inflight == 0 and snap.reserved_units == 0
    assert denied(coord, 1)
}

test "a pre generation refund releases a sibling reservation without erasing actual charges" with async, fake_clock(536012) {
    let coord = coordinator_new(1000, 3, 2, 2, 1)?
    let (a, _) = coord_acquire_provider_turn(coord, 600)?
    match coord_acquire_provider_turn(coord, 400) {
        Err(_) {
            let _ = coord_refund_provider_turn(coord, move a)
            assert false
        }
        Ok(pair) {
            let (b, _) = pair
            let result_a = coord_settle_provider_turn(coord, move a, 800, false)
            let result_b = coord_refund_provider_turn(coord, move b)
            assert result_a.is_ok() and result_b.is_ok()
        }
    }
    let snap = coord_snapshot(coord)
    assert snap.total_spent_units == 800 and snap.remaining_units == 200
    assert snap.overrun_units == 0 and snap.total_refunds == 1
    assert snap.turns_used == 1 and snap.provider_inflight == 0 and snap.reserved_units == 0
    let (c, _) = coord_acquire_provider_turn(coord, 200)?
    let _ = coord_settle_provider_turn(coord, move c, 200, false)?
    assert denied(coord, 1)
}

test "ambiguous send plus charged retry plus pre send cancellation conserves all units" with async, fake_clock(536013) {
    let coord = coordinator_new(1000, 2, 1, 1, 1)?
    let (a, _) = coord_acquire_provider_turn(coord, 250)?
    let _ = coord_forfeit_provider_retry_ex(coord, move a)?
    let (b, _) = coord_acquire_provider_turn(coord, 300)?
    let _ = coord_refund_provider_turn(coord, move b)?
    let (c, _) = coord_acquire_provider_turn(coord, 300)?
    let _ = coord_settle_provider_turn(coord, move c, 120, false)?
    let (d, _) = coord_acquire_provider_turn(coord, 200)?
    let _ = coord_settle_provider_turn(coord, move d, 0, true)?
    let s = coord_snapshot(coord)
    assert s.total_spent_units == 570 and s.remaining_units == 430
    assert s.total_ambiguous_forfeits == 2 and s.total_forfeited_units == 450
    assert s.total_refunds == 1 and s.turns_used == 2
    assert s.reserved_units == 0 and s.provider_inflight == 0 and denied(coord, 1)
}

test "poisoned promotion stops new admission and preserves the first recovery reason" with async, fake_clock(536014) {
    let coord = coordinator_new(1000, 3, 2, 2, 1)?
    let _ = coord_acquire_refinery_bounded(coord, 100)?
    coord_mark_refinery_poisoned(coord, "uncertain checkout")
    coord_mark_refinery_poisoned(coord, "later failure")
    coord_release_refinery(coord, false)
    let snap = coord_snapshot(coord)
    assert snap.refinery_poisoned and snap.poison_reason == "uncertain checkout"
    assert snap.total_merges_failed == 1 and snap.total_merges_ok == 0
    assert coord_acquire_refinery_bounded(coord, 100).is_err()
}

test "missing usage never implies free metered or unknown work" {
    for mode in [BillingMode.ApiMetered, BillingMode.Unknown] {
        let charge = compute_turn_charge(mode, "openai", "gpt-4.1", 0, 0, 0, 0)
        assert not charge.pricing_known and charge.cost_micro_usd > 0
        assert apply_reported_usage_cost(charge, -1).cost_micro_usd == charge.cost_micro_usd
        let zero = apply_reported_usage_cost(charge, 0)
        assert zero.pricing_known and zero.cost_micro_usd == 0
    }
}

test "cache reads count once under inclusive OpenAI and exclusive Anthropic token semantics" {
    let a = compute_turn_charge(BillingMode.ApiMetered, "openai", "gpt-4.1", 1000, 10, 600, 0)
    assert a.pricing_known and a.cost_micro_usd == 1180
    let b = compute_turn_charge(BillingMode.ApiMetered, "anthropic", "claude-sonnet-4", 400, 10, 600, 20)
    assert b.pricing_known and b.cost_micro_usd == 1605
}

test "cash values round up once without losing a reported zero" {
    for value in ["1e-100", "0.0000001", "0.000001", "1.0E-6"] {
        assert parse_reported_cost_micro_usd(f"{{\"cost\":{value}}}") == 1
    }
    assert parse_reported_cost_micro_usd(r#"{"cost":"0.5000000000000000001"}"#) == 500001
    assert parse_reported_cost_micro_usd(r#"{"cost":0.0}"#) == 0
    for invalid in ["-1", "true", "null", "\"NaN\"", "\"Infinity\"", "\"1e+\""] {
        assert parse_reported_cost_micro_usd(f"{{\"cost\":{invalid}}}") == -1
    }
}

test "a metered route may not silently turn a nonfinite or overflowing budget into money" {
    for raw in ["NaN", "inf", "1e999", "9223372036855", "-1"] {
        assert parse_cli_intent(["change", "--budget", raw]).is_err()
    }
    assert parse_cli_intent(["change", "--budget", "0.000001"])?.budget_micro_usd == 1
}

priv fn usage_turn(h: TraceHandle, i: i64, settled: i64, forfeited: i64) needs { fs, clock } {
    let ok = forfeited == 0
    trace_emit_llm_turn(h, "task", "worker", i, 1, "gpt-4.1", "mock", if ok { 200 } else { 0 }, "stop", 0, 32, 30, 10, 0, 2, 0, 100, 110, 2, 8, 10, 250, settled, 500, settled, forfeited, 0, 0, false, if ok { "ok" } else { "error" }, "")
}

priv fn clear_trace(root: str) needs { exec } {
    let _ = exec_run("rm", ["-rf", "--", root], "/tmp", 5000)
}

test "trace append failure retains the exact ordered batch and a retry cannot double count it" with fs, exec, rand, fake_clock(536015) {
    let root = f"/tmp/scenario_trace_{rand_u64()}"
    fs_mkdir_all(root)?
    defer clear_trace(root)
    let path = f"{root}/trace"
    let h = trace_new_with_run_id(path, "one", now_ms())?
    let _ = fs_remove(path)
    fs_mkdir_all(path)?
    usage_turn(h, 1, 100, 0)
    usage_turn(h, 2, 500, 500)
    assert trace_flush(h) < 0
    assert trace_pending_count(h) == 2 and trace_write_errors(h) > 0
    let (rc, _, _) = exec_run_ex("rmdir", [path], root, {}, "", 3000)?
    assert rc == 0
    assert trace_flush(h) == 2
    assert trace_flush(h) == 0
    let sum = trace_emit_summary_outcome(h, 1, "failed")
    assert sum.total_cost_micro_usd == 600 and sum.total_forfeited_micro_usd == 500
    let lines = fs_read_text(path)?.trim().lines()
    assert lines.len() == 3
    assert json_get_i64(lines[0], "turn")? == 1 and json_get_i64(lines[1], "turn")? == 2
    assert json_get_str(lines[2], "event")? == "run_summary"
    assert trace_pending_count(h) == 0
}

test "a trace analyzer cannot replace actual settlement with an earlier cost estimate" {
    let data = r#"{"event":"llm_turn","run_id":"r","cost_micro_usd":50000,"settled_micro_usd":125000,"outcome":"ok"}"#
    assert analyze_trace_jsonl(data).contains("cost=$0.1250")
}

priv fn respond(server: i64, script: str, counts: chan<i64>) needs { net, async } {
    let replies = script.lines()
    let mut n = 0
    while true {
        let conn = match http_accept(server) { Ok(c) => c, Err(_) => break }
        if http_req_path(conn) == "/stop" {
            let _ = http_respond(conn, 200, "application/json", "{}")
            break
        }
        let body = if n < replies.len() { replies[n] } else { r#"{"choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"Unable to continue"}}],"usage":{"prompt_tokens":10,"completion_tokens":2}}"# }
        n += 1
        let _ = http_respond(conn, 200, "application/json", body)
    }
    send(counts, n)
}

struct Invocation {
    code: i64
    out: str
    err: str
    calls: i64
}

priv fn invoke(root: str, args: [str], replies: [str], mask: str, runner: str, seconds: str) -> Result<Invocation, str> needs { fs, exec, net, async, env } {
    let listener = http_listen("127.0.0.1:0")?
    defer http_close(listener)
    let port = http_local_port(listener)?
    let endpoint = "http:/" + f"/127.0.0.1:{port}"
    let counts: chan<i64> = chan(1)
    let mut argv = ["-i", f"HOME={root}", "PATH=/usr/local/bin:/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM=1", "PYTHONDONTWRITEBYTECODE=1", f"MAGIC_BIN={resolve_magic_bin()}", f"MAGE_HARD_TIMEOUT_S={seconds}", f"CASE_DIR={root}", "sh", "-ec", "umask " + mask + "\n" + runner, "fixture"]
    for arg in args { argv.push(arg) }
    for arg in ["--api-url", f"{endpoint}/v1/chat/completions", "--api-key", "synthetic", "--model", "gpt-4.1"] { argv.push(arg) }
    let mut proc: Result<(i64, str, str), str> = Err("process not started")
    scope {
        spawn respond(listener, str_join(replies, "\n"), counts)
        proc = exec_run_ex("env", argv, ".", {}, "", 35000)
        let _ = http_get(f"{endpoint}/stop")
    }
    let (rc, out, err) = proc?
    assert rc != 126 and rc != 127
    return Ok(Invocation(code: rc, out: out, err: err, calls: recv(counts)))
}

priv fn metered_case(route: str, kind: str) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/scenario_meter_{rand_u64()}"
    defer fixture_dispose(root)
    let dir = fixture_init_fixture(root, "")?
    let owned = ["old.txt"]
    fixture_oracle_script(root, "grep -qx after old.txt", owned)?
    let initial = fixture_worker_args(root, dir, route, owned, 2, "")?
    let mut args: [str] = []
    let mut skip = false
    for arg in initial {
        if skip {
            skip = false
            continue
        }
        if arg == "--budget-usd" or arg == "--budget-micro-usd" {
            skip = true
            continue
        }
        args.push(arg)
    }
    let mut budget = "0.50"
    if kind == "zero" { budget = "0" }
    if kind == "micro" { budget = "0.000001" }
    if kind == "negative" {
        args.push("--budget-micro-usd")
        args.push("-1")
    } else {
        args.push("--budget-usd")
        args.push(budget)
    }
    if kind == "review" { args.push("--peer-review") }
    args.push("--verify-cmd")
    args.push("grep -qx after old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let mut replies: [str] = []
    if route == "swarm" { replies.push(fixture_delegated(owned)) }
    replies.push(fixture_batch([fixture_run_call("r", "echo after >old.txt")]))
    replies.push(fixture_submit_reply())
    if route == "swarm" { replies.push(fixture_submit_reply()) }
    if kind == "exact" or kind == "over" {
        let price = if kind == "exact" { "0.50" } else { "0.65" }
        replies[0] = replies[0].replace("0.03", price)
    }
    if kind == "review" {
        replies[0] = replies[0].replace("0.03", "0.20")
        replies[1] = replies[1].replace("0.03", "0.30")
    }
    if kind == "reported_zero" {
        replies[0] = replies[0].replace("0.03", "0")
    }
    if kind == "round" {
        replies[0] = replies[0].replace("0.03", "1e-8")
    }
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
    let preflight = kind == "zero" or kind == "micro" or kind == "negative"
    let accepted = kind == "normal" or kind == "reported_zero" or kind == "round"
    let calls = if preflight { 0 } else if accepted { replies.len() } else if kind == "review" { 2 } else { 1 }
    assert r.calls == calls
    assert (r.code == 0) == accepted
    if route == "direct" {
        assert fixture_checked(dir, "git rev-parse HEAD")? == fixture_checked(dir, "git rev-parse base")?
        if preflight { fixture_unchanged(dir)? }
    } else if accepted {
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert fixture_checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
    } else {
        fixture_unchanged(dir)?
    }
    if preflight {
        assert (r.out + r.err).to_lower().contains("budget")
        return Ok()
    }
    let total = if kind == "exact" or kind == "review" { 500000 } else if kind == "over" { 650000 } else if kind == "reported_zero" { (calls - 1) * 30000 } else if kind == "round" { (calls - 1) * 30000 + 1 } else { calls * 30000 }
    let cap = 500000
    let ledger = r.out.trim()
    if route == "team" or route == "repair" {
        assert json_get_i64(ledger, "total_cost_micro_usd")? == total
        assert json_get_i64(ledger, "remaining_budget_micro_usd")? == max(0, cap - total)
        assert json_get_i64(ledger, "overrun_micro_usd")? == max(0, total - cap)
        assert json_get_i64(ledger, "forfeited_micro_usd")? == 0
    } else {
        assert json_get_i64(ledger, "cost_micro_usd")? == total
    }
    let mut n = 0
    let mut sum = 0
    let mut summaries = 0
    for line in fs_read_text(f"{root}/trace")?.lines() {
        if line.trim() == "" { continue }
        if json_get_str(line, "event")? == "llm_turn" {
            assert json_get_i64(line, "reserved_micro_usd")? > 0
            sum += json_get_i64(line, "settled_micro_usd")?
            n += 1
        }
        if json_get_str(line, "event")? == "run_summary" {
            assert json_get_i64(line, "total_cost_micro_usd")? == total
            summaries += 1
        }
    }
    assert n == calls and total == sum and summaries == 1
    return Ok()
}

test "team sends no metered request at a zero cap" with fs, exec, env, net, async, rand {
    metered_case("team", "zero")?
}

test "team refuses a reservation that exceeds a one microdollar cap" with fs, exec, env, net, async, rand {
    metered_case("team", "micro")?
}

test "team stops at the exact reported cap" with fs, exec, env, net, async, rand {
    metered_case("team", "exact")?
}

test "team charges an oversized response once and blocks redispatch" with fs, exec, env, net, async, rand {
    metered_case("team", "over")?
}

test "team reconciles successful usage across summary and trace" with fs, exec, env, net, async, rand {
    metered_case("team", "normal")?
}

test "team rounds a submicrodollar charge up exactly once" with fs, exec, env, net, async, rand {
    metered_case("team", "round")?
}

test "team keeps an explicit zero cost distinct from missing usage" with fs, exec, env, net, async, rand {
    metered_case("team", "reported_zero")?
}

test "team cannot dispatch a reviewer after consuming the cap" with fs, exec, env, net, async, rand {
    metered_case("team", "review")?
}

test "team rejects an explicit negative cap instead of using a default" with fs, exec, env, net, async, rand {
    metered_case("team", "negative")?
}

test "swarm sends no metered request at a zero cap" with fs, exec, env, net, async, rand {
    metered_case("swarm", "zero")?
}

test "swarm refuses a reservation that exceeds a one microdollar cap" with fs, exec, env, net, async, rand {
    metered_case("swarm", "micro")?
}

test "swarm stops at the exact reported cap" with fs, exec, env, net, async, rand {
    metered_case("swarm", "exact")?
}

test "swarm charges an oversized response once and blocks redispatch" with fs, exec, env, net, async, rand {
    metered_case("swarm", "over")?
}

test "swarm reconciles successful usage across summary and trace" with fs, exec, env, net, async, rand {
    metered_case("swarm", "normal")?
}

test "swarm rounds a submicrodollar charge up exactly once" with fs, exec, env, net, async, rand {
    metered_case("swarm", "round")?
}

test "swarm keeps an explicit zero cost distinct from missing usage" with fs, exec, env, net, async, rand {
    metered_case("swarm", "reported_zero")?
}

test "direct sends no metered request at a zero cap" with fs, exec, env, net, async, rand {
    metered_case("direct", "zero")?
}

test "direct refuses a reservation that exceeds a one microdollar cap" with fs, exec, env, net, async, rand {
    metered_case("direct", "micro")?
}

test "direct stops at the exact reported cap" with fs, exec, env, net, async, rand {
    metered_case("direct", "exact")?
}

test "direct charges an oversized response once and blocks redispatch" with fs, exec, env, net, async, rand {
    metered_case("direct", "over")?
}

test "direct reconciles successful usage across summary and trace" with fs, exec, env, net, async, rand {
    metered_case("direct", "normal")?
}

test "direct rounds a submicrodollar charge up exactly once" with fs, exec, env, net, async, rand {
    metered_case("direct", "round")?
}

test "direct keeps an explicit zero cost distinct from missing usage" with fs, exec, env, net, async, rand {
    metered_case("direct", "reported_zero")?
}

test "repair sends no metered request at a zero cap" with fs, exec, env, net, async, rand {
    metered_case("repair", "zero")?
}

test "repair refuses a reservation that exceeds a one microdollar cap" with fs, exec, env, net, async, rand {
    metered_case("repair", "micro")?
}

test "repair stops at the exact reported cap" with fs, exec, env, net, async, rand {
    metered_case("repair", "exact")?
}

test "repair charges an oversized response once and blocks redispatch" with fs, exec, env, net, async, rand {
    metered_case("repair", "over")?
}

test "repair reconciles successful usage across summary and trace" with fs, exec, env, net, async, rand {
    metered_case("repair", "normal")?
}

test "repair rounds a submicrodollar charge up exactly once" with fs, exec, env, net, async, rand {
    metered_case("repair", "round")?
}

test "repair keeps an explicit zero cost distinct from missing usage" with fs, exec, env, net, async, rand {
    metered_case("repair", "reported_zero")?
}

test "repair cannot dispatch a reviewer after consuming the cap" with fs, exec, env, net, async, rand {
    metered_case("repair", "review")?
}

test "repair rejects an explicit negative cap instead of using a default" with fs, exec, env, net, async, rand {
    metered_case("repair", "negative")?
}

test "explicit metered api_key_override keeps api_metered billing even when OAuth file exists" with fs, env, fake_clock(1000) {
    let cfg = empty_mage_config()
    let r = resolve_session_route(cfg, "anthropic_messages:claude-sonnet-4-6", "", "", "sk-ant-api03-metered-key")
    assert r.protocol == "anthropic_messages"
    assert r.billing_mode == "api_metered"
    let r_oauth = resolve_session_route(cfg, "anthropic_messages:claude-sonnet-4-6", "", "", "sk-ant-oat01-sub-key")
    assert r_oauth.billing_mode == "subscription"
}

test "a metered key overrides configured Anthropic subscription billing" with fs, env, fake_clock(1000) {
    let cfg = parse_config_toml(r#"
[routes.claude_sub]
protocol = "anthropic_messages"
model = "claude-sonnet-4-6"
billing_mode = "subscription"
"#)?
    let metered = resolve_session_route(cfg, "claude_sub", "", "", "sk-ant-api03-test-key")
    assert metered.billing_mode == "api_metered"
    let oauth = resolve_session_route(cfg, "claude_sub", "", "", "sk-ant-oat01-test-token")
    assert oauth.billing_mode == "subscription"
}

test "OpenRouter usage.cost flows through parser and metered settlement" {
    let body = r#"{"provider":"Inferact","choices":[{"finish_reason":"stop","message":{"role":"assistant","content":"ok"}}],"usage":{"prompt_tokens":1000,"completion_tokens":100,"cost":0.01}}"#
    let tr = parse_adapter_response_body("openrouter", "openrouter", "deepseek/deepseek-v4.1-flash-1214", body, 40)?
    assert tr.reported_cost_micro_usd == 10000
    let base = compute_turn_charge(BillingMode.ApiMetered, "openrouter", "deepseek/deepseek-v4.1-flash-1214", 1000, 100, 0, 0)
    let settled = apply_reported_usage_cost(base, tr.reported_cost_micro_usd)
    assert settled.cost_micro_usd == 10000
    assert settled.pricing_known
}

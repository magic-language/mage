import ../src/billing
import ../src/watchdog
import ../src/review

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

import config

enum BillingMode {
    ApiMetered
    Subscription
    LocalFree
    Unknown
}

struct ModelPrice {
    provider: str
    model_prefix: str
    price_version: str
    input_nano_per_tok: i64
    output_nano_per_tok: i64
    cache_read_nano_per_tok: i64
    cache_write_nano_per_tok: i64
}

struct ChargeRecord {
    billing_mode: BillingMode
    provider: str
    model: str
    price_version: str
    pricing_known: bool
    input_tokens: i64
    output_tokens: i64
    cache_read_tokens: i64
    cache_write_tokens: i64
    cost_micro_usd: i64
    note: str
}

fn parse_billing_mode(raw: str) -> BillingMode {
    let low = raw.trim().to_lower()
    if low == "api_metered" or low == "metered" or low == "api" {
        return BillingMode.ApiMetered
    }
    if low == "subscription" or low == "cli_subscription" or low == "plan" {
        return BillingMode.Subscription
    }
    if low == "local_free" or low == "local" or low == "free" {
        return BillingMode.LocalFree
    }
    return BillingMode.Unknown
}

fn billing_mode_str(mode: BillingMode) -> str {
    return match mode {
        BillingMode.ApiMetered => "api_metered"
        BillingMode.Subscription => "subscription"
        BillingMode.LocalFree => "local_free"
        BillingMode.Unknown => "unknown"
    }
}

fn allows_zero_hold(mode: BillingMode) -> bool {
    return match mode {
        BillingMode.Subscription => true
        BillingMode.LocalFree => true
        BillingMode.ApiMetered => false
        BillingMode.Unknown => false
    }
}

priv fn price_version_tag() -> str {
    return "2026-04-v1"
}

priv fn normalize_model_name(model: str) -> str {
    let mut out = model.trim().to_lower()
    let mut guard = 0
    while guard < 4 {
        let pos = out.find("/")
        if pos < 0 {
            guard = 4
        } else {
            out = out.slice(pos + 1, out.len())
            guard += 1
        }
    }
    return out.trim()
}

priv fn price_entry(
    provider: str,
    model_prefix: str,
    input_nano: i64,
    output_nano: i64,
    cache_read_nano: i64,
    cache_write_nano: i64
) -> ModelPrice {
    return ModelPrice(
        provider: provider,
        model_prefix: model_prefix,
        price_version: price_version_tag(),
        input_nano_per_tok: input_nano,
        output_nano_per_tok: output_nano,
        cache_read_nano_per_tok: cache_read_nano,
        cache_write_nano_per_tok: cache_write_nano
    )
}

priv fn pricing_table() -> [ModelPrice] {
    let mut rows: [ModelPrice] = []
    rows.push(price_entry("openai", "gpt-5", 1250, 10000, 125, 0))
    rows.push(price_entry("openai", "gpt-4.1", 2000, 8000, 500, 0))
    rows.push(price_entry("openai", "gpt-4o-mini", 150, 600, 75, 0))
    rows.push(price_entry("openai", "o3", 10000, 40000, 2500, 0))
    rows.push(price_entry("openai", "o4-mini", 1100, 4400, 275, 0))
    rows.push(price_entry("anthropic", "claude-opus-4", 15000, 75000, 1500, 18750))
    rows.push(price_entry("anthropic", "claude-sonnet-4", 3000, 15000, 300, 3750))
    rows.push(price_entry("anthropic", "claude-haiku-4", 800, 4000, 80, 1000))
    rows.push(price_entry("google", "gemini-2.5-pro", 1250, 10000, 312, 0))
    rows.push(price_entry("google", "gemini-2.5-flash", 300, 2500, 75, 0))
    rows.push(price_entry("deepseek", "deepseek-v4.1-flash", 140, 280, 14, 0))
    rows.push(price_entry("deepseek", "deepseek-reasoner", 550, 2190, 140, 0))
    rows.push(price_entry("deepseek", "deepseek-chat", 270, 1100, 70, 0))
    return rows
}

priv fn model_prefix_matches(norm_model: str, prefix: str) -> bool {
    if norm_model == "" or prefix == "" {
        return false
    }
    if not norm_model.starts_with(prefix) {
        return false
    }
    if norm_model.len() == prefix.len() {
        return true
    }
    let tail = norm_model.slice(prefix.len(), norm_model.len())
    return tail.starts_with("-") or tail.starts_with(".") or tail.starts_with(":") or tail.starts_with("_") or tail.starts_with("@")
}

priv fn provider_tag_matches(provider_kind_low: str, provider_tag: str) -> bool {
    if provider_kind_low == "" {
        return false
    }
    if provider_kind_low == provider_tag {
        return true
    }
    if provider_tag.starts_with(provider_kind_low) {
        return true
    }
    return provider_kind_low.starts_with(provider_tag)
}

priv fn best_price_index(provider_kind: str, model: str) -> i64 {
    let norm = normalize_model_name(model)
    if norm == "" {
        return -1
    }
    let rows = pricing_table()
    let prov_low = provider_kind.trim().to_lower()
    let mut best_idx: i64 = -1
    let mut best_len: i64 = -1
    let mut prov_idx: i64 = -1
    let mut prov_len: i64 = -1
    let mut i: i64 = 0
    while i < rows.len() {
        let row = rows[i]
        if model_prefix_matches(norm, row.model_prefix) {
            let plen = row.model_prefix.len()
            if plen > best_len {
                best_len = plen
                best_idx = i
            }
            if provider_tag_matches(prov_low, row.provider) and plen > prov_len {
                prov_len = plen
                prov_idx = i
            }
        }
        i += 1
    }
    if prov_idx >= 0 {
        return prov_idx
    }
    return best_idx
}

priv fn price_at(rows: [ModelPrice], idx: i64) -> Option<ModelPrice> {
    if idx < 0 or idx >= rows.len() {
        return None
    }
    return Some(rows[idx])
}

fn lookup_model_price(provider_kind: str, model: str) -> Option<ModelPrice> {
    let rows = pricing_table()
    let idx = best_price_index(provider_kind, model)
    return price_at(rows, idx)
}

priv fn calc_charge_micro_usd(
    uncached_in: i64,
    output_tokens: i64,
    cache_read_tokens: i64,
    cache_write_tokens: i64,
    input_nano: i64,
    output_nano: i64,
    cache_read_nano: i64,
    cache_write_nano: i64
) -> i64 {
    requires uncached_in >= 0
    requires output_tokens >= 0
    requires cache_read_tokens >= 0
    requires cache_write_tokens >= 0
    requires input_nano >= 0
    requires output_nano >= 0
    requires cache_read_nano >= 0
    requires cache_write_nano >= 0
    requires uncached_in <= 100000000
    requires output_tokens <= 100000000
    requires cache_read_tokens <= 100000000
    requires cache_write_tokens <= 100000000
    requires input_nano <= 100000000
    requires output_nano <= 100000000
    requires cache_read_nano <= 100000000
    requires cache_write_nano <= 100000000
    ensures result >= 0
    let total_nano = uncached_in * input_nano + output_tokens * output_nano + cache_read_tokens * cache_read_nano + cache_write_tokens * cache_write_nano
    if total_nano <= 0 {
        return 0
    }
    return (total_nano + 999) / 1000
}

priv fn zero_cost_record(
    mode: BillingMode,
    provider_kind: str,
    model: str,
    price_version: str,
    pricing_known: bool,
    safe_in: i64,
    safe_out: i64,
    safe_cr: i64,
    safe_cw: i64,
    note: str
) -> ChargeRecord {
    return ChargeRecord(
        billing_mode: mode,
        provider: provider_kind,
        model: model,
        price_version: price_version,
        pricing_known: pricing_known,
        input_tokens: safe_in,
        output_tokens: safe_out,
        cache_read_tokens: safe_cr,
        cache_write_tokens: safe_cw,
        cost_micro_usd: 0,
        note: note
    )
}

priv fn calc_fallback_charge_micro_usd(
    uncached_in: i64,
    output_tokens: i64,
    cache_read_tokens: i64,
    cache_write_tokens: i64
) -> i64 {
    ensures result >= 1
    let u_in = clamp(uncached_in, 0, 100000000)
    let out_t = clamp(output_tokens, 0, 100000000)
    let cr_t = clamp(cache_read_tokens, 0, 100000000)
    let cw_t = clamp(cache_write_tokens, 0, 100000000)
    let cost = calc_charge_micro_usd(u_in, out_t, cr_t, cw_t, 3000, 15000, 300, 3750)
    return max(cost, 1)
}

priv fn fallback_cost_record(
    mode: BillingMode,
    provider_kind: str,
    model: str,
    safe_in: i64,
    safe_out: i64,
    safe_cr: i64,
    safe_cw: i64,
    uncached_in: i64,
    note: str
) -> ChargeRecord {
    let cost = calc_fallback_charge_micro_usd(uncached_in, safe_out, safe_cr, safe_cw)
    return ChargeRecord(
        billing_mode: mode,
        provider: provider_kind,
        model: model,
        price_version: "unpriced",
        pricing_known: false,
        input_tokens: safe_in,
        output_tokens: safe_out,
        cache_read_tokens: safe_cr,
        cache_write_tokens: safe_cw,
        cost_micro_usd: cost,
        note: note
    )
}

priv fn metered_charge_record(
    mode: BillingMode,
    provider_kind: str,
    model: str,
    safe_in: i64,
    safe_out: i64,
    safe_cr: i64,
    safe_cw: i64,
    uncached_in: i64
) -> ChargeRecord {
    let rows = pricing_table()
    let idx = best_price_index(provider_kind, model)
    if idx < 0 {
        return fallback_cost_record(mode, provider_kind, model, safe_in, safe_out, safe_cr, safe_cw, uncached_in, "unknown_model_price")
    }
    let price = rows[idx]
    let cost = calc_charge_micro_usd(
        clamp(uncached_in, 0, 100000000),
        clamp(safe_out, 0, 100000000),
        clamp(safe_cr, 0, 100000000),
        clamp(safe_cw, 0, 100000000),
        price.input_nano_per_tok,
        price.output_nano_per_tok,
        price.cache_read_nano_per_tok,
        price.cache_write_nano_per_tok
    )
    return ChargeRecord(
        billing_mode: mode,
        provider: provider_kind,
        model: model,
        price_version: price.price_version,
        pricing_known: true,
        input_tokens: safe_in,
        output_tokens: safe_out,
        cache_read_tokens: safe_cr,
        cache_write_tokens: safe_cw,
        cost_micro_usd: cost,
        note: "metered"
    )
}

priv fn is_anthropic_provider_kind(provider_kind: str) -> bool {
    let p = provider_kind.trim().to_lower()
    return p == "anthropic" or p == "anthropic_messages"
}

priv fn missing_usage_floor_micro_usd() -> i64 {
    ensures result >= 1000
    let c = calc_fallback_charge_micro_usd(100, 256, 0, 0)
    return max(c, 1000)
}

priv fn missing_usage_charge_record(
    mode: BillingMode,
    provider_kind: str,
    model: str,
    note: str
) -> ChargeRecord {
    return ChargeRecord(
        billing_mode: mode,
        provider: provider_kind,
        model: model,
        price_version: "unpriced",
        pricing_known: false,
        input_tokens: 0,
        output_tokens: 0,
        cache_read_tokens: 0,
        cache_write_tokens: 0,
        cost_micro_usd: missing_usage_floor_micro_usd(),
        note: note
    )
}

fn estimate_worst_case_route_micro_usd(route: ModelRoute, ctx_chars: i64, max_output: i64) -> (i64, bool) {
    let bmode = parse_billing_mode(route.billing_mode)
    if allows_zero_hold(bmode) {
        return (0, true)
    }
    let safe_chars = clamp(ctx_chars, 0, 100000000)
    let safe_out = clamp(if max_output <= 0 { 4096 } else { max_output }, 1, 1000000)
    let est_in = (safe_chars + 2) / 3 + 256
    let floor_micro = missing_usage_floor_micro_usd()
    if bmode == BillingMode.Unknown {
        let fallback_cost = calc_fallback_charge_micro_usd(est_in, safe_out, 0, 0)
        return (max(fallback_cost, floor_micro), false)
    }
    match lookup_model_price(route.provider, route.model) {
        Some(price) {
            let cost = calc_charge_micro_usd(
                est_in,
                safe_out,
                0,
                0,
                price.input_nano_per_tok,
                price.output_nano_per_tok,
                0,
                0
            )
            return (max(cost, floor_micro), true)
        }
        None {
            let fallback_cost = calc_fallback_charge_micro_usd(est_in, safe_out, 0, 0)
            return (max(fallback_cost, floor_micro), false)
        }
    }
}

fn compute_turn_charge(
    mode: BillingMode,
    provider_kind: str,
    model: str,
    input_tokens: i64,
    output_tokens: i64,
    cache_read_tokens: i64,
    cache_write_tokens: i64
) -> ChargeRecord {
    let safe_in = max(input_tokens, 0)
    let safe_out = max(output_tokens, 0)
    let safe_cr = max(cache_read_tokens, 0)
    let safe_cw = max(cache_write_tokens, 0)
    let uncached_in = if is_anthropic_provider_kind(provider_kind) {
        safe_in
    } else {
        max(safe_in - safe_cr, 0)
    }
    let all_zero_usage = safe_in == 0 and safe_out == 0 and safe_cr == 0 and safe_cw == 0
    let rec = match mode {
        BillingMode.Subscription => zero_cost_record(mode, provider_kind, model, "subscription", true, safe_in, safe_out, safe_cr, safe_cw, "subscription_included")
        BillingMode.LocalFree => zero_cost_record(mode, provider_kind, model, "local", true, safe_in, safe_out, safe_cr, safe_cw, "local_free")
        BillingMode.ApiMetered => if all_zero_usage {
            missing_usage_charge_record(mode, provider_kind, model, "missing_usage_fallback")
        } else {
            metered_charge_record(mode, provider_kind, model, safe_in, safe_out, safe_cr, safe_cw, uncached_in)
        }
        BillingMode.Unknown => if all_zero_usage {
            missing_usage_charge_record(mode, provider_kind, model, "unknown_billing_mode")
        } else {
            fallback_cost_record(mode, provider_kind, model, safe_in, safe_out, safe_cr, safe_cw, uncached_in, "unknown_billing_mode")
        }
    }
    return rec
}

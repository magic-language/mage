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

fn lookup_model_price(provider_kind: str, model: str) -> Option<ModelPrice> {
    let _ = provider_kind
    let _ = model
    return None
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
        cost_micro_usd: 0,
        note: "stub"
    )
}

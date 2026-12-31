struct ModelRoute {
    name: str
    protocol: str
    provider: str
    model: str
    base_url: str
    api_key_env: str
    billing_mode: str
    cli_bin: str
    max_tokens: i64
    timeout_ms: i64
}

struct RoleRoutes {
    default_route: str
    planner: str
    worker: str
    reviewer: str
    fast: str
    overrides: Map<str, str>
}

struct MageConfig {
    routes: Map<str, ModelRoute>
    roles: RoleRoutes
    default_verify_cmd: str
    max_workers: i64
    budget_micro_usd: i64
    compact_trigger_pct: i64
}

fn default_single_route(api_url: str, api_key_env: str, model: str) -> ModelRoute {
    let low_url = api_url.to_lower()
    let proto = if low_url.contains("anthropic") {
        "anthropic_messages"
    } else if low_url.contains("generativelanguage.googleapis.com") {
        "gemini"
    } else if low_url.contains("/responses") {
        "openai_responses"
    } else if low_url.contains("openrouter.ai") {
        "openrouter"
    } else if low_url.contains("127.0.0.1") or low_url.contains("localhost") {
        "local"
    } else {
        "openai_chat"
    }
    let prov = if proto == "anthropic_messages" {
        "anthropic"
    } else if proto == "gemini" {
        "google"
    } else if proto == "openrouter" {
        "openrouter"
    } else if proto == "local" {
        "local"
    } else {
        "openai"
    }
    let bmode = if proto == "local" { "local_free" } else { "api_metered" }
    return ModelRoute(
        name: "default",
        protocol: proto,
        provider: prov,
        model: model,
        base_url: api_url,
        api_key_env: api_key_env,
        billing_mode: bmode,
        cli_bin: "",
        max_tokens: 16384,
        timeout_ms: 120000
    )
}

fn empty_mage_config() -> MageConfig {
    let empty_routes: Map<str, ModelRoute> = {}
    let empty_ov: Map<str, str> = {}
    return MageConfig(
        routes: empty_routes,
        roles: RoleRoutes(
            default_route: "default",
            planner: "",
            worker: "",
            reviewer: "",
            fast: "",
            overrides: empty_ov
        ),
        default_verify_cmd: "",
        max_workers: 4,
        budget_micro_usd: 500000,
        compact_trigger_pct: 75
    )
}

fn parse_config_toml(raw_toml: str) -> Result<MageConfig, str> {
    let _ = raw_toml.len()
    return Ok(empty_mage_config())
}

fn load_mage_config(repo_dir: str) -> Result<MageConfig, str> needs { fs, env } {
    let _ = env_get("HOME")
    let _ = fs_exists(repo_dir)
    return Ok(empty_mage_config())
}

fn resolve_role_route(cfg: MageConfig, role: str, cli_override: str) -> ModelRoute {
    let ov = cli_override.trim()
    if ov != "" {
        match cfg.routes.get(ov) {
            Some(r) => return r
            None {}
        }
        return default_single_route("https://api.openai.com/v1/responses", "OPENAI_API_KEY", ov)
    }
    let _ = role
    match cfg.routes.get(cfg.roles.default_route) {
        Some(r) => return r
        None {}
    }
    return default_single_route("https://api.openai.com/v1/responses", "OPENAI_API_KEY", "gpt-5")
}

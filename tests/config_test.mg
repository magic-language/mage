import ../src/config

test "parse full multi route toml with roles and custom overrides" {
    let raw = r#"
default_verify_cmd = "magic check src/main.mg"
max_workers = 3
budget_micro_usd = 250000
compact_trigger_pct = 60

[defaults]
budget_micro_usd = 260000

[roles]
default = "openai_main"
planner = "anthropic_plan"
worker = "cli_claude"
reviewer = "gemini_rev"
fast = "local_fast"
librarian = "openai_main"

[routes.openai_main]
protocol = "openai_responses"
provider = "openai"
model = "gpt-5"
base_url = "https://api.openai.com/v1/responses"
api_key_env = "OPENAI_API_KEY"
billing_mode = "api_metered"
max_tokens = 32000
timeout_ms = 180000

[routes.anthropic_plan]
protocol = "anthropic_messages"
model = "claude-sonnet-4"

[routes.gemini_rev]
protocol = "gemini"
model = "gemini-2.5-pro"

[routes.cli_claude]
cli_bin = "claude"
model = "sonnet"

[routes.local_fast]
protocol = "local"
model = "qwen3"
base_url = "http://127.0.0.1:11434/v1/chat/completions"
billing_mode = "local_free"
"#
    let cfg = parse_config_toml(raw)?
    assert cfg.default_verify_cmd == "magic check src/main.mg"
    assert cfg.max_workers == 3
    assert cfg.budget_micro_usd == 260000
    assert cfg.compact_trigger_pct == 60
    assert cfg.routes.len() == 5
    let main_route = cfg.routes.get("openai_main")?
    assert main_route.protocol == "openai_responses"
    assert main_route.provider == "openai"
    assert main_route.model == "gpt-5"
    assert main_route.max_tokens == 32000
    assert main_route.timeout_ms == 180000

    let plan_route = cfg.routes.get("anthropic_plan")?
    assert plan_route.protocol == "anthropic_messages"
    assert plan_route.provider == "anthropic"
    assert plan_route.base_url == "https://api.anthropic.com/v1/messages"
    assert plan_route.api_key_env == "ANTHROPIC_API_KEY"
    assert plan_route.billing_mode == "api_metered"
    assert plan_route.max_tokens == 16384
    assert plan_route.timeout_ms == 120000

    let gem = cfg.routes.get("gemini_rev")?
    assert gem.protocol == "gemini"
    assert gem.provider == "google"
    assert gem.api_key_env == "GEMINI_API_KEY"
    assert gem.base_url.contains("generativelanguage.googleapis.com")

    let cli = cfg.routes.get("cli_claude")?
    assert cli.protocol == "cli_bridge"
    assert cli.provider == "cli"
    assert cli.billing_mode == "subscription"
    assert cli.cli_bin == "claude"
    assert cli.model == "sonnet"

    let loc = cfg.routes.get("local_fast")?
    assert loc.protocol == "local"
    assert loc.billing_mode == "local_free"
    assert loc.provider == "local"

    assert cfg.roles.default_route == "openai_main"
    assert cfg.roles.planner == "anthropic_plan"
    assert cfg.roles.worker == "cli_claude"
    assert cfg.roles.reviewer == "gemini_rev"
    assert cfg.roles.fast == "local_fast"
    let lib = cfg.roles.overrides.get("librarian")?
    assert lib == "openai_main"
}

test "parse toml comments quotes single quoted and top level settings" {
    let raw = r#"
default_verify_cmd = 'echo "hi" # not a comment'
max_workers = 8
compact_trigger_pct = 90

[mage]
budget_micro_usd = 1000000

[routes.default]
protocol = "openai_chat"
model = "gpt-4o-mini"
base_url = "https://api.openai.com/v1/chat/completions"

[routes.keyed]
model = "x"
api_key_env = "CUSTOM_OPENAI_KEY"

[roles]
default_route = "keyed"
"#
    let cfg = parse_config_toml(raw)?
    assert cfg.default_verify_cmd == "echo \"hi\" # not a comment"
    assert cfg.max_workers == 8
    assert cfg.compact_trigger_pct == 90
    assert cfg.budget_micro_usd == 1000000
    assert cfg.roles.default_route == "keyed"
    let keyed = cfg.routes.get("keyed")?
    assert keyed.api_key_env == "CUSTOM_OPENAI_KEY"
    assert keyed.protocol == "openai_chat"
    assert keyed.provider == "openai"
}

test "parse toml infers protocol from base url when protocol omitted" {
    let raw = r#"
[routes.a]
model = "claude"
base_url = "https://api.anthropic.com/v1/messages"

[routes.b]
model = "gem"
base_url = "https://generativelanguage.googleapis.com/v1beta/models"

[routes.c]
model = "gpt"
base_url = "https://api.openai.com/v1/responses"

[routes.d]
model = "llama"
base_url = "http://localhost:11434/v1/chat/completions"
"#
    let cfg = parse_config_toml(raw)?
    assert cfg.routes.get("a")?.protocol == "anthropic_messages"
    assert cfg.routes.get("b")?.protocol == "gemini"
    assert cfg.routes.get("c")?.protocol == "openai_responses"
    assert cfg.routes.get("d")?.protocol == "local"
}

test "parse toml rejects malformed input" {
    let r1 = parse_config_toml("[routes.openai\nmodel = \"gpt-5\"\n")
    assert r1.is_err()
    let r2 = parse_config_toml("[routes]\nmodel = \"gpt-5\"\n")
    assert r2.is_err()
    let r3 = parse_config_toml("[]\n")
    assert r3.is_err()
    let r4 = parse_config_toml("max_workers = \"many\"\n")
    assert r4.is_err()
    let r5 = parse_config_toml("[routes.a]\nmodel = \"unterminated\n")
    assert r5.is_err()
    let r6 = parse_config_toml("default_verify_cmd = \"oops\n")
    assert r6.is_err()
    let r7 = parse_config_toml("[routes.a]\nmax_tokens = 0\n")
    assert r7.is_err()
    let r8 = parse_config_toml("[routes.a]\ntimeout_ms = -5\n")
    assert r8.is_err()
    let r9 = parse_config_toml("compact_trigger_pct = 150\n")
    assert r9.is_err()
    let r10 = parse_config_toml("this line has no equals\n")
    assert r10.is_err()
    let r11 = parse_config_toml("[routes..bad]\nmodel = \"x\"\n")
    assert r11.is_err()
}

test "empty config and default single route shape" {
    let cfg = empty_mage_config()
    assert cfg.routes.len() == 0
    assert cfg.roles.default_route == "default"
    assert cfg.max_workers >= 1
    assert cfg.compact_trigger_pct > 0
    let d = default_single_route("https://api.anthropic.com/v1/messages", "ANTHROPIC_API_KEY", "claude-sonnet-4")
    assert d.protocol == "anthropic_messages"
    assert d.provider == "anthropic"
    assert d.api_key_env == "ANTHROPIC_API_KEY"
    assert d.model == "claude-sonnet-4"
    assert d.billing_mode == "api_metered"
    assert d.max_tokens > 0
    assert d.timeout_ms > 0
    let g = default_single_route("https://generativelanguage.googleapis.com/v1beta/models", "GEMINI_API_KEY", "gemini-2.5-pro")
    assert g.protocol == "gemini"
    assert g.provider == "google"
    let r = default_single_route("https://api.openai.com/v1/responses", "OPENAI_API_KEY", "gpt-5")
    assert r.protocol == "openai_responses"
    assert r.provider == "openai"
    let o = default_single_route("https://openrouter.ai/api/v1/chat/completions", "OPENROUTER_API_KEY", "x")
    assert o.protocol == "openrouter"
    assert o.provider == "openrouter"
    let l = default_single_route("http://127.0.0.1:11434/v1/chat/completions", "", "local-model")
    assert l.protocol == "local"
    assert l.billing_mode == "local_free"
}

test "resolve role route precedence override then role then default then fallback" {
    let raw = r#"
[roles]
default = "main"
planner = "plan"
worker = "work"
fast = "missing_route"
librarian = "plan"

[routes.main]
protocol = "openai_responses"
model = "gpt-5"

[routes.plan]
protocol = "anthropic_messages"
model = "claude-sonnet-4"

[routes.work]
cli_bin = "claude"
model = "sonnet"
"#
    let cfg = parse_config_toml(raw)?

    let by_cli = resolve_role_route(cfg, "worker", "plan")
    assert by_cli.model == "claude-sonnet-4"
    assert by_cli.protocol == "anthropic_messages"

    let by_proto = resolve_role_route(cfg, "worker", "anthropic_messages:claude-opus-4")
    assert by_proto.protocol == "anthropic_messages"
    assert by_proto.model == "claude-opus-4"
    assert by_proto.provider == "anthropic"
    assert by_proto.base_url.contains("anthropic.com")

    let by_model = resolve_role_route(cfg, "worker", "gpt-5-mini")
    assert by_model.model == "gpt-5-mini"
    assert by_model.protocol == "openai_responses"

    let as_worker = resolve_role_route(cfg, "worker", "")
    assert as_worker.model == "sonnet"
    assert as_worker.protocol == "cli_bridge"
    assert as_worker.billing_mode == "subscription"

    let as_planner = resolve_role_route(cfg, "planner", "")
    assert as_planner.model == "claude-sonnet-4"

    let as_librarian = resolve_role_route(cfg, "librarian", "")
    assert as_librarian.model == "claude-sonnet-4"

    let as_fast = resolve_role_route(cfg, "fast", "")
    assert as_fast.model == "gpt-5"
    assert as_fast.protocol == "openai_responses"

    let as_unknown = resolve_role_route(cfg, "janitor", "")
    assert as_unknown.model == "gpt-5"

    let empty = empty_mage_config()
    let fb = resolve_role_route(empty, "worker", "")
    assert fb.model != ""
    assert fb.protocol != ""
    assert fb.base_url != ""
    assert fb.max_tokens > 0
    assert fb.timeout_ms > 0
}

test "load_mage_config returns empty plus env fallback without files" with fs, env, rand {
    let dir = f"/tmp/mage_cfg_empty_{rand_u64()}"
    fs_mkdir_all(dir)?
    let res = load_mage_config(dir)
    let cfg = res?
    assert cfg.routes.len() >= 0
    assert cfg.max_workers >= 1
}

test "load_mage_config reads project mage.toml and dot mage config" with fs, env, rand {
    let dir_a = f"/tmp/mage_cfg_proj_a_{rand_u64()}"
    fs_mkdir_all(f"{dir_a}/.mage")?
    let raw_a = r#"
[roles]
default = "proj_main"
worker = "proj_worker"

[routes.proj_main]
protocol = "openai_responses"
model = "gpt-5-proj"

[routes.proj_worker]
cli_bin = "codex"
model = "o3"
"#
    fs_write_text(f"{dir_a}/.mage/config.toml", raw_a)?
    let cfg_a = load_mage_config(dir_a)?
    let r_a = cfg_a.routes.get("proj_main")?
    assert r_a.model == "gpt-5-proj"
    assert cfg_a.roles.default_route == "proj_main"
    let worker_a = resolve_role_route(cfg_a, "worker", "")
    assert worker_a.model == "o3"
    assert worker_a.protocol == "cli_bridge"

    let dir_b = f"/tmp/mage_cfg_proj_b_{rand_u64()}"
    fs_mkdir_all(dir_b)?
    let raw_b = r#"
max_workers = 2

[routes.solo]
protocol = "local"
model = "qwen3"
"#
    fs_write_text(f"{dir_b}/mage.toml", raw_b)?
    let cfg_b = load_mage_config(dir_b)?
    assert cfg_b.max_workers == 2
    assert cfg_b.routes.get("solo")?.model == "qwen3"
}

test "load_mage_config layers project over user config via mage config env" with fs, env, rand {
    let root = f"/tmp/mage_cfg_layer_{rand_u64()}"
    let user_dir = f"{root}/user/home"
    let proj_dir = f"{root}/proj"
    fs_mkdir_all(f"{user_dir}/.config/mage")?
    fs_mkdir_all(f"{proj_dir}/.mage")?
    let user_raw = r#"
max_workers = 7
budget_micro_usd = 800000
default_verify_cmd = "user verify"

[roles]
default = "shared"
planner = "user_plan"
worker = "shared"

[routes.shared]
protocol = "openai_responses"
model = "gpt-5"

[routes.user_plan]
protocol = "anthropic_messages"
model = "claude-sonnet-4"

[routes.user_only]
protocol = "gemini"
model = "gemini-2.5-pro"
"#
    let proj_raw = r#"
max_workers = 2

[roles]
worker = "proj_worker"

[routes.shared]
model = "gpt-5-proj"

[routes.proj_worker]
cli_bin = "claude"
model = "sonnet"
"#
    let user_cfg_path = f"{user_dir}/.config/mage/config.toml"
    fs_write_text(user_cfg_path, user_raw)?
    fs_write_text(f"{proj_dir}/.mage/config.toml", proj_raw)?
    let cfg = load_mage_config_with_user(proj_dir, user_cfg_path)?
    assert cfg.max_workers == 2
    assert cfg.budget_micro_usd == 800000
    assert cfg.default_verify_cmd == "user verify"
    let shared = cfg.routes.get("shared")?
    assert shared.model == "gpt-5-proj"
    assert shared.protocol == "openai_responses"
    assert cfg.routes.get("user_only")?.model == "gemini-2.5-pro"
    assert cfg.roles.planner == "user_plan"
    let worker = resolve_role_route(cfg, "worker", "")
    assert worker.model == "sonnet"
    assert worker.protocol == "cli_bridge"
}

test "protocol override rederives base url provider headers and billing" with fs, env, rand {
    let user_raw = r#"
[roles]
default = "shared"

[routes.shared]
protocol = "openai_responses"
model = "gpt-5"
"#
    let proj_raw = r#"
[routes.shared]
protocol = "anthropic_messages"
model = "claude-sonnet-4"
"#
    let root = f"/tmp/mage_cfg_proto_switch_{rand_u64()}"
    let user_path = f"{root}/home/.config/mage/config.toml"
    let proj_dir = f"{root}/proj"
    fs_mkdir_all(f"{root}/home/.config/mage")?
    fs_mkdir_all(f"{proj_dir}/.mage")?
    fs_write_text(user_path, user_raw)?
    fs_write_text(f"{proj_dir}/.mage/config.toml", proj_raw)?
    let cfg = load_mage_config_with_user(proj_dir, user_path)?
    let shared = cfg.routes.get("shared")?
    assert shared.protocol == "anthropic_messages"
    assert shared.provider == "anthropic"
    assert shared.base_url == "https://api.anthropic.com/v1/messages"
    assert shared.api_key_env == "ANTHROPIC_API_KEY"
    assert shared.billing_mode == "api_metered"
    assert shared.model == "claude-sonnet-4"

    let raw = r#"
[routes.switched]
protocol = "openai_responses"
model = "gpt-5"

[routes.switched_explicit]
protocol = "anthropic_messages"
model = "claude-sonnet-4"
base_url = "https://proxy.internal/v1/messages"
api_key_env = "CUSTOM_ANTHROPIC_KEY"
provider = "custom_anthropic"
billing_mode = "subscription"
"#
    let cfg2 = parse_config_toml(raw)?
    let sw = cfg2.routes.get("switched")?
    assert sw.protocol == "openai_responses"
    assert sw.provider == "openai"
    assert sw.base_url == "https://api.openai.com/v1/responses"
    assert sw.api_key_env == "OPENAI_API_KEY"
    let ex = cfg2.routes.get("switched_explicit")?
    assert ex.protocol == "anthropic_messages"
    assert ex.provider == "custom_anthropic"
    assert ex.base_url == "https://proxy.internal/v1/messages"
    assert ex.api_key_env == "CUSTOM_ANTHROPIC_KEY"
    assert ex.billing_mode == "subscription"
}

test "compact trigger pct range is unified at 20 to 95" {
    assert compact_trigger_pct_min() == 20
    assert compact_trigger_pct_max() == 95
    assert compact_trigger_pct_in_range(20)
    assert compact_trigger_pct_in_range(95)
    assert not compact_trigger_pct_in_range(19)
    assert not compact_trigger_pct_in_range(96)
    assert clamp_compact_trigger_pct(19) == 20
    assert clamp_compact_trigger_pct(96) == 95
    assert clamp_compact_trigger_pct(60) == 60
    assert parse_config_toml("compact_trigger_pct = 20\n")?.compact_trigger_pct == 20
    assert parse_config_toml("compact_trigger_pct = 95\n")?.compact_trigger_pct == 95
    assert parse_config_toml("compact_trigger_pct = 19\n").is_err()
    assert parse_config_toml("compact_trigger_pct = 96\n").is_err()
    assert parse_config_toml("compact_trigger_pct = 0\n").is_err()
    assert parse_config_toml("compact_trigger_pct = 100\n").is_err()
    let dflt = empty_mage_config()
    assert compact_trigger_pct_in_range(dflt.compact_trigger_pct)
}

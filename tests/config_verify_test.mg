import ../src/adapters
import ../src/billing
import ../src/budget
import ../src/config
import ../src/coordinator
import ../src/loop_guard
import ../src/main
import ../src/oracle
import ../src/provider
import ../src/refinery
import ../src/review
import ../src/tools
import ../src/trace
import ../src/verify
import ../src/wal
import ../src/watchdog
import ./support/promotion
import ./support/worker
import ./support/workflow

test "parse full multi route toml with roles and custom overrides" {
    let raw = r#"
default_verify_cmd = "magic check src/main.mg"
max_workers = 3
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

test "peer review JSON verdict parsing, markdown fence extraction, and 12KB diff bounding" {
    let v_ok = parse_peer_review_verdict(r#"{"verdict":"approve","reason":"Clean surgical fix","issues":[]}"#)?
    assert v_ok.approve and v_ok.verdict == "approve" and v_ok.issues.len() == 0

    let fenced = "Here is my review:\n```json\n{\"verdict\": \"REJECT\", \"reason\": \"Swallows errors\", \"issues\": [\"Ignores Err(_) in parse\", \"Removed assertion in test\"]}\n```\n"
    let v_rej = parse_peer_review_verdict(fenced)?
    assert not v_rej.approve
    assert v_rej.verdict == "reject"
    assert v_rej.reason == "Swallows errors"
    assert v_rej.issues.len() == 2
    assert v_rej.issues[0].contains("Ignores Err(_)")

    let fb = format_review_feedback_prompt(1, v_rej)
    assert fb.contains("REJECTED")
    assert fb.contains("1. Ignores Err(_)")
    assert fb.contains("2. Removed assertion in test")

    assert parse_peer_review_verdict("{\"verdict\":\"maybe\",\"reason\":\"dunno\",\"issues\":[]}").is_err()
    assert parse_peer_review_verdict("not json at all").is_err()

    let big_diff = "A".repeat(20000)
    let bounded = bound_diff_for_review(big_diff, 12288)
    assert bounded.len() < 12400
    assert bounded.contains("truncated at 12KB")
}

test "monotonic oracle acceptance, regression rejection, contract-owner enforcement, and checkpoint logic" with fs, rand, exec {
    assert oracle_accept_merge(1, 2, 2, 2, 0, 0, 1, 1, 1, 1, 0)
    assert not oracle_accept_merge(1, 1, 2, 2, 0, 0, 1, 1, 1, 1, 0)
    assert oracle_accept_merge(1, 1, 2, 2, 0, 1, 1, 1, 1, 1, 0)
    assert not oracle_accept_merge(1, 2, 2, 2, 0, 0, 1, 1, 1, 1, 1)
    assert not oracle_accept_merge(1, 2, 2, 2, 0, 0, 2, 1, 2, 2, 0)
    assert not oracle_accept_merge(1, 2, 4, 2, 0, 0, 1, 1, 1, 1, 0)
    assert not oracle_accept_merge(1, 2, 2, 2, 0, 0, 0, 0, 8, 0, 0)
    assert oracle_is_complete(2, 2, 1, 1)
    assert not oracle_is_complete(1, 2, 1, 1)
    assert not oracle_is_complete(2, 2, 0, 1)
    assert oracle_is_complete(2, 2, 0, 0)

    let raw_or = "running suite...\n{\"score\":1,\"total\":2,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[{\"id\":\"c1\",\"summary\":\"Fix f2\",\"files\":[\"src/types.mg\",\"src/a.mg\"],\"diff_excerpt\":\"-1\\n+2\",\"allow_contract_edit\":true},{\"id\":\"c2\",\"summary\":\"Fix f3\",\"files\":[\"src/types.mg\",\"src/b.mg\"],\"diff_excerpt\":\"\",\"allow_contract_edit\":true}]}\n"
    let rep = parse_oracle_report(raw_or)?
    assert rep.score == 1 and rep.total == 2 and rep.holdout_score == 1 and rep.clusters.len() == 2

    let enforced = enforce_single_contract_owner(rep.clusters)
    assert enforced.len() == 2
    assert enforced[0].allow_contract_edit and enforced[0].files.len() == 2
    assert not enforced[1].allow_contract_edit and enforced[1].files.len() == 1 and enforced[1].files[0] == "src/b.mg"

    let rep_reg = parse_oracle_report(r#"{"score":2,"total":2,"holdout_score":1,"holdout_total":1,"passing_fixtures":["f2","f3"]}"#)?
    assert compute_effective_regressions(rep, rep_reg) == 1

    assert parse_test_pass_count("magic test result: 17 passed, 1 failed across 1 files") == 17
    assert parse_test_pass_count("passed=5 failed=0") == 5
    assert parse_test_pass_count("no tests here") == -1

    assert is_better_checkpoint(-1, false, 0, 17, false, 1)
    assert not is_better_checkpoint(17, true, 2, 15, true, 3)
    assert is_better_checkpoint(17, false, 1, 17, true, 2)

    let dir = f"/tmp/mage_test_cp_{rand_u64()}"
    fs_mkdir_all(f"{dir}/.mage")?
    let bcp = BestCheckpoint(
        best_turn: 9,
        best_mutations: 4,
        best_test_pass_count: 17,
        best_check_ok: true,
        best_commit_sha: "abc123def456",
        updated_at_ms: 9999
    )
    save_best_checkpoint(f"{dir}/.mage/best_checkpoint.json", bcp)?
    let loaded = load_best_checkpoint(f"{dir}/.mage/best_checkpoint.json")?
    assert loaded.best_turn == 9 and loaded.best_test_pass_count == 17 and loaded.best_commit_sha == "abc123def456"

    save_checkpoint(f"{dir}/.mage/checkpoint.json", HandoffCheckpoint(
        task: "Fix inspect",
        workdir: dir,
        turns_used: 12,
        spent_cents: 5,
        completed: ["step_1:read", "step_2:edit"],
        failed_attempts: ["step_12:run:1 test failed"],
        next_action: "inspect_checkpoint_and_resume"
    ))?
    let rctx = build_resume_context(dir)
    assert rctx.contains("RESUMED WORKTREE CONTEXT")
    assert rctx.contains("tests_passed=17")
    assert rctx.contains("abc123def456")
    assert rctx.contains("Prior turns used: 12")
}

test "e2e repair incomplete holdout keeps ok false even when visible score is 100 pct" with capture_io, fs, net, exec, env, fake_clock(30000), async, rand {
    let dir = f"/tmp/mage_e2e_repair_holdout_{rand_u64()}"
    let _ = e2e_init_repo(dir, "val.txt", "ok\n")?
    let oracle_script = f"/tmp/mage_e2e_oracle_holdout_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nprintf '%s\\n' '{\"score\":2,\"total\":2,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[\"f1\",\"f2\"],\"clusters\":[]}'\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let summary = run_repair_core(
        dir,
        oracle_script,
        "http://127.0.0.1:1/v1/chat/completions",
        "test-key",
        "gpt-4o-mini",
        2,
        1,
        1,
        1,
        4,
        4096,
        500000,
        10000,
        false,
        60000,
        [],
        "true",
        ""
    )?
    assert not summary.ok
    assert summary.final_score == 2
    assert summary.total == 2
    assert summary.final_holdout_score == 0
    assert summary.holdout_total == 1
    assert summary.stop_reason == "holdout_incomplete"
}

test "strict peer review rejects missing verdict and refuses silent approval on partial >48KB diff, plus OpenRouter exclusions and 400-line read" with fs, exec, rand, fake_clock(50000) {
    assert parse_peer_review_verdict("{\"reason\":\"looks fine\"}").is_err()
    assert parse_peer_review_verdict("{\"verdict\":\"maybe\",\"reason\":\"hmm\"}").is_err()
    assert parse_peer_review_verdict("{\"verdict\":true,\"reason\":\"hmm\"}").is_err()
    let full_ok = parse_peer_review_verdict_ex("{\"verdict\":\"approve\",\"reason\":\"clean\",\"issues\":[]}", false)?
    assert full_ok.approve
    assert not full_ok.partial_review
    let partial = parse_peer_review_verdict_ex("{\"verdict\":\"approve\",\"reason\":\"looks ok\",\"issues\":[]}", true)?
    assert not partial.approve
    assert partial.partial_review
    assert partial.verdict == "partial_review"
    assert partial.reason.contains("partial_review")

    let wd = watchdog_new(50000, 1, ["DeepInfra"], 90000, 60000)
    let _ = watchdog_record_route_err(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", "http_status_503", 50010)
    let _ = watchdog_record_route_err(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", "http_status_503", 50020)
    let _ = watchdog_record_route_err(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", "http_status_503", 50030)
    assert watchdog_is_route_excluded(wd, "openrouter", "openrouter", "deepseek/deepseek-chat", 50040)
    let bare = watchdog_get_openrouter_ignored_providers(wd, 50040)
    assert bare.len() == 1
    assert bare[0] == "DeepInfra"

    let or_route = ModelRoute(
        name: "or",
        protocol: "openrouter",
        provider: "openrouter",
        model: "deepseek/deepseek-chat",
        base_url: "https://openrouter.ai/api/v1/chat/completions",
        api_key_env: "OPENROUTER_API_KEY",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 5000
    )
    let req_ignore = TurnRequest(
        system_prompt: "sys",
        messages: [CanonicalMessage(role: "user", content: "hi", tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: 1024,
        timeout_ms: 5000,
        stream: false,
        provider_ignore: ["DeepInfra", "openrouter|openrouter|deepseek/deepseek-chat", "route::model"],
        workdir: "."
    )
    let or_body = build_adapter_request_body(or_route, req_ignore)?
    assert or_body.contains("\"ignore\":[\"DeepInfra\"]")
    assert not or_body.contains("openrouter|")
    assert not or_body.contains("route::model")

    let dir = f"/tmp/mage_e2e_read400_{rand_u64()}"
    fs_mkdir_all(dir)?
    let sb = StrBuf.new(8192)
    let mut ln: i64 = 1
    while ln <= 500 {
        sb.push(f"line_{ln}\n")
        ln += 1
    }
    fs_write_text(f"{dir}/big.txt", sb.to_str())?
    let read_out = tool_read(dir, "big.txt", 1, 0)?
    assert read_out.contains("lines=1-400/500")
    assert read_out.contains("line_400")
    assert not read_out.contains("line_401")

    let mut jreg = job_registry_new(f"{dir}/jobs")
    let j = job_start(mut jreg, "i=0; while [ $i -lt 5000 ]; do echo \"log_row_$i\"; i=$((i+1)); done", dir, 30000)?
    let mut jdone = false
    let mut polls: i64 = 0
    while polls < 200 and not jdone {
        let js = job_status(mut jreg, j.id)?
        if js.status == JobStatus.Exited {
            jdone = true
        } else {
            let _ = exec_run("/bin/sleep", ["0.01"], "", 1000)
        }
        polls += 1
    }
    assert jdone
    let tail_out = job_logs(jreg, j.id, 3, 256)?
    assert tail_out.contains("log_row_4999")
    assert tail_out.contains("log_row_4998")
    assert tail_out.len() <= 256
}

test "oracle rejects shrinking holdout_total (8->0), shrinking total, and zero/omitted total" with capture_io, fs, net, exec, env, fake_clock(81000), async, rand {
    assert not oracle_accept_merge(1, 2, 10, 10, 0, 0, 0, 0, 8, 0, 0)
    assert not oracle_accept_merge(1, 2, 10, 5, 0, 0, 2, 2, 8, 8, 0)
    assert not oracle_accept_merge(0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    assert oracle_accept_merge(1, 2, 10, 10, 0, 0, 4, 4, 8, 8, 0)
    assert parse_oracle_report(r#"{"score":0,"total":0}"#).is_err()
    assert parse_oracle_report(r#"{"score":1}"#).is_err()

    let dir = f"/tmp/mage_e2e_workflow_shrink_holdout_{rand_u64()}"
    let base_sha = e2e_init_repo(dir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_workflow_oracle_shrink_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nif grep -q fixed val.txt; then\n  printf '%s\\n' '{\"score\":1,\"total\":2,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}'\nelse\n  printf '%s\\n' '{\"score\":0,\"total\":2,\"holdout_score\":0,\"holdout_total\":8,\"passing_fixtures\":[],\"clusters\":[{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}]}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let url = f"http://127.0.0.1:{port}/v1/chat/completions"
    let ch: chan<i64> = chan(1)
    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv, "val.txt", "fixed\n", ch)
        rep_res = run_repair_core(dir, oracle_script, url, "k", "gpt-4o-mini", 2, 1, 1, 1, 6, 4096, 500000, 10000, false, 60000, [], "true", "")
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let _ = recv(ch)
    let summary = rep_res?
    assert not summary.ok
    assert summary.waves.len() == 1
    assert summary.waves[0].merges_ok == 0
    assert summary.waves[0].reports[0].failure_phase == "oracle_rejected"
    assert summary.waves[0].reports[0].error_msg.contains("denominator_shrunk")
    assert e2e_git_ok(dir, ["rev-parse", f"refs/heads/{summary.base_branch}"])? == base_sha
}

test "delegated branch peer review runs BEFORE promotion and blocks unapproved merge, and repair uses configured reviewer route via complete_route" with capture_io, fs, net, exec, env, fake_clock(83000), async, rand {
    let dir = f"/tmp/mage_e2e_workflow_del_rev_{rand_u64()}"
    let base_sha = e2e_init_repo(dir, "base.txt", "base\n")?

    let srv_w = http_listen("127.0.0.1:0")?
    defer http_close(srv_w)
    let pw = http_local_port(srv_w)?
    let srv_r = http_listen("127.0.0.1:0")?
    defer http_close(srv_r)
    let pr = http_local_port(srv_r)?

    let toml_cfg = f"max_workers = 2\n[routes.work_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4o-mini\"\nbase_url = \"http://127.0.0.1:{pw}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[routes.rev_r]\nprotocol = \"openai_chat\"\nprovider = \"openai\"\nmodel = \"gpt-4.1\"\nbase_url = \"http://127.0.0.1:{pr}/v1/chat/completions\"\nbilling_mode = \"api_metered\"\n[roles]\ndefault = \"work_r\"\nworker = \"work_r\"\nreviewer = \"rev_r\"\n"
    let cfg = parse_config_toml(toml_cfg)?
    let worker_r = resolve_role_route(cfg, "worker", "")
    let plan = build_execution_plan("delegate a.txt", ["a.txt", "b.txt"], 2, "swarm", false)
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let ch_w: chan<i64> = chan(1)
    let ch_r: chan<i64> = chan(1)
    let mut res_del: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_delegate_worker_server(srv_w, ch_w)
        spawn mock_reject_reviewer_server(srv_r, ch_r)
        res_del = execute_session_prompt_ex("delegate a.txt", dir, cfg, worker_r, "k", discover_verify_plan(dir, "true"), false, plan, 2, 8, 5000000, 75, "", [], mut jreg, true)
        let _ = http_get(f"http://127.0.0.1:{pw}/shutdown")
        let _ = http_get(f"http://127.0.0.1:{pr}/shutdown")
    }
    let _ = recv(ch_w)
    let rev_hits = recv(ch_r)
    let (sum_del, rr_del, _) = res_del?
    assert rev_hits == 1
    assert rr_del.delegated_tasks_total == 1
    assert rr_del.delegated_tasks_merged == 0
    assert sum_del.tasks_merged == 0
    assert e2e_git_ok(dir, ["rev-parse", "HEAD"])? == base_sha
    assert not fs_exists(f"{dir}/a.txt")?

    let rdir = f"/tmp/mage_e2e_workflow_rep_revroute_{rand_u64()}"
    let rbase = e2e_init_repo(rdir, "val.txt", "broken\n")?
    let oracle_script = f"/tmp/mage_e2e_workflow_oracle_revr_{rand_u64()}.sh"
    let script_body = "#!/bin/sh\nif grep -q fixed val.txt; then\n  printf '%s\\n' '{\"score\":1,\"total\":1,\"holdout_score\":1,\"holdout_total\":1,\"passing_fixtures\":[\"f1\"],\"clusters\":[]}'\nelse\n  printf '%s\\n' '{\"score\":0,\"total\":1,\"holdout_score\":0,\"holdout_total\":1,\"passing_fixtures\":[],\"clusters\":[{\"id\":\"c1\",\"summary\":\"fix val.txt\",\"files\":[\"val.txt\"]}]}'\nfi\n"
    fs_write_text(oracle_script, script_body)?
    fs_chmod(oracle_script, 493)?

    let srv_rw = http_listen("127.0.0.1:0")?
    defer http_close(srv_rw)
    let prw = http_local_port(srv_rw)?
    let srv_rr = http_listen("127.0.0.1:0")?
    defer http_close(srv_rr)
    let prr = http_local_port(srv_rr)?

    let w_route = ModelRoute(
        name: "work_oai",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{prw}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let r_route = ModelRoute(
        name: "rev_anth",
        protocol: "anthropic_messages",
        provider: "anthropic",
        model: "claude-sonnet-4",
        base_url: f"http://127.0.0.1:{prr}/v1/messages",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let ch_rw: chan<i64> = chan(1)
    let ch_rr: chan<str> = chan(1)
    let mut rep_res: Result<RepairRunSummary, str> = Err("uninit")
    scope {
        spawn mock_repair_edit_server(srv_rw, "val.txt", "fixed\n", ch_rw)
        spawn mock_anthropic_approve_reviewer_server(srv_rr, ch_rr)
        rep_res = run_repair_core_with_routes(rdir, oracle_script, w_route, r_route, "k", 2, 1, 1, 1, 6, 1024, 500000, 10000, true, 60000, [], "true", "")
        let _ = http_get(f"http://127.0.0.1:{prw}/shutdown")
        let _ = http_get(f"http://127.0.0.1:{prr}/shutdown")
    }
    let _ = recv(ch_rw)
    let rr_rep = recv(ch_rr)
    let rsum = rep_res?
    assert rsum.ok
    assert rr_rep == "hits=1 anth=true"
    assert rsum.waves[0].reports[0].peer_review_verdict == "approve"
    assert e2e_git_ok(rdir, ["rev-parse", f"refs/heads/{rsum.base_branch}"])? != rbase
}

test "truncated peer review stop_reason rejected, content hashing covers >256 files and same-length binary edits in git and non-git, and over-limit context aborts cleanly" with fs, net, exec, env, fake_clock(84000), async, rand {
    let gdir = f"/tmp/mage_e2e_workflow_trunc_rev_{rand_u64()}"
    let gbase = e2e_init_repo(gdir, "a.txt", "v1\n")?
    fs_write_text(f"{gdir}/a.txt", "v2\n")?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<i64> = chan(1)
    let rev_r = ModelRoute(
        name: "rev_trunc",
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
    let coord = coordinator_new(5000000, 10, 1, 1, 1)?
    let wd = watchdog_new(84000, 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "t_trunc_rev", 84000)?
    let mut rev_res = peer_review_error_outcome("uninit", 0, true, 0, 0)
    scope {
        spawn mock_truncated_approve_reviewer_server(srv, ch)
        rev_res = run_peer_review_check_route("t1", "rev-1", 1, rev_r, "k", gdir, gbase, "update a.txt", ["a.txt"], 10000, coord, wd, tr)
    }
    let _ = recv(ch)
    assert not rev_res.ok
    assert rev_res.error_msg.contains("peer_review_truncated")
    assert rev_res.cost_micro_usd > 0

    let ngdir = f"/tmp/mage_e2e_workflow_nogit_hash_{rand_u64()}"
    fs_mkdir_all(ngdir)?
    let mut fi: i64 = 0
    while fi < 270 {
        fs_write_text(f"{ngdir}/f_{fi}.txt", f"body_{fi}\n")?
        fi += 1
    }
    let bin_a: [u8] = [0, 255, 130, 42]
    let bin_b: [u8] = [0, 255, 130, 43]
    fs_write_bytes(f"{ngdir}/blob.bin", bin_a)?
    let (_, nh1) = capture_worktree_rev(ngdir, false, 0)
    fs_write_text(f"{ngdir}/f_269.txt", "body_269_changed\n")?
    let (_, nh2) = capture_worktree_rev(ngdir, false, 0)
    assert nh1 != nh2
    fs_write_bytes(f"{ngdir}/blob.bin", bin_b)?
    let (_, nh3) = capture_worktree_rev(ngdir, false, 0)
    assert nh2 != nh3

    let gbdir = f"/tmp/mage_e2e_workflow_git_bin_{rand_u64()}"
    let _ = e2e_init_repo(gbdir, "README.md", "hi\n")?
    fs_write_bytes(f"{gbdir}/tracked.bin", bin_a)?
    let _ = e2e_git_ok(gbdir, ["add", "tracked.bin"])?
    let _ = e2e_git_ok(gbdir, ["commit", "-m", "add tracked bin"])?
    fs_write_bytes(f"{gbdir}/tracked.bin", bin_b)?
    let (_, gh1) = capture_worktree_rev(gbdir, true, 0)
    let bin_c: [u8] = [0, 255, 130, 44]
    fs_write_bytes(f"{gbdir}/tracked.bin", bin_c)?
    let (_, gh2) = capture_worktree_rev(gbdir, true, 0)
    assert gh1 != gh2
    fs_write_bytes(f"{gbdir}/untracked.bin", bin_a)?
    let (_, gh3) = capture_worktree_rev(gbdir, true, 0)
    fs_write_bytes(f"{gbdir}/untracked.bin", bin_b)?
    let (_, gh4) = capture_worktree_rev(gbdir, true, 0)
    assert gh3 != gh4

    let huge_prompt = "X".repeat(530000)
    let ov_route = ModelRoute(
        name: "ov",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: "http://127.0.0.1:1/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 200000,
        timeout_ms: 5000
    )
    let coord_ov = coordinator_new(5000000, 10, 1, 1, 1)?
    let wd_ov = watchdog_new(84000, 1, [], 90000, 180000)
    let tr_ov = trace_new_with_run_id("", "t_ov_ctx", 84000)?
    let (rr_ov, _) = run_agent_worker_route("t_ov", "w1", ov_route, "k", ngdir, "", [], true, false, false, "", 1, huge_prompt, [], 3, 75, coord_ov, wd_ov, tr_ov)?
    assert rr_ov.status.starts_with("context_limit_exceeded:")
    assert rr_ov.turns == 1
}

test "mixed delegation plus direct parent edit still runs final peer review while delegation-only skips redundant final review" with fs, net, exec, env, fake_clock(94000), async, rand {
    let dir_mix = f"/tmp/mage_e2e_workflow_p14_mix_{rand_u64()}"
    let _ = e2e_init_repo(dir_mix, "README.md", "hi\n")?
    let srv_mix = http_listen("127.0.0.1:0")?
    defer http_close(srv_mix)
    let pm = http_local_port(srv_mix)?
    let ch_mix: chan<str> = chan(1)
    let r_mix = ModelRoute(
        name: "mix",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{pm}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let mut cfg_mix = empty_mage_config()
    cfg_mix.routes.set("mix", r_mix)
    cfg_mix.roles = RoleRoutes(default_route: "mix", planner: "", worker: "mix", reviewer: "mix", fast: "", overrides: {})
    let plan_mix = build_execution_plan("Delegate sub.txt then edit parent", [], 2, "swarm", false)
    let mut jreg_mix = job_registry_new(f"{dir_mix}/.mage/jobs")
    let mut res_mix: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_mixed_delegate_parent_edit_server(srv_mix, true, ch_mix)
        res_mix = execute_session_prompt_ex("Delegate sub.txt then edit parent", dir_mix, cfg_mix, r_mix, "k", discover_verify_plan(dir_mix, "test -s README.md"), false, plan_mix, 2, 6, 5000000, 75, "", [], mut jreg_mix, true)
        let _ = http_get(f"http://127.0.0.1:{pm}/shutdown")
    }
    let rep_mix = recv(ch_mix)
    let (sum_mix, rr_mix, _) = res_mix?
    assert rr_mix.delegated_tasks_total == 1
    assert rr_mix.direct_mutations == 1
    assert rep_mix == "rev_hits=2 saw_parent_sneak=true"
    assert sum_mix.outcome == SessionOutcome.Failed
    assert sum_mix.summary.contains("peer_review:reject")

    let dir_pure = f"/tmp/mage_e2e_workflow_p14_pure_{rand_u64()}"
    let _ = e2e_init_repo(dir_pure, "README.md", "hi\n")?
    let srv_pure = http_listen("127.0.0.1:0")?
    defer http_close(srv_pure)
    let pp = http_local_port(srv_pure)?
    let ch_pure: chan<str> = chan(1)
    let r_pure = ModelRoute(
        name: "pure",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: f"http://127.0.0.1:{pp}/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 1024,
        timeout_ms: 15000
    )
    let mut cfg_pure = empty_mage_config()
    cfg_pure.routes.set("pure", r_pure)
    cfg_pure.roles = RoleRoutes(default_route: "pure", planner: "", worker: "pure", reviewer: "pure", fast: "", overrides: {})
    let plan_pure = build_execution_plan("Delegate sub.txt only", [], 2, "swarm", false)
    let mut jreg_pure = job_registry_new(f"{dir_pure}/.mage/jobs")
    let mut res_pure: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_mixed_delegate_parent_edit_server(srv_pure, false, ch_pure)
        res_pure = execute_session_prompt_ex("Delegate sub.txt only", dir_pure, cfg_pure, r_pure, "k", discover_verify_plan(dir_pure, "test -s README.md"), false, plan_pure, 2, 6, 5000000, 75, "", [], mut jreg_pure, true)
        let _ = http_get(f"http://127.0.0.1:{pp}/shutdown")
    }
    let rep_pure = recv(ch_pure)
    let (sum_pure, rr_pure, _) = res_pure?
    assert rr_pure.delegated_tasks_total == 1
    assert rr_pure.direct_mutations == 0
    assert rep_pure == "rev_hits=1 saw_parent_sneak=false"
    assert sum_pure.outcome == SessionOutcome.Completed
}

test "rev_error never matches evidence, peer review fails closed on git error, and noop write in same batch does not unlock progress_guard" with capture_io, fs, net, exec, env, fake_clock(99000), async, rand {
    let bad_ev = RevisionEvidence(
        task_id: "t1",
        tree_sha: "rev_error:git_status_failed",
        head_sha: "rev_error",
        verify_cmd: "magic test",
        verify_status: "passed",
        verify_passed: true,
        verify_exit_code: 0,
        checked_at_ms: 99000
    )
    assert not evidence_matches_rev(bad_ev, "rev_error", "rev_error:git_status_failed")

    let broken_dir = f"/tmp/mage_e2e_workflow_nogit_{rand_u64()}"
    fs_mkdir_all(broken_dir)?
    let coord = coordinator_new(100000, 10, 1, 1, 1)?
    let wd = watchdog_new(99000, 1, [], 90000, 180000)
    let tr = trace_new_with_run_id("", "t_workflow_nogit", 99000)?
    let dummy_route = ModelRoute(
        name: "r",
        protocol: "openai_chat",
        provider: "openai",
        model: "gpt-4o-mini",
        base_url: "http://127.0.0.1:9/v1/chat/completions",
        api_key_env: "",
        billing_mode: "api_metered",
        cli_bin: "",
        max_tokens: 256,
        timeout_ms: 5000
    )
    let rv_err = run_peer_review_check_route("t1", "w1", 1, dummy_route, "k", broken_dir, "", "check", [], 5000, coord, wd, tr)
    assert not rv_err.ok
    assert rv_err.error_msg.contains("git")

    let dir = f"/tmp/mage_e2e_workflow_batch_noop_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/a.txt", "same\n")?
    let mut revs: Map<str, str> = {}
    let _ = preload_owned_files(dir, ["a.txt"], mut revs)
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let batch_calls = [
        ToolCall(id: "c1", name: "write", input_json: "{\"path\":\"a.txt\",\"content\":\"same\\n\"}"),
        ToolCall(id: "c2", name: "run", input_json: "{\"cmd\":\"echo\",\"args\":[\"bypass\"]}")
    ]
    let outs = execute_tool_batch_with_jobs(dir, f"{dir}/.mage/spill", 6, batch_calls, ["a.txt"], false, coord, mut revs, mut jreg, true, false, 0, 6)
    assert outs.len() == 2
    assert outs[0].ok
    assert outs[0].output.contains("noop_write=true")
    assert not outs[1].ok
    assert outs[1].output.contains("progress_guard")
}

test "parent background job file created before delegation cannot escape final session review" with capture_io, fs, net, exec, env, fake_clock(99200), async, rand {
    let dir = f"/tmp/mage_e2e_workflow_bg_del_{rand_u64()}"
    let _ = e2e_init_repo(dir, "README.md", "hi\n")?
    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let ch: chan<str> = chan(1)
    let r = ModelRoute(
        name: "bg",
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
    let mut cfg = empty_mage_config()
    cfg.routes.set("bg", r)
    cfg.roles = RoleRoutes(default_route: "bg", planner: "", worker: "bg", reviewer: "bg", fast: "", overrides: {})
    let plan = build_execution_plan("Start bg job then delegate", [], 2, "swarm", false)
    let mut jreg = job_registry_new(f"{dir}/.mage/jobs")
    let mut res: Result<(SessionSummary, RunResult, [CanonicalMessage]), str> = Err("uninit")
    scope {
        spawn mock_workflow_bg_job_delegate_server(srv, ch)
        res = execute_session_prompt_ex("Start bg job then delegate", dir, cfg, r, "k", discover_verify_plan(dir, "test -s README.md"), false, plan, 2, 6, 5000000, 75, "", [], mut jreg, true)
        let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
    }
    let rep = recv(ch)
    let (sum, rr, _) = res?
    assert rr.delegated_tasks_total == 1
    assert rr.direct_mutations >= 1
    assert rep == "rev_hits=2 saw_bg_file=true"
    assert sum.outcome == SessionOutcome.Failed
    assert sum.summary.contains("peer_review:reject")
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

priv fn config_case(route: str, kind: str) -> Result<void, str> needs { fs, exec, net, env, async, rand } {
    let root = f"/tmp/scenario_verify_{rand_u64()}"
    defer fixture_dispose(root)
    let owned = ["old.txt"]
    let mut setup = ""
    let mut recipe = "\"allow_unverified\":false,"
    let mut cli = ""
    let mut selected = "project"
    let mut passes = false
    let mut invalid = false
    let mut automatic = true
    let mut opted_out = false
    let project = "echo project >> " + root + "/log && grep -qx before old.txt"
    let mut config = f"default_verify_cmd = \"{project}\"\n"
    let weak = f"echo weak >> {root}/log && test -s old.txt"
    let strong = f"echo strong >> {root}/log && grep -qx before old.txt"
    if kind == "invalid_limit" or kind == "broken_override" or kind == "broken_optout" {
        config += "max_workers = 0\n"
        invalid = true
        automatic = kind != "invalid_limit"
        if kind == "broken_override" { cli = weak }
        if kind == "broken_optout" { recipe = "\"allow_unverified\":true," }
    } else if kind == "malformed" {
        config += "[roles\n"
        invalid = true
    } else if kind == "unterminated" {
        config = "default_verify_cmd = \"grep before old.txt\n"
        invalid = true
    } else if kind == "blank" {
        config = "[defaults]\ndefault_verify_cmd = '   '\n"
        invalid = true
    } else if kind == "boolean" {
        config = "default_verify_cmd = true\n"
        invalid = true
    } else if kind == "duplicate" {
        config += f"default_verify_cmd = \"{weak}\"\n"
        invalid = true
    } else if kind == "unreadable" or kind == "directory" or kind == "preferred_bad" {
        invalid = true
    } else if kind == "project" {
        automatic = false
    } else if kind == "nested" {
        selected = "nested"
    } else if kind == "cli" {
        cli = weak
        selected = "weak"
        passes = true
        if route == "team" { recipe += f"\"verify_cmd\":{json_escape(strong)}," }
    } else if kind == "cli_reject" {
        cli = strong
        selected = "strong"
        config = f"default_verify_cmd = \"{weak}\"\n"
        if route == "team" { recipe += f"\"verify_cmd\":{json_escape(weak)}," }
    } else if kind == "recipe" {
        recipe += f"\"verify_cmd\":{json_escape(weak)},"
        selected = "weak"
        passes = true
    } else if kind == "recipe_reject" or kind == "blank_cli" {
        config = f"default_verify_cmd = \"{weak}\"\n"
        recipe += f"\"verify_cmd\":{json_escape(strong)},"
        if kind == "blank_cli" { cli = "  " }
        selected = "strong"
    } else if kind == "auto" or kind == "auto_pass" {
        config = ""
        selected = "auto"
        passes = kind == "auto_pass"
    } else if kind == "optout_project" {
        recipe = "\"allow_unverified\":true,"
        automatic = false
    } else if kind == "no_plan" or kind == "opt_in" or kind == "no_direct" or kind == "only_oracle" {
        config = ""
        automatic = false
        selected = ""
        opted_out = kind == "opt_in"
        passes = opted_out or kind == "no_direct" or kind == "only_oracle"
        if opted_out { recipe = "\"allow_unverified\":true," }
    } else if kind == "missing_tool" {
        config = f"default_verify_cmd = \"echo missing >> {root}/log && scenario_missing_command\"\n"
        selected = "missing"
    } else if kind == "explicit_optout" {
        recipe = f"\"allow_unverified\":true,\"verify_cmd\":{json_escape(strong)},"
        selected = "strong"
    } else if kind == "missing_config" {
        config = ""
        invalid = true
    } else if kind == "user_project" {
        automatic = false
    } else if kind == "user" {
        config = ""
        selected = "strong"
    } else if kind == "project_over_auto" {
        config = f"[mage]\ndefault_verify_cmd = '{project}'\n"
    } else {
        return Err(kind)
    }
    if kind == "directory" {
        setup = "mkdir mage.toml\n"
    } else if config != "" {
        setup = "cat >mage.toml <<'ENDCFG'\n" + config + "ENDCFG\n"
    }
    if kind == "nested" or kind == "preferred_bad" {
        let value = if kind == "nested" { f"default_verify_cmd = \"echo nested >> {root}/log && grep -qx before old.txt\"" } else { "[routes.bad" }
        setup += f"mkdir -p .mage\nprintf '%s\\n' '{value}' >.mage/config.toml\ngit add -f .mage/config.toml\n"
    }
    if automatic {
        let wanted = if kind == "auto" { "before" } else { "after" }
        setup += f"touch setup.py\ncat >test_policy.py <<'ENDPY'\nimport unittest\nfrom pathlib import Path\nclass Policy(unittest.TestCase):\n    def test_value(self):\n        with open('{root}/log','a') as log:\n            print('auto',file=log)\n        self.assertEqual(Path('old.txt').read_text().strip(),'{wanted}')\nENDPY\n"
    }
    let dir = fixture_init_fixture(root, setup)?
    if kind == "unreadable" {
        fs_chmod(f"{dir}/mage.toml", 0)?
        assert fs_read_text(f"{dir}/mage.toml").is_err()
    }
    if kind == "invalid_limit" {
        assert load_mage_config_with_user(dir, "").is_err()
        let _ = fixture_checked(dir, "grep -qx before old.txt")?
    }
    fixture_oracle_script(root, "grep -qx after old.txt", owned)?
    let mut args = fixture_worker_args(root, dir, route, owned, 2, recipe)?
    if cli != "" {
        args.push("--verify-cmd")
        args.push(cli)
    }
    if kind == "user" or kind == "user_project" or kind == "missing_config" {
        let path = f"{root}/user.toml"
        if kind != "missing_config" {
            let command = if kind == "user" { strong } else { weak }
            fs_write_text(path, f"default_verify_cmd = \"{command}\"\n")?
        }
        args.push("--config")
        args.push(path)
    }
    args.push("--trace")
    args.push(f"{root}/trace")
    let mut replies: [str] = []
    if route == "swarm" { replies.push(fixture_delegated(owned)) }
    replies.push(fixture_batch([fixture_run_call("r", "echo after >old.txt")]))
    replies.push(fixture_submit_reply())
    if route == "swarm" { replies.push(fixture_submit_reply()) }
    let r = invoke(root, args, replies, "0022", r#"exec ./mage "$@""#, "20")?
    if kind == "unreadable" { fs_chmod(f"{dir}/mage.toml", 384)? }
    if invalid or kind == "no_plan" {
        assert r.code != 0
        assert r.calls == 0 or (kind == "no_plan" and route == "swarm" and r.calls == 1)
        let why = (r.err + r.out).to_lower()
        assert why.contains("config") or why.contains("toml") or why.contains("verif") or why.contains("max_workers")
        assert not fs_exists(f"{root}/log")?
        assert not fs_exists(f"{root}/oracle.log")?
        assert fixture_checked(dir, "git worktree list --porcelain | grep -c '^worktree '")? == "1"
        fixture_unchanged(dir)?
        return Ok()
    }
    assert r.calls >= 2
    assert fs_read_text(f"{root}/trace")?.contains("\"tool\":\"submit\"")
    if selected == "" {
        if kind == "no_direct" { assert json_get_str(r.out.trim(), "verify_status")? == "no_verifier" }
        if kind == "only_oracle" { assert fs_read_text(f"{root}/oracle.log")?.trim().lines().len() >= 2 }
        assert not fs_exists(f"{root}/log")?
    } else {
        let log = fs_read_text(f"{root}/log")?.trim()
        assert log != ""
        for entry in log.lines() { assert entry == selected }
    }
    assert (r.code == 0) == passes
    if route == "direct" {
        assert fixture_checked(dir, "git rev-parse HEAD")? == fixture_checked(dir, "git rev-parse base")?
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        if not passes { assert not r.out.contains("\"outcome\":\"Completed\"") }
    } else if passes {
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert fixture_checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
    } else {
        fixture_unchanged(dir)?
        assert fs_read_text(f"{dir}/old.txt")? == "before\n"
    }
    return Ok()
}

test "team stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("team", "invalid_limit")?
}

test "team rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("team", "malformed")?
    config_case("team", "unterminated")?
}

test "team rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("team", "boolean")?
    config_case("team", "blank")?
    config_case("team", "duplicate")?
}

test "team distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("team", "unreadable")?
    config_case("team", "directory")?
}

test "team respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("team", "nested")?
    config_case("team", "preferred_bad")?
}

test "team runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("team", "project")?
    config_case("team", "project_over_auto")?
}

test "team uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("team", "cli")?
    config_case("team", "cli_reject")?
}

test "team runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("team", "auto")?
    config_case("team", "auto_pass")?
}

test "team cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("team", "missing_tool")?
}

test "team validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("team", "broken_override")?
}

test "team orders recipe before project including a blank CLI value" with fs, exec, env, net, async, rand {
    config_case("team", "recipe")?
    config_case("team", "recipe_reject")?
    config_case("team", "blank_cli")?
}

test "team distinguishes explicit opt in from an absent gate" with fs, exec, env, net, async, rand {
    config_case("team", "no_plan")?
    config_case("team", "opt_in")?
}

test "team never treats opt in as permission to ignore invalid settings or an explicit verifier" with fs, exec, env, net, async, rand {
    config_case("team", "broken_optout")?
    config_case("team", "explicit_optout")?
}

test "swarm stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("swarm", "invalid_limit")?
}

test "swarm rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("swarm", "malformed")?
    config_case("swarm", "unterminated")?
}

test "swarm rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("swarm", "boolean")?
    config_case("swarm", "blank")?
    config_case("swarm", "duplicate")?
}

test "swarm distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("swarm", "unreadable")?
    config_case("swarm", "directory")?
}

test "swarm respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("swarm", "nested")?
    config_case("swarm", "preferred_bad")?
}

test "swarm runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("swarm", "project")?
    config_case("swarm", "project_over_auto")?
}

test "swarm uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("swarm", "cli")?
    config_case("swarm", "cli_reject")?
}

test "swarm runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("swarm", "auto")?
    config_case("swarm", "auto_pass")?
}

test "swarm cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("swarm", "missing_tool")?
}

test "swarm validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("swarm", "broken_override")?
}

test "swarm resolves user config before discovery and after project" with fs, exec, env, net, async, rand {
    config_case("swarm", "user")?
    config_case("swarm", "user_project")?
}

test "swarm rejects an explicitly named missing config" with fs, exec, env, net, async, rand {
    config_case("swarm", "missing_config")?
}

test "direct stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("direct", "invalid_limit")?
}

test "direct rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("direct", "malformed")?
    config_case("direct", "unterminated")?
}

test "direct rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("direct", "boolean")?
    config_case("direct", "blank")?
    config_case("direct", "duplicate")?
}

test "direct distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("direct", "unreadable")?
    config_case("direct", "directory")?
}

test "direct respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("direct", "nested")?
    config_case("direct", "preferred_bad")?
}

test "direct runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("direct", "project")?
    config_case("direct", "project_over_auto")?
}

test "direct uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("direct", "cli")?
    config_case("direct", "cli_reject")?
}

test "direct runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("direct", "auto")?
    config_case("direct", "auto_pass")?
}

test "direct cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("direct", "missing_tool")?
}

test "direct validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("direct", "broken_override")?
}

test "direct resolves user config before discovery and after project" with fs, exec, env, net, async, rand {
    config_case("direct", "user")?
    config_case("direct", "user_project")?
}

test "direct rejects an explicitly named missing config" with fs, exec, env, net, async, rand {
    config_case("direct", "missing_config")?
}

test "repair stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("repair", "invalid_limit")?
}

test "repair rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("repair", "malformed")?
    config_case("repair", "unterminated")?
}

test "repair rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("repair", "boolean")?
    config_case("repair", "blank")?
    config_case("repair", "duplicate")?
}

test "repair distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("repair", "unreadable")?
    config_case("repair", "directory")?
}

test "repair respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("repair", "nested")?
    config_case("repair", "preferred_bad")?
}

test "repair runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("repair", "project")?
    config_case("repair", "project_over_auto")?
}

test "repair uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("repair", "cli")?
    config_case("repair", "cli_reject")?
}

test "repair runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("repair", "auto")?
    config_case("repair", "auto_pass")?
}

test "repair cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("repair", "missing_tool")?
}

test "repair validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("repair", "broken_override")?
}

test "prompt repair stops before dispatch on an unrelated bad worker limit" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "invalid_limit")?
}

test "prompt repair rejects malformed sections and strings before auto discovery" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "malformed")?
    config_case("prompt_repair", "unterminated")?
}

test "prompt repair rejects invalid verifier values without dispatch" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "boolean")?
    config_case("prompt_repair", "blank")?
    config_case("prompt_repair", "duplicate")?
}

test "prompt repair distinguishes an unreadable config from absence" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "unreadable")?
    config_case("prompt_repair", "directory")?
}

test "prompt repair respects the preferred project file even when malformed" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "nested")?
    config_case("prompt_repair", "preferred_bad")?
}

test "prompt repair runs the project gate with and without an auto plan" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "project")?
    config_case("prompt_repair", "project_over_auto")?
}

test "prompt repair uses the CLI gate in both directions" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "cli")?
    config_case("prompt_repair", "cli_reject")?
}

test "prompt repair runs automatic verification with both outcomes" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "auto")?
    config_case("prompt_repair", "auto_pass")?
}

test "prompt repair cannot retry a missing verifier with a weaker discovered command" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "missing_tool")?
}

test "prompt repair validates active policy even with a CLI override" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "broken_override")?
}

test "prompt repair resolves user config before discovery and after project" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "user")?
    config_case("prompt_repair", "user_project")?
}

test "prompt repair rejects an explicitly named missing config" with fs, exec, env, net, async, rand {
    config_case("prompt_repair", "missing_config")?
}

test "swarm cannot integrate without an effective verifier" with fs, exec, env, net, async, rand {
    config_case("swarm", "no_plan")?
}

test "a direct session without a plan explicitly reports that verification was absent" with fs, exec, env, net, async, rand {
    config_case("direct", "no_direct")?
}

test "repair can use its scoring oracle when there is no separate verifier" with fs, exec, env, net, async, rand {
    config_case("repair", "only_oracle")?
}

test "opt in to missing verification does not suppress an applicable project command" with fs, exec, env, net, async, rand {
    config_case("team", "optout_project")?
}

priv fn scoring(kind: str) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/scenario_score_{rand_u64()}"
    defer fixture_dispose(root)
    let dir = fixture_init_fixture(root, "")?
    let baseline = r#"{"score":1,"total":3,"holdout_score":1,"holdout_total":1,"passing_fixtures":["keep"],"clusters":[{"id":"patch","summary":"Update old","files":["old.txt"]}]}"#
    let good = r#"{"score":3,"total":3,"holdout_score":1,"holdout_total":1,"passing_fixtures":["keep","two","three"]}"#
    let mut candidate = good
    let mut extra = ""
    if kind == "lost" { candidate = good.replace("\"keep\"", "\"different\"") }
    if kind == "holdout" { candidate = good.replace("\"holdout_score\":1", "\"holdout_score\":0") }
    if kind == "total" { candidate = r#"{"score":2,"total":2,"holdout_score":1,"holdout_total":1,"passing_fixtures":["keep","two"]}"# }
    if kind == "reported" { candidate = good.replace("\"score\":3", "\"score\":3,\"regressed_count\":1") }
    if kind == "equal" { candidate = baseline }
    if kind == "bad_json" { candidate = "{\"score\":3" }
    if kind == "nonzero" { extra = "exit 7" }
    if kind == "dirty" { extra = "echo mutated >old.txt" }
    let script = f"if grep -qx after old.txt; then\npwd >>{root}/scored\necho '{candidate}'\n{extra}\nelse\necho '{baseline}'\nfi\n"
    fs_write_text(f"{root}/oracle", script)?
    let mut args = fixture_worker_args(root, dir, "repair", ["old.txt"], 2, "")?
    args.push("--verify-cmd")
    args.push(f"pwd >{root}/verified && grep -qx after old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let r = invoke(root, args, [fixture_batch([fixture_run_call("r", "echo after >old.txt")]), fixture_submit_reply()], "0022", r#"exec ./mage "$@""#, "20")?
    assert r.calls == 2
    let evaluated = fs_read_text(f"{root}/verified")?.trim()
    assert evaluated != "" and evaluated != dir
    assert fs_read_text(f"{root}/scored")?.lines()[0] == evaluated
    if kind == "good" {
        assert r.code == 0
        assert json_get_bool(r.out.trim(), "final_score_verified")?
        assert json_get_i64(r.out.trim(), "final_score")? == 3
        assert fs_read_text(f"{dir}/old.txt")? == "after\n"
        assert fixture_checked(dir, "git rev-list --count --first-parent base..HEAD")? == "1"
    } else {
        assert r.code != 0
        fixture_unchanged(dir)?
        assert fs_read_text(f"{dir}/old.txt")? == "before\n"
        assert not r.out.contains("\"final_score\":3")
    }
    return Ok()
}

priv fn supervised(passes: bool) -> Result<void, str> needs { fs, exec, env, net, async, rand } {
    let root = f"/tmp/scenario_supervised_{rand_u64()}"
    defer fixture_dispose(root)
    let dir = fixture_init_fixture(root, "echo committed >draft.txt")?
    let _ = fixture_checked(dir, "chmod 0640 old.txt\necho staged >draft.txt\ngit add draft.txt\necho human >draft.txt\necho scratch >loose.txt")?
    let index = fixture_checked(dir, "git write-tree")?
    let mut args = fixture_worker_args(root, dir, "direct", [], 3, "")?
    args.push("--verify")
    args.push(f"pwd >{root}/checked && grep -qx after old.txt")
    args.push("--trace")
    args.push(f"{root}/trace")
    let replacement = if passes { "after" } else { "incorrect" }
    let read = fixture_batch([fixture_call("r", "read", r#"{"path":"old.txt"}"#)])
    let edit = fixture_batch([fixture_call("e", "edit", f"{{\"path\":\"old.txt\",\"old_text\":\"before\",\"new_text\":\"{replacement}\"}}")])
    let r = invoke(root, args, [read, edit, fixture_submit_reply()], "0002", r#"exec ./mage "$@""#, "20")?
    assert r.calls == 3 and (r.code == 0) == passes
    assert fs_read_text(f"{root}/checked")?.trim() == dir
    let status = if passes { "passed" } else { "failed" }
    assert json_get_str(r.out.trim(), "verify_status")? == status
    assert fixture_checked(dir, "git rev-parse HEAD")? == fixture_checked(dir, "git rev-parse base")?
    assert fixture_checked(dir, "git write-tree")? == index
    assert fixture_checked(dir, "stat -c %a old.txt")? == "640"
    assert fs_read_text(f"{dir}/old.txt")? == replacement + "\n"
    assert fs_read_text(f"{dir}/draft.txt")? == "human\n"
    assert fs_read_text(f"{dir}/loose.txt")? == "scratch\n"
    return Ok()
}

test "supervised success preserves local drafts the index and file mode" with fs, exec, env, net, async, rand {
    supervised(true)?
}

test "supervised verification failure retains the edit without disturbing human work" with fs, exec, env, net, async, rand {
    supervised(false)?
}

test "repair accepts complete verified improvement" with fs, exec, env, net, async, rand {
    scoring("good")?
}

test "repair rejects a higher score missing a previously passing fixture" with fs, exec, env, net, async, rand {
    scoring("lost")?
}

test "repair rejects a higher score with a holdout regression" with fs, exec, env, net, async, rand {
    scoring("holdout")?
}

test "repair rejects a shrinking visible population" with fs, exec, env, net, async, rand {
    scoring("total")?
}

test "repair rejects an explicit regression despite a perfect score" with fs, exec, env, net, async, rand {
    scoring("reported")?
}

test "repair rejects a score tie without zero loss improvement" with fs, exec, env, net, async, rand {
    scoring("equal")?
}

test "repair rejects malformed scoring output" with fs, exec, env, net, async, rand {
    scoring("bad_json")?
}

test "repair rejects perfect output from a failing oracle" with fs, exec, env, net, async, rand {
    scoring("nonzero")?
}

test "repair does not promote after a scoring command modifies evaluated bytes" with fs, exec, env, net, async, rand {
    scoring("dirty")?
}

test "repair never promotes after a slow verifier exceeds the hard deadline" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("verify")?
}

test "repair never promotes after a slow oracle exceeds the hard deadline" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("oracle")?
}

test "repair baseline and verifier share one deadline across waves" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("baseline")?
}

test "repair classifies timeout phrases printed by a verifier as verify_failed" with fs, exec, net, env, async, rand {
    let _ = check_repair_deadline("verify_phrase")?
}

test "team classifies timeout phrases printed by a verifier as verify_failed" with fs, exec, net, env, async, rand {
    check_team_checkout("verify_phrase")?
}

test "team reports an expired integration verifier phase once" with fs, exec, net, env, async, rand {
    check_team_checkout("verify_timeout")?
}

test "delegate verifier timeout phrases do not interrupt the parent" with fs, exec, net, env, async, rand {
    check_delegation_session("verify_phrase", true)?
}

test "delegate ignores recovery tags printed by its verifier" with fs, exec, net, env, async, rand {
    check_delegation_session("tagged", true)?
}

test "direct session stops the final verifier and traces a failed run" with fs, exec, net, env, async, rand {
    check_session_final_verify_deadline(false)?
}

priv fn vt_new_dir(label: str) -> str needs { fs, rand } {
    let dir = f"/tmp/mage_verify_{label}_{rand_u64()}"
    let _ = fs_mkdir_all(dir)
    return dir
}

priv fn vt_touch(dir: str, name: str) needs { fs } {
    let _ = fs_write_text(f"{dir}/{name}", "x\n")
}

test "verify scaffold compiles" {
    assert repo_kind_str(RepoKind.Magic) == "magic"
    assert verify_outcome_str(VerifyOutcome.Passed) == "passed"
    assert not verify_outcome_blocks_merge(VerifyOutcome.Passed)
    assert verify_outcome_blocks_merge(VerifyOutcome.Failed)
}

test "repo_kind_str and verify_outcome_str cover every variant" {
    assert repo_kind_str(RepoKind.Magic) == "magic"
    assert repo_kind_str(RepoKind.Rust) == "rust"
    assert repo_kind_str(RepoKind.Go) == "go"
    assert repo_kind_str(RepoKind.Python) == "python"
    assert repo_kind_str(RepoKind.JsTs) == "js_ts"
    assert repo_kind_str(RepoKind.Unknown) == "unknown"
    assert verify_outcome_str(VerifyOutcome.Passed) == "passed"
    assert verify_outcome_str(VerifyOutcome.Failed) == "failed"
    assert verify_outcome_str(VerifyOutcome.TimedOut) == "timed_out"
    assert verify_outcome_str(VerifyOutcome.NoVerifier) == "no_verifier"
    assert verify_outcome_str(VerifyOutcome.ToolMissing) == "tool_missing"
    assert verify_outcome_str(VerifyOutcome.InfraError) == "infra_error"
}

test "verify_outcome_blocks_merge taxonomy" {
    assert not verify_outcome_blocks_merge(VerifyOutcome.Passed)
    assert not verify_outcome_blocks_merge(VerifyOutcome.NoVerifier)
    assert verify_outcome_blocks_merge(VerifyOutcome.Failed)
    assert verify_outcome_blocks_merge(VerifyOutcome.TimedOut)
    assert verify_outcome_blocks_merge(VerifyOutcome.ToolMissing)
    assert verify_outcome_blocks_merge(VerifyOutcome.InfraError)
}

test "detect_repo_kind polyglot matrix and priority" with fs, rand {
    let base = vt_new_dir("detect")
    let d_magic = vt_new_dir("detect_magic")
    vt_touch(d_magic, "magic.toml")
    vt_touch(d_magic, "Cargo.toml")
    vt_touch(d_magic, "package.json")
    assert detect_repo_kind(d_magic) == RepoKind.Magic

    let d_rust = vt_new_dir("detect_rust")
    vt_touch(d_rust, "Cargo.toml")
    vt_touch(d_rust, "go.mod")
    assert detect_repo_kind(d_rust) == RepoKind.Rust

    let d_go = vt_new_dir("detect_go")
    vt_touch(d_go, "go.mod")
    vt_touch(d_go, "requirements.txt")
    assert detect_repo_kind(d_go) == RepoKind.Go

    let d_py_a = vt_new_dir("detect_py_a")
    vt_touch(d_py_a, "pyproject.toml")
    assert detect_repo_kind(d_py_a) == RepoKind.Python

    let d_py_b = vt_new_dir("detect_py_b")
    vt_touch(d_py_b, "pytest.ini")
    assert detect_repo_kind(d_py_b) == RepoKind.Python

    let d_py_c = vt_new_dir("detect_py_c")
    vt_touch(d_py_c, "setup.py")
    assert detect_repo_kind(d_py_c) == RepoKind.Python

    let d_py_d = vt_new_dir("detect_py_d")
    vt_touch(d_py_d, "requirements.txt")
    vt_touch(d_py_d, "package.json")
    assert detect_repo_kind(d_py_d) == RepoKind.Python

    let d_js = vt_new_dir("detect_js")
    vt_touch(d_js, "package.json")
    assert detect_repo_kind(d_js) == RepoKind.JsTs

    let d_ts = vt_new_dir("detect_ts")
    vt_touch(d_ts, "tsconfig.json")
    assert detect_repo_kind(d_ts) == RepoKind.JsTs

    let d_unknown = vt_new_dir("detect_unknown")
    assert detect_repo_kind(d_unknown) == RepoKind.Unknown
    assert detect_repo_kind(base) == RepoKind.Unknown
}

test "discover_verify_plan per repo kind" with fs, rand {
    let d_magic = vt_new_dir("plan_magic")
    vt_touch(d_magic, "magic.toml")
    let p_magic = discover_verify_plan(d_magic, "")
    assert p_magic.repo_kind == RepoKind.Magic
    assert p_magic.has_verifier
    assert p_magic.source == "auto"
    assert p_magic.command.contains("check")
    assert p_magic.command.contains("test")
    assert p_magic.command.contains("MAGIC_BIN")
    assert p_magic.timeout_ms == 120000

    let d_rust = vt_new_dir("plan_rust")
    vt_touch(d_rust, "Cargo.toml")
    let p_rust = discover_verify_plan(d_rust, "")
    assert p_rust.repo_kind == RepoKind.Rust
    assert p_rust.has_verifier
    assert p_rust.command == "cargo test"
    assert p_rust.source == "auto"

    let d_go = vt_new_dir("plan_go")
    vt_touch(d_go, "go.mod")
    let p_go = discover_verify_plan(d_go, "")
    assert p_go.repo_kind == RepoKind.Go
    assert p_go.has_verifier
    assert p_go.command == "go test ./..."

    let d_py_pytest = vt_new_dir("plan_py_pytest")
    vt_touch(d_py_pytest, "pytest.ini")
    let p_py_a = discover_verify_plan(d_py_pytest, "")
    assert p_py_a.repo_kind == RepoKind.Python
    assert p_py_a.has_verifier
    assert p_py_a.command == "pytest -q"

    let d_py_toml = vt_new_dir("plan_py_toml")
    vt_touch(d_py_toml, "pyproject.toml")
    assert discover_verify_plan(d_py_toml, "").command == "pytest -q"

    let d_py_tests_dir = vt_new_dir("plan_py_tests_dir")
    vt_touch(d_py_tests_dir, "requirements.txt")
    let _ = fs_mkdir_all(f"{d_py_tests_dir}/tests")
    assert discover_verify_plan(d_py_tests_dir, "").command == "pytest -q"

    let d_py_plain = vt_new_dir("plan_py_plain")
    vt_touch(d_py_plain, "requirements.txt")
    let p_py_b = discover_verify_plan(d_py_plain, "")
    assert p_py_b.repo_kind == RepoKind.Python
    assert p_py_b.has_verifier
    assert p_py_b.command == "python3 -m unittest discover"

    let d_unknown = vt_new_dir("plan_unknown")
    let p_unknown = discover_verify_plan(d_unknown, "")
    assert p_unknown.repo_kind == RepoKind.Unknown
    assert not p_unknown.has_verifier
    assert p_unknown.command == ""
    assert p_unknown.source == "none"
}

test "discover_verify_plan js_ts package manager and placeholder detection" with fs, rand {
    let d_npm = vt_new_dir("js_npm")
    let _ = fs_write_text(f"{d_npm}/package.json", r#"{"name":"a","scripts":{"test":"jest --ci"}}"#)
    let p_npm = discover_verify_plan(d_npm, "")
    assert p_npm.repo_kind == RepoKind.JsTs
    assert p_npm.has_verifier
    assert p_npm.command == "npm test"
    assert p_npm.source == "auto"

    let d_pnpm = vt_new_dir("js_pnpm")
    let _ = fs_write_text(f"{d_pnpm}/package.json", r#"{"name":"a","scripts":{"test":"vitest run"}}"#)
    vt_touch(d_pnpm, "pnpm-lock.yaml")
    let p_pnpm = discover_verify_plan(d_pnpm, "")
    assert p_pnpm.has_verifier
    assert p_pnpm.command == "pnpm test"

    let d_yarn = vt_new_dir("js_yarn")
    let _ = fs_write_text(f"{d_yarn}/package.json", r#"{"name":"a","scripts":{"test":"mocha"}}"#)
    vt_touch(d_yarn, "yarn.lock")
    let p_yarn = discover_verify_plan(d_yarn, "")
    assert p_yarn.has_verifier
    assert p_yarn.command == "yarn test"

    let d_placeholder = vt_new_dir("js_placeholder")
    let _ = fs_write_text(f"{d_placeholder}/package.json", r#"{"name":"b","scripts":{"test":"echo \"Error: no test specified\" && exit 1"}}"#)
    let p_placeholder = discover_verify_plan(d_placeholder, "")
    assert p_placeholder.repo_kind == RepoKind.JsTs
    assert not p_placeholder.has_verifier
    assert p_placeholder.command == ""
    assert p_placeholder.source == "none"

    let d_no_scripts = vt_new_dir("js_no_scripts")
    let _ = fs_write_text(f"{d_no_scripts}/package.json", r#"{"name":"c","version":"1.0.0"}"#)
    let p_no_scripts = discover_verify_plan(d_no_scripts, "")
    assert not p_no_scripts.has_verifier
    assert p_no_scripts.source == "none"

    let d_tsconfig = vt_new_dir("js_tsconfig")
    vt_touch(d_tsconfig, "tsconfig.json")
    let p_tsconfig = discover_verify_plan(d_tsconfig, "")
    assert p_tsconfig.repo_kind == RepoKind.JsTs
    assert not p_tsconfig.has_verifier
}

test "discover_verify_plan override takes precedence" with fs, rand {
    let d_rust = vt_new_dir("override_rust")
    vt_touch(d_rust, "Cargo.toml")
    let p = discover_verify_plan(d_rust, "  make ci-check  ")
    assert p.repo_kind == RepoKind.Rust
    assert p.source == "override"
    assert p.has_verifier
    assert p.command == "make ci-check"
    assert p.command != "cargo test"

    let d_unknown = vt_new_dir("override_unknown")
    let p_unknown = discover_verify_plan(d_unknown, "echo custom")
    assert p_unknown.repo_kind == RepoKind.Unknown
    assert p_unknown.source == "override"
    assert p_unknown.has_verifier
    assert p_unknown.command == "echo custom"

    let d_blank = vt_new_dir("override_blank")
    vt_touch(d_blank, "Go.mod")
    let p_blank = discover_verify_plan(d_blank, "   ")
    assert p_blank.source == "none"
    assert not p_blank.has_verifier
}

test "run_verify_plan passes on exit zero" with fs, rand, exec, env, fake_clock(1000) {
    let dir = vt_new_dir("run_pass")
    let plan = discover_verify_plan(dir, "echo verify-ok")
    assert plan.source == "override"
    let res = run_verify_plan(dir, plan)
    assert res.outcome == VerifyOutcome.Passed
    assert verify_outcome_str(res.outcome) == "passed"
    assert res.exit_code == 0
    assert res.stdout.contains("verify-ok")
    assert res.command == "echo verify-ok"
    assert res.summary.contains("passed")
    assert res.duration_ms >= 0
    assert not verify_outcome_blocks_merge(res.outcome)
}

test "run_verify_plan fails on non-zero exit" with fs, rand, exec, env, fake_clock(1000) {
    let dir = vt_new_dir("run_fail")
    let plan = discover_verify_plan(dir, "echo boom-out && echo boom-err 1>&2 && exit 7")
    let res = run_verify_plan(dir, plan)
    assert res.outcome == VerifyOutcome.Failed
    assert res.exit_code == 7
    assert res.stdout.contains("boom-out")
    assert res.stderr.contains("boom-err")
    assert res.summary.contains("failed")
    assert verify_outcome_blocks_merge(res.outcome)
}

test "run_verify_plan reports no_verifier for unknown repos" with fs, rand, exec, env, fake_clock(1000) {
    let dir = vt_new_dir("run_none")
    let plan = discover_verify_plan(dir, "")
    assert not plan.has_verifier
    let res = run_verify_plan(dir, plan)
    assert res.outcome == VerifyOutcome.NoVerifier
    assert verify_outcome_str(res.outcome) == "no_verifier"
    assert res.repo_kind == RepoKind.Unknown
    assert res.exit_code == 0
    assert res.summary.contains("no_verifier")
    assert not verify_outcome_blocks_merge(res.outcome)
}

test "run_verify_plan reports tool_missing for absent binaries" with fs, rand, exec, env, fake_clock(1000) {
    let dir = vt_new_dir("run_missing")
    let plan = discover_verify_plan(dir, "definitely_missing_verifier_bin_xyz --run")
    let res = run_verify_plan(dir, plan)
    assert res.outcome == VerifyOutcome.ToolMissing
    assert verify_outcome_str(res.outcome) == "tool_missing"
    assert res.exit_code == 127
    assert res.summary.contains("tool_missing")
    assert verify_outcome_blocks_merge(res.outcome)
}

test "run_verify_plan times out slow commands" with fs, rand, exec, env, fake_clock(1000) {
    let dir = vt_new_dir("run_timeout")
    let plan = VerifyPlan(
        repo_kind: RepoKind.Unknown,
        command: "sleep 5",
        timeout_ms: 150,
        source: "override",
        has_verifier: true
    )
    let res = run_verify_plan(dir, plan)
    assert res.outcome == VerifyOutcome.TimedOut
    assert verify_outcome_str(res.outcome) == "timed_out"
    assert res.summary.contains("timed_out")
    assert verify_outcome_blocks_merge(res.outcome)
}

test "run_verify_plan bounds large stdout and stderr" with fs, rand, exec, env, fake_clock(1000) {
    let dir = vt_new_dir("run_bound")
    let plan = discover_verify_plan(dir, "i=1; while [ $i -le 400 ]; do printf 'row_%04d: xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\n' $i; i=$((i+1)); done; echo done-line")
    let res = run_verify_plan(dir, plan)
    assert res.outcome == VerifyOutcome.Passed
    assert res.stdout.len() <= 16384
    assert res.stdout.len() > 1000
    assert res.summary.len() < 400
}

test "run_verify_plan handles blank command and zero timeout" with fs, rand, exec, env, fake_clock(1000) {
    let dir = vt_new_dir("run_blank")
    let blank = VerifyPlan(
        repo_kind: RepoKind.Rust,
        command: "   ",
        timeout_ms: 1000,
        source: "auto",
        has_verifier: true
    )
    let res_blank = run_verify_plan(dir, blank)
    assert res_blank.outcome == VerifyOutcome.NoVerifier
    assert res_blank.repo_kind == RepoKind.Rust

    let zero_timeout = VerifyPlan(
        repo_kind: RepoKind.Rust,
        command: "echo default-timeout",
        timeout_ms: 0,
        source: "override",
        has_verifier: true
    )
    let res_zero = run_verify_plan(dir, zero_timeout)
    assert res_zero.outcome == VerifyOutcome.Passed
    assert res_zero.stdout.contains("default-timeout")
}

test "run_verify_plan executes inside repo_dir" with fs, rand, exec, env, fake_clock(1000) {
    let dir = vt_new_dir("run_cwd")
    let _ = fs_write_text(f"{dir}/marker.txt", "inside-repo\n")
    let plan = discover_verify_plan(dir, "cat marker.txt")
    let res = run_verify_plan(dir, plan)
    assert res.outcome == VerifyOutcome.Passed
    assert res.stdout.contains("inside-repo")
}

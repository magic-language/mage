import budget
import tools
import loop_guard
import wal
import provider
import trace
import coordinator
import watchdog
import oracle
import review
import jobs
import compact
import verify
import config
import adapters
import oauth
import billing
import refinery
import planner
import session
import tui
import lsp
import mcp
import plugins

struct RunResult {
    status: str
    hard_deadline_ms: i64
    turns: i64
    cost_cents: i64
    cost_micro_usd: i64
    overrun_micro_usd: i64
    forfeited_micro_usd: i64
    remaining_cents: i64
    reserved_cents: i64
    input_tokens: i64
    output_tokens: i64
    cache_read_tokens: i64
    cache_write_tokens: i64
    cache_hit_pct: i64
    avg_ttft_ms: i64
    avg_decode_tps: i64
    provider_name: str
    wal_path: str
    checkpoint_path: str
    submission: str
    last_artifact_preview: str
    first_mutation_turn: i64
    accepted_mutations: i64
    best_turn: i64
    best_test_pass_count: i64
    best_checkpoint_sha: str
    pricing_known: bool
    unknown_cost_turns: i64
    delegated_tasks_total: i64
    delegated_tasks_merged: i64
    delegated_turns: i64
    delegated_cost_micro_usd: i64
    direct_mutations: i64
    post_delegate_head: str
    post_delegate_tree: str
    submitted_head: str
    submitted_tree: str
    runtime_files: [str]
    preserved_notes: [str]
}

struct AgentSession {
    id: i64
    status: i64
    budget: Budget
    mailbox: [str]
    cursor: i64
    recent_summaries: [str]
    workdir: str
    model: str
    last_rev: str
    failure_hashes: [str]
}

struct ToolExecOutcome {
    ok: bool
    output: str
    is_submit: bool
    submission: str
    category: str
    start_ms: i64
    end_ms: i64
    duration_ms: i64
    queue_wait_ms: i64
    exit_code: i64
    files_scanned: i64
    bytes_scanned: i64
    matches: i64
    ran_check: bool
    check_ok: bool
    check_exit_code: i64
    check_start_ms: i64
    check_end_ms: i64
    check_ms: i64
    check_queue_wait_ms: i64
}

struct WorkerTaskReport {
    promotion_uncertain: bool
    task_id: str
    worker_id: str
    model: str
    status: str
    turns: i64
    cost_micro_usd: i64
    overrun_micro_usd: i64
    forfeited_micro_usd: i64
    cache_hit_pct: i64
    avg_ttft_ms: i64
    avg_decode_tps: i64
    provider_name: str
    merge_ok: bool
    conflicts: i64
    failure_phase: str
    preserved_branch: str
    preserved_worktree: str
    error_msg: str
    submission: str
    first_mutation_turn: i64
    accepted_mutations: i64
    best_turn: i64
    best_test_pass_count: i64
    best_checkpoint_sha: str
    peer_review_verdict: str
    peer_review_cycles: i64
    resumed_from: str
    pricing_known: bool
    unknown_cost_turns: i64
}

struct TeamRunSummary {
    ok: bool
    run_id: str
    repo_dir: str
    base_branch: str
    workers: i64
    max_provider_inflight: i64
    max_build_permits: i64
    tasks_total: i64
    tasks_merged: i64
    tasks_failed: i64
    trt_ms: i64
    sum_worker_llm_ms: i64
    sum_worker_wall_ms: i64
    concurrency_factor: f64
    avg_cache_hit_pct: i64
    avg_decode_tps: i64
    total_cost_micro_usd: i64
    overrun_micro_usd: i64
    forfeited_micro_usd: i64
    remaining_budget_micro_usd: i64
    refinery_poisoned: bool
    peer_review_enabled: bool
    excluded_providers: [str]
    watchdog_alerts: i64
    preserved_worktrees_root: str
    trace_path: str
    reports: [WorkerTaskReport]
}

struct RepairWaveSummary {
    wave: i64
    start_score: i64
    end_score: i64
    total: i64
    start_holdout_score: i64
    end_holdout_score: i64
    holdout_total: i64
    clusters_attempted: i64
    merges_ok: i64
    merges_failed: i64
    reports: [WorkerTaskReport]
}

struct RepairRunSummary {
    ok: bool
    run_id: str
    repo_dir: str
    base_branch: str
    waves_run: i64
    max_waves: i64
    initial_score: i64
    final_score: i64
    final_score_verified: bool
    total: i64
    initial_holdout_score: i64
    final_holdout_score: i64
    holdout_total: i64
    stop_reason: str
    total_cost_micro_usd: i64
    overrun_micro_usd: i64
    forfeited_micro_usd: i64
    remaining_budget_micro_usd: i64
    refinery_poisoned: bool
    peer_review_enabled: bool
    excluded_providers: [str]
    watchdog_alerts: i64
    preserved_worktrees_root: str
    trace_path: str
    pricing_known: bool
    unknown_cost_turns: i64
    waves: [RepairWaveSummary]
}

struct PreservedErrorSummary {
    task_id: str
    worker_id: str
    branch: str
    worktree_path: str
    status: str
    failure_phase: str
    error_msg: str
    wal_path: str
}

priv fn parse_json_str_or(obj: str, key: str, fallback: str) -> str {
    return match json_get_str(obj, key) {
        Ok(v) => v
        Err(_) => fallback
    }
}

priv fn parse_json_i64_or(obj: str, key: str, fallback: i64) -> i64 {
    return match json_get_i64(obj, key) {
        Ok(v) => v
        Err(_) => fallback
    }
}

priv fn parse_json_str_list(obj: str, key: str) -> [str] {
    let mut out: [str] = []
    match json_get_raw(obj, key) {
        Ok(arr_raw) {
            match json_array_items(arr_raw) {
                Ok(items) {
                    for item in items {
                        let wrapped = f"{{\"v\":{item}}}"
                        match json_get_str(wrapped, "v") {
                            Ok(s) => out.push(s)
                            Err(_) {}
                        }
                    }
                }
                Err(_) {}
            }
        }
        Err(_) {}
    }
    return out
}

fn parse_edit_hunks(input_json: str) -> Result<[(str, str)], str> {
    let items = match json_get_raw(input_json, "edits") {
        Ok(arr_raw) => json_array_items(arr_raw)?,
        Err(_) => return Err("edit: missing required `edits` array")
    }
    if items.len() == 0 {
        return Err("edit: `edits` array cannot be empty")
    }
    let mut out: [(str, str)] = []
    let mut n: i64 = 0
    for item in items {
        n += 1
        let mut h_old = ""
        match json_get_str(item, "old_text") {
            Ok(v) => h_old = v,
            Err(_) => match json_get_str(item, "old_str") {
                Ok(v2) => h_old = v2,
                Err(_) => {}
            }
        }
        let mut h_new = ""
        match json_get_str(item, "new_text") {
            Ok(nv) => h_new = nv,
            Err(_) => match json_get_str(item, "new_str") {
                Ok(nv2) => h_new = nv2,
                Err(_) => match json_get_str(item, "replacement") {
                    Ok(nv3) => h_new = nv3,
                    Err(_) => {}
                }
            }
        }
        if h_old == "" {
            return Err(f"edit: edits[{n - 1}] missing non-empty old_text")
        }
        out.push((h_old, h_new))
    }
    return Ok(out)
}

priv fn extract_rev_token(text: str) -> str {
    let idx = text.find("rev=")
    if idx < 0 {
        return ""
    }
    let start = idx + 4
    if start + 12 <= text.len() {
        return text[start..start + 12]
    }
    return ""
}

priv fn extract_header_rev_token(text: str) -> str {
    let nl = text.find("\n")
    let first_line = if nl >= 0 { text[..nl] } else { text }
    return extract_rev_token(first_line)
}

fn load_workspace_extensions(workdir: str) -> (PluginRegistry, [McpServerConfig]) needs { fs } {
    let plug_reg = match plugins_load_dir(workdir) {
        Ok(r) => r
        Err(_) => plugin_registry_empty()
    }
    let mut mcp_servers: [McpServerConfig] = []
    let cfg_path = f"{workdir}/.mage/config.toml"
    let has_cfg = match fs_exists(cfg_path) {
        Ok(b) => b
        Err(_) => false
    }
    if has_cfg {
        match fs_read_text(cfg_path) {
            Ok(txt) {
                match mcp_parse_servers_toml(txt) {
                    Ok(srvs) => mcp_servers = srvs
                    Err(_) {}
                }
            }
            Err(_) {}
        }
    }
    return (plug_reg, mcp_servers)
}

fn is_readonly_exploration_tool(name: str) -> bool {
    return name == "search" or name == "grep" or name == "read" or name == "read_file" or name == "list_dir" or name == "find_files" or name == "outline"
}

fn is_read_only_tool(name: str) -> bool {
    return is_readonly_exploration_tool(name) or name == "artifact" or name == "lsp_info"
}

fn make_repeat_call_key(name: str, input_json: str) -> str {
    let base = f"{name}:::{input_json.trim()}"
    return sha256_hex(base)
}

struct RepeatCallGuard {
    last_key: str
    repeat_count: i64
}

fn repeat_call_guard_new() -> RepeatCallGuard {
    return RepeatCallGuard(last_key: "", repeat_count: 0)
}

fn repeat_call_guard_note(mut g: RepeatCallGuard, key: str) -> i64 {
    if key == "" {
        g.last_key = ""
        g.repeat_count = 0
        return 0
    }
    if g.last_key == key {
        g.repeat_count = g.repeat_count + 1
        return g.repeat_count
    }
    g.last_key = key
    g.repeat_count = 1
    return 1
}

fn repeat_call_is_blocked(repeat_count: i64) -> bool {
    return repeat_count >= 3
}

fn repeat_call_guard_message(name: str, args_preview: str, repeat_count: i64) -> str {
    let clipped = if args_preview.len() > 200 { args_preview[..200] + "..." } else { args_preview }
    return f"identical_call_loop: you already called `{name}` with identical args {repeat_count} times in a row. This is a genuine loop, not exploration, so the call was blocked. Change your approach: edit a file, change the arguments, read a DIFFERENT file, run verification, or call submit. args={clipped}"
}

fn read_turn_soft_hint(repeat_name: str) -> str {
    if repeat_name != "" {
        return f"advisory: you have repeated `{repeat_name}` with identical arguments. Reading many distinct files is fine; repeating one call is not."
    }
    return "advisory: reading many distinct files is fine; only an identical repeated tool call blocks. Land an edit or run verification when you have enough context."
}

fn normalize_read_root_raw(raw: str) -> str {
    let mut p = raw.trim()
    if p == "" {
        return ""
    }
    let mut q = p
    if q.starts_with("./") {
        q = q[2..]
    }
    while q.ends_with("/") and q.len() > 1 {
        q = q[..q.len() - 1]
    }
    if q == "." {
        return ""
    }
    return q
}


fn magic_quick_reference_text() -> str {
    let sb = StrBuf.new(1400)
    sb.push("\n\n## Magic Quick Reference (repo uses magic.toml)")
    sb.push("\n- Function: `fn name(x: i64) -> i64 { ... }`; private helpers: `priv fn`.")
    sb.push("\n- Struct: `struct Name { field: str }`; Enum: `enum Tag { A\n    B(i64)\n}`.")
    sb.push("\n- Results and options: `Result<T, str>`, `Option<T>`, propagate with `?`.")
    sb.push("\n- Match: `match value { Ok(v) { ... }\n    Err(e) { ... }\n}`; `Some(x)` / `None {}` for options.")
    sb.push("\n- Mutability is explicit: `let mut n: i64 = 0`, and pass `mut n` at call sites that mutate.")
    sb.push("\n- Format strings: `f\"count={n}\"` (interpolation only, no printf).")
    sb.push("\n- Capabilities are declared per function: `needs { fs, exec, net, clock }` (plus `env`, `io`, `async`, `rand` when needed).")
    sb.push("\n- ZERO comments in .mg code: no `//` and no `/* */`. Never write comments in Magic source.")
    sb.push("\n- Verify with `magic check --json` and `magic test`; tests are `test \"name\" with fs, exec { ... }`.")
    return sb.to_str()
}

fn magic_quick_reference_for_workdir(workdir: str) -> str needs { fs } {
    let exists = match fs_exists(f"{workdir}/magic.toml") {
        Ok(v) => v,
        Err(_) => false
    }
    if not exists {
        return ""
    }
    return magic_quick_reference_text()
}

fn collect_read_roots(cli_roots: [str], recipe_roots: [str], workdir: str) -> [str] {
    let mut out: [str] = []
    let wd_trim = workdir.trim()
    let base_wd = if wd_trim == "" { "." } else { wd_trim }
    for raw in cli_roots {
        let norm = normalize_read_root_raw(raw)
        if norm == "" {
            continue
        }
        let mut abs_p = norm
        if not abs_p.starts_with("/") {
            abs_p = f"{base_wd}/{abs_p}"
        }
        let mut seen = false
        for ex in out {
            if ex == abs_p {
                seen = true
            }
        }
        if not seen {
            out.push(abs_p)
        }
    }
    for raw in recipe_roots {
        let norm = normalize_read_root_raw(raw)
        if norm == "" {
            continue
        }
        let mut abs_r = norm
        if not abs_r.starts_with("/") {
            abs_r = f"{base_wd}/{abs_r}"
        }
        let mut seen2 = false
        for ex2 in out {
            if ex2 == abs_r {
                seen2 = true
            }
        }
        if not seen2 {
            out.push(abs_r)
        }
    }
    return out
}

fn save_read_roots(workdir: str, roots: [str]) -> Result<i64, str> needs { fs } {
    let eff = collect_read_roots(roots, [], workdir)
    if eff.len() == 0 {
        return Ok(0)
    }
    let path = f"{workdir}/.mage/read_roots.txt"
    let dir = f"{workdir}/.mage"
    fs_mkdir_all(dir)?
    let _ = fs_write_text(path, str_join(eff, "\n"))?
    return Ok(eff.len())
}

fn load_read_roots(workdir: str) -> [str] needs { fs } {
    let path = f"{workdir}/.mage/read_roots.txt"
    let exists = match fs_exists(path) {
        Ok(v) => v
        Err(_) => false
    }
    if not exists {
        return []
    }
    let raw = match fs_read_text(path) {
        Ok(t) => t
        Err(_) => ""
    }
    return read_roots_split(raw)
}

fn compute_route_cache_hit_pct(proto: str, input_tokens: i64, cache_read_tokens: i64, cache_write_tokens: i64) -> i64 {
    if proto == "anthropic_messages" {
        return compute_anthropic_cache_hit_pct(input_tokens, cache_read_tokens, cache_write_tokens)
    }
    return compute_openai_cache_hit_pct(input_tokens, cache_read_tokens)
}

fn resolve_repo_base_sha(workdir: str) -> str needs { exec } {
    match git_exec(workdir, ["rev-parse", "HEAD"], 5000) {
        Ok(t) => {
            if t.0 == 0 {
                return t.1.trim()
            }
            return ""
        }
        Err(_) {
            return ""
        }
    }
}

fn command_output_is_unfinished(output: str, exit_code: i64) -> bool {
    if exit_code < 0 {
        return true
    }
    if output.contains("status=still_running") {
        return true
    }
    return false
}

fn command_counts_as_verification(output: str, exit_code: i64) -> bool {
    if command_output_is_unfinished(output, exit_code) {
        return false
    }
    return exit_code == 0
}

fn tool_call_can_parallelize(name: str) -> bool {
    if name.starts_with("mcp__") {
        return false
    }
    if name == "delegate" {
        return false
    }
    return is_read_only_tool(name)
}
priv fn lsp_frame_is_response_for(frame_json: str, want_id: i64) -> bool {
    let t = frame_json.trim()
    if t == "" or not json_valid(t) {
        return false
    }
    match json_get_raw(t, "id") {
        Ok(raw) {
            let v = raw.trim()
            return v == f"{want_id}"
        }
        Err(_) => return false
    }
}

fn tool_lsp_info(workdir: str, rel_path: str, action: str, line: i64, col: i64) -> Result<str, str> needs { fs, exec, env } {
    let full = safe_resolve_path(workdir, rel_path)?
    let spec = lsp_detect_server(workdir, rel_path)?
    let act = action.trim().to_lower()
    let args_s = str_join(spec.args, " ")
    let roots_s = str_join(spec.root_markers, ",")
    if act == "" or act == "detect" {
        return Ok(f"lang={spec.lang} bin={spec.bin} args={args_s} root_markers={roots_s}")
    }
    if act == "diagnostics" and spec.lang == "magic" {
        let (_, _, chk_summary) = run_inline_magic_check(workdir, rel_path)
        return Ok(f"lang=magic bin={spec.bin} {chk_summary}")
    }
    let text = fs_read_text(full)?
    let root_uri = lsp_path_to_uri(workdir)
    let file_uri = lsp_path_to_uri(full)
    let sb = StrBuf.new(text.len() + 512)
    sb.push(lsp_encode_frame(lsp_build_initialize_req(1, root_uri)))
    sb.push(lsp_encode_frame(lsp_build_did_open_notif(file_uri, spec.lang, text)))
    let safe_line = if line < 0 { 0 } else { line }
    let safe_col = if col < 0 { 0 } else { col }
    if act == "hover" {
        sb.push(lsp_encode_frame(lsp_build_hover_req(2, file_uri, safe_line, safe_col)))
    } else if act == "definition" {
        sb.push(lsp_encode_frame(lsp_build_definition_req(2, file_uri, safe_line, safe_col)))
    } else if act == "references" {
        sb.push(lsp_encode_frame(lsp_build_references_req(2, file_uri, safe_line, safe_col)))
    } else if act != "diagnostics" {
        return Err(f"lsp_info: unknown action `{action}` (expected detect, hover, definition, references, diagnostics)")
    }
    let frames = lsp_run_stdio_exchange(spec.bin, spec.args, workdir, sb.to_str(), 10000)?
    let out = StrBuf.new(512)
    let mut matched_id: i64 = 0
    out.push(f"lang={spec.lang} bin={spec.bin} action={act} frames={frames.len()}")
    for fr in frames {
        if act == "hover" {
            if not lsp_frame_is_response_for(fr, 2) {
                continue
            }
            match lsp_parse_hover_resp(fr) {
                Ok(h) {
                    matched_id += 1
                    if h.found {
                        out.push("\n")
                        out.push(h.contents)
                    }
                }
                Err(_) {}
            }
        } else if act == "definition" or act == "references" {
            if not lsp_frame_is_response_for(fr, 2) {
                continue
            }
            match lsp_parse_locations_resp(fr) {
                Ok(locs) {
                    matched_id += 1
                    for loc in locs {
                        out.push(f"\n{loc.file}:{loc.line + 1}:{loc.col + 1}")
                    }
                }
                Err(_) {}
            }
        } else if act == "diagnostics" {
            match lsp_parse_diagnostics_notif(fr) {
                Ok(diags) {
                    matched_id += 1
                    for d in diags {
                        out.push(f"\n{d.file}:{d.line + 1}:{d.col + 1} [sev={d.severity}] {d.message}")
                    }
                }
                Err(_) {}
            }
        }
    }
    out.push(f" matched={matched_id}")
    return Ok(out.to_str())
}

priv fn safe_hook_input_json(raw: str) -> str {
    let t = raw.trim()
    if t != "" and json_valid(t) {
        return t
    }
    return json_escape(t)
}

fn run_pre_tool_hooks(plug_reg: PluginRegistry, workdir: str, tool_name: str, input_json: str) -> (bool, str) needs { exec } {
    if plug_reg.hooks.len() == 0 {
        return (false, "")
    }
    let payload = f"{{\"event\":\"pre_tool\",\"tool\":{json_escape(tool_name)},\"input\":{safe_hook_input_json(input_json)}}}"
    match plugins_run_hooks(plug_reg, "pre_tool", payload, workdir) {
        Ok(outcomes) {
            for ho in outcomes {
                if ho.blocked {
                    let detail = if ho.stderr.trim() != "" {
                        ho.stderr.trim()
                    } else if ho.stdout.trim() != "" {
                        ho.stdout.trim()
                    } else {
                        f"exit_code={ho.exit_code}"
                    }
                    return (true, f"hook_blocked({ho.hook_name}): {detail}")
                }
            }
        }
        Err(_) {}
    }
    return (false, "")
}

fn run_post_edit_hooks(plug_reg: PluginRegistry, workdir: str, tool_name: str, rel_path: str) -> str needs { exec } {
    if plug_reg.hooks.len() == 0 {
        return ""
    }
    let payload = f"{{\"event\":\"post_edit\",\"tool\":{json_escape(tool_name)},\"path\":{json_escape(rel_path)}}}"
    let sb = StrBuf.new(128)
    match plugins_run_hooks(plug_reg, "post_edit", payload, workdir) {
        Ok(outcomes) {
            for ho in outcomes {
                if not ho.ok {
                    let detail = if ho.stderr.trim() != "" { ho.stderr.trim() } else { ho.stdout.trim() }
                    sb.push(f"\n[post_edit_hook:{ho.hook_name}] exit={ho.exit_code} {detail}")
                }
            }
        }
        Err(_) {}
    }
    return sb.to_str()
}

fn run_on_done_hooks(plug_reg: PluginRegistry, workdir: str, status: str, summary: str) needs { exec } {
    if plug_reg.hooks.len() == 0 {
        return
    }
    let payload = f"{{\"event\":\"on_done\",\"status\":{json_escape(status)},\"summary\":{json_escape(summary)}}}"
    let _ = plugins_run_hooks(plug_reg, "on_done", payload, workdir)
}

priv fn run_on_done_hooks_before_deadline(plug_reg: PluginRegistry, workdir: str, status: str, summary: str, deadline_ms: i64) needs { exec, clock } {
    if deadline_ms <= 0 {
        run_on_done_hooks(plug_reg, workdir, status, summary)
        return
    }
    let payload = f"{{\"event\":\"on_done\",\"status\":{json_escape(status)},\"summary\":{json_escape(summary)}}}"
    for hook in plug_reg.hooks {
        if deadline_expired(deadline_ms) { return }
        if hook.event == "on_done" {
            let mut env_map: Map<str, str> = {}
            env_map.set("MAGE_HOOK_EVENT", "on_done")
            env_map.set("MAGE_HOOK_NAME", hook.name)
            let _ = exec_run_ex(hook.command, hook.args, workdir, env_map, payload, deadline_timeout(plugins_clamp_timeout(hook.timeout_ms), deadline_ms))
        }
    }
}

priv fn find_mcp_server_cfg(servers: [McpServerConfig], name: str) -> Option<McpServerConfig> {
    for s in servers {
        if s.name == name {
            return Some(s)
        }
    }
    return None
}

priv fn dispatch_mcp_with_hooks(mcp_servers: [McpServerConfig], plug_reg: PluginRegistry, workdir: str, tc: ToolCall, deadline_ms: i64) -> ToolExecOutcome needs { exec, net, clock } {
    if deadline_expired(deadline_ms) {
        return hard_timeout_tool_outcome(tc.name)
    }
    let ht0 = now_ms()
    let (blocked, reason) = run_pre_tool_hooks(plug_reg, workdir, tc.name, tc.input_json)
    if blocked {
        let mut out = empty_outcome("exec", ht0, now_ms())
        out.output = reason
        out.exit_code = 1
        return out
    }
    return dispatch_mcp_tool_call(mcp_servers, tc, deadline_ms)
}

priv fn dispatch_mcp_tool_call(mcp_servers: [McpServerConfig], tc: ToolCall, deadline_ms: i64) -> ToolExecOutcome needs { exec, net, clock } {
    let t0 = now_ms()
    match mcp_parse_qualified_name(tc.name) {
        Err(e) {
            let t1 = now_ms()
            let mut oc = empty_outcome("exec", t0, t1)
            oc.output = e
            oc.exit_code = 1
            return oc
        }
        Ok(pair) {
            let (srv_name, tool_name) = pair
            match find_mcp_server_cfg(mcp_servers, srv_name) {
                None {
                    let t1 = now_ms()
                    let mut oc = empty_outcome("exec", t0, t1)
                    oc.output = f"mcp: unknown server `{srv_name}` for tool `{tc.name}`"
                    oc.exit_code = 1
                    return oc
                }
                Some(cfg) {
                    if deadline_expired(deadline_ms) {
                        return hard_timeout_tool_outcome(tc.name)
                    }
                    let timeout_ms = deadline_timeout(mcp_clamp_timeout(cfg.timeout_ms), deadline_ms)
                    if timeout_ms < 100 {
                        return hard_timeout_tool_outcome(tc.name)
                    }
                    let bounded = McpServerConfig(name: cfg.name, transport: cfg.transport, cmd: cfg.cmd,
                        args: cfg.args, url: cfg.url, env: cfg.env, timeout_ms: timeout_ms)
                    let res = mcp_call_tool(bounded, tool_name, tc.input_json)
                    let t1 = now_ms()
                    match res {
                        Ok(cr) {
                            let mut oc = empty_outcome("exec", t0, t1)
                            oc.ok = cr.ok and not cr.is_error
                            oc.output = cr.text
                            oc.exit_code = if oc.ok { 0 } else { 1 }
                            return oc
                        }
                        Err(e) {
                            let mut oc = empty_outcome("exec", t0, t1)
                            oc.output = e
                            oc.exit_code = 1
                            return oc
                        }
                    }
                }
            }
        }
    }
}

priv fn resolve_supervisor_interval() -> i64 needs { env } {
    match env_get("MAGE_SUPERVISOR_INTERVAL") {
        Some(v) {
            match v.trim().parse_i64() {
                Some(n) {
                    if n > 0 {
                        return n
                    }
                }
                None {}
            }
        }
        None {}
    }
    return 20
}

priv fn build_supervisor_checkin_prompt(
    turns_done: i64,
    accepted_mutations: i64,
    cost_micro_usd: i64,
    completed_steps: [str],
    failed_attempts: [str]
) -> str {
    let sb = StrBuf.new(512)
    sb.push(f"Periodic supervisor check-in at turn {turns_done}: accepted_mutations={accepted_mutations}, cost_micro_usd={cost_micro_usd}, completed_steps={completed_steps.len()}, failed_attempts={failed_attempts.len()}.\n")
    let start_c = if completed_steps.len() > 8 { completed_steps.len() - 8 } else { 0 }
    if start_c < completed_steps.len() {
        sb.push("Recent steps: ")
        let mut i = start_c
        while i < completed_steps.len() {
            if i > start_c {
                sb.push(", ")
            }
            sb.push(completed_steps[i])
            i += 1
        }
        sb.push("\n")
    }
    let start_f = if failed_attempts.len() > 4 { failed_attempts.len() - 4 } else { 0 }
    if start_f < failed_attempts.len() {
        sb.push("Recent failures: ")
        let mut j = start_f
        while j < failed_attempts.len() {
            if j > start_f {
                sb.push(" | ")
            }
            let fa = failed_attempts[j]
            sb.push(if fa.len() > 120 { fa[..120] } else { fa })
            j += 1
        }
        sb.push("\n")
    }
    sb.push("Decide whether to continue, compact history into a handover summary, or stop. Return STRICT JSON ONLY: {\"action\":\"continue\"|\"handover\"|\"stop\",\"guidance\":\"concise guidance\"}.")
    return sb.to_str()
}

priv fn build_supervisor_handover_message(
    task: str,
    turns_done: i64,
    accepted_mutations: i64,
    completed_steps: [str],
    guidance: str
) -> str {
    let sb = StrBuf.new(1024)
    sb.push("[supervisor handover] Context compacted after ")
    sb.push_i64(turns_done)
    sb.push(" turns (accepted_mutations=")
    sb.push_i64(accepted_mutations)
    sb.push("). Worktree files and tracked revisions are intact.\n\nOriginal task:\n")
    sb.push(if task.len() > 2000 { task[..2000] + "..." } else { task })
    let start_c = if completed_steps.len() > 16 { completed_steps.len() - 16 } else { 0 }
    if start_c < completed_steps.len() {
        sb.push("\n\nRecent completed steps:\n")
        let mut i = start_c
        while i < completed_steps.len() {
            sb.push("- ")
            sb.push(completed_steps[i])
            sb.push("\n")
            i += 1
        }
    }
    if guidance.trim() != "" {
        sb.push("\nSupervisor guidance:\n")
        sb.push(guidance.trim())
        sb.push("\n")
    }
    sb.push("\nContinue directly from the current worktree state without repeating completed work, verify with tests, and call `submit` when done.")
    return sb.to_str()
}

fn tool_category(name: str) -> str {
    if is_read_only_tool(name) {
        return "read"
    }
    if name == "edit" or name == "edit_file" or name == "write" or name == "write_file" {
        return "edit"
    }
    if name == "run" or name == "job_start" or name == "job_status" or name == "job_logs" or name == "job_kill" or name == "job_list" or name == "delegate" {
        return "exec"
    }
    return "read"
}

priv fn empty_outcome(cat: str, t0: i64, t1: i64) -> ToolExecOutcome {
    return ToolExecOutcome(
        ok: false,
        output: "",
        is_submit: false,
        submission: "",
        category: cat,
        start_ms: t0,
        end_ms: t1,
        duration_ms: max(t1 - t0, 0),
        queue_wait_ms: 0,
        exit_code: 0,
        files_scanned: 0,
        bytes_scanned: 0,
        matches: 0,
        ran_check: false,
        check_ok: true,
        check_exit_code: 0,
        check_start_ms: 0,
        check_end_ms: 0,
        check_ms: 0,
        check_queue_wait_ms: 0
    )
}

priv fn dispatch_read_only_tool(coord: Mutex<Coordinator>, workdir: str, spill_dir: str, tc: ToolCall) -> ToolExecOutcome needs { fs, exec, env, clock, async } {
    let none_roots: [str] = []
    return dispatch_read_only_tool_ex(coord, workdir, spill_dir, tc, none_roots)
}

priv fn dispatch_read_only_tool_ex(coord: Mutex<Coordinator>, workdir: str, spill_dir: str, tc: ToolCall, read_roots: [str]) -> ToolExecOutcome needs { fs, exec, env, clock, async } {
    let eff_roots = if read_roots.len() > 0 { read_roots } else { load_read_roots(workdir) }
    let t0 = now_ms()
    let mut matches: i64 = 0
    let mut files_scanned: i64 = 0
    let mut bytes_scanned: i64 = 0
    let mut q_wait: i64 = 0
    let mut res: Result<str, str> = Err(f"unknown_read_tool: {tc.name}")
    if tc.name == "read" or tc.name == "read_file" {
        let path = parse_json_str_or(tc.input_json, "path", "")
        let start_line = parse_json_i64_or(tc.input_json, "start_line", 1)
        let max_lines = parse_json_i64_or(tc.input_json, "max_lines", 400)
        res = tool_read_ex(workdir, path, start_line, max_lines, eff_roots)
    } else if tc.name == "search" or tc.name == "grep" {
        let pattern = parse_json_str_or(tc.input_json, "pattern", "")
        let path_filter = parse_json_str_or(tc.input_json, "path", "")
        let glob_filter = parse_json_str_or(tc.input_json, "glob", "")
        let max_matches = parse_json_i64_or(tc.input_json, "max_matches", 50)
        let context_lines = parse_json_i64_or(tc.input_json, "context_lines", 0)
        q_wait = coord_acquire_os_io(coord)
        match tool_search_fast_ex(workdir, pattern, path_filter, glob_filter, max_matches, eff_roots, context_lines) {
            Ok(tup) {
                let (out, m, fs_cnt, bs_cnt) = tup
                matches = m
                files_scanned = fs_cnt
                bytes_scanned = bs_cnt
                res = Ok(out)
            }
            Err(e) {
                res = Err(e)
            }
        }
        coord_release_os_io(coord)
    } else if tc.name == "find_files" {
        let pattern = parse_json_str_or(tc.input_json, "pattern", "")
        let max_files = parse_json_i64_or(tc.input_json, "max_files", 200)
        q_wait = coord_acquire_os_io(coord)
        res = tool_find_files_ex(workdir, pattern, max_files, eff_roots)
        coord_release_os_io(coord)
    } else if tc.name == "outline" {
        let path = parse_json_str_or(tc.input_json, "path", "")
        let max_symbols = parse_json_i64_or(tc.input_json, "max_symbols", 200)
        let filter = parse_json_str_or(tc.input_json, "filter", "")
        let start_line = parse_json_i64_or(tc.input_json, "start_line", 0)
        let end_line = parse_json_i64_or(tc.input_json, "end_line", 0)
        res = tool_outline_filtered(workdir, path, max_symbols, filter, start_line, end_line, eff_roots)
    } else if tc.name == "lsp_info" {
        let path = parse_json_str_or(tc.input_json, "path", "")
        let action = parse_json_str_or(tc.input_json, "action", "detect")
        let line = parse_json_i64_or(tc.input_json, "line", 0)
        let col = parse_json_i64_or(tc.input_json, "col", 0)
        res = tool_lsp_info(workdir, path, action, line, col)
    } else if tc.name == "list_dir" {
        let path = parse_json_str_or(tc.input_json, "path", ".")
        res = tool_list_dir_ex(workdir, path, eff_roots)
    } else if tc.name == "artifact" {
        let name = parse_json_str_or(tc.input_json, "artifact", "")
        let start_line = parse_json_i64_or(tc.input_json, "start_line", 1)
        let max_lines = parse_json_i64_or(tc.input_json, "max_lines", 100)
        res = tool_artifact(spill_dir, name, start_line, max_lines)
    }
    let t1 = now_ms()
    let dur = max(t1 - t0, 0)
    return match res {
        Ok(out) => ToolExecOutcome(
            ok: true,
            output: out,
            is_submit: false,
            submission: "",
            category: "read",
            start_ms: t0,
            end_ms: t1,
            duration_ms: dur,
            queue_wait_ms: q_wait,
            exit_code: 0,
            files_scanned: files_scanned,
            bytes_scanned: bytes_scanned,
            matches: matches,
            ran_check: false,
            check_ok: true,
            check_exit_code: 0,
            check_start_ms: 0,
            check_end_ms: 0,
            check_ms: 0,
            check_queue_wait_ms: 0
        )
        Err(e) => ToolExecOutcome(
            ok: false,
            output: e,
            is_submit: false,
            submission: "",
            category: "read",
            start_ms: t0,
            end_ms: t1,
            duration_ms: dur,
            queue_wait_ms: q_wait,
            exit_code: 1,
            files_scanned: files_scanned,
            bytes_scanned: bytes_scanned,
            matches: matches,
            ran_check: false,
            check_ok: true,
            check_exit_code: 0,
            check_start_ms: 0,
            check_end_ms: 0,
            check_ms: 0,
            check_queue_wait_ms: 0
        )
    }
}

priv fn read_roots_join(roots: [str]) -> str {
    return str_join(roots, "\n")
}

priv fn read_roots_split(raw: str) -> [str] {
    let mut out: [str] = []
    if raw == "" {
        return out
    }
    for p in raw.split("\n") {
        if p != "" {
            out.push(p)
        }
    }
    return out
}

priv fn read_only_worker(
    idx: i64,
    coord: Mutex<Coordinator>,
    workdir: str,
    spill_dir: str,
    tc: ToolCall,
    read_roots_joined: str,
    ch: Channel<(i64, ToolExecOutcome)>
) needs { fs, exec, env, clock, async } {
    let roots = read_roots_split(read_roots_joined)
    let out = dispatch_read_only_tool_ex(coord, workdir, spill_dir, tc, roots)
    send(ch, (idx, out))
}

priv fn resolve_known_rev(known_revs: Map<str, str>, rel_path: str) -> str {
    let key = match normalize_rel_path(rel_path) {
        Ok(p) => p
        Err(_) => rel_path.trim()
    }
    if key == "" {
        return ""
    }
    return match known_revs.get(key) {
        Some(v) => v
        None => ""
    }
}

priv fn record_known_rev(mut known_revs: Map<str, str>, rel_path: str, rev: str) {
    if rev == "" {
        return
    }
    let key = match normalize_rel_path(rel_path) {
        Ok(p) => p
        Err(_) => rel_path.trim()
    }
    if key != "" {
        known_revs.set(key, rev)
    }
}

priv fn is_noop_mutation_output(output: str) -> bool {
    for line in output.lines() {
        return line.starts_with("ok ") and line.ends_with(" changed=false noop_write=true")
    }
    return false
}

fn classify_tool_rejection_reason(tool_name: str, ok: bool, output: str) -> str {
    if ok {
        return ""
    }
    let trimmed = output.trim()
    if trimmed.starts_with("owned_file_violation:") {
        return "owned_file_violation"
    }
    if trimmed.starts_with("stale_revision:") {
        return "stale_revision"
    }
    if trimmed.starts_with("stale_anchor:") {
        return "stale_anchor"
    }
    if trimmed.starts_with("missing_revision:") {
        return "missing_revision"
    }
    if trimmed.starts_with("file_exists:") {
        return "file_exists_unread"
    }
    if trimmed.starts_with("large_file_write_blocked:") {
        return "large_file_write_blocked"
    }
    if trimmed.starts_with("file_not_found:") {
        return "file_not_found"
    }
    if trimmed.starts_with("progress_guard:") {
        return "progress_guard"
    }
    if trimmed.starts_with("path_sandbox:") {
        return "path_sandbox"
    }
    if trimmed.starts_with("hashline:") {
        return "hashline_error"
    }
    if trimmed.starts_with("edit: old_text_not_found") {
        return "old_text_not_found"
    }
    if trimmed.starts_with("edit: old_text_not_unique") {
        return "old_text_not_unique"
    }
    if trimmed.starts_with("edit: missing") or trimmed.starts_with("write: missing") {
        return "missing_argument"
    }
    if trimmed.starts_with("submit_rejected:") {
        return "submit_rejected"
    }
    let is_mut = tool_name == "edit" or tool_name == "edit_file" or tool_name == "write" or tool_name == "write_file"
    if not is_mut {
        return ""
    }
    let colon = trimmed.find(":")
    if colon > 0 and colon <= 40 {
        return trimmed[..colon].trim()
    }
    if trimmed.len() > 80 {
        return trimmed[..80]
    }
    return trimmed
}

priv fn dispatch_mutating_tool(
    workdir: str,
    spill_dir: str,
    step_id: i64,
    call_idx: i64,
    tc: ToolCall,
    owned_files: [str],
    allow_unrestricted: bool,
    coord: Mutex<Coordinator>,
    mut known_revs: Map<str, str>,
    mut job_reg: JobRegistry,
    block_run: bool,
    block_run_msg: str,
    plug_reg: PluginRegistry,
    hard_deadline_ms: i64
) -> ToolExecOutcome needs { fs, exec, env, clock, async } {
    let t0 = now_ms()
    if deadline_expired(hard_deadline_ms) {
        return hard_timeout_tool_outcome(tc.name)
    }
    if tc.name == "edit" or tc.name == "edit_file" {
        let path = parse_json_str_or(tc.input_json, "path", "")
        if not is_path_owned_strict(path, owned_files, allow_unrestricted) {
            let t1 = now_ms()
            let allowed = str_join(owned_files, ", ")
            return ToolExecOutcome(
                ok: false,
                output: f"owned_file_violation: path `{path}` is not in owned_files [{allowed}]",
                is_submit: false,
                submission: "",
                category: "edit",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
        let start_anchor = parse_json_str_or(tc.input_json, "start_anchor", "")
        let end_anchor = parse_json_str_or(tc.input_json, "end_anchor", "")
        let expected_sha = parse_json_str_or(tc.input_json, "expected_sha256", "")
        let expected_rev = parse_json_str_or(tc.input_json, "expected_rev", "")
        let mut res: Result<str, str> = Err("edit: missing arguments")
        let mut has_edits_arg = false
        match json_get_raw(tc.input_json, "edits") {
            Ok(_) => has_edits_arg = true,
            Err(_) => {}
        }
        if has_edits_arg {
            let mut mver = if expected_rev != "" { expected_rev } else { expected_sha }
            if mver == "" {
                mver = resolve_known_rev(known_revs, path)
            }
            res = match parse_edit_hunks(tc.input_json) {
                Ok(hunks) => tool_edit_multi_hunks(workdir, path, mver, hunks),
                Err(e) => Err(e)
            }
        } else if start_anchor != "" {
            let mut has_rep = false
            let mut rep = ""
            match json_get_str(tc.input_json, "replacement") {
                Ok(v) {
                    rep = v
                    has_rep = true
                }
                Err(_) {
                    match json_get_str(tc.input_json, "new_text") {
                        Ok(v) {
                            rep = v
                            has_rep = true
                        }
                        Err(_) {}
                    }
                }
            }
            if not has_rep {
                res = Err("edit: missing required `replacement` (or `new_text`) argument")
            } else {
                let mut ver = if expected_sha != "" { expected_sha } else { expected_rev }
                if ver == "" {
                    ver = resolve_known_rev(known_revs, path)
                }
                res = tool_edit_hashline(workdir, path, start_anchor, end_anchor, rep, ver)
            }
        } else {
            let mut old_text = parse_json_str_or(tc.input_json, "old_text", "")
            if old_text == "" {
                old_text = parse_json_str_or(tc.input_json, "old_str", "")
            }
            let mut has_new = false
            let mut new_text = ""
            match json_get_str(tc.input_json, "new_text") {
                Ok(v) {
                    new_text = v
                    has_new = true
                }
                Err(_) {
                    match json_get_str(tc.input_json, "new_str") {
                        Ok(v) {
                            new_text = v
                            has_new = true
                        }
                        Err(_) {}
                    }
                }
            }
            if not has_new {
                res = Err("edit: missing required `new_text` argument")
            } else {
                let mut ver = if expected_rev != "" { expected_rev } else { expected_sha }
                if ver == "" {
                    ver = resolve_known_rev(known_revs, path)
                }
                res = tool_edit(workdir, path, ver, old_text, new_text)
            }
        }
        let t1 = now_ms()
        let edit_dur = max(t1 - t0, 0)
        match res {
            Err(e) {
                return ToolExecOutcome(
                    ok: false,
                    output: e,
                    is_submit: false,
                    submission: "",
                    category: "edit",
                    start_ms: t0,
                    end_ms: t1,
                    duration_ms: edit_dur,
                    queue_wait_ms: 0,
                    exit_code: 1,
                    files_scanned: 0,
                    bytes_scanned: 0,
                    matches: 0,
                    ran_check: false,
                    check_ok: true,
                    check_exit_code: 0,
                    check_start_ms: 0,
                    check_end_ms: 0,
                    check_ms: 0,
                    check_queue_wait_ms: 0
                )
            }
            Ok(out) {
                record_known_rev(mut known_revs, path, extract_rev_token(out))
                let post_note = if not is_noop_mutation_output(out) {
                    run_post_edit_hooks(plug_reg, workdir, tc.name, path)
                } else {
                    ""
                }
                let out_with_hook = if post_note != "" { f"{out}{post_note}" } else { out }
                if path.ends_with(".mg") {
                    let (did_chk, chk_ok, chk_rc, chk_text, chk_wait, tc0, tc1) = run_worker_inline_check(coord, workdir, path, hard_deadline_ms)
                    let chk_dur = max(tc1 - tc0, 0)
                    let final_out = if did_chk { f"{out_with_hook}\n{chk_text}" } else { out_with_hook }
                    return ToolExecOutcome(
                        ok: true,
                        output: final_out,
                        is_submit: false,
                        submission: "",
                        category: "edit",
                        start_ms: t0,
                        end_ms: t1,
                        duration_ms: edit_dur,
                        queue_wait_ms: 0,
                        exit_code: 0,
                        files_scanned: 0,
                        bytes_scanned: 0,
                        matches: 0,
                        ran_check: did_chk,
                        check_ok: chk_ok,
                        check_exit_code: chk_rc,
                        check_start_ms: tc0,
                        check_end_ms: tc1,
                        check_ms: chk_dur,
                        check_queue_wait_ms: chk_wait
                    )
                }
                return ToolExecOutcome(
                    ok: true,
                    output: out_with_hook,
                    is_submit: false,
                    submission: "",
                    category: "edit",
                    start_ms: t0,
                    end_ms: t1,
                    duration_ms: edit_dur,
                    queue_wait_ms: 0,
                    exit_code: 0,
                    files_scanned: 0,
                    bytes_scanned: 0,
                    matches: 0,
                    ran_check: false,
                    check_ok: true,
                    check_exit_code: 0,
                    check_start_ms: 0,
                    check_end_ms: 0,
                    check_ms: 0,
                    check_queue_wait_ms: 0
                )
            }
        }
    }

    if tc.name == "write" or tc.name == "write_file" {
        let path = parse_json_str_or(tc.input_json, "path", "")
        if not is_path_owned_strict(path, owned_files, allow_unrestricted) {
            let t1 = now_ms()
            let allowed = str_join(owned_files, ", ")
            return ToolExecOutcome(
                ok: false,
                output: f"owned_file_violation: path `{path}` is not in owned_files [{allowed}]",
                is_submit: false,
                submission: "",
                category: "edit",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
        let expected_rev = parse_json_str_or(tc.input_json, "expected_rev", "")
        let expected_sha = parse_json_str_or(tc.input_json, "expected_sha256", "")
        let force_overwrite = match json_get_bool(tc.input_json, "force_overwrite") {
            Ok(b) => b
            Err(_) => false
        }
        let mut res: Result<str, str> = Err("write: missing required `content` argument")
        match json_get_str(tc.input_json, "content") {
            Ok(content) {
                let mut ver = if expected_rev != "" { expected_rev } else { expected_sha }
                if ver == "" {
                    ver = resolve_known_rev(known_revs, path)
                }
                res = tool_write_ex(workdir, path, ver, content, force_overwrite)
            }
            Err(_) {}
        }
        let t1 = now_ms()
        let wr_dur = max(t1 - t0, 0)
        match res {
            Err(e) {
                return ToolExecOutcome(
                    ok: false,
                    output: e,
                    is_submit: false,
                    submission: "",
                    category: "edit",
                    start_ms: t0,
                    end_ms: t1,
                    duration_ms: wr_dur,
                    queue_wait_ms: 0,
                    exit_code: 1,
                    files_scanned: 0,
                    bytes_scanned: 0,
                    matches: 0,
                    ran_check: false,
                    check_ok: true,
                    check_exit_code: 0,
                    check_start_ms: 0,
                    check_end_ms: 0,
                    check_ms: 0,
                    check_queue_wait_ms: 0
                )
            }
            Ok(out) {
                record_known_rev(mut known_revs, path, extract_rev_token(out))
                let post_note = if not is_noop_mutation_output(out) {
                    run_post_edit_hooks(plug_reg, workdir, tc.name, path)
                } else {
                    ""
                }
                let out_with_hook = if post_note != "" { f"{out}{post_note}" } else { out }
                if path.ends_with(".mg") {
                    let (did_chk, chk_ok, chk_rc, chk_text, chk_wait, tc0, tc1) = run_worker_inline_check(coord, workdir, path, hard_deadline_ms)
                    let chk_dur = max(tc1 - tc0, 0)
                    let final_out = if did_chk { f"{out_with_hook}\n{chk_text}" } else { out_with_hook }
                    return ToolExecOutcome(
                        ok: true,
                        output: final_out,
                        is_submit: false,
                        submission: "",
                        category: "edit",
                        start_ms: t0,
                        end_ms: t1,
                        duration_ms: wr_dur,
                        queue_wait_ms: 0,
                        exit_code: 0,
                        files_scanned: 0,
                        bytes_scanned: 0,
                        matches: 0,
                        ran_check: did_chk,
                        check_ok: chk_ok,
                        check_exit_code: chk_rc,
                        check_start_ms: tc0,
                        check_end_ms: tc1,
                        check_ms: chk_dur,
                        check_queue_wait_ms: chk_wait
                    )
                }
                return ToolExecOutcome(
                    ok: true,
                    output: out_with_hook,
                    is_submit: false,
                    submission: "",
                    category: "edit",
                    start_ms: t0,
                    end_ms: t1,
                    duration_ms: wr_dur,
                    queue_wait_ms: 0,
                    exit_code: 0,
                    files_scanned: 0,
                    bytes_scanned: 0,
                    matches: 0,
                    ran_check: false,
                    check_ok: true,
                    check_exit_code: 0,
                    check_start_ms: 0,
                    check_end_ms: 0,
                    check_ms: 0,
                    check_queue_wait_ms: 0
                )
            }
        }
    }

    if tc.name == "run" {
        let cmd = parse_json_str_or(tc.input_json, "cmd", "")
        let cmd_args = parse_json_str_list(tc.input_json, "args")
        if block_run and not is_verification_run_cmd(cmd, cmd_args) {
            let t1 = now_ms()
            let eff_msg = if block_run_msg.trim() != "" { block_run_msg } else { progress_guard_message() }
            return ToolExecOutcome(
                ok: false,
                output: eff_msg,
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
        let requested_timeout_ms = parse_json_i64_or(tc.input_json, "timeout_ms", 30000)
        let soft_arg = parse_json_i64_or(tc.input_json, "soft_timeout_ms", 0)
        let mut soft_ms = soft_arg
        if soft_ms <= 0 and cmd_args.len() == 0 {
            match env_get("MAGE_SOFT_CMD_TIMEOUT_MS") {
                Some(sv) => {
                    match sv.trim().parse_i64() {
                        Some(n) => {
                            if n > 0 {
                                soft_ms = n
                            }
                        }
                        None {}
                    }
                }
                None {}
            }
        }
        let wait_ms = match acquire_build_before_deadline(coord, hard_deadline_ms) {
            Ok(ms) => ms
            Err(_) => return hard_timeout_tool_outcome(tc.name)
        }
        let t_exec0 = now_ms()
        if deadline_expired(hard_deadline_ms) {
            coord_release_build(coord)
            return hard_timeout_tool_outcome(tc.name)
        }
        let defaulted_timeout = if requested_timeout_ms > 0 { requested_timeout_ms } else { 30000 }
        let timeout_ms = deadline_timeout(defaulted_timeout, hard_deadline_ms)
        if hard_deadline_ms <= 0 and soft_ms > 0 and cmd_args.len() == 0 {
            let hard_ms = max(timeout_ms, soft_ms * 4)
            let sres = run_command_soft(mut job_reg, workdir, cmd, soft_ms, hard_ms)
            let t_exec1 = now_ms()
            coord_release_build(coord)
            let exec_dur = max(t_exec1 - t_exec0, 0)
            return match sres {
                Ok(stup) => {
                    let (still_running, sout, src, _sjid) = stup
                    ToolExecOutcome(
                        ok: (not still_running) and src == 0,
                        output: sout,
                        is_submit: false,
                        submission: "",
                        category: "exec",
                        start_ms: t_exec0,
                        end_ms: t_exec1,
                        duration_ms: exec_dur,
                        queue_wait_ms: wait_ms,
                        exit_code: if still_running { -1 } else { src },
                        files_scanned: 0,
                        bytes_scanned: 0,
                        matches: 0,
                        ran_check: false,
                        check_ok: true,
                        check_exit_code: 0,
                        check_start_ms: 0,
                        check_end_ms: 0,
                        check_ms: 0,
                        check_queue_wait_ms: 0
                    )
                }
                Err(e) => ToolExecOutcome(
                    ok: false,
                    output: e,
                    is_submit: false,
                    submission: "",
                    category: "exec",
                    start_ms: t_exec0,
                    end_ms: t_exec1,
                    duration_ms: exec_dur,
                    queue_wait_ms: wait_ms,
                    exit_code: -1,
                    files_scanned: 0,
                    bytes_scanned: 0,
                    matches: 0,
                    ran_check: false,
                    check_ok: true,
                    check_exit_code: 0,
                    check_start_ms: 0,
                    check_end_ms: 0,
                    check_ms: 0,
                    check_queue_wait_ms: 0
                )
            }
        }
        let res = run_tool_command_before_deadline(workdir, spill_dir, step_id, call_idx, cmd, cmd_args, timeout_ms, hard_deadline_ms)
        let t_exec1 = now_ms()
        coord_release_build(coord)
        let exec_dur = max(t_exec1 - t_exec0, 0)
        return match res {
            Ok(pair) => {
                let (rc, out) = pair
                let unfinished = command_output_is_unfinished(out, rc)
                ToolExecOutcome(
                    ok: (not unfinished) and rc == 0,
                    output: out,
                    is_submit: false,
                    submission: "",
                    category: "exec",
                    start_ms: t_exec0,
                    end_ms: t_exec1,
                    duration_ms: exec_dur,
                    queue_wait_ms: wait_ms,
                    exit_code: if unfinished { -1 } else { rc },
                    files_scanned: 0,
                    bytes_scanned: 0,
                    matches: 0,
                    ran_check: false,
                    check_ok: true,
                    check_exit_code: 0,
                    check_start_ms: 0,
                    check_end_ms: 0,
                    check_ms: 0,
                    check_queue_wait_ms: 0
                )
            }
            Err(e) => ToolExecOutcome(
                ok: false,
                output: e,
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t_exec0,
                end_ms: t_exec1,
                duration_ms: exec_dur,
                queue_wait_ms: wait_ms,
                exit_code: -1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
    }

    if tc.name == "job_start" {
        let cmd = parse_json_str_or(tc.input_json, "cmd", "")
        let rel_cwd = parse_json_str_or(tc.input_json, "cwd", "")
        let timeout_ms = parse_json_i64_or(tc.input_json, "timeout_ms", 300000)
        let eff_cwd = if rel_cwd.trim() == "" or rel_cwd.trim() == "." {
            workdir
        } else {
            match safe_resolve_path(workdir, rel_cwd) {
                Ok(p) => p
                Err(e) => {
                    let t1 = now_ms()
                    return ToolExecOutcome(
                        ok: false,
                        output: e,
                        is_submit: false,
                        submission: "",
                        category: "exec",
                        start_ms: t0,
                        end_ms: t1,
                        duration_ms: max(t1 - t0, 0),
                        queue_wait_ms: 0,
                        exit_code: 1,
                        files_scanned: 0,
                        bytes_scanned: 0,
                        matches: 0,
                        ran_check: false,
                        check_ok: true,
                        check_exit_code: 0,
                        check_start_ms: 0,
                        check_end_ms: 0,
                        check_ms: 0,
                        check_queue_wait_ms: 0
                    )
                }
            }
        }
        if deadline_expired(hard_deadline_ms) {
            return hard_timeout_tool_outcome(tc.name)
        }
        let job_timeout = deadline_timeout(job_effective_timeout_ms(timeout_ms), hard_deadline_ms)
        if job_timeout < 1000 {
            return hard_timeout_tool_outcome(tc.name)
        }
        let jres = job_start(mut job_reg, cmd, eff_cwd, job_timeout)
        let t1 = now_ms()
        return match jres {
            Ok(j) => ToolExecOutcome(
                ok: true,
                output: f"job_id={j.id} status={job_status_str(j.status)} log_path={j.log_path} timeout_ms={j.timeout_ms}",
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 0,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
            Err(e) => ToolExecOutcome(
                ok: false,
                output: e,
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
    }

    if tc.name == "job_status" {
        let jid = parse_json_str_or(tc.input_json, "job_id", "")
        let req_wait = clamp(parse_json_i64_or(tc.input_json, "wait_ms", 0), 0, 30000)
        let mut jres = job_status(mut job_reg, jid)
        if req_wait > 0 {
            let wait_until = now_ms() + req_wait
            while now_ms() < wait_until and not deadline_expired(hard_deadline_ms) {
                let still_running = match jres {
                    Ok(j) => job_status_str(j.status) == "running",
                    Err(_) => false,
                }
                if not still_running {
                    break
                }
                sleep_ms(200)
                jres = job_status(mut job_reg, jid)
            }
        }
        let t1 = now_ms()
        return match jres {
            Ok(j) => ToolExecOutcome(
                ok: true,
                output: f"job_id={j.id} status={job_status_str(j.status)} exit_code={j.exit_code} started_at_ms={j.started_at_ms} finished_at_ms={j.finished_at_ms}",
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 0,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
            Err(e) => ToolExecOutcome(
                ok: false,
                output: e,
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
    }

    if tc.name == "job_logs" {
        let jid = parse_json_str_or(tc.input_json, "job_id", "")
        let tail_lines = parse_json_i64_or(tc.input_json, "tail_lines", 200)
        let max_bytes = parse_json_i64_or(tc.input_json, "max_bytes", 8192)
        let jres = job_logs(job_reg, jid, tail_lines, max_bytes)
        let t1 = now_ms()
        return match jres {
            Ok(txt) => ToolExecOutcome(
                ok: true,
                output: txt,
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 0,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
            Err(e) => ToolExecOutcome(
                ok: false,
                output: e,
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
    }

    if tc.name == "job_kill" {
        let jid = parse_json_str_or(tc.input_json, "job_id", "")
        let jres = job_kill(mut job_reg, jid)
        let t1 = now_ms()
        return match jres {
            Ok(j) => ToolExecOutcome(
                ok: true,
                output: f"job_id={j.id} status={job_status_str(j.status)} exit_code={j.exit_code}",
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 0,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
            Err(e) => ToolExecOutcome(
                ok: false,
                output: e,
                is_submit: false,
                submission: "",
                category: "exec",
                start_ms: t0,
                end_ms: t1,
                duration_ms: max(t1 - t0, 0),
                queue_wait_ms: 0,
                exit_code: 1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
    }

    if tc.name == "job_list" {
        let jobs = job_list(mut job_reg)
        let sb = StrBuf.new(256)
        sb.push("jobs=")
        sb.push_i64(jobs.len())
        for j in jobs {
            sb.push(f"\n{j.id} status={job_status_str(j.status)} exit_code={j.exit_code} cmd={j.cmd}")
        }
        let t1 = now_ms()
        return ToolExecOutcome(
            ok: true,
            output: sb.to_str(),
            is_submit: false,
            submission: "",
            category: "exec",
            start_ms: t0,
            end_ms: t1,
            duration_ms: max(t1 - t0, 0),
            queue_wait_ms: 0,
            exit_code: 0,
            files_scanned: 0,
            bytes_scanned: 0,
            matches: 0,
            ran_check: false,
            check_ok: true,
            check_exit_code: 0,
            check_start_ms: 0,
            check_end_ms: 0,
            check_ms: 0,
            check_queue_wait_ms: 0
        )
    }

    if tc.name == "submit" or tc.name == "submit_task" {
        let summary = parse_json_str_or(tc.input_json, "summary", "")
        let res = tool_submit(summary)
        let t1 = now_ms()
        let dur = max(t1 - t0, 0)
        return match res {
            Ok(out) => ToolExecOutcome(
                ok: true,
                output: out,
                is_submit: true,
                submission: summary,
                category: "read",
                start_ms: t0,
                end_ms: t1,
                duration_ms: dur,
                queue_wait_ms: 0,
                exit_code: 0,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
            Err(e) => ToolExecOutcome(
                ok: false,
                output: e,
                is_submit: false,
                submission: "",
                category: "read",
                start_ms: t0,
                end_ms: t1,
                duration_ms: dur,
                queue_wait_ms: 0,
                exit_code: 1,
                files_scanned: 0,
                bytes_scanned: 0,
                matches: 0,
                ran_check: false,
                check_ok: true,
                check_exit_code: 0,
                check_start_ms: 0,
                check_end_ms: 0,
                check_ms: 0,
                check_queue_wait_ms: 0
            )
        }
    }

    match plugins_find_tool(plug_reg, tc.name) {
        Ok(ptdef) {
            let pres = run_plugin_tool_before_deadline(ptdef, tc.input_json, workdir, hard_deadline_ms)
            let t1 = now_ms()
            let dur = max(t1 - t0, 0)
            return match pres {
                Ok(pair) => {
                    let (p_ok, p_out) = pair
                    ToolExecOutcome(
                        ok: p_ok,
                        output: p_out,
                        is_submit: false,
                        submission: "",
                        category: "exec",
                        start_ms: t0,
                        end_ms: t1,
                        duration_ms: dur,
                        queue_wait_ms: 0,
                        exit_code: if p_ok { 0 } else { 1 },
                        files_scanned: 0,
                        bytes_scanned: 0,
                        matches: 0,
                        ran_check: false,
                        check_ok: true,
                        check_exit_code: 0,
                        check_start_ms: 0,
                        check_end_ms: 0,
                        check_ms: 0,
                        check_queue_wait_ms: 0
                    )
                }
                Err(e) => ToolExecOutcome(
                    ok: false,
                    output: e,
                    is_submit: false,
                    submission: "",
                    category: "exec",
                    start_ms: t0,
                    end_ms: t1,
                    duration_ms: dur,
                    queue_wait_ms: 0,
                    exit_code: 1,
                    files_scanned: 0,
                    bytes_scanned: 0,
                    matches: 0,
                    ran_check: false,
                    check_ok: true,
                    check_exit_code: 0,
                    check_start_ms: 0,
                    check_end_ms: 0,
                    check_ms: 0,
                    check_queue_wait_ms: 0
                )
            }
        }
        Err(_) {}
    }

    let t1 = now_ms()
    let dur = max(t1 - t0, 0)
    return ToolExecOutcome(
        ok: false,
        output: f"unknown_tool: {tc.name}",
        is_submit: false,
        submission: "",
        category: "read",
        start_ms: t0,
        end_ms: t1,
        duration_ms: dur,
        queue_wait_ms: 0,
        exit_code: 1,
        files_scanned: 0,
        bytes_scanned: 0,
        matches: 0,
        ran_check: false,
        check_ok: true,
        check_exit_code: 0,
        check_start_ms: 0,
        check_end_ms: 0,
        check_ms: 0,
        check_queue_wait_ms: 0
    )
}

fn execute_tool_batch_with_jobs_ext(
    workdir: str,
    spill_dir: str,
    step_id: i64,
    calls: [ToolCall],
    owned_files: [str],
    allow_unrestricted: bool,
    coord: Mutex<Coordinator>,
    mut known_revs: Map<str, str>,
    mut job_reg: JobRegistry,
    is_team_mode: bool,
    allow_noop: bool,
    accepted_mutations: i64,
    turns_since_mutation: i64,
    plug_reg: PluginRegistry
) -> [ToolExecOutcome] needs { fs, exec, env, clock, async } {
    let none_roots: [str] = []
    let mut g = repeat_call_guard_new()
    return execute_tool_batch_with_jobs_ext2(
        workdir,
        spill_dir,
        step_id,
        calls,
        owned_files,
        allow_unrestricted,
        coord,
        mut known_revs,
        mut job_reg,
        is_team_mode,
        allow_noop,
        accepted_mutations,
        turns_since_mutation,
        plug_reg,
        none_roots,
        mut g,
        0,
        false
    )
}

priv fn hard_timeout_tool_outcome(name: str) -> ToolExecOutcome needs { clock } {
    let t = now_ms()
    let mut out = empty_outcome(tool_category(name), t, t)
    out.output = "hard_timeout"
    out.exit_code = -1
    return out
}

priv fn run_plugin_tool_before_deadline(ptdef: PluginToolDef, input_json: str, workdir: str, deadline_ms: i64) -> Result<(bool, str), str> needs { exec, clock } {
    if deadline_ms <= 0 {
        return plugins_exec_tool(ptdef, input_json, workdir)
    }
    if deadline_expired(deadline_ms) {
        return Err("hard_timeout")
    }
    let envm: Map<str, str> = {}
    envm.set("MAGE_TOOL_NAME", ptdef.name)
    envm.set("MAGE_REPO_DIR", workdir)
    let cap = deadline_timeout(plugins_clamp_timeout(ptdef.timeout_ms), deadline_ms)
    let (rc, out, err) = exec_run_ex(ptdef.command, ptdef.args, workdir, envm, input_json, cap)?
    return Ok((rc == 0, plugins_bound_combined(out, err, 16384)))
}
priv fn run_tool_command_before_deadline(workdir: str, spill_dir: str, step_id: i64, call_idx: i64, cmd: str, args: [str], timeout_ms: i64, deadline_ms: i64) -> Result<(i64, str), str> needs { clock, fs, exec } {
    if deadline_expired(deadline_ms) {
        return Err("hard_timeout")
    }
    let cap = deadline_timeout(timeout_ms, deadline_ms)
    let mut run_cmd = cmd
    let mut run_args = args
    if deadline_ms > 0 and cap < 100 {
        let clean_cmd = cmd.trim()
        if clean_cmd == "" {
            return Err("run: cmd must not be empty")
        }
        let mut timed_args = ["--signal=KILL", "--", f"{cap}e-3"]
        if args.len() == 0 and needs_shell_fallback(clean_cmd) {
            timed_args.push("/bin/sh")
            timed_args.push("-c")
        }
        timed_args.push(clean_cmd)
        for arg in args {
            timed_args.push(arg)
        }
        run_cmd = "timeout"
        run_args = timed_args
    }
    let result = tool_run_ex(workdir, spill_dir, step_id, call_idx, run_cmd, run_args, cap)
    match result {
        Err(e) {
            let artifact = extract_tool_artifact_name(e)
            if e.starts_with("run_error: ") and artifact != "" {
                let diagnostic = fs_read_text(f"{spill_dir}/{artifact}").unwrap_or("")
                if diagnostic.len() > 0 and diagnostic.len() < 512 {
                    return Err(f"{e}\n{diagnostic.trim()}")
                }
            }
        }
        Ok(_) {}
    }
    return result
}

priv fn run_worker_inline_check(coord: Mutex<Coordinator>, workdir: str, path: str, deadline: i64) -> (bool, bool, i64, str, i64, i64, i64) needs { fs, exec, env, clock, async } {
    let acquired = acquire_build_before_deadline(coord, deadline)
    let started = now_ms()
    if acquired.is_err() { return (true, false, -1, "check_status=failed: build permit unavailable", 0, started, started) }
    let (ran, ok, rc, output) = run_inline_magic_check_timeout(workdir, path, deadline_timeout(10000, deadline))
    coord_release_build(coord)
    return (ran, ok, rc, output, acquired.unwrap_or(0), started, now_ms())
}

priv fn trace_rejected_submit(handle: TraceHandle, task_id: str, worker_id: str, turn: i64, name: str, reason: str) needs { fs, clock } {
    let now = now_ms()
    trace_emit_tool_call_ex(handle, task_id, worker_id, turn, name, "read", now, now, 0, 0, 1, 0, 0, 0, false, reason)
}

priv fn trace_inline_check(trace_handle: TraceHandle, task_id: str, worker_id: str, turns_done: i64, oc: ToolExecOutcome) needs { fs, clock } {
    if oc.ran_check {
        trace_emit_tool_call(
            trace_handle,
            task_id,
            worker_id,
            turns_done,
            "magic_check",
            "check",
            oc.check_start_ms,
            oc.check_end_ms,
            oc.check_ms,
            oc.check_queue_wait_ms,
            oc.check_exit_code,
            0,
            0,
            0,
            oc.check_ok
        )
    }
}

fn execute_tool_batch_with_jobs_ext2(
    workdir: str,
    spill_dir: str,
    step_id: i64,
    calls: [ToolCall],
    owned_files: [str],
    allow_unrestricted: bool,
    coord: Mutex<Coordinator>,
    mut known_revs: Map<str, str>,
    mut job_reg: JobRegistry,
    is_team_mode: bool,
    allow_noop: bool,
    accepted_mutations: i64,
    turns_since_mutation: i64,
    plug_reg: PluginRegistry,
    read_roots: [str],
    mut guard: RepeatCallGuard,
    hard_deadline_ms: i64,
    persist_tools: bool
) -> [ToolExecOutcome] needs { fs, exec, env, clock, async } {
    let n = calls.len()
    let mut outcomes: [ToolExecOutcome] = []
    let mut init_i: i64 = 0
    while init_i < n {
        outcomes.push(hard_timeout_tool_outcome(calls[init_i].name))
        init_i += 1
    }

    let mut batch_mutations: i64 = 0
    let mut i: i64 = 0
    while i < n {
        if deadline_expired(hard_deadline_ms) {
            break
        }
        if is_read_only_tool(calls[i].name) {
            let start = i
            while i < n and is_read_only_tool(calls[i].name) {
                i += 1
            }
            let mut runnable: [i64] = []
            let mut h_idx = start
            while h_idx < i and not deadline_expired(hard_deadline_ms) {
                let ht0 = now_ms()
                let (h_blocked, h_reason) = run_pre_tool_hooks(plug_reg, workdir, calls[h_idx].name, calls[h_idx].input_json)
                if h_blocked {
                    let ht1 = now_ms()
                    let mut boc = empty_outcome("read", ht0, ht1)
                    boc.ok = false
                    boc.output = h_reason
                    boc.exit_code = 1
                    outcomes[h_idx] = boc
                } else {
                    runnable.push(h_idx)
                }
                h_idx += 1
            }
            let mut count: i64 = 0
            while count < runnable.len() {
                let rc = calls[runnable[count]]
                let ckey = make_repeat_call_key(rc.name, rc.input_json)
                let rcnt = repeat_call_guard_note(mut guard, ckey)
                if repeat_call_is_blocked(rcnt) {
                    let bt0 = now_ms()
                    let mut lbo = empty_outcome("read", bt0, bt0)
                    lbo.ok = false
                    lbo.output = repeat_call_guard_message(rc.name, rc.input_json, rcnt)
                    lbo.exit_code = 1
                    outcomes[runnable[count]] = lbo
                    runnable[count] = -1
                }
                count += 1
            }
            let mut live_runnable: [i64] = []
            for ri in runnable {
                if ri >= 0 {
                    live_runnable.push(ri)
                }
            }
            let count2 = live_runnable.len()
            if hard_deadline_ms > 0 {
                for read_idx in live_runnable {
                    if deadline_expired(hard_deadline_ms) {
                        break
                    }
                    outcomes[read_idx] = dispatch_read_only_tool_ex(coord, workdir, spill_dir, calls[read_idx], read_roots)
                }
            } else if count2 >= 2 {
                let ch: Channel<(i64, ToolExecOutcome)> = chan(count2)
                let roots_joined = read_roots_join(read_roots)
                scope {
                    for orig_j in live_runnable {
                        spawn read_only_worker(orig_j, coord, workdir, spill_dir, calls[orig_j], roots_joined, ch)
                    }
                }
                let mut collected: i64 = 0
                while collected < count2 {
                    let (orig_idx, out) = recv(ch)
                    if orig_idx >= 0 and orig_idx < n {
                        outcomes[orig_idx] = out
                    }
                    collected += 1
                }
            } else if count2 == 1 {
                let only_idx = live_runnable[0]
                outcomes[only_idx] = dispatch_read_only_tool_ex(coord, workdir, spill_dir, calls[only_idx], read_roots)
            }
            let mut r_idx = start
            while r_idx < i {
                let rc_name = calls[r_idx].name
                if (rc_name == "read" or rc_name == "read_file") and outcomes[r_idx].ok {
                    let rpath = parse_json_str_or(calls[r_idx].input_json, "path", "")
                    record_known_rev(mut known_revs, rpath, extract_rev_token(outcomes[r_idx].output))
                } else if (rc_name == "search" or rc_name == "grep") and outcomes[r_idx].ok {
                    let spath = parse_json_str_or(calls[r_idx].input_json, "path", "")
                    if spath != "" and spath != "." {
                        let srev = extract_header_rev_token(outcomes[r_idx].output)
                        if srev != "" {
                            record_known_rev(mut known_revs, spath, srev)
                        }
                    }
                }
                r_idx += 1
            }
        } else {
            let tracked = persist_tools and tool_changes_candidate(calls[i].name)
            let prior: ([str], (str, str)) = if tracked {
                match start_worker_tool(workdir, calls[i], hard_deadline_ms) {
                    Ok(entries) => entries
                    Err(e) {
                        outcomes[i] = rejection_outcome(outcomes[i], f"worker journal: {e}")
                        break
                    }
                }
            } else { ([], ("", "")) }
            let ht0 = now_ms()
            let (h_blocked, h_reason) = run_pre_tool_hooks(plug_reg, workdir, calls[i].name, calls[i].input_json)
            if h_blocked {
                let ht1 = now_ms()
                let mut boc = empty_outcome(tool_category(calls[i].name), ht0, ht1)
                boc.ok = false
                boc.output = h_reason
                boc.exit_code = 1
                outcomes[i] = boc
                if tracked {
                    match finish_worker_tool(workdir, calls[i], boc, prior, false) {
                        Ok(_) {}
                        Err(e) {
                            outcomes[i] = rejection_outcome(boc, f"worker journal: {e}")
                            break
                        }
                    }
                }
                i += 1
                continue
            }
            let cur_muts = max(accepted_mutations + batch_mutations, 0)
            let safe_tsm = max(turns_since_mutation, 0)
            let pg_soft_only = env_get("MAGE_PROGRESS_GUARD_MODE").unwrap_or("nudge").trim().to_lower() != "block"
            let pg_action = progress_guard_action(is_team_mode, allow_noop, cur_muts, safe_tsm, pg_soft_only)
            let block_run = pg_action == "hard_block"
            let block_msg = progress_guard_message_for_state(is_team_mode, cur_muts)
            let mut oc = dispatch_mutating_tool(workdir, spill_dir, step_id, i, calls[i], owned_files, allow_unrestricted, coord, mut known_revs, mut job_reg, block_run, block_msg, plug_reg, hard_deadline_ms)
            let cname = calls[i].name
            if pg_action == "soft_warn" and cname == "run" {
                let rcmd = parse_json_str_or(calls[i].input_json, "cmd", "")
                let rargs = parse_json_str_list(calls[i].input_json, "args")
                if not is_verification_run_cmd(rcmd, rargs) {
                    oc.output = oc.output + "\n" + soft_progress_warn_message_for_state(safe_tsm, cur_muts)
                }
            }
            if oc.ok and (cname == "edit" or cname == "edit_file" or cname == "write" or cname == "write_file") and not is_noop_mutation_output(oc.output) {
                batch_mutations += 1
            }
            outcomes[i] = oc
            if tracked {
                match finish_worker_tool(workdir, calls[i], oc, prior, deadline_expired(hard_deadline_ms)) {
                    Ok(_) {}
                    Err(e) {
                        outcomes[i] = rejection_outcome(oc, f"worker journal: {e}")
                        break
                    }
                }
            }
            i += 1
        }
    }
    return outcomes
}

fn execute_tool_batch_with_jobs(
    workdir: str,
    spill_dir: str,
    step_id: i64,
    calls: [ToolCall],
    owned_files: [str],
    allow_unrestricted: bool,
    coord: Mutex<Coordinator>,
    mut known_revs: Map<str, str>,
    mut job_reg: JobRegistry,
    is_team_mode: bool,
    allow_noop: bool,
    accepted_mutations: i64,
    turns_since_mutation: i64
) -> [ToolExecOutcome] needs { fs, exec, env, clock, async } {
    let plug_reg = match plugins_load_dir(workdir) {
        Ok(r) => r
        Err(_) => plugin_registry_empty()
    }
    return execute_tool_batch_with_jobs_ext(
        workdir,
        spill_dir,
        step_id,
        calls,
        owned_files,
        allow_unrestricted,
        coord,
        mut known_revs,
        mut job_reg,
        is_team_mode,
        allow_noop,
        accepted_mutations,
        turns_since_mutation,
        plug_reg
    )
}

fn execute_tool_batch_with_state(
    workdir: str,
    spill_dir: str,
    step_id: i64,
    calls: [ToolCall],
    owned_files: [str],
    coord: Mutex<Coordinator>,
    mut known_revs: Map<str, str>,
    is_team_mode: bool,
    allow_noop: bool,
    accepted_mutations: i64,
    turns_since_mutation: i64
) -> [ToolExecOutcome] needs { fs, exec, env, clock, async } {
    let mut tmp_jobs = job_registry_new(f"{spill_dir}/jobs")
    let plug_reg = match plugins_load_dir(workdir) {
        Ok(r) => r,
        Err(_) => plugin_registry_empty()
    }
    let roots = load_read_roots(workdir)
    let mut guard = repeat_call_guard_new()
    let allow_unrestricted = not is_team_mode
    let res = execute_tool_batch_with_jobs_ext2(
        workdir,
        spill_dir,
        step_id,
        calls,
        owned_files,
        allow_unrestricted,
        coord,
        mut known_revs,
        mut tmp_jobs,
        is_team_mode,
        allow_noop,
        accepted_mutations,
        turns_since_mutation,
        plug_reg,
        roots,
        mut guard,
        0,
        false
    )
    let _ = job_cleanup_all(mut tmp_jobs)
    return res
}

fn execute_tool_batch_scoped(
    workdir: str,
    spill_dir: str,
    step_id: i64,
    calls: [ToolCall],
    owned_files: [str],
    coord: Mutex<Coordinator>
) -> [ToolExecOutcome] needs { fs, exec, env, clock, async } {
    let mut known_revs: Map<str, str> = {}
    return execute_tool_batch_with_state(workdir, spill_dir, step_id, calls, owned_files, coord, mut known_revs, false, true, 0, 0)
}

fn execute_tool_batch(
    workdir: str,
    spill_dir: str,
    step_id: i64,
    calls: [ToolCall],
    coord: Mutex<Coordinator>
) -> [ToolExecOutcome] needs { fs, exec, env, clock, async } {
    let no_owned: [str] = []
    return execute_tool_batch_scoped(workdir, spill_dir, step_id, calls, no_owned, coord)
}

priv fn git_exec(repo_dir: str, git_args: [str], timeout_ms: i64) -> Result<(i64, str, str), str> needs { exec } {
    let env_map: Map<str, str> = {}
    return exec_run_ex("git", git_args, repo_dir, env_map, "", timeout_ms)
}

priv fn verify_branch_owned_files_before_deadline(repo_dir: str, base_sha: str, commit_sha: str, owned_files: [str], deadline_ms: i64) -> Result<void, str> needs { exec, clock } {
    let (rc, out, err) = git_before_deadline(repo_dir, ["diff", "--name-status", "-M", "-z", base_sha, commit_sha, "--"], 15000, deadline_ms)?
    if rc != 0 or err.trim() != "" or out.len() >= 16 * 1024 * 1024 {
        return Err(f"scope_check_failed: git diff failed or output may be incomplete: {err.trim()}")
    }
    let mut pos: i64 = 0
    let mut start: i64 = 0
    let mut paths_left: i64 = 0
    let mut is_rename_or_copy = false
    while pos < out.len() {
        if out.byte_at(pos) == 0 {
            if pos == start { return Err("scope_check_failed: empty diff field") }
            let field = out[start..pos]
            if paths_left == 0 {
                is_rename_or_copy = field.starts_with("R") or field.starts_with("C")
                paths_left = if is_rename_or_copy { 2 } else { 1 }
            } else {
                if not is_path_owned_strict(field, owned_files, owned_files.len() == 0) {
                    return Err(f"rename_ownership_violation: changed path `{field}` is outside owned_files [{str_join(owned_files, ", ")}]")
                }
                if is_rename_or_copy and is_shared_contract_file(field) {
                    return Err(f"rename_ownership_violation: shared contract file cannot be relocated ({field})")
                }
                paths_left -= 1
            }
            start = pos + 1
        }
        pos += 1
    }
    if paths_left != 0 or start != out.len() {
        return Err("scope_check_failed: incomplete diff output")
    }
    return Ok()
}

priv fn check_integration_worktree_clean_before_deadline(wp: str, deadline_ms: i64) -> Result<void, str> needs { exec, clock } {
    return check_integration_worktree_clean_deadline(wp, deadline_ms)
}

fn can_remove_worker_worktree(wt_path: str, owned: bool, resumed: bool) -> bool needs { exec } {
    if not owned or resumed {
        return false
    }
    return match git_exec(wt_path, ["-c", "core.quotePath=false", "status", "--ignored", "--porcelain", "--untracked-files=all"], 10000) {
        Err(_) => false
        Ok(st) {
            if st.0 != 0 {
                return false
            }
            for line in st.1.lines() {
                if line.len() < 4 or not (line.starts_with("?? ") or line.starts_with("!! ")) {
                    return false
                }
                let p = unquote_git_path(line[3..])
                let allowed = if line.starts_with("?? ") {
                    is_worker_porcelain_runtime_path(p)
                } else {
                    is_worker_mage_runtime_untracked(p)
                }
                if not allowed {
                    return false
                }
            }
            true
        }
    }
}

priv fn is_worker_mage_runtime_untracked(path: str) -> bool {
    return path == ".mage/trace.jsonl" or path == ".mage/repair_trace.jsonl" or path == ".mage/best.index" or path == ".mage/error_summary.json" or path == ".mage/worktree_owner.json" or path == ".mage/trajectory.jsonl" or path == ".mage/checkpoint.json" or path == ".mage/best_checkpoint.json" or path == ".mage/unresolved_checks.txt" or path == ".mage/pending_rejection.txt"
}

priv fn worker_filename_digits(s: str) -> bool {
    if s == "" { return false }
    for i in 0..s.len() {
        let b = s.byte_at(i)
        if b < 48 or b > 57 { return false }
    }
    return true
}

priv fn is_mage_step_spill_filename(name: str) -> bool {
    if not name.starts_with("step_") or not name.ends_with(".log") { return false }
    let mut stem = name[5..name.len() - 4]
    let seq = stem.find("_n")
    if seq >= 0 {
        if not worker_filename_digits(stem[seq + 2..]) { return false }
        stem = stem[..seq]
    }
    let call = stem.find("_c")
    if call < 0 { return worker_filename_digits(stem) }
    return worker_filename_digits(stem[..call]) and worker_filename_digits(stem[call + 2..])
}

priv fn is_mage_job_filename(name: str) -> bool {
    let mut log = name
    if log.ends_with(".rc") or log.ends_with(".to") { log = log[..log.len() - 3] }
    if not log.starts_with("job_s") or not log.ends_with(".log") { return false }
    let parts = log[5..log.len() - 4].split("_")
    if parts.len() != 3 or not worker_filename_digits(parts[0]) or not worker_filename_digits(parts[2]) { return false }
    let attempt = parts[1]
    if attempt.starts_with("n") { return worker_filename_digits(attempt[1..]) }
    return worker_filename_digits(attempt)
}

priv fn is_worker_porcelain_runtime_path(path: str) -> bool {
    if path.starts_with(".mage/spill/") { return is_mage_step_spill_filename(path[12..]) }
    if path.starts_with(".mage/jobs/") { return is_mage_job_filename(path[11..]) }
    return is_worker_mage_runtime_untracked(path)
}

priv fn worker_cleanup_command(dir: str, cmd: str, args: [str], deadline_ms: i64) -> Result<str, str> needs { exec, clock } {
    if deadline_expired(deadline_ms) { return Err("hard_timeout") }
    let vars: Map<str, str> = {}
    let result = exec_run_ex(cmd, args, dir, vars, "", deadline_timeout(10000, deadline_ms))
    if deadline_expired(deadline_ms) { return Err("hard_timeout") }
    let (rc, out, err) = result?
    if rc != 0 or err != "" or out.len() >= 16 * 1024 * 1024 {
        return Err(f"{cmd} failed (rc={rc}): {err.trim()}")
    }
    return Ok(out)
}

priv fn worker_cleanup_nul_fields(raw: str) -> Result<[str], str> {
    let mut fields: [str] = []
    let mut start: i64 = 0
    for i in 0..raw.len() {
        if raw.byte_at(i) == 0 {
            if i == start { return Err("empty cleanup field") }
            fields.push(raw[start..i])
            start = i + 1
        }
    }
    if start != raw.len() { return Err("incomplete cleanup listing") }
    return Ok(fields)
}

priv fn worker_cleanup_status(path: str, deadline_ms: i64) -> Result<[str], str> needs { exec, clock } {
    let raw = worker_cleanup_command(path, "git", ["--no-optional-locks", "-c", "core.fsmonitor=false", "-c", "core.untrackedCache=false", "-c", "core.filemode=true", "status", "--ignored", "--porcelain", "-z", "--untracked-files=all", "--ignore-submodules=none"], deadline_ms)?
    return worker_cleanup_nul_fields(raw)
}

priv fn snapshot_worker_mage_files(path: str, deadline_ms: i64) -> Result<[str], str> needs { exec, clock } {
    let mut files: [str] = []
    for entry in worker_cleanup_status(path, deadline_ms)? {
        if entry.starts_with("?? .mage/") or entry.starts_with("!! .mage/") { files.push(entry[3..]) }
    }
    return Ok(files)
}

priv fn cleanup_check_open_paths(repo: str, q: str, deadline_ms: i64) -> Result<void, str> needs { exec, clock } {
    let holder = worker_cleanup_command(repo, "bash", ["-c", rf_open_paths_script(), "bash", q, ""], deadline_ms)?
    if holder != "" { return Err("worktree has an open file descriptor or working directory") }
    return Ok()
}

priv fn cleanup_runtime_file_matches(q: str, p: str, runtime_files: [str]) -> bool needs { fs } {
    if str_list_contains(runtime_files, p) { return true }
    let prefix = p + "\n"
    for entry in runtime_files {
        if entry.starts_with(prefix) {
            let expected_hash = entry[prefix.len()..]
            match hash_file_bytes_sha256(f"{q}/{p}") {
                Ok(actual_hash) {
                    if actual_hash == expected_hash { return true }
                }
                Err(_) {}
            }
        }
    }
    return false
}

priv fn extract_tool_artifact_name(out: str) -> str {
    let key = "artifact="
    let idx = out.find(key)
    if idx < 0 { return "" }
    let rest = out[idx + key.len()..]
    let mut end = rest.len()
    let mut i: i64 = 0
    while i < rest.len() {
        let b = rest.byte_at(i)
        if b == 32 or b == 10 or b == 13 or b == 9 {
            end = i
            break
        }
        i += 1
    }
    return rest[..end]
}

priv fn record_runtime_spill_file(workdir: str, mut runtime_files: [str], out: str) needs { fs } {
    let art = extract_tool_artifact_name(out)
    if art == "" or not is_mage_step_spill_filename(art) { return }
    let rel = f".mage/spill/{art}"
    match hash_file_bytes_sha256(f"{workdir}/{rel}") {
        Ok(h) {
            let entry = f"{rel}\n{h}"
            if not str_list_contains(runtime_files, entry) {
                runtime_files.push(entry)
            }
        }
        Err(_) {}
    }
}

priv fn cleanup_check_quarantine(repo: str, q: str, pre_existing: [str], runtime_files: [str], deadline_ms: i64) -> Result<void, str> needs { fs, exec, clock } {
    let _ = worker_cleanup_command(repo, "find", [q, "-depth", "(", "-type", "f", "-o", "-type", "d", ")", "-exec", "chmod", "a-w", "--", "{}", "+"], deadline_ms)?
    cleanup_check_open_paths(repo, q, deadline_ms)?
    let index = worker_cleanup_command(q, "git", ["ls-files", "-v", "-z"], deadline_ms)?
    for entry in worker_cleanup_nul_fields(index)? {
        if not entry.starts_with("H ") { return Err("worktree has index entries that can hide changes") }
    }
    let status = worker_cleanup_status(q, deadline_ms)?
    for entry in status {
        if not (entry.starts_with("?? ") or entry.starts_with("!! ")) { return Err("worktree has tracked changes") }
        let p = entry[3..]
        let allowed = is_worker_porcelain_runtime_path(p)
        if not allowed or str_list_contains(pre_existing, p) or not cleanup_runtime_file_matches(q, p, runtime_files) {
            return Err(f"worktree contains additional data: {p}")
        }
    }
    if worker_cleanup_status(q, deadline_ms)? != status { return Err("worktree status changed during cleanup") }
    return Ok()
}

priv fn cleanup_preserved_note(label: str, path: str, reason: str) -> str {
    return append_report_note(f"[preserved {label}={path}]", reason)
}

priv fn cleanup_preserved_result(label: str, path: str, reason: str) -> (str, str) {
    return (cleanup_preserved_note(label, path, reason), path)
}

priv fn cleanup_remove_worktree(repo: str, path: str, branch: str, admin: str, token: str, q: str, vault: str, item: str, pre_existing: [str], runtime_files: [str], deadline_ms: i64) -> Result<void, str> needs { fs, exec, clock } {
    let _ = worker_cleanup_command(repo, "sh", ["-c", rf_worktree_owner_script(), "sh", path, path, branch, admin, token], deadline_ms)?
    let _ = worker_cleanup_command(repo, "mv", ["--no-copy", "--update=none-fail", "-T", "--", path, q], deadline_ms)?
    cleanup_check_quarantine(repo, q, pre_existing, runtime_files, deadline_ms)?
    rf_cleanup_vault_step(repo, rf_stage_cleanup_vault_script(), [q, vault, item], deadline_ms)?
    return rf_cleanup_vault_step(repo, rf_remove_in_vault_script(), [vault, item, rf_open_paths_script(), "remove", rf_worktree_owner_script(), path, branch, admin, token], deadline_ms)
}

priv fn cleanup_deadline_hit(reason: str, deadline_ms: i64) -> bool needs { clock } {
    return reason == "hard_timeout" or reason == "hard_timeout before promotion" or deadline_expired(deadline_ms)
}

priv fn cleanup_registered_worktree(repo: str, path: str, branch: str, label: str, pre_existing: [str], runtime_files: [str], deadline_ms: i64) -> (str, str, bool) needs { fs, exec, clock, rand } {
    if not fs_exists(path).unwrap_or(false) {
        let (note, preserved) = missing_worktree_recovery(repo, path, branch, label)
        return (note, preserved, false)
    }
    let registration = worktree_registration(repo, path, branch)
    let path_label = if label == "integration_worktree" { label } else { "worktree" }
    if registration == "inconclusive" { return (unverified_worktree_note(path_label, path), path, false) }
    if registration != "match" {
        let (note, preserved) = cleanup_preserved_result(path_label, path, "cleanup skipped: worktree path and branch do not match registration")
        return (note, preserved, false)
    }
    let timeout_note = "deadline expired during worktree cleanup"
    let admin = match worker_cleanup_command(repo, "sh", ["-c", rf_worktree_owner_script(), "sh", path, path, branch, ""], deadline_ms) {
        Ok(dir) => dir
        Err(e) {
            let timed_out = cleanup_deadline_hit(e, deadline_ms)
            return (cleanup_preserved_note(label, path, if timed_out { timeout_note } else { e }), path, timed_out)
        }
    }
    let token = f"mage cleanup {rand_u64()}"
    match worker_cleanup_command(repo, "git", ["worktree", "lock", "--reason", token, "--", path], deadline_ms) {
        Err(e) {
            let timed_out = cleanup_deadline_hit(e, deadline_ms)
            let _ = rf_unlock_cleanup_worktree(repo, path, admin, token)
            let reason = if timed_out { timeout_note } else { e }
            let (note, preserved, _) = retain_worktree(repo, path, branch, label)
            return (append_report_note(note, reason), preserved, timed_out)
        }
        Ok(_) {}
    }
    let q = f"{path}.cleanup_{rand_u64()}"
    let vault = rf_cleanup_vault_path(q)
    let item = f"{vault}/item_{rand_u64()}"
    let outcome = cleanup_remove_worktree(repo, path, branch, admin, token, q, vault, item, pre_existing, runtime_files, deadline_ms)
    let mut timed_out = false
    let mut reason = ""
    match outcome {
        Ok(_) {}
        Err(e) {
            timed_out = cleanup_deadline_hit(e, deadline_ms)
            reason = if timed_out and (e == "hard_timeout" or e == "hard_timeout before promotion") { timeout_note } else { e }
        }
    }
    if reason != "" and reason != "quarantine_vault_create_failed" and fs_exists(vault).unwrap_or(false) {
        let dest = if fs_exists(path).unwrap_or(false) { q } else { path }
        match rf_recover_cleanup_vault(repo, vault, item, dest, admin) {
            Ok(_) {}
            Err(e) { reason = append_report_note(reason, e) }
        }
        reason = append_report_note(reason, rf_cleanup_recovery_notes(vault, item))
    }
    if fs_exists(q).unwrap_or(false) {
        if reason == "" { reason = "quarantine removal incomplete" }
        match rf_restore_file_writes(repo, q) {
            Ok(_) {
                let vars: Map<str, str> = {}
                let _ = exec_run_ex("mv", ["--no-copy", "--update=none-fail", "-T", "--", q, path], repo, vars, "", 1000)
            }
            Err(e) { reason = append_report_note(reason, e) }
        }
        if fs_exists(q).unwrap_or(false) {
            match rf_unlock_cleanup_worktree(repo, path, admin, token) {
                Ok(_) {}
                Err(e) { reason = append_report_note(reason, e) }
            }
            return (append_report_note(reason, cleanup_preserved_note("recovery_directory", q, "")), q, timed_out)
        }
    }
    match rf_unlock_cleanup_worktree(repo, path, admin, token) {
        Ok(_) {}
        Err(e) { reason = append_report_note(reason, e) }
    }
    if fs_exists(path).unwrap_or(false) {
        let preserved_label = if label == "integration_worktree" or worktree_registration(repo, path, branch) == "match" { label } else { "worktree" }
        return (cleanup_preserved_note(preserved_label, path, reason), path, timed_out)
    }
    if reason != "" {
        let stale = if fs_exists(admin).unwrap_or(false) { f"[stale worktree={path}]" } else { "" }
        return (append_report_note(reason, stale), "", timed_out)
    }
    match worker_cleanup_command(repo, "git", ["worktree", "remove", "--", path], deadline_ms) {
        Err(e) {
            timed_out = cleanup_deadline_hit(e, deadline_ms)
            let detail = if timed_out { timeout_note } else { e }
            let stale = if fs_exists(admin).unwrap_or(false) { f"[stale worktree={path}]" } else { "" }
            return (append_report_note(f"cleanup retained branch={branch}: {detail}", stale), "", timed_out)
        }
        Ok(_) {}
    }
    return match worker_cleanup_command(repo, "git", ["branch", "-D", "--", branch], deadline_ms) {
        Ok(_) => ("", "", false)
        Err(e) {
            timed_out = cleanup_deadline_hit(e, deadline_ms)
            let detail = if timed_out { timeout_note } else { e }
            (f"cleanup retained branch={branch}: {detail}", "", timed_out)
        }
    }
}

priv fn cleanup_worker_worktree_result(repo_dir: str, wt_path: str, branch: str, owned: bool, resumed: bool, pre_existing_files: Result<[str], str>, runtime_files: [str], deadline_ms: i64) -> (str, str, bool) needs { fs, exec, clock, rand } {
    let label = f"branch={branch} worktree"
    if not fs_exists(wt_path).unwrap_or(false) {
        let (note, preserved) = missing_worktree_recovery(repo_dir, wt_path, branch, label)
        return (note, preserved, false)
    }
    let expired = deadline_expired(deadline_ms)
    if not expired and owned and not resumed {
        match pre_existing_files {
            Ok(files) => return cleanup_registered_worktree(repo_dir, wt_path, branch, label, files, runtime_files, deadline_ms)
            Err(_) {}
        }
    }
    let registration = worktree_registration(repo_dir, wt_path, branch)
    if registration == "inconclusive" { return (unverified_worktree_note("worktree", wt_path), "", expired) }
    if registration != "match" { return ("", "", expired) }
    if expired { return (cleanup_preserved_note(label, wt_path, "deadline expired during worktree cleanup"), wt_path, true) }
    let mut reason = ""
    if owned and not resumed {
        match pre_existing_files { Err(e) { reason = e }; Ok(_) {} }
    }
    return (cleanup_preserved_note(label, wt_path, reason), wt_path, false)
}

fn safe_cleanup_worker_worktree(repo_dir: str, wt_path: str, branch: str, owned: bool, resumed: bool, pre_existing_files: Result<[str], str>, runtime_files: [str], deadline_ms: i64) -> str needs { fs, exec, clock, rand } {
    return cleanup_worker_worktree_result(repo_dir, wt_path, branch, owned, resumed, pre_existing_files, runtime_files, deadline_ms).0
}

priv fn retain_worktree(repo: str, path: str, branch: str, label: str) -> (str, str, bool) needs { fs, exec } {
    if fs_exists(path).unwrap_or(false) { return (cleanup_preserved_note(label, path, ""), path, false) }
    let (note, preserved) = missing_worktree_recovery(repo, path, branch, label)
    return (note, preserved, false)
}

priv fn check_worker_workdir_clean(workdir: str, deadline_ms: i64) -> Result<void, str> needs { exec, clock } {
    let (rc, out, err) = git_before_deadline(workdir, ["-c", "core.quotePath=false", "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"], 15000, deadline_ms)?
    if rc != 0 or err.trim() != "" or out.len() >= 16 * 1024 * 1024 {
        return Err(f"dirty_workdir: git status failed or incomplete: {err.trim()}")
    }
    for line in out.lines() {
        let tr = line.trim()
        if tr == "" {
            continue
        }
        if line.len() >= 4 and line.starts_with("?? ") {
            let p = unquote_git_path(line[3..])
            if is_worker_porcelain_runtime_path(p) {
                continue
            }
        }
        return Err(f"dirty_workdir: {tr}")
    }
    return Ok()
}

fn parse_porcelain_paths(raw: str) -> [str] {
    let mut out: [str] = []
    for line in raw.lines() {
        if line.len() < 4 {
            continue
        }
        let path_part = line[3..]
        let arrow = path_part.find(" -> ")
        let mut candidates: [str] = []
        if arrow >= 0 {
            let old_p = unquote_git_path(path_part[..arrow])
            let new_p = unquote_git_path(path_part[arrow + 4..])
            if old_p != "" {
                candidates.push(old_p)
            }
            if new_p != "" {
                candidates.push(new_p)
            }
        } else {
            let one_p = unquote_git_path(path_part)
            if one_p != "" {
                candidates.push(one_p)
            }
        }
        for cp in candidates {
            if line.starts_with("?? ") and is_worker_porcelain_runtime_path(cp) {
                continue
            }
            match normalize_rel_path(cp) {
                Ok(norm) {
                    if line.starts_with("?? ") and is_worker_porcelain_runtime_path(norm) {
                        continue
                    }
                    if not str_list_contains(out, norm) {
                        out.push(norm)
                    }
                }
                Err(_) {
                    if not str_list_contains(out, cp) {
                        out.push(cp)
                    }
                }
            }
        }
    }
    return out
}

priv fn str_list_contains(xs: [str], target: str) -> bool {
    for item in xs {
        if item == target {
            return true
        }
    }
    return false
}

fn verify_worktree_changes_strict(
    wt_path: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool,
    allow_unrestricted: bool
) -> Result<([str], i64), str> needs { exec, clock } {
    let (dirty_paths, all_changed) = git_changed_paths(wt_path, base_sha, true, 0)?

    if not allow_unrestricted or owned_files.len() > 0 {
        let mut violations: [str] = []
        for p in all_changed {
            if not is_path_owned_strict(p, owned_files, allow_unrestricted) {
                violations.push(p)
            }
        }
        if violations.len() > 0 {
            let bad = str_join(violations, ", ")
            let allowed = str_join(owned_files, ", ")
            return Err(f"owned_file_violation: modified out-of-scope files [{bad}] outside owned_files [{allowed}]")
        }
    }

    if all_changed.len() == 0 and not allow_noop {
        return Err("empty_changes: no files were modified")
    }
    return Ok((dirty_paths, all_changed.len()))
}

fn verify_worktree_changes(
    wt_path: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool
) -> Result<([str], i64), str> needs { exec, clock } {
    return verify_worktree_changes_strict(wt_path, base_sha, owned_files, allow_noop, owned_files.len() == 0)
}

priv fn compute_context_chars(messages: [str], use_openai: bool) -> i64 {
    let mut total: i64 = canonical_system_prompt().len()
    if use_openai {
        total += canonical_openai_tools_json().len()
    } else {
        total += canonical_anthropic_tools_json().len()
    }
    for m in messages {
        total += m.len()
    }
    return clamp(total, 0, 100000000)
}

priv fn compaction_overhead_tokens(system_prompt: str, tools: [CanonicalToolSpec], output_tokens: i64) -> i64 {
    let tools_chars = canonical_tools_schema_chars(tools)
    let mut chars = system_prompt.len() + tools_chars
    chars = clamp(chars, 0, 4000000000)
    let tool_tokens = estimate_tokens_from_chars(chars)
    return tool_tokens + clamp(output_tokens, 0, 100000000) + 64
}

fn canonical_tools_schema_chars(tools: [CanonicalToolSpec]) -> i64 {
    let mut total: i64 = 0
    for t in tools {
        total += t.name.len() + t.description.len() + t.parameters_json.len() + 64
    }
    return clamp(total, 0, 100000000)
}

fn canonical_messages_payload_chars(msgs: [CanonicalMessage]) -> i64 {
    let mut total: i64 = 0
    for m in msgs {
        total += m.content.len() + 32
        for c in m.continuation {
            total += c.len() + 4
        }
        for tc in m.tool_calls {
            total += tc.id.len() + tc.name.len() + tc.input_json.len() + 24
        }
    }
    return clamp(total, 0, 100000000)
}

fn canonical_messages_raw_chars(msgs: [CanonicalMessage]) -> i64 {
    let mut total: i64 = 0
    for m in msgs {
        total += m.content.len() + m.tool_call_id.len()
        for c in m.continuation {
            total += c.len()
        }
        for tc in m.tool_calls {
            total += tc.id.len() + tc.name.len() + tc.input_json.len()
        }
    }
    return clamp(total, 0, 100000000)
}

fn canonical_tools_raw_chars(tools: [CanonicalToolSpec]) -> i64 {
    let mut total: i64 = 0
    for t in tools {
        total += t.name.len() + t.description.len() + t.parameters_json.len()
    }
    return clamp(total, 0, 100000000)
}

fn preflight_ctx_chars_fallback(route: ModelRoute, req: TurnRequest) -> i64 {
    let sys_c = req.system_prompt.len()
    let tool_c = canonical_tools_raw_chars(req.tools)
    let msg_c = canonical_messages_raw_chars(req.messages)
    let _ = route
    return clamp(2 * (sys_c + tool_c + msg_c) + 1024, 0, 100000000)
}

fn preflight_ctx_chars(route: ModelRoute, payload: Result<str, str>, req: TurnRequest) -> i64 {
    match payload {
        Ok(p) => {
            return clamp(p.len(), 0, 100000000)
        }
        Err(_) {
            return preflight_ctx_chars_fallback(route, req)
        }
    }
}

struct SoftTimeoutCheckOutcome {
    decision: str
    reason: str
    extend_s: i64
    ok: bool
    input_tokens: i64
    output_tokens: i64
    cache_read_tokens: i64
    cache_write_tokens: i64
    cost_micro_usd: i64
    overrun_micro_usd: i64
    forfeited_micro_usd: i64
    pricing_known: bool
    ctx_chars: i64
}

fn perform_soft_timeout_supervisor_check(
    coord: Mutex<Coordinator>,
    bmode: BillingMode,
    route: ModelRoute,
    api_key_override: str,
    chk_req: TurnRequest,
    hard_timeout_ms: i64,
    elapsed_worker_ms: i64,
    trace_handle: TraceHandle,
    task_id: str,
    worker_id: str,
    turn: i64
) -> Result<SoftTimeoutCheckOutcome, str> needs { net, exec, fs, clock, env, async } {
    let mut rem_hard_ms: i64 = -1
    let mut hard_deadline_ms: i64 = 0
    if hard_timeout_ms > 0 {
        rem_hard_ms = hard_timeout_ms - elapsed_worker_ms
        if rem_hard_ms <= 0 {
            let _ = trace_flush(trace_handle)
            return Err("hard_timeout")
        }
        hard_deadline_ms = now_ms() + rem_hard_ms
    }
    let chk_payload_res = build_adapter_request_body(route, chk_req)
    let chk_chars = preflight_ctx_chars(route, chk_payload_res, chk_req)
    let chk_payload = match chk_payload_res {
        Ok(p) => p
        Err(_) => ""
    }
    let (chk_hold_micro, _) = estimate_worst_case_route_micro_usd(route, chk_chars, 256)
    let mut chk_wait_budget_ms: i64 = 30000
    if hard_timeout_ms > 0 {
        rem_hard_ms = hard_deadline_ms - now_ms()
        chk_wait_budget_ms = min(30000, max(rem_hard_ms, 1))
    }
    let chk_acq = coord_acquire_provider_turn_for_mode(coord, bmode, chk_hold_micro, chk_wait_budget_ms)
    let (chk_lease, chk_wait_ms, chk_hold_units) = match chk_acq {
        Ok(tup) => tup
        Err(reason) {
            if hard_timeout_ms > 0 and (reason == "provider_permit_timeout" or now_ms() >= hard_deadline_ms) {
                trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "soft_timeout_check_denied", f"turn={turn} reason=hard_timeout_after_wait")
                let _ = trace_flush(trace_handle)
                return Err("hard_timeout")
            }
            trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "soft_timeout_check_denied", f"turn={turn} reason={reason}")
            let _ = trace_flush(trace_handle)
            return Err(reason)
        }
    }
    let rem_after_wait = hard_deadline_ms - now_ms()
    if hard_timeout_ms > 0 and rem_after_wait <= 0 {
        let _ = coord_refund_provider_turn(coord, move chk_lease)
        trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "soft_timeout_check_denied", f"turn={turn} reason=hard_timeout_after_wait")
        let _ = trace_flush(trace_handle)
        return Err("hard_timeout")
    }
    let mut dec = SoftCheckDecision(decision: "CONTINUE", reason: "default_continue", extend_s: 120)
    let mut chk_ok = false
    let mut chk_turn_micro: i64 = 0
    let mut chk_forfeited_micro: i64 = 0
    let mut chk_overrun_micro: i64 = 0
    let mut chk_in_tok: i64 = 0
    let mut chk_out_tok: i64 = 0
    let mut chk_cr_tok: i64 = 0
    let mut chk_cw_tok: i64 = 0
    let mut chk_pricing_known = true
    let mut chk_start_ms: i64 = now_ms()
    let mut chk_end_ms: i64 = chk_start_ms
    let chk_res = complete_route_before_deadline(route, api_key_override, chk_req, chk_payload, hard_deadline_ms)
    match chk_res {
        Ok(cr) {
            let cu = cr.usage
            let c_in = clamp(cu.input_tokens, 0, 100000000)
            let c_out = clamp(cu.output_tokens, 0, 100000000)
            let c_cr = clamp(cu.cache_read_tokens, 0, 100000000)
            let c_cw = clamp(cu.cache_write_tokens, 0, 100000000)
            let c_base = compute_turn_charge(bmode, route.provider, route.model, c_in, c_out, c_cr, c_cw)
            let c_charge = if bmode == BillingMode.ApiMetered and cr.reported_cost_micro_usd >= 0 {
                apply_reported_usage_cost(c_base, cr.reported_cost_micro_usd)
            } else {
                c_base
            }
            chk_pricing_known = c_charge.pricing_known
            chk_turn_micro = c_charge.cost_micro_usd
            match coord_settle_provider_turn_ex(coord, move chk_lease, chk_turn_micro, false) {
                Ok(st) {
                    chk_overrun_micro = st.1
                }
                Err(_) {}
            }
            chk_ok = true
            chk_in_tok = c_in
            chk_out_tok = c_out
            chk_cr_tok = c_cr
            chk_cw_tok = c_cw
            chk_start_ms = max(now_ms() - max(cr.total_ms, 0), 0)
            chk_end_ms = now_ms()
            dec = parse_soft_check_decision(cr.assistant_text)
        }
        Err(pe) {
            if pe.confirmed_pre_gen {
                let _ = coord_refund_provider_turn(coord, move chk_lease)
            } else {
                match coord_settle_provider_turn_ex(coord, move chk_lease, 0, true) {
                    Ok(st) {
                        chk_forfeited_micro = st.2
                    }
                    Err(_) {}
                }
            }
            chk_end_ms = now_ms()
        }
    }
    trace_emit_llm_turn_ex(
        trace_handle,
        task_id,
        worker_id,
        turn,
        -1,
        route.model,
        route.provider,
        if chk_ok { 200 } else { 0 },
        "soft_timeout_check",
        0,
        chk_payload.len(),
        chk_chars,
        chk_in_tok,
        0,
        chk_out_tok,
        0,
        chk_start_ms,
        chk_end_ms,
        0,
        0,
        max(chk_end_ms - chk_start_ms, 0),
        0,
        chk_turn_micro,
        chk_hold_units,
        chk_turn_micro,
        chk_forfeited_micro,
        chk_overrun_micro,
        chk_wait_ms,
        0,
        0,
        false,
        if chk_ok { "ok" } else { "error" },
        if chk_ok { "" } else { "soft_timeout_check_failed" }
    )
    if deadline_expired(hard_deadline_ms) {
        return Err("hard_timeout")
    }
    return Ok(SoftTimeoutCheckOutcome(
        decision: dec.decision,
        reason: dec.reason,
        extend_s: dec.extend_s,
        ok: chk_ok,
        input_tokens: chk_in_tok,
        output_tokens: chk_out_tok,
        cache_read_tokens: chk_cr_tok,
        cache_write_tokens: chk_cw_tok,
        cost_micro_usd: chk_turn_micro,
        overrun_micro_usd: chk_overrun_micro,
        forfeited_micro_usd: chk_forfeited_micro,
        pricing_known: chk_pricing_known,
        ctx_chars: chk_chars
    ))
}

priv fn deadline_expired(deadline_ms: i64) -> bool needs { clock } {
    return deadline_ms > 0 and now_ms() >= deadline_ms
}

priv fn configured_hard_timeout_ms() -> i64 needs { env } {
    match env_get("MAGE_HARD_TIMEOUT_S") {
        Some(value) {
            match value.trim().parse_i64() {
                Some(seconds) => return max(seconds, 0) * 1000
                None {}
            }
        }
        None {}
    }
    return 0
}

priv fn configured_run_deadline_ms() -> i64 needs { env, clock } {
    let hard_timeout_ms = configured_hard_timeout_ms()
    let run_deadline_ms = if hard_timeout_ms > 0 { now_ms() + hard_timeout_ms } else { 0 }
    return run_deadline_ms
}

priv fn append_report_note(message: str, note: str) -> str {
    if note.trim() == "" { return message }
    if message.trim() == "" { return note }
    return f"{message} {note}"
}

priv fn min_positive_deadline(a: i64, b: i64) -> i64 {
    if a <= 0 { return b }
    if b <= 0 { return a }
    return min(a, b)
}

priv fn git_before_deadline(repo_dir: str, args: [str], timeout_ms: i64, deadline_ms: i64) -> Result<(i64, str, str), str> needs { exec, clock } {
    if deadline_expired(deadline_ms) { return Err("hard_timeout") }
    let result = git_exec(repo_dir, args, deadline_timeout(timeout_ms, deadline_ms))
    if deadline_expired(deadline_ms) { return Err("hard_timeout") }
    return result
}

priv fn acquire_build_before_deadline(coord: Mutex<Coordinator>, deadline_ms: i64) -> Result<i64, str> needs { clock, async } {
    if deadline_ms <= 0 { return Ok(coord_acquire_build(coord)) }
    let started = now_ms()
    while not deadline_expired(deadline_ms) {
        let mut acquired = false
        lock coord as mut c {
            acquired = try_acquire_build(mut c.permits)
        }
        if acquired {
            if deadline_expired(deadline_ms) {
                coord_release_build(coord)
                return Err("hard_timeout")
            }
            return Ok(max(now_ms() - started, 0))
        }
        sleep_ms(deadline_timeout(5, deadline_ms))
    }
    return Err("hard_timeout")
}

priv fn deadline_timeout(timeout_ms: i64, deadline_ms: i64) -> i64 needs { clock } {
    return if deadline_ms > 0 { min(timeout_ms, max(deadline_ms - now_ms(), 1)) } else { timeout_ms }
}

priv fn deadline_request(req: TurnRequest, timeout_ms: i64) -> TurnRequest {
    return TurnRequest(
        system_prompt: req.system_prompt,
        messages: req.messages,
        tools: req.tools,
        max_tokens: req.max_tokens,
        timeout_ms: timeout_ms,
        stream: req.stream,
        provider_ignore: req.provider_ignore,
        workdir: req.workdir
    )
}

priv fn provider_deadline_error(route: ModelRoute, t0: i64) -> ProviderError needs { clock } {
    return ProviderError(kind: "hard_timeout", http_status: 0, retry_after_ms: 0, confirmed_pre_gen: true,
        request_bytes: 0, start_ms: t0, end_ms: now_ms(), provider_name: route.provider, message: "hard_timeout")
}

priv fn complete_route_before_deadline(route: ModelRoute, api_key_override: str, req: TurnRequest, payload: str, deadline_ms: i64) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    if deadline_ms <= 0 {
        return complete_route_with_payload(route, api_key_override, req, payload)
    }
    let proto = normalize_protocol(route.protocol, route.base_url)
    let route_timeout = if route.timeout_ms > 0 { route.timeout_ms } else { 60000 }
    let req_timeout = if req.timeout_ms > 0 { min(req.timeout_ms, route_timeout) } else { route_timeout }
    let cap = min(req_timeout, 600000)
    let t0 = now_ms()
    if t0 >= deadline_ms {
        return Err(provider_deadline_error(route, t0))
    }
    if proto == "cli_bridge" {
        let timeout_ms = min(cap, deadline_ms - t0)
        if timeout_ms < 100 {
            return Err(provider_deadline_error(route, t0))
        }
        return run_cli_bridge(route, deadline_request(req, timeout_ms))
    }
    let mut api_key = api_key_override.trim()
    let mut account_id = ""
    if api_key == "" and route.api_key_env.trim() != "" {
        match env_get(route.api_key_env.trim()) {
            Some(v) => api_key = v.trim()
            None {}
        }
    }
    let mut oauth_expired_src = ""
    if api_key == "" and (proto == "anthropic_messages" or proto == "openai_codex" or proto == "github_copilot") {
        let cred = discover_oauth_for_protocol(proto)
        if cred.token != "" {
            api_key = cred.token
            account_id = cred.account_id
        } else if cred.expired {
            oauth_expired_src = cred.source
        }
    } else if proto == "openai_codex" {
        match env_get("OPENAI_CODEX_ACCOUNT_ID") {
            Some(v) => account_id = v.trim()
            None {}
        }
        if account_id == "" {
            let cred = discover_oauth_for_protocol("openai_codex")
            account_id = cred.account_id
        }
    }
    let low_base = route.base_url.trim().to_lower()
    let is_local_url = low_base.contains("127.0.0.1") or low_base.contains("localhost")
    if api_key == "" and proto != "local" and not (is_local_url and route.api_key_env.trim() == "") {
        let err_msg = if oauth_expired_src != "" {
            f"oauth_token_expired ({oauth_expired_src}): re-authenticate via CLI login or set {route.api_key_env}"
        } else {
            f"missing_api_key_env: {route.api_key_env}"
        }
        return Err(ProviderError(
            kind: "auth_fatal",
            http_status: 0,
            retry_after_ms: 0,
            confirmed_pre_gen: true,
            request_bytes: payload.len(),
            start_ms: t0,
            end_ms: now_ms(),
            provider_name: route.provider,
            message: err_msg
        ))
    }
    let send_t0 = now_ms()
    let rem = deadline_ms - send_t0
    if rem <= 0 {
        return Err(provider_deadline_error(route, t0))
    }
    return call_http_adapter_with_account(route, req, api_key, account_id, payload, min(cap, rem), send_t0)
}

priv fn complete_route_with_reasoning_before_deadline(route: ModelRoute, api_key_override: str, req: TurnRequest, effort: str, deadline_ms: i64) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    if deadline_ms <= 0 {
        return complete_route_with_key_and_reasoning(route, api_key_override, req, effort)
    }
    let payload = match build_adapter_request_body_with_reasoning(route, req, effort) {
        Ok(body) => body
        Err(_) => ""
    }
    return complete_route_before_deadline(route, api_key_override, req, payload, deadline_ms)
}

fn complete_route_with_payload(
    route: ModelRoute,
    api_key_override: str,
    req: TurnRequest,
    payload: str
) -> Result<TurnResult, ProviderError> needs { net, exec, fs, clock, env } {
    return complete_route_with_precomputed_payload(route, api_key_override, req, payload)
}

fn coord_turn_limit_for_max_turns(max_turns: i64, multiplier: i64) -> i64 {
    if max_turns <= 0 {
        return 1000000
    }
    let mult = if multiplier <= 0 { 1 } else { multiplier }
    return max(max_turns * mult, 1)
}

fn repair_effective_max_turns(max_waves: i64, max_workers: i64, max_turns: i64) -> Result<i64, str> {
    if max_waves <= 0 or max_workers <= 0 {
        return Err("repair: --max-waves and --workers must be > 0")
    }
    if max_turns <= 0 {
        return Ok(0)
    }
    return Ok(max_turns)
}

fn repair_coord_turn_limit(max_waves: i64, max_workers: i64, max_turns: i64) -> i64 {
    if max_turns <= 0 {
        return 1000000
    }
    return max(max_waves * max_workers * (max_turns + 6) * 2, 1)
}

fn is_safe_retryable_provider_error(pe: ProviderError) -> bool {
    return (pe.kind == "retryable_rate_limit" or pe.kind == "retryable_server") and pe.confirmed_pre_gen
}

fn deterministic_backoff_ms(worker_id: str, turn: i64, attempt: i64, retry_after_ms: i64) -> i64 {
    let mut h: i64 = 0
    let mut i: i64 = 0
    while i < worker_id.len() {
        h = (h * 31 + i64(worker_id.byte_at(i))) % 10007
        i += 1
    }
    let jitter = (h + turn * 19 + attempt * 37) % 350
    if retry_after_ms > 0 {
        return clamp(retry_after_ms + (jitter % 150), 50, 30000)
    }
    let base: i64 = if attempt <= 1 {
        500
    } else if attempt == 2 {
        1000
    } else if attempt == 3 {
        2000
    } else if attempt == 4 {
        4000
    } else {
        8000
    }
    return clamp(base + jitter, 50, 30000)
}

priv fn git_exec_env(repo_dir: str, git_args: [str], env_map: Map<str, str>, timeout_ms: i64) -> Result<(i64, str, str), str> needs { exec } {
    return exec_run_ex("git", git_args, repo_dir, env_map, "", timeout_ms)
}

fn failed_run_pass_ceiling(best_test_pass_count: i64, best_check_ok: bool) -> i64 {
    requires best_test_pass_count >= -1
    let v = max(best_test_pass_count, -1)
    if v < 0 {
        return -1
    }
    if best_check_ok {
        return v - 1
    }
    return v
}

fn can_salvage_max_turns_checkpoint(
    is_max_turns: bool,
    accepted_mutations: i64,
    has_checkpoint_sha: bool,
    best_test_pass_count: i64,
    has_oracle: bool
) -> bool {
    requires accepted_mutations >= 0
    requires best_test_pass_count >= -1
    ensures result == (has_oracle and is_max_turns and accepted_mutations > 0 and has_checkpoint_sha and best_test_pass_count >= 0)
    ensures result => has_oracle
    ensures result => accepted_mutations > 0
    ensures result => best_test_pass_count >= 0
    ensures not has_oracle => not result
    return has_oracle and is_max_turns and accepted_mutations > 0 and has_checkpoint_sha and best_test_pass_count >= 0
}

fn should_salvage_max_turns_checkpoint(
    status: str,
    accepted_mutations: i64,
    best_checkpoint_sha: str,
    best_test_pass_count: i64,
    has_oracle: bool
) -> bool {
    return can_salvage_max_turns_checkpoint(
        status == "max_turns",
        max(accepted_mutations, 0),
        best_checkpoint_sha.trim() != "",
        max(best_test_pass_count, -1),
        has_oracle
    )
}

fn wrap_up_nudge_remaining(
    turns_done: i64,
    max_turns: i64,
    accepted_mutations: i64,
    already_nudged: bool
) -> i64 {
    requires turns_done >= 0
    requires max_turns >= 1
    requires accepted_mutations >= 0
    ensures result >= 0
    ensures result > 0 => accepted_mutations > 0 and not already_nudged and turns_done < max_turns
    if already_nudged or accepted_mutations <= 0 or turns_done >= max_turns {
        return 0
    }
    let nudge_turn = if max_turns >= 8 { max_turns - 3 } else { max_turns - 2 }
    if nudge_turn < 1 or turns_done < nudge_turn {
        return 0
    }
    return max_turns - turns_done
}

fn format_wrap_up_nudge(remaining: i64) -> str {
    return f"[mage] Only {remaining} turns remaining. Stop exploring unrelated files, run your final verification check/test, and call submit now if your assigned fix is ready."
}

struct SnapshotIndexEdits {
    to_add: [str]
    to_remove: [str]
}

priv fn split_nul_fields(raw: str) -> [str] {
    let mut out: [str] = []
    let mut start: i64 = 0
    let mut i: i64 = 0
    while i < raw.len() {
        if raw.byte_at(i) == 0 {
            out.push(raw[start..i])
            start = i + 1
        }
        i += 1
    }
    if start < raw.len() {
        out.push(raw[start..raw.len()])
    }
    return out
}

priv fn porcelain_z_push_add(edits: SnapshotIndexEdits, raw_path: str, untracked: bool) {
    let p = unquote_git_path(raw_path)
    if p == "" {
        return
    }
    let norm = match normalize_rel_path(p) {
        Ok(n) => n
        Err(_) => p
    }
    if untracked and is_worker_porcelain_runtime_path(norm) {
        return
    }
    if not str_list_contains(edits.to_add, norm) {
        edits.to_add.push(norm)
    }
}

priv fn porcelain_z_push_remove(edits: SnapshotIndexEdits, raw_path: str) {
    let p = unquote_git_path(raw_path)
    if p == "" {
        return
    }
    let norm = match normalize_rel_path(p) {
        Ok(n) => n
        Err(_) => p
    }
    if is_worker_porcelain_runtime_path(norm) {
        return
    }
    if not str_list_contains(edits.to_remove, norm) {
        edits.to_remove.push(norm)
    }
}

fn parse_porcelain_z(raw: str) -> SnapshotIndexEdits {
    let mut edits = SnapshotIndexEdits(to_add: [], to_remove: [])
    let fields = split_nul_fields(raw)
    let mut i: i64 = 0
    while i < fields.len() {
        let f = fields[i]
        i += 1
        if f.len() < 4 {
            continue
        }
        let xs = f[0..1]
        let ys = f[1..2]
        let path = f[3..]
        let is_untracked = xs == "?" and ys == "?"
        let is_rename = xs == "R" or ys == "R"
        let is_copy = xs == "C" or ys == "C"
        let is_delete = xs == "D" or ys == "D"
        if is_copy {
            porcelain_z_push_add(edits, path, false)
            if i < fields.len() {
                let orig = fields[i]
                i += 1
                let _ = orig
            }
            continue
        }
        if is_rename {
            porcelain_z_push_add(edits, path, false)
            let mut orig = ""
            if i < fields.len() {
                orig = fields[i]
                i += 1
            }
            if orig != "" {
                porcelain_z_push_remove(edits, orig)
            }
            continue
        }
        if is_delete {
            porcelain_z_push_remove(edits, path)
            continue
        }
        if is_untracked {
            porcelain_z_push_add(edits, path, true)
            continue
        }
        porcelain_z_push_add(edits, path, false)
    }
    return edits
}

priv fn git_exec_checked(
    repo_dir: str,
    git_args: [str],
    env_map: Map<str, str>,
    timeout_ms: i64,
    label: str
) -> Result<(str, str), str> needs { exec } {
    let res = match git_exec_env(repo_dir, git_args, env_map, timeout_ms) {
        Ok(t) => t
        Err(e) => return Err(f"{label} error: {e}")
    }
    if res.0 != 0 {
        return Err(f"{label} failed (rc={res.0}): {res.2.trim()}")
    }
    return Ok((res.1, res.2))
}

priv fn build_checkpoint_commit(
    workdir: str,
    task_id: str,
    turn: i64,
    test_pass_count: i64
) -> Result<str, str> needs { fs, exec } {
    let idx_file = f"{workdir}/.mage/best.index"
    let env_map: Map<str, str> = {}
    env_map.set("GIT_INDEX_FILE", idx_file)
    let _ = fs_remove(idx_file)
    let _ = git_exec_checked(workdir, ["read-tree", "HEAD"], env_map, 5000, "checkpoint git read-tree")?
    let st = match git_exec(workdir, ["status", "--porcelain", "-z", "--untracked-files=all"], 10000) {
        Ok(t) => t
        Err(e) => return Err(f"checkpoint git status error: {e}")
    }
    if st.0 != 0 {
        return Err(f"checkpoint git status failed (rc={st.0}): {st.2.trim()}")
    }
    let edits = parse_porcelain_z(st.1)
    if edits.to_add.len() > 0 {
        let mut add_args: [str] = ["add", "--"]
        for p in edits.to_add {
            add_args.push(p)
        }
        let _ = git_exec_checked(workdir, add_args, env_map, 30000, "checkpoint git add")?
    }
    if edits.to_remove.len() > 0 {
        let mut rm_args: [str] = ["update-index", "--force-remove", "--"]
        for p in edits.to_remove {
            rm_args.push(p)
        }
        let _ = git_exec_checked(workdir, rm_args, env_map, 30000, "checkpoint git update-index")?
    }
    let wt = git_exec_checked(workdir, ["write-tree"], env_map, 5000, "checkpoint git write-tree")?
    let tree_sha = wt.0.trim()
    if tree_sha == "" {
        return Err("checkpoint git write-tree produced an empty tree sha")
    }
    let df = match git_exec(workdir, ["diff", "--name-only", "HEAD", tree_sha], 10000) {
        Ok(t) => t
        Err(e) => return Err(f"checkpoint git diff error: {e}")
    }
    if df.0 != 0 {
        return Err(f"checkpoint git diff failed (rc={df.0}): {df.2.trim()}")
    }
    let mut diff_count: i64 = 0
    for ln in df.1.lines() {
        let p = ln.trim()
        if p == "" or p == ".mage" or p.starts_with(".mage/") {
            continue
        }
        diff_count += 1
    }
    if diff_count <= 0 {
        return Err("checkpoint snapshot has no tree diff against HEAD")
    }
    let cmsg = f"mage checkpoint {task_id} turn {turn} tests={test_pass_count}"
    let ct = git_exec_checked(workdir, ["commit-tree", tree_sha, "-p", "HEAD", "-m", cmsg], env_map, 5000, "checkpoint git commit-tree")?
    let sha = ct.0.trim()
    if sha == "" {
        return Err("checkpoint git commit-tree produced an empty commit sha")
    }
    let safe_tid = sanitize_id(task_id)
    let _ = git_exec_checked(workdir, ["update-ref", f"refs/mage/best/{safe_tid}", sha], env_map, 5000, "checkpoint git update-ref")?
    return Ok(sha)
}

fn create_best_checkpoint_snapshot_checked(
    workdir: str,
    task_id: str,
    turn: i64,
    mutations: i64,
    test_pass_count: i64,
    check_ok: bool,
    has_git: bool
) -> Result<str, str> needs { fs, exec, clock } {
    if not has_git {
        return Err("checkpoint snapshot requires a git repository")
    }
    let built = build_checkpoint_commit(workdir, task_id, turn, test_pass_count)
    let _ = fs_remove(f"{workdir}/.mage/best.index")
    let commit_sha = match built {
        Ok(s) => s
        Err(e) => return Err(e)
    }
    let cp = BestCheckpoint(
        best_turn: turn,
        best_mutations: mutations,
        best_test_pass_count: test_pass_count,
        best_check_ok: check_ok,
        best_commit_sha: commit_sha,
        updated_at_ms: now_ms()
    )
    match save_best_checkpoint(f"{workdir}/.mage/best_checkpoint.json", cp) {
        Ok(_) => {}
        Err(e) => return Err(f"checkpoint persistence failed: {e}")
    }
    return Ok(commit_sha)
}

fn create_best_checkpoint_snapshot(
    workdir: str,
    task_id: str,
    turn: i64,
    mutations: i64,
    test_pass_count: i64,
    check_ok: bool,
    has_git: bool
) -> str needs { fs, exec, clock } {
    match create_best_checkpoint_snapshot_checked(workdir, task_id, turn, mutations, test_pass_count, check_ok, has_git) {
        Ok(s) => {
            if s.trim() != "" {
                return s.trim()
            }
            return ""
        }
        Err(_) => return ""
    }
}

fn empty_best_checkpoint() -> BestCheckpoint {
    return BestCheckpoint(
        best_turn: 0,
        best_mutations: 0,
        best_test_pass_count: -1,
        best_check_ok: false,
        best_commit_sha: "",
        updated_at_ms: 0
    )
}

fn load_seeded_best_checkpoint(workdir: str) -> BestCheckpoint needs { fs } {
    let path = f"{workdir}/.mage/best_checkpoint.json"
    let loaded = match load_best_checkpoint(path) {
        Ok(cp) => cp
        Err(_) => return empty_best_checkpoint()
    }
    let sha = loaded.best_commit_sha.trim()
    if sha == "" {
        return empty_best_checkpoint()
    }
    let passes = max(loaded.best_test_pass_count, -1)
    let muts = max(loaded.best_mutations, 0)
    if passes < 0 and not loaded.best_check_ok and muts <= 0 {
        return empty_best_checkpoint()
    }
    return BestCheckpoint(
        best_turn: max(loaded.best_turn, 0),
        best_mutations: muts,
        best_test_pass_count: passes,
        best_check_ok: loaded.best_check_ok,
        best_commit_sha: sha,
        updated_at_ms: loaded.updated_at_ms
    )
}

fn build_resume_context(workdir: str) -> str needs { fs, exec } {
    let sb = StrBuf.new(1024)
    sb.push("\n\n=== RESUMED WORKTREE CONTEXT ===\n")
    sb.push(f"You are resuming an existing preserved worktree at `{workdir}`.\n")
    if str_list_contains(load_tool_rejections(f"{workdir}/.mage").unwrap_or([]), "recovery_required") {
        sb.push("The recovery journal is incomplete. Inspect the retained changes, make a repair, and verify it before submitting.\n")
    }
    match load_checkpoint(f"{workdir}/.mage/checkpoint.json") {
        Ok(cp) {
            sb.push(f"Prior turns used: {cp.turns_used}\n")
            if cp.completed.len() > 0 {
                let start = max(cp.completed.len() - 5, 0)
                let mut recent_c: [str] = []
                let mut ci = start
                while ci < cp.completed.len() {
                    recent_c.push(cp.completed[ci])
                    ci += 1
                }
                sb.push("Recent completed steps: ")
                sb.push(str_join(recent_c, ", "))
                sb.push("\n")
            }
            if cp.failed_attempts.len() > 0 {
                let start = max(cp.failed_attempts.len() - 5, 0)
                sb.push("Recent prior failures:\n")
                let mut fi = start
                while fi < cp.failed_attempts.len() {
                    let item = cp.failed_attempts[fi]
                    let clipped = if item.len() > 220 { item[..220] + "..." } else { item }
                    sb.push(f"  - {clipped}\n")
                    fi += 1
                }
            }
        }
        Err(_) {}
    }
    match load_best_checkpoint(f"{workdir}/.mage/best_checkpoint.json") {
        Ok(bcp) {
            sb.push(f"Best prior checkpoint: turn={bcp.best_turn} mutations={bcp.best_mutations} tests_passed={bcp.best_test_pass_count} check_ok={bcp.best_check_ok}")
            if bcp.best_commit_sha != "" {
                sb.push(f" ref_sha={bcp.best_commit_sha}")
            }
            sb.push("\n")
        }
        Err(_) {}
    }
    match fs_read_text(f"{workdir}/.mage/error_summary.json") {
        Ok(err_raw) {
            let phase = parse_json_str_or(err_raw, "failure_phase", "")
            let msg = parse_json_str_or(err_raw, "error_msg", "")
            if phase != "" or msg != "" {
                let clip_m = if msg.len() > 300 { msg[..300] + "..." } else { msg }
                sb.push(f"Prior stop reason ({phase}): {clip_m}\n")
            }
        }
        Err(_) {}
    }
    match git_exec(workdir, ["status", "--short"], 5000) {
        Ok(st) {
            let (rc, out, _) = st
            if rc == 0 and out.trim() != "" {
                let clipped = if out.len() > 800 { out[..800] + "..." } else { out }
                sb.push("Current git status:\n")
                sb.push(clipped)
                if not clipped.ends_with("\n") {
                    sb.push("\n")
                }
            }
        }
        Err(_) {}
    }
    sb.push("Do NOT redo completed work from scratch. Inspect the remaining failing test or diagnostic, make the targeted fix, verify, and call `submit`.\n")
    sb.push("=== END RESUMED WORKTREE CONTEXT ===\n")
    return sb.to_str()
}

priv fn watchdog_ticker_loop(
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle,
    interval_ms: i64
) needs { io, fs, clock } {
    let eff_interval = if interval_ms <= 0 { 15000 } else { max(interval_ms, 50) }
    while true {
        let mut waited: i64 = 0
        while waited < eff_interval {
            if watchdog_is_done(wd) {
                return
            }
            let step = min(50, eff_interval - waited)
            sleep_ms(step)
            waited += step
        }
        if watchdog_is_done(wd) {
            return
        }
        let now = now_ms()
        let cost = trace_total_cost_micro_usd(trace_handle)
        let snap = watchdog_tick_scan(wd, now, cost)
        for al in snap.new_alerts {
            trace_emit_watchdog_alert(trace_handle, al.task_id, al.worker_id, al.alert_type, al.detail)
        }
        trace_emit_watchdog_tick(
            trace_handle,
            snap.elapsed_s,
            snap.active_workers,
            snap.merged_tasks,
            snap.failed_tasks,
            snap.total_tasks,
            snap.cost_micro_usd,
            snap.excluded_providers,
            snap.total_alerts
        )
        let _ = eprint(format_watchdog_ticker(snap))
    }
}

fn run_peer_review_check_route(
    task_id: str,
    worker_id: str,
    cycle: i64,
    route: ModelRoute,
    api_key_override: str,
    wt_path: str,
    base_sha: str,
    task_summary: str,
    owned_files: [str],
    budget_wait_ms: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle
) -> PeerReviewOutcome needs { fs, net, exec, env, clock, async } {
    return run_peer_review_check_route_deadline(task_id, worker_id, cycle, route, api_key_override, wt_path, base_sha, "", task_summary, owned_files, budget_wait_ms, coord, wd, trace_handle, 0)
}

priv fn run_peer_review_check_route_deadline(
    task_id: str,
    worker_id: str,
    cycle: i64,
    route: ModelRoute,
    api_key_override: str,
    wt_path: str,
    base_sha: str,
    candidate_sha: str,
    task_summary: str,
    owned_files: [str],
    budget_wait_ms: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle,
    deadline_ms: i64
) -> PeerReviewOutcome needs { fs, net, exec, env, clock, async } {
    let diff_args = if candidate_sha != "" {
        ["diff", "--binary", base_sha, candidate_sha]
    } else if base_sha.trim() != "" {
        ["diff", base_sha]
    } else { ["diff"] }
    let (df_rc, df_tracked, df_err) = match git_before_deadline(wt_path, diff_args, 15000, deadline_ms) {
        Ok(t) => t
        Err(e) => return peer_review_error_outcome(f"peer_review git diff error: {e}", 0, true, 0, 0)
    }
    if df_rc != 0 {
        return peer_review_error_outcome(f"peer_review git diff failed (rc={df_rc}): {df_err.trim()}", 0, true, 0, 0)
    }
    let df_sb = StrBuf.new(df_tracked.len() + 256)
    df_sb.push(df_tracked)
    if candidate_sha == "" {
        match git_before_deadline(wt_path, ["-c", "core.quotePath=false", "status", "--porcelain", "--untracked-files=all"], 5000, deadline_ms) {
            Ok(st) {
                if st.0 != 0 {
                    return peer_review_error_outcome(f"peer_review git status failed (rc={st.0}): {st.2.trim()}", 0, true, 0, 0)
                }
                for line in st.1.lines() {
                    if line.len() >= 4 and line.starts_with("?? ") {
                        let rel = unquote_git_path(line[3..])
                        if rel == "" or is_worker_porcelain_runtime_path(rel) {
                            continue
                        }
                        match safe_resolve_path(wt_path, rel) {
                            Ok(full) {
                                if not fs_is_dir(full) {
                                    match fs_read_text(full) {
                                        Ok(content) {
                                            df_sb.push(f"\ndiff --git a/{rel} b/{rel}\nnew file\n--- /dev/null\n+++ b/{rel}\n")
                                            for cl in content.lines() {
                                                df_sb.push("+")
                                                df_sb.push(cl)
                                                df_sb.push("\n")
                                            }
                                        }
                                        Err(_) {}
                                    }
                                }
                            }
                            Err(_) {}
                        }
                    }
                }
            }
            Err(e) => return peer_review_error_outcome(f"peer_review git status error: {e}", 0, true, 0, 0)
        }
    }
    let df_out = df_sb.to_str()
    if deadline_expired(deadline_ms) {
        return peer_review_error_outcome("hard_timeout", 0, true, 0, 0)
    }
    if df_out.trim() == "" {
        return PeerReviewOutcome(
            ok: true,
            verdict: PeerReviewVerdict(verdict: "approve", approve: true, partial_review: false, reason: "empty diff", issues: []),
            error_msg: "",
            cost_micro_usd: 0,
            pricing_known: true,
            turns_charged: 0,
            unknown_cost_turns: 0
        )
    }
    let sys_prompt = peer_review_system_prompt()
    let (user_prompt, is_partial) = build_peer_review_user_prompt_ex(task_summary, owned_files, df_out)
    let eff_route = resolve_effective_route_billing(route, api_key_override)
    let proto = normalize_protocol(eff_route.protocol, eff_route.base_url)
    let bmode = parse_billing_mode(eff_route.billing_mode)
    let eff_max_tokens = clamp(if eff_route.max_tokens <= 0 { 4096 } else { eff_route.max_tokens }, 1, 1000000)
    let ctx_chars = clamp(sys_prompt.len() + user_prompt.len(), 0, 100000000)
    let (want_hold, _) = estimate_worst_case_route_micro_usd(eff_route, ctx_chars, eff_max_tokens)
    let t0 = now_ms()
    if watchdog_is_route_excluded(wd, proto, route.provider, route.model, t0) {
        return peer_review_error_outcome(f"peer_review: route excluded ({proto}|{route.provider}|{route.model})", 0, true, 0, 0)
    }
    if deadline_expired(deadline_ms) {
        return peer_review_error_outcome("hard_timeout", 0, true, 0, 0)
    }
    let (lease, _, _) = match coord_acquire_provider_turn_for_mode(coord, bmode, want_hold, deadline_timeout(budget_wait_ms, deadline_ms)) {
        Ok(tup) => tup
        Err(e) => return peer_review_error_outcome(e, 0, true, 0, 0)
    }
    if deadline_expired(deadline_ms) {
        let _ = coord_refund_provider_turn(coord, move lease)
        return peer_review_error_outcome("hard_timeout", 0, true, 0, 0)
    }
    let ignored = if proto == "openrouter" {
        watchdog_get_openrouter_ignored_providers(wd, now_ms())
    } else {
        []
    }
    let req = TurnRequest(
        system_prompt: sys_prompt,
        messages: [CanonicalMessage(role: "user", content: user_prompt, tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: eff_max_tokens,
        timeout_ms: if route.timeout_ms > 0 { route.timeout_ms } else { 180000 },
        stream: false,
        provider_ignore: ignored,
        workdir: wt_path
    )
    match complete_route_with_reasoning_before_deadline(route, api_key_override, req, "low", deadline_ms) {
        Err(pe) {
            let mut overrun = 0
            let mut forfeited = 0
            if pe.confirmed_pre_gen {
                let _ = coord_refund_provider_turn(coord, move lease)
            } else {
                let (_, ov, charge) = coord_settle_provider_turn_ex(coord, move lease, 0, true).unwrap_or((0, 0, 0))
                overrun = ov
                forfeited = charge
            }
            let _ = watchdog_record_route_err(wd, proto, route.provider, route.model, pe.message, now_ms())
            let t1 = now_ms()
            trace_emit_peer_review_settled(trace_handle, task_id, worker_id, cycle, "error", pe.message, 1, t0, t1, max(t1 - t0, 1), forfeited, route.model, pe.provider_name, overrun, forfeited)
            return peer_review_error_outcome(f"peer_review route error: {pe.kind}: {pe.message}", forfeited, pe.confirmed_pre_gen, if pe.confirmed_pre_gen { 0 } else { 1 }, if pe.confirmed_pre_gen { 0 } else { 1 })
        }
        Ok(r) {
            let u = r.usage
            let safe_in = clamp(u.input_tokens, 0, 100000000)
            let safe_out = clamp(u.output_tokens, 0, 100000000)
            let safe_cr = clamp(u.cache_read_tokens, 0, 100000000)
            let safe_cw = clamp(u.cache_write_tokens, 0, 100000000)
            let base_charge = compute_turn_charge(bmode, route.provider, route.model, safe_in, safe_out, safe_cr, safe_cw)
            let charge = if bmode == BillingMode.ApiMetered and r.reported_cost_micro_usd >= 0 {
                apply_reported_usage_cost(base_charge, r.reported_cost_micro_usd)
            } else {
                base_charge
            }
            let review_micro = charge.cost_micro_usd
            let review_known = charge.pricing_known
            let review_unk: i64 = if review_known { 0 } else { 1 }
            let (_, overrun, forfeited) = coord_settle_provider_turn_ex(coord, move lease, review_micro, false).unwrap_or((0, 0, 0))
            let _ = watchdog_record_route_ok(wd, proto, route.provider, route.model, 0, r.decode_tps, safe_out, now_ms())
            let t1 = now_ms()
            let lat = max(t1 - t0, 1)
            if deadline_expired(deadline_ms) {
                trace_emit_peer_review_settled(trace_handle, task_id, worker_id, cycle, "error", "hard_timeout", 1, t0, t1, lat, review_micro, route.model, r.provider_name, overrun, forfeited)
                return peer_review_error_outcome("hard_timeout", review_micro, review_known, 1, review_unk)
            }
            if not peer_review_turn_is_complete(r.stop_reason, r.tool_calls) {
                let err_msg = f"peer_review_truncated: stop_reason={r.stop_reason}"
                trace_emit_peer_review_settled(
                    trace_handle,
                    task_id,
                    worker_id,
                    cycle,
                    "error",
                    err_msg,
                    1,
                    t0,
                    t1,
                    lat,
                    review_micro,
                    route.model,
                    r.provider_name,
                        overrun,
                        forfeited
                )
                return peer_review_error_outcome(err_msg, review_micro, review_known, 1, review_unk)
            }
            match parse_peer_review_verdict_ex(r.assistant_text, is_partial) {
                Ok(v) {
                    trace_emit_peer_review_settled(
                        trace_handle,
                        task_id,
                        worker_id,
                        cycle,
                        v.verdict,
                        v.reason,
                        v.issues.len(),
                        t0,
                        t1,
                        lat,
                        review_micro,
                        route.model,
                        r.provider_name,
                        overrun,
                        forfeited
                    )
                    return PeerReviewOutcome(
                        ok: true,
                        verdict: v,
                        error_msg: "",
                        cost_micro_usd: review_micro,
                        pricing_known: review_known,
                        turns_charged: 1,
                        unknown_cost_turns: review_unk
                    )
                }
                Err(perr) {
                    let err_msg = f"peer_review_invalid_json: {perr}"
                    trace_emit_peer_review_settled(
                        trace_handle,
                        task_id,
                        worker_id,
                        cycle,
                        "error",
                        err_msg,
                        1,
                        t0,
                        t1,
                        lat,
                        review_micro,
                        route.model,
                        r.provider_name,
                        overrun,
                        forfeited
                    )
                    return peer_review_error_outcome(err_msg, review_micro, review_known, 1, review_unk)
                }
            }
        }
    }
}

fn hash_file_bytes_sha256(full_path: str) -> Result<str, str> needs { fs } {
    let file_size = match fs_stat_size(full_path) {
        Ok(sz) => sz
        Err(e) => return Err(f"rev_error:hash_failed:{full_path}")
    }
    if file_size < 0 {
        return Err(f"rev_error:hash_failed:{full_path}")
    }
    let f = fs_open_read(full_path)
    defer fs_close(f)
    let mut acc = sha256_bytes(str_to_bytes(f"chunked_sha256_v1:{file_size}:"))
    let chunk_size: i64 = 65536
    let mut offset: i64 = 0
    while offset < file_size {
        let want = min(chunk_size, file_size - offset)
        match fs_pread(f, offset, want) {
            Ok(chunk) {
                if chunk.len() == 0 {
                    return Err(f"rev_error:hash_failed:{full_path}")
                }
                let mut combined: [u8] = []
                for b in acc {
                    combined.push(b)
                }
                for b in chunk {
                    combined.push(b)
                }
                acc = sha256_bytes(combined)
                offset += chunk.len()
            }
            Err(_) => return Err(f"rev_error:hash_failed:{full_path}")
        }
    }
    return Ok(hex_encode(acc))
}

priv fn sort_str_list(xs: [str]) -> [str] {
    let mut out: [str] = []
    for x in xs {
        out.push(x)
    }
    let mut i: i64 = 1
    while i < out.len() {
        let key = out[i]
        let mut j = i - 1
        while j >= 0 and out[j] > key {
            out[j + 1] = out[j]
            j -= 1
        }
        out[j + 1] = key
        i += 1
    }
    return out
}

priv fn hash_untracked_files_from_status(workdir: str, status_raw: str) -> Result<str, str> needs { fs } {
    let mut acc = sha256_hex("untracked_v2")
    for line in status_raw.lines() {
        if line.len() >= 4 and line.starts_with("?? ") {
            let rel = unquote_git_path(line[3..])
            if rel == "" or is_worker_porcelain_runtime_path(rel) {
                continue
            }
            match safe_resolve_path(workdir, rel) {
                Ok(full) {
                    if not fs_is_dir(full) {
                        let fh = match hash_file_bytes_sha256(full) {
                            Ok(h) => h
                            Err(e) => return Err(e)
                        }
                        acc = sha256_hex(f"{acc}\n{rel}={fh}")
                    }
                }
                Err(_) => return Err(f"rev_error:hash_failed:{rel}")
            }
        }
    }
    return Ok(acc)
}

priv fn hash_nogit_workspace(workdir: str) -> Result<str, str> needs { fs } {
    let mut acc = sha256_hex("nogit_v2")
    let mut stack: [str] = [""]
    while stack.len() > 0 {
        let last = stack.len() - 1
        let cur_rel = stack[last]
        stack = stack[..last]
        let cur_full = if cur_rel == "" { workdir } else { f"{workdir}/{cur_rel}" }
        let raw_entries = match fs_list_dir(cur_full) {
            Ok(xs) => xs
            Err(_) => return Err(f"rev_error:hash_failed:{cur_full}")
        }
        let entries = sort_str_list(raw_entries)
        let mut subdirs: [str] = []
        for name in entries {
            if name == ".git" or name == ".mage" or name == "target" or name == "node_modules" {
                continue
            }
            let child_rel = if cur_rel == "" { name } else { f"{cur_rel}/{name}" }
            let child_full = f"{workdir}/{child_rel}"
            if fs_is_dir(child_full) {
                subdirs.push(child_rel)
            } else {
                let fh = match hash_file_bytes_sha256(child_full) {
                    Ok(h) => h
                    Err(e) => return Err(e)
                }
                acc = sha256_hex(f"{acc}\n{child_rel}={fh}")
            }
        }
        let mut k = subdirs.len() - 1
        while k >= 0 {
            stack.push(subdirs[k])
            k -= 1
        }
    }
    return Ok(acc[..24])
}

fn capture_worktree_rev(workdir: str, has_git: bool, _mut_counter: i64) -> (str, str) needs { fs, exec } {
    return capture_worktree_rev_with_timeout(workdir, has_git, 8000)
}

priv fn capture_worktree_rev_before_deadline(workdir: str, has_git: bool, deadline_ms: i64) -> (str, str) needs { fs, exec, clock } {
    if deadline_expired(deadline_ms) { return ("rev_error", "hard_timeout") }
    let remaining = deadline_timeout(40000, deadline_ms)
    if remaining < 5 { return ("rev_error", "hard_timeout") }
    return capture_worktree_rev_with_timeout(workdir, has_git, remaining / 5)
}

priv fn capture_worktree_rev_with_timeout(workdir: str, has_git: bool, timeout_ms: i64) -> (str, str) needs { fs, exec } {
    if not has_git {
        let h = match hash_nogit_workspace(workdir) {
            Ok(v) => v
            Err(e) => return ("rev_error", e)
        }
        return ("nogit", h)
    }
    let status = match git_exec(workdir, ["-c", "core.quotePath=false", "status", "--porcelain", "--untracked-files=all"], min(timeout_ms, 5000)) {
        Ok(t) {
            if t.0 != 0 {
                return ("rev_error", f"rev_error:git_status_rc_{t.0}:{sha256_hex(t.2)[..12]}")
            }
            t.1
        }
        Err(e) => return ("rev_error", f"rev_error:git_status_exec:{sha256_hex(e)[..12]}")
    }
    let head = match git_exec(workdir, ["rev-parse", "HEAD"], min(timeout_ms, 5000)) {
        Ok(t) => if t.0 == 0 { t.1.trim() } else { "" }
        Err(_) => ""
    }
    let tree = if head != "" {
        match git_exec(workdir, ["rev-parse", "HEAD^{tree}"], min(timeout_ms, 5000)) {
            Ok(t) {
                if t.0 != 0 {
                    return ("rev_error", f"rev_error:git_tree_rc_{t.0}:{sha256_hex(t.2)[..12]}")
                }
                t.1.trim()
            }
            Err(e) => return ("rev_error", f"rev_error:git_tree_exec:{sha256_hex(e)[..12]}")
        }
    } else {
        ""
    }
    let mut non_mage_dirty = false
    let mut filtered_status_lines: [str] = []
    for line in status.lines() {
        let tr = line.trim()
        if tr == "" {
            continue
        }
        if line.len() >= 4 and line.starts_with("?? ") {
            let p = unquote_git_path(line[3..])
            if is_worker_porcelain_runtime_path(p) {
                continue
            }
        }
        non_mage_dirty = true
        filtered_status_lines.push(line)
    }
    if not non_mage_dirty {
        return (head, tree)
    }
    let filtered_status = str_join(filtered_status_lines, "\n")
    let diff_head = if head != "" {
        match git_exec(workdir, ["diff", "--binary", "HEAD"], timeout_ms) {
            Ok(t) {
                if t.0 != 0 {
                    return ("rev_error", f"rev_error:git_diff_head_rc_{t.0}:{sha256_hex(t.2)[..12]}")
                }
                sha256_hex(t.1)
            }
            Err(e) => return ("rev_error", f"rev_error:git_diff_head_exec:{sha256_hex(e)[..12]}")
        }
    } else {
        match git_exec(workdir, ["diff", "--binary"], timeout_ms) {
            Ok(t) {
                if t.0 != 0 {
                    return ("rev_error", f"rev_error:git_diff_rc_{t.0}:{sha256_hex(t.2)[..12]}")
                }
                sha256_hex(t.1)
            }
            Err(e) => return ("rev_error", f"rev_error:git_diff_exec:{sha256_hex(e)[..12]}")
        }
    }
    let diff_c = match git_exec(workdir, ["diff", "--binary", "--cached"], timeout_ms) {
        Ok(t) {
            if t.0 != 0 {
                return ("rev_error", f"rev_error:git_diff_cached_rc_{t.0}:{sha256_hex(t.2)[..12]}")
            }
            sha256_hex(t.1)
        }
        Err(e) => return ("rev_error", f"rev_error:git_diff_cached_exec:{sha256_hex(e)[..12]}")
    }
    let untracked_h = match hash_untracked_files_from_status(workdir, status) {
        Ok(v) => v
        Err(e) => return ("rev_error", e)
    }
    let rev_tree = sha256_hex(f"{head}|{tree}|{filtered_status}|{diff_head}|{diff_c}|{untracked_h}")[..24]
    return (head, rev_tree)
}

priv fn dispatchable_stop_reason(stop: str) -> bool {
    return stop == "" or stop == "stop" or stop == "completed" or stop == "end_turn" or stop == "stop_sequence" or stop == "pause_turn" or stop == "tool_calls" or stop == "tool_use"
}

fn run_agent_worker_wd(
    task_id: str,
    worker_id: str,
    api_url: str,
    api_key: str,
    model: str,
    workdir: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool,
    is_team_mode: bool,
    task: str,
    max_turns: i64,
    max_output_tokens: i64,
    budget_wait_timeout_ms: i64,
    use_micro_usd: bool,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle
) -> Result<RunResult, str> needs { fs, net, exec, env, clock, async } {
    return run_agent_worker_wd_deadline(task_id, worker_id, api_url, api_key, model, workdir, base_sha, owned_files, allow_noop, is_team_mode, task, max_turns, max_output_tokens, budget_wait_timeout_ms, use_micro_usd, coord, wd, trace_handle, 0)
}

priv fn run_agent_worker_wd_deadline(
    task_id: str,
    worker_id: str,
    api_url: str,
    api_key: str,
    model: str,
    workdir: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool,
    is_team_mode: bool,
    task: str,
    max_turns: i64,
    max_output_tokens: i64,
    budget_wait_timeout_ms: i64,
    use_micro_usd: bool,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle,
    parent_deadline_ms: i64
) -> Result<RunResult, str> needs { fs, net, exec, env, clock, async } {
    let worker_t0 = now_ms()
    let hard_deadline_ms = if parent_deadline_ms > 0 { parent_deadline_ms } else { configured_run_deadline_ms() }
    if deadline_expired(hard_deadline_ms) { return Err("hard_timeout") }
    let state_dir = f"{workdir}/.mage"
    let spill_dir = f"{state_dir}/spill"
    let wal_path = f"{state_dir}/trajectory.jsonl"
    let mut runtime_files: [str] = []
    let checkpoint_path = f"{state_dir}/checkpoint.json"
    fs_mkdir_all(spill_dir)?

    let mut job_reg = job_registry_new(f"{state_dir}/jobs")
    let compact_cfg = default_compact_config(128000)
    let allow_unrestricted = not is_team_mode
    let has_git_repo = base_sha != ""

    let use_openai = is_openai_endpoint(api_url)
    let raw_worker_route = default_single_route(api_url, "", model)
    let eff_worker_bmode_str = if raw_worker_route.billing_mode == "local_free" and api_key.trim() != "" {
        "api_metered"
    } else {
        raw_worker_route.billing_mode
    }
    let worker_route = ModelRoute(
        name: raw_worker_route.name,
        protocol: raw_worker_route.protocol,
        provider: raw_worker_route.provider,
        model: raw_worker_route.model,
        base_url: raw_worker_route.base_url,
        api_key_env: raw_worker_route.api_key_env,
        billing_mode: eff_worker_bmode_str,
        cli_bin: raw_worker_route.cli_bin,
        max_tokens: raw_worker_route.max_tokens,
        timeout_ms: raw_worker_route.timeout_ms
    )
    let worker_bmode = parse_billing_mode(worker_route.billing_mode)
    let eff_max_tokens = clamp(if max_output_tokens <= 0 { 16384 } else { max_output_tokens }, 1, 1000000)
    let max_retries: i64 = 4

    let mut known_revs: Map<str, str> = {}
    let mut initial_task = task
    if is_team_mode and owned_files.len() > 0 {
        let preloaded = preload_owned_files(workdir, owned_files, mut known_revs)
        if preloaded != "" {
            initial_task = task + preloaded
        }
    }

    let mut messages: [str] = [make_user_text_message(initial_task)]
    let mut failure_history: [str] = []
    let mut completed_steps: [str] = []
    let mut failed_attempts: [str] = []
    let mut last_rev = ""
    let mut accepted_mutations: i64 = 0
    let mut first_mutation_turn: i64 = 0
    let mut turns_since_mutation: i64 = 0
    let mut total_input: i64 = 0
    let mut total_output: i64 = 0
    let mut total_cache_read: i64 = 0
    let mut total_cache_write: i64 = 0
    let mut total_cost_units: i64 = 0
    let mut total_cost_micro: i64 = 0
    let mut total_overrun_micro: i64 = 0
    let mut total_forfeited_micro: i64 = 0
    let mut sum_ttft_ms: i64 = 0
    let mut sum_decode_tps: i64 = 0
    let mut sum_hit_pct: i64 = 0
    let mut last_provider = ""
    let mut status = "max_turns"
    let mut submission = ""
    let mut submitted_revision = ("", "")
    let mut last_artifact_preview = ""
    let mut turns_done: i64 = 0
    let mut ok_turns: i64 = 0
    let mut consecutive_length_stops: i64 = 0
    let mut wrap_up_nudged = false
    let mut best_turn: i64 = 0
    let mut best_mutations: i64 = 0
    let mut best_test_pass_count: i64 = -1
    let mut best_check_ok = false
    let mut best_checkpoint_sha = ""
    let seeded_cp = load_seeded_best_checkpoint(workdir)
    best_turn = seeded_cp.best_turn
    best_mutations = seeded_cp.best_mutations
    best_test_pass_count = seeded_cp.best_test_pass_count
    best_check_ok = seeded_cp.best_check_ok
    best_checkpoint_sha = seeded_cp.best_commit_sha
    let mut cur_rev_test_passes: i64 = -1
    let mut all_pricing_known = true
    let mut unknown_cost_turns: i64 = 0
    let mut cur_rev_evidence = RevisionEvidence(
        task_id: task_id,
        tree_sha: "",
        head_sha: "",
        verify_cmd: "",
        verify_status: "unverified",
        verify_passed: false,
        verify_exit_code: -1,
        checked_at_ms: 0
    )
    let eff_budget_wait = if budget_wait_timeout_ms <= 0 { 30000 } else { budget_wait_timeout_ms }
    let (plug_reg, mcp_servers) = load_workspace_extensions(workdir)
    let sup_interval = resolve_supervisor_interval()
    let mut consecutive_readonly_turns: i64 = 0
    let mut readonly_nudge_sent = false
    let wd_read_roots = load_read_roots(workdir)
    let mut wd_call_guard = repeat_call_guard_new()

    watchdog_update_worker(wd, worker_id, task_id, "llm", 0, 0, 0, worker_t0)
    let mut pending_batch_rejection = load_tool_rejections(state_dir)?.len() > 0

    while max_turns <= 0 or turns_done < max_turns {
        if should_run_supervisor_checkin(max_turns, turns_done, sup_interval) {
            if deadline_expired(hard_deadline_ms) {
                let _ = trace_flush(trace_handle)
                status = "hard_timeout"
                break
            }
            let sup_sys = "You are a concise coding-session supervisor. Output strict JSON only: {\"action\":\"continue\"|\"handover\"|\"stop\",\"guidance\":\"...\"}."
            let sup_prompt = build_supervisor_checkin_prompt(turns_done, accepted_mutations, total_cost_micro, completed_steps, failed_attempts)
            let sup_chars = sup_sys.len() + sup_prompt.len()
            let (sup_hold_micro, _) = estimate_worst_case_route_micro_usd(worker_route, sup_chars, 256)
            let sup_want_hold = if use_micro_usd {
                sup_hold_micro
            } else if allows_zero_hold(worker_bmode) {
                0
            } else {
                max((sup_hold_micro + 9999) / 10000, 1)
            }
            let sup_acq = coord_acquire_provider_turn_for_mode(coord, worker_bmode, sup_want_hold, deadline_timeout(eff_budget_wait, hard_deadline_ms))
            let (sup_lease, sup_wait_ms, sup_hold_units) = match sup_acq {
                Ok(tup) => tup
                Err(reason) {
                    trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "supervisor_checkin_denied", f"turn={turns_done} reason={reason}")
                    let _ = trace_flush(trace_handle)
                    status = if deadline_expired(hard_deadline_ms) { "hard_timeout" } else { reason }
                    break
                }
            }
            if deadline_expired(hard_deadline_ms) {
                let _ = coord_refund_provider_turn(coord, move sup_lease)
                status = "hard_timeout"
                break
            }
            let sup_hold_micro_eff = if use_micro_usd { sup_hold_units } else { sup_hold_units * 10000 }
            let sup_ign = watchdog_get_openrouter_ignored_providers(wd, now_ms())
            let mut sup_action = "continue"
            let mut sup_guidance = ""
            let mut sup_ok = false
            let mut sup_turn_micro: i64 = 0
            let mut sup_forfeited_micro: i64 = 0
            let mut sup_overrun_micro: i64 = 0
            let mut sup_in_tok: i64 = 0
            let mut sup_out_tok: i64 = 0
            let mut sup_start_ms: i64 = now_ms()
            let mut sup_end_ms: i64 = sup_start_ms
            let sup_res = call_provider_raw_chat(api_url, api_key, model, sup_sys, sup_prompt, 256, deadline_timeout(min(30000, worker_route.timeout_ms), hard_deadline_ms), sup_ign)
            match sup_res {
                Ok(sr) {
                    let u = sr.usage
                    let safe_in = clamp(u.input_tokens, 0, 100000000)
                    let safe_out = clamp(u.output_tokens, 0, 100000000)
                    let safe_cr = clamp(u.cache_read_tokens, 0, 100000000)
                    let safe_cw = clamp(u.cache_write_tokens, 0, 100000000)
                    let charge_prov = if use_openai { worker_route.provider } else { "anthropic" }
                    let base_charge = compute_turn_charge(worker_bmode, charge_prov, model, safe_in, safe_out, safe_cr, safe_cw)
                    let charge = if worker_bmode == BillingMode.ApiMetered and sr.reported_cost_micro_usd >= 0 {
                        apply_reported_usage_cost(base_charge, sr.reported_cost_micro_usd)
                    } else {
                        base_charge
                    }
                    if not charge.pricing_known {
                        all_pricing_known = false
                        unknown_cost_turns += 1
                    }
                    sup_turn_micro = charge.cost_micro_usd
                    let sup_settle_units = if use_micro_usd { sup_turn_micro } else { (sup_turn_micro + 9999) / 10000 }
                    match coord_settle_provider_turn_ex(coord, move sup_lease, sup_settle_units, false) {
                        Ok(st) {
                            sup_overrun_micro = if use_micro_usd { st.1 } else { st.1 * 10000 }
                        }
                        Err(_) {}
                    }
                    sup_ok = true
                    sup_in_tok = safe_in
                    sup_out_tok = safe_out
                    sup_start_ms = if sr.start_ms > 0 { sr.start_ms } else { sup_start_ms }
                    sup_end_ms = if sr.end_ms >= sup_start_ms { sr.end_ms } else { sup_start_ms }
                    total_input += safe_in
                    total_output += safe_out
                    total_cache_read += safe_cr
                    total_cache_write += safe_cw
                    total_cost_micro += sup_turn_micro
                    total_overrun_micro += sup_overrun_micro
                    let dec = parse_supervisor_decision(sr.assistant_text)
                    sup_action = dec.0
                    sup_guidance = dec.1
                }
                Err(_) {
                    match coord_settle_provider_turn_ex(coord, move sup_lease, 0, true) {
                        Ok(st) {
                            sup_forfeited_micro = if use_micro_usd { st.2 } else { st.2 * 10000 }
                        }
                        Err(_) {}
                    }
                    total_forfeited_micro += sup_forfeited_micro
                    sup_end_ms = now_ms()
                }
            }
            trace_emit_llm_turn_ex(
                trace_handle,
                task_id,
                worker_id,
                turns_done,
                -1,
                model,
                worker_route.provider,
                200,
                "supervisor_checkin",
                0,
                0,
                sup_chars,
                sup_in_tok,
                0,
                sup_out_tok,
                0,
                sup_start_ms,
                sup_end_ms,
                0,
                0,
                max(sup_end_ms - sup_start_ms, 0),
                0,
                sup_turn_micro,
                sup_hold_micro_eff,
                sup_turn_micro,
                sup_forfeited_micro,
                sup_overrun_micro,
                sup_wait_ms,
                0,
                0,
                false,
                if sup_ok { "ok" } else { "error" },
                if sup_ok { "" } else { "supervisor_call_failed" }
            )
            trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "supervisor_checkin", f"turn={turns_done} action={sup_action} guidance={sup_guidance} cost_micro_usd={sup_turn_micro}")
            let _ = trace_flush(trace_handle)
            if deadline_expired(hard_deadline_ms) {
                status = "hard_timeout"
                break
            }
            if sup_action == "stop" {
                status = "supervisor_stopped"
                break
            }
            if sup_action == "handover" {
                let handoff = build_supervisor_handover_message(task, turns_done, accepted_mutations, completed_steps, sup_guidance)
                messages = [make_user_text_message(handoff)]
            } else if sup_guidance != "" {
                messages.push(make_user_text_message(f"[supervisor] {sup_guidance}"))
            }
        }
        turns_done += 1
        watchdog_update_worker(wd, worker_id, task_id, "llm", turns_done, accepted_mutations, total_cost_micro, now_ms())
        match compact_messages_strict(messages, compact_cfg) {
            Ok(comp) {
                if comp.compacted {
                    messages = comp.messages_json
                    trace_emit_watchdog_alert(
                        trace_handle,
                        task_id,
                        worker_id,
                        "context_compaction",
                        f"dropped={comp.dropped_count} tokens={comp.tokens_before}->{comp.tokens_after}"
                    )
                }
            }
            Err(ce) {
                trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "context_limit_exceeded", ce)
                status = ce
                break
            }
        }
        let ctx_chars = compute_context_chars(messages, use_openai)
        let (route_hold_micro, _) = estimate_worst_case_route_micro_usd(worker_route, ctx_chars, eff_max_tokens)
        let want_hold = if use_micro_usd {
            route_hold_micro
        } else if allows_zero_hold(worker_bmode) {
            0
        } else {
            max((route_hold_micro + 9999) / 10000, 1)
        }

        let mut got_resp: Option<ProviderResponse> = None
        let mut fatal_turn_status = ""
        let mut attempt: i64 = 1

        while attempt <= max_retries + 1 {
            let mut eff_acq_wait = eff_budget_wait
            if hard_deadline_ms > 0 {
                let rem_wd = hard_deadline_ms - now_ms()
                if rem_wd <= 0 {
                    fatal_turn_status = "hard_timeout"
                    break
                }
                eff_acq_wait = min(eff_acq_wait, max(rem_wd, 1))
            }
            let acq = if use_micro_usd and allows_zero_hold(worker_bmode) {
                coord_acquire_provider_turn_for_mode(coord, worker_bmode, 0, eff_acq_wait)
            } else {
                coord_acquire_provider_turn_ex(coord, max(want_hold, 1), eff_acq_wait)
            }
            let (lease, prov_wait_ms, hold_units) = match acq {
                Ok(tup) => tup
                Err(reason) {
                    if deadline_expired(hard_deadline_ms) {
                        fatal_turn_status = "hard_timeout"
                    } else {
                        fatal_turn_status = reason
                    }
                    break
                }
            }
            if deadline_expired(hard_deadline_ms) {
                let _ = coord_refund_provider_turn(coord, move lease)
                fatal_turn_status = "hard_timeout"
                break
            }
            let hold_micro = if use_micro_usd { hold_units } else { hold_units * 10000 }
            let ignored_providers = watchdog_get_openrouter_ignored_providers(wd, now_ms())
            let wire_max_tokens = if use_openai and (max_output_tokens <= 0 or model.to_lower().contains("deepseek")) { 0 } else { eff_max_tokens }
            let call_res = call_provider_with_ignore(api_url, api_key, model, messages, wire_max_tokens, deadline_timeout(180000, hard_deadline_ms), ignored_providers)

            match call_res {
                Ok(r) {
                    let u = r.usage
                    let safe_in = clamp(u.input_tokens, 0, 100000000)
                    let safe_out = clamp(u.output_tokens, 0, 100000000)
                    let safe_cr = clamp(u.cache_read_tokens, 0, 100000000)
                    let safe_cw = clamp(u.cache_write_tokens, 0, 100000000)
                    let uncached_in = if use_openai {
                        max(safe_in - safe_cr, 0)
                    } else {
                        safe_in
                    }
                    let eff_bmode = if use_micro_usd { worker_bmode } else { worker_bmode }
                    let charge_prov = if use_openai { worker_route.provider } else { "anthropic" }
                    let base_charge = compute_turn_charge(eff_bmode, charge_prov, model, safe_in, safe_out, safe_cr, safe_cw)
                    let charge = if eff_bmode == BillingMode.ApiMetered and r.reported_cost_micro_usd >= 0 {
                        apply_reported_usage_cost(base_charge, r.reported_cost_micro_usd)
                    } else {
                        base_charge
                    }
                    if not charge.pricing_known {
                        all_pricing_known = false
                        unknown_cost_turns += 1
                    }
                    let turn_micro = charge.cost_micro_usd
                    let turn_cents = if turn_micro <= 0 { 0 } else { (turn_micro + 9999) / 10000 }
                    let settle_units = if use_micro_usd { turn_micro } else { turn_cents }
                    let mut overrun_delta: i64 = 0
                    match coord_settle_provider_turn_ex(coord, move lease, settle_units, false) {
                        Ok(st) {
                            let (_, ov, _) = st
                            overrun_delta = ov
                        }
                        Err(_) {}
                    }
                    let overrun_micro = if use_micro_usd { overrun_delta } else { overrun_delta * 10000 }

                    let eff_ttft_wd = if r.was_streamed { r.ttft_ms } else { 0 }
                    match watchdog_record_provider_ok(wd, r.provider_name, eff_ttft_wd, r.decode_tps, safe_out, now_ms()) {
                        Some(why) {
                            trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "provider_circuit_breaker", f"excluded provider={r.provider_name}: {why}")
                        }
                        None {}
                    }

                    total_input += safe_in
                    total_output += safe_out
                    total_cache_read += safe_cr
                    total_cache_write += safe_cw
                    total_cost_units += settle_units
                    total_cost_micro += turn_micro
                    total_overrun_micro += overrun_micro
                    sum_ttft_ms += r.ttft_ms
                    sum_decode_tps += r.decode_tps
                    sum_hit_pct += r.cache_hit_pct
                    ok_turns += 1
                    if r.provider_name != "" {
                        last_provider = r.provider_name
                    }
                    watchdog_update_worker(wd, worker_id, task_id, "tools", turns_done, accepted_mutations, total_cost_micro, now_ms())

                    trace_emit_llm_turn_ex(
                        trace_handle,
                        task_id,
                        worker_id,
                        turns_done,
                        attempt,
                        model,
                        r.provider_name,
                        r.http_status,
                        r.stop_reason,
                        0,
                        r.request_bytes,
                        ctx_chars,
                        safe_in,
                        safe_cr,
                        safe_out,
                        r.cache_hit_pct,
                        r.start_ms,
                        r.end_ms,
                        r.ttft_ms,
                        r.decode_ms,
                        r.total_ms,
                        r.decode_tps,
                        turn_micro,
                        hold_micro,
                        turn_micro,
                        0,
                        overrun_micro,
                        prov_wait_ms,
                        r.reasoning_chunks,
                        r.reasoning_chars,
                        r.was_streamed,
                        "ok",
                        ""
                    )

                    let mut ev = "turn_complete"
                    if r.tool_calls.len() > 0 {
                        ev = f"tool_call:{r.tool_calls[0].name}"
                    }
                    wal_append(wal_path, TrajectoryEntry(
                        step: turns_done,
                        event: ev,
                        cache_read_tokens: safe_cr,
                        cache_write_tokens: safe_cw,
                        input_tokens: safe_in,
                        output_tokens: safe_out,
                        cost_cents: turn_cents,
                        latency_ms: r.total_ms
                    ))?
                    if not str_list_contains(runtime_files, ".mage/trajectory.jsonl") { runtime_files.push(".mage/trajectory.jsonl") }
                    got_resp = Some(r)
                    break
                }
                Err(pe) {
                    match watchdog_record_provider_err(wd, pe.provider_name, pe.message, now_ms()) {
                        Some(why) {
                            trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "provider_circuit_breaker", f"excluded provider={pe.provider_name}: {why}")
                        }
                        None {}
                    }
                    let retryable = is_safe_retryable_provider_error(pe)
                    let can_retry = retryable and attempt <= max_retries
                    let backoff = if can_retry {
                        deterministic_backoff_ms(worker_id, turns_done, attempt, pe.retry_after_ms)
                    } else {
                        0
                    }
                    let err_summary = f"{pe.kind}: {pe.message}"
                    let dur_ms = max(pe.end_ms - pe.start_ms, 1)

                    if pe.confirmed_pre_gen {
                        let _ = coord_refund_provider_turn(coord, move lease)
                        trace_emit_llm_turn(
                            trace_handle,
                            task_id,
                            worker_id,
                            turns_done,
                            attempt,
                            model,
                            pe.provider_name,
                            pe.http_status,
                            "",
                            backoff,
                            pe.request_bytes,
                            ctx_chars,
                            0,
                            0,
                            0,
                            0,
                            pe.start_ms,
                            pe.end_ms,
                            dur_ms,
                            0,
                            dur_ms,
                            0,
                            0,
                            hold_micro,
                            0,
                            0,
                            0,
                            prov_wait_ms,
                            false,
                            if can_retry { "retry_refunded" } else { "error_refunded" },
                            err_summary
                        )
                    } else {
                        let mut forfeited_units: i64 = hold_units
                        if can_retry {
                            match coord_forfeit_provider_retry_ex(coord, move lease) {
                                Ok(st) {
                                    let (_, _, f_u) = st
                                    forfeited_units = f_u
                                }
                                Err(_) {}
                            }
                        } else {
                            match coord_settle_provider_turn_ex(coord, move lease, 0, true) {
                                Ok(st) {
                                    let (_, _, f_u) = st
                                    forfeited_units = f_u
                                }
                                Err(_) {}
                            }
                        }
                        let forfeited_micro = if use_micro_usd { forfeited_units } else { forfeited_units * 10000 }
                        total_forfeited_micro += forfeited_micro
                        trace_emit_llm_turn(
                            trace_handle,
                            task_id,
                            worker_id,
                            turns_done,
                            attempt,
                            model,
                            pe.provider_name,
                            pe.http_status,
                            "",
                            backoff,
                            pe.request_bytes,
                            ctx_chars,
                            0,
                            0,
                            0,
                            0,
                            pe.start_ms,
                            pe.end_ms,
                            dur_ms,
                            0,
                            dur_ms,
                            0,
                            0,
                            hold_micro,
                            0,
                            forfeited_micro,
                            0,
                            prov_wait_ms,
                            false,
                            if can_retry { "retry_forfeited" } else { "error_forfeited" },
                            err_summary
                        )
                    }

                    failed_attempts.push(f"turn_{turns_done}_attempt_{attempt}: {err_summary}")
                    let _ = wal_append(wal_path, TrajectoryEntry(
                        step: turns_done,
                        event: f"provider_error:{pe.kind}:attempt_{attempt}",
                        cache_read_tokens: 0,
                        cache_write_tokens: 0,
                        input_tokens: 0,
                        output_tokens: 0,
                        cost_cents: 0,
                        latency_ms: dur_ms
                    ))

                    if can_retry {
                        sleep_ms(backoff)
                        attempt += 1
                        continue
                    }
                    fatal_turn_status = f"provider_error: {err_summary}"
                    break
                }
            }
        }

        if fatal_turn_status != "" {
            let low_fatal = fatal_turn_status.to_lower()
            let is_native_len_trunc = low_fatal.contains("native_finish_reason: length") or low_fatal.contains("native_finish_reason: max_tokens") or low_fatal.contains("native_finish_reason: max_output_tokens")
            if is_native_len_trunc {
                consecutive_length_stops += 1
                failed_attempts.push(f"turn_{turns_done}_incomplete_stop:native_length")
                if consecutive_length_stops >= 3 or (max_turns > 0 and turns_done >= max_turns) {
                    status = "incomplete_turn: length"
                    break
                }
                if use_openai {
                    messages.push(f"{{\"role\":\"assistant\",\"content\":{json_escape(\"(truncated)\")}}}")
                } else {
                    messages.push(make_assistant_message_raw(f"[{{\"type\":\"text\",\"text\":{json_escape(\"(truncated)\")}}}]"))
                }
                messages.push(make_user_text_message("Your previous response hit max_tokens and truncated a tool call before completion. Keep your reasoning brief and emit a smaller write/edit call (or split into 2 smaller edits)."))
                turns_since_mutation += 1
                continue
            }
            status = fatal_turn_status
            break
        }
        let resp = match got_resp {
            Some(r) => r
            None {
                status = "provider_error: no_response"
                break
            }
        }

        let resp = match validate_provider_turn_for_dispatch(resp) {
            Ok(r) => r
            Err(e) {
                for call in resp.tool_calls {
                    if tool_is_submit(call.name) {
                        trace_rejected_submit(trace_handle, task_id, worker_id, turns_done, call.name, e)
                    }
                }
                status = f"provider_error: {e}"
                break
            }
        }

        if deadline_expired(hard_deadline_ms) {
            let _ = trace_flush(trace_handle)
            status = "hard_timeout"
            break
        }

        let low_stop = resp.stop_reason.trim().to_lower()
        if low_stop == "length" or low_stop == "max_tokens" or provider_stop_is_incomplete(low_stop) {
            consecutive_length_stops += 1
            failed_attempts.push(f"turn_{turns_done}_incomplete_stop:{resp.stop_reason}")
            if consecutive_length_stops >= 3 or (max_turns > 0 and turns_done >= max_turns) {
                status = f"incomplete_turn: {resp.stop_reason}"
                break
            }
            let partial_txt = if resp.assistant_text.trim() != "" { resp.assistant_text } else { "(truncated)" }
            if use_openai {
                messages.push(f"{{\"role\":\"assistant\",\"content\":{json_escape(partial_txt)}}}")
            } else {
                messages.push(make_assistant_message_raw(f"[{{\"type\":\"text\",\"text\":{json_escape(partial_txt)}}}]"))
            }
            messages.push(make_user_text_message("Your previous response hit max_tokens and was truncated before completing the tool call. Keep your reasoning brief and emit a concise write/edit call (or split into 2 smaller edits)."))
            turns_since_mutation += 1
            continue
        }
        consecutive_length_stops = 0
        if not dispatchable_stop_reason(low_stop) {
            failed_attempts.push(f"turn_{turns_done}_incomplete_stop:{resp.stop_reason}")
            status = f"incomplete_turn: {resp.stop_reason}"
            break
        }

        if use_openai {
            messages.push(resp.raw_content_json)
        } else {
            messages.push(make_assistant_message_raw(resp.raw_content_json))
        }

        if resp.tool_calls.len() == 0 {
            let clean_stop = resp.stop_reason == "stop" or resp.stop_reason == "end_turn"
            let clean_text = resp.assistant_text.trim()
            if not clean_stop {
                failed_attempts.push(f"turn_{turns_done}_incomplete_stop:{resp.stop_reason}")
                if max_turns > 0 and turns_done >= max_turns {
                    status = f"incomplete_turn: {resp.stop_reason}"
                    break
                }
                messages.push(make_user_text_message(f"Your response terminated with finish_reason=`{resp.stop_reason}` rather than a clean stop. Finish the task and call `submit` with a concise summary."))
                turns_since_mutation += 1
                continue
            }
            if clean_text == "" {
                failed_attempts.push(f"turn_{turns_done}_empty_response")
                if max_turns > 0 and turns_done >= max_turns {
                    status = "empty_response"
                    break
                }
                messages.push(make_user_text_message("Your response was empty. Complete the task and call `submit` with a concise summary."))
                turns_since_mutation += 1
                continue
            }
            if pending_batch_rejection {
                failed_attempts.push(f"turn_{turns_done}_blocked_after_rejection")
                status = "blocked_after_rejection"
                break
            }
            if is_team_mode {
                failed_attempts.push(f"turn_{turns_done}_unsubmitted_stop")
                submission = clean_text
                status = "unsubmitted"
                break
            }
            submission = clean_text
            status = "completed"
            break
        }

        let mut batch_has_run = false
        for tc_chk in resp.tool_calls {
            if tc_chk.name == "run" {
                batch_has_run = true
            }
        }
        let pre_batch_rev = if batch_has_run {
            capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
        } else {
            ("", "")
        }

        let mut outcomes: [ToolExecOutcome] = []
        let mut call_idx: i64 = 0
        let mut batch_mutations: i64 = 0
        while call_idx < resp.tool_calls.len() and not deadline_expired(hard_deadline_ms) {
            let call = resp.tool_calls[call_idx]
            if call.name.starts_with("mcp__") {
                let prior = start_worker_tool(workdir, call, hard_deadline_ms)?
                let out = dispatch_mcp_with_hooks(mcp_servers, plug_reg, workdir, call, hard_deadline_ms)
                finish_worker_tool(workdir, call, out, prior, deadline_expired(hard_deadline_ms))?
                outcomes.push(out)
                call_idx += 1
                continue
            }
            let mut span: [ToolCall] = []
            while call_idx < resp.tool_calls.len() and not resp.tool_calls[call_idx].name.starts_with("mcp__") {
                span.push(resp.tool_calls[call_idx])
                call_idx += 1
            }
            let span_out = execute_tool_batch_with_jobs_ext2(
                workdir, spill_dir, turns_done, span, owned_files, allow_unrestricted, coord,
                mut known_revs, mut job_reg, is_team_mode, allow_noop, accepted_mutations + batch_mutations,
                turns_since_mutation, plug_reg, wd_read_roots, mut wd_call_guard, hard_deadline_ms, true
            )
            let mut span_idx: i64 = 0
            for out in span_out {
                if out.output.starts_with("worker journal:") { return Err(out.output) }
                let name = span[span_idx].name
                if name == "run" {
                    record_runtime_spill_file(workdir, mut runtime_files, out.output)
                }
                if out.ok and (name == "write" or name == "write_file" or name == "edit" or name == "edit_file") and not is_noop_mutation_output(out.output) {
                    batch_mutations += 1
                }
                outcomes.push(out)
                span_idx += 1
            }
        }
        if deadline_expired(hard_deadline_ms) {
            status = "hard_timeout"
            break
        }
        let mut tool_result_blocks: [str] = []
        let mut openai_tool_msgs: [str] = []
        let mut did_submit = false
        let mut doom_escalated = false
        let mut turn_mutated = false
        let mut turn_test_passes: i64 = cur_rev_test_passes
        let mut batch_has_error: bool = false
        for outcome in outcomes {
            if not outcome.ok or (outcome.ran_check and not outcome.check_ok) { batch_has_error = true }
        }
        pending_batch_rejection = load_tool_rejections(state_dir)?.len() > 0
        if pending_batch_rejection {
            for path in [".mage/pending_rejection.txt", ".mage/unresolved_checks.txt"] {
                if not str_list_contains(runtime_files, path) { runtime_files.push(path) }
            }
        }
        let mut final_candidate_call = -1
        for j in 0..resp.tool_calls.len() {
            if tool_changes_candidate(resp.tool_calls[j].name) { final_candidate_call = j }
        }

        let mut ti: i64 = 0
        while ti < resp.tool_calls.len() {
            let tc = resp.tool_calls[ti]
            let mut oc = outcomes[ti]

            let submit_revision = if oc.ok and oc.is_submit {
                capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
            } else { ("", "") }
            if oc.ok and oc.is_submit {
                if batch_has_error or ti < final_candidate_call {
                    oc = rejection_outcome(oc, "submit_rejected: submit must follow successful candidate changes")
                } else {
                    match check_submitted_source(workdir, base_sha, state_dir, hard_deadline_ms) {
                        Ok(_) {}
                        Err(e) => oc = rejection_outcome(oc, f"submit_rejected: {e}")
                    }
                }
            }

            if oc.ok and oc.is_submit and is_team_mode {
                match verify_worktree_changes_strict(workdir, base_sha, owned_files, allow_noop, allow_unrestricted) {
                    Ok(_) {}
                    Err(verr) {
                        oc.ok = false
                        oc.is_submit = false
                        oc.exit_code = 1
                        oc.output = f"submit_rejected: {verr}"
                    }
                }
            }

            let (oc_h, oc_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
            if oc.ok and oc.is_submit and (oc_h == "rev_error" or (oc_h, oc_t) != submit_revision) {
                oc = rejection_outcome(oc, "submit_rejected: checkout changed during submission checks")
            }
            let rej_reason = classify_tool_rejection_reason(tc.name, oc.ok, oc.output)
            let oc_rev = RevisionEvidence(
                task_id: task_id,
                tree_sha: oc_t,
                head_sha: oc_h,
                verify_cmd: "",
                verify_status: "unverified",
                verify_passed: false,
                verify_exit_code: -1,
                checked_at_ms: 0
            )
            trace_emit_tool_call_ex(
                trace_handle,
                task_id,
                worker_id,
                turns_done,
                tc.name,
                oc.category,
                oc.start_ms,
                oc.end_ms,
                oc.duration_ms,
                oc.queue_wait_ms,
                oc.exit_code,
                oc.files_scanned,
                oc.bytes_scanned,
                oc.matches,
                oc.ok,
                rej_reason
            )
            trace_inline_check(trace_handle, task_id, worker_id, turns_done, oc)

            if cur_rev_evidence.verify_passed and not evidence_matches_rev(cur_rev_evidence, oc_h, oc_t) {
                cur_rev_evidence = RevisionEvidence(
                    task_id: task_id,
                    tree_sha: "",
                    head_sha: "",
                    verify_cmd: "",
                    verify_status: "unverified",
                    verify_passed: false,
                    verify_exit_code: -1,
                    checked_at_ms: 0
                )
                cur_rev_test_passes = -1
                turn_test_passes = -1
            }
            if oc.ok {
                let rev_seen = extract_rev_token(oc.output)
                if rev_seen != "" {
                    last_rev = rev_seen
                }
                if (tc.name == "edit" or tc.name == "edit_file" or tc.name == "write" or tc.name == "write_file") and not is_noop_mutation_output(oc.output) {
                    accepted_mutations += 1
                    if first_mutation_turn == 0 {
                        first_mutation_turn = turns_done
                    }
                    turn_mutated = true
                    turn_test_passes = -1
                    cur_rev_test_passes = -1
                    let (mut_h, mut_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
                    if oc.ran_check and oc.check_ok {
                        cur_rev_evidence = RevisionEvidence(
                            task_id: task_id,
                            tree_sha: mut_t,
                            head_sha: mut_h,
                            verify_cmd: "magic_check",
                            verify_status: "passed",
                            verify_passed: true,
                            verify_exit_code: 0,
                            checked_at_ms: now_ms()
                        )
                    } else {
                        cur_rev_evidence = RevisionEvidence(
                            task_id: task_id,
                            tree_sha: "",
                            head_sha: "",
                            verify_cmd: "",
                            verify_status: "unverified",
                            verify_passed: false,
                            verify_exit_code: -1,
                            checked_at_ms: 0
                        )
                    }
                }
                if tc.name == "run" and command_counts_as_verification(oc.output, oc.exit_code) {
                    let parsed_tp = parse_test_pass_count(oc.output)
                    if parsed_tp >= 0 {
                        let (run_h, run_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
                        if parsed_tp > turn_test_passes {
                            turn_test_passes = parsed_tp
                        }
                        cur_rev_test_passes = turn_test_passes
                        cur_rev_evidence = RevisionEvidence(
                            task_id: task_id,
                            tree_sha: run_t,
                            head_sha: run_h,
                            verify_cmd: "run",
                            verify_status: "passed",
                            verify_passed: true,
                            verify_exit_code: 0,
                            checked_at_ms: now_ms()
                        )
                    }
                }
                watchdog_clear_worker_error(wd, worker_id, now_ms())
                if tc.name == "artifact" {
                    last_artifact_preview = oc.output
                }
                completed_steps.push(f"step_{turns_done}:{tc.name}")
                let mut ok_out = oc.output
                if oc.is_submit {
                    did_submit = true
                    submission = oc.submission
                    submitted_revision = (oc_h, oc_t)
                }
                if not did_submit and max_turns > 0 and ti == resp.tool_calls.len() - 1 {
                    let rem_nudge = wrap_up_nudge_remaining(turns_done, max(max_turns, 1), accepted_mutations, wrap_up_nudged)
                    if rem_nudge > 0 {
                        wrap_up_nudged = true
                        ok_out = ok_out + "\n\n" + format_wrap_up_nudge(rem_nudge)
                    }
                }
                if use_openai {
                    openai_tool_msgs.push(make_openai_tool_result_message(tc.id, ok_out))
                } else {
                    tool_result_blocks.push(make_tool_result_block(tc.id, ok_out, false))
                }
            } else {
                if tc.name == "run" and not command_output_is_unfinished(oc.output, oc.exit_code) {
                    let parsed_tp = parse_test_pass_count(oc.output)
                    let verified_cap = failed_run_pass_ceiling(best_test_pass_count, best_check_ok)
                    if parsed_tp >= 0 and parsed_tp <= verified_cap and parsed_tp > turn_test_passes {
                        turn_test_passes = parsed_tp
                    }
                }
                let key = make_attempt_key(tc.name, tc.input_json, last_rev, oc.output)
                let verdict = record_failure(mut failure_history, key)
                watchdog_record_worker_error(wd, worker_id, key, now_ms())
                failed_attempts.push(f"step_{turns_done}:{tc.name}:{oc.output}")
                let mut err_out = oc.output
                if verdict == 1 {
                    let hint = corrective_hint(tc.name, oc.output)
                    err_out = f"{oc.output}\n{hint}"
                } else if verdict >= 2 {
                    err_out = f"{oc.output}\n[loop_guard_escalate] 3rd identical failure; stopping."
                    doom_escalated = true
                }
                if not doom_escalated and max_turns > 0 and ti == resp.tool_calls.len() - 1 {
                    let rem_nudge = wrap_up_nudge_remaining(turns_done, max(max_turns, 1), accepted_mutations, wrap_up_nudged)
                    if rem_nudge > 0 {
                        wrap_up_nudged = true
                        err_out = err_out + "\n\n" + format_wrap_up_nudge(rem_nudge)
                    }
                }
                if use_openai {
                    openai_tool_msgs.push(make_openai_tool_result_message(tc.id, err_out))
                } else {
                    tool_result_blocks.push(make_tool_result_block(tc.id, err_out, true))
                }
                if doom_escalated {
                    break
                }
            }
            ti += 1
        }
        while ti < resp.tool_calls.len() {
            let tcc = resp.tool_calls[ti]
            if use_openai {
                openai_tool_msgs.push(make_openai_tool_result_message(tcc.id, "tool_call cancelled: batch aborted before execution"))
            } else {
                tool_result_blocks.push(make_tool_result_block(tcc.id, "tool_call cancelled: batch aborted before execution", true))
            }
            ti += 1
        }

        if batch_has_run {
            let post_batch_rev = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
            if post_batch_rev.0 != pre_batch_rev.0 or post_batch_rev.1 != pre_batch_rev.1 {
                turn_test_passes = -1
                cur_rev_test_passes = -1
                cur_rev_evidence = RevisionEvidence(
                    task_id: task_id,
                    tree_sha: "",
                    head_sha: "",
                    verify_cmd: "",
                    verify_status: "unverified",
                    verify_passed: false,
                    verify_exit_code: -1,
                    checked_at_ms: 0
                )
                if not turn_mutated {
                    accepted_mutations += 1
                    if first_mutation_turn == 0 {
                        first_mutation_turn = turns_done
                    }
                    turn_mutated = true
                }
            }
        }

        if turn_mutated {
            turns_since_mutation = 0
            consecutive_readonly_turns = 0
        } else {
            turns_since_mutation += 1
            let mut all_ro_expl = resp.tool_calls.len() > 0
            for tc_ro in resp.tool_calls {
                if not is_readonly_exploration_tool(tc_ro.name) {
                    all_ro_expl = false
                }
            }
            if all_ro_expl and accepted_mutations == 0 {
                consecutive_readonly_turns += 1
            } else {
                consecutive_readonly_turns = 0
            }
        }

        if accepted_mutations > 0 or turn_test_passes > best_test_pass_count {
            let (cur_h, cur_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
            let rev_check_ok = evidence_matches_rev(cur_rev_evidence, cur_h, cur_t)
            let safe_prev_t = max(best_test_pass_count, -1)
            let safe_new_t = max(turn_test_passes, -1)
            let safe_prev_m = max(best_mutations, 0)
            let safe_new_m = max(accepted_mutations, 0)
            if safe_new_m > 0 and is_better_checkpoint(safe_prev_t, best_check_ok, safe_prev_m, safe_new_t, rev_check_ok, safe_new_m) {
                match create_best_checkpoint_snapshot_checked(
                    workdir,
                    task_id,
                    turns_done,
                    safe_new_m,
                    safe_new_t,
                    rev_check_ok,
                    base_sha != ""
                ) {
                    Ok(new_sha) {
                        if new_sha != "" {
                            best_turn = turns_done
                            best_mutations = safe_new_m
                            best_test_pass_count = safe_new_t
                            best_check_ok = rev_check_ok
                            if not str_list_contains(runtime_files, ".mage/best_checkpoint.json") { runtime_files.push(".mage/best_checkpoint.json") }
                            best_checkpoint_sha = new_sha
                        }
                    }
                    Err(_) {}
                }
            }
        }
        watchdog_update_worker(wd, worker_id, task_id, "tools", turns_done, accepted_mutations, total_cost_micro, now_ms())

        if use_openai {
            for om in openai_tool_msgs {
                messages.push(om)
            }
        } else if tool_result_blocks.len() > 0 {
            messages.push(make_user_tool_results_message(tool_result_blocks))
        }

        if not doom_escalated and not did_submit and accepted_mutations == 0 and owned_files.len() > 0 and consecutive_readonly_turns == 6 and not readonly_nudge_sent {
            readonly_nudge_sent = true
            messages.push(make_user_text_message("You have spent 6 turns reading without editing owned files; write/edit now and verify with tests"))
        }

        if doom_escalated {
            status = "doom_loop_escalated"
            break
        }
        if did_submit {
            status = "submitted"
            break
        }
    }

    run_on_done_hooks_before_deadline(plug_reg, workdir, status, submission, hard_deadline_ms)
    if deadline_expired(hard_deadline_ms) { status = "hard_timeout" }
    let _job_clean_n = job_cleanup_all(mut job_reg)
    let worker_wall = max(now_ms() - worker_t0, 1)
    trace_record_worker_wall(trace_handle, worker_wall)
    let mut persist_errors: [str] = []
    for fa in failed_attempts {
        if fa.starts_with("wal_append_failed:") {
            persist_errors.push(fa)
        }
    }
    let tf_rc = trace_flush(trace_handle)
    if tf_rc < 0 {
        persist_errors.push(f"trace_flush_failed: rc={tf_rc}")
    }

    let snap = coord_snapshot(coord)
    let spent_cents_report = if use_micro_usd { (total_cost_micro + 9999) / 10000 } else { total_cost_units }
    let remaining_cents_report = if use_micro_usd { snap.remaining_units / 10000 } else { snap.remaining_units }
    let reserved_cents_report = if use_micro_usd { snap.reserved_units / 10000 } else { snap.reserved_units }

    let (cur_gate_h, cur_gate_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
    if status == "submitted" {
        if cur_gate_h == "" or cur_gate_h == "rev_error" or (cur_gate_h, cur_gate_t) != submitted_revision {
            status = "submission_revision_changed"
        } else {
            save_tool_rejections(state_dir, [])?
        }
    }
    let gate_verified = evidence_matches_rev(cur_rev_evidence, cur_gate_h, cur_gate_t)
    let gate_ok = best_check_ok or gate_verified or best_test_pass_count >= 0
    let next_action = if (status == "submitted" or status == "completed") and gate_ok { "done" } else { "inspect_checkpoint_and_resume" }
    match save_checkpoint(checkpoint_path, HandoffCheckpoint(
        task: task,
        workdir: workdir,
        turns_used: turns_done,
        spent_cents: spent_cents_report,
        completed: completed_steps,
        failed_attempts: failed_attempts,
        next_action: next_action
    )) {
        Ok(_) => runtime_files.push(".mage/checkpoint.json")
        Err(ce) => persist_errors.push(f"checkpoint_save_failed: {ce}")
    }
    if persist_errors.len() > 0 {
        return Err(f"persistence_failed: {str_join(persist_errors, "; ")}")
    }
    let hit_pct = if use_openai {
        compute_openai_cache_hit_pct(clamp(total_input, 0, 100000000), clamp(total_cache_read, 0, 100000000))
    } else {
        compute_anthropic_cache_hit_pct(clamp(total_input, 0, 100000000), clamp(total_cache_read, 0, 100000000), clamp(total_cache_write, 0, 100000000))
    }
    let avg_ttft = if ok_turns > 0 { sum_ttft_ms / ok_turns } else { 0 }
    let avg_tps = if ok_turns > 0 { sum_decode_tps / ok_turns } else { 0 }

    return Ok(RunResult(
        status: status,
        hard_deadline_ms: hard_deadline_ms,
        turns: turns_done,
        cost_cents: spent_cents_report,
        cost_micro_usd: total_cost_micro,
        overrun_micro_usd: total_overrun_micro,
        forfeited_micro_usd: total_forfeited_micro,
        remaining_cents: remaining_cents_report,
        reserved_cents: reserved_cents_report,
        input_tokens: total_input,
        output_tokens: total_output,
        cache_read_tokens: total_cache_read,
        cache_write_tokens: total_cache_write,
        cache_hit_pct: hit_pct,
        avg_ttft_ms: avg_ttft,
        avg_decode_tps: avg_tps,
        provider_name: last_provider,
        wal_path: wal_path,
        checkpoint_path: checkpoint_path,
        submission: submission,
        last_artifact_preview: last_artifact_preview,
        first_mutation_turn: first_mutation_turn,
        accepted_mutations: accepted_mutations,
        best_turn: best_turn,
        best_test_pass_count: best_test_pass_count,
        best_checkpoint_sha: best_checkpoint_sha,
        pricing_known: all_pricing_known,
        unknown_cost_turns: unknown_cost_turns,
        delegated_tasks_total: 0,
        delegated_tasks_merged: 0,
        delegated_turns: 0,
        delegated_cost_micro_usd: 0,
        direct_mutations: accepted_mutations,
        post_delegate_head: "",
        post_delegate_tree: "",
        submitted_head: submitted_revision.0,
        submitted_tree: submitted_revision.1,
        runtime_files: runtime_files,
        preserved_notes: []
    ))
}

fn run_agent_worker_ex(
    task_id: str,
    worker_id: str,
    api_url: str,
    api_key: str,
    model: str,
    workdir: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool,
    is_team_mode: bool,
    task: str,
    max_turns: i64,
    max_output_tokens: i64,
    use_micro_usd: bool,
    coord: Mutex<Coordinator>,
    trace_handle: TraceHandle
) -> Result<RunResult, str> needs { fs, net, exec, env, clock, async } {
    let empty_ign: [str] = []
    let wd = watchdog_new(now_ms(), 1, empty_ign, 90000, 180000)
    return run_agent_worker_wd(
        task_id,
        worker_id,
        api_url,
        api_key,
        model,
        workdir,
        base_sha,
        owned_files,
        allow_noop,
        is_team_mode,
        task,
        max_turns,
        max_output_tokens,
        30000,
        use_micro_usd,
        coord,
        wd,
        trace_handle
    )
}

fn run_agent_worker(
    worker_id: str,
    api_url: str,
    api_key: str,
    model: str,
    workdir: str,
    task: str,
    max_turns: i64,
    use_micro_usd: bool,
    coord: Mutex<Coordinator>,
    trace_handle: TraceHandle
) -> Result<RunResult, str> needs { fs, net, exec, env, clock, async } {
    let no_owned: [str] = []
    return run_agent_worker_ex(
        "single",
        worker_id,
        api_url,
        api_key,
        model,
        workdir,
        "",
        no_owned,
        true,
        false,
        task,
        max_turns,
        16384,
        use_micro_usd,
        coord,
        trace_handle
    )
}

fn run_agent_loop_with_trace(
    api_url: str,
    api_key: str,
    model: str,
    workdir: str,
    task: str,
    budget_cents: i64,
    max_turns: i64,
    trace_path: str
) -> Result<RunResult, str> needs { fs, net, exec, env, clock, async } {
    let t0 = now_ms()
    let coord = coordinator_new(budget_cents, coord_turn_limit_for_max_turns(max_turns, 2), 1, 1, 1)?
    let trace_handle = trace_new(trace_path, t0)?
    let r = run_agent_worker("worker-1", api_url, api_key, model, workdir, task, max_turns, false, coord, trace_handle)?
    let _ = trace_emit_summary_outcome(trace_handle, 1, if r.status == "completed" or r.status == "submitted" { "ok" } else { "failed" })
    return Ok(r)
}

fn run_agent_loop(
    api_url: str,
    api_key: str,
    model: str,
    workdir: str,
    task: str,
    budget_cents: i64,
    max_turns: i64
) -> Result<RunResult, str> needs { fs, net, exec, env, clock, async } {
    return run_agent_loop_with_trace(api_url, api_key, model, workdir, task, budget_cents, max_turns, "")
}

priv fn sanitize_id(raw: str) -> str {
    return effective_task_id(raw)
}

priv fn configure_repo_magic_merge(repo_dir: str, deadline_ms: i64) -> Result<(str, str), str> needs { fs, exec, env, clock } {
    let (rc1, br_out, br_err) = git_before_deadline(repo_dir, ["rev-parse", "--abbrev-ref", "HEAD"], 10000, deadline_ms)?
    if rc1 != 0 {
        return Err(f"git rev-parse branch failed: {br_err}")
    }
    let base_branch = br_out.trim()
    let (rc2, sha_out, sha_err) = git_before_deadline(repo_dir, ["rev-parse", "HEAD"], 10000, deadline_ms)?
    if rc2 != 0 {
        return Err(f"git rev-parse HEAD failed: {sha_err}")
    }
    let base_sha = sha_out.trim()

    let magic_bin = resolve_magic_bin()
    let (rc_n, _, err_n) = git_before_deadline(repo_dir, ["config", "merge.magic.name", "Magic AST-aware 3-way merge driver"], 10000, deadline_ms)?
    if rc_n != 0 {
        return Err(f"git config merge.magic.name failed: {err_n}")
    }
    let (rc_d, _, err_d) = git_before_deadline(repo_dir, ["config", "merge.magic.driver", f"{magic_bin} merge-driver %O %A %B"], 10000, deadline_ms)?
    if rc_d != 0 {
        return Err(f"git config merge.magic.driver failed: {err_d}")
    }

    let (rc_u, u_out, _) = git_before_deadline(repo_dir, ["config", "user.name"], 5000, deadline_ms)?
    if rc_u != 0 or u_out.trim() == "" {
        let _ = git_before_deadline(repo_dir, ["config", "user.name", "mage-worker"], 5000, deadline_ms)
    }
    let (rc_e, e_out, _) = git_before_deadline(repo_dir, ["config", "user.email"], 5000, deadline_ms)?
    if rc_e != 0 or e_out.trim() == "" {
        let _ = git_before_deadline(repo_dir, ["config", "user.email", "mage@local"], 5000, deadline_ms)
    }

    let (rc_gd, gd_out, _) = git_before_deadline(repo_dir, ["rev-parse", "--git-common-dir"], 5000, deadline_ms)?
    if rc_gd == 0 {
        let gd_raw = gd_out.trim()
        let git_dir = if gd_raw.starts_with("/") { gd_raw } else { f"{repo_dir}/{gd_raw}" }
        let info_dir = f"{git_dir}/info"
        fs_mkdir_all(info_dir)?
        let attrs_path = f"{info_dir}/attributes"
        let existing = match fs_read_text(attrs_path) {
            Ok(s) => s
            Err(_) => ""
        }
        if not existing.contains("*.mg merge=magic") {
            let prefix = if existing != "" and not existing.ends_with("\n") { "\n" } else { "" }
            let _ = fs_append_text(attrs_path, f"{prefix}*.mg merge=magic\n")?
        }
    }

    return Ok((base_branch, base_sha))
}

priv fn remove_empty_worktree_root(path: str, deadline_ms: i64) needs { exec, clock } {
    let _ = worker_cleanup_command("/tmp", "rmdir", ["--", path], deadline_ms)
}

fn finish_worktree_root(path: str, preserved_count: i64, deadline_ms: i64) -> str needs { fs, exec, clock } {
    if preserved_count > 0 {
        return path
    }
    remove_empty_worktree_root(path, deadline_ms)
    return match fs_exists(path) {
        Ok(exists) => if exists { path } else { "" }
        _ => path
    }
}

priv fn remove_dir_recursive(path: str) needs { exec } {
    let env_map: Map<str, str> = {}
    let _ = exec_run_ex("rm", ["-rf", path], "/tmp", env_map, "", 15000)
}

priv fn write_preserved_error_summary(
    wt_path: str,
    task_id: str,
    worker_id: str,
    branch: str,
    status: str,
    failure_phase: str,
    error_msg: str
) needs { fs } {
    let meta_dir = f"{wt_path}/.mage"
    let _ = fs_mkdir_all(meta_dir)
    let summary = PreservedErrorSummary(
        task_id: task_id,
        worker_id: worker_id,
        branch: branch,
        worktree_path: wt_path,
        status: status,
        failure_phase: failure_phase,
        error_msg: error_msg,
        wal_path: f"{meta_dir}/trajectory.jsonl"
    )
    let _ = fs_write_text(f"{meta_dir}/error_summary.json", json_encode(summary) + "\n")
}

struct QueuedTeamTask {
    id: str
    role: str
    model: str
    prompt: str
    owned_files: [str]
    allow_noop: bool
}

struct WorkerJob {
    task: QueuedTeamTask
    resume_worktree: str
    extra_turns: i64
    contract_summary: str
    allow_contract_edit: bool
    read_roots: [str]
}

fn build_worker_task_prompt(task: QueuedTeamTask, verify_cmd: str) -> str {
    let sb = StrBuf.new(task.prompt.len() + 384)
    sb.push(task.prompt)
    if task.owned_files.len() > 0 {
        sb.push("\n\nOwned files for this task: ")
        sb.push(str_join(task.owned_files, ", "))
    }
    sb.push("\nStart implementing your owned files by turn 3-4 instead of writing scratch probes in /tmp. Every edit/write on a .mg file automatically runs magic check --json in ~10ms and returns exact compiler errors inline.")
    sb.push("\nWhen finished and verified, call `submit` with a concise summary.")
    return worker_prompt_with_verifier(sb.to_str(), verify_cmd)
}

priv fn worker_prompt_with_verifier(prompt: str, verify_cmd: str) -> str {
    if verify_cmd.trim() == "" { return prompt }
    let instruction = f"Run this verification command before submitting:\n{verify_cmd}"
    if prompt.contains(instruction) { return prompt }
    return f"{prompt}\n\n{instruction}"
}

fn build_repair_cluster_prompt(cluster: OracleCluster, wave: i64, verify_cmd: str) -> str {
    let sb = StrBuf.new(cluster.summary.len() + cluster.diff_excerpt.len() + 512)
    sb.push(f"Wave {wave} oracle repair task for failure cluster `{cluster.id}`.\n\n")
    sb.push("Visible failure summary:\n")
    sb.push(cluster.summary)
    if cluster.diff_excerpt.trim() != "" {
        sb.push("\n\nVisible failure diff excerpt:\n")
        sb.push(cluster.diff_excerpt)
    }
    if cluster.files.len() > 0 {
        sb.push("\n\nImplicated owned files: ")
        sb.push(str_join(cluster.files, ", "))
    }
    if not cluster.allow_contract_edit {
        sb.push("\nDo NOT modify shared contract files (such as src/types.mg, contract.mg, or magic.toml). Fix only the implementation within your owned files.")
    } else {
        sb.push("\nYou are the sole wave integration owner permitted to adjust shared contract files if strictly necessary.")
    }
    if verify_cmd.trim() != "" {
        sb.push("\nVerification command: ")
        sb.push(verify_cmd.trim())
    }
    sb.push("\nFix the root cause cleanly without weakening tests or swallowing errors. Verify with inline magic check / tests and call `submit` with a concise summary.")
    return sb.to_str()
}

priv fn parse_csv_list(raw: str) -> [str] {
    let mut out: [str] = []
    if raw.trim() == "" {
        return out
    }
    for part in raw.split(",") {
        let tr = part.trim()
        if tr != "" and not str_list_contains(out, tr) {
            out.push(tr)
        }
    }
    return out
}

priv fn merge_str_lists(a: [str], b: [str]) -> [str] {
    let mut out: [str] = []
    for x in a {
        let tr = x.trim()
        if tr != "" and not str_list_contains(out, tr) {
            out.push(tr)
        }
    }
    for x in b {
        let tr = x.trim()
        if tr != "" and not str_list_contains(out, tr) {
            out.push(tr)
        }
    }
    return out
}

priv fn path_basename(p: str) -> str {
    let clean = p.trim()
    let mut end = clean.len()
    while end > 1 and clean.byte_at(end - 1) == 47 {
        end -= 1
    }
    let trimmed = clean[..end]
    let mut last_slash: i64 = -1
    let mut i: i64 = 0
    while i < trimmed.len() {
        if trimmed.byte_at(i) == 47 {
            last_slash = i
        }
        i += 1
    }
    if last_slash < 0 {
        return trimmed
    }
    return trimmed[last_slash + 1..]
}

priv fn stage_worker_paths(wt_path: str, dirty_paths: [str]) -> Result<(i64, str, str), str> needs { fs, exec } {
    let mut add_args: [str] = ["--literal-pathspecs", "add", "-A", "--"]
    for path in dirty_paths {
        if fs_exists(f"{wt_path}/{path}")? {
            add_args.push(path)
        } else {
            let (rc, listed, err) = git_exec(wt_path, ["--literal-pathspecs", "ls-files", "--", path], 10000)?
            if rc != 0 {
                return Err(f"git ls-files failed (rc={rc}): {err.trim()}")
            }
            if listed != "" {
                add_args.push(path)
            }
        }
    }
    if add_args.len() == 4 {
        return Ok((0, "", ""))
    }
    return git_exec(wt_path, add_args, 15000)
}

priv fn commit_worker_changes(
    wt_path: str,
    base_sha: str,
    task_id: str,
    worker_id: str,
    owned_files: [str],
    allow_noop: bool,
    commit_msg: str,
    trace_handle: TraceHandle
) -> (bool, str, str) needs { fs, exec, clock } {
    let cm_t0 = now_ms()
    let mut ready = false
    let mut fail_phase = ""
    let mut err_msg = ""
    let mut cm_detail = ""
    match verify_worktree_changes_strict(wt_path, base_sha, owned_files, allow_noop, false) {
        Err(verr) {
            err_msg = verr
            fail_phase = "commit_validation"
            cm_detail = verr
        }
        Ok(pair) {
            let (dirty_paths, total_changed) = pair
            let mut stage_ok = true
            if dirty_paths.len() > 0 {
                match stage_worker_paths(wt_path, dirty_paths) {
                    Err(e) {
                        stage_ok = false
                        err_msg = f"git add error: {e}"
                        fail_phase = "git_add"
                        cm_detail = err_msg
                    }
                    Ok(add_tup) {
                        let (add_rc, _, add_err) = add_tup
                        if add_rc != 0 {
                            stage_ok = false
                            err_msg = f"git add failed (rc={add_rc}): {add_err.trim()}"
                            fail_phase = "git_add"
                            cm_detail = err_msg
                        }
                    }
                }
                if stage_ok {
                    match git_exec(wt_path, ["diff", "--cached", "--name-only"], 10000) {
                        Err(e) {
                            stage_ok = false
                            err_msg = f"git diff --cached error: {e}"
                            fail_phase = "git_commit"
                            cm_detail = err_msg
                        }
                        Ok(dc_tup) {
                            let (dc_rc, dc_out, dc_err) = dc_tup
                            if dc_rc != 0 {
                                stage_ok = false
                                err_msg = f"git diff --cached failed: {dc_err.trim()}"
                                fail_phase = "git_commit"
                                cm_detail = err_msg
                            } else if dc_out.trim() != "" {
                                match git_exec(wt_path, ["commit", "-m", commit_msg], 15000) {
                                    Err(e) {
                                        stage_ok = false
                                        err_msg = f"git commit error: {e}"
                                        fail_phase = "git_commit"
                                        cm_detail = err_msg
                                    }
                                    Ok(c_tup) {
                                        let (c_rc, _, c_err) = c_tup
                                        if c_rc != 0 {
                                            stage_ok = false
                                            err_msg = f"git commit failed (rc={c_rc}): {c_err.trim()}"
                                            fail_phase = "git_commit"
                                            cm_detail = err_msg
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            if stage_ok {
                if total_changed == 0 and allow_noop {
                    ready = true
                    cm_detail = "noop_allowed"
                } else {
                    match git_exec(wt_path, ["rev-list", "--count", f"{base_sha}..HEAD"], 10000) {
                        Err(e) {
                            err_msg = f"git rev-list error: {e}"
                            fail_phase = "git_commit"
                            cm_detail = err_msg
                        }
                        Ok(rl_tup) {
                            let (rl_rc, rl_out, rl_err) = rl_tup
                            let ahead = match rl_out.trim().parse_i64() {
                                Some(n) => n
                                None => 0
                            }
                            if rl_rc != 0 {
                                err_msg = f"git rev-list failed: {rl_err.trim()}"
                                fail_phase = "git_commit"
                                cm_detail = err_msg
                            } else if ahead <= 0 {
                                err_msg = "empty_commit: branch has no commits ahead of base"
                                fail_phase = "commit_validation"
                                cm_detail = err_msg
                            } else {
                                ready = true
                                cm_detail = f"commits_ahead={ahead}"
                            }
                        }
                    }
                }
            }
        }
    }
    let cm_t1 = now_ms()
    trace_emit_worktree_op(
        trace_handle,
        task_id,
        worker_id,
        "commit",
        cm_t0,
        cm_t1,
        max(cm_t1 - cm_t0, 0),
        ready,
        cm_detail
    )
    return (ready, fail_phase, err_msg)
}

priv fn commit_submitted_worker(
    rr: RunResult, wt_path: str, base_sha: str, task_id: str, worker_id: str,
    owned_files: [str], allow_noop: bool, message: str, trace_handle: TraceHandle, deadline: i64
) -> (bool, str, str, str) needs { fs, exec, clock } {
    let actual = capture_worktree_rev_before_deadline(wt_path, true, deadline)
    if actual.0 == "rev_error" or actual != (rr.submitted_head, rr.submitted_tree) {
        return (false, "submission_revision_changed", "worker checkout changed after submission", "")
    }
    let (ok, phase, detail) = commit_worker_changes(wt_path, base_sha, task_id, worker_id, owned_files, allow_noop, message, trace_handle)
    if not ok { return (false, phase, detail, "") }
    match worker_cleanup_command(wt_path, "git", ["rev-parse", "HEAD"], deadline) {
        Ok(sha) => return (true, phase, detail, sha.trim())
        Err(e) => return (false, "commit_validation", e, "")
    }
}

fn validate_salvage_candidate_commit(
    wt_path: str,
    base_sha: str,
    candidate_sha: str
) -> Result<i64, str> needs { exec } {
    let cs = candidate_sha.trim()
    if cs == "" {
        return Err("empty_checkpoint_sha")
    }
    let cat = match git_exec(wt_path, ["cat-file", "-t", cs], 5000) {
        Ok(t) => t
        Err(e) => return Err(f"candidate lookup error: {e}")
    }
    if cat.0 != 0 {
        return Err(f"candidate checkpoint {cs} is not available in this repository: {cat.2.trim()}")
    }
    if cat.1.trim() != "commit" {
        return Err(f"candidate checkpoint {cs} is not a commit object")
    }
    let mut base = base_sha.trim()
    if base == "" {
        let hd = match git_exec(wt_path, ["rev-parse", "HEAD"], 5000) {
            Ok(t) => t
            Err(e) => return Err(f"candidate base resolve error: {e}")
        }
        if hd.0 != 0 {
            return Err(f"candidate base resolve failed (rc={hd.0}): {hd.2.trim()}")
        }
        base = hd.1.trim()
    }
    if base == "" {
        return Err("candidate base is undetermined")
    }
    if base == cs {
        return Err("candidate checkpoint is the unmodified baseline (identical to base HEAD)")
    }
    let df = match git_exec(wt_path, ["diff", "--name-only", base, cs], 10000) {
        Ok(t) => t
        Err(e) => return Err(f"candidate diff error: {e}")
    }
    if df.0 != 0 {
        return Err(f"candidate diff against base failed (rc={df.0}): {df.2.trim()}")
    }
    let mut changed: i64 = 0
    for ln in df.1.lines() {
        let p = ln.trim()
        if p == "" or p == ".mage" or p.starts_with(".mage/") {
            continue
        }
        changed += 1
    }
    if changed <= 0 {
        return Err("baseline_exclusion: candidate checkpoint has no diff against base HEAD")
    }
    return Ok(changed)
}

fn salvage_best_checkpoint_in_worktree(
    wt_path: str,
    base_sha: str,
    best_checkpoint_sha: str,
    task_id: str,
    worker_id: str,
    owned_files: [str],
    allow_noop: bool,
    trace_handle: TraceHandle
) -> (bool, str, str) needs { fs, exec, clock } {
    let sv_t0 = now_ms()
    let clean_sha = best_checkpoint_sha.trim()
    if clean_sha == "" {
        let sv_t1 = now_ms()
        trace_emit_worktree_op(trace_handle, task_id, worker_id, "salvage_checkpoint", sv_t0, sv_t1, max(sv_t1 - sv_t0, 0), false, "empty_checkpoint_sha")
        return (false, "salvage_checkpoint", "empty best_checkpoint_sha")
    }
    match validate_salvage_candidate_commit(wt_path, base_sha, clean_sha) {
        Ok(_) => {}
        Err(ve) => {
            let sv_t1 = now_ms()
            let msg = f"salvage refused before any reset/clean: {ve}"
            trace_emit_worktree_op(trace_handle, task_id, worker_id, "salvage_checkpoint", sv_t0, sv_t1, max(sv_t1 - sv_t0, 0), false, msg)
            return (false, "salvage_checkpoint", msg)
        }
    }
    match git_exec(wt_path, ["reset", "--hard", clean_sha], 15000) {
        Err(e) {
            let sv_t1 = now_ms()
            let msg = f"git reset --hard {clean_sha} error: {e}"
            trace_emit_worktree_op(trace_handle, task_id, worker_id, "salvage_checkpoint", sv_t0, sv_t1, max(sv_t1 - sv_t0, 0), false, msg)
            return (false, "salvage_checkpoint", msg)
        }
        Ok(rt) {
            let (rc, _, rerr) = rt
            if rc != 0 {
                let sv_t1 = now_ms()
                let msg = f"git reset --hard {clean_sha} failed (rc={rc}): {rerr.trim()}"
                trace_emit_worktree_op(trace_handle, task_id, worker_id, "salvage_checkpoint", sv_t0, sv_t1, max(sv_t1 - sv_t0, 0), false, msg)
                return (false, "salvage_checkpoint", msg)
            }
        }
    }
    match git_exec(wt_path, ["clean", "-fd", "-e", ".mage"], 15000) {
        Err(e) {
            let sv_t1 = now_ms()
            let msg = f"git clean error: {e}"
            trace_emit_worktree_op(trace_handle, task_id, worker_id, "salvage_checkpoint", sv_t0, sv_t1, max(sv_t1 - sv_t0, 0), false, msg)
            return (false, "salvage_checkpoint", msg)
        }
        Ok(ct) {
            let (crc, _, cerr) = ct
            if crc != 0 {
                let sv_t1 = now_ms()
                let msg = f"git clean failed (rc={crc}): {cerr.trim()}"
                trace_emit_worktree_op(trace_handle, task_id, worker_id, "salvage_checkpoint", sv_t0, sv_t1, max(sv_t1 - sv_t0, 0), false, msg)
                return (false, "salvage_checkpoint", msg)
            }
        }
    }
    let sv_t1 = now_ms()
    trace_emit_worktree_op(trace_handle, task_id, worker_id, "salvage_checkpoint", sv_t0, sv_t1, max(sv_t1 - sv_t0, 0), true, clean_sha)
    return commit_worker_changes(
        wt_path,
        base_sha,
        task_id,
        worker_id,
        owned_files,
        allow_noop,
        f"mage: {task_id} (salvaged)",
        trace_handle
    )
}

priv fn run_oracle_cmd(repo_dir: str, oracle_cmd: str, coord: Mutex<Coordinator>, hard_deadline_ms: i64) -> Result<(OracleReport, i64), str> needs { exec, clock, async } {
    if deadline_expired(hard_deadline_ms) {
        return Err("hard_timeout")
    }
    let _ = acquire_build_before_deadline(coord, hard_deadline_ms)?
    if deadline_expired(hard_deadline_ms) {
        coord_release_build(coord)
        return Err("hard_timeout")
    }
    let t0 = now_ms()
    let env_map: Map<str, str> = {}
    let res = exec_run_ex("/bin/sh", ["-c", oracle_cmd], repo_dir, env_map, "", deadline_timeout(120000, hard_deadline_ms))
    let dur = max(now_ms() - t0, 1)
    coord_release_build(coord)
    if deadline_expired(hard_deadline_ms) {
        return Err("hard_timeout")
    }
    match res {
        Err(e) => return Err(f"oracle_exec_error: {e}")
        Ok(tup) {
            let (rc, stdout, stderr) = tup
            match validate_oracle_exec_and_parse(rc, stdout, stderr) {
                Ok(rep) => return Ok((rep, dur))
                Err(pe) => return Err(pe)
            }
        }
    }
}

struct IntegrationSetupFailure {
    detail: str
    recovery_note: str
    preserved_worktree: str
}

priv fn create_integration_worktree_before_deadline(repo_dir: str, base_branch: str, task_id: str, deadline_ms: i64) -> Result<IntegrationWorktree, IntegrationSetupFailure> needs { exec, rand, clock } {
    let (rc, out, err) = match git_before_deadline(repo_dir, ["rev-parse", "--verify", f"refs/heads/{base_branch}"], 10000, deadline_ms) {
        Ok(result) => result
        Err(e) => return Err(IntegrationSetupFailure(detail: e, recovery_note: "", preserved_worktree: ""))
    }
    let base_sha = out.trim()
    if rc != 0 or base_sha == "" {
        return Err(IntegrationSetupFailure(detail: f"refinery: cannot resolve base branch {base_branch}: {err.trim()}", recovery_note: "", preserved_worktree: ""))
    }
    let tag = rand_u64()
    let iw = IntegrationWorktree(
        repo_dir: repo_dir,
        worktree_path: f"/tmp/mage_refinery_{task_id}_{tag}",
        temp_branch: f"mage/integrate/{task_id}_{tag}",
        base_branch: base_branch,
        base_sha: base_sha
    )
    let failure = match rf_add_worktree(repo_dir, iw.worktree_path, iw.temp_branch, base_sha, deadline_ms) {
        Ok(_) => return Ok(iw)
        Err(e) => e
    }
    return Err(IntegrationSetupFailure(
        detail: failure.detail,
        recovery_note: rf_setup_note(failure, true),
        preserved_worktree: failure.worktree
    ))
}

priv fn promotion_marker_path(iw: IntegrationWorktree) -> Result<str, str> needs { fs } {
    let pointer = fs_read_text(f"{iw.worktree_path}/.git")?.trim()
    if not pointer.starts_with("gitdir: ") { return Err("invalid worktree git directory") }
    let gitdir = pointer[8..]
    let common = fs_read_text(f"{gitdir}/commondir")?.trim()
    if common == "" { return Err("invalid common git directory") }
    if common == "../.." or common == "../../" {
        let mut split: i64 = -1
        let mut pos: i64 = 0
        let prefix = "/worktrees/"
        while pos + prefix.len() <= gitdir.len() {
            if gitdir[pos..pos + prefix.len()] == prefix { split = pos }
            pos += 1
        }
        if split > 0 { return Ok(f"{gitdir[..split]}/mage-promotion-uncertain") }
    }
    let dir = if common.starts_with("/") { common } else { f"{gitdir}/{common}" }
    return Ok(f"{dir}/mage-promotion-uncertain")
}

struct PromotionRecovery {
    ref_advanced: str
    checkout_verified: bool
    marker_state: str
    marker_clear_failed: bool
}

priv fn promotion_recovery_note(recovery: PromotionRecovery) -> str {
    let marker_warning = if recovery.marker_clear_failed { " [promotion_uncertain=true]" } else { "" }
    return f"[ref_advanced={recovery.ref_advanced} checkout_verified={recovery.checkout_verified}] [uncertain_marker={recovery.marker_state}]{marker_warning}"
}

struct PromotionFailure {
    detail: str
    recovery: Option<PromotionRecovery>
    timeout_phase: str
    completed: bool
    retain: bool
}

priv fn promote_before_deadline(iw: IntegrationWorktree, policy: RefineryTargetPolicy, deadline_ms: i64) -> Result<void, PromotionFailure> needs { fs, exec, clock, rand } {
    if deadline_expired(deadline_ms) {
        return Err(PromotionFailure(detail: "hard_timeout before promotion", timeout_phase: "hard_timeout before promotion", completed: false, retain: false, recovery: None))
    }
    let mut e = ""
    let mut timed_out = false
    let mut ref_state = "unknown"
    let mut checkout_verified = false
    let mut marker_clear_failed = false
    let sha = policy.commit
    match rf_promote_verified(policy, deadline_ms) {
        Ok(status) {
            match status {
                None => return Ok()
                Some(issue) {
                    e = issue.detail
                    timed_out = issue.timed_out
                    ref_state = issue.state
                    checkout_verified = issue.checkout_verified
                    marker_clear_failed = issue.marker_clear_failed
                }
            }
        }
        Err(detail) {
            e = detail
            timed_out = detail == "hard_timeout before promotion" or deadline_expired(deadline_ms)
        }
    }
    let uncertain = marker_clear_failed or e.starts_with("promotion_uncertain:")
    if not (timed_out or uncertain) {
        return Err(PromotionFailure(detail: e, timeout_phase: "", completed: false, retain: false, recovery: None))
    }
    let marker = promotion_marker_path(iw)
    let mut marker_state = "unknown"
    let mut observed = if ref_state == "advanced" { "true" } else if ref_state == "unchanged" { "false" } else { "unknown" }
    if marker.is_ok() {
        let path = marker.unwrap_or("")
        let present = fs_exists(path)
        marker_state = if present.is_err() { f"unknown marker={path}" } else if present.unwrap_or(false) { f"present marker={path}" } else { "absent" }
        if observed == "unknown" {
            let suffix = "/mage-promotion-uncertain"
            let common = path[..path.len() - suffix.len()]
            let actual = fs_read_text(f"{common}/refs/heads/{iw.base_branch}").unwrap_or("").trim()
            observed = if actual == sha { "true" } else if actual == iw.base_sha { "false" } else { "unknown" }
        }
    }
    let phase = if not timed_out { "" } else if observed == "true" { "hard_timeout after promotion" } else if observed == "false" { "hard_timeout before promotion" } else { "hard_timeout during promotion" }
    let detail = if not e.contains("[ref_advanced=") {
        f"{e} [ref_advanced={observed} checkout_verified={checkout_verified}]"
    } else if observed != "unknown" and e.contains("[ref_advanced=unknown ") {
        e.replace("[ref_advanced=unknown ", f"[ref_advanced={observed} ").replace("hard_timeout during promotion (base branch state unverified)", phase)
    } else { e }
    let note = f"{detail} [uncertain_marker={marker_state}]"
    let formatted = if phase != "" and not note.starts_with(phase) { append_report_note(phase, note) } else { note }
    let completed = checkout_verified and observed == "true" and marker_state == "absent" and not marker_clear_failed
    let retain = uncertain or marker_state != "absent" or (timed_out and observed == "true")
    let recovery = PromotionRecovery(ref_advanced: observed, checkout_verified: checkout_verified, marker_state: marker_state, marker_clear_failed: marker_clear_failed)
    return Err(PromotionFailure(detail: formatted, timeout_phase: phase, completed: completed, retain: retain, recovery: Some(recovery)))
}

priv fn integrate_before_deadline(iw: IntegrationWorktree, branch: str, verify_cmd: str, owned_files: [str], deadline_ms: i64) -> Result<(str, str, i64, str, bool, Option<PromotionRecovery>), str> needs { fs, exec, clock, rand } {
    let wp = iw.worktree_path
    let (m_rc, m_out, m_err) = git_before_deadline(wp, ["-c", "user.name=mage", "-c", "user.email=mage@local", "merge", "--no-ff", "--no-edit", branch], 30000, deadline_ms)?
    if m_rc != 0 {
        let (c_rc, c_out, _) = git_before_deadline(wp, ["diff", "--name-only", "--diff-filter=U"], 10000, deadline_ms)?
        let conflicts = if c_rc == 0 { max(1, c_out.trim().lines().len()) } else { 1 }
        let (a_rc, _, a_err) = git_before_deadline(wp, ["merge", "--abort"], 15000, deadline_ms)?
        let detail = if a_rc != 0 { f"; merge abort failed: {a_err.trim()}" } else { "" }
        return Ok(("merge_conflict", f"merge_conflict: {m_out.trim()} {m_err.trim()}{detail}", conflicts, "", false, None))
    }
    let (h_rc, h_out, h_err) = git_before_deadline(wp, ["rev-parse", "HEAD"], 10000, deadline_ms)?
    let (t_rc, t_out, t_err) = git_before_deadline(wp, ["rev-parse", "HEAD^{tree}"], 10000, deadline_ms)?
    if h_rc != 0 or t_rc != 0 { return Ok(("rev_parse", f"{h_err.trim()} {t_err.trim()}", 0, "", false, None)) }
    let sha = h_out.trim()
    let tree = t_out.trim()
    let policy = rf_prepare_verification(iw, sha, tree, deadline_ms)?
    if verify_cmd.trim() != "" {
        let verified = exec_verifier_deadline(wp, verify_cmd, 60000, deadline_ms)
        match verified {
            Ok(v) {
                if v.0 != 0 {
                    let detail = if v.2.trim() != "" { v.2.trim() } else { v.1.trim() }
                    let clipped = if detail.len() > 2000 { detail[..2000] } else { detail }
                    return Ok(("verify_failed", f"verify_failed (rc={v.0}): {clipped}", 0, "", false, None))
                }
            }
            Err(e) {
                if e == "hard_timeout" { return Err("hard_timeout before promotion") }
                return Ok(("verify_failed", f"verify_failed: {e}", 0, "", false, None))
            }
        }
    }
    match check_integration_worktree_clean_deadline(wp, deadline_ms) {
        Ok(_) {}
        Err(e) => return Ok(("dirty_after_verify", e, 0, "", false, None))
    }
    match verify_branch_owned_files_deadline(wp, iw.base_sha, sha, owned_files, deadline_ms) {
        Ok(_) {}
        Err(e) {
            if owned_files.len() != 0 or e.starts_with("hard_timeout") {
                let phase = if e.starts_with("rename_ownership_violation") { "rename_ownership_violation" } else { "scope_violation" }
                return Ok((phase, e, 0, "", false, None))
            }
        }
    }
    match promote_before_deadline(iw, policy, deadline_ms) {
        Ok(_) => return Ok(("", "", 0, "", false, None))
        Err(promotion) {
            let e = promotion.detail
            if promotion.completed { return Ok(("", e, 0, promotion.timeout_phase, promotion.retain, promotion.recovery)) }
            let phase = if promotion.timeout_phase != "" { "hard_timeout" } else if e.starts_with("dirty_after_verify") or e.starts_with("base_dirty") or e.starts_with("base_moved") or e.starts_with("symlink_escape") or e.starts_with("rename_ownership_violation") {
                e.split(":")[0]
            } else if e.starts_with("promote_head_mismatch") or e.starts_with("promote_tree_mismatch") {
                "evidence_mismatch"
            } else {
                "base_advance"
            }
            return Ok((phase, e, 0, promotion.timeout_phase, promotion.retain, promotion.recovery))
        }
    }
}

priv fn integration_finish(iw: IntegrationWorktree, retain: bool, deadline_ms: i64) -> (str, str, bool) needs { fs, exec, clock, rand } {
    if retain {
        return retain_worktree(iw.repo_dir, iw.worktree_path, iw.temp_branch, "integration_worktree")
    }
    return cleanup_registered_worktree(iw.repo_dir, iw.worktree_path, iw.temp_branch, "integration_worktree", [], [], deadline_ms)
}

struct IsolatedIntegrationResult {
    phase: str
    detail: str
    conflicts: i64
    timed_out: bool
    retain: bool
    timeout_phase: str
    promotion_recovery: Option<PromotionRecovery>
    recovery_notes: [str]
    preserved_worktree: str
}

priv fn integrate_without_oracle_deadline(repo_dir: str, base_branch: str, branch: str, task_id: str, verify_cmd: str, owned_files: [str], deadline_ms: i64) -> IsolatedIntegrationResult needs { fs, exec, clock, rand } {
    let iw = match create_integration_worktree_before_deadline(repo_dir, base_branch, sanitize_id(task_id), deadline_ms) {
        Ok(v) => v
        Err(failure) {
            let timed_out = failure.detail.starts_with("hard_timeout") or deadline_expired(deadline_ms)
            return IsolatedIntegrationResult(
                phase: if timed_out { "hard_timeout" } else { "integration_worktree_error" },
                detail: append_report_note(failure.detail, failure.recovery_note),
                conflicts: 0,
                timed_out: timed_out,
                retain: false,
                timeout_phase: "",
                promotion_recovery: None,
                recovery_notes: if failure.recovery_note == "" { [] } else { [failure.recovery_note] },
                preserved_worktree: failure.preserved_worktree
            )
        }
    }
    let (phase, detail, conflicts, timeout_phase, retain, promotion_recovery) = match integrate_before_deadline(iw, branch, verify_cmd, owned_files, deadline_ms) {
        Ok(v) => v
        Err(e) => (if e.starts_with("hard_timeout") { "hard_timeout" } else { "isolated_refinery_error" }, e, 0, "", false, None)
    }
    let (cleanup_note, preserved_path, cleanup_timed_out) = integration_finish(iw, retain, deadline_ms)
    let mut recovery_notes: [str] = []
    if cleanup_note != "" { recovery_notes.push(cleanup_note) }
    return IsolatedIntegrationResult(
        phase: phase,
        detail: append_report_note(detail, cleanup_note),
        conflicts: conflicts,
        timed_out: cleanup_timed_out or phase == "hard_timeout" or timeout_phase != "",
        retain: retain,
        timeout_phase: timeout_phase,
        promotion_recovery: promotion_recovery,
        recovery_notes: recovery_notes,
        preserved_worktree: preserved_path
    )
}
priv fn auto_detect_verify_cmd(repo_dir: str) -> str needs { fs, env } {
    let plan = discover_verify_plan(repo_dir, "")
    if plan.command.trim() != "" {
        let magic_toml = f"{repo_dir}/magic.toml"
        let has_toml = match fs_exists(magic_toml) {
            Ok(b) => b
            Err(_) => false
        }
        if has_toml and plan.command.starts_with("magic ") {
            let magic_bin = resolve_magic_bin()
            return plan.command.replace("magic ", f"{magic_bin} ")
        }
        return plan.command
    }
    return ""
}

priv fn empty_oracle_report() -> OracleReport {
    return OracleReport(
        score: 0,
        total: 0,
        holdout_score: 0,
        holdout_total: 0,
        zero_loss: 0,
        passing_fixtures: [],
        regressed_count: 0,
        clusters: []
    )
}

priv fn save_worker_owner(repo: str, workdir: str, task_id: str, branch: str, base: str) -> Result<void, str> needs { fs } {
    let state_dir = f"{workdir}/.mage"
    let path = f"{state_dir}/worktree_owner.json"
    if fs_exists(path)? { return Err(f"worker owner metadata already exists: {path}") }
    fs_mkdir_all(state_dir)?
    let data = f"{{\"owner\":\"mage\",\"repo\":{json_escape(repo)},\"task_id\":{json_escape(task_id)},\"branch\":{json_escape(branch)},\"base\":{json_escape(base)}}}"
    let _ = fs_write_atomic(path, str_to_bytes(data))?
    return Ok()
}

priv fn validate_worker_resume(repo: str, path: str, base_branch: str, base_sha: str, task_id: str, deadline: i64) -> Result<(str, str), str> needs { fs, exec, clock } {
    if not fs_is_dir(path) { return Err(f"resume worktree is missing: {path}") }
    let top = worker_cleanup_command(path, "git", ["rev-parse", "--show-toplevel"], deadline)?.trim()
    let physical = worker_cleanup_command(path, "pwd", ["-P"], deadline)?.trim()
    let repo_top = worker_cleanup_command(repo, "git", ["rev-parse", "--show-toplevel"], deadline)?.trim()
    if top != physical or top == repo_top { return Err(f"resume path is not a separate worker worktree: {path}") }
    let common_args = ["rev-parse", "--path-format=absolute", "--git-common-dir"]
    let repo_common = worker_cleanup_command(repo, "git", common_args, deadline)?.trim()
    let worker_common = worker_cleanup_command(path, "git", common_args, deadline)?.trim()
    if worker_common != repo_common { return Err(f"resume worktree belongs to another repository: {path}") }
    let branch = worker_cleanup_command(path, "git", ["symbolic-ref", "--short", "HEAD"], deadline)?.trim()
    if branch == "" or branch == base_branch { return Err(f"invalid resume worker branch: {branch}") }
    if worktree_registration(repo, top, branch) != "match" {
        return Err(f"resume worktree is not registered: {path}")
    }
    let owner = read_worker_state(f"{path}/.mage/worktree_owner.json")?
    if owner != "" {
        let recorded_repo = json_get_str(owner, "repo")?
        let recorded_common = worker_cleanup_command(recorded_repo, "git", common_args, deadline)?.trim()
        if json_get_str(owner, "owner")? != "mage" or recorded_common != repo_common or effective_task_id(json_get_str(owner, "task_id")?) != effective_task_id(task_id) or json_get_str(owner, "branch")? != branch {
            return Err(f"resume worker owner mismatch: {path}")
        }
    } else if not branch.starts_with("mage/") or path_basename(top) != effective_task_id(task_id) {
        return Err(f"resume worker ownership cannot be established: {path}")
    }
    let ancestor = worker_cleanup_command(path, "git", ["merge-base", base_sha, "HEAD"], deadline)?.trim()
    let recorded_base = json_get_str(owner, "base").unwrap_or(ancestor)
    if ancestor == "" or recorded_base != ancestor {
        return Err(f"resume worker base mismatch: {path}")
    }
    prepare_worker_resume_recovery(path, ancestor, deadline)?
    return Ok((branch, ancestor))
}

priv fn read_worker_state(path: str) -> Result<str, str> needs { fs } {
    if not fs_exists(path)? { return Ok("") }
    match fs_read_text(path) {
        Ok(raw) => return Ok(raw)
        Err(e) => return Err(f"worker journal {path}: {e}")
    }
}

priv fn check_rejection(path: str, digest: str) -> str {
    return "check:" + json_encode([path, digest])
}

priv fn check_rejection_fields(record: str) -> Result<(str, str), str> {
    let fields = json_array_items(record[6..])?
    if fields.len() != 2 { return Err("invalid worker check journal entry") }
    return Ok((json_parse_str(fields[0])?, json_parse_str(fields[1])?))
}

priv fn decode_tool_rejections(raw: str) -> Result<[str], str> {
    let records = json_array_items(raw)?
    let mut entries: [str] = []
    for entry in records {
        let key = json_get_str("{\"key\":" + entry + "}", "key")?
        if key.starts_with("check:") { let _ = check_rejection_fields(key)? }
        if not str_list_contains(entries, key) { entries.push(key) }
    }
    return Ok(entries)
}

priv fn legacy_tool_rejections(raw: str, checks: str) -> [str] {
    let mut entries: [str] = []
    for path in checks.lines() {
        if path != "" { entries.push(check_rejection(path, "")) }
    }
    if raw == "1" or entries.len() > 0 { entries.push("submit") }
    return entries
}

priv fn load_tool_rejections(state_dir: str) -> Result<[str], str> needs { fs } {
    let raw = read_worker_state(f"{state_dir}/pending_rejection.txt")?.trim()
    let checks = read_worker_state(f"{state_dir}/unresolved_checks.txt")?
    if raw == "" or raw == "1" { return Ok(legacy_tool_rejections(raw, checks)) }
    return decode_tool_rejections(raw)
}

priv fn prepare_worker_resume_recovery(workdir: str, base_sha: str, deadline: i64) -> Result<void, str> needs { fs, exec, clock } {
    let state_dir = f"{workdir}/.mage"
    let raw = read_worker_state(f"{state_dir}/pending_rejection.txt")?.trim()
    let checks = read_worker_state(f"{state_dir}/unresolved_checks.txt")?
    let mut entries = legacy_tool_rejections(raw, checks)
    let mut interrupted = false
    match decode_tool_rejections(raw) {
        Ok(recorded) {
            for key in recorded {
                if key.starts_with("rescan:") {
                    interrupted = true
                } else if not str_list_contains(entries, key) {
                    entries.push(key)
                }
            }
            if str_list_contains(recorded, "submit") and not interrupted { return Ok() }
        }
        Err(_) {}
    }
    let (_, changed) = git_changed_paths(workdir, base_sha, true, deadline)?
    if changed.len() == 0 and (raw == "" or raw == "1") { return Ok() }
    if not str_list_contains(entries, "submit") { entries.push("submit") }
    if not str_list_contains(entries, "recovery_required") { entries.push("recovery_required") }
    save_tool_rejections(state_dir, entries)?
    return Ok()
}

priv fn save_tool_rejections(state_dir: str, entries: [str]) -> Result<void, str> needs { fs } {
    let pending = f"{state_dir}/pending_rejection.txt"
    let unresolved = f"{state_dir}/unresolved_checks.txt"
    if entries.len() == 0 {
        if fs_exists(unresolved)? and fs_remove(unresolved) != 0 { return Err(f"cannot clear {unresolved}") }
        if fs_exists(pending)? and fs_remove(pending) != 0 { return Err(f"cannot clear {pending}") }
        return Ok()
    }
    let mut checks: [str] = []
    for entry in entries {
        if entry.starts_with("check:") { checks.push(check_rejection_fields(entry)?.0) }
    }
    fs_mkdir_all(state_dir)?
    let _ = fs_write_atomic(pending, str_to_bytes(json_encode(entries) + "\n"))?
    if checks.len() > 0 {
        let _ = fs_write_atomic(unresolved, str_to_bytes(str_join(checks, "\n") + "\n"))?
    } else if fs_exists(unresolved)? and fs_remove(unresolved) != 0 {
        return Err(f"cannot clear {unresolved}")
    }
    return Ok()
}

priv fn tool_changes_candidate(name: str) -> bool {
    return not tool_is_submit(name) and not is_read_only_tool(name) and name != "job_status" and name != "job_logs" and name != "job_list"
}

priv fn tool_is_submit(name: str) -> bool {
    return name == "submit" or name == "submit_task"
}

priv fn tool_rejection_key(call: ToolCall) -> str {
    let path = json_get_str(call.input_json, "path").unwrap_or("")
    if (call.name == "write" or call.name == "write_file" or call.name == "edit" or call.name == "edit_file") and path != "" {
        let (norm, _) = normalize_owned_path(path)
        return "path:" + norm
    }
    if call.name == "run" {
        return "run:" + sha256_hex(json_encode([parse_json_str_or(call.input_json, "cmd", ""), json_encode(parse_json_str_list(call.input_json, "args"))]))
    }
    return "tool:" + make_repeat_call_key(call.name, call.input_json)
}

priv fn start_worker_tool(workdir: str, call: ToolCall, deadline: i64) -> Result<([str], (str, str)), str> needs { fs, exec, clock } {
    let state_dir = f"{workdir}/.mage"
    let prior = load_tool_rejections(state_dir)?
    let mut entries = prior
    if not str_list_contains(entries, "submit") { entries.push("submit") }
    let key = tool_rejection_key(call)
    let active = if key.starts_with("path:") {
        if key.ends_with(".mg") { check_rejection(key[5..], "") } else { key }
    } else { "rescan:" + call.id }
    if not str_list_contains(entries, active) { entries.push(active) }
    save_tool_rejections(state_dir, entries)?
    let before = if call.name == "run" and str_list_contains(prior, "recovery_required") {
        capture_worktree_rev_before_deadline(workdir, true, deadline)
    } else { ("", "") }
    return Ok((prior, before))
}

priv fn finish_worker_tool(workdir: str, call: ToolCall, outcome: ToolExecOutcome, journal: ([str], (str, str)), expired: bool) -> Result<void, str> needs { fs, exec, clock } {
    let (prior, before) = journal
    let key = tool_rejection_key(call)
    let path = if key.starts_with("path:") { key[5..] } else { "" }
    let changed = outcome.ok and not is_noop_mutation_output(outcome.output)
    let is_verify_ok = call.name == "run" and outcome.ok and not expired and is_verification_run_cmd(parse_json_str_or(call.input_json, "cmd", ""), parse_json_str_list(call.input_json, "args"))
    let mutated_cleanly = path != "" and changed and not expired and (not outcome.ran_check or outcome.check_ok)
    let mut entries: [str] = ["submit"]
    let mut missing_checks: [str] = []
    for old in prior {
        if old == "submit" or old.starts_with("rescan:") { continue }
        if old == key and changed and not expired { continue }
        if old.starts_with("run:") and (mutated_cleanly or is_verify_ok) { continue }
        if old == "recovery_required" and changed and not expired and (not outcome.ran_check or outcome.check_ok) {
            if path != "" { continue }
            if before.0 != "" and before.0 != "rev_error" {
                let after = capture_worktree_rev(workdir, true, 0)
                if after.0 != "rev_error" and after != before { continue }
            }
        }
        if old.starts_with("check:") {
            let (old_path, old_digest) = check_rejection_fields(old)?
            if old_path == path and changed and outcome.ran_check and not expired { continue }
            if call.name == "run" and outcome.ok and old_digest != "" and not fs_exists(f"{workdir}/{old_path}")? {
                missing_checks.push(old)
                continue
            }
        }
        entries.push(old)
    }
    if expired and path != "" {
        entries.push(if path.ends_with(".mg") { check_rejection(path, "") } else { key })
    } else if not expired and not outcome.ok {
        entries.push(key)
    } else if outcome.ran_check and not outcome.check_ok {
        let digest = hash_file_bytes_sha256(f"{workdir}/{path}")?
        entries.push(check_rejection(path, digest))
    }
    if missing_checks.len() > 0 {
        let (_, paths) = git_changed_paths(workdir, "", false, 0)?
        for old in missing_checks {
            let (old_path, digest) = check_rejection_fields(old)?
            let mut destination = ""
            for candidate in paths {
                if candidate != old_path and candidate.ends_with(".mg") and fs_exists(f"{workdir}/{candidate}")? and hash_file_bytes_sha256(f"{workdir}/{candidate}")? == digest {
                    if destination != "" {
                        destination = ""
                        break
                    }
                    destination = candidate
                }
            }
            entries.push(if destination == "" { old } else { check_rejection(destination, digest) })
        }
    }
    save_tool_rejections(f"{workdir}/.mage", entries)?
    return Ok()
}

priv fn git_changed_paths(workdir: str, base_sha: str, include_commits: bool, deadline_ms: i64) -> Result<([str], [str]), str> needs { exec, clock } {
    let raw = worker_cleanup_command(workdir, "git", ["--no-optional-locks", "-c", "core.filemode=true", "status", "--porcelain", "-z", "--untracked-files=all"], deadline_ms)?
    let fields = worker_cleanup_nul_fields(raw)?
    let mut dirty: [str] = []
    let mut i = 0
    while i < fields.len() {
        let field = fields[i]
        i += 1
        if field.len() < 4 or field[2..3] != " " { return Err("malformed Git status") }
        let status = field[..2]
        for pos in 0..2 {
            if not " MADRCUT?".contains(status[pos..pos + 1]) { return Err("invalid Git status code") }
        }
        let path = field[3..]
        if status != "??" or not is_worker_porcelain_runtime_path(path) {
            if not str_list_contains(dirty, path) { dirty.push(path) }
        }
        if status.contains("R") or status.contains("C") {
            if i >= fields.len() { return Err("incomplete Git rename status") }
            let source = fields[i]
            i += 1
            if not str_list_contains(dirty, source) { dirty.push(source) }
        }
    }
    let mut changed = dirty
    if base_sha != "" and include_commits {
        let committed = worker_cleanup_command(workdir, "git", ["diff", "--name-only", "-z", "--no-renames", f"{base_sha}..HEAD"], deadline_ms)?
        for p in worker_cleanup_nul_fields(committed)? {
            if not str_list_contains(changed, p) { changed.push(p) }
        }
    }
    return Ok((dirty, changed))
}

priv fn check_submitted_source(workdir: str, base_sha: str, state_dir: str, deadline_ms: i64) -> Result<void, str> needs { fs, exec, env, clock } {
    let entries = load_tool_rejections(state_dir)?
    let mut paths: [str] = []
    if base_sha != "" {
        let (_, changed) = git_changed_paths(workdir, base_sha, true, deadline_ms)?
        for path in changed {
            if path.ends_with(".mg") and fs_exists(f"{workdir}/{path}")? { paths.push(path) }
        }
    }
    let mut failures: [str] = []
    for entry in entries {
        if entry.starts_with("check:") {
            let (path, failed_digest) = check_rejection_fields(entry)?
            let full = safe_resolve_path(workdir, path)?
            if not fs_exists(full)? {
                failures.push(entry)
            } else {
                if failed_digest != "" and hash_file_bytes_sha256(full)? == failed_digest { failures.push(entry) }
                if not str_list_contains(paths, path) { paths.push(path) }
            }
        } else if entry != "submit" and not entry.starts_with("rescan:") {
            failures.push(entry)
        }
    }
    for path in paths {
        if deadline_expired(deadline_ms) { return Err("hard_timeout") }
        let (_, ok, _, _) = run_inline_magic_check_timeout(workdir, path, deadline_timeout(10000, deadline_ms))
        if not ok {
            let failure = check_rejection(path, hash_file_bytes_sha256(f"{workdir}/{path}")?)
            if not str_list_contains(failures, failure) { failures.push(failure) }
        }
    }
    if failures.len() > 0 {
        failures.push("submit")
        save_tool_rejections(state_dir, failures)?
        if str_list_contains(failures, "recovery_required") {
            return Err("worker recovery is incomplete; repair the retained changes before submitting again")
        }
        return Err("earlier tool call or inline check failed; fix the error before submitting")
    }
    return Ok()
}

priv fn rejection_outcome(mut outcome: ToolExecOutcome, message: str) -> ToolExecOutcome {
    outcome.ok = false
    outcome.is_submit = false
    outcome.exit_code = 1
    outcome.output = message
    return outcome
}

priv fn resolve_route_api_key_override(route: ModelRoute, fallback_key: str) -> str needs { env } {
    let env_name = route.api_key_env.trim()
    if env_name != "" {
        match env_get(env_name) {
            Some(v) {
                if v.trim() != "" {
                    return ""
                }
            }
            None {}
        }
    }
    return fallback_key
}

priv fn resolve_effective_route_billing(route: ModelRoute, api_key: str) -> ModelRoute needs { env } {
    let mut has_key = api_key.trim() != ""
    if not has_key {
        let env_name = route.api_key_env.trim()
        if env_name != "" {
            match env_get(env_name) {
                Some(v) {
                    if v.trim() != "" {
                        has_key = true
                    }
                }
                None {}
            }
        }
    }
    if route.billing_mode == "local_free" and has_key {
        return ModelRoute(
            name: route.name,
            protocol: route.protocol,
            provider: route.provider,
            model: route.model,
            base_url: route.base_url,
            api_key_env: route.api_key_env,
            billing_mode: "api_metered",
            cli_bin: route.cli_bin,
            max_tokens: route.max_tokens,
            timeout_ms: route.timeout_ms
        )
    }
    return route
}

priv fn team_worker_loop(
    worker_num: i64,
    stamp: i64,
    repo_dir: str,
    wt_root: str,
    base_branch: str,
    base_sha: str,
    api_url: str,
    api_key: str,
    worker_route: ModelRoute,
    reviewer_route: ModelRoute,
    use_route_adapters: bool,
    max_turns: i64,
    max_output_tokens: i64,
    budget_wait_ms: i64,
    verify_cmd: str,
    peer_review_enabled: bool,
    oracle_cmd: str,
    wave: i64,
    parent_deadline_ms: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    oracle_mu: Mutex<OracleReport>,
    wt_setup_mu: Mutex<i64>,
    rem_workers_mu: Mutex<i64>,
    trace_handle: TraceHandle,
    task_ch: Channel<Option<WorkerJob>>,
    report_ch: Channel<WorkerTaskReport>
) needs { fs, net, exec, env, clock, async, rand } {
    let worker_id = f"worker-{worker_num}"
    while true {
        let maybe_job = recv(task_ch)
        let job = match maybe_job {
            None => break
            Some(j) => j
        }
        let task = job.task

        let _ = coord_acquire_worker(coord)
        watchdog_update_worker(wd, worker_id, task.id, "setup", 0, 0, 0, now_ms())
        let safe_tid = sanitize_id(task.id)
        let mut branch = f"mage/{stamp}/{safe_tid}"
        let mut wt_path = f"{wt_root}/{safe_tid}"
        let mut eff_base_sha = base_sha
        let mut resumed_from = ""
        let model = task.model

        let mut wt_ok = false
        let mut wt_owned_by_mage = false
        let mut pre_existing_mage_files: Result<[str], str> = Err("worktree not created")
        let mut runtime_files: [str] = []
        let mut wt_err = ""
        let mut wt_timed_out = false
        let mut setup_failure = rf_setup_failure("")
        if job.resume_worktree.trim() != "" {
            let res_t0 = now_ms()
            wt_path = job.resume_worktree.trim()
            resumed_from = wt_path
            match validate_worker_resume(repo_dir, wt_path, base_branch, base_sha, task.id, parent_deadline_ms) {
                Ok(info) {
                    branch = info.0
                    eff_base_sha = info.1
                    wt_ok = true
                }
                Err(e) => wt_err = e
            }
            let res_t1 = now_ms()
            trace_emit_worktree_op(
                trace_handle,
                task.id,
                worker_id,
                "resume_worktree",
                res_t0,
                res_t1,
                max(res_t1 - res_t0, 0),
                wt_ok,
                if wt_ok { f"{branch} @ {wt_path}" } else { wt_err }
            )
        } else {
            let lock_t0 = now_ms()
            let mut got_setup = false
            while not got_setup and not deadline_expired(parent_deadline_ms) {
                lock wt_setup_mu as mut busy {
                    if busy == 0 {
                        busy = 1
                        got_setup = true
                    }
                }
                if not got_setup {
                    sleep_ms(deadline_timeout(5, parent_deadline_ms))
                }
            }
            let add_t0 = now_ms()
            let added = if got_setup {
                rf_add_worktree(repo_dir, wt_path, branch, base_sha, parent_deadline_ms)
            } else {
                Err(rf_setup_failure("hard_timeout"))
            }
            match added {
                Ok(_) {
                    wt_ok = true
                    wt_owned_by_mage = true
                    pre_existing_mage_files = snapshot_worker_mage_files(wt_path, parent_deadline_ms)
                    match save_worker_owner(repo_dir, wt_path, task.id, branch, base_sha) {
                        Ok(_) => runtime_files.push(".mage/worktree_owner.json")
                        Err(e) {
                            wt_ok = false
                            wt_err = e
                        }
                    }
                }
                Err(e) {
                    wt_timed_out = e.detail.starts_with("hard_timeout")
                    wt_err = append_report_note(e.detail, rf_setup_note(e, false))
                    setup_failure = e
                }
            }
            let add_t1 = now_ms()
            if got_setup {
                lock wt_setup_mu as mut busy {
                    busy = 0
                }
            }
            trace_emit_worktree_op(
                trace_handle,
                task.id,
                worker_id,
                "setup_lock_wait",
                lock_t0,
                add_t0,
                max(add_t0 - lock_t0, 0),
                got_setup,
                ""
            )
            trace_emit_worktree_op(
                trace_handle,
                task.id,
                worker_id,
                "worktree_add",
                add_t0,
                add_t1,
                max(add_t1 - add_t0, 0),
                wt_ok,
                if wt_ok { branch } else { wt_err }
            )
        }

        if not wt_ok {
            let timed_out = deadline_expired(parent_deadline_ms) or wt_timed_out
            watchdog_record_task_finish(wd, worker_id, false, now_ms())
            coord_release_worker(coord)
            send(report_ch, WorkerTaskReport(
                promotion_uncertain: false,
                task_id: task.id,
                worker_id: worker_id,
                model: model,
                status: if timed_out { "hard_timeout" } else { "worktree_error" },
                turns: 0,
                cost_micro_usd: 0,
                overrun_micro_usd: 0,
                forfeited_micro_usd: 0,
                cache_hit_pct: 0,
                avg_ttft_ms: 0,
                avg_decode_tps: 0,
                provider_name: "",
                merge_ok: false,
                conflicts: 0,
                failure_phase: if timed_out { "hard_timeout" } else { "worktree_add" },
                preserved_branch: setup_failure.branch,
                preserved_worktree: setup_failure.worktree,
                error_msg: wt_err,
                submission: "",
                first_mutation_turn: 0,
                accepted_mutations: 0,
                best_turn: 0,
                best_test_pass_count: -1,
                best_checkpoint_sha: "",
                peer_review_verdict: "",
                peer_review_cycles: 0,
                resumed_from: resumed_from,
                pricing_known: true,
                unknown_cost_turns: 0
            ))
            continue
        }

        let _ = save_read_roots(wt_path, job.read_roots)
        let mut full_prompt = build_worker_task_prompt(task, verify_cmd)
        if resumed_from != "" {
            full_prompt = full_prompt + build_resume_context(wt_path)
        }
        let eff_turns = if resumed_from != "" and job.extra_turns > 0 { job.extra_turns } else { max_turns }

        let inferred_r = default_single_route(api_url, "", model)
        let eff_worker_route = if worker_route.model.trim() != "" {
            ModelRoute(
                name: worker_route.name,
                protocol: worker_route.protocol,
                provider: worker_route.provider,
                model: if model.trim() != "" { model } else { worker_route.model },
                base_url: if worker_route.base_url.trim() != "" { worker_route.base_url } else { api_url },
                api_key_env: worker_route.api_key_env,
                billing_mode: worker_route.billing_mode,
                cli_bin: worker_route.cli_bin,
                max_tokens: if max_output_tokens > 0 { max_output_tokens } else { worker_route.max_tokens },
                timeout_ms: if worker_route.timeout_ms > 0 { worker_route.timeout_ms } else { 180000 }
            )
        } else {
            ModelRoute(
                name: task.id,
                protocol: normalize_protocol("", api_url),
                provider: inferred_r.provider,
                model: model,
                base_url: api_url,
                api_key_env: "",
                billing_mode: inferred_r.billing_mode,
                cli_bin: "",
                max_tokens: max_output_tokens,
                timeout_ms: 180000
            )
        }
        let eff_worker_key = resolve_route_api_key_override(eff_worker_route, api_key)
        let eff_worker_route = resolve_effective_route_billing(eff_worker_route, eff_worker_key)
        let task_proto = normalize_protocol(eff_worker_route.protocol, eff_worker_route.base_url)
        let run_via_route = use_route_adapters or task_proto == "openai_responses" or task_proto == "openai_codex" or task_proto == "anthropic_messages" or task_proto == "github_copilot" or task_proto == "gemini" or task_proto == "cli_bridge"
        let mut run_res: Result<RunResult, str> = Err("uninit")
        if run_via_route {
            let empty_h: [CanonicalMessage] = []
            match run_agent_worker_route_deadline(
                task.id,
                worker_id,
                eff_worker_route,
                eff_worker_key,
                wt_path,
                eff_base_sha,
                task.owned_files,
                task.allow_noop,
                true,
                false,
                verify_cmd,
                1,
                full_prompt,
                empty_h,
                eff_turns,
                75,
                coord,
                wd,
                trace_handle,
                parent_deadline_ms
            ) {
                Ok(pair) {
                    run_res = Ok(pair.0)
                }
                Err(e) {
                    run_res = Err(e)
                }
            }
        } else {
            run_res = run_agent_worker_wd_deadline(
                task.id,
                worker_id,
                api_url,
                api_key,
                model,
                wt_path,
                eff_base_sha,
                task.owned_files,
                task.allow_noop,
                true,
                full_prompt,
                eff_turns,
                max_output_tokens,
                budget_wait_ms,
                true,
                coord,
                wd,
                trace_handle,
                parent_deadline_ms
            )
        }

        let mut rep = WorkerTaskReport(
            promotion_uncertain: false,
            task_id: task.id,
            worker_id: worker_id,
            model: eff_worker_route.model,
            status: "failed",
            turns: 0,
            cost_micro_usd: 0,
            overrun_micro_usd: 0,
            forfeited_micro_usd: 0,
            cache_hit_pct: 0,
            avg_ttft_ms: 0,
            avg_decode_tps: 0,
            provider_name: "",
            merge_ok: false,
            conflicts: 0,
            failure_phase: "",
            preserved_branch: "",
            preserved_worktree: "",
            error_msg: "",
            submission: "",
            first_mutation_turn: 0,
            accepted_mutations: 0,
            best_turn: 0,
            best_test_pass_count: -1,
            best_checkpoint_sha: "",
            peer_review_verdict: "",
            peer_review_cycles: 0,
            resumed_from: resumed_from,
            pricing_known: true,
            unknown_cost_turns: 0
        )

        let mut ready_to_merge = false
        let mut submitted_commit = ""
        let mut commit_failure_phase = ""
        let mut merge_deadline_ms = parent_deadline_ms
        match run_res {
            Err(e) {
                rep.error_msg = e
                commit_failure_phase = "worker_error"
            }
            Ok(rr) {
                for p in rr.runtime_files { runtime_files.push(p) }
                merge_deadline_ms = min_positive_deadline(parent_deadline_ms, rr.hard_deadline_ms)
                rep.status = rr.status
                rep.turns = rr.turns
                rep.cost_micro_usd = rr.cost_micro_usd
                rep.overrun_micro_usd = rr.overrun_micro_usd
                rep.forfeited_micro_usd = rr.forfeited_micro_usd
                rep.cache_hit_pct = rr.cache_hit_pct
                rep.avg_ttft_ms = rr.avg_ttft_ms
                rep.avg_decode_tps = rr.avg_decode_tps
                rep.provider_name = rr.provider_name
                rep.submission = rr.submission
                rep.first_mutation_turn = rr.first_mutation_turn
                rep.accepted_mutations = rr.accepted_mutations
                rep.best_turn = rr.best_turn
                rep.best_test_pass_count = rr.best_test_pass_count
                rep.best_checkpoint_sha = rr.best_checkpoint_sha
                rep.pricing_known = rr.pricing_known
                rep.unknown_cost_turns = rr.unknown_cost_turns
                if rr.status == "submitted" {
                    let (cm_ready, cm_phase, cm_err, commit) = commit_submitted_worker(
                        rr, wt_path,
                        eff_base_sha,
                        task.id,
                        worker_id,
                        task.owned_files,
                        task.allow_noop,
                        f"mage: {task.id}",
                        trace_handle, merge_deadline_ms
                    )
                    ready_to_merge = cm_ready
                    submitted_commit = commit
                    commit_failure_phase = cm_phase
                    rep.error_msg = cm_err
                } else {
                    rep.error_msg = f"worker finished with status={rr.status}"
                    commit_failure_phase = rr.status
                }
            }
        }

        if ready_to_merge and peer_review_enabled {
            let max_review_cycles: i64 = 2
            let mut cycle: i64 = 1
            let contract_text = if job.contract_summary != "" { job.contract_summary } else { task.prompt }
            let base_rev_route = if reviewer_route.model.trim() != "" { reviewer_route } else { eff_worker_route }
            let eff_rev_key = resolve_route_api_key_override(base_rev_route, api_key)
            let eff_rev_route = resolve_effective_route_billing(base_rev_route, eff_rev_key)
            while cycle <= max_review_cycles {
                watchdog_update_worker(wd, worker_id, task.id, "peer_review", rep.turns, rep.accepted_mutations, rep.cost_micro_usd, now_ms())
                rep.peer_review_cycles = cycle
                let rv = run_peer_review_check_route_deadline(
                    task.id,
                    worker_id,
                    cycle,
                    eff_rev_route,
                    eff_rev_key,
                    wt_path,
                    eff_base_sha,
                    submitted_commit,
                    contract_text,
                    task.owned_files,
                    budget_wait_ms,
                    coord,
                    wd,
                    trace_handle,
                    merge_deadline_ms
                )
                rep.cost_micro_usd = rep.cost_micro_usd + rv.cost_micro_usd
                rep.turns = rep.turns + rv.turns_charged
                if not rv.pricing_known or rv.unknown_cost_turns > 0 {
                    rep.pricing_known = false
                    rep.unknown_cost_turns += max(rv.unknown_cost_turns, 1)
                }
                if not rv.ok {
                    rep.peer_review_verdict = "error"
                    ready_to_merge = false
                    commit_failure_phase = "peer_review_error"
                    rep.error_msg = rv.error_msg
                    break
                }
                let verdict = rv.verdict
                rep.peer_review_verdict = verdict.verdict
                if verdict.approve {
                    break
                }
                if cycle >= max_review_cycles {
                    ready_to_merge = false
                    commit_failure_phase = "peer_review_rejected"
                    rep.error_msg = f"peer_review_rejected: {verdict.reason}"
                    break
                }
                let rem_turns = clamp(max(eff_turns - rep.turns, 4), 2, 6)
                let fix_prompt = build_worker_task_prompt(task, verify_cmd) + "\n\n" + format_review_feedback_prompt(cycle, verdict)
                let mut fix_res: Result<RunResult, str> = Err("uninit")
                if run_via_route {
                    let empty_fh: [CanonicalMessage] = []
                    match run_agent_worker_route_deadline(
                        task.id,
                        worker_id,
                        eff_worker_route,
                        eff_worker_key,
                        wt_path,
                        eff_base_sha,
                        task.owned_files,
                        task.allow_noop,
                        true,
                        false,
                        verify_cmd,
                        1,
                        fix_prompt,
                        empty_fh,
                        rem_turns,
                        75,
                        coord,
                        wd,
                        trace_handle,
                        merge_deadline_ms
                    ) {
                        Ok(pair) => fix_res = Ok(pair.0)
                        Err(e) => fix_res = Err(e)
                    }
                } else {
                    fix_res = run_agent_worker_wd_deadline(
                        task.id,
                        worker_id,
                        api_url,
                        api_key,
                        model,
                        wt_path,
                        eff_base_sha,
                        task.owned_files,
                        task.allow_noop,
                        true,
                        fix_prompt,
                        rem_turns,
                        max_output_tokens,
                        budget_wait_ms,
                        true,
                        coord,
                        wd,
                        trace_handle,
                        merge_deadline_ms
                    )
                }
                match fix_res {
                    Err(fe) {
                        ready_to_merge = false
                        commit_failure_phase = "peer_review_fix_error"
                        rep.error_msg = f"peer_review_fix_error: {fe}"
                        break
                    }
                    Ok(frr) {
                        for p in frr.runtime_files { runtime_files.push(p) }
                        rep.turns = rep.turns + frr.turns
                        rep.cost_micro_usd = rep.cost_micro_usd + frr.cost_micro_usd
                        rep.overrun_micro_usd = rep.overrun_micro_usd + frr.overrun_micro_usd
                        rep.forfeited_micro_usd = rep.forfeited_micro_usd + frr.forfeited_micro_usd
                        rep.accepted_mutations = rep.accepted_mutations + frr.accepted_mutations
                        if not frr.pricing_known {
                            rep.pricing_known = false
                        }
                        rep.unknown_cost_turns = rep.unknown_cost_turns + frr.unknown_cost_turns
                        if frr.best_test_pass_count > rep.best_test_pass_count {
                            rep.best_test_pass_count = frr.best_test_pass_count
                            rep.best_turn = rep.turns
                            rep.best_checkpoint_sha = frr.best_checkpoint_sha
                        }
                        if frr.status != "submitted" {
                            ready_to_merge = false
                            commit_failure_phase = "peer_review_rejected"
                            rep.error_msg = f"peer_review fix did not complete (status={frr.status}): {verdict.reason}"
                            break
                        }
                        let (cm_ok2, cm_p2, cm_e2, fixed_commit) = commit_submitted_worker(
                            frr, wt_path,
                            eff_base_sha,
                            task.id,
                            worker_id,
                            task.owned_files,
                            task.allow_noop,
                            f"mage: {task.id} (review cycle {cycle})",
                            trace_handle, merge_deadline_ms
                        )
                        submitted_commit = fixed_commit
                        if not cm_ok2 {
                            ready_to_merge = false
                            commit_failure_phase = cm_p2
                            rep.error_msg = cm_e2
                            break
                        }
                    }
                }
                cycle += 1
            }
        }
        watchdog_update_worker(wd, worker_id, task.id, "idle", rep.turns, rep.accepted_mutations, rep.cost_micro_usd, now_ms())
        let ref_acquisition: Result<i64, str> = if deadline_expired(merge_deadline_ms) {
            Err("hard_timeout")
        } else {
            coord_acquire_refinery_bounded(coord, deadline_timeout(300000, merge_deadline_ms))
        }
        let ref_wait_ms = match ref_acquisition {
            Ok(ms) => ms
            Err(_) => 300000
        }
        let ref_t0 = now_ms()
        let mut merge_ok = false
        let mut merge_timed_out = false
        let mut retain_integration = false
        let mut conflicts: i64 = 0
        let mut merge_ms: i64 = 0
        let mut verify_wait_ms: i64 = 0
        let mut verify_ms: i64 = 0
        let mut rollback_ms: i64 = 0
        let mut failure_phase = commit_failure_phase
        let mut promotion_timeout_phase = ""

        let (already_poisoned, poison_why) = coord_is_refinery_poisoned(coord)
        let ref_acquired = match ref_acquisition {
            Ok(_) {
                watchdog_update_worker(wd, worker_id, task.id, "refinery", rep.turns, rep.accepted_mutations, rep.cost_micro_usd, now_ms())
                true
            }
            Err(re) {
                failure_phase = "refinery_timeout"
                rep.error_msg = re
                false
            }
        }
        if deadline_expired(merge_deadline_ms) {
            rep.status = "hard_timeout"
            failure_phase = "hard_timeout"
            rep.error_msg = "hard_timeout before integration"
        } else if ref_acquired and already_poisoned {
            failure_phase = "refinery_poisoned"
            if rep.error_msg == "" {
                rep.error_msg = f"refinery_poisoned: {poison_why}"
            }
        } else if ref_acquired and ready_to_merge {
            if oracle_cmd.trim() == "" {
                let build_permit: Result<i64, str> = if verify_cmd.trim() != "" {
                    acquire_build_before_deadline(coord, merge_deadline_ms)
                } else {
                    Ok(0)
                }
                match build_permit {
                    Ok(wait_ms) => verify_wait_ms = wait_ms
                    Err(_) {}
                }
                let tm0 = now_ms()
                let iso_res = integrate_without_oracle_deadline(repo_dir, base_branch, submitted_commit, task.id, verify_cmd, task.owned_files, merge_deadline_ms)
                let iso_dur = max(now_ms() - tm0, 0)
                if verify_cmd.trim() != "" and build_permit.is_ok() {
                    coord_release_build(coord)
                }
                merge_ms = iso_dur
                rep.preserved_worktree = iso_res.preserved_worktree
                promotion_timeout_phase = iso_res.timeout_phase
                merge_timed_out = merge_timed_out or iso_res.timed_out
                retain_integration = retain_integration or iso_res.retain
                if iso_res.phase == "" {
                    merge_ok = true
                    rep.error_msg = append_report_note(rep.error_msg, iso_res.detail)
                } else {
                    failure_phase = iso_res.phase
                    rep.error_msg = iso_res.detail
                    conflicts = iso_res.conflicts
                }
            } else {
                let tm0 = now_ms()
                let worktree_res = create_integration_worktree_before_deadline(repo_dir, base_branch, sanitize_id(task.id), merge_deadline_ms)
                match worktree_res {
                    Err(failure) {
                        merge_ms = max(now_ms() - tm0, 0)
                        let timed_out = failure.detail.starts_with("hard_timeout") or deadline_expired(merge_deadline_ms)
                        merge_timed_out = merge_timed_out or timed_out
                        failure_phase = if timed_out { "hard_timeout" } else { "integration_worktree_error" }
                        rep.error_msg = append_report_note(failure.detail, failure.recovery_note)
                        rep.preserved_worktree = failure.preserved_worktree
                    }
                    Ok(iw) {
                        let wp = iw.worktree_path
                        match git_before_deadline(wp, ["-c", "user.name=mage", "-c", "user.email=mage@local", "merge", "--no-ff", "--no-edit", submitted_commit], 30000, merge_deadline_ms) {
                            Err(e) {
                                merge_ms = max(now_ms() - tm0, 0)
                                failure_phase = "merge_exec_error"
                                rep.error_msg = f"git merge error: {e}"
                            }
                            Ok(m_tup) {
                                merge_ms = max(now_ms() - tm0, 0)
                                let (m_rc, m_out, m_err) = m_tup
                                if m_rc != 0 {
                                    conflicts = 1
                                    failure_phase = "merge_conflict"
                                    rep.error_msg = f"merge_conflict: {m_out.trim()} {m_err.trim()}"
                                } else {
                                    let (ev_h_rc, ev_h_out, ev_h_err) = match git_before_deadline(wp, ["rev-parse", "HEAD"], 10000, merge_deadline_ms) {
                                        Ok(t) => t
                                        Err(e) => (-1, "", e)
                                    }
                                    let (ev_t_rc, ev_t_out, ev_t_err) = match git_before_deadline(wp, ["rev-parse", "HEAD^{tree}"], 10000, merge_deadline_ms) {
                                        Ok(t) => t
                                        Err(e) => (-1, "", e)
                                    }
                                    let evaluated_sha = if ev_h_rc == 0 { ev_h_out.trim() } else { "" }
                                    let evaluated_tree = if ev_t_rc == 0 { ev_t_out.trim() } else { "" }
                                    if evaluated_sha == "" or evaluated_tree == "" {
                                        failure_phase = "rev_parse"
                                        rep.error_msg = f"failed to capture evaluated commit: {ev_h_err.trim()} {ev_t_err.trim()}"
                                    } else {
                                        match rf_prepare_verification(iw, evaluated_sha, evaluated_tree, merge_deadline_ms) {
                                            Err(e) {
                                                failure_phase = "verification_policy"
                                                rep.error_msg = e
                                            }
                                            Ok(policy) {
                                                let mut verify_passed = true
                                                if verify_cmd.trim() != "" {
                                                    let mut v_res: Result<(i64, str, str), str> = Err("hard_timeout")
                                                    match acquire_build_before_deadline(coord, merge_deadline_ms) {
                                                        Err(e) => v_res = Err(e)
                                                        Ok(wait_ms) {
                                                            verify_wait_ms = wait_ms
                                                            let tv0 = now_ms()
                                                            v_res = exec_verifier_deadline(wp, verify_cmd, 60000, merge_deadline_ms)
                                                            verify_ms = max(now_ms() - tv0, 0)
                                                            coord_release_build(coord)
                                                        }
                                                    }
                                                    match v_res {
                                                        Ok(v_tup) {
                                                            let (v_rc, v_out, v_err) = v_tup
                                                            if v_rc != 0 {
                                                                verify_passed = false
                                                                failure_phase = "verify_failed"
                                                                let detail = if v_err.trim() != "" { v_err.trim() } else { v_out.trim() }
                                                                let clipped = if detail.len() > 300 { detail[..300] } else { detail }
                                                                rep.error_msg = f"verify_failed (rc={v_rc}): {clipped}"
                                                            }
                                                        }
                                                        Err(e) {
                                                            verify_passed = false
                                                            failure_phase = "verify_error"
                                                            rep.error_msg = f"verify_error: {e}"
                                                        }
                                                    }
                                                }
                                                if verify_passed and not deadline_expired(merge_deadline_ms) {
                                                    match check_integration_worktree_clean_before_deadline(wp, merge_deadline_ms) {
                                                        Ok(_) {}
                                                        Err(de) {
                                                            verify_passed = false
                                                            failure_phase = "dirty_after_verify"
                                                            rep.error_msg = de
                                                        }
                                                    }
                                                }
                                                if verify_passed and not deadline_expired(merge_deadline_ms) {
                                                    match verify_branch_owned_files_before_deadline(wp, iw.base_sha, evaluated_sha, task.owned_files, merge_deadline_ms) {
                                                        Ok(_) {}
                                                        Err(oe) {
                                                            verify_passed = false
                                                            failure_phase = "ownership_violation"
                                                            rep.error_msg = oe
                                                        }
                                                    }
                                                }
                                                if verify_passed {
                                                    match rf_revalidate_verification(policy, merge_deadline_ms) {
                                                        Ok(_) {}
                                                        Err(e) {
                                                            verify_passed = false
                                                            failure_phase = "verification_policy"
                                                            rep.error_msg = e
                                                        }
                                                    }
                                                }
                                                if verify_passed and not deadline_expired(merge_deadline_ms) {
                                                    let mut prev_or = empty_oracle_report()
                                                    lock oracle_mu as cur_or {
                                                        prev_or = cur_or
                                                    }
                                                    match run_oracle_cmd(wp, oracle_cmd, coord, merge_deadline_ms) {
                                                        Err(oerr) {
                                                            failure_phase = "oracle_error"
                                                            rep.error_msg = oerr
                                                        }
                                                        Ok(otup) {
                                                            let (new_or, o_dur) = otup
                                                            verify_ms = verify_ms + o_dur
                                                            let regressed = compute_effective_regressions(prev_or, new_or)
                                                            let accepted = oracle_accept_merge(
                                                                max(prev_or.score, 0),
                                                                max(new_or.score, 0),
                                                                max(prev_or.total, 0),
                                                                max(new_or.total, 0),
                                                                max(prev_or.zero_loss, 0),
                                                                max(new_or.zero_loss, 0),
                                                                max(prev_or.holdout_score, 0),
                                                                max(new_or.holdout_score, 0),
                                                                max(prev_or.holdout_total, 0),
                                                                max(new_or.holdout_total, 0),
                                                                max(regressed, 0)
                                                            )
                                                            trace_emit_oracle_eval(
                                                                trace_handle,
                                                                task.id,
                                                                wave,
                                                                new_or.score,
                                                                new_or.total,
                                                                new_or.holdout_score,
                                                                new_or.holdout_total,
                                                                new_or.zero_loss,
                                                                regressed,
                                                                accepted,
                                                                o_dur
                                                            )
                                                            if deadline_expired(merge_deadline_ms) {
                                                                failure_phase = "hard_timeout"
                                                            } else if accepted {
                                                                match promote_before_deadline(iw, policy, merge_deadline_ms) {
                                                                    Ok(_) {
                                                                        lock oracle_mu as mut cur_or {
                                                                            cur_or = new_or
                                                                        }
                                                                        merge_ok = true
                                                                    }
                                                                    Err(promotion) {
                                                                        let pe = promotion.detail
                                                                        promotion_timeout_phase = promotion.timeout_phase
                                                                        merge_timed_out = merge_timed_out or promotion.timeout_phase != ""
                                                                        retain_integration = retain_integration or promotion.retain
                                                                        if promotion.completed {
                                                                            merge_ok = true
                                                                            lock oracle_mu as mut cur_or {
                                                                                cur_or = new_or
                                                                            }
                                                                        } else if pe.starts_with("dirty_after_verify") {
                                                                            failure_phase = "dirty_after_verify"
                                                                        } else if pe.starts_with("base_dirty") {
                                                                            failure_phase = "base_dirty"
                                                                        } else if pe.starts_with("base_moved") {
                                                                            failure_phase = "base_moved"
                                                                        } else {
                                                                            failure_phase = if promotion.timeout_phase != "" { "hard_timeout" } else { "base_advance" }
                                                                        }
                                                                        rep.error_msg = pe
                                                                    }
                                                                }
                                                            } else {
                                                                failure_phase = "oracle_rejected"
                                                                let why = if new_or.total < prev_or.total or new_or.holdout_total < prev_or.holdout_total {
                                                                    f"denominator_shrunk: total={prev_or.total}->{new_or.total} holdout_total={prev_or.holdout_total}->{new_or.holdout_total}"
                                                                } else if regressed > 0 {
                                                                    f"regression_detected: regressed={regressed} score={prev_or.score}->{new_or.score}"
                                                                } else if new_or.holdout_score < prev_or.holdout_score {
                                                                    f"holdout_regressed: {prev_or.holdout_score}->{new_or.holdout_score}"
                                                                } else {
                                                                    f"no_monotonic_improvement: score={prev_or.score}->{new_or.score} zero_loss={prev_or.zero_loss}->{new_or.zero_loss}"
                                                                }
                                                                rep.error_msg = f"oracle_rejected: {why}"
                                                                trace_emit_oracle_rejected(
                                                                    trace_handle,
                                                                    task.id,
                                                                    worker_id,
                                                                    wave,
                                                                    prev_or.score,
                                                                    new_or.score,
                                                                    prev_or.holdout_score,
                                                                    new_or.holdout_score,
                                                                    regressed,
                                                                    why,
                                                                    branch,
                                                                    wt_path
                                                                )
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                        let (fin_note, integration_path, fin_timed_out) = integration_finish(iw, retain_integration, merge_deadline_ms)
                        rep.preserved_worktree = integration_path
                        merge_timed_out = merge_timed_out or fin_timed_out
                        rep.error_msg = append_report_note(rep.error_msg, fin_note)
                    }
                }
            }
        }

        let mut preserved_branch = ""
        let mut preserved_worktree = rep.preserved_worktree
        if merge_ok {
            let cl_t0 = now_ms()
            let (cleanup_note, surviving_path, cleanup_timed_out) = if merge_timed_out or retain_integration {
                retain_worktree(repo_dir, wt_path, branch, f"branch={branch} worktree")
            } else {
                cleanup_worker_worktree_result(repo_dir, wt_path, branch, wt_owned_by_mage, resumed_from != "", pre_existing_mage_files, runtime_files, merge_deadline_ms)
            }
            merge_timed_out = merge_timed_out or cleanup_timed_out
            if cleanup_note != "" {
                preserved_branch = branch
                if surviving_path != "" { preserved_worktree = surviving_path }
                rep.error_msg = append_report_note(rep.error_msg, cleanup_note)
            }
            let cl_t1 = now_ms()
            trace_emit_worktree_op(trace_handle, task.id, worker_id, "cleanup", cl_t0, cl_t1, max(cl_t1 - cl_t0, 0), cleanup_note == "", cleanup_note)
        }
        if rep.status == "hard_timeout" or deadline_expired(merge_deadline_ms) or failure_phase == "hard_timeout" or merge_timed_out {
            rep.status = "hard_timeout"
            failure_phase = "hard_timeout"
            if promotion_timeout_phase == "" {
                let timeout_phase = if merge_ok { "hard_timeout after promotion" } else { "hard_timeout before promotion" }
                if not rep.error_msg.starts_with(timeout_phase) {
                    rep.error_msg = append_report_note(timeout_phase, rep.error_msg)
                }
            }
        }
        if not merge_ok and fs_is_dir(wt_path) {
            preserved_branch = branch
            preserved_worktree = wt_path
            write_preserved_error_summary(wt_path, task.id, worker_id, branch, rep.status, failure_phase, rep.error_msg)
            rep.error_msg = append_report_note(rep.error_msg, cleanup_preserved_note(f"branch={branch} worktree", wt_path, ""))
        } else if not merge_ok {
            let (note, preserved) = missing_worktree_recovery(repo_dir, wt_path, branch, f"branch={branch} worktree")
            if preserved != "" {
                preserved_branch = branch
                preserved_worktree = preserved
            }
            rep.error_msg = append_report_note(rep.error_msg, note)
        }

        let ref_t1 = now_ms()
        if ref_acquired {
            if retain_integration and not merge_ok {
                coord_mark_refinery_poisoned(coord, rep.error_msg)
                trace_mark_refinery_poisoned(trace_handle)
            }
            coord_release_refinery(coord, merge_ok)
        }
        watchdog_record_task_finish(wd, worker_id, merge_ok, ref_t1)

        trace_emit_refinery_merge(
            trace_handle,
            worker_id,
            task.id,
            ref_t0,
            ref_t1,
            ref_wait_ms,
            verify_wait_ms,
            merge_ms,
            verify_ms,
            rollback_ms,
            conflicts,
            failure_phase,
            preserved_branch,
            preserved_worktree,
            merge_ok
        )

        rep.merge_ok = merge_ok
        rep.conflicts = conflicts
        rep.failure_phase = failure_phase
        rep.promotion_uncertain = retain_integration and not merge_ok
        rep.preserved_branch = preserved_branch
        rep.preserved_worktree = preserved_worktree
        coord_release_worker(coord)
        send(report_ch, rep)
    }

    let mut all_done = false
    lock rem_workers_mu as mut rem {
        rem = rem - 1
        if rem <= 0 {
            all_done = true
        }
    }
    if all_done {
        watchdog_mark_done(wd)
    }
}

priv fn parse_usd_to_micro(raw: str) -> Result<i64, str> {
    return parse_budget_usd_to_micro(raw)
}

fn cmd_team(argv: [str]) -> Result<i64, str> needs { io, fs, net, exec, env, clock, async, rand } {
    let hard_timeout_ms = configured_hard_timeout_ms()
    let run_deadline_ms = if hard_timeout_ms > 0 { now_ms() + hard_timeout_ms } else { 0 }
    let mut recipe_path = ""
    let mut api_url = "https://openrouter.ai/api/v1/chat/completions"
    let mut api_key = ""
    let mut cli_model = ""
    let mut cli_workers: i64 = 0
    let mut cli_max_provider: i64 = 0
    let mut cli_max_builds: i64 = 0
    let mut cli_budget_micro: i64 = -1
    let mut cli_max_turns: i64 = -1
    let mut cli_max_tokens: i64 = 0
    let mut cli_verify_cmd = ""
    let mut cli_peer_review = false
    let mut cli_watchdog_ms: i64 = 0
    let mut cli_budget_wait_ms: i64 = 0
    let mut cli_provider_ignore: [str] = []
    let mut cli_resume_worktree = ""
    let mut cli_extra_turns: i64 = 0
    let mut trace_path = ""
    let mut cli_read_roots: [str] = []

    let mut i: i64 = 1
    while i < argv.len() {
        let flag = argv[i]
        if flag == "--peer-review" {
            cli_peer_review = true
            i += 1
            continue
        }
        if i + 1 >= argv.len() {
            return Err(f"missing value for flag: {flag}")
        }
        let val = argv[i + 1]
        if flag == "--recipe" or flag == "--tasks-file" {
            recipe_path = val
        } else if flag == "--api-url" {
            api_url = val
        } else if flag == "--api-key" {
            api_key = val
        } else if flag == "--api-key-file" {
            api_key = fs_read_text(val)?.trim()
        } else if flag == "--model" {
            cli_model = val
        } else if flag == "--workers" {
            cli_workers = match val.parse_i64() { Some(n) => n, None => return Err("invalid --workers") }
        } else if flag == "--max-provider" {
            cli_max_provider = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-provider") }
        } else if flag == "--max-builds" {
            cli_max_builds = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-builds") }
        } else if flag == "--budget-micro-usd" {
            cli_budget_micro = match val.parse_i64() { Some(n) => n, None => return Err("invalid --budget-micro-usd") }
            if not budget_cap_is_valid(cli_budget_micro) { return Err("invalid --budget-micro-usd") }
        } else if flag == "--budget-usd" {
            cli_budget_micro = parse_usd_to_micro(val)?
        } else if flag == "--budget-wait-ms" {
            cli_budget_wait_ms = match val.parse_i64() { Some(n) => n, None => return Err("invalid --budget-wait-ms") }
        } else if flag == "--max-turns" {
            cli_max_turns = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-turns") }
        } else if flag == "--max-tokens" {
            cli_max_tokens = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-tokens") }
            if cli_max_tokens <= 0 {
                return Err("invalid --max-tokens")
            }
        } else if flag == "--verify-cmd" {
            cli_verify_cmd = val
        } else if flag == "--watchdog-ms" {
            cli_watchdog_ms = match val.parse_i64() { Some(n) => n, None => return Err("invalid --watchdog-ms") }
        } else if flag == "--provider-ignore" {
            cli_provider_ignore = merge_str_lists(cli_provider_ignore, parse_csv_list(val))
        } else if flag == "--resume-worktree" {
            cli_resume_worktree = val
        } else if flag == "--extra-turns" {
            cli_extra_turns = match val.parse_i64() { Some(n) => n, None => return Err("invalid --extra-turns") }
        } else if flag == "--read-root" {
            cli_read_roots = merge_str_lists(cli_read_roots, [val])
        } else if flag == "--trace" {
            trace_path = val
        } else {
            return Err(f"unknown flag for team: {flag}")
        }
        i += 2
    }

    if recipe_path == "" {
        return Err("usage: mage team --recipe <path.json> [--api-url <url>] [--api-key-file <path>] [--model <m>] [--workers N] [--max-provider N] [--max-builds N] [--max-tokens N] [--budget-micro-usd N | --budget-usd 0.05] [--budget-wait-ms 30000] [--watchdog-ms 15000] [--provider-ignore A,B] [--peer-review] [--resume-worktree <path>] [--extra-turns N] [--trace <path.jsonl>]")
    }

    let raw_recipe = fs_read_text(recipe_path)?
    let recipe = parse_team_recipe(raw_recipe)?

    let max_workers = if cli_workers > 0 { cli_workers } else { recipe.max_workers }
    let mut scopes: [DelegateSpec] = []
    for t in recipe.tasks {
        scopes.push(DelegateSpec(task_id: t.id, role: t.role, prompt: t.prompt, owned_files: t.owned_files, depends_on: []))
    }
    validate_task_assignments(scopes, max_workers > 1 and scopes.len() > 1)?
    let max_provider = if cli_max_provider > 0 {
        cli_max_provider
    } else if recipe.max_provider_inflight > 0 {
        recipe.max_provider_inflight
    } else {
        max_workers
    }
    let max_builds = if cli_max_builds > 0 { cli_max_builds } else { recipe.max_build_permits }
    let budget_micro = if cli_budget_micro >= 0 { cli_budget_micro } else { recipe.budget_micro_usd }
    let max_turns_per_worker = if cli_max_turns >= 0 { cli_max_turns } else { max(recipe.max_turns_per_worker, 0) }
    let eff_max_tokens = if cli_max_tokens > 0 {
        cli_max_tokens
    } else if recipe.max_tokens > 0 {
        recipe.max_tokens
    } else {
        16384
    }
    let proj_cfg = load_mage_config_with_user(recipe.repo_dir, "")?
    let cli_v = cli_verify_cmd.trim()
    let recipe_v = recipe.verify_cmd.trim()
    let project_v = proj_cfg.default_verify_cmd.trim()
    let verify_cmd = if cli_v != "" { cli_v } else if recipe_v != "" { recipe_v } else if project_v != "" { project_v } else { auto_detect_verify_cmd(recipe.repo_dir) }
    if verify_cmd == "" and not recipe.allow_unverified {
        return Err("team: no verification plan; set allow_unverified to opt in")
    }
    let peer_review_enabled = cli_peer_review or recipe.peer_review
    let eff_watchdog_ms = if cli_watchdog_ms > 0 { cli_watchdog_ms } else if recipe.watchdog_ms > 0 { recipe.watchdog_ms } else { 15000 }
    let eff_budget_wait_ms = if cli_budget_wait_ms > 0 { cli_budget_wait_ms } else if recipe.budget_wait_timeout_ms > 0 { recipe.budget_wait_timeout_ms } else { 30000 }
    let eff_provider_ignore = merge_str_lists(recipe.provider_ignore, cli_provider_ignore)
    let eff_resume_root = if cli_resume_worktree != "" { cli_resume_worktree } else { recipe.resume_worktree }
    let eff_extra_turns = if cli_extra_turns > 0 { cli_extra_turns } else { recipe.extra_turns }
    if eff_resume_root != "" and recipe.tasks.len() > 1 {
        let resume_name = path_basename(eff_resume_root)
        let mut matched = false
        for t in recipe.tasks {
            if t.resume_worktree == "" and (effective_task_id(t.id) == resume_name or t.id == resume_name) {
                matched = true
            }
        }
        if not matched { return Err("resume worktree does not match a team task") }
    }
    let recipe_read_roots = parse_json_str_list(raw_recipe, "read_roots")
    let eff_read_roots = collect_read_roots(cli_read_roots, recipe_read_roots, recipe.repo_dir)

    let (base_branch, base_sha) = configure_repo_magic_merge(recipe.repo_dir, run_deadline_ms)?

    let stamp = now_ms()
    let run_id = f"team_{stamp}"
    let wt_root = f"/tmp/mage_wt_{stamp}_{rand_u64()}"
    fs_mkdir_all(wt_root)?
    let _ = fs_chmod(wt_root, 448)

    let total_tasks = recipe.tasks.len()
    let num_workers = min(max_workers, total_tasks)
    let max_total_turns = if max_turns_per_worker <= 0 {
        1000000
    } else {
        max(max(total_tasks, max_workers) * (max_turns_per_worker + max(eff_extra_turns, 0) + 6) * 2, 1)
    }

    let coord = coordinator_new(budget_micro, max_total_turns, max_workers, max_provider, max_builds)?
    let wd = watchdog_new(stamp, total_tasks, eff_provider_ignore, 90000, 180000)
    let oracle_mu = Mutex.new(empty_oracle_report())
    let wt_setup_mu = Mutex.new(0)
    let rem_workers_mu = Mutex.new(num_workers)
    let trace_handle = trace_new_with_run_id(trace_path, run_id, stamp)?

    let task_ch: Channel<Option<WorkerJob>> = chan(total_tasks + num_workers + 1)
    let report_ch: Channel<WorkerTaskReport> = chan(total_tasks + 1)

    let res_base = if eff_resume_root != "" { path_basename(eff_resume_root) } else { "" }
    for t in recipe.tasks {
        let m = resolve_task_model(recipe.roles, t.role, cli_model)
        let mut t_resume = t.resume_worktree
        if t_resume == "" and eff_resume_root != "" {
            if total_tasks == 1 or sanitize_id(t.id) == res_base or t.id == res_base {
                t_resume = eff_resume_root
            }
        }
        let t_extra = if t.extra_turns > 0 { t.extra_turns } else { eff_extra_turns }
        send(task_ch, Some(WorkerJob(
            task: QueuedTeamTask(
                id: t.id,
                role: t.role,
                model: m,
                prompt: t.prompt,
                owned_files: t.owned_files,
                allow_noop: t.allow_noop
            ),
            resume_worktree: t_resume,
            extra_turns: t_extra,
            contract_summary: t.prompt,
            allow_contract_edit: true,
            read_roots: eff_read_roots
        )))
    }
    let mut s_i: i64 = 0
    while s_i < num_workers {
        send(task_ch, None)
        s_i += 1
    }

    let team_route = default_single_route(api_url, "", cli_model)
    scope {
        spawn watchdog_ticker_loop(wd, trace_handle, eff_watchdog_ms)
        let mut w_i: i64 = 0
        while w_i < num_workers {
            spawn team_worker_loop(
                w_i + 1,
                stamp,
                recipe.repo_dir,
                wt_root,
                base_branch,
                base_sha,
                api_url,
                api_key,
                team_route,
                team_route,
                false,
                max_turns_per_worker,
                eff_max_tokens,
                eff_budget_wait_ms,
                verify_cmd,
                peer_review_enabled,
                "",
                0,
                run_deadline_ms,
                coord,
                wd,
                oracle_mu,
                wt_setup_mu,
                rem_workers_mu,
                trace_handle,
                task_ch,
                report_ch
            )
            w_i += 1
        }
    }
    watchdog_mark_done(wd)

    let mut reports: [WorkerTaskReport] = []
    let mut merged: i64 = 0
    let mut failed: i64 = 0
    let mut preserved_count: i64 = 0
    let mut had_timeout = false
    let mut r_i: i64 = 0
    while r_i < total_tasks {
        let rep = recv(report_ch)
        if rep.failure_phase == "hard_timeout" { had_timeout = true }
        if rep.merge_ok {
            merged += 1
        } else {
            failed += 1
        }
        if rep.preserved_worktree.starts_with(f"{wt_root}/") {
            preserved_count += 1
        }
        reports.push(rep)
        r_i += 1
    }

    let preserved_root = finish_worktree_root(wt_root, preserved_count, run_deadline_ms)

    let run_sum = trace_emit_summary(trace_handle, num_workers)
    let team_flush_rc = trace_flush(trace_handle)
    let team_trace_ok = team_flush_rc >= 0
    let snap = coord_snapshot(coord)
    let wd_snap = watchdog_tick_scan(wd, now_ms(), run_sum.total_cost_micro_usd)
    let timed_out = had_timeout or deadline_expired(run_deadline_ms)
    let summary = TeamRunSummary(
        ok: failed == 0 and merged == total_tasks and not timed_out and not snap.refinery_poisoned and team_trace_ok,
        run_id: run_id,
        repo_dir: recipe.repo_dir,
        base_branch: base_branch,
        workers: num_workers,
        max_provider_inflight: max_provider,
        max_build_permits: max_builds,
        tasks_total: total_tasks,
        tasks_merged: merged,
        tasks_failed: failed,
        trt_ms: run_sum.trt_ms,
        sum_worker_llm_ms: run_sum.sum_worker_llm_ms,
        sum_worker_wall_ms: run_sum.sum_worker_wall_ms,
        concurrency_factor: run_sum.concurrency_factor,
        avg_cache_hit_pct: run_sum.avg_cache_hit_pct,
        avg_decode_tps: run_sum.avg_decode_tps,
        total_cost_micro_usd: run_sum.total_cost_micro_usd,
        overrun_micro_usd: snap.overrun_units,
        forfeited_micro_usd: snap.total_forfeited_units,
        remaining_budget_micro_usd: snap.remaining_units,
        refinery_poisoned: snap.refinery_poisoned,
        peer_review_enabled: peer_review_enabled,
        excluded_providers: wd_snap.excluded_providers,
        watchdog_alerts: wd_snap.total_alerts,
        preserved_worktrees_root: preserved_root,
        trace_path: trace_path,
        reports: reports
    )
    print(json_encode(summary))
    if not summary.ok {
        if timed_out { return Err("hard_timeout: team run did not finish within the run-wide deadline") }
        if not team_trace_ok {
            return Err("trace_flush_failed: failed to persist team summary trace")
        }
        return Err(f"team run finished with {failed} failed tasks")
    }
    return Ok(0)
}

fn run_repair_core_with_routes(
    repo_dir: str,
    oracle_cmd: str,
    worker_route: ModelRoute,
    reviewer_route: ModelRoute,
    api_key: str,
    max_waves: i64,
    max_workers: i64,
    max_provider: i64,
    max_builds: i64,
    max_turns: i64,
    max_tokens: i64,
    budget_micro: i64,
    budget_wait_ms: i64,
    peer_review_enabled: bool,
    watchdog_ms: i64,
    provider_ignore: [str],
    verify_cmd: str,
    trace_path: str
) -> Result<RepairRunSummary, str> needs { io, fs, net, exec, env, clock, async, rand } {
    return run_repair_core_with_routes_deadline(repo_dir, oracle_cmd, worker_route, reviewer_route, api_key, max_waves, max_workers, max_provider, max_builds, max_turns, max_tokens, budget_micro, budget_wait_ms, peer_review_enabled, watchdog_ms, provider_ignore, verify_cmd, trace_path, configured_run_deadline_ms())
}

priv fn run_repair_core_with_routes_deadline(
    repo_dir: str,
    oracle_cmd: str,
    worker_route: ModelRoute,
    reviewer_route: ModelRoute,
    api_key: str,
    max_waves: i64,
    max_workers: i64,
    max_provider: i64,
    max_builds: i64,
    max_turns: i64,
    max_tokens: i64,
    budget_micro: i64,
    budget_wait_ms: i64,
    peer_review_enabled: bool,
    watchdog_ms: i64,
    provider_ignore: [str],
    verify_cmd: str,
    trace_path: str,
    run_deadline_ms: i64
) -> Result<RepairRunSummary, str> needs { io, fs, net, exec, env, clock, async, rand } {
    let eff_max_turns = repair_effective_max_turns(max_waves, max_workers, max_turns)?

    let api_url = worker_route.base_url
    let model = worker_route.model
    let eff_provider = if max_provider > 0 { max_provider } else { max_workers }
    let eff_builds = if max_builds > 0 { max_builds } else { 2 }
    if oracle_cmd.trim() == "" { return Err("repair requires an oracle command") }
    let eff_verify = if verify_cmd.trim() != "" { verify_cmd.trim() } else { auto_detect_verify_cmd(repo_dir) }

    let (base_branch, _) = configure_repo_magic_merge(repo_dir, run_deadline_ms)?

    let stamp = now_ms()
    let run_id = f"repair_{stamp}"
    let wt_root = f"/tmp/mage_repair_{stamp}_{rand_u64()}"

    let max_total_turns = repair_coord_turn_limit(max_waves, max_workers, eff_max_turns)
    let coord = coordinator_new(budget_micro, max_total_turns, max_workers, eff_provider, eff_builds)?
    let wd = watchdog_new(stamp, 0, provider_ignore, 90000, 180000)
    let trace_handle = trace_new_with_run_id(trace_path, run_id, stamp)?

    let (init_oracle, init_dur) = run_oracle_cmd(repo_dir, oracle_cmd, coord, run_deadline_ms)?
    fs_mkdir_all(wt_root)?
    fs_chmod(wt_root, 448)?
    trace_emit_oracle_eval(
        trace_handle,
        "wave_0_baseline",
        0,
        init_oracle.score,
        init_oracle.total,
        init_oracle.holdout_score,
        init_oracle.holdout_total,
        init_oracle.zero_loss,
        0,
        true,
        init_dur
    )

    let oracle_mu = Mutex.new(init_oracle)
    let mut current_oracle = init_oracle
    let mut waves_summaries: [RepairWaveSummary] = []
    let mut final_score_verified = true
    let mut waves_run: i64 = 0
    let mut stop_reason = "max_waves_reached"
    let mut total_preserved: i64 = 0
    let mut all_pricing_known = true
    let mut total_unknown_cost_turns: i64 = 0

    let mut wave: i64 = 1
    while wave <= max_waves {
        if deadline_expired(run_deadline_ms) {
            stop_reason = "hard_timeout"
            break
        }
        if oracle_is_complete(max(current_oracle.score, 0), max(current_oracle.total, 0), max(current_oracle.holdout_score, 0), max(current_oracle.holdout_total, 0)) {
            stop_reason = "oracle_100_pct"
            break
        }
        if current_oracle.total > 0 and current_oracle.score >= current_oracle.total and current_oracle.clusters.len() == 0 {
            if current_oracle.holdout_total > 0 and current_oracle.holdout_score < current_oracle.holdout_total {
                stop_reason = "holdout_incomplete"
            } else {
                stop_reason = "visible_100_pct"
            }
            break
        }
        if current_oracle.clusters.len() == 0 {
            stop_reason = "no_clusters_reported"
            break
        }
        let snap_pre = coord_snapshot(coord)
        if snap_pre.remaining_units <= 0 {
            stop_reason = "budget_exhausted"
            break
        }
        if snap_pre.refinery_poisoned {
            stop_reason = "refinery_poisoned"
            break
        }

        let (hd_rc, hd_out, hd_err) = match git_before_deadline(repo_dir, ["rev-parse", "HEAD"], 10000, run_deadline_ms) {
            Ok(v) => v
            Err(e) {
                if e != "hard_timeout" { return Err(e) }
                stop_reason = e
                break
            }
        }
        if hd_rc != 0 {
            return Err(f"repair: git rev-parse HEAD failed: {hd_err.trim()}")
        }
        let wave_base_sha = hd_out.trim()

        let mut raw_selected: [OracleCluster] = []
        let mut ci: i64 = 0
        while ci < current_oracle.clusters.len() and ci < max_workers {
            raw_selected.push(current_oracle.clusters[ci])
            ci += 1
        }
        let selected = filter_valid_clusters(enforce_single_contract_owner(raw_selected), false)
        let n_clusters = selected.len()
        if n_clusters == 0 {
            stop_reason = "no_valid_clusters"
            break
        }
        let num_workers = min(max_workers, n_clusters)

        let mut assignments: [DelegateSpec] = []
        for cl in selected {
            assignments.push(DelegateSpec(task_id: f"w{wave}_{cl.id}", role: "repair", prompt: cl.summary, owned_files: cl.files, depends_on: []))
        }
        validate_task_assignments(assignments, num_workers > 1)?
        waves_run = wave
        watchdog_reset_wave(wd, n_clusters)
        let wt_setup_mu = Mutex.new(0)
        let rem_workers_mu = Mutex.new(num_workers)
        let wave_wt_root = f"{wt_root}/wave_{wave}"
        fs_mkdir_all(wave_wt_root)?
        fs_chmod(wave_wt_root, 448)?

        let task_ch: Channel<Option<WorkerJob>> = chan(n_clusters + num_workers + 1)
        let report_ch: Channel<WorkerTaskReport> = chan(n_clusters + 1)

        for cl in selected {
            let prompt = build_repair_cluster_prompt(cl, wave, eff_verify)
            send(task_ch, Some(WorkerJob(
                task: QueuedTeamTask(
                    id: f"w{wave}_{cl.id}",
                    role: "repair",
                    model: model,
                    prompt: prompt,
                    owned_files: cl.files,
                    allow_noop: false
                ),
                resume_worktree: "",
                extra_turns: 0,
                contract_summary: f"Repair cluster {cl.id}: {cl.summary}",
                allow_contract_edit: cl.allow_contract_edit,
                read_roots: []
            )))
        }
        let mut si: i64 = 0
        while si < num_workers {
            send(task_ch, None)
            si += 1
        }

        let start_score = current_oracle.score
        let start_holdout = current_oracle.holdout_score

        scope {
            spawn watchdog_ticker_loop(wd, trace_handle, watchdog_ms)
            let mut wi: i64 = 0
            while wi < num_workers {
                spawn team_worker_loop(
                    wi + 1,
                    stamp + wave,
                    repo_dir,
                    wave_wt_root,
                    base_branch,
                    wave_base_sha,
                    api_url,
                    api_key,
                    worker_route,
                    reviewer_route,
                    true,
                    eff_max_turns,
                    max_tokens,
                    budget_wait_ms,
                    eff_verify,
                    peer_review_enabled,
                    oracle_cmd,
                    wave,
                    run_deadline_ms,
                    coord,
                    wd,
                    oracle_mu,
                    wt_setup_mu,
                    rem_workers_mu,
                    trace_handle,
                    task_ch,
                    report_ch
                )
                wi += 1
            }
        }
        watchdog_mark_done(wd)

        let mut wave_reports: [WorkerTaskReport] = []
        let mut wave_merged: i64 = 0
        let mut wave_failed: i64 = 0
        let mut wave_timed_out = false
        let mut ri: i64 = 0
        while ri < n_clusters {
            let rep = recv(report_ch)
            if rep.failure_phase == "hard_timeout" { wave_timed_out = true }
            if rep.promotion_uncertain {
                final_score_verified = false
            }
            if not rep.pricing_known {
                all_pricing_known = false
            }
            total_unknown_cost_turns += rep.unknown_cost_turns
            if rep.merge_ok {
                wave_merged += 1
            } else {
                wave_failed += 1
            }
            if rep.preserved_worktree.starts_with(f"{wt_root}/") {
                total_preserved += 1
            }
            wave_reports.push(rep)
            ri += 1
        }

        lock oracle_mu as cur_or {
            current_oracle = cur_or
        }

        remove_empty_worktree_root(wave_wt_root, run_deadline_ms)
        waves_summaries.push(RepairWaveSummary(
            wave: wave,
            start_score: start_score,
            end_score: if final_score_verified { current_oracle.score } else { -1 },
            total: current_oracle.total,
            start_holdout_score: start_holdout,
            end_holdout_score: if final_score_verified { current_oracle.holdout_score } else { -1 },
            holdout_total: current_oracle.holdout_total,
            clusters_attempted: n_clusters,
            merges_ok: wave_merged,
            merges_failed: wave_failed,
            reports: wave_reports
        ))

        if wave_timed_out or deadline_expired(run_deadline_ms) {
            stop_reason = "hard_timeout"
            break
        }
        if not final_score_verified {
            stop_reason = "promotion_uncertain"
            break
        }
        if oracle_is_complete(max(current_oracle.score, 0), max(current_oracle.total, 0), max(current_oracle.holdout_score, 0), max(current_oracle.holdout_total, 0)) {
            stop_reason = "oracle_100_pct"
            break
        }
        if current_oracle.total > 0 and current_oracle.score >= current_oracle.total and current_oracle.clusters.len() == 0 {
            if current_oracle.holdout_total > 0 and current_oracle.holdout_score < current_oracle.holdout_total {
                stop_reason = "holdout_incomplete"
            } else {
                stop_reason = "visible_100_pct"
            }
            break
        }
        if wave_merged == 0 {
            stop_reason = "zero_progress_wave"
            break
        }
        wave += 1
    }

    let preserved_root = finish_worktree_root(wt_root, total_preserved, run_deadline_ms)

    let run_sum = trace_emit_summary(trace_handle, max_workers)
    if trace_flush(trace_handle) < 0 {
        return Err("trace_flush_failed: failed to persist repair summary trace")
    }
    let snap = coord_snapshot(coord)
    let wd_snap = watchdog_tick_scan(wd, now_ms(), run_sum.total_cost_micro_usd)
    let is_complete = oracle_is_complete(
        max(current_oracle.score, 0),
        max(current_oracle.total, 0),
        max(current_oracle.holdout_score, 0),
        max(current_oracle.holdout_total, 0)
    )

    if deadline_expired(run_deadline_ms) { stop_reason = "hard_timeout" }
    return Ok(RepairRunSummary(
        ok: is_complete and final_score_verified and stop_reason != "hard_timeout" and not snap.refinery_poisoned,
        run_id: run_id,
        repo_dir: repo_dir,
        base_branch: base_branch,
        waves_run: waves_run,
        max_waves: max_waves,
        initial_score: init_oracle.score,
        final_score: if final_score_verified { current_oracle.score } else { -1 },
        final_score_verified: final_score_verified,
        total: current_oracle.total,
        initial_holdout_score: init_oracle.holdout_score,
        final_holdout_score: if final_score_verified { current_oracle.holdout_score } else { -1 },
        holdout_total: current_oracle.holdout_total,
        stop_reason: stop_reason,
        total_cost_micro_usd: run_sum.total_cost_micro_usd,
        overrun_micro_usd: snap.overrun_units,
        forfeited_micro_usd: snap.total_forfeited_units,
        remaining_budget_micro_usd: snap.remaining_units,
        refinery_poisoned: snap.refinery_poisoned,
        peer_review_enabled: peer_review_enabled,
        excluded_providers: wd_snap.excluded_providers,
        watchdog_alerts: wd_snap.total_alerts,
        preserved_worktrees_root: preserved_root,
        trace_path: trace_path,
        pricing_known: all_pricing_known,
        unknown_cost_turns: total_unknown_cost_turns,
        waves: waves_summaries
    ))
}

fn run_repair_core(
    repo_dir: str,
    oracle_cmd: str,
    api_url: str,
    api_key: str,
    model: str,
    max_waves: i64,
    max_workers: i64,
    max_provider: i64,
    max_builds: i64,
    max_turns: i64,
    max_tokens: i64,
    budget_micro: i64,
    budget_wait_ms: i64,
    peer_review_enabled: bool,
    watchdog_ms: i64,
    provider_ignore: [str],
    verify_cmd: str,
    trace_path: str
) -> Result<RepairRunSummary, str> needs { io, fs, net, exec, env, clock, async, rand } {
    return run_repair_core_deadline(repo_dir, oracle_cmd, api_url, api_key, model, max_waves, max_workers, max_provider, max_builds, max_turns, max_tokens, budget_micro, budget_wait_ms, peer_review_enabled, watchdog_ms, provider_ignore, verify_cmd, trace_path, configured_run_deadline_ms())
}

priv fn run_repair_core_deadline(
    repo_dir: str,
    oracle_cmd: str,
    api_url: str,
    api_key: str,
    model: str,
    max_waves: i64,
    max_workers: i64,
    max_provider: i64,
    max_builds: i64,
    max_turns: i64,
    max_tokens: i64,
    budget_micro: i64,
    budget_wait_ms: i64,
    peer_review_enabled: bool,
    watchdog_ms: i64,
    provider_ignore: [str],
    verify_cmd: str,
    trace_path: str,
    run_deadline_ms: i64
) -> Result<RepairRunSummary, str> needs { io, fs, net, exec, env, clock, async, rand } {
    let base_r = default_single_route(api_url, "", model)
    let worker_r = ModelRoute(
        name: base_r.name,
        protocol: base_r.protocol,
        provider: base_r.provider,
        model: model,
        base_url: api_url,
        api_key_env: base_r.api_key_env,
        billing_mode: base_r.billing_mode,
        cli_bin: base_r.cli_bin,
        max_tokens: if max_tokens > 0 { max_tokens } else { base_r.max_tokens },
        timeout_ms: base_r.timeout_ms
    )
    return run_repair_core_with_routes_deadline(
        repo_dir,
        oracle_cmd,
        worker_r,
        worker_r,
        api_key,
        max_waves,
        max_workers,
        max_provider,
        max_builds,
        max_turns,
        max_tokens,
        budget_micro,
        budget_wait_ms,
        peer_review_enabled,
        watchdog_ms,
        provider_ignore,
        verify_cmd,
        trace_path,
        run_deadline_ms
    )
}

priv fn cmd_repair(argv: [str]) -> Result<i64, str> needs { io, fs, net, exec, env, clock, async, rand } {
    let hard_timeout_ms = configured_hard_timeout_ms()
    let run_deadline_ms = if hard_timeout_ms > 0 { now_ms() + hard_timeout_ms } else { 0 }
    let mut repo_dir = ""
    let mut oracle_cmd = ""
    let mut api_url = "https://openrouter.ai/api/v1/chat/completions"
    let mut api_key = ""
    let mut model = ""
    let mut max_waves: i64 = 3
    let mut max_workers: i64 = 4
    let mut max_provider: i64 = 0
    let mut max_builds: i64 = 2
    let mut max_turns: i64 = 15
    let mut max_tokens: i64 = 16384
    let mut budget_micro: i64 = 500000
    let mut budget_wait_ms: i64 = 30000
    let mut peer_review_enabled = false
    let mut watchdog_ms: i64 = 15000
    let mut provider_ignore: [str] = []
    let mut verify_cmd = ""
    let mut trace_path = ""

    let mut i: i64 = 1
    while i < argv.len() {
        let flag = argv[i]
        if flag == "--peer-review" {
            peer_review_enabled = true
            i += 1
            continue
        }
        if i + 1 >= argv.len() {
            return Err(f"missing value for flag: {flag}")
        }
        let val = argv[i + 1]
        if flag == "--repo" {
            repo_dir = val
        } else if flag == "--oracle-cmd" or flag == "--oracle" {
            oracle_cmd = val
        } else if flag == "--api-url" {
            api_url = val
        } else if flag == "--api-key" {
            api_key = val
        } else if flag == "--api-key-file" {
            api_key = fs_read_text(val)?.trim()
        } else if flag == "--model" {
            model = val
        } else if flag == "--max-waves" {
            max_waves = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-waves") }
        } else if flag == "--workers" {
            max_workers = match val.parse_i64() { Some(n) => n, None => return Err("invalid --workers") }
        } else if flag == "--max-provider" {
            max_provider = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-provider") }
        } else if flag == "--max-builds" {
            max_builds = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-builds") }
        } else if flag == "--max-turns" {
            max_turns = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-turns") }
        } else if flag == "--max-tokens" {
            max_tokens = match val.parse_i64() { Some(n) => n, None => return Err("invalid --max-tokens") }
        } else if flag == "--budget-micro-usd" {
            budget_micro = match val.parse_i64() { Some(n) => n, None => return Err("invalid --budget-micro-usd") }
        } else if flag == "--budget-usd" {
            budget_micro = parse_usd_to_micro(val)?
        } else if flag == "--budget-wait-ms" {
            budget_wait_ms = match val.parse_i64() { Some(n) => n, None => return Err("invalid --budget-wait-ms") }
        } else if flag == "--watchdog-ms" {
            watchdog_ms = match val.parse_i64() { Some(n) => n, None => return Err("invalid --watchdog-ms") }
        } else if flag == "--provider-ignore" {
            provider_ignore = merge_str_lists(provider_ignore, parse_csv_list(val))
        } else if flag == "--verify-cmd" or flag == "--verify" {
            verify_cmd = val
        } else if flag == "--trace" {
            trace_path = val
        } else {
            return Err(f"unknown flag for repair: {flag}")
        }
        i += 2
    }

    if repo_dir == "" or oracle_cmd == "" or model == "" {
        return Err("usage: mage repair --repo <dir> --oracle-cmd \"<cmd>\" --api-url <url> --api-key-file <path> --model <m> [--max-waves 3] [--workers 4] [--max-turns 15] [--max-tokens 16384] [--budget-micro-usd N | --budget-usd 0.50] [--peer-review] [--watchdog-ms 15000] [--provider-ignore A,B] [--verify-cmd \"<cmd>\"] [--trace <path>]")
    }
    let project_cfg = load_mage_config_with_user(repo_dir, "")?
    let selected_verify = if verify_cmd.trim() != "" { verify_cmd } else { project_cfg.default_verify_cmd }
    let summary = run_repair_core_deadline(
        repo_dir,
        oracle_cmd,
        api_url,
        api_key,
        model,
        max_waves,
        max_workers,
        max_provider,
        max_builds,
        max_turns,
        max_tokens,
        budget_micro,
        budget_wait_ms,
        peer_review_enabled,
        watchdog_ms,
        provider_ignore,
        selected_verify,
        trace_path,
        run_deadline_ms
    )?
    print(json_encode(summary))
    if not summary.ok {
        if not summary.final_score_verified { return Err(f"repair finished with unverified checkout score stop_reason={summary.stop_reason}") }
        return Err(f"repair finished with score={summary.final_score}/{summary.total} holdout={summary.final_holdout_score}/{summary.holdout_total} stop_reason={summary.stop_reason}")
    }
    return Ok(0)
}

priv fn read_proc_rss_kb() -> (i64, str) needs { fs } {
    let text = match fs_read_text("/proc/self/status") {
        Ok(s) => s
        Err(_) => return (-1, "unavailable")
    }
    for line in text.lines() {
        if line.starts_with("VmRSS:") {
            let trimmed = line[6..].trim()
            let parts = trimmed.split(" ")
            let kb = parts[0].trim().to_int()
            return (kb, trimmed)
        }
    }
    return (-1, "not_found")
}

fn cmd_bench_mem() -> Result<i64, str> needs { io, fs } {
    let (rss_before_kb, rss_before_str) = read_proc_rss_kb()
    let target_sessions: i64 = 1000
    let t0 = clock_us()

    let mut sessions: [AgentSession] = []
    let mut i: i64 = 0
    while i < target_sessions {
        let b = match budget_new(500, 25) {
            Ok(v) => v
            Err(code) => return Err(budget_err_msg(code))
        }
        let s = AgentSession(
            id: i + 1,
            status: 1,
            budget: b,
            mailbox: [f"task: fix issue #{i} in workspace"],
            cursor: i * 4,
            recent_summaries: ["read src/lib.mg rev=a1b2c3d4e5f6", "tests green (12 passed)"],
            workdir: f"/workspace/repo_{i % 16}",
            model: "claude-sonnet-4-20250514",
            last_rev: "a1b2c3d4e5f6",
            failure_hashes: []
        )
        sessions.push(s)
        i += 1
    }

    let elapsed_us = clock_us() - t0
    let (rss_after_kb, rss_after_str) = read_proc_rss_kb()

    let mut checksum: i64 = 0
    for s in sessions {
        checksum += s.id + s.cursor + s.budget.cap_cents + s.mailbox.len() + s.recent_summaries.len()
    }

    let delta_kb = max(rss_after_kb - rss_before_kb, 0)
    let elapsed_ms = elapsed_us / 1000
    let bytes_per_session = if rss_after_kb > 0 { rss_after_kb * 1024 / target_sessions } else { 0 }

    print("mage bench-mem:")
    print(f"  sessions_allocated={sessions.len()}")
    print(f"  elapsed_us={elapsed_us} ({elapsed_ms} ms)")
    print(f"  vm_rss_before={rss_before_str} ({rss_before_kb} kB)")
    print(f"  vm_rss_after={rss_after_str} ({rss_after_kb} kB)")
    print(f"  vm_rss_delta_kb={delta_kb} kB")
    print(f"  total_rss_per_session_bytes={bytes_per_session}")
    print(f"  live_checksum={checksum}")
    return Ok(0)
}

priv fn mock_anthropic_server(srv: i64, report_ch: chan<str>) needs { net, async } {
    let mut observed_rev = ""
    let mut saw_cache_control = true
    let mut saw_stale_rejection = false
    let mut saw_cas_edit_ok = false
    let mut saw_output_truncation = false
    let mut turns_served: i64 = 0

    let mut turn: i64 = 1
    while turn <= 5 {
        let conn = match http_accept(srv) {
            Ok(c) => c
            Err(_) => break
        }
        let path = http_req_path(conn)
        if path == "/shutdown" {
            let _ = http_respond(conn, 200, "application/json", "{\"shutdown\":true}")
            break
        }
        let req_body = http_req_body(conn)
        turns_served += 1
        if not req_body.contains("cache_control") {
            saw_cache_control = false
        }

        let mut resp_json = ""
        if turn == 1 {
            resp_json = "{\"id\":\"msg_1\",\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"text\",\"text\":\"Reading app.txt to inspect current revision.\"},{\"type\":\"tool_use\",\"id\":\"toolu_1\",\"name\":\"read\",\"input\":{\"path\":\"app.txt\",\"start_line\":1,\"max_lines\":50}}],\"usage\":{\"input_tokens\":920,\"output_tokens\":65,\"cache_creation_input_tokens\":820,\"cache_read_input_tokens\":0}}"
        } else if turn == 2 {
            observed_rev = extract_rev_token(req_body)
            resp_json = "{\"id\":\"msg_2\",\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"text\",\"text\":\"Attempting edit with stale revision to verify CAS safety.\"},{\"type\":\"tool_use\",\"id\":\"toolu_2\",\"name\":\"edit\",\"input\":{\"path\":\"app.txt\",\"expected_rev\":\"000000000000\",\"old_text\":\"mode = \\\"debug\\\"\",\"new_text\":\"mode = \\\"release\\\"\"}}],\"usage\":{\"input_tokens\":180,\"output_tokens\":80,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":820}}"
        } else if turn == 3 {
            if req_body.contains("stale_revision") {
                saw_stale_rejection = true
            }
            resp_json = f"{{\"id\":\"msg_3\",\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{{\"type\":\"text\",\"text\":\"Retrying edit with current MVCC revision.\"}},{{\"type\":\"tool_use\",\"id\":\"toolu_3\",\"name\":\"edit\",\"input\":{{\"path\":\"app.txt\",\"expected_rev\":{json_escape(observed_rev)},\"old_text\":\"mode = \\\"debug\\\"\",\"new_text\":\"mode = \\\"release\\\"\"}}}}],\"usage\":{{\"input_tokens\":210,\"output_tokens\":85,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":1000}}}}"
        } else if turn == 4 {
            if req_body.contains("ok path=app.txt rev=") {
                saw_cas_edit_ok = true
            }
            let sh_script = "i=1; while [ $i -le 450 ]; do printf 'log_line_%04d: abcdefghijklmnopqrstuvwxyz0123456789abcdefghij\\n' $i; i=$((i+1)); done"
            resp_json = f"{{\"id\":\"msg_4\",\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{{\"type\":\"text\",\"text\":\"Running verbose command to verify 12k output truncation and spill artifact.\"}},{{\"type\":\"tool_use\",\"id\":\"toolu_4\",\"name\":\"run\",\"input\":{{\"cmd\":\"sh\",\"args\":[\"-c\",{json_escape(sh_script)}],\"timeout_ms\":15000}}}}],\"usage\":{{\"input_tokens\":240,\"output_tokens\":90,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":1210}}}}"
        } else {
            if req_body.contains("truncated=true") and req_body.contains("artifact=step_4_c0.log") {
                saw_output_truncation = true
            }
            resp_json = "{\"id\":\"msg_5\",\"type\":\"message\",\"role\":\"assistant\",\"stop_reason\":\"tool_use\",\"content\":[{\"type\":\"text\",\"text\":\"Inspecting spilled artifact lines 220-224 and submitting.\"},{\"type\":\"tool_use\",\"id\":\"toolu_5a\",\"name\":\"artifact\",\"input\":{\"artifact\":\"step_4_c0.log\",\"start_line\":220,\"max_lines\":5}},{\"type\":\"tool_use\",\"id\":\"toolu_5b\",\"name\":\"submit\",\"input\":{\"summary\":\"Updated app.txt mode to release with MVCC CAS, verified stale_revision rejection, 12k output truncation, and spilled artifact read.\"}}],\"usage\":{\"input_tokens\":310,\"output_tokens\":110,\"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":1450}}"
        }

        let _ = http_respond(conn, 200, "application/json", resp_json)
        turn += 1
    }

    let report = f"turns_served={turns_served} observed_rev={observed_rev} cache_control={saw_cache_control} stale_rejected={saw_stale_rejection} cas_edit_ok={saw_cas_edit_ok} output_truncated={saw_output_truncation}"
    send(report_ch, report)
}

fn cmd_demo_mock() -> Result<i64, str> needs { io, fs, net, exec, env, clock, async } {
    let stamp = now_ms()
    let workdir = f"/tmp/mage_demo_mock_{stamp}"
    fs_mkdir_all(workdir)?
    let initial_content = "target = mage\nversion = 1\nmode = \"debug\"\ngreeting = \"hello from mage\"\n"
    fs_write_text(f"{workdir}/app.txt", initial_content)?

    let srv = http_listen("127.0.0.1:0")?
    defer http_close(srv)
    let port = http_local_port(srv)?
    let api_url = f"http://127.0.0.1:{port}/v1/messages"
    let report_ch: chan<str> = chan(1)

    let mut loop_res: Result<RunResult, str> = Err("uninitialized")
    scope {
        spawn mock_anthropic_server(srv, report_ch)
        loop_res = run_agent_loop(
            api_url,
            "mock-key",
            "claude-sonnet-4-20250514",
            workdir,
            "Update mode in app.txt to release and verify logs.",
            100,
            10
        )
        match loop_res {
            Ok(r) {
                if r.turns < 5 {
                    let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
                }
            }
            Err(_) {
                let _ = http_get(f"http://127.0.0.1:{port}/shutdown")
            }
        }
    }

    let server_report = recv(report_ch)
    let r = loop_res?

    let final_file = fs_read_text(f"{workdir}/app.txt")?
    let final_rev = file_rev(final_file)
    let wal_entries = wal_read_all(r.wal_path)?
    let cp = load_checkpoint(r.checkpoint_path)?
    let spill_size = fs_stat_size(f"{workdir}/.mage/spill/step_4_c0.log")?

    let file_updated = final_file.contains("mode = \"release\"")
    let artifact_has_mid = r.last_artifact_preview.contains("log_line_0220:")
    let checks_ok = (r.status == "submitted" and r.turns == 5 and r.reserved_cents == 0 and wal_entries.len() == 5 and file_updated and spill_size > 25000 and artifact_has_mid and server_report.contains("stale_rejected=true") and server_report.contains("cas_edit_ok=true") and server_report.contains("output_truncated=true") and cp.turns_used == 5)

    print("mage demo-mock:")
    print(f"  workdir={workdir}")
    print(f"  mock_server: {server_report}")
    print(f"  status={r.status} turns={r.turns} cost_cents={r.cost_cents} remaining_cents={r.remaining_cents} reserved_cents={r.reserved_cents}")
    print(f"  tokens: in={r.input_tokens} out={r.output_tokens} cache_read={r.cache_read_tokens} cache_write={r.cache_write_tokens} cache_hit_pct={r.cache_hit_pct}%")
    print(f"  file_updated={file_updated} final_rev={final_rev}")
    print(f"  spill_log_bytes={spill_size} artifact_mid_line_ok={artifact_has_mid}")
    print(f"  wal_entries={wal_entries.len()} wal_path={r.wal_path}")
    print(f"  checkpoint_turns={cp.turns_used} checkpoint_spent_cents={cp.spent_cents}")
    print(f"  summary_json={json_encode(r)}")
    print(f"  all_checks_passed={checks_ok}")

    remove_dir_recursive(workdir)
    if not checks_ok {
        return Err("demo-mock verification failed")
    }
    return Ok(0)
}

fn cmd_run(argv: [str]) -> Result<i64, str> needs { io, fs, net, exec, env, clock, async } {
    let hard_timeout_ms = configured_hard_timeout_ms()
    let run_deadline_ms = if hard_timeout_ms > 0 { now_ms() + hard_timeout_ms } else { 0 }
    let mut api_url = "https://api.anthropic.com/v1/messages"
    let mut api_key = ""
    let mut model = "claude-sonnet-4-20250514"
    let mut workdir = "."
    let mut resume_worktree = ""
    let mut task = ""
    let mut budget_cents: i64 = 100
    let mut max_turns: i64 = 20
    let mut extra_turns: i64 = 0
    let mut budget_wait_ms: i64 = 30000
    let mut provider_ignore: [str] = []
    let mut trace_path = ""
    let mut cli_read_roots: [str] = []

    let mut i: i64 = 1
    while i < argv.len() {
        let flag = argv[i]
        if i + 1 >= argv.len() {
            return Err(f"missing value for flag: {flag}")
        }
        let val = argv[i + 1]
        if flag == "--api-url" {
            api_url = val
        } else if flag == "--api-key" {
            api_key = val
        } else if flag == "--api-key-file" {
            api_key = fs_read_text(val)?.trim()
        } else if flag == "--model" {
            model = val
        } else if flag == "--workdir" {
            workdir = val
        } else if flag == "--resume-worktree" {
            resume_worktree = val
        } else if flag == "--task" {
            task = val
        } else if flag == "--budget-cents" {
            budget_cents = match val.parse_i64() {
                Some(n) => n
                None => return Err("invalid --budget-cents")
            }
        } else if flag == "--budget-wait-ms" {
            budget_wait_ms = match val.parse_i64() {
                Some(n) => n
                None => return Err("invalid --budget-wait-ms")
            }
        } else if flag == "--max-turns" {
            max_turns = match val.parse_i64() {
                Some(n) => n
                None => return Err("invalid --max-turns")
            }
        } else if flag == "--extra-turns" {
            extra_turns = match val.parse_i64() {
                Some(n) => n
                None => return Err("invalid --extra-turns")
            }
        } else if flag == "--provider-ignore" {
            provider_ignore = merge_str_lists(provider_ignore, parse_csv_list(val))
        } else if flag == "--read-root" {
            cli_read_roots = merge_str_lists(cli_read_roots, [val])
        } else if flag == "--trace" {
            trace_path = val
        } else {
            return Err(f"unknown flag: {flag}")
        }
        i += 2
    }

    if resume_worktree != "" {
        workdir = resume_worktree
        if task.trim() == "" {
            match load_checkpoint(f"{workdir}/.mage/checkpoint.json") {
                Ok(cp) {
                    task = cp.task
                }
                Err(_) {}
            }
        }
        if extra_turns > 0 {
            max_turns = extra_turns
        }
    }

    if task.trim() == "" {
        return Err("usage: mage run --api-url <url> --api-key <key> --model <m> --workdir <dir> --task <prompt> [--resume-worktree <path>] [--extra-turns N] [--budget-cents 100] [--max-turns 20] [--provider-ignore A,B] [--trace <path.jsonl>]")
    }

    let eff_task = if resume_worktree != "" { task + build_resume_context(workdir) } else { task }
    let _ = save_read_roots(workdir, cli_read_roots)
    let t0 = now_ms()
    let budget_micro = max(budget_cents, 0) * 10000
    let coord = coordinator_new(budget_micro, coord_turn_limit_for_max_turns(max_turns, 2), 1, 1, 1)?
    let wd = watchdog_new(t0, 1, provider_ignore, 90000, 180000)
    let trace_handle = trace_new(trace_path, t0)?
    let no_owned: [str] = []
    let resolved_base_sha = resolve_repo_base_sha(workdir)
    let r = run_agent_worker_wd_deadline(
        "single",
        "worker-1",
        api_url,
        api_key,
        model,
        workdir,
        resolved_base_sha,
        no_owned,
        false,
        false,
        eff_task,
        max_turns,
        16384,
        budget_wait_ms,
        true,
        coord,
        wd,
        trace_handle,
        run_deadline_ms
    )?
    let _ = trace_emit_summary_outcome(trace_handle, 1, if r.status == "completed" or r.status == "submitted" { "ok" } else { "failed" })
    print(json_encode(r))
    if r.status != "completed" and r.status != "submitted" {
        return Ok(1)
    }
    return Ok(0)
}

priv fn route_canonical_messages_to_compact_json(msgs: [CanonicalMessage]) -> [str] {
    let mut out: [str] = []
    for m in msgs {
        if m.role == "tool" {
            out.push(make_openai_tool_result_message(m.tool_call_id, m.content))
        } else if m.role == "assistant" {
            let sb = StrBuf.new(256)
            sb.push("{\"role\":\"assistant\",\"content\":")
            sb.push(json_escape(m.content))
            if m.tool_calls.len() > 0 {
                sb.push(",\"tool_calls\":[")
                let mut i: i64 = 0
                while i < m.tool_calls.len() {
                    if i > 0 {
                        sb.push(",")
                    }
                    let tc = m.tool_calls[i]
                    sb.push(f"{{\"id\":{json_escape(tc.id)},\"type\":\"function\",\"function\":{{\"name\":{json_escape(tc.name)},\"arguments\":{json_escape(tc.input_json)}}}}}")
                    i += 1
                }
                sb.push("]")
            }
            if m.continuation.len() > 0 {
                sb.push(",\"continuation\":[")
                let mut ci: i64 = 0
                while ci < m.continuation.len() {
                    if ci > 0 {
                        sb.push(",")
                    }
                    sb.push(json_escape(m.continuation[ci]))
                    ci += 1
                }
                sb.push("]")
            }
            sb.push("}")
            out.push(sb.to_str())
        } else {
            out.push(make_user_text_message(m.content))
        }
    }
    return out
}

priv fn compact_json_to_canonical_messages(msgs_json: [str]) -> [CanonicalMessage] {
    let mut out: [CanonicalMessage] = []
    for raw in msgs_json {
        let role = parse_json_str_or(raw, "role", "user")
        if role == "tool" {
            let cid = parse_json_str_or(raw, "tool_call_id", "")
            let content = parse_json_str_or(raw, "content", "")
            out.push(CanonicalMessage(role: "tool", content: content, tool_call_id: cid, tool_calls: [], continuation: []))
        } else if role == "assistant" {
            let content = parse_json_str_or(raw, "content", "")
            let mut calls: [ToolCall] = []
            match json_get_raw(raw, "tool_calls") {
                Ok(tcs_raw) {
                    match json_array_items(tcs_raw) {
                        Ok(items) {
                            for it in items {
                                let id = parse_json_str_or(it, "id", "call_0")
                                let fobj = match json_get_raw(it, "function") {
                                    Ok(v) => v
                                    Err(_) => "{}"
                                }
                                let nm = parse_json_str_or(fobj, "name", "")
                                let args = parse_json_str_or(fobj, "arguments", "{}")
                                if nm != "" {
                                    calls.push(ToolCall(id: id, name: nm, input_json: args))
                                }
                            }
                        }
                        Err(_) {}
                    }
                }
                Err(_) {}
            }
            let cont = parse_json_str_list(raw, "continuation")
            out.push(CanonicalMessage(role: "assistant", content: content, tool_call_id: "", tool_calls: calls, continuation: cont))
        } else {
            let content = parse_json_str_or(raw, "content", raw)
            out.push(CanonicalMessage(role: "user", content: content, tool_call_id: "", tool_calls: [], continuation: []))
        }
    }
    return out
}

priv fn route_tools_with_delegate(allow_delegate: bool) -> [CanonicalToolSpec] {
    let mut tools = canonical_tool_specs()
    if allow_delegate {
        tools.push(CanonicalToolSpec(
            name: "delegate",
            description: "Escalate independent subtasks with disjoint owned_files into parallel git worktrees and isolated Refinery verification.",
            parameters_json: r#"{"type":"object","properties":{"tasks":{"type":"array","items":{"type":"object","properties":{"id":{"type":"string"},"prompt":{"type":"string"},"owned_files":{"type":"array","items":{"type":"string"}}},"required":["id","prompt","owned_files"]}}},"required":["tasks"]}"#
        ))
    }
    return tools
}

fn route_tools_with_extensions(
    allow_delegate: bool,
    plug_reg: PluginRegistry,
    mcp_servers: [McpServerConfig]
) -> [CanonicalToolSpec] needs { exec, net } {
    let mut tools = route_tools_with_delegate(allow_delegate)
    for pt in plug_reg.tools {
        tools.push(CanonicalToolSpec(
            name: pt.name,
            description: pt.description,
            parameters_json: pt.schema_json
        ))
    }
    for srv in mcp_servers {
        match mcp_discover_tools(srv) {
            Ok(mt_list) {
                for mt in mt_list {
                    tools.push(CanonicalToolSpec(
                        name: mt.qualified_name,
                        description: mt.description,
                        parameters_json: mt.input_schema_json
                    ))
                }
            }
            Err(_) {}
        }
    }
    return tools
}

priv fn parse_delegate_specs(input_json: str) -> Result<[DelegateSpec], str> {
    let raw_tasks = match json_get_raw(input_json, "tasks") {
        Ok(r) => r
        Err(_) => return Err("delegate: missing `tasks` array")
    }
    let items = match json_array_items(raw_tasks) {
        Ok(xs) => xs
        Err(_) => return Err("delegate: `tasks` must be an array")
    }
    if items.len() == 0 {
        return Err("delegate: `tasks` array cannot be empty")
    }
    let mut specs: [DelegateSpec] = []
    for item in items {
        let tid = parse_json_str_or(item, "id", "")
        let prompt = parse_json_str_or(item, "prompt", "")
        let role = parse_json_str_or(item, "role", "worker")
        let owned = parse_json_str_list(item, "owned_files")
        specs.push(DelegateSpec(
            task_id: tid,
            role: role,
            prompt: prompt,
            owned_files: owned,
            depends_on: []
        ))
    }
    validate_disjoint_delegates(specs)?
    return Ok(specs)
}

priv fn route_context_limit(route: ModelRoute) -> i64 {
    let low = route.model.trim().to_lower()
    if low.contains("gemini") {
        return 256000
    }
    if low.contains("claude") or low.contains("gpt-5") or low.contains("gpt-4.1") {
        return 200000
    }
    return 128000
}

struct DelegatePreparedTask {
    commit: str
    pre_existing_mage_files: Result<[str], str>
    runtime_files: [str]
    branch: str
    worktree_path: str
    owned_files: [str]
    deadline_ms: i64
}

struct DelegateSubtaskOutcome {
    timed_out: bool
    recovery_note: str
    task_id: str
    prepared: Option<DelegatePreparedTask>
    note: str
    turns: i64
    cost_micro_usd: i64
    unknown_cost_turns: i64
}

priv fn add_recovery_note(note: str, mut notes: [str]) {
    if note != "" and not str_list_contains(notes, note) { notes.push(note) }
}

struct DelegateExecSummary {
    ok: bool
    timed_out: bool
    promotion_uncertain: bool
    output: str
    promotion_recoveries: [PromotionRecovery]
    preserved_notes: [str]
    tasks_total: i64
    tasks_merged: i64
    total_turns: i64
    total_cost_micro_usd: i64
    unknown_cost_turns: i64
}

priv fn run_delegate_pool_worker(
    pool_idx: i64,
    stamp: i64,
    repo_dir: str,
    wt_root: str,
    base_sha: str,
    route: ModelRoute,
    review_enabled: bool,
    reviewer_route: ModelRoute,
    api_key_override: str,
    verify_cmd: str,
    parent_deadline_ms: i64,
    max_turns: i64,
    compact_pct: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    wt_setup_mu: Mutex<i64>,
    trace_handle: TraceHandle,
    spec_ch: Channel<Option<(i64, DelegateSpec)>>,
    res_ch: Channel<DelegateSubtaskOutcome>
) needs { fs, net, exec, env, clock, async, rand } {
    while true {
        let maybe_item = recv(spec_ch)
        let item = match maybe_item {
            Some(v) => v
            None => break
        }
        let (idx, sp) = item
        let spec_task_id = sp.task_id
        let spec_prompt = sp.prompt
        let owned_files = sp.owned_files
        let permit: Result<i64, str> = if deadline_expired(parent_deadline_ms) {
            Err("hard_timeout")
        } else {
            coord_acquire_worker_delegated(coord, deadline_timeout(30000, parent_deadline_ms))
        }
        let held_permit = match permit {
            Ok(kind) => kind == 1
            Err(e) {
                send(res_ch, DelegateSubtaskOutcome(recovery_note: "", timed_out: deadline_expired(parent_deadline_ms), task_id: spec_task_id, prepared: None, note: e, turns: 0, cost_micro_usd: 0, unknown_cost_turns: 0))
                continue
            }
        }
        let safe_tid = sanitize_id(spec_task_id)
        let branch = f"mage/del_{stamp}_{idx}_{safe_tid}"
        let wt_path = f"{wt_root}/{safe_tid}"
        let mut got_setup = false
        while not got_setup and not deadline_expired(parent_deadline_ms) {
            lock wt_setup_mu as mut busy {
                if busy == 0 {
                    busy = 1
                    got_setup = true
                }
            }
            if not got_setup {
                sleep_ms(deadline_timeout(5, parent_deadline_ms))
            }
        }
        let add_res = if got_setup {
            rf_add_worktree(repo_dir, wt_path, branch, base_sha, parent_deadline_ms)
        } else {
            Err(rf_setup_failure("hard_timeout"))
        }
        if got_setup {
            lock wt_setup_mu as mut busy {
                busy = 0
            }
        }
        match add_res {
            Ok(_) {}
            Err(e) {
                let failure = if deadline_expired(parent_deadline_ms) { "hard_timeout" } else { e.detail }
                let recovery_note = rf_setup_note(e, false)
                coord_release_worker_delegated(coord, held_permit)
                send(res_ch, DelegateSubtaskOutcome(
                    task_id: spec_task_id,
                    prepared: None,
                    note: append_report_note(failure, recovery_note),
                    recovery_note: recovery_note,
                    timed_out: e.detail.starts_with("hard_timeout") or deadline_expired(parent_deadline_ms),
                    turns: 0,
                    cost_micro_usd: 0,
                    unknown_cost_turns: 0
                ))
                continue
            }
        }
        let pre_existing_mage_files = snapshot_worker_mage_files(wt_path, parent_deadline_ms)
        let owner_saved = save_worker_owner(repo_dir, wt_path, spec_task_id, branch, base_sha)
        if owner_saved.is_err() {
            coord_release_worker_delegated(coord, held_permit)
            let (recovery_note, _, _) = retain_worktree(repo_dir, wt_path, branch, "delegate worker")
            send(res_ch, DelegateSubtaskOutcome(
                task_id: spec_task_id, prepared: None, note: "delegate worker owner journal unavailable",
                recovery_note: recovery_note, timed_out: false, turns: 0, cost_micro_usd: 0, unknown_cost_turns: 0
            ))
            continue
        }
        let empty_hist: [CanonicalMessage] = []
        let mut child_jobs = job_registry_new(f"{wt_path}/.mage/jobs")
        let sub_res = run_agent_worker_route_with_jobs_deadline(
            spec_task_id,
            f"delegate-p{pool_idx}-{idx}",
            route,
            false,
            route,
            api_key_override,
            wt_path,
            base_sha,
            owned_files,
            false,
            true,
            false,
            verify_cmd,
            1,
            spec_prompt,
            empty_hist,
            max_turns,
            compact_pct,
            coord,
            wd,
            trace_handle,
            mut child_jobs,
            true,
            parent_deadline_ms
        )
        let mut prepared: Option<DelegatePreparedTask> = None
        let mut note = ""
        let mut timed_out = false
        let mut sub_turns: i64 = 0
        let mut sub_cost: i64 = 0
        let mut sub_unk: i64 = 0
        match sub_res {
            Err(e) {
                note = e
                timed_out = e == "hard_timeout"
            }
            Ok(pair) {
                let (rr, _) = pair
                sub_turns = rr.turns
                sub_cost = rr.cost_micro_usd
                sub_unk = rr.unknown_cost_turns
                let eff_deadline_ms = min_positive_deadline(rr.hard_deadline_ms, parent_deadline_ms)
                if deadline_expired(eff_deadline_ms) or rr.status == "hard_timeout" {
                    timed_out = true
                    note = "hard_timeout"
                } else if rr.status == "submitted" {
                    let (cm_ok, _, cm_err, commit) = commit_submitted_worker(
                        rr, wt_path,
                        base_sha,
                        spec_task_id,
                        f"delegate-p{pool_idx}-{idx}",
                        owned_files,
                        false,
                        f"mage delegate: {spec_task_id}",
                        trace_handle, eff_deadline_ms
                    )
                    if deadline_expired(eff_deadline_ms) {
                        timed_out = true
                        note = "hard_timeout"
                    } else if cm_ok {
                        let mut review_ok = true
                        if review_enabled {
                            let eff_rev_key = resolve_route_api_key_override(reviewer_route, api_key_override)
                            let rv = run_peer_review_check_route_deadline(
                                spec_task_id,
                                f"delegate-rev-p{pool_idx}-{idx}",
                                1,
                                reviewer_route,
                                eff_rev_key,
                                wt_path,
                                base_sha,
                                commit,
                                spec_prompt,
                                owned_files,
                                30000,
                                coord,
                                wd,
                                trace_handle,
                                eff_deadline_ms
                            )
                            sub_turns += rv.turns_charged
                            sub_cost += rv.cost_micro_usd
                            sub_unk += rv.unknown_cost_turns
                            if not rv.ok {
                                review_ok = false
                                note = f"peer_review_error: {rv.error_msg}"
                            } else if not rv.verdict.approve {
                                review_ok = false
                                note = f"peer_review_rejected: {rv.verdict.verdict}: {rv.verdict.reason}"
                            }
                        }
                        if deadline_expired(eff_deadline_ms) {
                            timed_out = true
                            note = "hard_timeout"
                        } else if review_ok {
                            prepared = Some(DelegatePreparedTask(commit: commit, branch: branch, worktree_path: wt_path, owned_files: owned_files, deadline_ms: eff_deadline_ms, pre_existing_mage_files: pre_existing_mage_files, runtime_files: merge_str_lists(rr.runtime_files, [".mage/worktree_owner.json"])))
                            note = rr.submission
                        }
                    } else {
                        note = cm_err
                    }
                } else {
                    let sub_msg = rr.submission.trim()
                    note = if sub_msg != "" { f"delegate worker status={rr.status}: {sub_msg}" } else { f"delegate worker status={rr.status}" }
                }
            }
        }
        let recovery_note = if prepared.is_none() {
            retain_worktree(repo_dir, wt_path, branch, f"branch={branch} worktree").0
        } else { "" }
        note = append_report_note(note, recovery_note)
        coord_release_worker_delegated(coord, held_permit)
        send(res_ch, DelegateSubtaskOutcome(
            task_id: spec_task_id,
            prepared: prepared,
            recovery_note: recovery_note,
            note: note,
            timed_out: timed_out,
            turns: sub_turns,
            cost_micro_usd: sub_cost,
            unknown_cost_turns: sub_unk
        ))
    }
}

fn execute_delegate_tool(
    repo_dir: str,
    input_json: str,
    route: ModelRoute,
    review_enabled: bool,
    reviewer_route: ModelRoute,
    api_key_override: str,
    verify_cmd: str,
    max_workers: i64,
    compact_pct: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle,
    parent_deadline_ms: i64
) -> Result<DelegateExecSummary, str> needs { fs, net, exec, env, clock, async, rand } {
    if verify_cmd.trim() == "" { return Err("delegate: no verification plan") }
    let specs = parse_delegate_specs(input_json)?
    validate_task_assignments(specs, max_workers > 1)?
    let (br_rc, br_out, _) = git_before_deadline(repo_dir, ["rev-parse", "--abbrev-ref", "HEAD"], 10000, parent_deadline_ms)?
    if br_rc != 0 or br_out.trim() == "" or br_out.trim() == "HEAD" {
        return Err("delegate: repo must be on a named git branch")
    }
    let base_branch = br_out.trim()
    let (hd_rc, hd_out, _) = git_before_deadline(repo_dir, ["rev-parse", "HEAD"], 10000, parent_deadline_ms)?
    if hd_rc != 0 or hd_out.trim() == "" {
        return Err("delegate: failed to resolve HEAD")
    }
    let base_sha = hd_out.trim()
    let stamp = now_ms()
    let wt_root = f"/tmp/mage_delegate_{stamp}_{rand_u64()}"
    fs_mkdir_all(wt_root)?
    fs_chmod(wt_root, 448)?
    let pool_size = min(max(max_workers, 1), specs.len())
    let wt_setup_mu = Mutex.new(0)
    let spec_ch: Channel<Option<(i64, DelegateSpec)>> = chan(specs.len() + pool_size + 1)
    let res_ch: Channel<DelegateSubtaskOutcome> = chan(specs.len() + 1)
    let mut si: i64 = 0
    while si < specs.len() {
        send(spec_ch, Some((si + 1, specs[si])))
        si += 1
    }
    let mut pi: i64 = 0
    while pi < pool_size {
        send(spec_ch, None)
        pi += 1
    }
    scope {
        let mut wi: i64 = 0
        while wi < pool_size {
            spawn run_delegate_pool_worker(
                wi + 1,
                stamp,
                repo_dir,
                wt_root,
                base_sha,
                route,
                review_enabled,
                reviewer_route,
                api_key_override,
                verify_cmd,
                parent_deadline_ms,
                10,
                compact_pct,
                coord,
                wd,
                wt_setup_mu,
                trace_handle,
                spec_ch,
                res_ch
            )
            wi += 1
        }
    }
    let mut outcomes: [DelegateSubtaskOutcome] = []
    let mut ri: i64 = 0
    while ri < specs.len() {
        outcomes.push(recv(res_ch))
        ri += 1
    }
    let mut merged: i64 = 0
    let mut total_turns: i64 = 0
    let mut total_cost: i64 = 0
    let mut total_unk: i64 = 0
    let mut promotion_recoveries: [PromotionRecovery] = []
    let mut preserved_notes: [str] = []
    let sb = StrBuf.new(256)
    let mut had_timeout = false
    let mut uncertain_promotion = false
    for oc in outcomes {
        had_timeout = had_timeout or oc.timed_out
        let mut timeout_phase = if oc.timed_out { "hard_timeout before promotion" } else { "" }
        let started_merge = now_ms()
        let mut ok_merge = false
        let mut note = oc.note
        add_recovery_note(oc.recovery_note, mut preserved_notes)
        match oc.prepared {
            None {}
            Some(prepared) {
                let eff_deadline_ms = min_positive_deadline(prepared.deadline_ms, parent_deadline_ms)
                let permit: Result<i64, str> = if uncertain_promotion {
                    Err("promotion_uncertain")
                } else if deadline_expired(eff_deadline_ms) {
                    Err("hard_timeout")
                } else {
                    coord_acquire_refinery_bounded(coord, deadline_timeout(300000, eff_deadline_ms))
                }
                let mut merge_timed_out = false
                let mut retain_integration = false
                match permit {
                    Err(e) {
                        if uncertain_promotion {
                            note = "promotion_uncertain"
                        } else if deadline_expired(eff_deadline_ms) {
                            note = "hard_timeout"
                            merge_timed_out = true
                        } else {
                            note = f"refinery_timeout: {e}"
                        }
                    }
                    Ok(_) {
                        if deadline_expired(eff_deadline_ms) {
                            note = "hard_timeout"
                            merge_timed_out = true
                        } else {
                            let integration = integrate_without_oracle_deadline(repo_dir, base_branch, prepared.commit, oc.task_id, verify_cmd, prepared.owned_files, eff_deadline_ms)
                            match integration.promotion_recovery {
                                Some(recovery) {
                                    promotion_recoveries.push(recovery)
                                    uncertain_promotion = uncertain_promotion or recovery.marker_clear_failed
                                }
                                None {}
                            }
                            for recovery_note in integration.recovery_notes { add_recovery_note(recovery_note, mut preserved_notes) }
                            let expired = deadline_expired(eff_deadline_ms) or integration.timed_out
                            merge_timed_out = expired
                            retain_integration = integration.retain
                            timeout_phase = integration.timeout_phase
                            uncertain_promotion = uncertain_promotion or (integration.retain and integration.phase != "" and integration.timeout_phase == "")
                            ok_merge = integration.phase == ""
                            if ok_merge {
                                note = append_report_note(note, integration.detail)
                            } else {
                                note = integration.detail
                            }
                        }
                        if uncertain_promotion {
                            coord_mark_refinery_poisoned(coord, note)
                            trace_mark_refinery_poisoned(trace_handle)
                        }
                        coord_release_refinery(coord, ok_merge)
                    }
                }
                if ok_merge and not merge_timed_out and not retain_integration {
                    let (cleanup_note, _, cleanup_timed_out) = cleanup_worker_worktree_result(repo_dir, prepared.worktree_path, prepared.branch, true, false, prepared.pre_existing_mage_files, prepared.runtime_files, eff_deadline_ms)
                    merge_timed_out = merge_timed_out or cleanup_timed_out
                    note = append_report_note(note, cleanup_note)
                    add_recovery_note(cleanup_note, mut preserved_notes)
                } else {
                    let (recovery_note, _, _) = retain_worktree(repo_dir, prepared.worktree_path, prepared.branch, f"branch={prepared.branch} worktree")
                    note = append_report_note(note, recovery_note)
                    add_recovery_note(recovery_note, mut preserved_notes)
                }
                if merge_timed_out or deadline_expired(eff_deadline_ms) {
                    if timeout_phase == "" {
                        timeout_phase = if ok_merge { "hard_timeout after promotion" } else { "hard_timeout before promotion" }
                        if not note.starts_with(timeout_phase) { note = append_report_note(timeout_phase, note) }
                    }
                    had_timeout = true
                }
            }
        }
        trace_emit_refinery_merge(trace_handle, oc.task_id, oc.task_id, started_merge, now_ms(), 0, 0, max(now_ms() - started_merge, 0), 0, 0, 0, if ok_merge { "" } else { note }, "", "", ok_merge)
        if ok_merge { merged += 1 }
        if timeout_phase != "" {
            let recovery_phase = if specs.len() > 1 { f"{timeout_phase} (task={oc.task_id})" } else { timeout_phase }
            add_recovery_note(recovery_phase, mut preserved_notes)
        }
        total_turns += oc.turns
        total_cost += oc.cost_micro_usd
        total_unk += oc.unknown_cost_turns
        sb.push(f"\n- {oc.task_id}: merged={ok_merge} {note}")
    }
    remove_empty_worktree_root(wt_root, parent_deadline_ms)
    let timed_out = deadline_expired(parent_deadline_ms) or had_timeout
    let timeout_note = if timed_out { " hard_timeout" } else { "" }
    let header = f"delegate_result merged={merged}/{specs.len()} pool={pool_size}{timeout_note}"
    return Ok(DelegateExecSummary(
        ok: merged == specs.len() and not timed_out,
        timed_out: timed_out,
        promotion_uncertain: uncertain_promotion,
        output: f"{header}{sb.to_str()}",
        promotion_recoveries: promotion_recoveries,
        preserved_notes: preserved_notes,
        tasks_total: specs.len(),
        tasks_merged: merged,
        total_turns: total_turns,
        total_cost_micro_usd: total_cost,
        unknown_cost_turns: total_unk
    ))
}

fn run_agent_worker_route_with_jobs(
    task_id: str,
    worker_id: str,
    route: ModelRoute,
    review_enabled: bool,
    reviewer_route: ModelRoute,
    api_key_override: str,
    workdir: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool,
    is_team_mode: bool,
    allow_delegate: bool,
    verify_cmd: str,
    max_workers: i64,
    task: str,
    initial_history: [CanonicalMessage],
    max_turns: i64,
    compact_trigger_pct: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle,
    mut job_reg: JobRegistry,
    cleanup_jobs_on_exit: bool
) -> Result<(RunResult, [CanonicalMessage]), str> needs { fs, net, exec, env, clock, async, rand } {
    return run_agent_worker_route_with_jobs_deadline(task_id, worker_id, route, review_enabled, reviewer_route, api_key_override, workdir, base_sha, owned_files, allow_noop, is_team_mode, allow_delegate, verify_cmd, max_workers, task, initial_history, max_turns, compact_trigger_pct, coord, wd, trace_handle, mut job_reg, cleanup_jobs_on_exit, 0)
}

priv fn run_agent_worker_route_with_jobs_deadline(
    task_id: str,
    worker_id: str,
    route: ModelRoute,
    review_enabled: bool,
    reviewer_route: ModelRoute,
    api_key_override: str,
    workdir: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool,
    is_team_mode: bool,
    allow_delegate: bool,
    verify_cmd: str,
    max_workers: i64,
    task: str,
    initial_history: [CanonicalMessage],
    max_turns: i64,
    compact_trigger_pct: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle,
    mut job_reg: JobRegistry,
    cleanup_jobs_on_exit: bool,
    parent_deadline_ms: i64
) -> Result<(RunResult, [CanonicalMessage]), str> needs { fs, net, exec, env, clock, async, rand } {
    let worker_t0 = now_ms()
    let hard_deadline_ms = if parent_deadline_ms > 0 { parent_deadline_ms } else { configured_run_deadline_ms() }
    let hard_timeout_ms = if hard_deadline_ms > 0 { max(hard_deadline_ms - worker_t0, 1) } else { 0 }
    if deadline_expired(hard_deadline_ms) { return Err("hard_timeout") }
    let state_dir = f"{workdir}/.mage"
    let spill_dir = f"{state_dir}/spill"
    let wal_path = f"{state_dir}/trajectory.jsonl"
    let mut runtime_files: [str] = []
    let checkpoint_path = f"{state_dir}/checkpoint.json"
    fs_mkdir_all(spill_dir)?

    let allow_unrestricted = not is_team_mode
    let eff_route = resolve_effective_route_billing(route, api_key_override)
    let proto = normalize_protocol(eff_route.protocol, eff_route.base_url)
    let bmode = parse_billing_mode(eff_route.billing_mode)
    let eff_max_tokens = clamp(if route.max_tokens <= 0 { 16384 } else { route.max_tokens }, 1, 1000000)
    let eff_timeout = if route.timeout_ms > 0 { route.timeout_ms } else { 180000 }
    let ctx_limit = route_context_limit(route)
    let mut compact_cfg = default_compact_config(ctx_limit)

    let mut known_revs: Map<str, str> = {}
    let mut initial_task = worker_prompt_with_verifier(task, verify_cmd)
    if is_team_mode and owned_files.len() > 0 {
        let preloaded = preload_owned_files(workdir, owned_files, mut known_revs)
        if preloaded != "" {
            initial_task += preloaded
        }
    }

    let mut history: [CanonicalMessage] = []
    for hm in initial_history {
        history.push(hm)
    }
    history.push(CanonicalMessage(role: "user", content: initial_task, tool_call_id: "", tool_calls: [], continuation: []))

    let (plug_reg, mcp_servers) = load_workspace_extensions(workdir)
    let tools_list = route_tools_with_extensions(allow_delegate, plug_reg, mcp_servers)
    let sys_prompt = canonical_system_prompt() + magic_quick_reference_for_workdir(workdir)
    let compact_overhead = compaction_overhead_tokens(sys_prompt, tools_list, eff_max_tokens)
    if compact_trigger_pct >= 20 and compact_trigger_pct <= 95 {
        compact_cfg = make_compact_config(ctx_limit, compact_trigger_pct, compact_cfg.keep_recent_messages, compact_cfg.max_summary_chars)
    }
    let has_git_repo = base_sha != ""
    let max_retries: i64 = 3
    let guard_allow_noop = is_team_mode and allow_noop
    let sup_interval = resolve_supervisor_interval()
    let mut consecutive_readonly_turns: i64 = 0
    let mut readonly_nudge_sent = false
    let loop_read_roots = load_read_roots(workdir)
    let mut call_guard = repeat_call_guard_new()

    let mut failure_history: [str] = []
    let mut completed_steps: [str] = []
    let mut failed_attempts: [str] = []
    let mut last_rev = ""
    let mut accepted_mutations: i64 = 0
    let mut first_mutation_turn: i64 = 0
    let mut turns_since_mutation: i64 = 0
    let mut total_input: i64 = 0
    let mut total_output: i64 = 0
    let mut total_cache_read: i64 = 0
    let mut total_cache_write: i64 = 0
    let mut total_cost_micro: i64 = 0
    let mut total_overrun_micro: i64 = 0
    let mut total_forfeited_micro: i64 = 0
    let mut sum_ttft_ms: i64 = 0
    let mut sum_decode_tps: i64 = 0
    let mut last_provider = route.provider
    let mut status = "max_turns"
    let mut submission = ""
    let mut submitted_revision = ("", "")
    let mut last_artifact_preview = ""
    let mut turns_done: i64 = 0
    let mut ok_turns: i64 = 0
    let mut consecutive_length_stops: i64 = 0
    let mut best_turn: i64 = 0
    let mut best_mutations: i64 = 0
    let mut best_test_pass_count: i64 = -1
    let mut best_check_ok = false
    let mut best_checkpoint_sha = ""
    let seeded_cp = load_seeded_best_checkpoint(workdir)
    best_turn = seeded_cp.best_turn
    best_mutations = seeded_cp.best_mutations
    best_test_pass_count = seeded_cp.best_test_pass_count
    best_check_ok = seeded_cp.best_check_ok
    best_checkpoint_sha = seeded_cp.best_commit_sha
    let mut cur_rev_test_passes: i64 = -1
    let mut all_pricing_known = true
    let mut unknown_cost_turns: i64 = 0
    let mut delegated_tasks_total: i64 = 0
    let mut preserved_notes: [str] = []
    let mut delegated_tasks_merged: i64 = 0
    let mut delegated_turns: i64 = 0
    let mut delegated_cost_micro: i64 = 0
    let mut direct_mutations: i64 = 0
    let mut parent_bg_jobs_started: i64 = 0
    let mut last_clean_rev = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
    let mut post_delegate_head = base_sha
    let mut post_delegate_tree = ""
    let mut cur_rev_evidence = RevisionEvidence(
        task_id: task_id,
        tree_sha: "",
        head_sha: "",
        verify_cmd: "",
        verify_status: "unverified",
        verify_passed: false,
        verify_exit_code: -1,
        checked_at_ms: 0
    )

    let mut soft_timeout_ms: i64 = 0
    match env_get("MAGE_SOFT_TIMEOUT_S") {
        Some(sv) => {
            match sv.trim().parse_i64() {
                Some(n) => {
                    if n > 0 {
                        soft_timeout_ms = n * 1000
                    }
                }
                None {}
            }
        }
        None {}
    }
    let mut next_soft_check_ms = soft_timeout_ms
    watchdog_update_worker(wd, worker_id, task_id, "llm", 0, 0, 0, worker_t0)
    let mut pending_batch_rejection = load_tool_rejections(state_dir)?.len() > 0

    while max_turns <= 0 or turns_done < max_turns {
        if should_run_supervisor_checkin(max_turns, turns_done, sup_interval) {
            if deadline_expired(hard_deadline_ms) {
                let _ = trace_flush(trace_handle)
                status = "hard_timeout"
                break
            }
            let sup_sys_prompt = "You are a concise coding-session supervisor. Output strict JSON only: {\"action\":\"continue\"|\"handover\"|\"stop\",\"guidance\":\"...\"}."
            let sup_prompt = build_supervisor_checkin_prompt(turns_done, accepted_mutations, total_cost_micro, completed_steps, failed_attempts)
            let sup_chars = sup_sys_prompt.len() + sup_prompt.len()
            let (sup_hold_micro, _) = estimate_worst_case_route_micro_usd(eff_route, sup_chars, 256)
            let sup_acq = coord_acquire_provider_turn_for_mode(coord, bmode, sup_hold_micro, deadline_timeout(30000, hard_deadline_ms))
            let (sup_lease, sup_wait_ms, sup_hold_units) = match sup_acq {
                Ok(tup) => tup
                Err(reason) {
                    trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "supervisor_checkin_denied", f"turn={turns_done} reason={reason}")
                    let _ = trace_flush(trace_handle)
                    status = if deadline_expired(hard_deadline_ms) { "hard_timeout" } else { reason }
                    break
                }
            }
            if deadline_expired(hard_deadline_ms) {
                let _ = coord_refund_provider_turn(coord, move sup_lease)
                status = "hard_timeout"
                break
            }
            let sup_req = TurnRequest(
                system_prompt: sup_sys_prompt,
                messages: [CanonicalMessage(role: "user", content: sup_prompt, tool_call_id: "", tool_calls: [], continuation: [])],
                tools: [],
                max_tokens: 256,
                timeout_ms: 30000,
                stream: false,
                provider_ignore: [],
                workdir: workdir
            )
            let mut sup_action = "continue"
            let mut sup_guidance = ""
            let mut sup_ok = false
            let mut sup_turn_micro: i64 = 0
            let mut sup_forfeited_micro: i64 = 0
            let mut sup_overrun_micro: i64 = 0
            let mut sup_in_tok: i64 = 0
            let mut sup_out_tok: i64 = 0
            let mut sup_start_ms: i64 = now_ms()
            let mut sup_end_ms: i64 = sup_start_ms
            let sup_res = complete_route_with_reasoning_before_deadline(route, api_key_override, sup_req, "low", hard_deadline_ms)
            match sup_res {
                Ok(sr) {
                    let u = sr.usage
                    let safe_in = clamp(u.input_tokens, 0, 100000000)
                    let safe_out = clamp(u.output_tokens, 0, 100000000)
                    let safe_cr = clamp(u.cache_read_tokens, 0, 100000000)
                    let safe_cw = clamp(u.cache_write_tokens, 0, 100000000)
                    let base_charge = compute_turn_charge(bmode, route.provider, route.model, safe_in, safe_out, safe_cr, safe_cw)
                    let charge = if bmode == BillingMode.ApiMetered and sr.reported_cost_micro_usd >= 0 {
                        apply_reported_usage_cost(base_charge, sr.reported_cost_micro_usd)
                    } else {
                        base_charge
                    }
                    if not charge.pricing_known {
                        all_pricing_known = false
                        unknown_cost_turns += 1
                    }
                    sup_turn_micro = charge.cost_micro_usd
                    match coord_settle_provider_turn_ex(coord, move sup_lease, sup_turn_micro, false) {
                        Ok(st) {
                            sup_overrun_micro = st.1
                        }
                        Err(_) {}
                    }
                    sup_ok = true
                    sup_in_tok = safe_in
                    sup_out_tok = safe_out
                    sup_start_ms = max(now_ms() - max(sr.total_ms, 0), 0)
                    sup_end_ms = now_ms()
                    total_input += safe_in
                    total_output += safe_out
                    total_cache_read += safe_cr
                    total_cache_write += safe_cw
                    total_cost_micro += sup_turn_micro
                    total_overrun_micro += sup_overrun_micro
                    let dec = parse_supervisor_decision(sr.assistant_text)
                    sup_action = dec.0
                    sup_guidance = dec.1
                }
                Err(_) {
                    match coord_settle_provider_turn_ex(coord, move sup_lease, 0, true) {
                        Ok(st) {
                            sup_forfeited_micro = st.2
                        }
                        Err(_) {}
                    }
                    total_forfeited_micro += sup_forfeited_micro
                    sup_end_ms = now_ms()
                }
            }
            trace_emit_llm_turn_ex(
                trace_handle,
                task_id,
                worker_id,
                turns_done,
                -1,
                route.model,
                route.provider,
                200,
                "supervisor_checkin",
                0,
                0,
                sup_chars,
                sup_in_tok,
                0,
                sup_out_tok,
                0,
                sup_start_ms,
                sup_end_ms,
                0,
                0,
                max(sup_end_ms - sup_start_ms, 0),
                0,
                sup_turn_micro,
                sup_hold_units,
                sup_turn_micro,
                sup_forfeited_micro,
                sup_overrun_micro,
                sup_wait_ms,
                0,
                0,
                false,
                if sup_ok { "ok" } else { "error" },
                if sup_ok { "" } else { "supervisor_call_failed" }
            )
            trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "supervisor_checkin", f"turn={turns_done} action={sup_action} guidance={sup_guidance} cost_micro_usd={sup_turn_micro}")
            let _ = trace_flush(trace_handle)
            if deadline_expired(hard_deadline_ms) {
                status = "hard_timeout"
                break
            }
            if sup_action == "stop" {
                status = "supervisor_stopped"
                break
            }
            if sup_action == "handover" {
                let handoff = build_supervisor_handover_message(task, turns_done, accepted_mutations, completed_steps, sup_guidance)
                history = [CanonicalMessage(role: "user", content: handoff, tool_call_id: "", tool_calls: [], continuation: [])]
            } else if sup_guidance != "" {
                history.push(CanonicalMessage(role: "user", content: f"[supervisor] {sup_guidance}", tool_call_id: "", tool_calls: [], continuation: []))
            }
        }
        let elapsed_worker_ms = max(now_ms() - worker_t0, 0)
        if deadline_expired(hard_deadline_ms) {
            let _ = trace_flush(trace_handle)
            status = "hard_timeout"
            break
        }
        if next_soft_check_ms > 0 and elapsed_worker_ms >= next_soft_check_ms {
            let mut active_jobs: i64 = 0
            for bj in job_list(mut job_reg) {
                if bj.status == JobStatus.Running {
                    active_jobs += 1
                }
            }
            let check_prompt = f"Soft-timeout health check at elapsed_s={elapsed_worker_ms / 1000}, turns={turns_done}/{max_turns}, mutations={accepted_mutations}, cost_micro_usd={total_cost_micro}, active_jobs={active_jobs}. Decide whether the worker is making productive progress or stuck. Reply ONLY with JSON: {{\"decision\":\"CONTINUE\"|\"WRAP_UP\"|\"ABORT_STUCK\",\"reason\":\"short reason\",\"extend_s\":120}}."
            let chk_req = TurnRequest(
                system_prompt: "You are a concise supervisor deciding whether a running coding session should CONTINUE, WRAP_UP, or ABORT_STUCK. Output strict JSON only.",
                messages: [CanonicalMessage(role: "user", content: check_prompt, tool_call_id: "", tool_calls: [], continuation: [])],
                tools: [],
                max_tokens: 256,
                timeout_ms: 30000,
                stream: false,
                provider_ignore: [],
                workdir: workdir
            )
            let chk_outcome = perform_soft_timeout_supervisor_check(
                coord,
                bmode,
                route,
                api_key_override,
                chk_req,
                hard_timeout_ms,
                elapsed_worker_ms,
                trace_handle,
                task_id,
                worker_id,
                turns_done
            )
            let mut dec = SoftCheckDecision(decision: "CONTINUE", reason: "default_continue", extend_s: 120)
            match chk_outcome {
                Ok(oc) {
                    dec = SoftCheckDecision(decision: oc.decision, reason: oc.reason, extend_s: oc.extend_s)
                    if not oc.pricing_known {
                        all_pricing_known = false
                        unknown_cost_turns += 1
                    }
                    total_input += oc.input_tokens
                    total_output += oc.output_tokens
                    total_cache_read += oc.cache_read_tokens
                    total_cache_write += oc.cache_write_tokens
                    total_cost_micro += oc.cost_micro_usd
                    total_overrun_micro += oc.overrun_micro_usd
                    total_forfeited_micro += oc.forfeited_micro_usd
                }
                Err(reason) {
                    let _ = trace_flush(trace_handle)
                    status = reason
                    break
                }
            }
            trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "soft_timeout_check", f"decision={dec.decision} extend_s={dec.extend_s} reason={dec.reason}")
            let _ = trace_flush(trace_handle)
            if dec.decision == "ABORT_STUCK" {
                status = f"soft_timeout_abort: {dec.reason}"
                break
            }
            if dec.decision == "WRAP_UP" {
                history.push(CanonicalMessage(
                    role: "user",
                    content: f"[supervisor soft-timeout check]: {dec.reason}. Stop further exploration, run final verification now, and call `submit`.",
                    tool_call_id: "",
                    tool_calls: [],
                    continuation: []
                ))
            }
            next_soft_check_ms = elapsed_worker_ms + dec.extend_s * 1000
        }
        if turns_since_mutation >= 12 and turns_since_mutation % 12 == 0 and not guard_allow_noop {
            history.push(CanonicalMessage(
                role: "user",
                content: f"[progress nudge]: {turns_since_mutation} consecutive turns without an edit or write. Stop exploratory reading/searching and apply your concrete code edit or run final verification now.",
                tool_call_id: "",
                tool_calls: [],
                continuation: []
            ))
        }
        turns_done += 1
        watchdog_update_worker(wd, worker_id, task_id, "llm", turns_done, accepted_mutations, total_cost_micro, now_ms())

        let serial_msgs = route_canonical_messages_to_compact_json(history)
        let msgs_tokens_est = estimate_messages_tokens(serial_msgs)
        let mut comp_res: Result<CompactResult, str> = Err("context_limit_exceeded: overhead exceeds context window")
        if compact_overhead >= compact_cfg.context_limit_tokens {
            comp_res = Err(f"context_limit_exceeded: overhead={compact_overhead} limit={compact_cfg.context_limit_tokens}")
        } else {
            let avail_tokens = max(compact_cfg.context_limit_tokens - compact_overhead, 1024)
            if msgs_tokens_est + compact_overhead > compact_cfg.context_limit_tokens {
                let tight_cfg = make_compact_config(avail_tokens, compact_cfg.trigger_pct, compact_cfg.keep_recent_messages, compact_cfg.max_summary_chars)
                compact_cfg = tight_cfg
            }
            comp_res = compact_messages_strict(serial_msgs, compact_cfg)
        }
        match comp_res {
            Ok(comp) {
                if comp.compacted {
                    history = compact_json_to_canonical_messages(comp.messages_json)
                    trace_emit_watchdog_alert(
                        trace_handle,
                        task_id,
                        worker_id,
                        "context_compaction",
                        f"dropped={comp.dropped_count} tokens={comp.tokens_before}->{comp.tokens_after}"
                    )
                }
            }
            Err(ce) {
                trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "context_limit_exceeded", ce)
                status = ce
                break
            }
        }
        let mut safe_ctx: i64 = 0

        let mut got_resp: Option<TurnResult> = None
        let mut fatal_turn_status = ""
        let mut attempt: i64 = 1

        while attempt <= max_retries + 1 {
            if watchdog_is_route_excluded(wd, proto, route.provider, route.model, now_ms()) {
                fatal_turn_status = f"route_excluded: {proto}|{route.provider}|{route.model}"
                break
            }
            let mut eff_ignore = if proto == "openrouter" {
                watchdog_get_openrouter_ignored_providers(wd, now_ms())
            } else {
                []
            }
            if proto == "openrouter" {
                let slow_p = watchdog_get_slow_providers(wd, now_ms(), 3, 250)
                for sp in slow_p {
                    let mut seen_sp = false
                    for ex in eff_ignore {
                        if ex == sp {
                            seen_sp = true
                        }
                    }
                    if not seen_sp {
                        eff_ignore.push(sp)
                    }
                }
            }
            let use_stream = proto == "openrouter" or proto == "openai_chat" or proto == "anthropic_messages" or proto == "openai_codex" or proto == "openai_responses" or proto == "github_copilot"
            let mut eff_acq_timeout: i64 = 30000
            if hard_timeout_ms > 0 {
                let rem_hard = hard_deadline_ms - now_ms()
                if rem_hard <= 0 {
                    fatal_turn_status = "hard_timeout"
                    break
                }
                eff_acq_timeout = min(eff_acq_timeout, max(rem_hard, 1))
            }
            let attempt_req = TurnRequest(
                system_prompt: sys_prompt,
                messages: history,
                tools: tools_list,
                max_tokens: eff_max_tokens,
                timeout_ms: eff_timeout,
                stream: use_stream,
                provider_ignore: eff_ignore,
                workdir: workdir
            )
            let attempt_payload_res = build_adapter_request_body(route, attempt_req)
            let attempt_ctx = preflight_ctx_chars(route, attempt_payload_res, attempt_req)
            safe_ctx = attempt_ctx
            let (want_hold, _) = estimate_worst_case_route_micro_usd(eff_route, safe_ctx, eff_max_tokens)
            let acq = coord_acquire_provider_turn_for_mode(coord, bmode, want_hold, eff_acq_timeout)
            let (lease, prov_wait_ms, hold_units) = match acq {
                Ok(tup) => tup
                Err(reason) {
                    if deadline_expired(hard_deadline_ms) {
                        fatal_turn_status = "hard_timeout"
                    } else {
                        fatal_turn_status = reason
                    }
                    break
                }
            }
            if deadline_expired(hard_deadline_ms) {
                let _ = coord_refund_provider_turn(coord, move lease)
                fatal_turn_status = "hard_timeout"
                break
            }
            let call_res = match attempt_payload_res {
                Ok(attempt_payload) => {
                    let sent_bytes = attempt_payload.len()
                    let r = complete_route_before_deadline(route, api_key_override, attempt_req, attempt_payload, hard_deadline_ms)
                    if sent_bytes != safe_ctx {
                        trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "preflight_payload_mismatch", f"turn={turns_done} reserved_chars={safe_ctx} sent_bytes={sent_bytes}")
                    }
                    r
                }
                Err(_) => complete_route_with_reasoning_before_deadline(route, api_key_override, attempt_req, "", hard_deadline_ms)
            }
            match call_res {
                Ok(r) {
                    let u = r.usage
                    let safe_in = clamp(u.input_tokens, 0, 100000000)
                    let safe_out = clamp(u.output_tokens, 0, 100000000)
                    let safe_cr = clamp(u.cache_read_tokens, 0, 100000000)
                    let safe_cw = clamp(u.cache_write_tokens, 0, 100000000)
                    let base_charge = compute_turn_charge(bmode, route.provider, route.model, safe_in, safe_out, safe_cr, safe_cw)
                    let charge = if bmode == BillingMode.ApiMetered and r.reported_cost_micro_usd >= 0 {
                        apply_reported_usage_cost(base_charge, r.reported_cost_micro_usd)
                    } else {
                        base_charge
                    }
                    if not charge.pricing_known {
                        all_pricing_known = false
                        unknown_cost_turns += 1
                    }
                    let turn_micro = charge.cost_micro_usd
                    let mut overrun_delta: i64 = 0
                    match coord_settle_provider_turn_ex(coord, move lease, turn_micro, false) {
                        Ok(st) {
                            let (_, ov, _) = st
                            overrun_delta = ov
                        }
                        Err(_) {}
                    }
                    let eff_ttft = if r.was_streamed { r.ttft_ms } else { 0 }
                    let ts_now = now_ms()
                    if proto != "openrouter" {
                        let _ = watchdog_record_route_ok(wd, proto, route.provider, route.model, 0, 1000, safe_out, ts_now)
                    }
                    if proto == "openrouter" and r.provider_name.trim() != "" and r.provider_name.trim().to_lower() != "openrouter" {
                        match watchdog_record_provider_ok(wd, r.provider_name, eff_ttft, r.decode_tps, safe_out, ts_now) {
                            Some(why) {
                                trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "provider_circuit_breaker", f"excluded provider={r.provider_name}: {why}")
                            }
                            None {}
                        }
                    }
                    total_input += safe_in
                    total_output += safe_out
                    total_cache_read += safe_cr
                    total_cache_write += safe_cw
                    total_cost_micro += turn_micro
                    total_overrun_micro += overrun_delta
                    sum_ttft_ms += r.ttft_ms
                    sum_decode_tps += r.decode_tps
                    ok_turns += 1
                    if r.provider_name != "" {
                        last_provider = r.provider_name
                    }
                    let t1 = now_ms()
                    let t0 = max(t1 - r.total_ms, 0)
                    trace_emit_llm_turn_ex(
                        trace_handle,
                        task_id,
                        worker_id,
                        turns_done,
                        attempt,
                        route.model,
                        r.provider_name,
                        r.http_status,
                        r.stop_reason,
                        0,
                        safe_ctx,
                        safe_ctx,
                        safe_in,
                        safe_cr,
                        safe_out,
                        r.cache_hit_pct,
                        t0,
                        t1,
                        r.ttft_ms,
                        if r.was_streamed { max(r.total_ms - r.ttft_ms, 1) } else { r.total_ms },
                        r.total_ms,
                        r.decode_tps,
                        turn_micro,
                        hold_units,
                        turn_micro,
                        0,
                        overrun_delta,
                        prov_wait_ms,
                        0,
                        0,
                        r.was_streamed,
                        "ok",
                        ""
                    )
                    let mut ev = "turn_complete"
                    if r.tool_calls.len() > 0 {
                        ev = f"tool_call:{r.tool_calls[0].name}"
                    }
                    match wal_append(wal_path, TrajectoryEntry(
                        step: turns_done,
                        event: ev,
                        cache_read_tokens: safe_cr,
                        cache_write_tokens: safe_cw,
                        input_tokens: safe_in,
                        output_tokens: safe_out,
                        cost_cents: (turn_micro + 9999) / 10000,
                        latency_ms: r.total_ms
                    )) {
                        Ok(_) {}
                        Err(we) {
                            failed_attempts.push(f"wal_append_failed: {we}")
                            fatal_turn_status = f"persistence_failed: wal_append_failed: {we}"
                            break
                        }
                    }
                    if not str_list_contains(runtime_files, ".mage/trajectory.jsonl") { runtime_files.push(".mage/trajectory.jsonl") }
                    got_resp = Some(r)
                    break
                }
                Err(pe) {
                    let ts_err = now_ms()
                    if proto != "openrouter" {
                        match watchdog_record_route_err(wd, proto, route.provider, route.model, pe.message, ts_err) {
                            Some(why) {
                                trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "route_circuit_breaker", why)
                            }
                            None {}
                        }
                    }
                    if proto == "openrouter" and pe.provider_name.trim() != "" and pe.provider_name.trim().to_lower() != "openrouter" {
                        match watchdog_record_provider_err(wd, pe.provider_name, pe.message, ts_err) {
                            Some(why) {
                                trace_emit_watchdog_alert(trace_handle, task_id, worker_id, "provider_circuit_breaker", f"excluded provider={pe.provider_name}: {why}")
                            }
                            None {}
                        }
                    }
                    let retryable = is_safe_retryable_provider_error(pe)
                    let can_retry = retryable and attempt <= max_retries
                    let backoff = if can_retry {
                        deterministic_backoff_ms(worker_id, turns_done, attempt, pe.retry_after_ms)
                    } else {
                        0
                    }
                    let mut forfeited_now: i64 = 0
                    if pe.confirmed_pre_gen {
                        let _ = coord_refund_provider_turn(coord, move lease)
                    } else {
                        let mut f_u = hold_units
                        if can_retry {
                            match coord_forfeit_provider_retry_ex(coord, move lease) {
                                Ok(st) => f_u = st.2
                                Err(_) {}
                            }
                        } else {
                            match coord_settle_provider_turn_ex(coord, move lease, 0, true) {
                                Ok(st) => f_u = st.2
                                Err(_) {}
                            }
                        }
                        forfeited_now = f_u
                        total_forfeited_micro += f_u
                    }
                    for name in ["submit", "submit_task"] {
                        if pe.message.contains(f"adapters: invalid {name} submission") {
                            trace_rejected_submit(trace_handle, task_id, worker_id, turns_done + 1, name, pe.message)
                        }
                    }
                    let err_summary = f"{pe.kind}: {pe.message}"
                    let err_t0 = if pe.start_ms > 0 { pe.start_ms } else { max(ts_err - 1, 0) }
                    let err_t1 = if pe.end_ms >= err_t0 { pe.end_ms } else { ts_err }
                    trace_emit_llm_turn_ex(
                        trace_handle,
                        task_id,
                        worker_id,
                        turns_done,
                        attempt,
                        route.model,
                        if pe.provider_name != "" { pe.provider_name } else { route.provider },
                        pe.http_status,
                        "error",
                        backoff,
                        safe_ctx,
                        safe_ctx,
                        0,
                        0,
                        0,
                        0,
                        err_t0,
                        err_t1,
                        0,
                        0,
                        max(err_t1 - err_t0, 0),
                        0,
                        0,
                        hold_units,
                        0,
                        forfeited_now,
                        0,
                        prov_wait_ms,
                        0,
                        0,
                        use_stream,
                        "error",
                        err_summary
                    )
                    failed_attempts.push(f"turn_{turns_done}_attempt_{attempt}: {err_summary}")
                    if can_retry {
                        sleep_ms(backoff)
                        attempt += 1
                        continue
                    }
                    fatal_turn_status = f"provider_error: {err_summary}"
                    break
                }
            }
        }

        if fatal_turn_status != "" {
            let low_fatal = fatal_turn_status.to_lower()
            let is_native_len_trunc = low_fatal.contains("native_finish_reason: length") or low_fatal.contains("native_finish_reason: max_tokens") or low_fatal.contains("native_finish_reason: max_output_tokens")
            if is_native_len_trunc {
                consecutive_length_stops += 1
                failed_attempts.push(f"turn_{turns_done}_incomplete_stop:native_length")
                if consecutive_length_stops >= 3 or (max_turns > 0 and turns_done >= max_turns) {
                    status = "incomplete_turn: length"
                    break
                }
                history.push(CanonicalMessage(
                    role: "assistant",
                    content: "(truncated)",
                    tool_call_id: "",
                    tool_calls: [],
                    continuation: []
                ))
                history.push(CanonicalMessage(
                    role: "user",
                    content: "Your previous response hit max_tokens and truncated a tool call before completion. Keep your reasoning concise and emit a smaller write/edit call (or split into 2 smaller edits).",
                    tool_call_id: "",
                    tool_calls: [],
                    continuation: []
                ))
                turns_since_mutation += 1
                continue
            }
            status = fatal_turn_status
            break
        }
        let resp = match got_resp {
            Some(r) => r
            None {
                status = "provider_error: no_response"
                break
            }
        }

        if deadline_expired(hard_deadline_ms) {
            let _ = trace_flush(trace_handle)
            status = "hard_timeout"
            break
        }

        match validate_adapter_tool_calls(resp.tool_calls) {
            Ok(_) {}
            Err(e) {
                for call in resp.tool_calls {
                    if tool_is_submit(call.name) {
                        trace_rejected_submit(trace_handle, task_id, worker_id, turns_done, call.name, e)
                    }
                }
                status = f"provider_error: {e}"
                break
            }
        }
        let low_stop = resp.stop_reason.trim().to_lower()
        if low_stop == "length" or low_stop == "max_tokens" or provider_stop_is_incomplete(low_stop) {
            consecutive_length_stops += 1
            failed_attempts.push(f"turn_{turns_done}_incomplete_stop:{resp.stop_reason}")
            if consecutive_length_stops >= 3 or (max_turns > 0 and turns_done >= max_turns) {
                status = f"incomplete_turn: {resp.stop_reason}"
                break
            }
            let partial_txt = if resp.assistant_text.trim() != "" { resp.assistant_text } else { "(truncated)" }
            history.push(CanonicalMessage(
                role: "assistant",
                content: partial_txt,
                tool_call_id: "",
                tool_calls: [],
                continuation: resp.continuation
            ))
            history.push(CanonicalMessage(
                role: "user",
                content: "Your previous response hit max_tokens and was truncated before completing. Keep your reasoning concise and finish the task or emit a smaller edit/submit call.",
                tool_call_id: "",
                tool_calls: [],
                continuation: []
            ))
            turns_since_mutation += 1
            continue
        }
        consecutive_length_stops = 0
        if not dispatchable_stop_reason(low_stop) {
            failed_attempts.push(f"turn_{turns_done}_incomplete_stop:{resp.stop_reason}")
            status = f"incomplete_turn: {resp.stop_reason}"
            break
        }

        history.push(CanonicalMessage(
            role: "assistant",
            content: resp.assistant_text,
            tool_call_id: "",
            tool_calls: resp.tool_calls,
            continuation: resp.continuation
        ))

        if resp.tool_calls.len() == 0 {
            let clean_text = resp.assistant_text.trim()
            if clean_text == "" {
                if max_turns > 0 and turns_done >= max_turns {
                    status = "empty_response"
                    break
                }
                history.push(CanonicalMessage(role: "user", content: "Complete the task and call `submit` with a concise summary.", tool_call_id: "", tool_calls: [], continuation: []))
                turns_since_mutation += 1
                continue
            }
            if pending_batch_rejection {
                failed_attempts.push(f"turn_{turns_done}_blocked_after_rejection")
                status = "blocked_after_rejection"
                break
            }
            if is_team_mode {
                failed_attempts.push(f"turn_{turns_done}_unsubmitted_stop")
                submission = clean_text
                status = "unsubmitted"
                break
            }
            submission = clean_text
            status = "completed"
            break
        }

        let mut batch_has_run = false
        for tc in resp.tool_calls {
            if tc.name == "run" {
                batch_has_run = true
            }
        }
        let pre_batch_rev = if batch_has_run {
            capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
        } else {
            ("", "")
        }
        let mut reg_run_mutated = false

        let mut outcomes: [ToolExecOutcome] = []
        let mut hard_expired_in_batch = false
        let call_total = resp.tool_calls.len()
        let mut ci: i64 = 0
        while ci < call_total {
            if deadline_expired(hard_deadline_ms) {
                hard_expired_in_batch = true
                break
            }
            let tc_ord = resp.tool_calls[ci]
            if is_read_only_tool(tc_ord.name) and not tc_ord.name.starts_with("mcp__") and tc_ord.name != "delegate" {
                let mut span: [ToolCall] = []
                while ci < call_total {
                    let tcx = resp.tool_calls[ci]
                    if is_read_only_tool(tcx.name) and not tcx.name.starts_with("mcp__") and tcx.name != "delegate" {
                        span.push(tcx)
                        ci += 1
                    } else {
                        break
                    }
                }
                let span_out = execute_tool_batch_with_jobs_ext2(
                    workdir,
                    spill_dir,
                    turns_done,
                    span,
                    owned_files,
                    allow_unrestricted,
                    coord,
                    mut known_revs,
                    mut job_reg,
                    is_team_mode,
                    guard_allow_noop,
                    accepted_mutations,
                    turns_since_mutation,
                    plug_reg,
                    loop_read_roots,
                    mut call_guard,
                    hard_deadline_ms,
                    true
                )
                for so in span_out {
                    outcomes.push(so)
                }
                continue
            }
            if tc_ord.name.starts_with("mcp__") {
                let prior = start_worker_tool(workdir, tc_ord, hard_deadline_ms)?
                let out = dispatch_mcp_with_hooks(mcp_servers, plug_reg, workdir, tc_ord, hard_deadline_ms)
                finish_worker_tool(workdir, tc_ord, out, prior, deadline_expired(hard_deadline_ms))?
                outcomes.push(out)
                ci += 1
                continue
            }
            if tc_ord.name == "delegate" {
                let prior = start_worker_tool(workdir, tc_ord, hard_deadline_ms)?
                let ht0 = now_ms()
                let (h_blk, h_why) = run_pre_tool_hooks(plug_reg, workdir, tc_ord.name, tc_ord.input_json)
                if h_blk {
                    let ht1 = now_ms()
                    let mut boc = empty_outcome("exec", ht0, ht1)
                    boc.output = h_why
                    boc.exit_code = 1
                    finish_worker_tool(workdir, tc_ord, boc, prior, false)?
                    outcomes.push(boc)
                    ci += 1
                    continue
                }
                if deadline_expired(hard_deadline_ms) {
                    hard_expired_in_batch = true
                    break
                }
                let pre_del_rev = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
                if pre_del_rev.0 == "rev_error" or pre_del_rev.0 != last_clean_rev.0 or pre_del_rev.1 != last_clean_rev.1 {
                    direct_mutations += 1
                }
                let dt0 = now_ms()
                let dres: Result<DelegateExecSummary, str> = if allow_delegate {
                    execute_delegate_tool(workdir, tc_ord.input_json, route, review_enabled, reviewer_route, api_key_override, verify_cmd, max_workers, compact_trigger_pct, coord, wd, trace_handle, hard_deadline_ms)
                } else {
                    Err("delegate: delegation is disabled in direct or single-worker mode")
                }
                let dt1 = now_ms()
                match dres {
                    Ok(ds) {
                        for recovery in ds.promotion_recoveries {
                            add_recovery_note(promotion_recovery_note(recovery), mut preserved_notes)
                        }
                        for note in ds.preserved_notes {
                            if not str_list_contains(preserved_notes, note) { preserved_notes.push(note) }
                        }
                        delegated_tasks_total += ds.tasks_total
                        delegated_tasks_merged += ds.tasks_merged
                        delegated_turns += ds.total_turns
                        delegated_cost_micro += ds.total_cost_micro_usd
                        total_cost_micro += ds.total_cost_micro_usd
                        if ds.unknown_cost_turns > 0 {
                            all_pricing_known = false
                            unknown_cost_turns += ds.unknown_cost_turns
                        }
                        if has_git_repo {
                            match check_worker_workdir_clean(workdir, hard_deadline_ms) {
                                Ok(_) {}
                                Err(_) {
                                    direct_mutations += 1
                                }
                            }
                        }
                        let (pd_h, pd_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
                        if pd_h == "rev_error" {
                            direct_mutations += 1
                        }
                        post_delegate_head = pd_h
                        post_delegate_tree = pd_t
                        last_clean_rev = (pd_h, pd_t)
                        outcomes.push(ToolExecOutcome(
                            ok: ds.ok,
                            output: ds.output,
                            is_submit: false,
                            submission: "",
                            category: "exec",
                            start_ms: dt0,
                            end_ms: dt1,
                            duration_ms: max(dt1 - dt0, 0),
                            queue_wait_ms: 0,
                            exit_code: if ds.ok { 0 } else { 1 },
                            files_scanned: 0,
                            bytes_scanned: 0,
                            matches: 0,
                            ran_check: false,
                            check_ok: true,
                            check_exit_code: 0,
                            check_start_ms: 0,
                            check_end_ms: 0,
                            check_ms: 0,
                            check_queue_wait_ms: 0
                        ))
                        if ds.ok and prior.0.len() == 0 {
                            save_tool_rejections(state_dir, [])?
                        } else {
                            finish_worker_tool(workdir, tc_ord, outcomes[outcomes.len() - 1], prior, ds.timed_out)?
                        }
                        if ds.promotion_uncertain {
                            status = "promotion_uncertain"
                            break
                        }
                        if ds.timed_out {
                            hard_expired_in_batch = true
                            break
                        }
                    }
                    Err(e) {
                        outcomes.push(ToolExecOutcome(
                        ok: false,
                        output: e,
                        is_submit: false,
                        submission: "",
                        category: "exec",
                        start_ms: dt0,
                        end_ms: dt1,
                        duration_ms: max(dt1 - dt0, 0),
                        queue_wait_ms: 0,
                        exit_code: 1,
                        files_scanned: 0,
                        bytes_scanned: 0,
                        matches: 0,
                        ran_check: false,
                        check_ok: true,
                        check_exit_code: 0,
                        check_start_ms: 0,
                        check_end_ms: 0,
                        check_ms: 0,
                        check_queue_wait_ms: 0
                    ))
                        finish_worker_tool(workdir, tc_ord, outcomes[outcomes.len() - 1], prior, deadline_expired(hard_deadline_ms))?
                        if deadline_expired(hard_deadline_ms) {
                            hard_expired_in_batch = true
                            break
                        }
                    }
                }
                ci += 1
                continue
            }
            let single_call: [ToolCall] = [tc_ord]
            let single_out = execute_tool_batch_with_jobs_ext2(
                workdir,
                spill_dir,
                turns_done,
                single_call,
                owned_files,
                allow_unrestricted,
                coord,
                mut known_revs,
                mut job_reg,
                is_team_mode,
                guard_allow_noop,
                accepted_mutations,
                turns_since_mutation,
                plug_reg,
                loop_read_roots,
                mut call_guard,
                hard_deadline_ms,
                true
            )
            for so in single_out {
                if so.output.starts_with("worker journal:") { return Err(so.output) }
                if tc_ord.name == "run" {
                    record_runtime_spill_file(workdir, mut runtime_files, so.output)
                }
                outcomes.push(so)
            }
            ci += 1
        }
        if status == "promotion_uncertain" { break }
        if hard_expired_in_batch or deadline_expired(hard_deadline_ms) {
            let _ = trace_flush(trace_handle)
            status = "hard_timeout"
            break
        }
        if batch_has_run {
            let post_reg_rev = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
            if post_reg_rev.0 != pre_batch_rev.0 or post_reg_rev.1 != pre_batch_rev.1 {
                reg_run_mutated = true
                last_clean_rev = post_reg_rev
            }
        }

        let mut did_submit = false
        let mut doom_escalated = false
        let mut turn_mutated = false
        let mut turn_check_ok = false
        let mut turn_test_passes: i64 = cur_rev_test_passes

        let mut batch_has_error: bool = false
        for outcome in outcomes {
            if not outcome.ok or (outcome.ran_check and not outcome.check_ok) { batch_has_error = true }
        }
        pending_batch_rejection = load_tool_rejections(state_dir)?.len() > 0
        if pending_batch_rejection {
            for path in [".mage/pending_rejection.txt", ".mage/unresolved_checks.txt"] {
                if not str_list_contains(runtime_files, path) { runtime_files.push(path) }
            }
        }
        let mut final_candidate_call = -1
        for j in 0..resp.tool_calls.len() {
            if tool_changes_candidate(resp.tool_calls[j].name) { final_candidate_call = j }
        }

        let mut ti: i64 = 0
        while ti < resp.tool_calls.len() {
            let tc = resp.tool_calls[ti]
            let mut oc = outcomes[ti]
            let submit_revision = if oc.ok and oc.is_submit {
                capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
            } else { ("", "") }
            if oc.ok and oc.is_submit {
                if batch_has_error or ti < final_candidate_call {
                    oc = rejection_outcome(oc, "submit_rejected: submit must follow successful candidate changes")
                } else {
                    match check_submitted_source(workdir, base_sha, state_dir, hard_deadline_ms) {
                        Ok(_) {}
                        Err(e) => oc = rejection_outcome(oc, f"submit_rejected: {e}")
                    }
                }
            }
            let (oc_h, oc_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
            if oc.ok and oc.is_submit and (oc_h == "rev_error" or (oc_h, oc_t) != submit_revision) {
                oc = rejection_outcome(oc, "submit_rejected: checkout changed during submission checks")
            }
            let rej_reason = classify_tool_rejection_reason(tc.name, oc.ok, oc.output)
            if cur_rev_evidence.verify_passed and not evidence_matches_rev(cur_rev_evidence, oc_h, oc_t) {
                cur_rev_evidence = RevisionEvidence(
                    task_id: task_id,
                    tree_sha: "",
                    head_sha: "",
                    verify_cmd: "",
                    verify_status: "unverified",
                    verify_passed: false,
                    verify_exit_code: -1,
                    checked_at_ms: 0
                )
                cur_rev_test_passes = -1
                turn_test_passes = -1
            }
            trace_emit_tool_call_ex(
                trace_handle,
                task_id,
                worker_id,
                turns_done,
                tc.name,
                oc.category,
                oc.start_ms,
                oc.end_ms,
                oc.duration_ms,
                oc.queue_wait_ms,
                oc.exit_code,
                oc.files_scanned,
                oc.bytes_scanned,
                oc.matches,
                oc.ok,
                rej_reason
            )
            trace_inline_check(trace_handle, task_id, worker_id, turns_done, oc)
            if oc.ok {
                let rev_seen = extract_rev_token(oc.output)
                if rev_seen != "" {
                    last_rev = rev_seen
                }
                if tc.name == "job_start" {
                    parent_bg_jobs_started += 1
                }
                let is_direct_edit_tool = tc.name == "edit" or tc.name == "edit_file" or tc.name == "write" or tc.name == "write_file"
                let is_real_direct_edit = is_direct_edit_tool and not is_noop_mutation_output(oc.output)
                if is_real_direct_edit or tc.name == "delegate" {
                    accepted_mutations += 1
                    if is_real_direct_edit {
                        direct_mutations += 1
                    }
                    if first_mutation_turn == 0 {
                        first_mutation_turn = turns_done
                    }
                    turn_mutated = true
                    turn_test_passes = -1
                    cur_rev_test_passes = -1
                    let (mut_h, mut_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
                    if oc.ran_check and oc.check_ok {
                        turn_check_ok = true
                        cur_rev_evidence = RevisionEvidence(
                            task_id: task_id,
                            tree_sha: mut_t,
                            head_sha: mut_h,
                            verify_cmd: "magic_check",
                            verify_status: "passed",
                            verify_passed: true,
                            verify_exit_code: 0,
                            checked_at_ms: now_ms()
                        )
                    } else {
                        turn_check_ok = false
                        cur_rev_evidence = RevisionEvidence(
                            task_id: task_id,
                            tree_sha: "",
                            head_sha: "",
                            verify_cmd: "",
                            verify_status: "unverified",
                            verify_passed: false,
                            verify_exit_code: -1,
                            checked_at_ms: 0
                        )
                    }
                }
                if tc.name == "run" and command_counts_as_verification(oc.output, oc.exit_code) {
                    let parsed_tp = parse_test_pass_count(oc.output)
                    if parsed_tp >= 0 {
                        if parsed_tp > turn_test_passes {
                            turn_test_passes = parsed_tp
                        }
                        cur_rev_test_passes = turn_test_passes
                        let (run_h, run_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
                        cur_rev_evidence = RevisionEvidence(
                            task_id: task_id,
                            tree_sha: run_t,
                            head_sha: run_h,
                            verify_cmd: "run",
                            verify_status: "passed",
                            verify_passed: true,
                            verify_exit_code: 0,
                            checked_at_ms: now_ms()
                        )
                    }
                }
                watchdog_clear_worker_error(wd, worker_id, now_ms())
                if tc.name == "artifact" {
                    last_artifact_preview = oc.output
                }
                completed_steps.push(f"step_{turns_done}:{tc.name}")
                if oc.is_submit {
                    did_submit = true
                    submission = oc.submission
                    submitted_revision = (oc_h, oc_t)
                }
                history.push(CanonicalMessage(role: "tool", content: oc.output, tool_call_id: tc.id, tool_calls: [], continuation: []))
            } else {
                let mut run_wall_text = oc.output
                if tc.name == "run" and not command_output_is_unfinished(oc.output, oc.exit_code) {
                    let parsed_tp = parse_test_pass_count(run_wall_text)
                    let verified_cap = failed_run_pass_ceiling(best_test_pass_count, best_check_ok)
                    if parsed_tp >= 0 and parsed_tp <= verified_cap and parsed_tp > turn_test_passes {
                        turn_test_passes = parsed_tp
                    }
                }
                let key = make_attempt_key(tc.name, tc.input_json, last_rev, oc.output)
                let verdict = record_failure(mut failure_history, key)
                watchdog_record_worker_error(wd, worker_id, key, now_ms())
                failed_attempts.push(f"step_{turns_done}:{tc.name}:{oc.output}")
                let mut err_out = run_wall_text
                if verdict == 1 {
                    err_out = f"{oc.output}\n{corrective_hint(tc.name, oc.output)}"
                } else if verdict >= 2 {
                    err_out = f"{oc.output}\n[loop_guard_escalate] 3rd identical failure; stopping."
                    doom_escalated = true
                }
                history.push(CanonicalMessage(role: "tool", content: err_out, tool_call_id: tc.id, tool_calls: [], continuation: []))
                if doom_escalated {
                    break
                }
            }
            ti += 1
        }
        while ti < resp.tool_calls.len() {
            let tcx_c = resp.tool_calls[ti]
            history.push(CanonicalMessage(role: "tool", content: "tool_call cancelled: batch aborted before execution", tool_call_id: tcx_c.id, tool_calls: [], continuation: []))
            ti += 1
        }

        if reg_run_mutated {
            direct_mutations += 1
            turn_check_ok = false
            cur_rev_test_passes = -1
            turn_test_passes = -1
            cur_rev_evidence = RevisionEvidence(
                task_id: task_id,
                tree_sha: "",
                head_sha: "",
                verify_cmd: "",
                verify_status: "unverified",
                verify_passed: false,
                verify_exit_code: -1,
                checked_at_ms: 0
            )
            if not turn_mutated {
                accepted_mutations += 1
                if first_mutation_turn == 0 {
                    first_mutation_turn = turns_done
                }
                turn_mutated = true
            }
        }

        if turn_mutated {
            turns_since_mutation = 0
            consecutive_readonly_turns = 0
        } else {
            turns_since_mutation += 1
            let mut all_ro_expl = resp.tool_calls.len() > 0
            for tc_ro in resp.tool_calls {
                if not is_readonly_exploration_tool(tc_ro.name) {
                    all_ro_expl = false
                }
            }
            if all_ro_expl and accepted_mutations == 0 {
                consecutive_readonly_turns += 1
            } else {
                consecutive_readonly_turns = 0
            }
        }

        if accepted_mutations > 0 or turn_test_passes > best_test_pass_count {
            let (cur_h, cur_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
            let rev_check_ok = turn_check_ok or evidence_matches_rev(cur_rev_evidence, cur_h, cur_t)
            let safe_prev_t = max(best_test_pass_count, -1)
            let safe_new_t = max(turn_test_passes, -1)
            let safe_prev_m = max(best_mutations, 0)
            let safe_new_m = max(accepted_mutations, 0)
            if safe_new_m > 0 and is_better_checkpoint(safe_prev_t, best_check_ok, safe_prev_m, safe_new_t, rev_check_ok, safe_new_m) {
                match create_best_checkpoint_snapshot_checked(
                    workdir,
                    task_id,
                    turns_done,
                    safe_new_m,
                    safe_new_t,
                    rev_check_ok,
                    has_git_repo
                ) {
                    Ok(new_sha) {
                        if new_sha != "" {
                            best_turn = turns_done
                            best_mutations = safe_new_m
                            best_test_pass_count = safe_new_t
                            best_check_ok = rev_check_ok
                            if not str_list_contains(runtime_files, ".mage/best_checkpoint.json") { runtime_files.push(".mage/best_checkpoint.json") }
                            best_checkpoint_sha = new_sha
                        }
                    }
                    Err(_) {}
                }
            }
        }

        if not doom_escalated and not did_submit and accepted_mutations == 0 and owned_files.len() > 0 and consecutive_readonly_turns == 6 and not readonly_nudge_sent {
            readonly_nudge_sent = true
            history.push(CanonicalMessage(
                role: "user",
                content: "You have spent 6 turns reading without editing owned files; write/edit now and verify with tests",
                tool_call_id: "",
                tool_calls: [],
                continuation: []
            ))
        }

        if doom_escalated {
            status = "doom_loop_escalated"
            break
        }
        if did_submit {
            status = "submitted"
            break
        }
    }

    run_on_done_hooks_before_deadline(plug_reg, workdir, status, submission, hard_deadline_ms)
    if deadline_expired(hard_deadline_ms) {
        status = "hard_timeout"
    }
    if cleanup_jobs_on_exit {
        let _ = job_cleanup_all(mut job_reg)
    }
    if parent_bg_jobs_started > 0 and has_git_repo and not deadline_expired(hard_deadline_ms) {
        match check_worker_workdir_clean(workdir, hard_deadline_ms) {
            Ok(_) {}
            Err(_) {
                direct_mutations += 1
            }
        }
    }
    let worker_wall = max(now_ms() - worker_t0, 1)
    trace_record_worker_wall(trace_handle, worker_wall)
    let mut persist_errors: [str] = []
    for fa in failed_attempts {
        if fa.starts_with("wal_append_failed:") {
            persist_errors.push(fa)
        }
    }
    let tf_rc = trace_flush(trace_handle)
    if tf_rc < 0 {
        persist_errors.push(f"trace_flush_failed: rc={tf_rc}")
    }
    let snap = coord_snapshot(coord)
    let spent_cents_report = (total_cost_micro + 9999) / 10000
    let remaining_cents_report = snap.remaining_units / 10000
    let reserved_cents_report = snap.reserved_units / 10000
    let (cur_gate_h, cur_gate_t) = capture_worktree_rev_before_deadline(workdir, has_git_repo, hard_deadline_ms)
    if status == "submitted" {
        if cur_gate_h == "" or cur_gate_h == "rev_error" or (cur_gate_h, cur_gate_t) != submitted_revision {
            status = "submission_revision_changed"
        } else if is_team_mode {
            save_tool_rejections(state_dir, [])?
        }
    }
    let gate_verified = evidence_matches_rev(cur_rev_evidence, cur_gate_h, cur_gate_t)
    let gate_ok = best_check_ok or gate_verified or best_test_pass_count >= 0
    let next_action = if (status == "submitted" or status == "completed") and gate_ok { "done" } else { "inspect_checkpoint_and_resume" }
    match save_checkpoint(checkpoint_path, HandoffCheckpoint(
        task: task,
        workdir: workdir,
        turns_used: turns_done,
        spent_cents: spent_cents_report,
        completed: completed_steps,
        failed_attempts: failed_attempts,
        next_action: next_action
    )) {
        Ok(_) => runtime_files.push(".mage/checkpoint.json")
        Err(ce) => persist_errors.push(f"checkpoint_save_failed: {ce}")
    }
    if persist_errors.len() > 0 {
        return Err(f"persistence_failed: {str_join(persist_errors, "; ")}")
    }
    let avg_ttft = if ok_turns > 0 { sum_ttft_ms / ok_turns } else { 0 }
    let avg_tps = if ok_turns > 0 { sum_decode_tps / ok_turns } else { 0 }
    let hit_pct = compute_route_cache_hit_pct(proto, clamp(total_input, 0, 100000000), clamp(total_cache_read, 0, 100000000), clamp(total_cache_write, 0, 100000000))

    let rr = RunResult(
        status: status,
        hard_deadline_ms: hard_deadline_ms,
        turns: turns_done,
        cost_cents: spent_cents_report,
        cost_micro_usd: total_cost_micro,
        overrun_micro_usd: total_overrun_micro,
        forfeited_micro_usd: total_forfeited_micro,
        remaining_cents: remaining_cents_report,
        reserved_cents: reserved_cents_report,
        input_tokens: total_input,
        output_tokens: total_output,
        cache_read_tokens: total_cache_read,
        cache_write_tokens: total_cache_write,
        cache_hit_pct: hit_pct,
        avg_ttft_ms: avg_ttft,
        avg_decode_tps: avg_tps,
        provider_name: last_provider,
        wal_path: wal_path,
        checkpoint_path: checkpoint_path,
        submission: submission,
        last_artifact_preview: last_artifact_preview,
        first_mutation_turn: first_mutation_turn,
        accepted_mutations: accepted_mutations,
        best_turn: best_turn,
        best_test_pass_count: best_test_pass_count,
        best_checkpoint_sha: best_checkpoint_sha,
        pricing_known: all_pricing_known,
        unknown_cost_turns: unknown_cost_turns,
        delegated_tasks_total: delegated_tasks_total,
        delegated_tasks_merged: delegated_tasks_merged,
        delegated_turns: delegated_turns,
        delegated_cost_micro_usd: delegated_cost_micro,
        direct_mutations: direct_mutations,
        post_delegate_head: post_delegate_head,
        post_delegate_tree: post_delegate_tree,
        submitted_head: submitted_revision.0,
        submitted_tree: submitted_revision.1,
        runtime_files: runtime_files,
        preserved_notes: preserved_notes
    )
    return Ok((rr, history))
}

fn run_agent_worker_route(
    task_id: str,
    worker_id: str,
    route: ModelRoute,
    api_key_override: str,
    workdir: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool,
    is_team_mode: bool,
    allow_delegate: bool,
    verify_cmd: str,
    max_workers: i64,
    task: str,
    initial_history: [CanonicalMessage],
    max_turns: i64,
    compact_trigger_pct: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle
) -> Result<(RunResult, [CanonicalMessage]), str> needs { fs, net, exec, env, clock, async, rand } {
    return run_agent_worker_route_deadline(task_id, worker_id, route, api_key_override, workdir, base_sha, owned_files, allow_noop, is_team_mode, allow_delegate, verify_cmd, max_workers, task, initial_history, max_turns, compact_trigger_pct, coord, wd, trace_handle, 0)
}

priv fn run_agent_worker_route_deadline(
    task_id: str,
    worker_id: str,
    route: ModelRoute,
    api_key_override: str,
    workdir: str,
    base_sha: str,
    owned_files: [str],
    allow_noop: bool,
    is_team_mode: bool,
    allow_delegate: bool,
    verify_cmd: str,
    max_workers: i64,
    task: str,
    initial_history: [CanonicalMessage],
    max_turns: i64,
    compact_trigger_pct: i64,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    trace_handle: TraceHandle,
    parent_deadline_ms: i64
) -> Result<(RunResult, [CanonicalMessage]), str> needs { fs, net, exec, env, clock, async, rand } {
    let mut job_reg = job_registry_new(f"{workdir}/.mage/jobs")
    return run_agent_worker_route_with_jobs_deadline(
        task_id,
        worker_id,
        route,
        false,
        route,
        api_key_override,
        workdir,
        base_sha,
        owned_files,
        allow_noop,
        is_team_mode,
        allow_delegate,
        verify_cmd,
        max_workers,
        task,
        initial_history,
        max_turns,
        compact_trigger_pct,
        coord,
        wd,
        trace_handle,
        mut job_reg,
        true,
        parent_deadline_ms
    )
}

priv fn parse_session_args(argv: [str]) -> Result<(CliIntent, str, str, str, str, str, str), str> needs { fs } {
    let mut forwarded: [str] = []
    let mut config_path = ""
    let mut trace_path = ""
    let mut api_url_override = ""
    let mut api_key_override = ""
    let mut model_override = ""
    let mut route_name = ""
    let mut i: i64 = 0
    while i < argv.len() {
        let arg = argv[i]
        if arg == "--dir" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --dir")
            }
            forwarded.push("--repo")
            forwarded.push(argv[i + 1])
            i += 2
            continue
        }
        if arg == "--budget-usd" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --budget-usd")
            }
            forwarded.push("--budget")
            forwarded.push(argv[i + 1])
            i += 2
            continue
        }
        if arg == "--config" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --config")
            }
            config_path = argv[i + 1]
            i += 2
            continue
        }
        if arg == "--trace" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --trace")
            }
            trace_path = argv[i + 1]
            i += 2
            continue
        }
        if arg == "--api-url" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --api-url")
            }
            api_url_override = argv[i + 1]
            i += 2
            continue
        }
        if arg == "--api-key" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --api-key")
            }
            api_key_override = argv[i + 1]
            i += 2
            continue
        }
        if arg == "--api-key-file" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --api-key-file")
            }
            api_key_override = fs_read_text(argv[i + 1])?.trim()
            i += 2
            continue
        }
        if arg == "--model" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --model")
            }
            model_override = argv[i + 1]
            forwarded.push("--model")
            forwarded.push(argv[i + 1])
            i += 2
            continue
        }
        if arg == "--route" {
            if i + 1 >= argv.len() {
                return Err("missing value for flag: --route")
            }
            route_name = argv[i + 1]
            forwarded.push("--route")
            forwarded.push(argv[i + 1])
            i += 2
            continue
        }
        forwarded.push(arg)
        i += 1
    }
    let intent = parse_cli_intent(forwarded)?
    return Ok((intent, config_path, trace_path, api_url_override, api_key_override, model_override, route_name))
}

fn resolve_session_route(
    cfg: MageConfig,
    route_name: str,
    model_override: str,
    api_url_override: str,
    api_key_override: str
) -> ModelRoute needs { fs, env, clock } {
    let cli_ov = if route_name.trim() != "" { route_name.trim() } else { model_override.trim() }
    let has_cfg_route = match cfg.routes.get(cfg.roles.worker.trim()) {
        Some(_) => true
        None => match cfg.routes.get(cfg.roles.default_route.trim()) {
            Some(_) => true
            None => false
        }
    }
    let mut route = resolve_role_route(cfg, "worker", cli_ov)
    if cli_ov == "" and api_url_override.trim() == "" and api_key_override.trim() == "" and not has_cfg_route {
        let has_openai_key = match env_get("OPENAI_API_KEY") {
            Some(v) => v.trim() != ""
            None => false
        }
        let has_anth_key = match env_get("ANTHROPIC_API_KEY") {
            Some(v) => v.trim() != "" and not is_anthropic_oauth_token(v.trim())
            None => false
        }
        if not has_openai_key and not has_anth_key {
            let sub_proto = discover_default_subscription()
            if sub_proto == "openai_codex" {
                route = ModelRoute(
                    name: "auto_openai_codex",
                    protocol: "openai_codex",
                    provider: "openai-codex",
                    model: "gpt-6.2-sol",
                    base_url: "https://chatgpt.com/backend-api/codex/responses",
                    api_key_env: "OPENAI_CODEX_ACCESS_TOKEN",
                    billing_mode: "subscription",
                    cli_bin: "",
                    max_tokens: 16384,
                    timeout_ms: 120000
                )
            } else if sub_proto == "anthropic_messages" {
                route = ModelRoute(
                    name: "auto_anthropic_oauth",
                    protocol: "anthropic_messages",
                    provider: "anthropic",
                    model: "claude-sonnet-4-6",
                    base_url: "https://api.anthropic.com/v1/messages",
                    api_key_env: "ANTHROPIC_API_KEY",
                    billing_mode: "subscription",
                    cli_bin: "",
                    max_tokens: 16384,
                    timeout_ms: 120000
                )
            } else if sub_proto == "github_copilot" {
                route = ModelRoute(
                    name: "auto_github_copilot",
                    protocol: "github_copilot",
                    provider: "github-copilot",
                    model: "gpt-4.1",
                    base_url: "https://api.githubcopilot.com/chat/completions",
                    api_key_env: "COPILOT_GITHUB_TOKEN",
                    billing_mode: "subscription",
                    cli_bin: "",
                    max_tokens: 16384,
                    timeout_ms: 120000
                )
            }
        }
    }
    if api_url_override.trim() != "" {
        let inferred = default_single_route(api_url_override.trim(), route.api_key_env, route.model)
        let eff_proto = if route_name.trim() != "" and route.protocol != "" { route.protocol } else { inferred.protocol }
        let eff_prov = if route_name.trim() != "" and route.provider != "" { route.provider } else { inferred.provider }
        route = ModelRoute(
            name: route.name,
            protocol: eff_proto,
            provider: eff_prov,
            model: route.model,
            base_url: api_url_override.trim(),
            api_key_env: route.api_key_env,
            billing_mode: route.billing_mode,
            cli_bin: route.cli_bin,
            max_tokens: route.max_tokens,
            timeout_ms: route.timeout_ms
        )
    }
    if model_override.trim() != "" and route_name.trim() != "" {
        route = ModelRoute(
            name: route.name,
            protocol: route.protocol,
            provider: route.provider,
            model: model_override.trim(),
            base_url: route.base_url,
            api_key_env: route.api_key_env,
            billing_mode: route.billing_mode,
            cli_bin: route.cli_bin,
            max_tokens: route.max_tokens,
            timeout_ms: route.timeout_ms
        )
    }
    let final_proto = normalize_protocol(route.protocol, route.base_url)
    if final_proto == "anthropic_messages" {
        let mut key = api_key_override.trim()
        let mut key_env = route.api_key_env
        if key == "" and key_env.trim() != "" {
            match env_get(key_env.trim()) {
                Some(v) => key = v.trim()
                None {}
            }
        }
        if key == "" and key_env.trim() != "ANTHROPIC_API_KEY" {
            match env_get("ANTHROPIC_API_KEY") {
                Some(v) {
                    if v.trim() != "" and not is_anthropic_oauth_token(v.trim()) {
                        key = v.trim()
                        key_env = "ANTHROPIC_API_KEY"
                    }
                }
                None {}
            }
        }
        let billing_mode = if key != "" and not is_anthropic_oauth_token(key) {
            "api_metered"
        } else if route.billing_mode == "api_metered" and (key != "" or discover_oauth_for_protocol(final_proto).token != "") {
            "subscription"
        } else {
            route.billing_mode
        }
        route = ModelRoute(
            name: route.name,
            protocol: route.protocol,
            provider: route.provider,
            model: route.model,
            base_url: route.base_url,
            api_key_env: key_env,
            billing_mode: billing_mode,
            cli_bin: route.cli_bin,
            max_tokens: route.max_tokens,
            timeout_ms: route.timeout_ms
        )
    }
    return route
}

priv fn map_run_status_to_outcome(status: str, verify_blocked: bool) -> SessionOutcome {
    if status == "budget_exhausted" {
        return SessionOutcome.BudgetExhausted
    }
    if status == "doom_loop_escalated" or status == "max_turns" {
        return SessionOutcome.Blocked
    }
    if status != "completed" and status != "submitted" {
        return SessionOutcome.Failed
    }
    if verify_blocked {
        return SessionOutcome.Failed
    }
    return SessionOutcome.Completed
}

priv fn format_execution_plan_preamble(plan: ExecutionPlan) -> str {
    let sb = StrBuf.new(256)
    sb.push(f"\n\n[execution_plan mode={session_mode_str(plan.mode)} workers={plan.estimated_workers}]\n")
    sb.push(f"Reason: {plan.reason}\n")
    for st in plan.steps {
        sb.push(f"- {st.step_id}: {st.title} (verify: {st.verify_hint})\n")
    }
    return sb.to_str()
}

priv fn run_planner_phase_route(
    sid: str,
    repo_dir: str,
    prompt: str,
    plan: ExecutionPlan,
    planner_route: ModelRoute,
    api_key_override: str,
    coord: Mutex<Coordinator>,
    wd: Mutex<WatchdogState>,
    deadline_ms: i64
) -> Result<(str, i64, bool), str> needs { net, exec, fs, clock, env, async } {
    let eff_plan_route = resolve_effective_route_billing(planner_route, api_key_override)
    let proto = normalize_protocol(eff_plan_route.protocol, eff_plan_route.base_url)
    let bmode = parse_billing_mode(eff_plan_route.billing_mode)
    let eff_max = clamp(if eff_plan_route.max_tokens <= 0 { 2048 } else { min(eff_plan_route.max_tokens, 4096) }, 1, 1000000)
    let sys_p = "You are a concise software architect. Produce a concrete, ordered implementation plan with target files and verification checks."
    let usr_p = f"Goal: {prompt}{format_execution_plan_preamble(plan)}"
    let ctx_chars = clamp(sys_p.len() + usr_p.len(), 0, 100000000)
    let (want_hold, _) = estimate_worst_case_route_micro_usd(eff_plan_route, ctx_chars, eff_max)
    if watchdog_is_route_excluded(wd, proto, eff_plan_route.provider, eff_plan_route.model, now_ms()) {
        return Err(f"planner_route_excluded: {proto}|{eff_plan_route.provider}|{eff_plan_route.model}")
    }
    if deadline_expired(deadline_ms) { return Err("hard_timeout") }
    let (lease, _, _) = coord_acquire_provider_turn_for_mode(coord, bmode, want_hold, deadline_timeout(30000, deadline_ms))?
    let ignored = if proto == "openrouter" { watchdog_get_openrouter_ignored_providers(wd, now_ms()) } else { [] }
    let req = TurnRequest(
        system_prompt: sys_p,
        messages: [CanonicalMessage(role: "user", content: usr_p, tool_call_id: "", tool_calls: [], continuation: [])],
        tools: [],
        max_tokens: eff_max,
        timeout_ms: if eff_plan_route.timeout_ms > 0 { eff_plan_route.timeout_ms } else { 60000 },
        stream: false,
        provider_ignore: ignored,
        workdir: repo_dir
    )
    match complete_route_with_reasoning_before_deadline(eff_plan_route, api_key_override, req, "", deadline_ms) {
        Err(pe) {
            if pe.confirmed_pre_gen {
                let _ = coord_refund_provider_turn(coord, move lease)
            } else {
                let _ = coord_settle_provider_turn_ex(coord, move lease, 0, true)
            }
            let _ = watchdog_record_route_err(wd, proto, eff_plan_route.provider, eff_plan_route.model, pe.message, now_ms())
            return Err(f"planner error ({sid}): {pe.kind}: {pe.message}")
        }
        Ok(r) {
            let u = r.usage
            let base_charge = compute_turn_charge(
                bmode,
                eff_plan_route.provider,
                eff_plan_route.model,
                clamp(u.input_tokens, 0, 100000000),
                clamp(u.output_tokens, 0, 100000000),
                clamp(u.cache_read_tokens, 0, 100000000),
                clamp(u.cache_write_tokens, 0, 100000000)
            )
            let charge = if bmode == BillingMode.ApiMetered and r.reported_cost_micro_usd >= 0 {
                apply_reported_usage_cost(base_charge, r.reported_cost_micro_usd)
            } else {
                base_charge
            }
            let _ = coord_settle_provider_turn_ex(coord, move lease, charge.cost_micro_usd, false)
            let _ = watchdog_record_route_ok(wd, proto, eff_plan_route.provider, eff_plan_route.model, 0, r.decode_tps, clamp(u.output_tokens, 0, 100000000), now_ms())
            return Ok((r.assistant_text.trim(), charge.cost_micro_usd, charge.pricing_known))
        }
    }
}

fn execute_session_prompt_ex(
    prompt: str,
    repo_dir: str,
    cfg: MageConfig,
    route: ModelRoute,
    api_key_override: str,
    vplan: VerifyPlan,
    explicit_verify: bool,
    plan: ExecutionPlan,
    max_workers: i64,
    max_turns: i64,
    budget_micro: i64,
    compact_pct: i64,
    trace_path: str,
    history_in: [CanonicalMessage],
    mut job_reg: JobRegistry,
    cleanup_jobs_on_exit: bool
) -> Result<(SessionSummary, RunResult, [CanonicalMessage]), str> needs { fs, net, exec, env, clock, async, rand } {
    return execute_session_prompt_deadline(prompt, repo_dir, cfg, route, api_key_override, vplan, explicit_verify, plan, max_workers, max_turns,
        budget_micro, compact_pct, trace_path, history_in, mut job_reg, cleanup_jobs_on_exit, configured_run_deadline_ms())
}

priv fn execute_session_prompt_deadline(
    prompt: str,
    repo_dir: str,
    cfg: MageConfig,
    route: ModelRoute,
    api_key_override: str,
    vplan: VerifyPlan,
    explicit_verify: bool,
    plan: ExecutionPlan,
    max_workers: i64,
    max_turns: i64,
    budget_micro: i64,
    compact_pct: i64,
    trace_path: str,
    history_in: [CanonicalMessage],
    mut job_reg: JobRegistry,
    cleanup_jobs_on_exit: bool,
    deadline_ms: i64
) -> Result<(SessionSummary, RunResult, [CanonicalMessage]), str> needs { fs, net, exec, env, clock, async, rand } {
    let t0 = now_ms()
    let sid = f"s_{t0}"
    let mode = plan.mode
    if mode == SessionMode.Repair { return Err("repair requires an oracle command") }
    if mode == SessionMode.Swarm and vplan.command.trim() == "" { return Err("swarm: no verification plan for delegated promotion") }
    let eff_workers = if mode == SessionMode.Direct { 1 } else { max(max_workers, 1) }
    let coord_max_turns = if max_turns <= 0 { 1000000 } else { max((max_turns + 4) * eff_workers * 3, 1) }
    let coord = coordinator_new(budget_micro, coord_max_turns, eff_workers, eff_workers, max(eff_workers, 2))?
    let empty_ign: [str] = []
    let wd = watchdog_new(t0, 1, empty_ign, 90000, 180000)
    let trace_handle = trace_new_with_run_id(trace_path, sid, t0)?
    let no_owned: [str] = []
    let base_sha = match git_before_deadline(repo_dir, ["rev-parse", "HEAD"], 5000, deadline_ms) {
        Ok(t) => if t.0 == 0 { t.1.trim() } else { "" }
        Err(_) => ""
    }
    let is_git = base_sha != ""
    let pre_session_rev = capture_worktree_rev_before_deadline(repo_dir, is_git, deadline_ms)

    let mut extra_turns: i64 = 0
    let mut extra_cost: i64 = 0
    let mut extra_unk: i64 = 0
    let mut eff_prompt = prompt
    if mode == SessionMode.PlanFirst {
        if cfg.roles.planner.trim() != "" {
            let planner_route = resolve_role_route(cfg, "planner", "")
            match run_planner_phase_route(sid, repo_dir, prompt, plan, planner_route, api_key_override, coord, wd, deadline_ms) {
                Ok(ptup) {
                    let (plan_text, pcost, pknown) = ptup
                    extra_turns += 1
                    extra_cost += pcost
                    if not pknown {
                        extra_unk += 1
                    }
                    if plan_text != "" {
                        eff_prompt = f"{prompt}\n\n[planner_output]\n{plan_text}"
                    }
                }
                Err(pe) {
                    if pe.contains("budget") or pe == "hard_timeout" {
                        let out_e = if pe.contains("budget") { SessionOutcome.BudgetExhausted } else { SessionOutcome.Failed }
                        let _ = trace_emit_summary_outcome(trace_handle, eff_workers, "failed")
                        let _ = trace_flush(trace_handle)
                        let rr_empty = RunResult(
                            status: pe,
                            hard_deadline_ms: deadline_ms,
                            turns: 0,
                            cost_cents: 0,
                            cost_micro_usd: 0,
                            overrun_micro_usd: 0,
                            forfeited_micro_usd: 0,
                            remaining_cents: max(budget_micro, 0) / 10000,
                            reserved_cents: 0,
                            input_tokens: 0,
                            output_tokens: 0,
                            cache_read_tokens: 0,
                            cache_write_tokens: 0,
                            cache_hit_pct: 0,
                            avg_ttft_ms: 0,
                            avg_decode_tps: 0,
                            provider_name: planner_route.provider,
                            wal_path: "",
                            checkpoint_path: "",
                            submission: "",
                            last_artifact_preview: "",
                            first_mutation_turn: 0,
                            accepted_mutations: 0,
                            best_turn: 0,
                            best_test_pass_count: -1,
                            best_checkpoint_sha: "",
                            pricing_known: true,
                            unknown_cost_turns: 0,
                            delegated_tasks_total: 0,
                            delegated_tasks_merged: 0,
                            delegated_turns: 0,
                            delegated_cost_micro_usd: 0,
                            direct_mutations: 0,
                            post_delegate_head: "",
                            post_delegate_tree: "",
                            submitted_head: "",
                            submitted_tree: "",
                            runtime_files: [],
                            preserved_notes: []
                        )
                        let sum_empty = SessionSummary(
                            session_id: sid,
                            mode: mode,
                            outcome: out_e,
                            turns_used: 0,
                            tasks_total: 1,
                            tasks_merged: 0,
                            cost_micro_usd: 0,
                            pricing_known: true,
                            unknown_cost_turns: 0,
                            verify_status: "skipped",
                            summary: pe
                        )
                        return Ok((sum_empty, rr_empty, history_in))
                    }
                    eff_prompt = prompt + format_execution_plan_preamble(plan)
                }
            }
        } else {
            eff_prompt = prompt + format_execution_plan_preamble(plan)
        }
    } else if mode == SessionMode.Swarm {
        eff_prompt = prompt + format_execution_plan_preamble(plan)
    }

    let allow_delegate = is_git and (mode == SessionMode.PlanFirst or mode == SessionMode.Swarm) and eff_workers > 1
    let review_enabled = cfg.roles.reviewer.trim() != ""
    let reviewer_route = if review_enabled { resolve_role_route(cfg, "reviewer", "") } else { route }
    let worker_result = run_agent_worker_route_with_jobs_deadline(
        sid,
        "worker-1",
        route,
        review_enabled,
        reviewer_route,
        api_key_override,
        repo_dir,
        base_sha,
        no_owned,
        true,
        false,
        allow_delegate,
        vplan.command,
        eff_workers,
        eff_prompt,
        history_in,
        max_turns,
        compact_pct,
        coord,
        wd,
        trace_handle,
        mut job_reg,
        cleanup_jobs_on_exit,
        deadline_ms
    )
    let (rr, history_out) = match worker_result {
        Ok(result) => result
        Err(e) {
            let _ = trace_emit_summary_outcome(trace_handle, eff_workers, "failed")
            return Err(e)
        }
    }
    let post_session_rev = capture_worktree_rev_before_deadline(repo_dir, is_git, deadline_ms)
    let workspace_mutated = rr.accepted_mutations > 0 or post_session_rev.0 != pre_session_rev.0 or post_session_rev.1 != pre_session_rev.1

    let delegated_incomplete = rr.delegated_tasks_total > 0 and rr.delegated_tasks_merged < rr.delegated_tasks_total
    let parent_unreviewed_edits = if rr.delegated_tasks_total == 0 {
        workspace_mutated
    } else {
        rr.direct_mutations > 0 or post_session_rev.0 == "rev_error" or rr.post_delegate_head == "rev_error" or post_session_rev.0 != rr.post_delegate_head or post_session_rev.1 != rr.post_delegate_tree
    }
    let mut verify_status = "skipped"
    let mut verify_blocked = false
    let worker_ok = rr.status == "completed" or rr.status == "submitted"
    let must_verify_workspace = parent_unreviewed_edits or (rr.delegated_tasks_total == 0 and explicit_verify)
    if worker_ok and not delegated_incomplete and vplan.command.trim() != "" and must_verify_workspace {
        let vres = run_verify_plan_deadline(repo_dir, vplan, deadline_ms)
        verify_status = verify_outcome_str(vres.outcome)
        verify_blocked = verify_outcome_blocks_merge(vres.outcome)
        if not verify_blocked and capture_worktree_rev_before_deadline(repo_dir, is_git, deadline_ms) != post_session_rev {
            verify_status = "dirty_after_verify"
            verify_blocked = true
        }
    } else if worker_ok and rr.delegated_tasks_merged > 0 and not delegated_incomplete {
        verify_status = "passed"
    } else if vplan.command.trim() == "" {
        verify_status = "no_verifier"
    }

    let mut review_rejected = false
    let mut review_timed_out = false
    let mut review_note = ""
    if worker_ok and not verify_blocked and is_git and workspace_mutated and review_enabled and parent_unreviewed_edits and not deadline_expired(deadline_ms) {
        let eff_rev_key = resolve_route_api_key_override(reviewer_route, api_key_override)
        let rv = run_peer_review_check_route_deadline(
            sid,
            "reviewer-1",
            1,
            reviewer_route,
            eff_rev_key,
            repo_dir,
            base_sha,
            "",
            prompt,
            no_owned,
            30000,
            coord,
            wd,
            trace_handle,
            deadline_ms
        )
        extra_turns += rv.turns_charged
        extra_cost += rv.cost_micro_usd
        extra_unk += rv.unknown_cost_turns
        if not rv.ok {
            review_rejected = true
            review_timed_out = rv.error_msg == "hard_timeout" or rv.error_msg.starts_with("peer_review route error: hard_timeout:")
            review_note = f" [peer_review_error: {rv.error_msg}]"
        } else if not rv.verdict.approve {
            review_rejected = true
            review_note = f" [peer_review:{rv.verdict.verdict}: {rv.verdict.reason}]"
        }
    }

    let prior_flush_failed = trace_flush(trace_handle) < 0
    let timed_out = verify_status == "hard_timeout" or rr.status == "hard_timeout" or review_timed_out or deadline_expired(deadline_ms)
    let mut outcome = if timed_out { SessionOutcome.Failed } else { map_run_status_to_outcome(rr.status, verify_blocked or review_rejected or delegated_incomplete or prior_flush_failed) }
    let _ = trace_emit_summary_outcome(trace_handle, eff_workers, if outcome == SessionOutcome.Completed { "ok" } else { "failed" })
    let trace_failed = trace_flush(trace_handle) < 0
    if trace_failed { outcome = SessionOutcome.Failed }
    if outcome == SessionOutcome.Completed and rr.status == "submitted" {
        save_tool_rejections(f"{repo_dir}/.mage", [])?
    }
    let mut base_summary = if timed_out { "hard_timeout" } else if rr.submission.trim() != "" { rr.submission.trim() } else { rr.status }
    if base_summary == "hard_timeout" {
        for note in rr.preserved_notes {
            if note.starts_with("hard_timeout ") {
                base_summary = note
                break
            }
        }
    }
    let del_note = if delegated_incomplete { f" [delegated_tasks_failed: merged={rr.delegated_tasks_merged}/{rr.delegated_tasks_total}]" } else { "" }
    let tr_note = if prior_flush_failed or trace_failed { " [trace_flush_failed]" } else { "" }
    let mut summary_text = f"{base_summary}{review_note}{del_note}{tr_note}"
    for note in rr.preserved_notes {
        if note != base_summary { summary_text = append_report_note(summary_text, note) }
    }
    let total_tasks = if rr.delegated_tasks_total > 0 { rr.delegated_tasks_total } else { 1 }
    let total_merged = if rr.delegated_tasks_total > 0 {
        rr.delegated_tasks_merged
    } else if outcome == SessionOutcome.Completed {
        1
    } else {
        0
    }
    let total_turns = rr.turns + rr.delegated_turns + extra_turns
    let total_cost = rr.cost_micro_usd + extra_cost
    let total_unk = rr.unknown_cost_turns + extra_unk
    let summary = SessionSummary(
        session_id: sid,
        mode: mode,
        outcome: outcome,
        turns_used: total_turns,
        tasks_total: total_tasks,
        tasks_merged: total_merged,
        cost_micro_usd: total_cost,
        pricing_known: rr.pricing_known and extra_unk == 0,
        unknown_cost_turns: total_unk,
        verify_status: verify_status,
        summary: summary_text
    )
    return Ok((summary, rr, history_out))
}

priv fn cmd_session(argv: [str]) -> Result<i64, str> needs { io, fs, net, exec, env, clock, async, rand } {
    let hard_timeout_ms = configured_hard_timeout_ms()
    let run_deadline_ms = if hard_timeout_ms > 0 { now_ms() + hard_timeout_ms } else { 0 }
    let (intent, config_path, trace_path, api_url_override, api_key_override, model_override, route_name) = parse_session_args(argv)?
    if intent.help_requested {
        usage()
        return Ok(0)
    }
    let cfg = if config_path.trim() != "" {
        load_mage_config_with_user(intent.repo_dir, config_path.trim())?
    } else {
        load_mage_config(intent.repo_dir)?
    }
    let route = resolve_session_route(cfg, route_name, model_override, api_url_override, api_key_override)
    let verify_override = if intent.verify_cmd.trim() != "" { intent.verify_cmd.trim() } else { cfg.default_verify_cmd.trim() }
    let vplan = discover_verify_plan(intent.repo_dir, verify_override)
    let explicit_verify = intent.verify_cmd.trim() != ""
    let eff_workers = if intent.workers_explicit { intent.max_workers } else { max(cfg.max_workers, 1) }
    let eff_budget = if intent.budget_explicit { intent.budget_micro_usd } else { cfg.budget_micro_usd }
    let empty_files: [str] = []
    let plan = build_execution_plan(intent.prompt, empty_files, eff_workers, intent.mode_hint, intent.oracle_cmd.trim() != "")
    if plan.mode == SessionMode.Repair and intent.oracle_cmd.trim() != "" {
        let mut eff_key = api_key_override.trim()
        if eff_key == "" and route.api_key_env.trim() != "" {
            match env_get(route.api_key_env.trim()) {
                Some(k) => eff_key = k.trim()
                None {}
            }
        }
        let empty_ign: [str] = []
        let peer_rev_on = cfg.roles.reviewer.trim() != ""
        let rev_route = if peer_rev_on {
            resolve_role_route(cfg, "reviewer", "")
        } else {
            route
        }
        let rsum = run_repair_core_with_routes_deadline(
            intent.repo_dir,
            intent.oracle_cmd,
            route,
            rev_route,
            eff_key,
            3,
            eff_workers,
            eff_workers,
            max(eff_workers, 2),
            intent.max_turns,
            if route.max_tokens > 0 { route.max_tokens } else { 16384 },
            eff_budget,
            30000,
            peer_rev_on,
            15000,
            empty_ign,
            verify_override,
            trace_path,
            run_deadline_ms
        )?
        let out_enum = if rsum.ok { SessionOutcome.Completed } else { SessionOutcome.Failed }
        let ssum = SessionSummary(
            session_id: rsum.run_id,
            mode: SessionMode.Repair,
            outcome: out_enum,
            turns_used: rsum.waves_run,
            tasks_total: rsum.total,
            tasks_merged: max(0, rsum.final_score),
            cost_micro_usd: rsum.total_cost_micro_usd,
            pricing_known: rsum.pricing_known,
            unknown_cost_turns: rsum.unknown_cost_turns,
            verify_status: rsum.stop_reason,
            summary: if rsum.final_score_verified { f"repair score={rsum.final_score}/{rsum.total} holdout={rsum.final_holdout_score}/{rsum.holdout_total}" } else { "repair checkout score unverified" }
        )
        if intent.json_output {
            print(json_encode(rsum))
        } else {
            print(format_session_status(ssum))
        }
        return Ok(session_exit_code(out_enum))
    }
    let empty_hist: [CanonicalMessage] = []
    let mut job_reg = job_registry_new(f"{intent.repo_dir}/.mage/jobs")
    let (summary, rr, _) = execute_session_prompt_deadline(
        intent.prompt,
        intent.repo_dir,
        cfg,
        route,
        api_key_override,
        vplan,
        explicit_verify,
        plan,
        eff_workers,
        intent.max_turns,
        eff_budget,
        cfg.compact_trigger_pct,
        trace_path,
        empty_hist,
        mut job_reg,
        true,
        run_deadline_ms
    )?
    if intent.json_output {
        print(json_encode(summary))
    } else {
        if rr.submission.trim() != "" {
            print(rr.submission.trim())
        }
        for note in rr.preserved_notes { print(note) }
        print(format_session_status(summary))
    }
    return Ok(session_exit_code(summary.outcome))
}

fn repl_slash_commands() -> [str] {
    return ["/clear", "/complete", "/diff", "/exit", "/help", "/lsp", "/mcp", "/plugins", "/quit", "/status"]
}

priv fn repl_render_git_diff(repo_dir: str, target_file: str, use_color: bool) -> str needs { fs, exec } {
    let tf = target_file.trim()
    if tf != "" {
        let norm = match normalize_rel_path(tf) {
            Ok(p) => p
            Err(e) => return f"[mage] /diff error: {e}"
        }
        let full = match safe_resolve_path(repo_dir, norm) {
            Ok(p) => p
            Err(e) => return f"[mage] /diff error: {e}"
        }
        let old_text = match git_exec(repo_dir, ["show", f"HEAD:{norm}"], 5000) {
            Ok(t) => if t.0 == 0 { t.1 } else { "" }
            Err(_) => ""
        }
        let new_text = match fs_read_text(full) {
            Ok(s) => s
            Err(_) => ""
        }
        return tui_render_diff(norm, old_text, new_text, 120, use_color)
    }
    match git_exec(repo_dir, ["diff", "--name-only", "HEAD"], 5000) {
        Ok(t) {
            if t.0 != 0 {
                return "[mage] /diff: not a git repository or git diff unavailable"
            }
            let mut files: [str] = []
            for ln in t.1.lines() {
                let p = ln.trim()
                if p != "" and not str_list_contains(files, p) {
                    files.push(p)
                }
            }
            match git_exec(repo_dir, ["ls-files", "--others", "--exclude-standard"], 5000) {
                Ok(ut) {
                    if ut.0 == 0 {
                        for ln in ut.1.lines() {
                            let p = ln.trim()
                            if p != "" and not p.starts_with(".mage/") and p != ".mage" and not str_list_contains(files, p) {
                                files.push(p)
                            }
                        }
                    }
                }
                Err(_) {}
            }
            if files.len() == 0 {
                return "[mage] /diff: no working tree changes"
            }
            let sb = StrBuf.new(512)
            let limit = min(files.len(), 5)
            let mut idx: i64 = 0
            while idx < limit {
                let fpath = files[idx]
                let old_text = match git_exec(repo_dir, ["show", f"HEAD:{fpath}"], 5000) {
                    Ok(ot) => if ot.0 == 0 { ot.1 } else { "" }
                    Err(_) => ""
                }
                let new_text = match safe_resolve_path(repo_dir, fpath) {
                    Ok(full) => match fs_read_text(full) {
                        Ok(s) => s
                        Err(_) => ""
                    }
                    Err(_) => ""
                }
                if idx > 0 {
                    sb.push("\n")
                }
                sb.push(tui_render_diff(fpath, old_text, new_text, 80, use_color))
                idx += 1
            }
            if files.len() > limit {
                sb.push(f"\n... ({files.len() - limit} more modified files)")
            }
            return sb.to_str()
        }
        Err(e) => return f"[mage] /diff error: {e}"
    }
}

fn repl_handle_slash_command(
    line: str,
    repo_dir: str,
    route: ModelRoute,
    total_turns: i64,
    history_len: i64,
    last_status: str,
    plug_reg: PluginRegistry,
    mcp_servers: [McpServerConfig],
    use_color: bool
) -> (str, str) needs { fs, exec } {
    let trimmed = line.trim()
    if trimmed == "/exit" or trimmed == "/quit" {
        return ("exit", "")
    }
    if trimmed == "/help" {
        return ("handled", "Commands: /status, /clear, /exit, /quit, /diff, /lsp <file>, /mcp, /plugins, /complete <prefix>, or enter any coding prompt.")
    }
    if trimmed == "/clear" {
        return ("clear", "[mage] cleared conversation history")
    }
    if trimmed == "/status" {
        return ("handled", f"[mage] route={route.protocol}:{route.model} turns={total_turns} history_msgs={history_len} last={last_status}")
    }
    if trimmed == "/diff" or trimmed.starts_with("/diff ") {
        let arg = if trimmed.len() > 5 { trimmed[5..].trim() } else { "" }
        return ("handled", repl_render_git_diff(repo_dir, arg, use_color))
    }
    if trimmed == "/lsp" or trimmed.starts_with("/lsp ") {
        let arg = if trimmed.len() > 4 { trimmed[4..].trim() } else { "" }
        if arg == "" {
            return ("handled", "usage: /lsp <file>")
        }
        match lsp_detect_server(repo_dir, arg) {
            Ok(spec) {
                let args_s = str_join(spec.args, " ")
                let roots_s = str_join(spec.root_markers, ",")
                return ("handled", f"[mage] lsp file={arg} lang={spec.lang} bin={spec.bin} args=[{args_s}] roots=[{roots_s}]")
            }
            Err(e) => return ("handled", f"[mage] {e}")
        }
    }
    if trimmed == "/mcp" {
        if mcp_servers.len() == 0 {
            return ("handled", "[mage] mcp servers: 0")
        }
        let sb = StrBuf.new(256)
        sb.push(f"[mage] mcp servers: {mcp_servers.len()}")
        for s in mcp_servers {
            let target = if s.transport == "http" { s.url } else { s.cmd }
            sb.push(f"\n  - {s.name} ({s.transport}): {target} timeout_ms={s.timeout_ms}")
        }
        return ("handled", sb.to_str())
    }
    if trimmed == "/plugins" {
        let sb = StrBuf.new(256)
        sb.push(f"[mage] plugins tools={plug_reg.tools.len()} hooks={plug_reg.hooks.len()}")
        for t in plug_reg.tools {
            sb.push(f"\n  tool: {t.name} -> {t.command}")
        }
        for h in plug_reg.hooks {
            sb.push(f"\n  hook: {h.event}/{h.name} fail_closed={h.fail_closed} -> {h.command}")
        }
        return ("handled", sb.to_str())
    }
    if trimmed == "/complete" or trimmed.starts_with("/complete ") {
        let prefix = if trimmed.len() > 9 { trimmed[9..].trim() } else { "/" }
        let eff_prefix = if prefix == "" { "/" } else { prefix }
        let matches = tui_complete_slash(eff_prefix, repl_slash_commands())
        if matches.len() == 0 {
            return ("handled", f"[mage] complete({eff_prefix}): (none)")
        }
        return ("handled", f"[mage] complete({eff_prefix}): {str_join(matches, \" \")}")
    }
    return ("prompt", "")
}

priv fn cmd_repl(argv: [str]) -> Result<i64, str> needs { io, fs, net, exec, env, clock, async, rand } {
    let (intent, config_path, trace_path, api_url_override, api_key_override, model_override, route_name) = parse_session_args(argv)?
    let cfg = if config_path.trim() != "" {
        load_mage_config_with_user(intent.repo_dir, config_path.trim())?
    } else {
        load_mage_config(intent.repo_dir)?
    }
    let route = resolve_session_route(cfg, route_name, model_override, api_url_override, api_key_override)
    let verify_override = if intent.verify_cmd.trim() != "" { intent.verify_cmd.trim() } else { cfg.default_verify_cmd.trim() }
    let vplan = discover_verify_plan(intent.repo_dir, verify_override)
    let eff_workers = if intent.workers_explicit { intent.max_workers } else { max(cfg.max_workers, 1) }
    let eff_budget = if intent.budget_explicit { intent.budget_micro_usd } else { cfg.budget_micro_usd }
    let (plug_reg, mcp_servers) = load_workspace_extensions(intent.repo_dir)
    let mut use_color = true
    match env_get("NO_COLOR") {
        Some(v) {
            if v.trim() != "" {
                use_color = false
            }
        }
        None {}
    }
    print(f"mage v0.6.8 interactive session (route={route.protocol}:{route.model} verify={repo_kind_str(vplan.repo_kind)}). Type /exit or /quit to end.")
    let mut history: [CanonicalMessage] = []
    let mut prompt_history: [str] = []
    let mut repl_jobs = job_registry_new(f"{intent.repo_dir}/.mage/jobs")
    let mut last_status = "idle"
    let mut total_turns: i64 = 0
    while not signal_should_stop() {
        let maybe_line = match stdin_read_line() {
            Ok(v) => v
            Err(e) {
                let _ = eprint(f"[mage] stdin error: {e}")
                break
            }
        }
        let raw_line = match maybe_line {
            Some(s) => s
            None => break
        }
        let line = raw_line.trim()
        if line == "" {
            continue
        }
        tui_history_push(mut prompt_history, line, 200)
        let (slash_act, slash_out) = repl_handle_slash_command(
            line,
            intent.repo_dir,
            route,
            total_turns,
            history.len(),
            last_status,
            plug_reg,
            mcp_servers,
            use_color
        )
        if slash_act == "exit" {
            break
        }
        if slash_act == "clear" {
            history = []
            print(slash_out)
            continue
        }
        if slash_act == "handled" {
            print(slash_out)
            continue
        }
        let empty_files: [str] = []
        let plan = build_execution_plan(line, empty_files, eff_workers, intent.mode_hint, false)
        let turn_t0 = now_ms()
        match execute_session_prompt_ex(
            line,
            intent.repo_dir,
            cfg,
            route,
            api_key_override,
            vplan,
            intent.verify_cmd.trim() != "",
            plan,
            eff_workers,
            intent.max_turns,
            eff_budget,
            cfg.compact_trigger_pct,
            trace_path,
            history,
            mut repl_jobs,
            false
        ) {
            Ok(tup) {
                let (summary, rr, next_hist) = tup
                let turn_elapsed = max(now_ms() - turn_t0, 0)
                history = next_hist
                total_turns += rr.turns
                last_status = session_outcome_str(summary.outcome)
                if rr.submission.trim() != "" {
                    print(rr.submission.trim())
                }
                for note in rr.preserved_notes { print(note) }
                print(format_session_status(summary))
                let st = TuiStatus(
                    route_name: if route.name != "" { route.name } else { route.protocol },
                    model: route.model,
                    turns: total_turns,
                    input_tokens: rr.input_tokens,
                    output_tokens: rr.output_tokens,
                    cache_hit_pct: rr.cache_hit_pct,
                    cost_micro_usd: summary.cost_micro_usd,
                    active_workers: eff_workers,
                    phase: last_status,
                    elapsed_ms: turn_elapsed,
                    width: 120
                )
                print(tui_render_status_bar(st, use_color))
            }
            Err(e) {
                last_status = f"error: {e}"
                let _ = eprint(f"[mage] error: {e}")
            }
        }
    }
    let _ = job_cleanup_all(mut repl_jobs)
    return Ok(0)
}

priv fn cmd_trace(argv: [str]) -> Result<i64, str> needs { io, fs } {
    let usage_line = "usage: mage trace [analyze] <path.jsonl>"
    let path_idx = if argv.len() > 1 and argv[1] == "analyze" { 2 } else { 1 }
    if argv.len() == path_idx + 1 and (argv[path_idx] == "--help" or argv[path_idx] == "-h") {
        print(usage_line)
        return Ok(0)
    }
    if argv.len() != path_idx + 1 {
        return Err(usage_line)
    }
    let report = analyze_trace_file(argv[path_idx])?
    print(report)
    return Ok(0)
}

fn usage() needs { io } {
    print("mage v0.6.8 - Unified Prompt-First Autonomous Coding-Agent Harness in pure Magic (.mg)")
    print("")
    print("Usage:")
    print("  mage \"<prompt>\" [--dir <path>] [--model <m>] [--route <name>] [--config <toml>] [--verify \"<cmd>\"] [--max-turns N] [--budget-usd 0.50] [--workers N] [--mode auto|direct|plan|swarm] [--trace <path.jsonl>] [--json]")
    print("  mage                                              Start interactive prompt-driven REPL session")
    print("")
    print("Subcommands:")
    print("  mage trace [analyze] <path.jsonl>                 Analyze a trace file and print bottleneck metrics")
    print("  mage run --api-url <url> --api-key-file <path> --model <m> --workdir <dir> --task <prompt> [--resume-worktree <path>] [--extra-turns N] [--budget-cents 100] [--max-turns 20] [--provider-ignore A,B] [--trace <path.jsonl>]")
    print("  mage team --recipe <path.json> [--api-url <url>] [--api-key-file <path>] [--model <m>] [--workers N] [--max-provider N] [--max-builds N] [--max-tokens N] [--budget-micro-usd N | --budget-usd 0.05] [--budget-wait-ms 30000] [--watchdog-ms 15000] [--provider-ignore A,B] [--peer-review] [--resume-worktree <path>] [--extra-turns N] [--trace <path.jsonl>]")
    print("  mage repair --repo <dir> --oracle-cmd \"<cmd>\" --api-url <url> --api-key-file <path> --model <m> [--max-waves 3] [--workers 4] [--max-turns 15] [--max-tokens 16384] [--budget-micro-usd N | --budget-usd 0.50] [--peer-review] [--watchdog-ms 15000] [--provider-ignore A,B] [--verify-cmd \"<cmd>\"] [--trace <path.jsonl>]")
    print("  mage bench-mem")
    print("  mage demo-mock")
    print("  mage --help")
}

fn main() needs { io, fs, net, exec, env, clock, async, rand } {
    let argv = match args() {
        Ok(xs) => xs
        Err(e) {
            let _ = eprint(f"error reading args: {e}")
            exit(1)
            return
        }
    }
    if argv.len() == 0 {
        match cmd_repl(argv) {
            Ok(code) {
                if code != 0 {
                    exit(u8(clamp(code, 0, 255)))
                }
            }
            Err(e) {
                let _ = eprint(f"mage error: {e}")
                exit(1)
            }
        }
        return
    }
    let sub = argv[0]
    let mut res: Result<i64, str> = Ok(0)
    if sub == "-h" or sub == "--help" or sub == "help" {
        usage()
        return
    } else if sub == "trace" {
        res = cmd_trace(argv)
    } else if sub == "bench-mem" {
        res = cmd_bench_mem()
    } else if sub == "demo-mock" {
        res = cmd_demo_mock()
    } else if sub == "run" {
        res = cmd_run(argv)
    } else if sub == "team" {
        res = cmd_team(argv)
    } else if sub == "repair" {
        res = cmd_repair(argv)
    } else if sub == "repl" {
        res = cmd_repl(argv[1..])
    } else {
        res = cmd_session(argv)
    }
    match res {
        Ok(code) {
            if code != 0 {
                exit(u8(clamp(code, 0, 255)))
            }
        }
        Err(e) {
            let _ = eprint(f"mage error: {e}")
            exit(1)
        }
    }
}

test "worker commits an owned staged rename" with fs, exec, fake_clock(1000), rand {
    let repo = f"/tmp/mage_owned_rename_{rand_u64()}"
    fs_mkdir_all(repo)?
    let init = exec_run("git", ["-C", repo, "init", "-b", "main"], "/tmp", 10000)?
    assert init.0 == 0
    let _ = exec_run("git", ["-C", repo, "config", "user.name", "Test"], "/tmp", 5000)?
    let _ = exec_run("git", ["-C", repo, "config", "user.email", "test@local"], "/tmp", 5000)?
    fs_write_text(f"{repo}/original.txt", "owned data\n")?
    let add = exec_run("git", ["-C", repo, "add", "--", "original.txt"], "/tmp", 5000)?
    assert add.0 == 0
    let initial = exec_run("git", ["-C", repo, "commit", "-m", "initial"], "/tmp", 5000)?
    assert initial.0 == 0
    let base = exec_run("git", ["-C", repo, "rev-parse", "HEAD"], "/tmp", 5000)?
    let rename = exec_run("git", ["-C", repo, "mv", "--", "original.txt", "renamed.txt"], "/tmp", 5000)?
    assert rename.0 == 0
    let trace = trace_new_with_run_id(f"{repo}/.mage/trace.jsonl", "rename", 1000)?
    let rejected = commit_worker_changes(repo, base.1.trim(), "rename", "worker", ["renamed.txt"], false, "rename", trace)
    assert not rejected.0
    let accepted = commit_worker_changes(repo, base.1.trim(), "rename", "worker", ["original.txt", "renamed.txt"], false, "rename", trace)
    assert accepted.0
    let change = exec_run("git", ["-C", repo, "diff", "--name-status", "-M", base.1.trim(), "HEAD"], "/tmp", 5000)?
    assert change.1.trim() == "R100\toriginal.txt\trenamed.txt"
    let _ = exec_run("rm", ["-rf", repo], "/tmp", 5000)
}

test "tool schemas expose multi-hunk edits, outline filters, write force_overwrite, search context_lines, and large-file prompt guidance" {
    let anth = canonical_anthropic_tools_json()
    let oai = canonical_openai_tools_json()
    assert json_valid(anth)
    assert json_valid(oai)
    for schema in [anth, oai] {
        assert schema.contains("\"edits\":{\"type\":\"array\"")
        assert schema.contains("\"force_overwrite\":{\"type\":\"boolean\"}")
        assert schema.contains("\"context_lines\":{\"type\":\"integer\"}")
        assert schema.contains("\"filter\":{\"type\":\"string\"}")
        assert schema.contains("\"start_line\":{\"type\":\"integer\"}")
        assert schema.contains("\"end_line\":{\"type\":\"integer\"}")
    }

    let specs = canonical_tool_specs()
    let mut saw_edit_edits = false
    let mut saw_write_force = false
    let mut saw_outline_filter = false
    let mut saw_search_ctx = false
    for sp in specs {
        assert json_valid(sp.parameters_json)
        if sp.name == "edit" {
            saw_edit_edits = sp.parameters_json.contains("\"edits\":{\"type\":\"array\"")
        } else if sp.name == "write" {
            saw_write_force = sp.parameters_json.contains("\"force_overwrite\":{\"type\":\"boolean\"}")
        } else if sp.name == "outline" {
            saw_outline_filter = sp.parameters_json.contains("\"filter\":{\"type\":\"string\"}") and sp.parameters_json.contains("\"start_line\":{\"type\":\"integer\"}") and sp.parameters_json.contains("\"end_line\":{\"type\":\"integer\"}")
        } else if sp.name == "search" {
            saw_search_ctx = sp.parameters_json.contains("\"context_lines\":{\"type\":\"integer\"}")
        }
    }
    assert saw_edit_edits
    assert saw_write_force
    assert saw_outline_filter
    assert saw_search_ctx

    let prompt = canonical_system_prompt()
    assert prompt.contains("300 lines")
    assert prompt.contains("outline")
    assert prompt.contains("read(start_line, max_lines)")
    assert prompt.contains("edits[]")

    let clamped = make_compact_config(0, 5, 0, 10)
    assert clamped.context_limit_tokens == 128000
    assert clamped.trigger_pct == 10
    assert clamped.keep_recent_messages == 1
    assert clamped.max_summary_chars == 256
    let custom = make_compact_config(64000, 80, 8, 2048)
    assert custom.context_limit_tokens == 64000
    assert custom.trigger_pct == 80
    assert custom.keep_recent_messages == 8
    assert custom.max_summary_chars == 2048
}

test "outline supports C, Rust, and Magic declarations with filter and line range" with fs, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_outline_upgrade_{rand_u64()}"
    fs_mkdir_all(dir)?

    let rs_src = "pub(crate) struct Engine {\n    x: i64,\n}\npub(super) enum Mode {\n    Fast,\n}\npub(crate) type EngineRes = Result<(), String>;\npub(crate) trait Runner {\n    fn run(&self);\n}\nimpl Engine {\n    pub(crate) fn step(&self) {}\n    pub(super) fn helper(&self) {}\n    const fn size() -> usize { 4 }\n    pub const fn max_len() -> usize { 8 }\n    unsafe fn raw_ptr(&self) -> *const i64 { &self.x }\n    pub unsafe fn drop_raw(&mut self) {\n        let local_val = 42;\n    }\n}\n"
    fs_write_text(f"{dir}/sample.rs", rs_src)?

    let mg_src = "value struct Vec2 {\n    x: i64\n}\nlinear struct Handle {\n    fd: i64\n}\npub value struct Point {\n    a: i64\n}\npub linear struct Token {\n    id: i64\n}\npub fn run_it() -> i64 {\n    return 1\n}\n"
    fs_write_text(f"{dir}/sample.mg", mg_src)?

    let c_src = "typedef struct MgBuf {\n    int len;\n} MgBuf;\ntypedef enum MgTag {\n    TAG_A = 1\n} MgTag;\nstatic int fwd_decl(int x);\nstatic inline int64_t fast_add(int64_t a, int64_t b) {\n    int local_sum = a + b;\n    return local_sum;\n}\nMG_SIMD_INLINE void simd_mix(float *dst, const float *src) {\n    dst[0] = src[0];\n}\nint64_t top_compute(int64_t x) {\n    int64_t tmp = fast_add(x, 1);\n    return tmp;\n}\n"
    fs_write_text(f"{dir}/sample.c", c_src)?

    let rs_out = tool_outline(dir, "sample.rs", 100)?
    assert rs_out.contains("L1: pub(crate) struct Engine {")
    assert rs_out.contains("L4: pub(super) enum Mode {")
    assert rs_out.contains("L7: pub(crate) type EngineRes = Result<(), String>;")
    assert rs_out.contains("L8: pub(crate) trait Runner {")
    assert rs_out.contains("L12: pub(crate) fn step(&self) {}")
    assert rs_out.contains("L13: pub(super) fn helper(&self) {}")
    assert rs_out.contains("L14: const fn size() -> usize { 4 }")
    assert rs_out.contains("L15: pub const fn max_len() -> usize { 8 }")
    assert rs_out.contains("L16: unsafe fn raw_ptr(&self) -> *const i64 { &self.x }")
    assert rs_out.contains("L17: pub unsafe fn drop_raw(&mut self) {")
    assert not rs_out.contains("local_val")

    let mg_out = tool_outline(dir, "sample.mg", 100)?
    assert mg_out.contains("L1: value struct Vec2 {")
    assert mg_out.contains("L4: linear struct Handle {")
    assert mg_out.contains("L7: pub value struct Point {")
    assert mg_out.contains("L10: pub linear struct Token {")
    assert mg_out.contains("L13: pub fn run_it() -> i64 {")

    let c_out = tool_outline(dir, "sample.c", 100)?
    assert c_out.contains("L1: typedef struct MgBuf {")
    assert c_out.contains("L4: typedef enum MgTag {")
    assert not c_out.contains("fwd_decl")
    assert c_out.contains("L8: static inline int64_t fast_add(int64_t a, int64_t b) {")
    assert c_out.contains("L12: MG_SIMD_INLINE void simd_mix(float *dst, const float *src) {")
    assert c_out.contains("L15: int64_t top_compute(int64_t x) {")
    assert not c_out.contains("local_sum")
    assert not c_out.contains("int64_t tmp")

    let none_roots: [str] = []
    let filtered = tool_outline_filtered(dir, "sample.c", 100, "SIMD", 0, 0, none_roots)?
    assert filtered.contains("symbols=1")
    assert filtered.contains("L12: MG_SIMD_INLINE void simd_mix")
    assert not filtered.contains("fast_add")

    let ranged = tool_outline_filtered(dir, "sample.rs", 100, "", 12, 16, none_roots)?
    assert ranged.contains("L12: pub(crate) fn step")
    assert ranged.contains("L16: unsafe fn raw_ptr")
    assert not ranged.contains("L1: pub(crate) struct Engine")
    assert not ranged.contains("L17: pub unsafe fn drop_raw")

    let coord = coordinator_new(200000, 20, 1, 1, 1)?
    let mut revs: Map<str, str> = {}
    let calls: [ToolCall] = [
        ToolCall(
            id: "o1",
            name: "outline",
            input_json: "{\"path\":\"sample.rs\",\"filter\":\"RAW\",\"start_line\":14,\"end_line\":18}"
        )
    ]
    let outs = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 1, calls, [], coord, mut revs, false, true, 0, 0)
    assert outs.len() == 1
    assert outs[0].ok
    assert outs[0].output.contains("L16: unsafe fn raw_ptr")
    assert outs[0].output.contains("L17: pub unsafe fn drop_raw")
    assert not outs[0].output.contains("L14: const fn size")
    let _ = exec_run("rm", ["-rf", dir], "/tmp", 5000)
}

test "write guards existing files over 300 lines unless force_overwrite is true" with fs, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_write_guard_{rand_u64()}"
    fs_mkdir_all(dir)?

    let sb = StrBuf.new(8192)
    let mut ln: i64 = 1
    while ln <= 320 {
        sb.push(f"row_{ln} = {ln}\n")
        ln += 1
    }
    let big_body = sb.to_str()

    let created = tool_write(dir, "huge.txt", "", big_body)?
    assert created.contains("ok path=huge.txt")
    let rev0 = file_rev(big_body)

    let blocked = tool_write(dir, "huge.txt", rev0, "rewritten\n")
    assert blocked.is_err()
    let err_msg = match blocked {
        Ok(_) => ""
        Err(e) => e
    }
    assert err_msg.contains("large_file_write_blocked: `huge.txt` has 320 lines (>300)")
    assert err_msg.contains("force_overwrite=true")
    assert classify_tool_rejection_reason("write", false, err_msg) == "large_file_write_blocked"
    assert fs_read_text(f"{dir}/huge.txt")? == big_body

    let coord = coordinator_new(200000, 20, 1, 1, 1)?
    let mut revs: Map<str, str> = {}
    let read_and_block: [ToolCall] = [
        ToolCall(id: "r1", name: "read", input_json: "{\"path\":\"huge.txt\",\"start_line\":1,\"max_lines\":10}"),
        ToolCall(id: "w1", name: "write", input_json: "{\"path\":\"huge.txt\",\"content\":\"nope\\n\"}")
    ]
    let outs1 = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 1, read_and_block, ["huge.txt"], coord, mut revs, true, false, 0, 0)
    assert outs1.len() == 2
    assert outs1[0].ok
    assert not outs1[1].ok
    assert outs1[1].output.contains("large_file_write_blocked:")
    assert fs_read_text(f"{dir}/huge.txt")? == big_body

    let forced: [ToolCall] = [
        ToolCall(id: "w2", name: "write", input_json: "{\"path\":\"huge.txt\",\"content\":\"replaced_body\\n\",\"force_overwrite\":true}")
    ]
    let outs2 = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 2, forced, ["huge.txt"], coord, mut revs, true, false, 0, 0)
    assert outs2.len() == 1
    assert outs2[0].ok
    assert fs_read_text(f"{dir}/huge.txt")? == "replaced_body\n"
    let _ = exec_run("rm", ["-rf", dir], "/tmp", 5000)
}

test "search supports context_lines and single-file rev tracking for direct edit" with fs, exec, env, fake_clock(1000), async, rand {
    let dir = f"/tmp/mage_search_ctx_rev_{rand_u64()}"
    fs_mkdir_all(f"{dir}/src")?

    let sb = StrBuf.new(1024)
    let mut i: i64 = 1
    while i <= 20 {
        if i == 4 {
            sb.push("alpha = NEEDLE_ONE\n")
        } else if i == 16 {
            sb.push("omega = NEEDLE_TWO\n")
        } else {
            sb.push(f"plain_line_{i} = {i}\n")
        }
        i += 1
    }
    let body = sb.to_str()
    fs_write_text(f"{dir}/src/my-target.txt", body)?
    fs_write_text(f"{dir}/src/other.txt", "other file content\n")?
    let expected_rev = file_rev(body)

    let none_roots: [str] = []
    let (single_out, single_m, _, _) = tool_search_fast_ex(dir, "NEEDLE", "src/my-target.txt", "", 50, none_roots, 2)?
    assert single_m == 2
    assert single_out.contains(f"rev={expected_rev}")
    assert single_out.contains("src/my-target.txt:2:")
    assert single_out.contains("- plain_line_2 = 2")
    assert single_out.contains("src/my-target.txt:4:")
    assert single_out.contains(": alpha = NEEDLE_ONE")
    assert single_out.contains("src/my-target.txt:6:")
    assert single_out.contains("--\n")
    assert single_out.contains("src/my-target.txt:14:")
    assert single_out.contains("src/my-target.txt:16:")
    assert single_out.contains(": omega = NEEDLE_TWO")
    assert single_out.contains("src/my-target.txt:18:")

    let (dir_out, dir_m, _, _) = tool_search_fast_ex(dir, "NEEDLE", "src", "", 50, none_roots, 1)?
    assert dir_m == 2
    let first_nl = dir_out.find("\n")
    let dir_hdr = if first_nl >= 0 { dir_out[..first_nl] } else { dir_out }
    assert not dir_hdr.contains("rev=")

    let coord = coordinator_new(200000, 20, 1, 1, 1)?
    let mut revs: Map<str, str> = {}
    let batch1: [ToolCall] = [
        ToolCall(
            id: "s1",
            name: "search",
            input_json: "{\"pattern\":\"NEEDLE\",\"path\":\"src/my-target.txt\",\"context_lines\":1}"
        )
    ]
    let outs1 = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 1, batch1, ["src/my-target.txt"], coord, mut revs, true, false, 0, 0)
    assert outs1.len() == 1
    assert outs1[0].ok
    assert outs1[0].output.contains(f"rev={expected_rev}")
    assert outs1[0].output.contains("plain_line_3 = 3")

    let batch2: [ToolCall] = [
        ToolCall(
            id: "e1",
            name: "edit",
            input_json: "{\"path\":\"src/my-target.txt\",\"edits\":[{\"old_text\":\"alpha = NEEDLE_ONE\",\"new_text\":\"alpha = FIXED_ONE\"},{\"old_text\":\"omega = NEEDLE_TWO\",\"new_text\":\"omega = FIXED_TWO\"}]}"
        )
    ]
    let outs2 = execute_tool_batch_with_state(dir, f"{dir}/.mage/spill", 2, batch2, ["src/my-target.txt"], coord, mut revs, true, false, 0, 0)
    assert outs2.len() == 1
    assert outs2[0].ok
    let updated = fs_read_text(f"{dir}/src/my-target.txt")?
    assert updated.contains("alpha = FIXED_ONE")
    assert updated.contains("omega = FIXED_TWO")
    assert not updated.contains("NEEDLE_ONE")
    assert not updated.contains("NEEDLE_TWO")
    let _ = exec_run("rm", ["-rf", dir], "/tmp", 5000)
}

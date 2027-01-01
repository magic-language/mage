enum RepoKind {
    Magic
    Rust
    Go
    Python
    JsTs
    Unknown
}

enum VerifyOutcome {
    Passed
    Failed
    TimedOut
    HardTimeout
    NoVerifier
    ToolMissing
    InfraError
}

struct VerifyPlan {
    repo_kind: RepoKind
    command: str
    timeout_ms: i64
    source: str
    has_verifier: bool
}

struct VerifyResult {
    outcome: VerifyOutcome
    repo_kind: RepoKind
    command: str
    exit_code: i64
    duration_ms: i64
    stdout: str
    stderr: str
    summary: str
}

fn repo_kind_str(k: RepoKind) -> str {
    return match k {
        RepoKind.Magic => "magic"
        RepoKind.Rust => "rust"
        RepoKind.Go => "go"
        RepoKind.Python => "python"
        RepoKind.JsTs => "js_ts"
        RepoKind.Unknown => "unknown"
    }
}

fn verify_outcome_str(o: VerifyOutcome) -> str {
    return match o {
        VerifyOutcome.Passed => "passed"
        VerifyOutcome.Failed => "failed"
        VerifyOutcome.TimedOut => "timed_out"
        VerifyOutcome.HardTimeout => "hard_timeout"
        VerifyOutcome.NoVerifier => "no_verifier"
        VerifyOutcome.ToolMissing => "tool_missing"
        VerifyOutcome.InfraError => "infra_error"
    }
}

fn verify_outcome_blocks_merge(o: VerifyOutcome) -> bool {
    return match o {
        VerifyOutcome.Passed => false
        VerifyOutcome.NoVerifier => false
        VerifyOutcome.Failed => true
        VerifyOutcome.TimedOut => true
        VerifyOutcome.HardTimeout => true
        VerifyOutcome.ToolMissing => true
        VerifyOutcome.InfraError => true
    }
}

priv fn verify_path_exists(repo_dir: str, name: str) -> bool needs { fs } {
    let full = f"{repo_dir}/{name}"
    return match fs_exists(full) {
        Ok(b) => b
        Err(_) => false
    }
}

priv fn json_find_key(content: str, key: str, start_at: i64) -> i64 {
    let needle = f"\"{key}\""
    if start_at < 0 {
        return -1
    }
    if start_at >= content.len() {
        return -1
    }
    let region = content[start_at..]
    let idx = region.find(needle)
    if idx < 0 {
        return -1
    }
    return start_at + idx
}

priv fn json_scan_string(content: str, from_idx: i64) -> str {
    let sb = StrBuf.new(64)
    let total = content.len()
    let mut i = from_idx
    while i < total {
        let b = content.byte_at(i)
        if b == 92 {
            if i + 1 < total {
                sb.push(content[i + 1..i + 2])
            }
            i += 2
            continue
        }
        if b == 34 {
            break
        }
        sb.push(content[i..i + 1])
        i += 1
    }
    return sb.to_str()
}

priv fn json_pluck_string_value(content: str, key: str) -> str {
    let needle = f"\"{key}\""
    let key_len = needle.len()
    let mut at = 0
    while at < content.len() {
        let idx = json_find_key(content, key, at)
        if idx < 0 {
            break
        }
        let after_key = idx + key_len
        at = after_key
        if after_key >= content.len() {
            break
        }
        let rest = content[after_key..]
        let colon = rest.find(":")
        if colon < 0 {
            continue
        }
        let after_colon = after_key + colon + 1
        if after_colon >= content.len() {
            break
        }
        let tail = content[after_colon..]
        let open_q = tail.find("\"")
        if open_q < 0 {
            break
        }
        let value = json_scan_string(content, after_colon + open_q + 1)
        let trimmed = value.trim()
        if trimmed != "" {
            return trimmed
        }
    }
    return ""
}

priv fn verify_path_is_file(repo_dir: str, name: str) -> bool needs { fs } {
    if not verify_path_exists(repo_dir, name) {
        return false
    }
    let full = f"{repo_dir}/{name}"
    if fs_is_dir(full) {
        return false
    }
    return true
}

fn detect_repo_kind(repo_dir: str) -> RepoKind needs { fs } {
    if verify_path_is_file(repo_dir, "magic.toml") {
        return RepoKind.Magic
    }
    if verify_path_is_file(repo_dir, "Cargo.toml") {
        return RepoKind.Rust
    }
    if verify_path_is_file(repo_dir, "go.mod") {
        return RepoKind.Go
    }
    if verify_path_is_file(repo_dir, "pyproject.toml") or verify_path_is_file(repo_dir, "pytest.ini") or verify_path_is_file(repo_dir, "setup.py") or verify_path_is_file(repo_dir, "requirements.txt") {
        return RepoKind.Python
    }
    if verify_path_is_file(repo_dir, "package.json") or verify_path_is_file(repo_dir, "tsconfig.json") {
        return RepoKind.JsTs
    }
    return RepoKind.Unknown
}

priv fn js_package_manager_cmd(repo_dir: str) -> str needs { fs } {
    if verify_path_exists(repo_dir, "pnpm-lock.yaml") {
        return "pnpm test"
    }
    if verify_path_exists(repo_dir, "yarn.lock") {
        return "yarn test"
    }
    return "npm test"
}

priv fn js_test_script(repo_dir: str) -> str needs { fs } {
    let pkg_path = f"{repo_dir}/package.json"
    let content = match fs_read_text(pkg_path) {
        Ok(c) => c
        Err(_) => return ""
    }
    if content.trim() == "" {
        return ""
    }
    if not content.contains("\"scripts\"") {
        return ""
    }
    let script = json_pluck_string_value(content, "test")
    let trimmed = script.trim()
    if trimmed == "" {
        return ""
    }
    if trimmed.to_lower().contains("no test specified") {
        return ""
    }
    return trimmed
}

priv fn python_verify_cmd(repo_dir: str) -> str needs { fs } {
    if verify_path_is_file(repo_dir, "pytest.ini") or verify_path_is_file(repo_dir, "pyproject.toml") {
        return "pytest -q"
    }
    let tests_dir = f"{repo_dir}/tests"
    if fs_is_dir(tests_dir) {
        return "pytest -q"
    }
    return "python3 -m unittest discover"
}

priv fn magic_verify_cmd() -> str {
    return "${MAGIC_BIN:-magic} check && ${MAGIC_BIN:-magic} test"
}

priv fn verify_no_plan(kind: RepoKind) -> VerifyPlan {
    return VerifyPlan(
        repo_kind: kind,
        command: "",
        timeout_ms: 120000,
        source: "none",
        has_verifier: false
    )
}

priv fn verify_auto_plan(kind: RepoKind, command: str) -> VerifyPlan {
    return VerifyPlan(
        repo_kind: kind,
        command: command,
        timeout_ms: 120000,
        source: "auto",
        has_verifier: true
    )
}

fn discover_verify_plan(repo_dir: str, override_cmd: str) -> VerifyPlan needs { fs } {
    let kind = detect_repo_kind(repo_dir)
    let trimmed = override_cmd.trim()
    if trimmed != "" {
        return VerifyPlan(
            repo_kind: kind,
            command: trimmed,
            timeout_ms: 120000,
            source: "override",
            has_verifier: true
        )
    }
    if kind == RepoKind.Magic {
        return verify_auto_plan(kind, magic_verify_cmd())
    }
    if kind == RepoKind.Rust {
        return verify_auto_plan(kind, "cargo test")
    }
    if kind == RepoKind.Go {
        return verify_auto_plan(kind, "go test ./...")
    }
    if kind == RepoKind.Python {
        return verify_auto_plan(kind, python_verify_cmd(repo_dir))
    }
    if kind == RepoKind.JsTs {
        let script = js_test_script(repo_dir)
        if script == "" {
            return verify_no_plan(kind)
        }
        return verify_auto_plan(kind, js_package_manager_cmd(repo_dir))
    }
    return verify_no_plan(kind)
}

priv fn clip_output(s: str, max_bytes: i64) -> str {
    if s.len() <= max_bytes {
        return s
    }
    return s[..max_bytes]
}

priv fn first_line_of(s: str) -> str {
    let mut out = ""
    for line in s.lines() {
        let trimmed = line.trim()
        if trimmed != "" {
            out = trimmed
            break
        }
    }
    if out.len() > 160 {
        return out[..160]
    }
    return out
}

priv fn verify_make_summary(outcome: VerifyOutcome, kind: RepoKind, exit_code: i64, dur: i64, detail: str) -> str {
    let base = f"{repo_kind_str(kind)} verify {verify_outcome_str(outcome)} exit={exit_code} in {dur}ms"
    if detail == "" {
        return base
    }
    return f"{base}: {detail}"
}

priv fn looks_like_missing_tool(stderr: str) -> bool {
    let lowered = stderr.to_lower()
    if lowered.contains("command not found") {
        return true
    }
    if lowered.contains("not found") {
        return true
    }
    if lowered.contains("no such file or directory") {
        return true
    }
    return false
}

priv fn looks_like_timeout_err(msg: str) -> bool {
    let lowered = msg.to_lower()
    if lowered.contains("timeout") {
        return true
    }
    if lowered.contains("timed out") {
        return true
    }
    return false
}

fn run_verify_plan(repo_dir: str, plan: VerifyPlan) -> VerifyResult needs { exec, clock, env } {
    return run_verify_plan_deadline(repo_dir, plan, 0)
}

fn exec_verifier_deadline(repo_dir: str, command: str, timeout_ms: i64, deadline_ms: i64) -> Result<(i64, str, str), str> needs { exec, clock } {
    let remaining = if deadline_ms > 0 { deadline_ms - now_ms() } else { timeout_ms }
    if remaining <= 0 {
        return Err("hard_timeout")
    }
    let env_map: Map<str, str> = {}
    let res = exec_run_ex("/bin/sh", ["-c", command], repo_dir, env_map, "", min(timeout_ms, remaining))
    if deadline_ms > 0 {
        if now_ms() >= deadline_ms {
            return Err("hard_timeout")
        }
        match res {
            Err(e) { if e == "timeout" and remaining <= timeout_ms { return Err("hard_timeout") } }
            Ok(_) {}
        }
    }
    return res
}

fn run_verify_plan_deadline(repo_dir: str, plan: VerifyPlan, deadline_ms: i64) -> VerifyResult needs { exec, clock, env } {
    let t0 = now_ms()
    let _ = env_get("PATH")
    let cmd_trimmed = plan.command.trim()
    if not plan.has_verifier or cmd_trimmed == "" {
        let dur0 = max(now_ms() - t0, 0)
        return VerifyResult(
            outcome: VerifyOutcome.NoVerifier,
            repo_kind: plan.repo_kind,
            command: plan.command,
            exit_code: 0,
            duration_ms: dur0,
            stdout: "",
            stderr: "",
            summary: verify_make_summary(VerifyOutcome.NoVerifier, plan.repo_kind, 0, dur0, "no verifier discovered")
        )
    }
    let timeout = if plan.timeout_ms > 0 {
        plan.timeout_ms
    } else {
        120000
    }
    let res = exec_verifier_deadline(repo_dir, cmd_trimmed, timeout, deadline_ms)
    let dur = max(now_ms() - t0, 0)
    match res {
        Err(e) => {
            let outcome = if e == "hard_timeout" {
                VerifyOutcome.HardTimeout
            } else if looks_like_timeout_err(e) {
                VerifyOutcome.TimedOut
            } else {
                VerifyOutcome.InfraError
            }
            let msg = clip_output(e, 16384)
            return VerifyResult(
                outcome: outcome,
                repo_kind: plan.repo_kind,
                command: plan.command,
                exit_code: -1,
                duration_ms: dur,
                stdout: "",
                stderr: msg,
                summary: verify_make_summary(outcome, plan.repo_kind, -1, dur, first_line_of(msg))
            )
        }
        Ok(tup) {
            let (rc, stdout_raw, stderr_raw) = tup
            let out_bounded = clip_output(stdout_raw, 16384)
            let err_bounded = clip_output(stderr_raw, 16384)
            let outcome = if rc == 0 {
                VerifyOutcome.Passed
            } else if rc == 127 {
                VerifyOutcome.ToolMissing
            } else if looks_like_missing_tool(stderr_raw) {
                VerifyOutcome.ToolMissing
            } else {
                VerifyOutcome.Failed
            }
            let detail = if outcome == VerifyOutcome.Passed {
                first_line_of(stdout_raw)
            } else if stderr_raw.trim() != "" {
                first_line_of(err_bounded)
            } else {
                first_line_of(out_bounded)
            }
            return VerifyResult(
                outcome: outcome,
                repo_kind: plan.repo_kind,
                command: plan.command,
                exit_code: rc,
                duration_ms: dur,
                stdout: out_bounded,
                stderr: err_bounded,
                summary: verify_make_summary(outcome, plan.repo_kind, rc, dur, detail)
            )
        }
    }
}

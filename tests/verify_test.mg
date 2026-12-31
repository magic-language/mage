import ../src/verify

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

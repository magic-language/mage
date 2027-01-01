import ../src/main

priv fn checked(dir: str, script: str) -> Result<str, str> needs { exec } {
    let (code, out, err) = exec_run_ex("sh", ["-ec", script], dir, {}, "", 15000)?
    if code != 0 { return Err(f"fixture exit {code}: {script}\n{out}\n{err}") }
    return Ok(out.trim())
}

priv fn init_fixture(root: str, setup: str) -> Result<str, str> needs { fs, exec } {
    let dir = f"{root}/repo"
    fs_mkdir_all(dir)?
    fs_chmod(root, 448)?
    let _ = checked(dir, r#"
git init -qb main
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
git config core.filemode true
git config commit.gpgsign false
printf '.mage/\n__pycache__/\n' > .gitignore
echo before >old.txt
"# + setup + r#"
git add -A
git commit -qm base
git tag base
"#)?
    return Ok(dir)
}

priv fn dispose(root: str) needs { exec } {
    let _ = exec_run("sh", ["-c", r#"
if cd "$1/repo"; then
    git worktree list --porcelain | awk '/^worktree /{print substr($0,10)}' | while IFS= read -r w; do
        case "$w" in
            /tmp/mage_wt_*|/tmp/mage_delegate_*|/tmp/mage_repair_*|/tmp/mage_refinery_*)
                git worktree remove --force -- "$w" 2>/dev/null || continue
                parent=$(dirname -- "$w")
                case "$parent" in
                    /tmp/mage_wt_*|/tmp/mage_delegate_*|/tmp/mage_repair_*) rmdir -- "$parent" 2>/dev/null || true ;;
                esac
                case "$parent" in
                    /tmp/mage_repair_*) rmdir -- "$(dirname -- "$parent")" 2>/dev/null || true ;;
                esac
                ;;
        esac
    done
fi
cd /tmp && rm -rf -- "$1"
"#, "cleanup", root], "/tmp", 15000)
}

priv fn unchanged(dir: str) -> Result<void, str> needs { exec } {
    let _ = checked(dir, r#"
test "$(git rev-parse HEAD)" = "$(git rev-parse base)"
git diff --quiet base --
git diff --cached --quiet base --
test -z "$(git ls-files -o --exclude-standard)"
"#)?
    return Ok()
}

priv fn candidate(root: str, linked: bool) -> Result<(str, str), str> needs { fs, exec } {
    let repo = init_fixture(root, "mkdir reports\necho weekly >reports/old.txt\nchmod 0644 reports/old.txt")?
    let _ = checked(repo, r#"
git switch -qc rename
git mv reports/old.txt reports/new.txt
git commit -qm rename
git switch -q main
"#)?
    let mut base = repo
    if linked {
        base = f"{root}/owner"
        let _ = checked(repo, f"git switch -qc parked\ngit worktree add -q {base} main")?
    }
    let _ = checked(base, "chmod 0700 reports\nchmod 0644 reports/old.txt")?
    return Ok((repo, base))
}

priv fn renamed() -> str {
    return r#"grep -qx weekly reports/new.txt && test ! -e reports/old.txt && test "$(stat -c %a reports)" = 700"#
}

priv fn rename_check(linked: bool, transaction: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let root = f"/tmp/v536_rename_{rand_u64()}"
    defer dispose(root)
    let (repo, base) = candidate(root, linked)?
    if transaction {
        let hook = f"{repo}/.git/hooks/reference-transaction"
        fs_write_text(hook, f"#!/bin/sh\nif test \"$1\" = prepared && grep -q ' refs/heads/main$'; then stat -c %a {base}/reports >{root}/during; fi\n")?
        fs_chmod(hook, 448)?
    }
    let res = integrate_branch_isolated(repo, "main", "rename", "reports", renamed(), 10000)?
    assert res.ok and res.verify_exit_code == 0
    let head = checked(base, "git rev-parse HEAD")?
    let tree = checked(base, "git rev-parse 'HEAD^{tree}'")?
    assert res.merged_sha == head and res.tree_sha == tree
    assert evidence_matches_rev(res.evidence, head, tree)
    let _ = checked(base, renamed())?
    assert checked(base, "git status --porcelain")? == ""
    if transaction { assert fs_read_text(f"{root}/during")?.trim() == "700" }
    if linked { unchanged(repo)? }
    return Ok()
}

priv fn mid_verify(kind: str, linked: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let root = f"/tmp/v536_drift_{rand_u64()}"
    defer dispose(root)
    let (repo, base) = candidate(root, linked)?
    let mut change = ""
    if kind == "base_mode" {
        change = f"chmod 0710 {base}/reports"
    } else if kind == "base_file_mode" {
        change = f"chmod 0600 {base}/reports/old.txt"
    } else if kind == "base_head" {
        change = f"git -C {base} commit -qm concurrent --allow-empty"
    } else if kind == "base_index" {
        change = f"echo human >{base}/old.txt && git -C {base} add old.txt"
    } else if kind == "base_draft" {
        change = f"echo draft >{base}/reports/old.txt"
    } else if kind == "ignored" {
        change = f"echo /reports/new.txt >>{repo}/.git/info/exclude && echo local >{base}/reports/new.txt"
    } else if kind == "marker" {
        change = f"mkdir {repo}/.git/mage-promotion-uncertain && echo inspect >{repo}/.git/mage-promotion-uncertain/owner"
    } else if kind == "verify_mode" {
        change = "chmod 0755 reports"
    } else if kind == "verify_file_mode" {
        change = "chmod 0600 reports/new.txt"
    } else if kind == "verify_head" {
        change = "git commit --allow-empty -qm later"
    } else if kind == "verify_bytes" {
        change = "echo untested >reports/new.txt"
    } else {
        return Err(kind)
    }
    let cmd = renamed() + f" && ({change}) && echo reached >{root}/gate"
    let res = integrate_branch_isolated(repo, "main", "rename", "drift", cmd, 10000)?
    assert fs_read_text(f"{root}/gate")? == "reached\n"
    assert not res.ok and res.verify_exit_code == 0
    if kind == "base_head" {
        assert checked(base, "git log -1 --format=%s")? == "concurrent"
        assert checked(base, "git rev-parse HEAD^")? == checked(base, "git rev-parse base")?
    } else {
        assert checked(base, "git rev-parse HEAD")? == checked(base, "git rev-parse base")?
    }
    if kind == "base_index" {
        assert checked(base, "git show :old.txt")? == "human"
        assert fs_read_text(f"{base}/old.txt")? == "human\n"
    }
    if kind == "ignored" {
        assert fs_read_text(f"{base}/reports/new.txt")? == "local\n"
    } else {
        assert not fs_exists(f"{base}/reports/new.txt")?
    }
    let expected_dir = if kind == "base_mode" { "710" } else { "700" }
    let expected_file = if kind == "base_file_mode" { "600" } else { "644" }
    let expected_text = if kind == "base_draft" { "draft\n" } else { "weekly\n" }
    assert checked(base, "stat -c %a reports")? == expected_dir
    assert checked(base, "stat -c %a reports/old.txt")? == expected_file
    assert fs_read_text(f"{base}/reports/old.txt")? == expected_text
    if kind == "marker" {
        assert fs_read_text(f"{repo}/.git/mage-promotion-uncertain/owner")? == "inspect\n"
    }
    if linked { unchanged(repo)? }
    return Ok()
}

priv fn interrupted_transaction(linked: bool, phase: str) -> Result<void, str> needs { fs, exec, rand, clock } {
    let root = f"/tmp/v536_transaction_{rand_u64()}"
    defer dispose(root)
    let (repo, base) = candidate(root, linked)?
    let _ = checked(base, "chmod 0600 reports/old.txt")?
    let hook = f"{repo}/.git/hooks/reference-transaction"
    fs_write_text(hook, f"#!/bin/sh\nif test \"$1\" = {phase} && grep -q ' refs/heads/main$'; then touch {root}/entered; sleep 6; touch {root}/late; fi\n")?
    fs_chmod(hook, 448)?
    let res = integrate_branch_isolated_owned_deadline(repo, "main", "rename", "timeout", renamed(), 10000, ["reports/old.txt", "reports/new.txt"], false, now_ms() + 2500)?
    assert fs_exists(f"{root}/entered")? and not fs_exists(f"{root}/late")?
    assert not res.ok
    let marker = f"{repo}/.git/mage-promotion-uncertain"
    if phase == "prepared" {
        unchanged(base)?
        assert fs_read_text(f"{base}/reports/old.txt")? == "weekly\n"
        assert checked(base, "stat -c %a reports/old.txt")? == "600"
        assert not fs_exists(f"{base}/reports/new.txt")?
        assert not fs_exists(marker)?
    } else {
        assert checked(base, "git rev-parse HEAD")? == res.merged_sha
        assert res.error_msg.contains("advanced") or res.error_msg.contains("uncertain")
        if fs_exists(marker)? {
            let blocked = integrate_branch_isolated(repo, "main", "rename", "blocked", "true", 10000)?
            assert not blocked.ok
            assert fs_exists(marker)?
        } else {
            let _ = checked(base, renamed())?
            assert checked(base, "git status --porcelain")? == ""
        }
    }
    assert checked(base, "stat -c %a reports")? == "700"
    if not fs_exists(marker)? {
        let _ = checked(base, r#"
test ! -e "$(git rev-parse --absolute-git-dir)/index.lock"
test ! -e "$(git rev-parse --absolute-git-dir)/HEAD.lock"
test ! -e "$(git rev-parse --git-common-dir)/refs/heads/main.lock"
"#)?
    }
    return Ok()
}

priv fn two_candidates(linked: bool) -> Result<void, str> needs { fs, exec, rand, clock } {
    let root = f"/tmp/v536_parallel_{rand_u64()}"
    defer dispose(root)
    let (repo, base) = candidate(root, linked)?
    let a = create_integration_worktree(repo, "main", "first")?
    let b = create_integration_worktree(repo, "main", "second")?
    assert a.base_sha == b.base_sha
    let ha = checked(a.worktree_path, "echo first >a\ngit add a\ngit commit -qm first\ngit rev-parse HEAD")?
    let hb = checked(b.worktree_path, "echo second >b\ngit add b\ngit commit -qm second\ngit rev-parse HEAD")?
    let ta = checked(a.worktree_path, "git rev-parse 'HEAD^{tree}'")?
    let tb = checked(b.worktree_path, "git rev-parse 'HEAD^{tree}'")?
    promote_integration_commit(a, ha, ta)?
    assert promote_integration_commit(b, hb, tb).is_err()
    assert checked(base, "git rev-parse HEAD")? == ha
    assert fs_read_text(f"{base}/a")? == "first\n"
    assert not fs_exists(f"{base}/b")?
    assert fs_read_text(f"{b.worktree_path}/b")? == "second\n"
    assert checked(base, "git status --porcelain")? == ""
    assert not fs_exists(f"{repo}/.git/mage-promotion-uncertain")?
    let _ = cleanup_integration_worktree(a)?
    let _ = cleanup_integration_worktree(b)?
    return Ok()
}

test "renaming the only file in a private directory keeps its verified mode on main" with fs, exec, rand, fake_clock(536001) {
    rename_check(false, false)?
}

test "linked base owns its own directory policy" with fs, exec, rand, fake_clock(536001) {
    rename_check(true, false)?
}

test "no transient directory widening during a prepared promotion" with fs, exec, rand, fake_clock(536001) {
    rename_check(false, true)?
    rename_check(true, true)?
}

test "reject stale evidence when directory policy changed in the owning checkout" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_mode", false)?
    mid_verify("base_mode", true)?
}

test "reject stale evidence when source file permissions changed in the owning checkout" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_file_mode", false)?
    mid_verify("base_file_mode", true)?
}

test "reject stale evidence when another writer advanced the branch with identical tree bytes" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_head", false)?
    mid_verify("base_head", true)?
}

test "reject stale evidence when a human staged an independent edit" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_index", false)?
    mid_verify("base_index", true)?
}

test "reject stale evidence when the source gained unstaged draft contents" with fs, exec, rand, fake_clock(536001) {
    mid_verify("base_draft", false)?
    mid_verify("base_draft", true)?
}

test "reject stale evidence when an ignored draft appeared at the rename destination" with fs, exec, rand, fake_clock(536001) {
    mid_verify("ignored", false)?
    mid_verify("ignored", true)?
}

test "reject stale evidence when another transaction acquired the common marker" with fs, exec, rand, fake_clock(536001) {
    mid_verify("marker", false)?
    mid_verify("marker", true)?
}

test "reject stale evidence when verification changed directory permissions" with fs, exec, rand, fake_clock(536001) {
    mid_verify("verify_mode", false)?
    mid_verify("verify_mode", true)?
}

test "reject stale evidence when verification changed file permissions without changing Git mode" with fs, exec, rand, fake_clock(536001) {
    mid_verify("verify_file_mode", false)?
    mid_verify("verify_file_mode", true)?
}

test "reject stale evidence when verification committed an identical tree" with fs, exec, rand, fake_clock(536001) {
    mid_verify("verify_head", false)?
    mid_verify("verify_head", true)?
}

test "reject stale evidence when verification rewrote tracked content" with fs, exec, rand, fake_clock(536001) {
    mid_verify("verify_bytes", false)?
    mid_verify("verify_bytes", true)?
}

test "primary prepared timeout restores private source and ancestor modes" with fs, exec, rand, fake_clock(536001) {
    interrupted_transaction(false, "prepared")?
}

test "primary committed timeout requires a verified checkout or persistent uncertainty" with fs, exec, rand, fake_clock(536001) {
    interrupted_transaction(false, "committed")?
}

test "primary stale parallel candidate cannot replace a just promoted sibling" with fs, exec, rand, fake_clock(536001) {
    two_candidates(false)?
}

test "linked prepared timeout restores private source and ancestor modes" with fs, exec, rand, fake_clock(536001) {
    interrupted_transaction(true, "prepared")?
}

test "linked committed timeout requires a verified checkout or persistent uncertainty" with fs, exec, rand, fake_clock(536001) {
    interrupted_transaction(true, "committed")?
}

test "linked stale parallel candidate cannot replace a just promoted sibling" with fs, exec, rand, fake_clock(536001) {
    two_candidates(true)?
}

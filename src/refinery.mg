import oracle

struct IntegrationWorktree {
    repo_dir: str
    worktree_path: str
    temp_branch: str
    base_branch: str
    base_sha: str
}

struct WorktreeEntry {
    path: str
    branch: str
}

struct RevisionEvidence {
    task_id: str
    tree_sha: str
    head_sha: str
    verify_cmd: str
    verify_status: str
    verify_passed: bool
    verify_exit_code: i64
    checked_at_ms: i64
}

struct IsolatedMergeResult {
    ok: bool
    merged_sha: str
    tree_sha: str
    failure_phase: str
    conflicts: i64
    verify_status: str
    verify_exit_code: i64
    verify_output: str
    error_msg: str
    evidence: RevisionEvidence
}

fn evidence_matches_rev(ev: RevisionEvidence, current_head_sha: str, current_tree_sha: str) -> bool {
    if not ev.verify_passed {
        return false
    }
    if ev.verify_cmd.trim() == "" or ev.verify_status != "passed" {
        return false
    }
    let ch = current_head_sha.trim()
    let ct = current_tree_sha.trim()
    if ch == "" or ct == "" {
        return false
    }
    if ch == "rev_error" or ct == "rev_error" or ch.starts_with("rev_error") or ct.starts_with("rev_error") {
        return false
    }
    if ev.head_sha == "rev_error" or ev.tree_sha == "rev_error" or ev.head_sha.starts_with("rev_error") or ev.tree_sha.starts_with("rev_error") {
        return false
    }
    return ev.head_sha == ch and ev.tree_sha == ct
}

priv fn rf_git(repo_dir: str, git_args: [str], timeout_ms: i64) -> Result<(i64, str, str), str> needs { exec } {
    let env_map: Map<str, str> = {}
    return exec_run_ex("git", git_args, repo_dir, env_map, "", timeout_ms)
}

priv fn rf_check_deadline(hard_deadline_ms: i64) -> Result<void, str> needs { clock } {
    if hard_deadline_ms > 0 and now_ms() >= hard_deadline_ms {
        return Err("hard_timeout before promotion")
    }
    return Ok()
}

priv fn rf_exec_deadline(cmd: str, args: [str], cwd: str, timeout_ms: i64, hard_deadline_ms: i64, promoting: bool) -> Result<(i64, str, str), str> needs { clock, exec } {
    let mut budget = timeout_ms
    let mut deadline_limited = false
    if hard_deadline_ms > 0 {
        let remaining = hard_deadline_ms - now_ms()
        if remaining <= 0 {
            return Err("hard_timeout before promotion")
        }
        deadline_limited = remaining <= timeout_ms
        budget = min(timeout_ms, max(remaining, 1))
    }
    let env_map: Map<str, str> = {}
    let outcome = exec_run_ex(cmd, args, cwd, env_map, "", budget)
    match outcome {
        Err(e) {
            if e == "timeout" and deadline_limited {
                return Err("hard_timeout before promotion")
            }
        }
        Ok(t) {
            let (rc, _, _) = t
            if promoting and rc == 0 {
                return outcome
            }
        }
    }
    rf_check_deadline(hard_deadline_ms)?
    return outcome
}

priv fn rf_git_deadline(repo_dir: str, args: [str], timeout_ms: i64, hard_deadline_ms: i64) -> Result<(i64, str, str), str> needs { clock, exec } {
    return rf_exec_deadline("git", args, repo_dir, timeout_ms, hard_deadline_ms, false)
}
priv fn rf_clip(s: str, max_len: i64) -> str {
    let lim = if max_len < 0 {
        0
    } else {
        max_len
    }
    if s.len() <= lim {
        return s
    }
    return s[..lim]
}

priv fn rf_count_lines(raw: str) -> i64 {
    let mut n: i64 = 0
    for line in raw.lines() {
        if line.trim() != "" {
            n += 1
        }
    }
    return n
}

priv fn rf_symbolic_head_ref(repo_dir: str, hard_deadline_ms: i64) -> Result<str, str> needs { clock, exec } {
    let (rc, out, err) = rf_git_deadline(repo_dir, ["symbolic-ref", "--quiet", "--short", "HEAD"], 10000, hard_deadline_ms)?
    if rc == 0 {
        return Ok(out.trim())
    }
    let det_rc = rf_git_deadline(repo_dir, ["rev-parse", "--verify", "HEAD"], 10000, hard_deadline_ms)
    match det_rc {
        Ok(t) {
            let (drc, _, _) = t
            if drc == 0 {
                return Ok("")
            }
        }
        Err(e) {
            if e == "hard_timeout before promotion" {
                return Err(e)
            }
        }
    }
    return Err(f"symbolic_ref_failed: git symbolic-ref failed (rc={rc}): {rf_clip(err.trim(), 300)}")
}

priv fn rf_list_worktrees(repo_dir: str, hard_deadline_ms: i64) -> Result<[WorktreeEntry], str> needs { clock, exec } {
    let (rc, out, err) = rf_git_deadline(repo_dir, ["worktree", "list", "--porcelain"], 15000, hard_deadline_ms)?
    if rc != 0 {
        return Err(f"worktree_list_failed: git worktree list failed (rc={rc}): {rf_clip(err.trim(), 300)}")
    }
    let mut entries: [WorktreeEntry] = []
    let mut cur_path = ""
    let mut cur_branch = ""
    let mut open = false
    for line in out.lines() {
        let mut t = line
        if t.ends_with("\r") {
            t = t[..t.len() - 1]
        }
        if t.trim() == "" {
            if open {
                entries.push(WorktreeEntry(path: cur_path, branch: cur_branch))
            }
            cur_path = ""
            cur_branch = ""
            open = false
            continue
        }
        if t.starts_with("worktree ") {
            if open {
                entries.push(WorktreeEntry(path: cur_path, branch: cur_branch))
            }
            cur_path = unquote_git_path(t[9..])
            cur_branch = ""
            open = true
            continue
        }
        if t.starts_with("branch ") {
            cur_branch = t[7..].trim()
        }
    }
    if open {
        entries.push(WorktreeEntry(path: cur_path, branch: cur_branch))
    }
    return Ok(entries)
}

priv fn rf_find_worktree_owner(repo_dir: str, branch_ref: str, hard_deadline_ms: i64) -> Result<str, str> needs { clock, exec } {
    let entries = rf_list_worktrees(repo_dir, hard_deadline_ms)?
    for e in entries {
        if e.branch == branch_ref and e.path != "" {
            return Ok(e.path)
        }
    }
    return Ok("")
}

priv fn rf_strip_slashes(p: str) -> str {
    let mut s = p.trim()
    while s.len() > 1 and s.ends_with("/") {
        s = s[..s.len() - 1]
    }
    if s.len() > 1 and s.starts_with("/") {
        s = s[1..]
    }
    return s
}

priv fn rf_same_path(a: str, b: str) -> bool {
    let sa = rf_strip_slashes(a)
    let sb = rf_strip_slashes(b)
    if sa == "" or sb == "" {
        return false
    }
    return sa == sb
}

priv fn rf_is_octal_byte(b: i64) -> bool {
    return b >= 48 and b <= 55
}

fn unquote_git_path(raw: str) -> str {
    let mut s = raw
    if s.ends_with("\r") {
        s = s[..s.len() - 1]
    }
    if s.len() < 2 or not s.starts_with("\"") or not s.ends_with("\"") {
        return s
    }
    let inner = s[1..s.len() - 1]
    let n = inner.len()
    let mut out: [u8] = []
    let mut i: i64 = 0
    while i < n {
        let b = inner.byte_at(i)
        if b == 92 and i + 1 < n {
            let nxt = inner.byte_at(i + 1)
            if rf_is_octal_byte(nxt) and i + 3 < n and rf_is_octal_byte(inner.byte_at(i + 2)) and rf_is_octal_byte(inner.byte_at(i + 3)) {
                let d0 = nxt - 48
                let d1 = inner.byte_at(i + 2) - 48
                let d2 = inner.byte_at(i + 3) - 48
                let val = (d0 * 64 + d1 * 8 + d2) % 256
                out.push(u8(val))
                i += 4
                continue
            }
            if nxt == 110 {
                out.push(u8(10))
            } else if nxt == 114 {
                out.push(u8(13))
            } else if nxt == 116 {
                out.push(u8(9))
            } else if nxt == 98 {
                out.push(u8(8))
            } else if nxt == 102 {
                out.push(u8(12))
            } else if nxt == 97 {
                out.push(u8(7))
            } else if nxt == 118 {
                out.push(u8(11))
            } else if nxt == 34 {
                out.push(u8(34))
            } else if nxt == 92 {
                out.push(u8(92))
            } else {
                out.push(u8(nxt))
            }
            i += 2
            continue
        }
        out.push(u8(b))
        i += 1
    }
    return match bytes_to_str(out) {
        Ok(decoded) => decoded
        Err(_) => inner
    }
}

priv fn rf_str_in_list(items: [str], needle: str) -> bool {
    for it in items {
        if it == needle {
            return true
        }
    }
    return false
}

priv fn rf_resolve_link(link_path: str, target: str) -> str {
    let mut t = target
    while t.len() > 0 {
        let b = t.byte_at(t.len() - 1)
        if b == 10 or b == 13 {
            t = t[..t.len() - 1]
            continue
        }
        break
    }
    let mut parts: [str] = []
    for seg in link_path.split("/") {
        if seg == "" or seg == "." {
            continue
        }
        parts.push(seg)
    }
    if parts.len() > 0 {
        let _ = parts.pop()
    }
    for seg in t.split("/") {
        if seg == "" or seg == "." {
            continue
        }
        if seg == ".." {
            if parts.len() > 0 {
                let _ = parts.pop()
            }
            continue
        }
        parts.push(seg)
    }
    if parts.len() == 0 {
        return ""
    }
    return str_join(parts, "/")
}

priv fn rf_scope_check(
    wp: str,
    base_sha: str,
    owned_files: [str],
    allow_unrestricted: bool,
    hard_deadline_ms: i64
) -> Result<void, str> needs { clock, exec } {
    let base = base_sha.trim()
    if base == "" {
        return Err("scope_check_failed: base sha is empty")
    }
    let (ns_rc, ns_out, ns_err) = rf_git_deadline(
        wp,
        ["-c", "core.quotePath=false", "diff", "--name-status", "-M", f"{base}..HEAD"],
        15000, hard_deadline_ms
    )?
    if ns_rc != 0 {
        return Err(f"scope_check_failed: git diff --name-status failed (rc={ns_rc}): {rf_clip(ns_err.trim(), 300)}")
    }
    verify_diff_name_status_ownership(ns_out, owned_files, allow_unrestricted)?
    verify_rename_contract_scope(ns_out)?
    let changed = parse_git_name_status_paths(ns_out)
    if changed.len() == 0 {
        return Ok()
    }
    let (ls_rc, ls_out, ls_err) = rf_git_deadline(wp, ["-c", "core.quotePath=false", "ls-tree", "-r", "HEAD"], 15000, hard_deadline_ms)?
    if ls_rc != 0 {
        return Err(f"scope_check_failed: git ls-tree failed (rc={ls_rc}): {rf_clip(ls_err.trim(), 300)}")
    }
    let mut all_paths: [str] = []
    let mut sym_links: [str] = []
    let mut sym_shas: [str] = []
    for line in ls_out.lines() {
        let tab = line.find("\t")
        if tab < 0 {
            continue
        }
        let left = line[..tab]
        let path = line[tab + 1..]
        all_paths.push(path)
        if not rf_str_in_list(changed, path) {
            continue
        }
        let toks = left.trim().split(" ")
        if toks.len() < 3 {
            continue
        }
        if toks[0] == "120000" {
            sym_links.push(path)
            sym_shas.push(toks[2])
        }
    }
    let mut i: i64 = 0
    while i < sym_links.len() {
        let link_path = sym_links[i]
        let sha = sym_shas[i]
        let (cat_rc, cat_out, cat_err) = rf_git_deadline(wp, ["cat-file", "blob", sha], 10000, hard_deadline_ms)?
        if cat_rc != 0 {
            return Err(f"symlink_escape: cannot read tracked symlink `{link_path}` target (rc={cat_rc}): {rf_clip(cat_err.trim(), 200)}")
        }
        if symlink_target_escapes_repo(link_path, cat_out) {
            return Err(f"symlink_escape: tracked symlink `{link_path}` points outside repository root: {rf_clip(cat_out.trim(), 200)}")
        }
        let resolved = rf_resolve_link(link_path, cat_out)
        if resolved == "" {
            return Err(f"symlink_escape: tracked symlink `{link_path}` resolves to the repository root")
        }
        for p in all_paths {
            if p.len() > resolved.len() and p.starts_with(resolved) and p.byte_at(resolved.len()) == 47 {
                return Err(f"symlink_escape: tracked directory symlink `{link_path}` -> `{rf_clip(resolved, 200)}` is not allowed")
            }
        }
        i += 1
    }
    return Ok()
}

priv fn rf_abort_merge(wp: str, hard_deadline_ms: i64) -> Result<str, str> needs { clock, exec } {
    match rf_git_deadline(wp, ["merge", "--abort"], 15000, hard_deadline_ms) {
        Ok(t) {
            let (rc, _, err) = t
            if rc == 0 {
                return Ok("")
            }
            return Ok(f"; merge_abort_failed(rc={rc}): {rf_clip(err.trim(), 200)}")
        }
        Err(e) {
            if e == "hard_timeout before promotion" {
                return Err(e)
            }
            return Ok(f"; merge_abort_exec_failed: {rf_clip(e, 200)}")
        }
    }
}

fn is_allowed_mage_untracked_path(path: str) -> bool {
    if path == ".mage/trajectory.jsonl" or path == ".mage/checkpoint.json" or path == ".mage/best_checkpoint.json" or path == ".mage/worktree_owner.json" {
        return true
    }
    if path.starts_with(".mage/spill/") or path.starts_with(".mage/jobs/") {
        return true
    }
    return false
}

fn check_integration_worktree_clean(worktree_path: str) -> Result<void, str> needs { exec } {
    let (rc, out, err) = rf_git(worktree_path, ["-c", "core.quotePath=false", "status", "--porcelain", "--untracked-files=all"], 15000)?
    return rf_check_integration_status(rc, out, err, false)
}

priv fn rf_check_integration_worktree_clean_deadline(wp: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let (rc, out, err) = rf_git_deadline(wp, ["-c", "core.quotePath=false", "status", "--porcelain", "--untracked-files=all"], 15000, hard_deadline_ms)?
    return rf_check_integration_status(rc, out, err, false)
}

priv fn rf_check_integration_status(rc: i64, out: str, err: str, include_ignored: bool) -> Result<void, str> {
    if rc != 0 {
        return Err(f"dirty_after_verify: git status failed (rc={rc}): {rf_clip(err.trim(), 300)}")
    }
    let mut dirty_items: [str] = []
    for line in out.lines() {
        let tr = line.trim()
        if tr == "" {
            continue
        }
        if line.len() >= 4 and (line.starts_with("?? ") or (include_ignored and line.starts_with("!! "))) {
            let path_part = unquote_git_path(line[3..])
            if is_allowed_mage_untracked_path(path_part) {
                continue
            }
        }
        dirty_items.push(tr)
        if dirty_items.len() >= 5 {
            break
        }
    }
    if dirty_items.len() > 0 {
        let joined = str_join(dirty_items, ", ")
        return Err(f"dirty_after_verify: integration worktree modified or has untracked files: {rf_clip(joined, 300)}")
    }
    return Ok()
}

priv fn rf_worktree_dirty(repo_dir: str, hard_deadline_ms: i64) -> Result<bool, str> needs { clock, exec } {
    let (rc, out, err) = rf_git_deadline(repo_dir, ["status", "--porcelain", "--untracked-files=no"], 15000, hard_deadline_ms)?
    if rc != 0 {
        return Err(f"refinery: git status failed (rc={rc}): {err.trim()}")
    }
    let dirty = out.trim() != ""
    return Ok(dirty)
}

priv fn rf_split_nul(raw: str) -> [str] {
    let mut out: [str] = []
    let mut start: i64 = 0
    let mut i: i64 = 0
    while i < raw.len() {
        if raw.byte_at(i) == 0 {
            if i > start {
                out.push(raw[start..i])
            }
            start = i + 1
        }
        i += 1
    }
    if start < raw.len() {
        out.push(raw[start..])
    }
    return out
}

fn rf_paths_collide(a: str, b: str) -> bool {
    return a == b or a.starts_with(b + "/") or b.starts_with(a + "/")
}

priv fn rf_path_prefixes(path: str) -> [str] {
    let mut prefixes: [str] = []
    let mut i: i64 = 0
    while i < path.len() {
        if path.byte_at(i) == 47 {
            prefixes.push(path[0..i])
        }
        i += 1
    }
    prefixes.push(path)
    return prefixes
}

priv fn rf_check_base_path_collisions(target_dir: str, base_sha: str, merged_sha: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let (d_rc, d_out, d_err) = rf_git_deadline(target_dir, ["diff", "--name-only", "-z", f"{base_sha}..{merged_sha}"], 15000, hard_deadline_ms)?
    if d_rc != 0 {
        return Err(f"base_collision_diff_failed: {d_err.trim()}")
    }
    let incoming = rf_split_nul(d_out)
    if incoming.len() == 0 {
        return Ok()
    }
    let mut incoming_set: Map<str, bool> = {}
    let mut incoming_prefixes: Map<str, bool> = {}
    for p in incoming {
        incoming_set.set(p, true)
        for prefix in rf_path_prefixes(p) {
            incoming_prefixes.set(prefix, true)
        }
    }
    let (ig_rc, ig_out, ig_err) = rf_git_deadline(target_dir, ["ls-files", "--others", "--ignored", "--exclude-standard", "-z"], 15000, hard_deadline_ms)?
    if ig_rc != 0 {
        return Err(f"base_collision_ignored_failed: {ig_err.trim()}")
    }
    let (un_rc, un_out, un_err) = rf_git_deadline(target_dir, ["ls-files", "--others", "--exclude-standard", "-z"], 15000, hard_deadline_ms)?
    if un_rc != 0 {
        return Err(f"base_collision_untracked_failed: {un_err.trim()}")
    }
    let mut collisions: [str] = []
    for local_out in [ig_out, un_out] {
        for p in rf_split_nul(local_out) {
            if incoming_prefixes.contains(p) {
                collisions.push(p)
            } else {
                for prefix in rf_path_prefixes(p) {
                    if incoming_set.contains(prefix) {
                        collisions.push(p)
                        break
                    }
                }
            }
        }
    }
    if collisions.len() > 0 {
        let joined = str_join(collisions, ", ")
        return Err(f"base_ignored_or_untracked_collision: promotion would overwrite existing local files in {target_dir}: {rf_clip(joined, 300)}")
    }
    return Ok()
}

priv fn rf_run_promotion_git(iw: IntegrationWorktree, merged_sha: str, cwd: str, args: [str], timeout_ms: i64, hard_deadline_ms: i64) -> Result<(i64, str, str), str> needs { clock, exec } {
    let outcome = rf_exec_deadline("git", args, cwd, timeout_ms, hard_deadline_ms, true)
    match outcome {
        Err(e) {
            if e == "hard_timeout before promotion" and merged_sha != iw.base_sha {
                match rf_git(iw.repo_dir, ["rev-parse", "--verify", f"refs/heads/{iw.base_branch}"], 10000) {
                    Ok(t) {
                        let (rc, out, _) = t
                        if rc == 0 and out.trim() == merged_sha {
                            return Ok((0, "", ""))
                        }
                    }
                    Err(_) {}
                }
            }
        }
        Ok(_) {}
    }
    return outcome
}
priv fn rf_advance_base_branch(iw: IntegrationWorktree, merged_sha: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let bb = iw.base_branch
    let (cur_rc, cur_out, cur_err) = rf_git_deadline(iw.repo_dir, ["rev-parse", "--verify", f"refs/heads/{bb}"], 10000, hard_deadline_ms)?
    if cur_rc != 0 {
        return Err(f"base_advance: cannot resolve {bb}: {cur_err.trim()}")
    }
    let cur_sha = cur_out.trim()
    if cur_sha != iw.base_sha {
        return Err(f"base_moved: {bb} moved from {iw.base_sha} to {cur_sha}")
    }
    let head_ref = rf_symbolic_head_ref(iw.repo_dir, hard_deadline_ms)?
    if head_ref == bb {
        let dirty = rf_worktree_dirty(iw.repo_dir, hard_deadline_ms)?
        if dirty {
            return Err(f"base_dirty: {bb} has uncommitted changes in {iw.repo_dir}")
        }
        rf_check_base_path_collisions(iw.repo_dir, cur_sha, merged_sha, hard_deadline_ms)?
        let (m_rc, m_out, m_err) = rf_run_promotion_git(iw, merged_sha, iw.repo_dir, ["merge", "--ff-only", merged_sha], 30000, hard_deadline_ms)?
        if m_rc != 0 {
            return Err(f"base_ff_failed: {m_err.trim()} {m_out.trim()}")
        }
        let (v_rc, v_out, v_err) = rf_git(iw.repo_dir, ["rev-parse", "HEAD"], 10000)?
        if v_rc != 0 {
            return Err(f"base_verify_failed: {v_err.trim()}")
        }
        if v_out.trim() != merged_sha {
            return Err(f"base_verify_mismatch: expected={merged_sha} actual={v_out.trim()}")
        }
        return Ok()
    }
    let owner = rf_find_worktree_owner(iw.repo_dir, f"refs/heads/{bb}", hard_deadline_ms)?
    if owner != "" {
        if rf_same_path(owner, iw.repo_dir) {
            return Err(f"base_checked_out: {bb} is checked out in {owner} while HEAD ref is {head_ref}")
        }
        let owner_dirty = rf_worktree_dirty(owner, hard_deadline_ms)?
        if owner_dirty {
            return Err(f"base_dirty: {bb} has uncommitted changes in linked worktree {owner}")
        }
        rf_check_base_path_collisions(owner, cur_sha, merged_sha, hard_deadline_ms)?
        let (lm_rc, lm_out, lm_err) = rf_run_promotion_git(iw, merged_sha, owner, ["merge", "--ff-only", merged_sha], 30000, hard_deadline_ms)?
        if lm_rc != 0 {
            let detail = if lm_err.trim() != "" {
                lm_err.trim()
            } else {
                lm_out.trim()
            }
            return Err(f"base_ff_failed: {bb} is checked out in linked worktree {owner}: {detail}")
        }
        let (lv_rc, lv_out, lv_err) = rf_git(owner, ["rev-parse", "HEAD"], 10000)?
        if lv_rc != 0 {
            return Err(f"base_verify_failed: {lv_err.trim()}")
        }
        if lv_out.trim() != merged_sha {
            return Err(f"base_verify_mismatch: expected={merged_sha} actual={lv_out.trim()}")
        }
        let (rr_rc, rr_out, rr_err) = rf_git(iw.repo_dir, ["rev-parse", "--verify", f"refs/heads/{bb}"], 10000)?
        if rr_rc != 0 {
            return Err(f"base_verify_failed: {rr_err.trim()}")
        }
        if rr_out.trim() != merged_sha {
            return Err(f"base_verify_mismatch: expected={merged_sha} actual={rr_out.trim()}")
        }
        return Ok()
    }
    let (u_rc, _, u_err) = rf_run_promotion_git(
        iw, merged_sha, iw.repo_dir, ["update-ref", f"refs/heads/{bb}", merged_sha, iw.base_sha],
        15000, hard_deadline_ms
    )?
    if u_rc != 0 {
        return Err(f"base_update_ref_failed: {u_err.trim()}")
    }
    let (v_rc, v_out, v_err) = rf_git(iw.repo_dir, ["rev-parse", "--verify", f"refs/heads/{bb}"], 10000)?
    if v_rc != 0 {
        return Err(f"base_verify_failed: {v_err.trim()}")
    }
    if v_out.trim() != merged_sha {
        return Err(f"base_verify_mismatch: expected={merged_sha} actual={v_out.trim()}")
    }
    return Ok()
}

fn promote_integration_commit(
    iw: IntegrationWorktree,
    evaluated_sha: str,
    evaluated_tree: str
) -> Result<void, str> needs { clock, exec } {
    return promote_integration_commit_deadline(iw, evaluated_sha, evaluated_tree, 0)
}

fn promote_integration_commit_deadline(
    iw: IntegrationWorktree,
    evaluated_sha: str,
    evaluated_tree: str,
    hard_deadline_ms: i64
) -> Result<void, str> needs { clock, exec } {
    rf_check_deadline(hard_deadline_ms)?
    let want_sha = evaluated_sha.trim()
    let want_tree = evaluated_tree.trim()
    if want_sha == "" or want_tree == "" {
        return Err("promote_invalid_rev: evaluated sha or tree is empty")
    }
    rf_check_integration_worktree_clean_deadline(iw.worktree_path, hard_deadline_ms)?
    let (h_rc, h_out, h_err) = rf_git_deadline(iw.worktree_path, ["rev-parse", "HEAD"], 10000, hard_deadline_ms)?
    if h_rc != 0 {
        return Err(f"promote_rev_parse_failed: {h_err.trim()}")
    }
    let cur_head = h_out.trim()
    if cur_head != want_sha {
        return Err(f"promote_head_mismatch: expected={want_sha} actual={cur_head}")
    }
    let (t_rc, t_out, t_err) = rf_git_deadline(iw.worktree_path, ["rev-parse", "HEAD^{tree}"], 10000, hard_deadline_ms)?
    if t_rc != 0 {
        return Err(f"promote_tree_parse_failed: {t_err.trim()}")
    }
    let cur_tree = t_out.trim()
    if cur_tree != want_tree {
        return Err(f"promote_tree_mismatch: expected={want_tree} actual={cur_tree}")
    }
    match rf_scope_check(iw.worktree_path, iw.base_sha, [], true, hard_deadline_ms) {
        Ok(_) {}
        Err(se) {
            return Err(se)
        }
    }
    return rf_advance_base_branch(iw, want_sha, hard_deadline_ms)
}

fn create_integration_worktree(
    repo_dir: str,
    base_branch: str,
    run_id: str
) -> Result<IntegrationWorktree, str> needs { fs, exec, rand, clock } {
    return rf_create_integration_worktree_deadline(repo_dir, base_branch, run_id, 0)
}

priv fn rf_create_integration_worktree_deadline(
    repo_dir: str,
    base_branch: str,
    run_id: str,
    hard_deadline_ms: i64
) -> Result<IntegrationWorktree, str> needs { fs, exec, rand, clock } {
    rf_check_deadline(hard_deadline_ms)?
    if not fs_exists(repo_dir)? {
        return Err(f"refinery: repo_dir does not exist: {repo_dir}")
    }
    let bb = base_branch.trim()
    if bb == "" {
        return Err("refinery: base_branch is empty")
    }
    let mut base_sha = ""
    match rf_git_deadline(repo_dir, ["rev-parse", "--verify", f"refs/heads/{bb}"], 10000, hard_deadline_ms) {
        Ok(t) {
            let (rc, out, _) = t
            if rc == 0 {
                base_sha = out.trim()
            }
        }
        Err(e) {
            if e == "hard_timeout before promotion" {
                return Err(e)
            }
        }
    }
    if base_sha == "" {
        let (rc2, out2, err2) = rf_git_deadline(repo_dir, ["rev-parse", "--verify", bb], 10000, hard_deadline_ms)?
        if rc2 != 0 {
            return Err(f"refinery: cannot resolve base branch {bb}: {err2.trim()}")
        }
        base_sha = out2.trim()
    }
    if base_sha == "" {
        return Err(f"refinery: empty base sha for {bb}")
    }
    let r1 = rand_u64()
    let r2 = rand_u64()
    let worktree_path = f"/tmp/mage_refinery_{run_id}_{r1}"
    let temp_branch = f"mage/integrate/{run_id}_{r2}"
    let iw = IntegrationWorktree(
        repo_dir: repo_dir,
        worktree_path: worktree_path,
        temp_branch: temp_branch,
        base_branch: bb,
        base_sha: base_sha
    )
    rf_check_deadline(hard_deadline_ms)?
    match rf_git_deadline(repo_dir, ["worktree", "add", "-b", temp_branch, worktree_path, base_sha], 30000, hard_deadline_ms) {
        Ok(t) {
            let (add_rc, _, add_err) = t
            if add_rc != 0 {
                return Err(f"refinery: git worktree add failed: {add_err.trim()}")
            }
            return Ok(iw)
        }
        Err(e) {
            if e == "hard_timeout before promotion" {
                return Err(rf_append_cleanup_note(e, cleanup_integration_worktree(iw)))
            }
            return Err(e)
        }
    }
}

priv fn rf_check_integration_cleanup_status(wp: str) -> Result<void, str> needs { exec } {
    let (rc, out, err) = rf_git(wp, ["-c", "core.quotePath=false", "status", "--ignored", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"], 15000)?
    if rc == 0 and err.trim() != "" {
        return Err(f"git status reported a warning: {rf_clip(err.trim(), 300)}")
    }
    if out.len() >= 16 * 1024 * 1024 {
        return Err("git status output may be truncated")
    }
    return rf_check_integration_status(rc, out, err, true)
}

fn cleanup_integration_worktree(iw: IntegrationWorktree) -> Result<str, str> needs { fs, exec } {
    let mut failures: [str] = []
    let wp = iw.worktree_path
    if wp != "" {
        match fs_exists(wp) {
            Ok(still) {
                if still {
                    match rf_check_integration_cleanup_status(wp) {
                        Ok(_) {}
                        Err(e) {
                            return Ok(f"[preserved integration_worktree={wp}] {e}")
                        }
                    }
                    match rf_git(iw.repo_dir, ["worktree", "remove", "--force", wp], 30000) {
                        Ok(t) {
                            let (rm_rc, _, rm_err) = t
                            if rm_rc != 0 {
                                return Err(f"cleanup_failed: worktree_remove_failed(rc={rm_rc}): {rf_clip(rm_err.trim(), 200)} [preserved integration_worktree={wp}]")
                            }
                        }
                        Err(e) {
                            return Err(f"cleanup_failed: worktree_remove_exec_failed: {rf_clip(e, 200)} [preserved integration_worktree={wp}]")
                        }
                    }
                }
            }
            Err(e) {
                return Ok(f"[preserved integration_worktree={wp}] worktree_path_check_failed: {rf_clip(e, 150)}")
            }
        }
    }
    match rf_git(iw.repo_dir, ["worktree", "prune"], 15000) {
        Ok(t) {
            let (pr_rc, _, pr_err) = t
            if pr_rc != 0 {
                failures.push(f"worktree_prune_failed(rc={pr_rc}): {rf_clip(pr_err.trim(), 200)}")
            }
        }
        Err(e) {
            failures.push(f"worktree_prune_exec_failed: {rf_clip(e, 200)}")
        }
    }
    let tb = iw.temp_branch.trim()
    if tb != "" {
        match rf_git(iw.repo_dir, ["branch", "-D", tb], 15000) {
            Ok(bt) {
                let (b_rc, _, b_err) = bt
                if b_rc != 0 {
                    match rf_git(iw.repo_dir, ["rev-parse", "--verify", f"refs/heads/{tb}"], 10000) {
                        Ok(vt) {
                            let (v_rc, _, _) = vt
                            if v_rc == 0 {
                                failures.push(f"branch_delete_failed(rc={b_rc}): {rf_clip(b_err.trim(), 200)}")
                            }
                        }
                        Err(_) {
                            failures.push(f"branch_delete_failed(rc={b_rc}): {rf_clip(b_err.trim(), 200)}")
                        }
                    }
                }
            }
            Err(e) {
                failures.push(f"branch_delete_exec_failed: {rf_clip(e, 200)}")
            }
        }
    }
    if wp != "" {
        match fs_exists(wp) {
            Ok(still) {
                if still {
                    failures.push(f"worktree_path_not_removed: {rf_clip(wp, 200)}")
                }
            }
            Err(e) {
                failures.push(f"worktree_path_check_failed: {rf_clip(e, 150)}")
            }
        }
    }
    if failures.len() > 0 {
        return Err(f"cleanup_failed: {rf_clip(str_join(failures, ", "), 600)}")
    }
    return Ok("")
}

priv fn rf_integrate_in_worktree(
    iw: IntegrationWorktree,
    worker_branch: str,
    task_id: str,
    verify_cmd: str,
    timeout_ms: i64,
    owned_files: [str],
    allow_unrestricted: bool,
    hard_deadline_ms: i64
) -> Result<IsolatedMergeResult, str> needs { clock, exec } {
    let start_ev = RevisionEvidence(
        task_id: task_id,
        tree_sha: "",
        head_sha: "",
        verify_cmd: verify_cmd.trim(),
        verify_status: "unverified",
        verify_passed: false,
        verify_exit_code: -1,
        checked_at_ms: now_ms()
    )
    let wb = worker_branch.trim()
    if wb == "" {
        return Ok(IsolatedMergeResult(
            ok: false,
            merged_sha: "",
            tree_sha: "",
            failure_phase: "bad_input",
            conflicts: 0,
            verify_status: "unverified",
            verify_exit_code: -1,
            verify_output: "",
            error_msg: "worker_branch is empty",
            evidence: start_ev
        ))
    }
    let wp = iw.worktree_path
    let (m_rc, m_out, m_err) = rf_git_deadline(
        wp,
        ["-c", "user.name=mage", "-c", "user.email=mage@local", "merge", "--no-ff", "--no-edit", wb],
        30000, hard_deadline_ms
    )?
    if m_rc != 0 {
        let mut conflicts: i64 = 0
        match rf_git_deadline(wp, ["diff", "--name-only", "--diff-filter=U"], 10000, hard_deadline_ms) {
            Ok(ct) {
                let (c_rc, c_out, _) = ct
                if c_rc == 0 {
                    conflicts = rf_count_lines(c_out)
                }
            }
            Err(e) {
                if e == "hard_timeout before promotion" {
                    return Err(e)
                }
            }
        }
        if conflicts <= 0 {
            conflicts = 1
        }
        let abort_note = rf_abort_merge(wp, hard_deadline_ms)?
        let detail = if m_err.trim() != "" {
            m_err.trim()
        } else {
            m_out.trim()
        }
        return Ok(IsolatedMergeResult(
            ok: false,
            merged_sha: "",
            tree_sha: "",
            failure_phase: "merge_conflict",
            conflicts: conflicts,
            verify_status: "unverified",
            verify_exit_code: 0,
            verify_output: "",
            error_msg: f"merge_conflict: {rf_clip(detail, 500)}{abort_note}",
            evidence: start_ev
        ))
    }

    let (h_rc, h_out, h_err) = rf_git_deadline(wp, ["rev-parse", "HEAD"], 10000, hard_deadline_ms)?
    if h_rc != 0 {
        return Ok(IsolatedMergeResult(
            ok: false,
            merged_sha: "",
            tree_sha: "",
            failure_phase: "rev_parse",
            conflicts: 0,
            verify_status: "unverified",
            verify_exit_code: -1,
            verify_output: "",
            error_msg: f"rev-parse HEAD failed (rc={h_rc}): {rf_clip(h_err.trim(), 300)}",
            evidence: start_ev
        ))
    }
    let merged_sha = h_out.trim()
    let (t_rc, t_out, t_err) = rf_git_deadline(wp, ["rev-parse", "HEAD^{tree}"], 10000, hard_deadline_ms)?
    if t_rc != 0 {
        return Ok(IsolatedMergeResult(
            ok: false,
            merged_sha: merged_sha,
            tree_sha: "",
            failure_phase: "rev_parse",
            conflicts: 0,
            verify_status: "unverified",
            verify_exit_code: -1,
            verify_output: "",
            error_msg: f"rev-parse tree failed (rc={t_rc}): {rf_clip(t_err.trim(), 300)}",
            evidence: start_ev
        ))
    }
    let tree_sha = t_out.trim()

    let mut verify_passed = false
    let mut verify_status = "unverified"
    let mut verify_rc: i64 = -1
    let mut verify_output = ""
    let vcmd = verify_cmd.trim()
    if vcmd != "" {
        match rf_exec_deadline("/bin/sh", ["-c", verify_cmd], wp, timeout_ms, hard_deadline_ms, false) {
            Ok(vt) {
                let (rc, out, err) = vt
                verify_rc = rc
                let detail = if err.trim() != "" {
                    err.trim()
                } else {
                    out.trim()
                }
                verify_output = rf_clip(detail, 2000)
                if rc == 0 {
                    verify_passed = true
                    verify_status = "passed"
                } else {
                    verify_passed = false
                    verify_status = "failed"
                }
            }
            Err(e) {
                if e == "hard_timeout before promotion" {
                    return Err(e)
                }
                verify_passed = false
                verify_status = "failed"
                verify_rc = -1
                verify_output = rf_clip(e, 2000)
            }
        }
    }

    let ev = RevisionEvidence(
        task_id: task_id,
        tree_sha: tree_sha,
        head_sha: merged_sha,
        verify_cmd: vcmd,
        verify_status: verify_status,
        verify_passed: verify_passed,
        verify_exit_code: verify_rc,
        checked_at_ms: now_ms()
    )
    if vcmd != "" and not verify_passed {
        return Ok(IsolatedMergeResult(
            ok: false,
            merged_sha: merged_sha,
            tree_sha: tree_sha,
            failure_phase: "verify_failed",
            conflicts: 0,
            verify_status: verify_status,
            verify_exit_code: verify_rc,
            verify_output: verify_output,
            error_msg: f"verify_failed (rc={verify_rc}): {verify_output}",
            evidence: ev
        ))
    }

    match rf_check_integration_worktree_clean_deadline(wp, hard_deadline_ms) {
        Ok(_) {}
        Err(de) {
            if de == "hard_timeout before promotion" {
                return Err(de)
            }
            return Ok(IsolatedMergeResult(
                ok: false,
                merged_sha: merged_sha,
                tree_sha: tree_sha,
                failure_phase: "dirty_after_verify",
                conflicts: 0,
                verify_status: verify_status,
                verify_exit_code: verify_rc,
                verify_output: verify_output,
                error_msg: de,
                evidence: ev
            ))
        }
    }

    let (ph_rc, ph_out, ph_err) = rf_git_deadline(wp, ["rev-parse", "HEAD"], 10000, hard_deadline_ms)?
    if ph_rc != 0 {
        return Ok(IsolatedMergeResult(
            ok: false,
            merged_sha: merged_sha,
            tree_sha: tree_sha,
            failure_phase: "evidence_mismatch",
            conflicts: 0,
            verify_status: verify_status,
            verify_exit_code: verify_rc,
            verify_output: verify_output,
            error_msg: f"post-verify rev-parse HEAD failed (rc={ph_rc}): {rf_clip(ph_err.trim(), 300)}",
            evidence: ev
        ))
    }
    let post_head_sha = ph_out.trim()
    let (pt_rc, pt_out, pt_err) = rf_git_deadline(wp, ["rev-parse", "HEAD^{tree}"], 10000, hard_deadline_ms)?
    if pt_rc != 0 {
        return Ok(IsolatedMergeResult(
            ok: false,
            merged_sha: merged_sha,
            tree_sha: tree_sha,
            failure_phase: "evidence_mismatch",
            conflicts: 0,
            verify_status: verify_status,
            verify_exit_code: verify_rc,
            verify_output: verify_output,
            error_msg: f"post-verify rev-parse tree failed (rc={pt_rc}): {rf_clip(pt_err.trim(), 300)}",
            evidence: ev
        ))
    }
    let post_tree_sha = pt_out.trim()

    if vcmd != "" {
        if not evidence_matches_rev(ev, post_head_sha, post_tree_sha) {
            return Ok(IsolatedMergeResult(
                ok: false,
                merged_sha: merged_sha,
                tree_sha: tree_sha,
                failure_phase: "evidence_mismatch",
                conflicts: 0,
                verify_status: verify_status,
                verify_exit_code: verify_rc,
                verify_output: verify_output,
                error_msg: f"evidence mismatch after verify: head {merged_sha}->{post_head_sha} tree {tree_sha}->{post_tree_sha}",
                evidence: ev
            ))
        }
    } else if post_head_sha != merged_sha or post_tree_sha != tree_sha {
        return Ok(IsolatedMergeResult(
            ok: false,
            merged_sha: merged_sha,
            tree_sha: tree_sha,
            failure_phase: "evidence_mismatch",
            conflicts: 0,
            verify_status: verify_status,
            verify_exit_code: verify_rc,
            verify_output: verify_output,
            error_msg: f"revision drifted before promotion: head {merged_sha}->{post_head_sha} tree {tree_sha}->{post_tree_sha}",
            evidence: ev
        ))
    }

    match rf_scope_check(wp, iw.base_sha, owned_files, allow_unrestricted, hard_deadline_ms) {
        Ok(_) {}
        Err(se) {
            if se == "hard_timeout before promotion" {
                return Err(se)
            }
            let mut scope_phase = "scope_violation"
            if se.starts_with("symlink_escape") {
                scope_phase = "symlink_escape"
            } else if se.starts_with("rename_ownership_violation") {
                scope_phase = "rename_ownership_violation"
            }
            return Ok(IsolatedMergeResult(
                ok: false,
                merged_sha: merged_sha,
                tree_sha: tree_sha,
                failure_phase: scope_phase,
                conflicts: 0,
                verify_status: verify_status,
                verify_exit_code: verify_rc,
                verify_output: verify_output,
                error_msg: se,
                evidence: ev
            ))
        }
    }

    match promote_integration_commit_deadline(iw, merged_sha, tree_sha, hard_deadline_ms) {
        Ok(_) {
            return Ok(IsolatedMergeResult(
                ok: true,
                merged_sha: merged_sha,
                tree_sha: tree_sha,
                failure_phase: "",
                conflicts: 0,
                verify_status: verify_status,
                verify_exit_code: verify_rc,
                verify_output: verify_output,
                error_msg: "",
                evidence: ev
            ))
        }
        Err(e) {
            let mut phase = "base_advance"
            if e == "hard_timeout before promotion" {
                phase = "hard_timeout"
            } else if e.starts_with("dirty_after_verify") {
                phase = "dirty_after_verify"
            } else if e.starts_with("base_dirty") {
                phase = "base_dirty"
            } else if e.starts_with("base_moved") {
                phase = "base_moved"
            }
            return Ok(IsolatedMergeResult(
                ok: false,
                merged_sha: merged_sha,
                tree_sha: tree_sha,
                failure_phase: phase,
                conflicts: 0,
                verify_status: verify_status,
                verify_exit_code: verify_rc,
                verify_output: verify_output,
                error_msg: e,
                evidence: ev
            ))
        }
    }
}

fn integrate_branch_isolated(
    repo_dir: str,
    base_branch: str,
    worker_branch: str,
    task_id: str,
    verify_cmd: str,
    verify_timeout_ms: i64
) -> Result<IsolatedMergeResult, str> needs { fs, exec, clock, rand } {
    return integrate_branch_isolated_owned(repo_dir, base_branch, worker_branch, task_id, verify_cmd, verify_timeout_ms, [], true)
}

fn integrate_branch_isolated_owned(
    repo_dir: str,
    base_branch: str,
    worker_branch: str,
    task_id: str,
    verify_cmd: str,
    verify_timeout_ms: i64,
    owned_files: [str],
    allow_unrestricted: bool
) -> Result<IsolatedMergeResult, str> needs { fs, exec, clock, rand } {
    return integrate_branch_isolated_owned_deadline(repo_dir, base_branch, worker_branch, task_id, verify_cmd, verify_timeout_ms, owned_files, allow_unrestricted, 0)
}

priv fn rf_hard_timeout_result(task_id: str, verify_cmd: str, detail: str) -> IsolatedMergeResult needs { clock } {
    return IsolatedMergeResult(
        ok: false,
        merged_sha: "",
        tree_sha: "",
        failure_phase: "hard_timeout",
        conflicts: 0,
        verify_status: "unverified",
        verify_exit_code: -1,
        verify_output: "",
        error_msg: detail,
        evidence: RevisionEvidence(
            task_id: task_id,
            tree_sha: "",
            head_sha: "",
            verify_cmd: verify_cmd.trim(),
            verify_status: "unverified",
            verify_passed: false,
            verify_exit_code: -1,
            checked_at_ms: now_ms()
        )
    )
}

priv fn rf_append_cleanup_note(message: str, cleanup: Result<str, str>) -> str {
    let note = match cleanup {
        Ok(v) => v
        Err(e) => e
    }
    if message == "" {
        return note
    }
    if note == "" {
        return message
    }
    return f"{message}; {note}"
}

fn integrate_branch_isolated_owned_deadline(
    repo_dir: str,
    base_branch: str,
    worker_branch: str,
    task_id: str,
    verify_cmd: str,
    verify_timeout_ms: i64,
    owned_files: [str],
    allow_unrestricted: bool,
    hard_deadline_ms: i64
) -> Result<IsolatedMergeResult, str> needs { fs, exec, clock, rand } {
    let iw = match rf_create_integration_worktree_deadline(repo_dir, base_branch, task_id, hard_deadline_ms) {
        Ok(wt) => wt
        Err(e) {
            if e.starts_with("hard_timeout before promotion") {
                return Ok(rf_hard_timeout_result(task_id, verify_cmd, e))
            }
            return Err(e)
        }
    }
    let eff_timeout = if verify_timeout_ms > 0 {
        verify_timeout_ms
    } else {
        120000
    }
    let inner = rf_integrate_in_worktree(iw, worker_branch, task_id, verify_cmd, eff_timeout, owned_files, allow_unrestricted, hard_deadline_ms)
    let cleanup = cleanup_integration_worktree(iw)
    match inner {
        Err(e) {
            let detail = rf_append_cleanup_note(e, cleanup)
            if e == "hard_timeout before promotion" {
                return Ok(rf_hard_timeout_result(task_id, verify_cmd, detail))
            }
            return Err(detail)
        }
        Ok(res) {
            let mut out = res
            out.error_msg = rf_append_cleanup_note(res.error_msg, cleanup)
            return Ok(out)
        }
    }
}

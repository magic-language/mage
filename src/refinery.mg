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
    let _ = path
    return false
}

fn verify_branch_owned_files_deadline(worktree_path: str, base_sha: str, target_sha: str, owned_files: [str], hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let (rc, out, err) = rf_git_deadline(worktree_path, ["-c", "core.quotePath=false", "diff", "--name-status", "-M", base_sha, target_sha, "--"], 15000, hard_deadline_ms)?
    if rc != 0 or err.trim() != "" or out.len() >= 16 * 1024 * 1024 {
        return Err(f"scope_check_failed: {rf_clip(err.trim(), 300)}")
    }
    return verify_diff_name_status_ownership(out, owned_files, owned_files.len() == 0)
}

fn check_integration_worktree_clean(worktree_path: str) -> Result<void, str> needs { exec } {
    let (rc, out, err) = rf_git(worktree_path, ["-c", "core.quotePath=false", "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"], 15000)?
    return rf_check_integration_status(rc, out, err)
}

fn check_integration_worktree_clean_deadline(worktree_path: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let (rc, out, err) = rf_git_deadline(worktree_path, ["-c", "core.quotePath=false", "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"], 15000, hard_deadline_ms)?
    return rf_check_integration_status(rc, out, err)
}

priv fn rf_check_integration_status(rc: i64, out: str, err: str) -> Result<void, str> {
    if rc != 0 or err.trim() != "" {
        return Err(f"dirty_after_verify: git status failed or warned (rc={rc}): {rf_clip(err.trim(), 300)}")
    }
    if out != "" {
        return Err(f"dirty_after_verify: integration worktree modified or has untracked or ignored files: {rf_clip(out.trim(), 300)}")
    }
    return Ok()
}

priv fn rf_worktree_dirty(repo_dir: str, hard_deadline_ms: i64) -> Result<bool, str> needs { clock, exec } {
    let (rc, out, err) = rf_git_deadline(repo_dir, ["--no-optional-locks", "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=none"], 15000, hard_deadline_ms)?
    if rc != 0 or err != "" {
        return Err(f"refinery: git status failed (rc={rc}): {err.trim()}")
    }
    let dirty = out.trim() != ""
    return Ok(dirty)
}

priv fn rf_complete_nul_output(raw: str) -> bool {
    return raw.len() < 16 * 1024 * 1024 and (raw.len() == 0 or raw.byte_at(raw.len() - 1) == 0)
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
    let (d_rc, d_out, d_err) = rf_git_deadline(target_dir, ["diff", "--name-only", "--no-renames", "--no-relative", "-z", base_sha, merged_sha, "--"], 15000, hard_deadline_ms)?
    if d_rc != 0 or d_err != "" or not rf_complete_nul_output(d_out) {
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
    if ig_rc != 0 or ig_err != "" or not rf_complete_nul_output(ig_out) {
        return Err(f"base_collision_ignored_failed: {ig_err.trim()}")
    }
    let (un_rc, un_out, un_err) = rf_git_deadline(target_dir, ["ls-files", "--others", "--exclude-standard", "-z"], 15000, hard_deadline_ms)?
    if un_rc != 0 or un_err != "" or not rf_complete_nul_output(un_out) {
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

priv fn rf_promotion_lock(cwd: str, paths: [str]) -> Result<str, str> needs { exec } {
    let mut args = ["-c", "for p do if [ -e \"$p\" ] || [ -L \"$p\" ]; then printf '%s' \"$p\"; break; fi; done", "sh"]
    for p in paths {
        args.push(p)
    }
    return rf_command("sh", args, cwd, "")
}

priv fn rf_promotion_git(cwd: str, args: [str], hard_deadline_ms: i64) -> Result<str, str> needs { clock, exec } {
    let (rc, out, err) = rf_git_deadline(cwd, args, 15000, hard_deadline_ms)?
    if rc != 0 or err.trim() != "" {
        return Err(f"promotion_git_failed(rc={rc}): {rf_clip(err.trim(), 300)}")
    }
    return Ok(out)
}

priv fn rf_promotion_diff(cwd: str, old: str, next: str, filter: str, hard_deadline_ms: i64) -> Result<str, str> needs { clock, exec } {
    let out = rf_promotion_git(cwd, ["diff", "--name-only", "--no-renames", "--no-relative", f"--diff-filter={filter}", "-z", old, next, "--"], hard_deadline_ms)?
    if out.len() >= 16 * 1024 * 1024 or (out.len() > 0 and out.byte_at(out.len() - 1) != 0) {
        return Err("promotion_diff_truncated")
    }
    return Ok(out)
}

priv fn rf_safe_rel_path(path: str) -> bool {
    if path == "" or path.starts_with("/") or path.ends_with("/") {
        return false
    }
    for part in path.split("/") {
        if part == "" or part == "." or part == ".." or part == ".git" {
            return false
        }
    }
    return true
}

priv fn rf_slash_count(path: str) -> i64 {
    let mut n = 0
    for i in 0..path.len() {
        if path.byte_at(i) == 47 {
            n += 1
        }
    }
    return n
}

priv fn rf_sort_str_list(items: [str]) -> [str] {
    let mut out: [str] = []
    for x in items {
        out.push(x)
    }
    out.sort()
    return out
}

priv fn rf_sort_dirs_deepest(items: [str]) -> [str] {
    let mut out: [str] = []
    for x in items {
        out.push(x)
    }
    let n = out.len()
    let mut i = 0
    while i < n {
        let mut best = i
        let mut j = i + 1
        while j < n {
            let dc = rf_slash_count(out[j])
            let bc = rf_slash_count(out[best])
            if dc > bc or (dc == bc and out[j] < out[best]) {
                best = j
            }
            j += 1
        }
        if best != i {
            let tmp = out[i]
            out[i] = out[best]
            out[best] = tmp
        }
        i += 1
    }
    return out
}

priv fn rf_promotion_added_paths(cwd: str, mode: str, paths: str) -> Result<str, str> needs { exec } {
    let items = rf_split_nul(paths)
    for p in items {
        if not rf_safe_rel_path(p) {
            return Err(f"unsafe_promotion_path: {p}")
        }
    }
    if mode == "snapshot" {
        let mut seen: Set<str> = Set::new()
        let mut dirs: [str] = []
        for p in items {
            let mut cur = p
            while true {
                let mut slash = -1
                let mut i = cur.len() - 1
                while i >= 0 {
                    if cur.byte_at(i) == 47 {
                        slash = i
                        break
                    }
                    i -= 1
                }
                if slash <= 0 {
                    break
                }
                cur = cur[..slash]
                if not seen.contains(cur) {
                    seen.insert(cur)
                    dirs.push(cur)
                }
            }
        }
        if dirs.len() == 0 {
            return Ok("")
        }
        let mut args = ["-c", "for d do if [ ! -d \"$d\" ] || [ -L \"$d\" ]; then printf '%s\\0' \"$d\"; fi; done", "sh"]
        for d in dirs {
            args.push(d)
        }
        let raw = rf_command("sh", args, cwd, "")?
        let missing = rf_sort_dirs_deepest(rf_split_nul(raw))
        if missing.len() == 0 {
            return Ok("")
        }
        let mut sb = StrBuf::new(64)
        for d in missing {
            sb.push(d)
            sb.push_byte(0)
        }
        return Ok(sb.to_str())
    }
    if mode == "unlink" {
        for p in items {
            let _ = rf_command("sh", ["-c", "if [ -e \"$1\" ] || [ -L \"$1\" ]; then if [ -f \"$1\" ] || [ -L \"$1\" ]; then rm -f -- \"$1\"; else exit 1; fi; fi", "sh", p], cwd, "")?
        }
        return Ok("")
    }
    if mode == "rmdir" {
        for d in items {
            let env_map: Map<str, str> = {}
            let _ = exec_run_ex("sh", ["-c", "if [ -d \"$1\" ] && [ ! -L \"$1\" ]; then rmdir -- \"$1\" 2>/dev/null || true; fi", "sh", d], cwd, env_map, "", 10000)?
        }
        return Ok("")
    }
    return Err(f"unknown_promotion_path_mode: {mode}")
}

priv fn rf_promotion_verify(cwd: str, branch_ref: str, sha: str, checked_out: bool, locks: [str]) -> Result<void, str> needs { exec } {
    let actual = rf_command("git", ["rev-parse", "--verify", branch_ref], cwd, "")?
    if actual.trim() != sha {
        return Err(f"unexpected {branch_ref}: {actual.trim()}, expected {sha}")
    }
    if checked_out {
        let head = rf_command("git", ["symbolic-ref", "HEAD"], cwd, "")?
        let rev = rf_command("git", ["rev-parse", "--verify", "HEAD"], cwd, "")?
        let status = rf_command("git", ["--no-optional-locks", "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=none"], cwd, "")?
        if head.trim() != branch_ref or rev.trim() != sha or status != "" {
            return Err(f"checkout does not match {branch_ref} at {sha}: {rf_clip(status.trim(), 300)}")
        }
    }
    let lock = rf_promotion_lock(cwd, locks)?
    if lock != "" {
        return Err(f"lock remains: {lock}")
    }
    return Ok()
}

priv fn rf_restore_promotion_paths(cwd: str, sha: str, paths: str) -> Result<void, str> needs { exec } {
    if paths != "" {
        let _ = rf_command("git", ["--literal-pathspecs", "restore", f"--source={sha}", "--staged", "--worktree", "--pathspec-from-file=-", "--pathspec-file-nul"], cwd, paths)?
    }
    return Ok()
}

priv fn rf_recover_promotion(cwd: str, branch_ref: str, cur_sha: str, merged_sha: str, checked_out: bool, locks: [str], added: str, modified: str, new_dirs: str) -> Result<bool, str> needs { exec } {
    let actual = rf_command("git", ["rev-parse", "--verify", branch_ref], cwd, "")?
    let sha = actual.trim()
    if sha != cur_sha and sha != merged_sha {
        return Err(f"unexpected {branch_ref}: {sha}")
    }
    if checked_out {
        let head = rf_command("git", ["symbolic-ref", "HEAD"], cwd, "")?
        if head.trim() != branch_ref {
            return Err(f"HEAD no longer points at {branch_ref}")
        }
    }
    let mut rm_args = ["-f", "--"]
    for path in locks {
        rm_args.push(path)
    }
    let _ = rf_command("rm", rm_args, cwd, "")?
    if checked_out {
        let _ = rf_command("git", ["-c", "core.hooksPath=/dev/null", "reset", "--mixed", "--no-refresh", sha], cwd, "")?
        if sha == merged_sha {
            let _ = rf_command("git", ["checkout-index", "--all", "--force"], cwd, "")?
        } else {
            if added != "" {
                let _ = rf_promotion_added_paths(cwd, "unlink", added)?
            }
            if new_dirs != "" {
                let _ = rf_promotion_added_paths(cwd, "rmdir", new_dirs)?
            }
            rf_restore_promotion_paths(cwd, sha, modified)?
        }
    }
    rf_promotion_verify(cwd, branch_ref, sha, checked_out, locks)?
    return Ok(sha == merged_sha)
}

priv fn rf_clear_promotion_marker(cwd: str, marker: str) -> Result<void, str> needs { exec } {
    match rf_command("rmdir", ["--", marker], cwd, "") {
        Ok(_) { return Ok() }
        Err(e) { return Err(f"promotion_uncertain: {marker}: {e}") }
    }
}

priv fn rf_verify_refused_promotion(cwd: str, branch_ref: str, cur_sha: str, locks: [str]) -> Result<bool, str> needs { exec } {
    rf_promotion_verify(cwd, branch_ref, cur_sha, true, locks)?
    return Ok(false)
}

priv fn rf_promote_base(iw: IntegrationWorktree, cwd: str, checked_out: bool, merged_sha: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let branch_ref = f"refs/heads/{iw.base_branch}"
    let cur_sha = iw.base_sha
    let git_dir = rf_promotion_git(cwd, ["rev-parse", "--absolute-git-dir"], hard_deadline_ms)?.trim()
    let common = rf_promotion_git(cwd, ["rev-parse", "--path-format=absolute", "--git-common-dir"], hard_deadline_ms)?.trim()
    let mut locks: [str] = [f"{common}/packed-refs.lock", f"{common}/{branch_ref}.lock"]
    if checked_out {
        locks.push(f"{git_dir}/HEAD.lock")
        locks.push(f"{git_dir}/index.lock")
        if git_dir != common {
            locks.push(f"{git_dir}/{branch_ref}.lock")
        }
    }
    let marker = f"{common}/mage-promotion-uncertain"
    if rf_promotion_lock(cwd, [marker])? != "" {
        return Err(f"promotion_uncertain: previous promotion requires inspection: {marker}")
    }
    let existing = rf_promotion_lock(cwd, locks)?
    if existing != "" {
        return Err(f"promotion_blocked_lock_exists: {existing}")
    }
    let mut added = ""
    let mut modified = ""
    let mut new_dirs = ""
    let mut args = ["update-ref", branch_ref, merged_sha, cur_sha]
    if checked_out {
        if rf_worktree_dirty(cwd, hard_deadline_ms)? {
            return Err(f"base_dirty: {iw.base_branch} has uncommitted changes in {cwd}")
        }
        rf_check_base_path_collisions(cwd, cur_sha, merged_sha, hard_deadline_ms)?
        added = rf_promotion_diff(cwd, cur_sha, merged_sha, "A", hard_deadline_ms)?
        modified = rf_promotion_diff(cwd, cur_sha, merged_sha, "MTDR", hard_deadline_ms)?
        if added != "" {
            new_dirs = rf_promotion_added_paths(cwd, "snapshot", added)?
        }
        args = ["merge", "--ff-only", "--no-overwrite-ignore", merged_sha]
    }
    rf_check_deadline(hard_deadline_ms)?
    match rf_command("mkdir", ["--", marker], cwd, "") {
        Ok(_) {}
        Err(e) { return Err(f"promotion_uncertain: cannot reserve {marker}: {e}") }
    }
    let preflight = rf_promotion_lock(cwd, locks)
    match preflight {
        Ok(lock) {
            if lock != "" {
                rf_clear_promotion_marker(cwd, marker)?
                return Err(f"promotion_blocked_lock_exists: {lock}")
            }
        }
        Err(e) { return Err(f"promotion_uncertain: {marker}: {e}") }
    }
    match rf_check_deadline(hard_deadline_ms) {
        Ok(_) {}
        Err(e) {
            rf_clear_promotion_marker(cwd, marker)?
            return Err(e)
        }
    }
    let mut failed = "base_verify_failed: git did not leave a verified promotion"
    let mut refused_overwrite = false
    match rf_exec_deadline("git", args, cwd, 30000, hard_deadline_ms, true) {
        Ok(t) {
            let (rc, out, err) = t
            if rc != 0 {
                failed = f"base_ff_failed: {err.trim()} {out.trim()}"
                refused_overwrite = checked_out and err.contains("would be overwritten by merge")
            }
        }
        Err(e) { failed = e }
    }
    let mut promoted = false
    match rf_promotion_verify(cwd, branch_ref, merged_sha, checked_out, locks) {
        Ok(_) { promoted = true }
        Err(_) {
            let recovered: Result<bool, str> = if refused_overwrite {
                rf_verify_refused_promotion(cwd, branch_ref, cur_sha, locks)
            } else {
                rf_recover_promotion(cwd, branch_ref, cur_sha, merged_sha, checked_out, locks, added, modified, new_dirs)
            }
            match recovered {
                Ok(advanced) { promoted = advanced }
                Err(e) { return Err(f"promotion_uncertain: {marker}: {failed}; recovery failed: {e}") }
            }
        }
    }
    rf_clear_promotion_marker(cwd, marker)?
    if promoted {
        return Ok()
    }
    return Err(failed)
}

priv fn rf_advance_base_branch(iw: IntegrationWorktree, merged_sha: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let bb = iw.base_branch
    let branch_ref = f"refs/heads/{bb}"
    let cur_sha = rf_promotion_git(iw.repo_dir, ["rev-parse", "--verify", branch_ref], hard_deadline_ms)?.trim()
    if cur_sha != iw.base_sha {
        return Err(f"base_moved: {bb} moved from {iw.base_sha} to {cur_sha}")
    }
    let head_ref = rf_symbolic_head_ref(iw.repo_dir, hard_deadline_ms)?
    if head_ref == bb {
        return rf_promote_base(iw, iw.repo_dir, true, merged_sha, hard_deadline_ms)
    }
    let owner = rf_find_worktree_owner(iw.repo_dir, branch_ref, hard_deadline_ms)?
    if owner != "" {
        if rf_same_path(owner, iw.repo_dir) {
            return Err(f"base_checked_out: {bb} is checked out in {owner} while HEAD ref is {head_ref}")
        }
        return rf_promote_base(iw, owner, true, merged_sha, hard_deadline_ms)
    }
    return rf_promote_base(iw, iw.repo_dir, false, merged_sha, hard_deadline_ms)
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
    check_integration_worktree_clean_deadline(iw.worktree_path, hard_deadline_ms)?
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
    return create_integration_worktree_deadline(repo_dir, base_branch, run_id, 0)
}

fn create_integration_worktree_deadline(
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
                return Err(rf_append_cleanup_note(f"refinery: git worktree add failed: {add_err.trim()}", cleanup_integration_worktree(iw)))
            }
            return Ok(iw)
        }
        Err(e) {
            return Err(rf_append_cleanup_note(e, cleanup_integration_worktree(iw)))
        }
    }
}

priv fn rf_check_integration_cleanup_status(wp: str) -> Result<void, str> needs { exec } {
    let (rc, out, err) = rf_git(wp, ["-c", "core.quotePath=false", "status", "--ignored", "--porcelain", "--untracked-files=all", "--ignore-submodules=none"], 15000)?
    return rf_check_integration_status(rc, out, err)
}

priv fn rf_command(cmd: str, args: [str], cwd: str, input: str) -> Result<str, str> needs { exec } {
    let env_map: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex(cmd, args, cwd, env_map, input, 30000)?
    if rc != 0 or err.trim() != "" {
        return Err(f"{cmd}(rc={rc}): {rf_clip(err.trim(), 300)}")
    }
    return Ok(out)
}

priv fn rf_restore_quarantine(repo: str, wp: str, q: str, reason: str) -> Result<str, str> needs { fs, exec } {
    let _ = rf_command("mv", ["--no-copy", "-nT", "--", q, wp], repo, "")
    match fs_exists(q) {
        Ok(still) {
            if not still {
                return Ok(f"[preserved integration_worktree={wp}] {reason}")
            }
        }
        Err(_) {}
    }
    return Ok(f"[preserved integration_worktree={q}] {reason}")
}

priv fn rf_is_real_dir(cwd: str, rel: str) -> Result<bool, str> needs { exec } {
    let env_map: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("sh", ["-c", "[ -d \"$1\" ] && [ ! -L \"$1\" ]", "sh", rel], cwd, env_map, "", 10000)?
    return Ok(rc == 0)
}

priv fn rf_collect_quarantine_dirs(root: str, rel: str, top: bool, mut dirs: [str]) -> Result<bool, str> needs { fs, exec } {
    let dir_path = if rel == "" { root } else { f"{root}/{rel}" }
    let entries = match fs_list_dir(dir_path) {
        Ok(xs) => xs
        Err(_) => return Ok(false)
    }
    for name in entries {
        if top and name == ".git" {
            continue
        }
        let child_rel = if rel == "" { name } else { f"{rel}/{name}" }
        if not rf_is_real_dir(root, child_rel)? {
            return Ok(false)
        }
        if not rf_collect_quarantine_dirs(root, child_rel, false, mut dirs)? {
            return Ok(false)
        }
        dirs.push(child_rel)
    }
    return Ok(true)
}

priv fn rf_remove_quarantine(q: str) -> Result<str, str> needs { fs, exec } {
    let env_map: Map<str, str> = {}
    let (ptr_rc, _, _) = exec_run_ex("sh", ["-c", "[ -f .git ] && [ ! -L .git ]", "sh"], q, env_map, "", 10000)?
    if ptr_rc != 0 {
        return Ok("concurrent_write_detected")
    }
    let git_ptr_data = match fs_read_text(f"{q}/.git") {
        Ok(d) => d
        Err(_) => return Ok("concurrent_write_detected")
    }
    let tracked_raw = match rf_command("git", ["ls-files", "-z"], q, "") {
        Ok(o) => o
        Err(_) => return Ok("concurrent_write_detected")
    }
    let head_raw = match rf_command("git", ["ls-tree", "-r", "--name-only", "-z", "HEAD"], q, "") {
        Ok(o) => o
        Err(_) => return Ok("concurrent_write_detected")
    }
    let verbose_raw = match rf_command("git", ["ls-files", "-v", "-z"], q, "") {
        Ok(o) => o
        Err(_) => return Ok("concurrent_write_detected")
    }
    if (tracked_raw != "" and tracked_raw.byte_at(tracked_raw.len() - 1) != 0) or (head_raw != "" and head_raw.byte_at(head_raw.len() - 1) != 0) or (verbose_raw != "" and verbose_raw.byte_at(verbose_raw.len() - 1) != 0) {
        return Ok("concurrent_write_detected")
    }
    let tracked = rf_split_nul(tracked_raw)
    let head_files = rf_split_nul(head_raw)
    let verbose = rf_split_nul(verbose_raw)
    let s_tracked = rf_sort_str_list(tracked)
    let s_head = rf_sort_str_list(head_files)
    if s_tracked.len() != s_head.len() or verbose.len() != tracked.len() {
        return Ok("concurrent_write_detected")
    }
    for i in 0..s_tracked.len() {
        if s_tracked[i] != s_head[i] {
            return Ok("concurrent_write_detected")
        }
    }
    for i in 0..tracked.len() {
        if verbose[i] != f"H {tracked[i]}" or not rf_safe_rel_path(tracked[i]) {
            return Ok("concurrent_write_detected")
        }
    }
    for p in tracked {
        let (u_rc, _, _) = exec_run_ex("sh", ["-c", "if [ -L \"$1\" ] || [ -f \"$1\" ]; then unlink \"$1\"; else exit 1; fi", "sh", p], q, env_map, "", 10000)?
        if u_rc != 0 {
            return Ok("concurrent_write_detected")
        }
    }
    let mut dirs: [str] = []
    if not rf_collect_quarantine_dirs(q, "", true, mut dirs)? {
        return Ok("concurrent_write_detected")
    }
    for d in dirs {
        let (r_rc, _, _) = exec_run_ex("rmdir", ["--", d], q, env_map, "", 10000)?
        if r_rc != 0 {
            return Ok("rmdir_nonempty")
        }
    }
    let remaining = match fs_list_dir(q) {
        Ok(xs) => xs
        Err(_) => return Ok("rmdir_nonempty")
    }
    if remaining.len() != 1 or remaining[0] != ".git" {
        return Ok("rmdir_nonempty")
    }
    let (ptr_chk, _, _) = exec_run_ex("sh", ["-c", "[ -f .git ] && [ ! -L .git ]", "sh"], q, env_map, "", 10000)?
    if ptr_chk != 0 {
        return Ok("rmdir_nonempty")
    }
    let (un_rc, _, _) = exec_run_ex("unlink", [".git"], q, env_map, "", 10000)?
    if un_rc != 0 {
        return Ok("rmdir_nonempty")
    }
    let (rm_root_rc, _, _) = exec_run_ex("rmdir", ["--", q], "/tmp", env_map, "", 10000)?
    if rm_root_rc != 0 {
        let _ = fs_write_text(f"{q}/.git", git_ptr_data)
        return Ok("rmdir_nonempty")
    }
    return Ok("")
}

priv fn rf_quarantine_integration(iw: IntegrationWorktree) -> Result<str, str> needs { fs, exec } {
    let wp = iw.worktree_path
    match rf_check_integration_cleanup_status(wp) {
        Ok(_) {}
        Err(e) { return Ok(f"[preserved integration_worktree={wp}] {e}") }
    }
    let repo = iw.repo_dir
    let q = match rf_command("mktemp", ["-d", "--", f"{wp}.cleanup_XXXXXXXXXX"], repo, "") {
        Ok(out) => out[..out.len() - 1]
        Err(e) { return Ok(f"[preserved integration_worktree={wp}] quarantine_create_failed: {e}") }
    }
    match rf_command("mv", ["--no-copy", "-T", "--", wp, q], repo, "") {
        Ok(_) {}
        Err(e) {
            let _ = rf_command("rmdir", ["--", q], repo, "")
            return Ok(f"[preserved integration_worktree={wp}] quarantine_rename_failed: {e}")
        }
    }
    match rf_check_integration_cleanup_status(q) {
        Ok(_) {}
        Err(e) { return rf_restore_quarantine(repo, wp, q, e) }
    }
    match rf_remove_quarantine(q) {
        Ok(out) {
            if out.trim() != "" {
                return rf_restore_quarantine(repo, wp, q, out.trim())
            }
        }
        Err(e) { return rf_restore_quarantine(repo, wp, q, f"tracked_cleanup_failed: {e}") }
    }
    return Ok("")
}

fn cleanup_integration_worktree(iw: IntegrationWorktree) -> Result<str, str> needs { fs, exec } {
    let mut failures: [str] = []
    let wp = iw.worktree_path
    if wp != "" {
        match fs_exists(wp) {
            Ok(still) {
                if still {
                    let note = rf_quarantine_integration(iw)?
                    if note != "" {
                        return Ok(note)
                    }
                }
            }
            Err(e) {
                return Ok(f"[preserved integration_worktree={wp}] worktree_path_check_failed: {rf_clip(e, 150)}")
            }
        }
    }
    if wp != "" {
        match fs_exists(wp) {
            Ok(still) {
                if still {
                    return Ok(f"[preserved integration_worktree={wp}] worktree_path_reappeared")
                }
            }
            Err(e) {
                return Ok(f"[preserved integration_worktree={wp}] worktree_path_check_failed: {rf_clip(e, 150)}")
            }
        }
    }
    match rf_git(iw.repo_dir, ["worktree", "prune", "--expire", "now"], 15000) {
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

    match check_integration_worktree_clean_deadline(wp, hard_deadline_ms) {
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
    let iw = match create_integration_worktree_deadline(repo_dir, base_branch, task_id, hard_deadline_ms) {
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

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
    if not ev.verify_passed or ev.verify_exit_code != 0 {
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

priv fn rf_worktree_registrations(repo: str, path: str, realpath_flag: str) -> Result<(str, str), str> needs { exec } {
    let env_map: Map<str, str> = {}
    let script = "realpath \"$1\" -- \"$2\" && exec git worktree list --porcelain -z"
    let (rc, out, err) = exec_run_ex("sh", ["-c", script, "sh", realpath_flag, path], repo, env_map, "", 500)?
    let boundary = out.find("\0")
    if rc != 0 or err != "" or boundary <= 0 or out.len() >= 16 * 1024 * 1024 or not out.ends_with("\0\0") {
        return Err("worktree registration inconclusive")
    }
    return Ok((out[..boundary], out[boundary + 1..]))
}

fn worktree_registration(repo: str, path: str, expected_branch: str) -> str needs { exec } {
    if path == "" or expected_branch == "" { return "mismatch" }
    let (canonical_path, records) = match rf_worktree_registrations(repo, path, "-ez") {
        Ok(v) => v
        Err(_) => return "inconclusive"
    }
    let expected_path = f"worktree {canonical_path}"
    let expected_ref = f"branch refs/heads/{expected_branch}"
    let mut path_matches = false
    let mut initializing = false
    for field in records.split("\0") {
        if field == "" { path_matches = false }
        if field.starts_with("worktree ") { path_matches = field == expected_path }
        if path_matches and field == expected_ref { return "match" }
        if path_matches and (field == "locked initializing" or field == "HEAD 0000000000000000000000000000000000000000" or field == "HEAD 0000000000000000000000000000000000000000000000000000000000000000") {
            initializing = true
        }
    }
    return if initializing { "inconclusive" } else { "mismatch" }
}

fn unverified_worktree_note(label: str, path: str) -> str {
    return f"[unverified {label}={path}] (registration inconclusive)"
}

fn missing_worktree_recovery(repo: str, path: str, branch: str, label: str) -> (str, str) needs { exec } {
    if path == "" { return ("", "") }
    let (canonical_path, records) = match rf_worktree_registrations(repo, path, "-mz") {
        Ok(v) => v
        Err(_) => return (unverified_worktree_note(label, path), "")
    }
    let expected_ref = f"branch refs/heads/{branch}"
    let mut stale = ""
    let mut moved = ""
    for record in records.split("\0\0") {
        let fields = record.split("\0")
        if fields.len() == 0 or not fields[0].starts_with("worktree ") { continue }
        let registered = fields[0][9..]
        if registered == canonical_path {
            stale = f"[stale worktree={registered}]"
        } else if branch != "" {
            for field in fields {
                if field == expected_ref { moved = registered }
            }
        }
    }
    if moved == "" { return (stale, "") }
    let note = f"[preserved {label}={moved}] (worktree registration moved)"
    return (if stale == "" { note } else { f"{note} {stale}" }, moved)
}

fn rf_worktree_owner_script() -> str {
    return r#"
item=$1; original=$2; branch=$3; expected=$4; token=${5:-}
fail() { printf '%s' "$1"; exit 1; }
[ -d "$item" ] && [ ! -L "$item" ] && [ -f "$item/.git" ] && [ ! -L "$item/.git" ] || fail invalid_worktree_pointer
IFS= read -r pointer < "$item/.git" || fail invalid_worktree_pointer
case $pointer in 'gitdir: '*) dir=${pointer#gitdir: };; *) fail invalid_worktree_pointer;; esac
[ -n "$dir" ] || fail invalid_worktree_pointer
cmp -s "$item/.git" - <<EOF || fail invalid_worktree_pointer
$pointer
EOF
case $dir in /*) ;; *) dir=$original/$dir;; esac
admin=$(realpath -e -- "$dir") || fail invalid_worktree_gitdir
common=$(git rev-parse --path-format=absolute --git-common-dir) && common=$(realpath -e -- "$common") || fail invalid_common_gitdir
[ "${admin%/*}" = "$common/worktrees" ] && [ -d "$admin" ] || fail foreign_worktree_gitdir
[ -z "$expected" ] || [ "$admin" = "$expected" ] || fail worktree_gitdir_changed
back=$(cat -- "$admin/gitdir") && back=$(realpath -m -- "$back") && original_git=$(realpath -m -- "$original/.git") &&
    [ "$back" = "$original_git" ] || fail worktree_registration_changed
if [ -n "$token" ]; then
    [ -f "$admin/locked" ] && [ ! -L "$admin/locked" ] &&
        printf '%s\n' "$token" | cmp -s -- "$admin/locked" - || fail worktree_lock_changed
fi
[ ! -L "$admin/HEAD" ] && printf 'ref: refs/heads/%s\n' "$branch" | cmp -s -- "$admin/HEAD" - || fail worktree_branch_changed
printf '%s' "$admin"
"#
}

fn rf_unlock_cleanup_worktree(repo: str, path: str, admin: str, token: str) -> Result<void, str> needs { exec } {
    let vars: Map<str, str> = {}
    let script = "[ -f \"$2/locked\" ] && [ ! -L \"$2/locked\" ] && printf '%s\\n' \"$3\" | cmp -s -- \"$2/locked\" - || exit 0; exec git worktree unlock -- \"$1\""
    let (rc, _, err) = exec_run_ex("sh", ["-c", script, "sh", path, admin, token], repo, vars, "", 1000)?
    if rc != 0 { return Err(f"cleanup unlock failed: {err.trim()}") }
    return Ok()
}

struct WorktreeSetupFailure {
    detail: str
    note: str
    branch: str
    worktree: str
}

fn rf_setup_failure(detail: str) -> WorktreeSetupFailure {
    return WorktreeSetupFailure(detail: detail, note: "", branch: "", worktree: "")
}

fn rf_setup_note(failure: WorktreeSetupFailure, integration: bool) -> str {
    let mut note = failure.note
    if failure.worktree != "" {
        if integration {
            note = f"[preserved integration_worktree={failure.worktree}]"
        } else {
            note = f"[preserved branch={failure.branch} worktree={failure.worktree}]"
        }
        if failure.note != "" { note += f" ({failure.note})" }
    } else if failure.branch != "" {
        note = f"[preserved branch={failure.branch}]"
        if failure.note != "" { note += f" ({failure.note})" }
    }
    return note
}

priv fn rf_recover_setup_worktree(repo: str, path: str, branch: str, base_sha: str, detail: str) -> WorktreeSetupFailure needs { exec } {
    let env_map: Map<str, str> = {}
    let script = r#"
path=$1; branch=$2; base=$3; ref=refs/heads/$2
result() { printf '%s' "$1"; exit 0; }
if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    git show-ref --verify --quiet "$ref"
    case $? in 0) result branch;; 1) result clean;; *) result uncertain;; esac
fi
owner() (
    set -- "$path" "$path" "$branch" ""
"# + rf_worktree_owner_script() + r#"
)
admin=$(owner) || result foreign
[ "$(git rev-parse --verify "$ref")" = "$base" ] || result changed
partial=
if [ -e "$admin/locked" ] || [ -L "$admin/locked" ]; then
    [ -f "$admin/locked" ] && [ ! -L "$admin/locked" ] || result changed
    [ "$(cat -- "$admin/locked")" = initializing ] || result changed
    partial=initializing
fi
valid_index=
if [ -f "$admin/index" ] && [ ! -L "$admin/index" ] && git -C "$path" ls-files >/dev/null 2>&1; then
    valid_index=yes
fi
if [ -z "$partial" ]; then
    if [ -e "$admin/index.lock" ] || [ -L "$admin/index.lock" ]; then
        [ -z "$valid_index" ] || result changed
    else
        [ -n "$valid_index" ] && result complete
        result changed
    fi
fi
[ ! -L "$admin/index" ] && [ ! -L "$admin/index.lock" ] || result changed
if [ -n "$valid_index" ]; then
    git -C "$path" diff-index --cached --quiet "$base" -- || result changed
fi
holder=$(bash -c "$4" bash "$path" "$$") && [ -z "$holder" ] || result changed
holder=$(bash -c "$4" bash "$admin" "$$") && [ -z "$holder" ] || result changed
tmp=$(mktemp -d) || result changed
trap 'rm -rf -- "$tmp"' EXIT
export GIT_INDEX_FILE=$tmp/index
git -C "$path" read-tree "$base" || result changed
git -C "$path" ls-files --stage >"$tmp/staged" || result changed
grep -q '^160000 ' "$tmp/staged"
[ "$?" -eq 1 ] || result changed
git -C "$path" ls-files --others --directory -z >"$tmp/extra" && [ ! -s "$tmp/extra" ] || result changed
git -C "$path" update-index --refresh >/dev/null 2>&1
git -C "$path" diff-files --quiet --no-ext-diff --ignore-submodules=none --diff-filter=d -- || result changed
unset GIT_INDEX_FILE
[ "$(owner)" = "$admin" ] && [ "$(git rev-parse --verify "$ref")" = "$base" ] || result changed
if [ "$partial" = initializing ]; then
    [ "$(cat -- "$admin/locked")" = initializing ] && git worktree unlock -- "$path" || result changed
else
    [ ! -e "$admin/locked" ] && [ ! -L "$admin/locked" ] || result changed
fi
git worktree remove --force -- "$path" || result changed
git update-ref -d "$ref" "$base" || result branch
result clean
"#
    let state = match exec_run_ex("sh", ["-c", script, "sh", path, branch, base_sha, rf_open_paths_script()], repo, env_map, "", 2500) {
        Ok(t) => if t.0 == 0 { t.1 } else { "uncertain" }
        Err(_) => "uncertain"
    }
    if state == "clean" { return rf_setup_failure(detail) }
    if state == "complete" or state == "changed" {
        let note = if state == "changed" { "manual repair required: interrupted checkout could not be safely removed" } else { "" }
        return WorktreeSetupFailure(detail: detail, note: note, branch: branch, worktree: path)
    }
    if state == "branch" {
        let (note, moved) = missing_worktree_recovery(repo, path, branch, "worktree")
        if moved != "" {
            return WorktreeSetupFailure(detail: detail, note: "manual repair required: worktree registration moved", branch: branch, worktree: moved)
        }
        let extra = if note == "" { "setup left a branch without a worktree" } else { f"manual repair required: {note}" }
        return WorktreeSetupFailure(detail: detail, note: extra, branch: branch, worktree: "")
    }
    let note = f"[unverified branch={branch} worktree={path}] (manual repair required: setup ownership or cleanup inconclusive)"
    return WorktreeSetupFailure(detail: detail, note: note, branch: "", worktree: "")
}

fn rf_add_worktree(repo: str, path: str, branch: str, base_sha: str, deadline: i64) -> Result<void, WorktreeSetupFailure> needs { clock, exec } {
    let check = "if [ -e \"$1\" ] || [ -L \"$1\" ]; then exit 2; fi; exec git show-ref --verify --quiet \"refs/heads/$2\""
    if deadline > 0 and deadline - now_ms() < 1500 { return Err(rf_setup_failure("hard_timeout before promotion")) }
    match rf_exec_deadline("sh", ["-c", check, "sh", path, branch], repo, 500, deadline, false) {
        Ok(t) {
            if t.0 != 1 {
                return Err(WorktreeSetupFailure(detail: "worktree path or branch is occupied or could not be checked",
                    note: f"[unverified branch={branch} worktree={path}] (manual repair required: existing or uncertain setup state)", branch: "", worktree: ""))
            }
        }
        Err(e) => return Err(rf_setup_failure(e))
    }
    let mut add_deadline = deadline
    if deadline > 0 {
        let remaining = deadline - now_ms()
        if remaining < 1500 { return Err(rf_setup_failure("hard_timeout before promotion")) }
        add_deadline -= min(500, remaining / 4)
    }
    let wt_script = r#"
u=$(umask)
umask 0077
git worktree add -b "$1" "$2" "$3" || exit $?
chmod 0700 -- "$2" || exit $?
umask "$u"
dir_m=$(printf '%04o' $((0777 & ~8#$u)))
file_m=$(printf '%04o' $((0666 & ~8#$u)))
exec_m=$(printf '%04o' $((0777 & ~8#$u)))
find "$2" -mindepth 1 -type d -exec chmod "$dir_m" -- {} + || exit $?
find "$2" -type f -perm -0100 -exec chmod "$exec_m" -- {} + || exit $?
find "$2" -type f ! -perm -0100 -exec chmod "$file_m" -- {} + || exit $?
find . -path ./.git -prune -o -type f ! -perm "$file_m" ! -perm "$exec_m" -printf '%m\t%P\0' | while IFS= read -r -d '' entry; do
    m=${entry%%	*}
    f=${entry#*	}
    [ -n "$m" ] && [ -n "$f" ] && [ -f "$2/$f" ] && [ ! -L "$2/$f" ] || continue
    chmod "$m" -- "$2/$f" || exit $?
done
find . -path ./.git -prune -o -mindepth 1 -type d ! -perm "$dir_m" -printf '%m\t%P\0' | while IFS= read -r -d '' entry; do
    m=${entry%%	*}
    d=${entry#*	}
    [ -n "$m" ] && [ -n "$d" ] && [ -d "$2/$d" ] && [ ! -L "$2/$d" ] || continue
    [ $((8#$m & 128)) -ne 0 ] || continue
    chmod "$m" -- "$2/$d" || exit $?
done
"#
    let detail = match rf_exec_deadline("bash", ["-c", wt_script, "bash", branch, path, base_sha], repo, 30000, add_deadline, false) {
        Ok(added) {
            let mut message = f"git worktree add failed: {added.2.trim()}"
            if added.0 == 0 {
                let registration = worktree_registration(repo, path, branch)
                if registration == "match" { return Ok() }
                message = f"worktree add registration {registration} for expected path and branch"
            }
            message
        }
        Err(e) => e
    }
    return Err(rf_recover_setup_worktree(repo, path, branch, base_sha, detail))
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
    let mut owner = ""
    for e in entries {
        if e.branch == branch_ref and e.path != "" {
            if owner != "" {
                return Err(f"base_owner_ambiguous: {branch_ref} is checked out in both {owner} and {e.path}")
            }
            owner = e.path
        }
    }
    return Ok(owner)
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
    for seg in target.split("/") {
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
        ["diff", "--name-status", "-z", "-M", f"{base}..HEAD", "--"],
        15000, hard_deadline_ms
    )?
    if ns_rc != 0 or ns_err != "" or not rf_complete_nul_output(ns_out) {
        return Err(f"scope_check_failed: git diff --name-status failed (rc={ns_rc}): {rf_clip(ns_err.trim(), 300)}")
    }
    verify_diff_name_status_ownership(ns_out, owned_files, allow_unrestricted)?
    verify_rename_contract_scope(ns_out)?
    let changed = parse_git_name_status_paths(ns_out)
    if changed.len() == 0 {
        return Ok()
    }
    let (ls_rc, ls_out, ls_err) = rf_git_deadline(wp, ["ls-tree", "-r", "-z", "HEAD"], 15000, hard_deadline_ms)?
    if ls_rc != 0 or ls_err != "" or not rf_complete_nul_output(ls_out) {
        return Err(f"scope_check_failed: git ls-tree failed (rc={ls_rc}): {rf_clip(ls_err.trim(), 300)}")
    }
    let mut all_paths: [str] = []
    let mut sym_links: [str] = []
    let mut sym_shas: [str] = []
    for line in rf_split_nul(ls_out) {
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
    let (rc, out, err) = rf_git_deadline(worktree_path, ["diff", "--name-status", "-z", "-M", base_sha, target_sha, "--"], 15000, hard_deadline_ms)?
    if rc != 0 or err.trim() != "" or not rf_complete_nul_output(out) {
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
    let (left, _) = normalize_owned_path(a)
    let (right, _) = normalize_owned_path(b)
    return left != "" and right != "" and (left == right or left.starts_with(right + "/") or right.starts_with(left + "/"))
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

priv fn rf_promotion_lock(cwd: str, paths: [str], deadline: i64) -> Result<str, str> needs { clock, exec } {
    let mut args = ["-c", "for p do if [ -e \"$p\" ] || [ -L \"$p\" ]; then printf '%s' \"$p\"; break; fi; done", "sh"]
    for p in paths {
        args.push(p)
    }
    return rf_command_deadline("sh", args, cwd, "", deadline)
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

priv fn rf_promotion_verify_deadline(cwd: str, branch_ref: str, sha: str, checked_out: bool, locks: [str], hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    rf_check_deadline(hard_deadline_ms)?
    let actual = rf_promotion_git(cwd, ["rev-parse", "--verify", branch_ref], hard_deadline_ms)?
    if actual.trim() != sha {
        return Err(f"unexpected {branch_ref}: {actual.trim()}, expected {sha}")
    }
    if checked_out {
        let head = rf_promotion_git(cwd, ["symbolic-ref", "HEAD"], hard_deadline_ms)?
        let rev = rf_promotion_git(cwd, ["rev-parse", "--verify", "HEAD"], hard_deadline_ms)?
        let status = rf_promotion_git(cwd, ["--no-optional-locks", "status", "--porcelain", "--untracked-files=no", "--ignore-submodules=none"], hard_deadline_ms)?
        if head.trim() != branch_ref or rev.trim() != sha or status != "" {
            return Err(f"checkout does not match {branch_ref} at {sha}: {rf_clip(status.trim(), 300)}")
        }
    }
    if locks.len() > 0 {
        let mut args = ["-c", "for p do if [ -e \"$p\" ] || [ -L \"$p\" ]; then printf '%s' \"$p\"; break; fi; done", "sh"]
        for p in locks {
            args.push(p)
        }
        let (rc, lock, err) = rf_exec_deadline("sh", args, cwd, 1000, hard_deadline_ms, false)?
        if rc != 0 or err != "" or lock != "" {
            return Err(f"lock check failed or lock remains: {lock}{err}")
        }
    }
    return rf_check_deadline(hard_deadline_ms)
}

priv fn rf_promotion_concurrent_error(added: bool) -> str {
    if added {
        return "concurrent_write_to_added_file"
    }
    return "concurrent_base_edit_preserved"
}

priv fn rf_recover_checkout(cwd: str, sha: str, policy: RefineryTargetPolicy, locks: [str], normalized: bool, deadline: i64) -> Result<void, str> needs { clock, exec, rand } {
    let cur_sha = policy.base_sha
    let merged_sha = policy.commit
    let old = rf_tree_blobs(rf_promotion_git(cwd, ["ls-tree", "-r", "-z", cur_sha], deadline)?)?
    let new = rf_tree_blobs(rf_promotion_git(cwd, ["ls-tree", "-r", "-z", merged_sha], deadline)?)?
    let mut paths: [str] = []
    let mut before: [str] = []
    let mut after: [str] = []
    let mut was_added: [bool] = []
    let mut materialize = StrBuf::new(64)
    let mut restore_modes: [str] = []
    let modes = if sha == cur_sha { rf_inspect_modes(cwd, policy.paths, deadline)? } else { policy.source_modes }
    for p in rf_split_nul(policy.added + policy.modified) {
        let base = old.get(p).unwrap_or("")
        let merged = new.get(p).unwrap_or("")
        let actual = rf_file_identity(cwd, cwd, p, deadline)?
        if (sha == merged_sha and actual != merged) or (actual != base and actual != merged) {
            return Err(f"{rf_promotion_concurrent_error(base == \"\")}: {cwd}/{p}")
        }
        if sha == cur_sha and base != actual {
            let got = modes.get(p).unwrap_or("")
            let original = policy.source_modes.get(p).unwrap_or("")
            let expected = policy.target_modes.get(p).unwrap_or("")
            let allowed = if normalized {
                got == expected
            } else {
                got == "" or got == original or got == expected or got == rf_git_checkout_mode(policy, p)
            }
            if not allowed {
                return Err(f"concurrent_base_edit_preserved: permissions changed in {cwd}/{p}")
            }
            paths.push(p)
            before.push(actual)
            after.push(base)
            was_added.push(base == "")
            if base != "" {
                materialize.push(p)
                materialize.push_byte(0)
                if original.starts_with("f ") { restore_modes.push(f"{original}\t{p}") }
            }
        }
    }
    let lock = rf_promotion_lock(cwd, locks, deadline)?
    if lock != "" {
        return Err(f"unverified lock preserved: {lock}")
    }
    let (index_rc, _, index_err) = rf_git_deadline(cwd, ["--no-optional-locks", "diff", "--cached", "--quiet", sha, "--"], 1000, deadline)?
    if index_rc == 1 and index_err == "" and sha == cur_sha {
        let _ = rf_promotion_git(cwd, ["--no-optional-locks", "diff", "--cached", "--quiet", merged_sha, "--"], deadline)?
        let _ = rf_promotion_git(cwd, ["read-tree", "-m", merged_sha, sha], deadline)?
    } else if index_rc != 0 or index_err != "" {
        return Err("recovery_index_not_verified")
    }
    if paths.len() == 0 {
        return Ok()
    }
    let raw = rf_command_deadline("mktemp", ["-d", "--", f"{cwd}/.mage-promotion-recovery_XXXXXXXXXX"], cwd, "", deadline)?
    let scratch = raw[..raw.len() - 1]
    match rf_recover_staged_paths(cwd, scratch, paths, before, after, was_added, materialize.to_str(), rf_path_list(restore_modes), deadline) {
        Ok(_) {}
        Err(e) {
            let reason = match rf_restore_file_writes(cwd, f"{scratch}/parked") {
                Ok(_) => e
                Err(thaw) => f"{e}; {thaw}"
            }
            return Err(f"{reason} [preserved recovery_files={scratch}]")
        }
    }
    let _ = rf_command_deadline("find", [scratch, "-depth", "-type", "d", "-exec", "rmdir", "--", "{}", ";"], cwd, "", deadline)?
    let dirs = rf_sort_dirs_deepest(policy.new_dirs)
    for dir in dirs {
        let _ = rf_exec_deadline("rmdir", ["--", dir], cwd, 1000, deadline, false)?
    }
    return Ok()
}

priv fn rf_recover_staged_paths(cwd: str, scratch: str, paths: [str], before: [str], after: [str], was_added: [bool], materialize: str, restore_modes: str, deadline: i64) -> Result<void, str> needs { clock, exec, rand } {
    let restore = f"{scratch}/restore"
    let parked = f"{scratch}/parked"
    let _ = rf_command_deadline("mkdir", ["--", restore, parked], cwd, "", deadline)?
    if materialize != "" {
        let _ = rf_command_deadline("git", ["checkout-index", f"--prefix={restore}/", "-z", "--stdin"], cwd, materialize, deadline)?
        rf_apply_modes(restore, restore_modes, deadline)?
    }
    for i in 0..paths.len() {
        let p = paths[i]
        if after[i] != "" and rf_file_identity(restore, cwd, p, deadline)? != after[i] {
            return Err(f"recovery checkout did not reproduce {p}")
        }
        if rf_file_identity(cwd, cwd, p, deadline)? != before[i] {
            return Err(rf_promotion_concurrent_error(was_added[i]))
        }
        if before[i] != "" {
            rf_move_quarantine_file(cwd, parked, p, deadline)?
            let parked_file = f"{parked}/{p}"
            let _ = rf_command_deadline("find", [parked_file, "-type", "f", "-exec", "chmod", "a-w", "--", "{}", "+"], cwd, "", deadline)?
            let staged = rf_file_identity(parked, cwd, p, deadline)
            if staged.is_err() or staged.unwrap_or("") != before[i] {
                rf_restore_file_writes(cwd, parked_file)?
                let _ = rf_move_quarantine_file(parked, cwd, p, deadline)
                return Err(rf_promotion_concurrent_error(was_added[i]))
            }
        }
        if after[i] != "" {
            match rf_move_quarantine_file(restore, cwd, p, deadline) {
                Ok(_) {}
                Err(_) { return Err(rf_promotion_concurrent_error(was_added[i])) }
            }
        }
    }
    return rf_cleanup_parked_files(cwd, scratch, parked, paths, before, was_added, deadline)
}

priv fn rf_cleanup_parked_files(cwd: str, scratch: str, parked: str, paths: [str], before: [str], was_added: [bool], deadline: i64) -> Result<void, str> needs { clock, exec, rand } {
    let vault = f"{scratch}/.mage_rm_{rand_u64()}"
    let item = f"{vault}/item_{rand_u64()}"
    let removed = rf_check_and_remove_parked(cwd, scratch, parked, vault, item, paths, before, was_added, deadline)
    match removed {
        Ok(_) { return Ok() }
        Err(e) {
            if e != "quarantine_vault_create_failed" {
                match rf_recover_cleanup_vault(cwd, vault, item, parked, "") {
                    Ok(_) {}
                    Err(restore) { return Err(f"{e}; {restore}; check {item}") }
                }
            }
            match rf_restore_file_writes(cwd, parked) {
                Ok(_) { return Err(e) }
                Err(restore) { return Err(f"{e}; {restore}") }
            }
        }
    }
}

priv fn rf_check_and_remove_parked(cwd: str, scratch: str, parked: str, vault: str, item: str, paths: [str], before: [str], was_added: [bool], deadline: i64) -> Result<void, str> needs { clock, exec } {
    let _ = rf_command_deadline("find", [parked, "-depth", "(", "-type", "f", "-o", "-type", "d", ")", "-exec", "chmod", "a-w", "--", "{}", "+"], cwd, "", deadline)?
    rf_check_open_paths(scratch, deadline)?
    rf_verify_parked_files(cwd, parked, paths, before, was_added, deadline)?
    rf_check_open_paths(scratch, deadline)?
    rf_verify_parked_files(cwd, parked, paths, before, was_added, deadline)?
    rf_cleanup_vault_step(cwd, rf_stage_cleanup_vault_script(), [parked, vault, item], deadline)?
    return rf_cleanup_vault_step(cwd, rf_remove_in_vault_script(), [vault, item, rf_open_paths_script()], deadline)
}

priv fn rf_verify_parked_files(cwd: str, parked: str, paths: [str], before: [str], was_added: [bool], deadline: i64) -> Result<void, str> needs { clock, exec } {
    let mut files: Map<str, bool> = {}
    let mut dirs: Map<str, bool> = {}
    for i in 0..paths.len() {
        if before[i] != "" {
            let p = paths[i]
            if rf_file_identity(parked, cwd, p, deadline)? != before[i] {
                return Err(f"{rf_promotion_concurrent_error(was_added[i])}: {parked}/{p}")
            }
            files.set(p, true)
            for j in 0..p.len() {
                if p.byte_at(j) == 47 { dirs.set(p[..j], true) }
            }
        }
    }
    let entries = rf_command_deadline("find", [".", "-mindepth", "1", "!", "-type", "d", "-print0"], parked, "", deadline)?
    let subdirs = rf_command_deadline("find", [".", "-mindepth", "1", "-type", "d", "-print0"], parked, "", deadline)?
    for entry in rf_split_nul(entries) {
        let extra = entry[2..]
        if not files.contains(extra) { return Err(f"concurrent_base_edit_preserved: unexpected parked entry: {parked}/{extra}") }
    }
    for entry in rf_split_nul(subdirs) {
        let extra = entry[2..]
        if not dirs.contains(extra) { return Err(f"concurrent_base_edit_preserved: unexpected parked entry: {parked}/{extra}") }
    }
    return Ok()
}

priv fn rf_recover_promotion(cwd: str, policy: RefineryTargetPolicy, locks: [str], gate: str, deadline: i64) -> (str, str) needs { clock, exec, rand } {
    let actual = match rf_promotion_git(cwd, ["rev-parse", "--verify", policy.branch], deadline) {
        Ok(v) => v.trim()
        Err(e) => return ("uncertain", e)
    }
    if actual != policy.base_sha and actual != policy.commit {
        return ("uncertain", f"unexpected {policy.branch}: {actual}")
    }
    let checked_out = policy.owner != ""
    let state = if actual == policy.commit { "advanced" } else { "unchanged" }
    let normalized = if gate == "" { false } else {
        match rf_promotion_lock(cwd, [f"{gate}/normalized"], deadline) {
            Ok(path) => path != ""
            Err(e) => return (state, e)
        }
    }
    match rf_verify_recovered_promotion(cwd, actual, policy, checked_out, locks, normalized, deadline) {
        Ok(_) => return (state, "")
        Err(e) => return (state, e)
    }
}

priv fn rf_verify_recovered_promotion(cwd: str, sha: str, policy: RefineryTargetPolicy, checked_out: bool, locks: [str], normalized: bool, deadline: i64) -> Result<void, str> needs { clock, exec, rand } {
    if checked_out {
        let head = rf_promotion_git(cwd, ["symbolic-ref", "HEAD"], deadline)?
        if head.trim() != policy.branch { return Err(f"HEAD no longer points at {policy.branch}") }
        rf_recover_checkout(cwd, sha, policy, locks, normalized, deadline)?
        if sha == policy.base_sha {
            rf_verify_source_modes(policy, deadline)?
        } else {
            rf_verify_target_modes(policy, policy.owner, false, deadline)?
        }
    }
    return rf_promotion_verify_deadline(cwd, policy.branch, sha, checked_out, locks, deadline)
}

priv fn rf_reserve_promotion(cwd: str, marker: str, token: str, policy: RefineryTargetPolicy, deadline: i64) -> Result<str, str> needs { clock, exec } {
    let script = r#"
set -e
umask 0077
mkdir -- "$1"
set -C
cat > "$1/$2"
stat -c '%d:%i' -- "$1"
"#
    let record = f"branch={policy.branch}\nbase={policy.base_sha}\nbase_tree={policy.base_tree}\ncandidate={policy.commit}\nevaluated_tree={policy.tree}\nowner={policy.owner}\nworktree={policy.worktree}\nguard={token}\n"
    return rf_command_deadline("sh", ["-c", script, "sh", marker, token], cwd, record, deadline)
}

priv fn rf_clear_promotion_marker(cwd: str, marker: str, token: str, identity: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    let script = r#"
set -e
[ ! -L "$1" ] && [ "$(stat -c '%d:%i' -- "$1")" = "$3" ] || exit 1
[ -f "$1/$2" ] && [ ! -L "$1/$2" ] || exit 1
if [ -d "$1/hooks" ]; then rm -rf -- "$1/hooks"; fi
rm -- "$1/$2"
[ "$(stat -c '%d:%i' -- "$1")" = "$3" ]
rmdir -- "$1"
"#
    let _ = rf_command_deadline("sh", ["-c", script, "sh", marker, token, identity.trim()], cwd, "", deadline)?
    return Ok()
}

priv fn rf_record_promotion_problem(cwd: str, marker: str, token: str, identity: str, reason: str) needs { clock, exec } {
    let script = r#"
set -euC
[ ! -L "$1" ] && [ "$(stat -c '%d:%i' -- "$1")" = "$3" ] || exit 1
[ -f "$1/$2" ] && [ ! -L "$1/$2" ] || exit 1
umask 0077
cat > "$1/$2.reason"
"#
    let _ = rf_command_deadline("sh", ["-c", script, "sh", marker, token, identity.trim()], cwd, reason + "\n", now_ms() + 250)
}

priv fn rf_guard_promotion_dirs(cwd: str, dirs: [str], token: str, deadline: i64) -> Result<str, str> needs { clock, exec } {
    if dirs.len() == 0 { return Ok("") }
    let script = r#"
set -e
umask 0077
while IFS= read -r -d '' p; do
    [ -d "./$p" ] && [ ! -L "./$p" ] || exit 1
    guard=./$p/$1
    mkdir -- "$guard"
    printf '%s\t%s\0' "$(stat -c '%d:%i' -- "$guard")" "$p"
done
"#
    return rf_command_deadline("bash", ["-c", script, "bash", token], cwd, rf_path_list(dirs), deadline)
}

priv fn rf_remove_promotion_guards(cwd: str, guards: str, token: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    if guards == "" { return Ok() }
    let script = r#"
set -e
while IFS= read -r -d '' entry; do
    guard=./${entry#*	}/$1
    [ ! -L "$guard" ] && [ "$(stat -c '%d:%i' -- "$guard")" = "${entry%%	*}" ] || exit 1
    rmdir -- "$guard"
done
"#
    let _ = rf_command_deadline("bash", ["-c", script, "bash", token], cwd, guards, deadline)?
    return Ok()
}

struct RefineryTargetPolicy {
    repo_dir: str
    worktree: str
    owner: str
    common: str
    branch: str
    base_sha: str
    base_tree: str
    commit: str
    tree: str
    paths: str
    source_modes: Map<str, str>
    target_modes: Map<str, str>
    checkout_modes: Map<str, str>
    guarded_dirs: [str]
    new_dirs: [str]
    layout_conflict: str
    added: str
    modified: str
    private_checkout: bool
    file_mode: str
    exec_mode: str
    dir_mode: str
}

priv fn rf_path_list(paths: [str]) -> str {
    let mut result = StrBuf::new(256)
    for path in paths {
        result.push(path)
        result.push_byte(0)
    }
    return result.to_str()
}

priv fn rf_mode_tree(cwd: str, tree: str, deadline: i64) -> Result<Map<str, str>, str> needs { clock, exec } {
    let raw = rf_promotion_git(cwd, ["ls-tree", "-r", "-t", "-z", tree], deadline)?
    if not rf_complete_nul_output(raw) { return Err("truncated tree inventory") }
    let mut modes: Map<str, str> = {}
    for entry in rf_split_nul(raw) {
        let sep = entry.find("\t")
        if sep < 6 { return Err("invalid tree inventory") }
        let path = entry[sep + 1..]
        let mode = entry[..6]
        if not rf_safe_rel_path(path) or not ["040000", "100644", "100755", "120000"].contains(mode) {
            return Err(f"unsupported checkout path or Git mode: {path}")
        }
        modes.set(path, mode)
    }
    return Ok(modes)
}

priv fn rf_mode_inventory_script() -> str {
    return r#"
set -eo pipefail
declare -A dirs=([.]=1)
{
    printf '.\0'
    while IFS= read -r -d '' p; do
        name=./$p
        parent=${name%"/"*}
        if [ "${dirs[$parent]:-}" != 1 ]; then continue; fi
        if [ ! -L "$name" ] && [ -d "$name" ]; then
            [ -x "$name" ] || { printf 'cannot traverse %s\n' "$p" >&2; exit 1; }
            dirs["$name"]=1
        elif [ ! -L "$name" ] && [ ! -e "$name" ]; then
            continue
        fi
        printf '%s\0' "$name"
    done
} | find -files0-from - -maxdepth 0 -printf '%y %m\t%p\0'
"#
}

priv fn rf_inspect_modes(cwd: str, paths: str, deadline: i64) -> Result<Map<str, str>, str> needs { clock, exec } {
    let raw = rf_command_deadline("bash", ["-c", rf_mode_inventory_script()], cwd, paths, deadline)?
    if not rf_complete_nul_output(raw) { return Err("truncated checkout mode inventory") }
    let mut modes: Map<str, str> = {}
    for entry in rf_split_nul(raw) {
        let sep = entry.find("\t")
        if sep < 3 { return Err("invalid checkout mode inventory") }
        let name = entry[sep + 1..]
        let path = if name == "." { "." } else { name[2..] }
        let mode = if entry.starts_with("l ") { "l" } else { entry[..sep] }
        modes.set(path, mode)
    }
    return Ok(modes)
}

priv fn rf_apply_modes_script() -> str {
    return r#"
set -e
safe_parents() {
    parent=${1%"/"*}
    while [ "$parent" != . ]; do
        [ -d "$parent" ] && [ ! -L "$parent" ] || return 1
        parent=${parent%"/"*}
    done
}
dirs=()
while IFS= read -r -d '' entry; do
    p=./${entry#*	}
    case "$entry" in
        'd '*) dirs+=("$entry") ;;
        'f '*)
            mode=${entry%%	*}
            safe_parents "$p" && [ -f "$p" ] && [ ! -L "$p" ] || exit 1
            chmod "00${mode#? }" -- "$p"
            ;;
        *) exit 1 ;;
    esac
done
for ((i=${#dirs[@]}-1; i>=0; i--)); do
    entry=${dirs[i]}
    p=./${entry#*	}
    mode=${entry%%	*}
    safe_parents "$p" && [ -d "$p" ] && [ ! -L "$p" ] || exit 1
    chmod "00${mode#? }" -- "$p"
done
"#
}

priv fn rf_apply_modes(cwd: str, planned: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    if planned == "" { return Ok() }
    let _ = rf_command_deadline("bash", ["-c", rf_apply_modes_script()], cwd, planned, deadline)?
    return Ok()
}

priv fn rf_file_policy(old_git: str, new_git: str, mode: str, plain: str, executable: str) -> str {
    if not mode.starts_with("f ") or (old_git != "100644" and old_git != "100755") {
        return if new_git == "100755" { executable } else { plain }
    }
    if old_git == new_git { return mode }
    let mut perm = mode[2..]
    while perm.len() < 3 { perm = "0" + perm }
    let digits = "01234567"
    let mut projected = "f "
    for i in 0..3 {
        let d = digits.find(perm[i..i + 1])
        let ordinary = d - d % 2
        let x = if new_git == "100755" and (i == 0 or ordinary >= 4) { 1 } else { 0 }
        let n = ordinary + x
        projected += digits[n..n + 1]
    }
    let mut suffix = projected[2..]
    while suffix.len() > 1 and suffix.starts_with("0") { suffix = suffix[1..] }
    return "f " + suffix
}

priv fn rf_git_mode_matches(git_mode: str, actual: str) -> bool {
    if git_mode == "040000" { return actual.starts_with("d ") }
    if git_mode == "120000" { return actual == "l" }
    return actual.starts_with("f ")
}

priv fn rf_policy_owner(repo: str, branch: str, base_sha: str, deadline: i64) -> Result<(str, str), str> needs { clock, exec } {
    let actual = rf_promotion_git(repo, ["rev-parse", "--verify", branch], deadline)?.trim()
    if actual != base_sha {
        return Err(f"base_moved: {branch} moved from {base_sha} to {actual}")
    }
    let owner = rf_find_worktree_owner(repo, branch, deadline)?
    let common = rf_promotion_git(repo, ["rev-parse", "--path-format=absolute", "--git-common-dir"], deadline)?.trim()
    if owner != "" {
        let ref = rf_promotion_git(owner, ["symbolic-ref", "HEAD"], deadline)?.trim()
        let owner_common = rf_promotion_git(owner, ["rev-parse", "--path-format=absolute", "--git-common-dir"], deadline)?.trim()
        if ref != branch or common != owner_common {
            return Err(f"base_owner_mismatch: {owner} does not own {branch}")
        }
    }
    return Ok((owner, common))
}

fn rf_prepare_verification(iw: IntegrationWorktree, commit: str, tree: str, deadline: i64) -> Result<RefineryTargetPolicy, str> needs { clock, exec } {
    let branch = f"refs/heads/{iw.base_branch}"
    let (owner, common) = rf_policy_owner(iw.repo_dir, branch, iw.base_sha, deadline)?
    let wp = iw.worktree_path
    let base_tree = rf_promotion_git(wp, ["rev-parse", f"{iw.base_sha}^{{tree}}"], deadline)?.trim()
    let old = rf_mode_tree(wp, base_tree, deadline)?
    let next = rf_mode_tree(wp, tree, deadline)?
    let mut all = old.keys()
    for p in next.keys() {
        if not old.contains(p) { all.push(p) }
    }
    all.sort()
    let paths = rf_path_list(all)
    let mut source: Map<str, str> = {}
    if owner != "" { source = rf_inspect_modes(owner, paths, deadline)? }
    let mask = rf_command_deadline("bash", ["-c", "u=$(umask); printf '%o %o %o' $((0666 & ~8#$u)) $((0777 & ~8#$u)) $((0777 & ~8#$u))"], wp, "", deadline)?.split(" ")
    let plain = "f " + mask[0]
    let executable = "f " + mask[1]
    let directory = "d " + mask[2]
    let added = rf_promotion_diff(wp, iw.base_sha, commit, "A", deadline)?
    let modified = rf_promotion_diff(wp, iw.base_sha, commit, "MTD", deadline)?
    let mut changed: Set<str> = Set::new()
    let mut deleted_dirs: Set<str> = Set::new()
    for p in rf_split_nul(modified) {
        changed.insert(p)
        if not next.contains(p) or next.get(p).unwrap_or("") == "040000" {
            for prefix in rf_path_prefixes(p) {
                if prefix != p { deleted_dirs.insert(prefix) }
            }
        }
    }
    let mut target: Map<str, str> = {}
    let mut checkout: Map<str, str> = {}
    let mut guards: [str] = []
    let mut new_dirs: [str] = []
    let mut conflict = ""
    let mut private_checkout = false
    for p in all {
        let before = old.get(p).unwrap_or("")
        let after = next.get(p).unwrap_or("")
        let mode = source.get(p).unwrap_or("")
        if owner != "" and before != "" and not rf_git_mode_matches(before, mode) {
            return Err(f"base_dirty: tracked path type differs from {branch}: {owner}/{p}")
        }
        if (mode.starts_with("f ") or mode.starts_with("d ")) and mode.len() > 5 {
            return Err(f"unsupported checkout permission bits: {owner}/{p}")
        }
        if owner != "" and ((after == "040000" and before != "" and before != after) or (after != "" and after != "040000" and mode.starts_with("d "))) {
            conflict = p
        }
        if deleted_dirs.contains(p) and mode.starts_with("d ") and (after == "" or after == "040000") {
            guards.push(p)
        }
        if after != "" { checkout.set(p, after) }
        if after == "040000" {
            if not mode.starts_with("d ") { new_dirs.push(p) }
            target.set(p, if mode.starts_with("d ") { mode } else { directory })
        } else if after == "120000" {
            target.set(p, "l")
        } else if after != "" {
            let policy = rf_file_policy(before, after, mode, plain, executable)
            let defaults = if after == "100755" { executable } else { plain }
            if changed.contains(p) and policy != defaults {
                private_checkout = true
            }
            target.set(p, policy)
        }
    }
    let checked = rf_inspect_modes(wp, paths, deadline)?
    let policy = RefineryTargetPolicy(repo_dir: iw.repo_dir, worktree: wp, owner: owner, common: common, branch: branch,
        base_sha: iw.base_sha, base_tree: base_tree, commit: commit, tree: tree, paths: paths, source_modes: source,
        target_modes: target, checkout_modes: checkout, guarded_dirs: guards, new_dirs: new_dirs, layout_conflict: conflict, added: added, modified: modified,
        private_checkout: private_checkout, file_mode: plain, exec_mode: executable, dir_mode: directory)
    rf_check_candidate_revision(wp, commit, tree, deadline)?
    if checked.get(".").unwrap_or("") != "d 700" { return Err("integration checkout root is not private") }
    let mut updates: [str] = []
    for p in all {
        let expected = target.get(p).unwrap_or("")
        let actual = checked.get(p).unwrap_or("")
        if expected == actual or expected == "" { continue }
        if (actual == "" or expected[..1] != actual[..1]) {
            return Err(f"integration checkout path type differs from the evaluated tree: {p}")
        }
        updates.push(f"{expected}\t{p}")
    }
    rf_apply_modes(wp, rf_path_list(updates), deadline)?
    rf_verify_target_modes(policy, wp, true, deadline)?
    return Ok(policy)
}

fn rf_align_verify_modes(iw: IntegrationWorktree, target_sha: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let tree = rf_promotion_git(iw.worktree_path, ["rev-parse", "HEAD^{tree}"], hard_deadline_ms)?.trim()
    let _ = rf_prepare_verification(iw, target_sha, tree, hard_deadline_ms)?
    return Ok()
}

priv fn rf_check_candidate_revision(wp: str, commit: str, tree: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    check_integration_worktree_clean_deadline(wp, deadline)?
    let got = rf_promotion_git(wp, ["rev-parse", "HEAD", "HEAD^{tree}"], deadline)?.lines()
    if got.len() != 2 or got[0] != commit or got[1] != tree {
        return Err(f"promote_revision_mismatch: expected HEAD {commit} tree {tree}")
    }
    return Ok()
}

priv fn rf_check_source_modes(policy: RefineryTargetPolicy, deadline: i64) -> Result<void, str> needs { clock, exec } {
    let (owner, common) = rf_policy_owner(policy.repo_dir, policy.branch, policy.base_sha, deadline)?
    if owner != policy.owner or common != policy.common {
        return Err(f"base_owner_mismatch: {policy.branch} changed owner during verification")
    }
    if owner != "" {
        if rf_worktree_dirty(owner, deadline)? {
            return Err(f"base_dirty: {policy.branch} has uncommitted changes in {owner}")
        }
        rf_check_base_path_collisions(owner, policy.base_sha, policy.commit, deadline)?
        rf_verify_source_modes(policy, deadline)?
    }
    return Ok()
}

priv fn rf_verify_source_modes(policy: RefineryTargetPolicy, deadline: i64) -> Result<void, str> needs { clock, exec } {
    let actual = rf_inspect_modes(policy.owner, policy.paths, deadline)?
    let mut paths = rf_split_nul(policy.paths)
    paths.push(".")
    for p in paths {
        if actual.get(p) != policy.source_modes.get(p) {
            return Err(f"base_policy_drift: type or permissions changed in {policy.owner}/{p}")
        }
    }
    return Ok()
}

priv fn rf_verify_target_modes(policy: RefineryTargetPolicy, cwd: str, evaluation: bool, deadline: i64) -> Result<void, str> needs { clock, exec } {
    let actual = rf_inspect_modes(cwd, policy.paths, deadline)?
    let expected_root = if evaluation { "d 700" } else { policy.source_modes.get(".").unwrap_or("") }
    if actual.get(".").unwrap_or("") != expected_root {
        return Err(f"checkout_policy_drift: root permissions changed in {cwd}")
    }
    for p in rf_split_nul(policy.paths) {
        let mode = actual.get(p).unwrap_or("")
        let expected = policy.target_modes.get(p).unwrap_or("")
        if mode == expected { continue }
        if not evaluation and expected == "" and mode.starts_with("d ") and policy.source_modes.get(p).unwrap_or("") == mode {
            continue
        }
        return Err(f"checkout_policy_drift: {cwd}/{p}: expected '{expected}', found '{mode}'")
    }
    return Ok()
}

fn rf_revalidate_verification(policy: RefineryTargetPolicy, deadline: i64) -> Result<void, str> needs { clock, exec } {
    rf_check_candidate_revision(policy.worktree, policy.commit, policy.tree, deadline)?
    rf_verify_target_modes(policy, policy.worktree, true, deadline)?
    return rf_check_source_modes(policy, deadline)
}

priv fn rf_git_checkout_mode(policy: RefineryTargetPolicy, path: str) -> str {
    let mode = policy.checkout_modes.get(path).unwrap_or("")
    if mode == "040000" { return if policy.private_checkout { "d 700" } else { policy.dir_mode } }
    if mode == "100755" { return if policy.private_checkout { "f 700" } else { policy.exec_mode } }
    if mode == "100644" { return if policy.private_checkout { "f 600" } else { policy.file_mode } }
    return if mode == "120000" { "l" } else { "" }
}

priv fn rf_install_promotion_gate(policy: RefineryTargetPolicy, gate: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    let cwd = policy.owner
    let hook_path = rf_promotion_git(cwd, ["rev-parse", "--path-format=absolute", "--git-path", "hooks/reference-transaction"], deadline)?
    let suffix = "/reference-transaction\n"
    if not hook_path.ends_with(suffix) { return Err("cannot resolve Git hooks directory") }
    let original = hook_path[..hook_path.len() - suffix.len()]
    let setup = r#"
set -euo pipefail
umask 0077
mkdir -- "$1" "$1/bin"
printf '%s\0' "$2" "$3" "$4" "$5" > "$1/config"
shopt -s nullglob
for hook in "$2"/*; do
    name=${hook##*/}
    if [[ "$name" != reference-transaction && -f "$hook" && -x "$hook" ]]; then
        ln -s -- reference-transaction "$1/bin/$name"
    fi
done
"#
    let _ = rf_command_deadline("bash", ["-c", setup, "bash", gate, original, policy.branch, policy.base_sha, policy.commit], cwd, "", deadline)?
    let mut rewritable: Set<str> = Set::new()
    for p in rf_split_nul(policy.added + policy.modified) { rewritable.insert(p) }
    for p in policy.new_dirs { rewritable.insert(p) }
    let mut fields = [".", policy.source_modes.get(".").unwrap_or(""), "", ""]
    for p in rf_split_nul(policy.paths) {
        let target = policy.target_modes.get(p).unwrap_or("")
        let source = policy.source_modes.get(p).unwrap_or("")
        let may_rewrite = rewritable.contains(p) and target != ""
        fields.push(p)
        fields.push(target)
        fields.push(if may_rewrite or (target == "" and source.starts_with("d ")) { source } else { "" })
        fields.push(if may_rewrite { rf_git_checkout_mode(policy, p) } else { "" })
    }
    let write = "set -e; umask 0077; set -C; cat > \"$1\""
    let _ = rf_command_deadline("sh", ["-c", write, "sh", f"{gate}/policy"], cwd, rf_path_list(fields), deadline)?
    let _ = rf_command_deadline("sh", ["-c", write, "sh", f"{gate}/paths"], cwd, policy.paths, deadline)?
    let write_hook = write + "; chmod u+x -- \"$1\""
    let _ = rf_command_deadline("sh", ["-c", write_hook, "sh", f"{gate}/bin/reference-transaction"], cwd, rf_promotion_gate_script(), deadline)?
    return Ok()
}

priv fn rf_promotion_gate_script() -> str {
    return "#!/bin/bash\ninspect() (\n" + rf_mode_inventory_script() + "\n)\napply() (\n" + rf_apply_modes_script() + r#"
)
set -euo pipefail
gate=${0%/*}
gate=${gate%/*}
name=${0##*/}
{
    IFS= read -r -d '' original_dir
    IFS= read -r -d '' branch
    IFS= read -r -d '' base
    IFS= read -r -d '' candidate
} < "$gate/config"
original=$original_dir/$name
unset "GIT_CONFIG_KEY_$MAGE_HOOK_CONFIG_INDEX" "GIT_CONFIG_VALUE_$MAGE_HOOK_CONFIG_INDEX"
if [[ $MAGE_HOOK_CONFIG_COUNT == unset ]]; then
    unset GIT_CONFIG_COUNT
else
    export GIT_CONFIG_COUNT=$MAGE_HOOK_CONFIG_COUNT
fi
unset MAGE_HOOK_CONFIG_INDEX MAGE_HOOK_CONFIG_COUNT
run_original() {
    if [[ -f "$original" && -x "$original" ]]; then "$original" "$@"; fi
}
if [[ $name != reference-transaction || $1 != prepared ]]; then
    run_original "$@"
    exit
fi

transaction=$gate/transaction
cat > "$transaction"
advances=false
while read -r old new ref; do
    if [[ $ref == "$branch" ]]; then
        [[ $old == "$base" && $new == "$candidate" ]] || exit 1
        advances=true
    fi
done < "$transaction"
if ! $advances; then
    run_original "$@" < "$transaction"
    exit
fi

check_modes() {
    local phase=$1 entry path expected source derived actual
    local -A observed=()
    inspect < "$gate/paths" > "$gate/observed" || return 1
    while IFS= read -r -d '' entry; do
        path=${entry#*$'\t'}
        actual=${entry%%$'\t'*}
        if [[ $actual == 'l '* ]]; then actual=l; fi
        if [[ $path != . ]]; then path=${path#./}; fi
        observed["$path"]=$actual
    done < "$gate/observed"
    while IFS= read -r -d '' path && IFS= read -r -d '' expected &&
          IFS= read -r -d '' source && IFS= read -r -d '' derived; do
        actual=${observed[$path]:-}
        if [[ $actual == "$expected" || ( -z $expected && $source == 'd '* && $actual == "$source" ) ]]; then
            continue
        fi
        if [[ $phase == prepare && -n $actual && ${actual:0:1} == "${expected:0:1}" &&
              ( $actual == "$source" || $actual == "$derived" ) ]]; then
            printf '%s\t%s\0' "$expected" "$path"
            continue
        fi
        printf 'checkout_policy_drift: %s/%s: expected %s, found %s\n' "$PWD" "$path" "$expected" "$actual" >&2
        return 1
    done < "$gate/policy"
    return 0
}

check_modes prepare > "$gate/mode-updates"
apply < "$gate/mode-updates"
: > "$gate/normalized"
run_original "$@" < "$transaction"
check_modes verify
"#
}

priv fn rf_run_promotion(cwd: str, args: [str], use_private_umask: bool, gate: str, hard_deadline_ms: i64) -> Result<(bool, i64, str, str), str> needs { clock, exec } {
    let mut budget = 30000
    if hard_deadline_ms > 0 {
        budget = min(budget, hard_deadline_ms - now_ms())
        if budget <= 0 {
            return Ok((true, -1, "", ""))
        }
    }
    let term_at = max(1, budget - min(1200, max(150, budget / 3)))
    let mut wrapped = ["-k", "0.1s", f"{term_at}e-3s", "git"]
    for arg in args {
        wrapped.push(arg)
    }
    let mut script = if use_private_umask { "umask 0077\n" } else { "" }
    if gate != "" {
        script += r#"
gate=$1
shift
export MAGE_HOOK_CONFIG_COUNT=${GIT_CONFIG_COUNT-unset}
index=${GIT_CONFIG_COUNT:-0}
case $index in *[!0-9]*|'') exit 1 ;; esac
export MAGE_HOOK_CONFIG_INDEX=$index
export "GIT_CONFIG_KEY_$index=core.hooksPath" "GIT_CONFIG_VALUE_$index=$gate"
export GIT_CONFIG_COUNT=$((index + 1))
[ "$(git config --get core.hooksPath)" = "$gate" ] || exit 1
"#
    }
    let mut sh_args = ["-ec", script + "exec \"$@\"", "sh"]
    if gate != "" { sh_args.push(f"{gate}/bin") }
    sh_args.push("timeout")
    for w in wrapped { sh_args.push(w) }
    let run_res = exec_run_ex("sh", sh_args, cwd, {}, "", budget)
    match run_res {
        Ok(t) {
            let (rc, out, err) = t
            return Ok((rc == 124 or rc == 137, rc, out, err))
        }
        Err(e) {
            if e == "timeout" {
                return Ok((true, -1, "", ""))
            }
            return Err(e)
        }
    }
}
priv fn rf_promotion_lock_retry(cwd: str, locks: [str], packed_lock: str, hard_deadline_ms: i64) -> Result<str, str> needs { clock, exec } {
    let mut attempt = 0
    while attempt < 4 {
        let existing = rf_promotion_lock(cwd, locks, hard_deadline_ms)?
        if existing == "" { return Ok("") }
        attempt += 1
        if existing != packed_lock or attempt == 4 or (hard_deadline_ms > 0 and hard_deadline_ms - now_ms() <= 40) {
            return Ok(existing)
        }
        sleep_ms(40)
    }
    return Ok("")
}

struct RefineryPromotionIssue {
    detail: str
    state: str
    checkout_verified: bool
    timed_out: bool
    marker_clear_failed: bool
}

fn rf_promote_verified(policy: RefineryTargetPolicy, hard_deadline_ms: i64) -> Result<Option<RefineryPromotionIssue>, str> needs { clock, exec, rand } {
    rf_revalidate_verification(policy, hard_deadline_ms)?
    let cwd = if policy.owner != "" { policy.owner } else { policy.repo_dir }
    let checked_out = policy.owner != ""
    let branch_ref = policy.branch
    let cur_sha = policy.base_sha
    let merged_sha = policy.commit
    let git_dir = rf_promotion_git(cwd, ["rev-parse", "--absolute-git-dir"], hard_deadline_ms)?.trim()
    let common = policy.common
    let packed_lock = f"{common}/packed-refs.lock"
    let mut locks: [str] = [f"{common}/{branch_ref}.lock"]
    if checked_out {
        locks.push(f"{git_dir}/HEAD.lock")
        locks.push(f"{git_dir}/index.lock")
        if git_dir != common { locks.push(f"{git_dir}/{branch_ref}.lock") }
    }
    let marker = f"{common}/mage-promotion-uncertain"
    if rf_promotion_lock(cwd, [marker], hard_deadline_ms)? != "" {
        return Err(f"promotion_uncertain: previous promotion requires inspection: {marker}")
    }
    locks.push(packed_lock)
    let existing = rf_promotion_lock_retry(cwd, locks, packed_lock, hard_deadline_ms)?
    if existing != "" { return Err(f"promotion_blocked_lock_exists: {existing}") }
    if policy.layout_conflict != "" {
        return Err(f"unsupported checkout directory replacement: {cwd}/{policy.layout_conflict}")
    }
    rf_scope_check(policy.worktree, cur_sha, [], true, hard_deadline_ms)?
    let (ancestor, _, ancestry_error) = rf_git_deadline(cwd, ["merge-base", "--is-ancestor", cur_sha, merged_sha], 10000, hard_deadline_ms)?
    if ancestor != 0 { return Err(f"promotion is not a fast-forward: {ancestry_error.trim()}") }
    let token = f".mage-promotion-{rand_u64()}"
    let identity = match rf_reserve_promotion(cwd, marker, token, policy, hard_deadline_ms) {
        Ok(result) => result
        Err(e) => return Err(f"promotion_uncertain: cannot reserve {marker}: {e}")
    }
    match rf_check_promotion_boundary(policy, cwd, locks, packed_lock, hard_deadline_ms) {
        Ok(_) {}
        Err(e) {
            rf_clear_promotion_marker(cwd, marker, token, identity, hard_deadline_ms)?
            return Err(e)
        }
    }
    let gate = if checked_out { f"{marker}/hooks" } else { "" }
    if checked_out {
        match rf_install_promotion_gate(policy, gate, hard_deadline_ms) {
            Ok(_) {}
            Err(e) {
                rf_clear_promotion_marker(cwd, marker, token, identity, hard_deadline_ms)?
                return Err(f"cannot install promotion gate: {e}")
            }
        }
    }
    let guards = match rf_guard_promotion_dirs(cwd, policy.guarded_dirs, token, hard_deadline_ms) {
        Ok(out) => out
        Err(e) {
            let detail = f"promotion_uncertain: cannot protect existing directories: {e}; marker retained: {marker}"
            rf_record_promotion_problem(cwd, marker, token, identity, detail)
            return Err(detail)
        }
    }
    let args = if checked_out { ["merge", "--ff-only", "--no-overwrite-ignore", merged_sha] } else { ["update-ref", branch_ref, merged_sha, cur_sha] }
    let (timed_out, rc, out, err) = match rf_run_promotion(cwd, args, policy.private_checkout, gate, hard_deadline_ms) {
        Ok(t) => t
        Err(e) {
            let detail = f"promotion_uncertain: {e}; marker retained: {marker}"
            rf_record_promotion_problem(cwd, marker, token, identity, detail)
            return Err(detail)
        }
    }
    if timed_out or rc != 0 {
        let blocked = not timed_out and (err.contains(".lock") or err.contains("File exists") or err.contains("Unable to create"))
        if blocked {
            let branch_ok = rf_promotion_verify_deadline(cwd, branch_ref, cur_sha, checked_out, [], hard_deadline_ms)
            let modes_ok = not checked_out or rf_verify_source_modes(policy, hard_deadline_ms).is_ok()
            if branch_ok.is_ok() and modes_ok {
                rf_remove_promotion_guards(cwd, guards, token, hard_deadline_ms)?
                rf_clear_promotion_marker(cwd, marker, token, identity, hard_deadline_ms)?
                return Err(f"promotion_blocked_lock_exists: {rf_clip(err.trim(), 200)}")
            }
        }
        let (state, recovery_error) = rf_recover_promotion(cwd, policy, locks, gate, hard_deadline_ms)
        let timing = if state == "advanced" { "hard_timeout after promotion (base branch already advanced)" } else if state == "unchanged" { "hard_timeout before promotion" } else { "hard_timeout during promotion (base branch state unverified)" }
        let failure = if timed_out { timing } else { f"base_ff_failed: {err.trim()} {out.trim()}" }
        let advanced = if state == "advanced" { "true" } else if state == "unchanged" { "false" } else { "unknown" }
        let status = f"[ref_advanced={advanced} checkout_verified={recovery_error == ""}]"
        if recovery_error != "" {
            let detail = if state == "advanced" {
                f"{failure}; promotion_uncertain: {recovery_error}; marker retained: {marker} {status}"
            } else {
                f"promotion_uncertain: {recovery_error}; {failure}; marker retained: {marker} {status}"
            }
            rf_record_promotion_problem(cwd, marker, token, identity, detail)
            return Ok(Some(RefineryPromotionIssue(detail: detail, state: state, checkout_verified: false, timed_out: timed_out, marker_clear_failed: false)))
        }
        match rf_finish_promotion(cwd, marker, token, identity, guards, hard_deadline_ms) {
            Ok(_) {}
            Err(e) {
                let detail = f"{failure}; {e}; marker not verified cleared {status}"
                return Ok(Some(RefineryPromotionIssue(detail: detail, state: state, checkout_verified: true, timed_out: timed_out, marker_clear_failed: true)))
            }
        }
        let detail = if state == "advanced" { f"{failure}; uncertain marker cleared {status}" } else { f"{failure} {status}" }
        return Ok(Some(RefineryPromotionIssue(detail: detail, state: state, checkout_verified: true, timed_out: timed_out, marker_clear_failed: false)))
    }
    let verification = rf_verify_published_checkout(cwd, policy, checked_out, locks, hard_deadline_ms)
    match verification {
        Ok(_) {
            match rf_finish_promotion(cwd, marker, token, identity, guards, hard_deadline_ms) {
                Ok(_) { return Ok(None) }
                Err(e) {
                    let expired = rf_check_deadline(hard_deadline_ms).is_err()
                    let prefix = if expired { "hard_timeout after promotion (base branch already advanced); " } else { "" }
                    let detail = f"{prefix}{e} [ref_advanced=true checkout_verified=true]"
                    return Ok(Some(RefineryPromotionIssue(detail: detail, state: "advanced", checkout_verified: true, timed_out: expired, marker_clear_failed: true)))
                }
            }
        }
        Err(e) {
            let expired = e.starts_with("hard_timeout") or rf_check_deadline(hard_deadline_ms).is_err()
            let prefix = if expired { "hard_timeout after promotion (Git reported success; post-promotion verification timed out); " } else { "" }
            let detail = f"{prefix}promotion_uncertain: base_verify_failed: {e}; marker retained: {marker} [ref_advanced=true checkout_verified=false]"
            rf_record_promotion_problem(cwd, marker, token, identity, detail)
            return Ok(Some(RefineryPromotionIssue(detail: detail, state: "advanced", checkout_verified: false, timed_out: expired, marker_clear_failed: false)))
        }
    }
}

priv fn rf_check_promotion_boundary(policy: RefineryTargetPolicy, cwd: str, locks: [str], packed_lock: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    let lock = rf_promotion_lock_retry(cwd, locks, packed_lock, deadline)?
    if lock != "" { return Err(f"promotion_blocked_lock_exists: {lock}") }
    return rf_revalidate_verification(policy, deadline)
}

priv fn rf_finish_promotion(cwd: str, marker: str, token: str, identity: str, guards: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    rf_remove_promotion_guards(cwd, guards, token, deadline)?
    return rf_clear_promotion_marker(cwd, marker, token, identity, deadline)
}

priv fn rf_verify_published_checkout(cwd: str, policy: RefineryTargetPolicy, checked_out: bool, locks: [str], deadline: i64) -> Result<void, str> needs { clock, exec } {
    rf_promotion_verify_deadline(cwd, policy.branch, policy.commit, checked_out, locks, deadline)?
    if checked_out { rf_verify_target_modes(policy, policy.owner, false, deadline)? }
    return Ok()
}

fn promote_integration_commit(
    iw: IntegrationWorktree,
    evaluated_sha: str,
    evaluated_tree: str
) -> Result<void, str> needs { clock, exec, rand } {
    return promote_integration_commit_deadline(iw, evaluated_sha, evaluated_tree, 0)
}

fn promote_integration_commit_deadline(
    iw: IntegrationWorktree,
    evaluated_sha: str,
    evaluated_tree: str,
    hard_deadline_ms: i64
) -> Result<void, str> needs { clock, exec, rand } {
    match promote_integration_commit_with_status(iw, evaluated_sha, evaluated_tree, hard_deadline_ms)? {
        None => return Ok()
        Some(issue) => return Err(issue.detail)
    }
}

fn promote_integration_commit_with_status(
    iw: IntegrationWorktree,
    evaluated_sha: str,
    evaluated_tree: str,
    hard_deadline_ms: i64
) -> Result<Option<RefineryPromotionIssue>, str> needs { clock, exec, rand } {
    let want_sha = evaluated_sha.trim()
    let want_tree = evaluated_tree.trim()
    if want_sha == "" or want_tree == "" {
        return Err("promote_invalid_rev: evaluated sha or tree is empty")
    }
    rf_check_candidate_revision(iw.worktree_path, want_sha, want_tree, hard_deadline_ms)?
    let policy = rf_prepare_verification(iw, want_sha, want_tree, hard_deadline_ms)?
    return rf_promote_verified(policy, hard_deadline_ms)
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
    match rf_add_worktree(repo_dir, worktree_path, temp_branch, base_sha, hard_deadline_ms) {
        Ok(_) => return Ok(iw)
        Err(e) => return Err(rf_append_cleanup_note(e.detail, Ok(rf_setup_note(e, true))))
    }
}

priv fn rf_command_deadline(cmd: str, args: [str], cwd: str, input: str, deadline: i64) -> Result<str, str> needs { clock, exec } {
    let budget = if deadline > 0 { min(30000, deadline - now_ms()) } else { 30000 }
    if budget <= 0 {
        return Err("hard_timeout")
    }
    let env_map: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex(cmd, args, cwd, env_map, input, budget)?
    if rc != 0 or err.trim() != "" {
        return Err(f"{cmd}(rc={rc}): {rf_clip(err.trim(), 300)}")
    }
    return Ok(out)
}

fn rf_restore_file_writes(cwd: str, path: str) -> Result<void, str> needs { exec } {
    let vars: Map<str, str> = {}
    let script = "if [ -d \"$1\" ] && [ ! -L \"$1\" ]; then chmod u+rx -- \"$1\" || exit 1; fi; if [ -e \"$1\" ]; then find \"$1\" -type d -exec chmod u+w -- {} + && find \"$1\" -type f -exec chmod u+w -- {} +; fi"
    match exec_run_ex("sh", ["-c", script, "sh", path], cwd, vars, "", 1000) {
        Ok(result) {
            let (rc, _, err) = result
            if rc == 0 { return Ok() }
            return Err(f"restoring writable files failed: {rf_clip(err.trim(), 300)}")
        }
        Err(e) { return Err(f"restoring writable files failed: {e}") }
    }
}

fn rf_open_paths_script() -> str {
    return r#"
set -o pipefail
export LC_ALL=C
[ -d /proc/$$/fd ] && [ -L /proc/$$/cwd ] || exit 2
IFS= read -r -d '' root < <(realpath -ez -- "$1") || exit 2
skip=$2
uid=$(id -u) || exit 2
{
    find /proc -mindepth 1 -maxdepth 3 -ignore_readdir_race -regextype posix-extended \( \
        -regex '/proc/[0-9]+' -uid "$uid" -o \
        -regex '/proc/[0-9]+/fd' -o \
        -regex '/proc/[0-9]+/(cwd|fd/[0-9]+)' -type l -printf '%p\t%l\0' -o -prune \) 2>/dev/null
    [ "$?" -le 1 ]
} | {
    case $root in
        *$'\n'*) cat;;
        *) grep -z -F -e "$root" -e "/proc/$$/cwd" || [ "$?" -eq 1 ];;
    esac
} | {
    holder=; seen=
    while IFS= read -r -d '' rec; do
        link=${rec%%$'\t'*}
        target=${rec#*$'\t'}
        case $link in
            "/proc/$$/cwd") seen=yes; continue;;
            "/proc/$$/"*|"/proc/$PPID/"*|"/proc/$skip/"*) continue;;
        esac
        case $target in "$root"|"$root (deleted)"|"$root/"*) holder=$root;; esac
    done
    [ "$seen" = yes ] || exit 2
    printf '%s' "$holder"
}
"#
}

priv fn rf_check_open_paths(path: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    let holder = rf_command_deadline("bash", ["-c", rf_open_paths_script(), "bash", path, ""], "/", "", deadline)?
    if holder != "" {
        return Err(f"open_fd_or_cwd: {holder} holds {path}")
    }
    return Ok()
}

fn rf_cleanup_vault_path(path: str) -> str needs { rand } {
    let mut end = path.len()
    while end > 0 and path.byte_at(end - 1) != 47 { end -= 1 }
    return f"{path[..end]}.mage_rm_{rand_u64()}"
}

fn rf_stage_cleanup_vault_script() -> str {
    return r#"
q=$1; vault=$2; item=$3
fail() { printf '%s' "$1"; exit 1; }
mkdir -m 0300 -- "$vault" || fail quarantine_vault_create_failed
mode=$(stat -c %a -- "$q") || fail quarantine_remove_mode_failed
chmod a-x,u+w -- "$q" || fail quarantine_remove_mode_failed
if ! mv --no-copy --update=none-fail -T -- "$q" "$item"; then
    chmod "$mode" -- "$q"
    fail quarantine_remove_rename_failed
fi
chmod "$mode" -- "$item" || fail quarantine_remove_mode_failed
chmod 0300 -- "$vault" || fail quarantine_vault_seal_failed
"#
}

fn rf_remove_in_vault_script() -> str {
    return r#"
exec bash -s -- "$@" <<'__MAGE_VAULT_RM__'
vault=$1; item=$2; scan=$3; action=${4:-remove}
verify_owner=${5:-}; original=${6:-}; branch=${7:-}; admin=${8:-}; token=${9:-}
export LC_ALL=C
shopt -s nullglob dotglob
fail() { printf '%s' "$1"; exit 1; }
present() { [[ -e $1 || -L $1 ]]; }
check_owner() {
    [[ -z $verify_owner ]] || sh -c "$verify_owner" sh "$1" "$original" "$branch" "$admin" "$token" >/dev/null
}
restore_directory() {
    local src=$1 dest=$2 path target
    local -a files=() dirs=() create=()
    [[ -d $src && ! -L $src && -d $dest && ! -L $dest ]] || return 1
    for path in "$src"/*; do
        if [[ -d $path && ! -L $path ]]; then
            dirs+=("$path")
            target=$dest/${path##*/}
            if ! present "$target"; then create+=("$target"); fi
            if (( ${#create[@]} == 256 )); then
                mkdir -p -- "${create[@]}" || return 1
                create=()
            fi
        else
            files+=("$path")
            if (( ${#files[@]} == 256 )); then
                mv --no-copy -n -t "$dest" -- "${files[@]}" || return 1
                files=()
            fi
        fi
    done
    if (( ${#files[@]} )); then mv --no-copy -n -t "$dest" -- "${files[@]}" || return 1; fi
    if (( ${#create[@]} )); then mkdir -p -- "${create[@]}" || return 1; fi
    for path in "${dirs[@]}"; do
        target=$dest/${path##*/}
        if [[ -d $target && ! -L $target ]]; then restore_directory "$path" "$target" || return 1; fi
    done
}
rollback_trash() {
    local trash=$1
    mkdir -p -- "$item" || return 1
    [[ -d $item && ! -L $item ]] || return 1
    find "$item" -type d ! -perm -u+w -exec chmod u+w -- {} + || return 1
    restore_directory "$trash" "$item" || return 1
    find "$trash" -depth -type d -empty -delete
}
purge_trash() {
    chmod -R u+w -- "$1" && rm -rf -- "$1"
}
modes=$vault/.mage-admin-modes
thaw_admin() {
    local dir_mode head_mode
    if ! present "$modes"; then return 0; fi
    [[ -n $admin && -d $admin && ! -L $admin && -f $admin/HEAD && ! -L $admin/HEAD ]] || return 1
    read -r dir_mode head_mode < "$modes" || return 1
    [[ $dir_mode =~ ^[0-7]{1,4}$ && $head_mode =~ ^[0-7]{1,4}$ ]] || return 1
    chmod "=$head_mode" -- "$admin/HEAD" &&
        chmod "=$dir_mode" -- "$admin" &&
        rm -f -- "$modes"
}
if [[ $action == recover ]]; then
    [[ -d $vault && ! -L $vault ]] || exit 0
    chmod 0700 -- "$vault" || fail quarantine_vault_unseal_failed
    dest=${5:-}
    backup=$vault.recovery
    for trash in "$vault"/.mage-trash.*; do
        [[ -d $trash && ! -L $trash ]] || fail "quarantine_trash_invalid: $trash"
        if [[ -d $vault/.mage-committed ]]; then
            purge_trash "$trash" || fail "quarantine_trash_purge_failed: $trash"
        else
            rollback_trash "$trash" || fail "quarantine_rollback_incomplete: saved entries at $trash"
            if present "$trash"; then
                [[ -n $dest ]] || fail "quarantine_rollback_conflict: saved entries at $trash"
                mv --no-copy --update=none-fail -T -- "$trash" "$backup" || fail "quarantine_backup_move_failed: $trash"
            fi
        fi
    done
    if [[ -n $dest ]]; then
        if present "$item"; then
            [[ -d $item && ! -L $item ]] || fail quarantine_restore_mode_failed
            [[ -w $item ]] || chmod u+w -- "$item" || fail quarantine_restore_mode_failed
            mv --no-copy --update=none-fail -T -- "$item" "$dest" || fail quarantine_restore_move_failed
            chmod u+rx -- "$dest" &&
                find "$dest" -type d ! -perm -u+w -exec chmod u+w -- {} + &&
                find "$dest" -type f ! -perm -u+w -exec chmod u+w -- {} + || fail quarantine_restore_mode_failed
        fi
    fi
    thaw_admin || fail worktree_admin_thaw_failed
    rm -f -- "$modes.pending" || fail worktree_admin_modes_cleanup_failed
    if [[ -d $vault/.mage-committed ]]; then rmdir -- "$vault/.mage-committed" || exit 1; fi
    if [[ -n $dest ]]; then rmdir -- "$vault" || fail quarantine_vault_remove_failed; fi
    exit 0
fi
holder=$(bash -c "$scan" bash "$vault" "$$") || fail open_fd_check_failed
[[ -z $holder ]] || fail open_fd_or_cwd
mapfile -d '' -t manifest < <(find "$item" -xdev -depth -printf '%y\t%D:%i\t%p\0' && printf '\0') || fail quarantine_manifest_failed
count=${#manifest[@]}
(( count > 1 )) && [[ -z ${manifest[count-1]} ]] || fail quarantine_manifest_failed
root=${manifest[count-2]}
[[ $root == d$'\t'*$'\t'"$item" ]] || fail quarantine_manifest_failed
root_dev=${root#*$'\t'}; root_dev=${root_dev%%:*}
paths=(); ids=(); dirs=(); entries=()
for ((i=0; i<count-1; ++i)); do
    rec=${manifest[i]}
    kind=${rec%%$'\t'*}; rec=${rec#*$'\t'}
    id=${rec%%$'\t'*}; path=${rec#*$'\t'}
    [[ ${id%%:*} == "$root_dev" ]] || fail quarantine_manifest_device_changed
    printf -v hex_dev '%x' "$root_dev"
    paths[i]=$path; ids[i]=$hex_dev:${id#*:}
    if [[ $kind == d ]]; then dirs+=("$i"); else entries+=("$i"); fi
done
check_stat_batch() {
    local -n _paths=$1 _want=$2
    local total=${#_paths[@]} off=0 end got k
    local -a chunk actual
    while (( off < total )); do
        end=$(( off + 256 ))
        (( end > total )) && end=$total
        chunk=("${_paths[@]:off:end-off}")
        mapfile -t actual < <(stat -c '%D:%i' -- "${chunk[@]}" 2>/dev/null) || return 1
        (( ${#actual[@]} == ${#chunk[@]} )) || return 1
        for ((k=0; k<${#chunk[@]}; ++k)); do
            got=${actual[k]}
            [[ $got == "${_want[off+k]}" ]] || return 1
        done
        off=$end
    done
}
trash=$(mktemp -d "${vault}/.mage-trash.XXXXXXXX") || fail quarantine_trash_create_failed
abort() {
    local reason=$1
    if rollback_trash "$trash"; then
        thaw_admin || reason="$reason; worktree_admin_thaw_failed"
    else
        reason="$reason; quarantine_rollback_incomplete: saved entries at $trash"
    fi
    fail "$reason"
}
dir_paths=(); dir_ids=(); trash_dirs=()
for i in "${dirs[@]}"; do
    dir=${paths[i]}
    [[ -d $dir && ! -L $dir ]] || abort quarantine_directory_inode_mismatch
    dir_paths+=("$dir"); dir_ids+=("${ids[i]}")
    if [[ $dir != "$item" ]]; then
        trash_dirs+=("$trash/${dir#"$item/"}")
    fi
done
if (( ${#trash_dirs[@]} > 0 )); then
    mkdir -p -- "${trash_dirs[@]}" || abort quarantine_trash_mkdir_failed
fi
check_stat_batch dir_paths dir_ids || abort quarantine_directory_inode_mismatch
check_owner "$item" || abort worktree_ownership_changed
chmod u+w -- "${dir_paths[@]}" || abort quarantine_remove_chmod_failed
entry_paths=(); entry_ids=(); entry_targets=()
for i in "${entries[@]}"; do
    path=${paths[i]}; rel=${path#"$item/"}; target=$trash/$rel
    [[ ! -d $path || -L $path ]] || abort quarantine_entry_became_directory
    entry_paths+=("$path"); entry_ids+=("${ids[i]}"); entry_targets+=("$target")
done
if (( ${#entry_paths[@]} > 0 )); then
    check_stat_batch entry_paths entry_ids || abort quarantine_entry_inode_mismatch
    batch_dir=; batch_src=()
    for ((k=0; k<${#entry_paths[@]}; ++k)); do
        path=${entry_paths[k]}; target=${entry_targets[k]}; tdir=${target%/*}
        if [[ $tdir != "$batch_dir" && ${#batch_src[@]} -gt 0 ]]; then
            mv --no-copy --update=none-fail -t "$batch_dir" -- "${batch_src[@]}" || abort quarantine_entry_move_failed
            batch_src=()
        fi
        batch_dir=$tdir
        batch_src+=("$path")
        if (( ${#batch_src[@]} >= 256 )); then
            mv --no-copy --update=none-fail -t "$batch_dir" -- "${batch_src[@]}" || abort quarantine_entry_move_failed
            batch_src=()
        fi
    done
    if (( ${#batch_src[@]} > 0 )); then
        mv --no-copy --update=none-fail -t "$batch_dir" -- "${batch_src[@]}" || abort quarantine_entry_move_failed
    fi
    check_stat_batch entry_targets entry_ids || abort quarantine_entry_inode_mismatch_after_move
fi
check_stat_batch dir_paths dir_ids || abort quarantine_directory_inode_mismatch
problem=$(rmdir -- "${dir_paths[@]}" 2>&1) || abort "quarantine_rmdir_failed: $problem"
if [[ -n $verify_owner && -n $admin ]]; then
    [[ -f $admin/HEAD && ! -L $admin/HEAD ]] || abort worktree_ownership_changed
    dir_mode=$(stat -c %a -- "$admin") || abort worktree_admin_mode_read_failed
    head_mode=$(stat -c %a -- "$admin/HEAD") || abort worktree_admin_mode_read_failed
    printf '%s %s\n' "$dir_mode" "$head_mode" > "$modes.pending" &&
        mv --no-copy -T -- "$modes.pending" "$modes" || abort worktree_admin_mode_save_failed
    chmod a-w -- "$admin" "$admin/HEAD" || abort worktree_admin_freeze_failed
    ! present "$admin/HEAD.lock" || abort worktree_ownership_changed
fi
check_owner "$trash" || abort worktree_ownership_changed
mkdir -- "$vault/.mage-committed" || abort quarantine_commit_failed
purge_trash "$trash" || fail quarantine_trash_purge_failed
thaw_admin || fail worktree_admin_thaw_failed
rmdir -- "$vault/.mage-committed" "$vault" || fail quarantine_vault_remove_failed
__MAGE_VAULT_RM__
"#
}

fn rf_cleanup_recovery_notes(vault: str, item: str) -> str needs { fs } {
    let mut note = ""
    let backup = f"{vault}.recovery"
    if rf_path_present(backup) { note = f" [preserved recovery_directory={backup}] (conflicting old copies)" }
    if rf_path_present(vault) {
        note += f" [preserved recovery_directory={vault}]"
        for name in fs_list_dir(vault).unwrap_or([]) {
            if name.starts_with(".mage-trash.") { note += f" [preserved recovery_directory={vault}/{name}]" }
        }
    }
    if rf_path_present(item) { note += f" [preserved recovery_directory={item}]" }
    return note.trim()
}

fn rf_recover_cleanup_vault(cwd: str, vault: str, item: str, dest: str, admin: str) -> Result<void, str> needs { exec } {
    let env_map: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex("sh", ["-c", rf_remove_in_vault_script(), "sh", vault, item, "", "recover", dest, "", "", admin], cwd, env_map, "", 5000)?
    if rc != 0 { return Err(f"restoring cleanup vault {vault} failed: {rf_clip((out + err).trim(), 300)}") }
    return Ok()
}

fn rf_cleanup_vault_step(cwd: str, script: str, params: [str], deadline: i64) -> Result<void, str> needs { clock, exec } {
    let mut args = ["-c", script, "bash"]
    for param in params { args.push(param) }
    let (rc, out, err) = rf_exec_deadline("bash", args, cwd, 10000, deadline, false)?
    if rc != 0 { return Err(if out != "" { out } else { f"cleanup vault failed (rc={rc}): {rf_clip(err.trim(), 300)}" }) }
    return Ok()
}

priv fn rf_path_present(path: str) -> bool needs { fs } {
    return fs_exists(path).unwrap_or(false)
}

priv fn rf_file_identity(cwd: str, git_cwd: str, path: str, deadline: i64) -> Result<str, str> needs { clock, exec } {
    if not rf_safe_rel_path(path) {
        return Err(f"unsafe_path: {path}")
    }
    return rf_command_deadline("sh", ["-c", "p=./$1; parents() { [ \"$1\" = . ] && return 0; parents \"${1%/*}\" || return $?; [ ! -L \"$1\" ] || return 1; [ -d \"$1\" ] || { [ ! -e \"$1\" ] && return 2; return 1; }; }; parents \"${p%/*}\"; case $? in 0) ;; 2) exit 0;; *) exit 1;; esac; if [ -L \"$p\" ]; then printf '120000 '; readlink -n -- \"$p\" | git -C \"$2\" hash-object --stdin; elif [ -f \"$p\" ]; then executable=$(find \"$p\" -prune -perm -100 -print) || exit 1; if [ -n \"$executable\" ]; then printf '100755 '; else printf '100644 '; fi; git -C \"$2\" hash-object --no-filters -- \"$3/$1\"; elif [ -e \"$p\" ]; then exit 1; fi", "sh", path, git_cwd, cwd], cwd, "", deadline)
}

priv fn rf_tree_blobs(raw: str) -> Result<Map<str, str>, str> {
    let mut blobs: Map<str, str> = {}
    if raw != "" and raw.byte_at(raw.len() - 1) != 0 {
        return Err("invalid_tree_inventory")
    }
    for record in rf_split_nul(raw) {
        let mut tab = 0
        while tab < record.len() and record.byte_at(tab) != 9 {
            tab += 1
        }
        if tab == record.len() {
            return Err("invalid_tree_inventory")
        }
        let path = record[tab + 1..]
        let fields = record[..tab].split(" ")
        if fields.len() != 3 or fields[1] != "blob" or not rf_safe_rel_path(path) or blobs.contains(path) {
            return Err("unsupported_tree_entry")
        }
        let mode = fields[0]
        if mode != "100644" and mode != "100755" and mode != "120000" {
            return Err("unsupported_tree_mode")
        }
        blobs.set(path, f"{mode} {fields[2]}\n")
    }
    return Ok(blobs)
}

priv fn rf_move_quarantine_file(src: str, dest: str, path: str, deadline: i64) -> Result<str, str> needs { clock, exec } {
    return rf_command_deadline("sh", ["-c", "parents() { case $1 in *'/'*) parents \"${1%/*}\" \"$2\" || return 1; [ \"$1\" = . ] && return 0; if [ ! -e \"$1\" ] && [ ! -L \"$1\" ]; then [ \"$2\" = create ] && mkdir -- \"$1\" || return 1; fi; [ -d \"$1\" ] && [ ! -L \"$1\" ];; *) [ -d \"$1\" ] && [ ! -L \"$1\" ];; esac; }; cd -- \"$1\" || exit 1; p=./$3; parents \"${p%/*}\" check || exit 1; [ -L \"$p\" ] || [ -f \"$p\" ] || exit 1; (cd -- \"$2\" && parents \"${p%/*}\" create) || exit 1; mv --no-copy -nT -- \"$p\" \"$2/$3\" && [ ! -e \"$p\" ] && [ ! -L \"$p\" ]", "sh", src, dest, path], "/", "", deadline)
}

priv fn rf_cleanup_worktree(repo: str, wp: str, branch: str, q: str, budget: i64) -> Result<(str, str), str> needs { fs, exec, rand } {
    if budget <= 0 {
        let path = if rf_path_present(q) { q } else if rf_path_present(wp) { wp } else { "" }
        return Ok((path, "hard_timeout during worktree cleanup"))
    }
    let token = f"mage cleanup {rand_u64()}"
    let vars: Map<str, str> = {}
    let admin = match exec_run_ex("sh", ["-c", rf_worktree_owner_script(), "sh", wp, wp, branch, ""], repo, vars, "", min(budget, 500)) {
        Ok(t) => { if t.0 != 0 { return Ok((wp, t.1)) }; t.1 }
        Err(e) => return Ok((wp, e))
    }
    let verify_batch = "expected=; n=$#; while [ \"$n\" -gt 0 ]; do [ \"$n\" -ge 3 ] || exit 1; mode=$1; oid=$2; p=./$3; shift 3; n=$((n - 3)); case $mode in 100644|100755) [ -f \"$p\" ] && [ ! -L \"$p\" ] || exit 1; set -- \"$@\" \"$p\"; expected=\"$expected\n$oid\";; 120000) [ -L \"$p\" ] || exit 1; actual=$(readlink -n -- \"$p\" | git hash-object --stdin) || exit 1; [ \"$actual\" = \"$oid\" ] || exit 1;; *) exit 1;; esac; done; [ \"$#\" -eq 0 ] && exit 0; actual=$(git hash-object --no-filters -- \"$@\") && [ \"$actual\" = \"${expected#?}\" ]"
    let script = r#"
wp=$1; q=$2; branch=$3; verify=$4; open_scan=$5; vault=$6; item=$7; stage=$8; remove_in_vault=$9; verify_owner=${10}; admin=${11}; token=${12}
present() { [ -e "$1" ] || [ -L "$1" ]; }
restore() {
  reason=$1
  if [ "$moved" = yes ] && present "$q"; then
    if chmod u+rx -- "$q" && find "$q" -type d -exec chmod u+w -- {} + && find "$q" -type f -exec chmod u+w -- {} +; then
      mv --no-copy --update=none-fail -T -- "$q" "$wp"
    else
      reason="$reason; restoring writable files failed"
    fi
  fi
  printf '%s' "$reason"; exit 1
}
check_open() {
  holder=$(bash -c "$open_scan" bash "$1" "$$") || restore open_fd_check_failed
  [ -z "$holder" ] || restore open_fd_or_cwd
}
check_status() {
  status=$(cd -- "$q" && git --no-optional-locks -c core.fileMode=true -c core.fsmonitor=false -c core.untrackedCache=false status --porcelain --ignored=matching --untracked-files=all --ignore-submodules=none) || restore worktree_status_failed
  [ -z "$status" ] || restore integration_worktree_dirty
}
if present "$q" || present "$vault"; then restore existing_quarantine; fi
if [ -n "$wp" ] && present "$wp"; then
  git worktree lock --reason "$token" -- "$wp" || restore worktree_already_locked
  sh -c "$verify_owner" sh "$wp" "$wp" "$branch" "$admin" "$token" >/dev/null || restore worktree_ownership_changed
  mv --no-copy -nT -- "$wp" "$q" || restore quarantine_rename_failed
  present "$wp" && restore quarantine_rename_failed
  moved=yes
  find "$q" -depth \( -type f -o -type d \) -exec chmod a-w -- {} + || restore quarantine_read_only_failed
  check_open "$q"
  [ -f "$q/.git" ] && [ ! -L "$q/.git" ] || restore invalid_worktree_pointer
  check_status
  flags=$(cd -- "$q" && git ls-files -v) || restore tracked_inventory_failed
  if [ -n "$flags" ]; then
    printf '%s\n' "$flags" | grep -qv '^H '
    [ "$?" -eq 1 ] || restore unsafe_tracked_index_flags
  fi
  (cd -- "$q" && { git ls-tree -r -z --format='%(objectmode)%x00%(objectname)%x00%(path)' HEAD || printf 'invalid\0invalid\0invalid\0'; } | xargs -0 -r -n 300 -x sh -c "$verify" sh) || restore modified_tracked_file_detected
  check_status
  problem=$(sh -c "$stage" sh "$q" "$vault" "$item") || restore "${problem:-quarantine_remove_rename_failed}"
  problem=$(sh -c "$remove_in_vault" sh "$vault" "$item" "$open_scan" remove "$verify_owner" "$wp" "$branch" "$admin" "$token") || restore "${problem:-quarantine_remove_failed}"
fi
if [ -n "$wp" ] && present "$wp"; then restore worktree_path_reappeared; fi
[ -f "$admin/locked" ] && [ ! -L "$admin/locked" ] && printf '%s\n' "$token" | cmp -s -- "$admin/locked" - &&
  git worktree unlock -- "$wp" || restore worktree_lock_changed
git worktree remove -- "$wp" || restore worktree_registration_remove_failed
if [ -n "$branch" ]; then
  git show-ref --exists "refs/heads/$branch"
  case $? in
    0) git branch -D -- "$branch" >/dev/null || restore branch_delete_failed;;
    2) ;;
    *) restore branch_lookup_failed;;
  esac
fi
exit 0
"#
    let env_map: Map<str, str> = {}
    let vault = rf_cleanup_vault_path(q)
    let item = f"{vault}/item_{rand_u64()}"
    let args = ["-c", script, "sh", wp, q, branch, verify_batch, rf_open_paths_script(), vault, item, rf_stage_cleanup_vault_script(), rf_remove_in_vault_script(), rf_worktree_owner_script(), admin, token]
    let outcome = exec_run_ex("sh", args, repo, env_map, "", budget)
    let mut reason = ""
    match outcome {
        Ok(t) {
            let (rc, out, err) = t
            if rc == 0 { return Ok(("", "")) }
            reason = if out == "" { rf_clip(err.trim(), 300) } else { rf_clip(out.trim(), 300) }
        }
        Err(e) { reason = if e == "timeout" { "hard_timeout during worktree cleanup" } else { e } }
    }
    if reason == "existing_quarantine" {
        if rf_path_present(wp) { return Ok((wp, reason)) }
        return Err(f"cleanup_failed: {reason}")
    }
    if reason != "quarantine_vault_create_failed" and rf_path_present(vault) {
        let dest = if rf_path_present(wp) { q } else { wp }
        match rf_recover_cleanup_vault(repo, vault, item, dest, admin) {
            Ok(_) {}
            Err(e) { reason = f"{reason}; {e}" }
        }
        let recovery = rf_cleanup_recovery_notes(vault, item)
        if recovery != "" { reason = f"{reason}; {recovery}" }
    }
    if rf_path_present(q) {
        match rf_restore_file_writes(repo, q) {
            Ok(_) {
                let _ = exec_run_ex("mv", ["--no-copy", "--update=none-fail", "-T", "--", q, wp], repo, env_map, "", 1000)
            }
            Err(e) { reason = f"{reason}; {e}" }
        }
        if rf_path_present(q) { reason += f" [preserved recovery_directory={q}]" }
    }
    match rf_unlock_cleanup_worktree(repo, wp, admin, token) {
        Ok(_) {}
        Err(e) { reason = f"{reason}; {e}" }
    }
    if rf_path_present(wp) { return Ok((wp, reason)) }
    if rf_path_present(admin) { reason += f" [stale worktree={wp}]" }
    return Err(f"cleanup_failed: {reason}")
}

priv fn rf_cleanup_integration(iw: IntegrationWorktree, budget: i64) -> Result<str, str> needs { fs, exec, rand } {
    let wp = iw.worktree_path
    if not rf_path_present(wp) { return Ok(missing_worktree_recovery(iw.repo_dir, wp, iw.temp_branch, "integration_worktree").0) }
    let registration = worktree_registration(iw.repo_dir, wp, iw.temp_branch)
    if registration == "inconclusive" { return Ok(unverified_worktree_note("integration_worktree", wp)) }
    if registration != "match" { return Ok(f"[preserved integration_worktree={wp}] cleanup skipped: worktree path and branch do not match registration") }
    let parts = iw.temp_branch.split("/")
    let q = f"{wp}.cleanup_{parts[parts.len() - 1]}"
    let (path, reason) = rf_cleanup_worktree(iw.repo_dir, wp, iw.temp_branch, q, budget)?
    if path != "" { return Ok(f"[preserved integration_worktree={path}] {reason}") }
    return Ok(reason)
}

fn cleanup_integration_worktree(iw: IntegrationWorktree) -> Result<str, str> needs { fs, exec, rand } {
    return rf_cleanup_integration(iw, 30000)
}

fn cleanup_integration_worktree_deadline(iw: IntegrationWorktree, deadline: i64) -> Result<str, str> needs { fs, clock, exec, rand } {
    let budget = if deadline > 0 { min(30000, deadline - now_ms()) } else { 30000 }
    return rf_cleanup_integration(iw, budget)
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
) -> Result<IsolatedMergeResult, str> needs { clock, exec, rand } {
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

    let policy = rf_prepare_verification(iw, merged_sha, tree_sha, hard_deadline_ms)?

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

    let promotion = match rf_promote_verified(policy, hard_deadline_ms) {
        Ok(report) => match report {
            None => Ok()
            Some(issue) => Err(issue.detail)
        }
        Err(e) => Err(e)
    }
    match promotion {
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
            if e.starts_with("hard_timeout") {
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
    let preserve = match inner {
        Ok(res) => res.error_msg.starts_with("checkout_policy_drift:") or res.error_msg.contains("marker retained:")
        Err(_) => false
    }
    if preserve {
        let lock_down = "test -d \"$1\" && test ! -L \"$1\" && chmod 0700 -- \"$1\""
        let _ = rf_command_deadline("sh", ["-c", lock_down, "sh", iw.worktree_path], iw.repo_dir, "", now_ms() + 250)
    }
    let cleanup = if preserve {
        Ok(f"[preserved integration_worktree={iw.worktree_path}]")
    } else {
        cleanup_integration_worktree_deadline(iw, hard_deadline_ms)
    }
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

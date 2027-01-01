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

priv fn rf_promotion_added_paths(cwd: str, mode: str, paths: str, deadline: i64) -> Result<str, str> needs { clock, exec } {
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
        let raw = rf_command_deadline("sh", args, cwd, "", deadline)?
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
    if mode == "rmdir" {
        for d in items {
            let _ = rf_exec_deadline("rmdir", ["--", d], cwd, 1000, deadline, false)?
        }
        return Ok("")
    }
    return Err(f"unknown_promotion_path_mode: {mode}")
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

priv fn rf_recover_checkout(cwd: str, sha: str, cur_sha: str, merged_sha: str, added: str, modified: str, new_dirs: str, locks: [str], deadline: i64) -> Result<void, str> needs { clock, exec, rand } {
    let old = rf_tree_blobs(rf_promotion_git(cwd, ["ls-tree", "-r", "-z", cur_sha], deadline)?)?
    let new = rf_tree_blobs(rf_promotion_git(cwd, ["ls-tree", "-r", "-z", merged_sha], deadline)?)?
    let mut paths: [str] = []
    let mut before: [str] = []
    let mut after: [str] = []
    let mut was_added: [bool] = []
    let mut materialize = StrBuf::new(64)
    for p in rf_split_nul(f"{added}{modified}") {
        let base = old.get(p).unwrap_or("")
        let merged = new.get(p).unwrap_or("")
        let actual = rf_file_identity(cwd, cwd, p, deadline)?
        if (sha == merged_sha and actual != merged) or (actual != base and actual != merged) {
            return Err(f"{rf_promotion_concurrent_error(base == \"\")}: {cwd}/{p}")
        }
        if sha == cur_sha and base != actual {
            paths.push(p)
            before.push(actual)
            after.push(base)
            was_added.push(base == "")
            if base != "" {
                materialize.push(p)
                materialize.push_byte(0)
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
    match rf_recover_staged_paths(cwd, scratch, paths, before, after, was_added, materialize.to_str(), deadline) {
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
    if new_dirs != "" {
        let _ = rf_promotion_added_paths(cwd, "rmdir", new_dirs, deadline)?
    }
    return Ok()
}

priv fn rf_recover_staged_paths(cwd: str, scratch: str, paths: [str], before: [str], after: [str], was_added: [bool], materialize: str, deadline: i64) -> Result<void, str> needs { clock, exec, rand } {
    let restore = f"{scratch}/restore"
    let parked = f"{scratch}/parked"
    let _ = rf_command_deadline("mkdir", ["--", restore, parked], cwd, "", deadline)?
    if materialize != "" {
        let _ = rf_command_deadline("git", ["checkout-index", f"--prefix={restore}/", "-z", "--stdin"], cwd, materialize, deadline)?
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

priv fn rf_verify_recovered_promotion(cwd: str, branch_ref: str, sha: str, cur_sha: str, merged_sha: str, checked_out: bool, locks: [str], added: str, modified: str, new_dirs: str, deadline: i64) -> Result<void, str> needs { clock, exec, rand } {
    if checked_out {
        let head = rf_promotion_git(cwd, ["symbolic-ref", "HEAD"], deadline)?
        if head.trim() != branch_ref {
            return Err(f"HEAD no longer points at {branch_ref}")
        }
        rf_recover_checkout(cwd, sha, cur_sha, merged_sha, added, modified, new_dirs, locks, deadline)?
    }
    return rf_promotion_verify_deadline(cwd, branch_ref, sha, checked_out, locks, deadline)
}

priv fn rf_recover_promotion(cwd: str, branch_ref: str, cur_sha: str, merged_sha: str, checked_out: bool, locks: [str], added: str, modified: str, new_dirs: str, deadline: i64) -> (str, str) needs { clock, exec, rand } {
    let actual = match rf_promotion_git(cwd, ["rev-parse", "--verify", branch_ref], deadline) {
        Ok(v) => v
        Err(e) => return ("uncertain", e)
    }
    let sha = actual.trim()
    if sha != cur_sha and sha != merged_sha {
        return ("uncertain", f"unexpected {branch_ref}: {sha}")
    }
    let state = if sha == merged_sha { "advanced" } else { "unchanged" }
    match rf_verify_recovered_promotion(cwd, branch_ref, sha, cur_sha, merged_sha, checked_out, locks, added, modified, new_dirs, deadline) {
        Ok(_) => return (state, "")
        Err(e) => return (state, e)
    }
}

priv fn rf_clear_promotion_marker(cwd: str, marker: str, deadline: i64) -> Result<void, str> needs { clock, exec } {
    match rf_command_deadline("rmdir", ["--", marker], cwd, "", deadline) {
        Ok(_) => return Ok()
        Err(e) => return Err(f"promotion_uncertain: {marker}: {e}")
    }
}

priv fn rf_snapshot_modified_modes(cwd: str, modified_nul: str, hard_deadline_ms: i64) -> Result<(str, bool), str> needs { clock, exec } {
    if modified_nul == "" {
        return Ok(("", false))
    }
    let script = r#"
restrictive=0
while IFS= read -r -d '' p; do
    [ -f "$p" ] && [ ! -L "$p" ] || continue
    m=$(stat -c '%a' -- "$p" 2>/dev/null || true)
    [ -n "$m" ] || continue
    dec=$((8#$m))
    go=$((dec & 63))
    if [ "$go" -ne 36 ] && [ "$go" -ne 45 ] && [ "$go" -ne 54 ]; then
        restrictive=1
    fi
    if [ $((dec & 63)) -eq 0 ] || [ $((dec & 7)) -eq 0 ]; then
        restrictive=1
    fi
    printf '%s\t%s\0' "$m" "$p"
done
if [ "$restrictive" -eq 1 ]; then
    printf 'RESTRICTIVE\0'
fi
"#
    let env_map: Map<str, str> = {}
    let cap = if hard_deadline_ms > 0 { max(100, min(10000, hard_deadline_ms - now_ms())) } else { 10000 }
    let (rc, out, err) = exec_run_ex("bash", ["-c", script], cwd, env_map, modified_nul, cap)?
    if rc != 0 {
        return Err(f"rf_snapshot_modified_modes failed: {err.trim()}")
    }
    let has_res = out.ends_with("RESTRICTIVE\0")
    let snap = if has_res { out[..out.len() - 12] } else { out }
    return Ok((snap, has_res))
}

priv fn rf_restore_modified_modes(cwd: str, mode_snapshot: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    if mode_snapshot == "" {
        return Ok()
    }
    let script = r#"
while IFS= read -r -d '' entry; do
    m=${entry%%	*}
    p=${entry#*	}
    [ -n "$m" ] && [ -n "$p" ] && [ -f "$p" ] && [ ! -L "$p" ] || continue
    cur=$(stat -c '%a' -- "$p" 2>/dev/null || true)
    [ -n "$cur" ] || continue
    orig=$((8#$m))
    now=$((8#$cur))
    orig_x=$((orig & 64))
    now_x=$((now & 64))
    if [ "$orig_x" -eq "$now_x" ]; then
        target=$orig
    elif [ "$now_x" -ne 0 ]; then
        gx=0
        ox=0
        [ $((orig & 32)) -ne 0 ] && gx=8
        [ $((orig & 4)) -ne 0 ] && ox=1
        target=$((orig | 64 | gx | ox))
    else
        target=$((orig & ~73))
    fi
    if [ "$target" -ne "$now" ]; then
        chmod "$(printf '%04o' "$target")" -- "$p" || exit 1
    fi
done
"#
    let env_map: Map<str, str> = {}
    let cap = if hard_deadline_ms > 0 { max(100, min(10000, hard_deadline_ms - now_ms())) } else { 10000 }
    let (rc, _, err) = exec_run_ex("bash", ["-c", script], cwd, env_map, mode_snapshot, cap)?
    if rc != 0 {
        return Err(f"rf_restore_modified_modes failed: {err.trim()}")
    }
    return Ok()
}

fn rf_align_verify_modes(iw: IntegrationWorktree, target_sha: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    let wp = iw.worktree_path
    let bb = iw.base_branch
    let branch_ref = f"refs/heads/{bb}"
    let head_ref = rf_symbolic_head_ref(iw.repo_dir, hard_deadline_ms)?
    let mut snap_dir = ""
    if head_ref == bb {
        snap_dir = iw.repo_dir
    } else {
        let owner = rf_find_worktree_owner(iw.repo_dir, branch_ref, hard_deadline_ms)?
        if owner != "" {
            snap_dir = owner
        }
    }
    if snap_dir == "" {
        return Ok()
    }
    let mod_for_verify = rf_promotion_diff(wp, iw.base_sha, target_sha, "MTDR", hard_deadline_ms)?
    if mod_for_verify != "" {
        let (mode_snap_v, _) = rf_snapshot_modified_modes(snap_dir, mod_for_verify, hard_deadline_ms)?
        if mode_snap_v != "" {
            rf_restore_modified_modes(wp, mode_snap_v, hard_deadline_ms)?
        }
    }
    let all_for_dirs = rf_promotion_diff(wp, iw.base_sha, target_sha, "AMTDR", hard_deadline_ms)?
    let dir_script = r#"
u=$(umask)
dir_m=$(printf '%04o' $((0777 & ~8#$u)))
snap="$1"
wp="$2"
declare -A seen=()
while IFS= read -r -d '' p; do
    [ -n "$p" ] || continue
    d="$p"
    while :; do
        case "$d" in
            */*) d="${d%/*}" ;;
            *) break ;;
        esac
        [ -n "$d" ] && [ "$d" != "." ] || break
        if [ -z "${seen[$d]+x}" ]; then
            seen["$d"]=1
            if [ -d "$snap/$d" ] && [ ! -L "$snap/$d" ] && [ -d "$wp/$d" ] && [ ! -L "$wp/$d" ]; then
                m=$(stat -c '%a' -- "$snap/$d" 2>/dev/null || true)
                [ -n "$m" ] && chmod "$m" -- "$wp/$d" || exit 1
            fi
        fi
    done
done
entries=()
while IFS= read -r -d '' entry; do
    entries+=("$entry")
done < <(find "$snap" -path "$snap/.git" -prune -o -mindepth 1 -type d ! -perm "$dir_m" -printf '%m\t%P\0')
i=$((${#entries[@]} - 1))
while [ "$i" -ge 0 ]; do
    entry="${entries[$i]}"
    m=${entry%%	*}
    d=${entry#*	}
    if [ -n "$m" ] && [ -n "$d" ] && [ -d "$wp/$d" ] && [ ! -L "$wp/$d" ]; then
        chmod "$m" -- "$wp/$d" || exit 1
    fi
    i=$((i - 1))
done
"#
    let env_map: Map<str, str> = {}
    let cap = if hard_deadline_ms > 0 { max(100, min(10000, hard_deadline_ms - now_ms())) } else { 10000 }
    let (d_rc, _, d_err) = exec_run_ex("bash", ["-c", dir_script, "bash", snap_dir, wp], snap_dir, env_map, all_for_dirs, cap)?
    if d_rc != 0 {
        return Err(f"rf_align_verify_modes dir sync failed: {d_err.trim()}")
    }
    return Ok()
}

priv fn rf_restore_added_modes(cwd: str, added_nul: str, new_dirs_nul: str, hard_deadline_ms: i64) -> Result<void, str> needs { clock, exec } {
    if added_nul == "" and new_dirs_nul == "" {
        return Ok()
    }
    let dir_script = r#"
u=$(umask)
dir_m=$(printf '%04o' $((0777 & ~8#$u)))
while IFS= read -r -d '' d; do
    [ -n "$d" ] && [ -d "$d" ] && [ ! -L "$d" ] || continue
    chmod "$dir_m" -- "$d" || exit 1
done
"#
    let file_script = r#"
u=$(umask)
file_m=$(printf '%04o' $((0666 & ~8#$u)))
exec_m=$(printf '%04o' $((0777 & ~8#$u)))
while IFS= read -r -d '' p; do
    [ -n "$p" ] && [ -f "$p" ] && [ ! -L "$p" ] || continue
    if [ -x "$p" ]; then
        chmod "$exec_m" -- "$p" || exit 1
    else
        chmod "$file_m" -- "$p" || exit 1
    fi
done
"#
    let env_map: Map<str, str> = {}
    if new_dirs_nul != "" {
        let cap1 = if hard_deadline_ms > 0 { max(100, min(10000, hard_deadline_ms - now_ms())) } else { 10000 }
        let (rc1, _, err1) = exec_run_ex("bash", ["-c", dir_script], cwd, env_map, new_dirs_nul, cap1)?
        if rc1 != 0 {
            return Err(f"rf_restore_added_modes(dirs) failed: {err1.trim()}")
        }
    }
    if added_nul != "" {
        let cap2 = if hard_deadline_ms > 0 { max(100, min(10000, hard_deadline_ms - now_ms())) } else { 10000 }
        let (rc2, _, err2) = exec_run_ex("bash", ["-c", file_script], cwd, env_map, added_nul, cap2)?
        if rc2 != 0 {
            return Err(f"rf_restore_added_modes(files) failed: {err2.trim()}")
        }
    }
    return Ok()
}

priv fn rf_run_promotion(cwd: str, args: [str], use_private_umask: bool, hard_deadline_ms: i64) -> Result<(bool, i64, str, str), str> needs { clock, exec } {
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
    let env_map: Map<str, str> = {}
    let mut sh_args = ["-c", "umask 0077; exec \"$@\"", "sh", "timeout"]
    for w in wrapped {
        sh_args.push(w)
    }
    let run_res = if use_private_umask {
        exec_run_ex("sh", sh_args, cwd, env_map, "", budget)
    } else {
        exec_run_ex("timeout", wrapped, cwd, env_map, "", budget)
    }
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

priv fn rf_promote_base(iw: IntegrationWorktree, cwd: str, checked_out: bool, merged_sha: str, hard_deadline_ms: i64) -> Result<Option<RefineryPromotionIssue>, str> needs { clock, exec, rand } {
    let branch_ref = f"refs/heads/{iw.base_branch}"
    let cur_sha = iw.base_sha
    let git_dir = rf_promotion_git(cwd, ["rev-parse", "--absolute-git-dir"], hard_deadline_ms)?.trim()
    let common = rf_promotion_git(cwd, ["rev-parse", "--path-format=absolute", "--git-common-dir"], hard_deadline_ms)?.trim()
    let packed_lock = f"{common}/packed-refs.lock"
    let mut locks: [str] = [f"{common}/{branch_ref}.lock"]
    if checked_out {
        locks.push(f"{git_dir}/HEAD.lock")
        locks.push(f"{git_dir}/index.lock")
        if git_dir != common {
            locks.push(f"{git_dir}/{branch_ref}.lock")
        }
    }
    let marker = f"{common}/mage-promotion-uncertain"
    if rf_promotion_lock(cwd, [marker], hard_deadline_ms)? != "" {
        return Err(f"promotion_uncertain: previous promotion requires inspection: {marker}")
    }
    locks.push(packed_lock)
    let existing = rf_promotion_lock_retry(cwd, locks, packed_lock, hard_deadline_ms)?
    if existing != "" { return Err(f"promotion_blocked_lock_exists: {existing}") }
    let mut added = ""
    let mut modified = ""
    let mut new_dirs = ""
    let mut mode_snapshot = ""
    let mut use_private_umask = false
    let mut args = ["update-ref", branch_ref, merged_sha, cur_sha]
    if checked_out {
        if rf_worktree_dirty(cwd, hard_deadline_ms)? {
            return Err(f"base_dirty: {iw.base_branch} has uncommitted changes in {cwd}")
        }
        rf_check_base_path_collisions(cwd, cur_sha, merged_sha, hard_deadline_ms)?
        added = rf_promotion_diff(cwd, cur_sha, merged_sha, "A", hard_deadline_ms)?
        modified = rf_promotion_diff(cwd, cur_sha, merged_sha, "MTDR", hard_deadline_ms)?
        if added != "" {
            new_dirs = rf_promotion_added_paths(cwd, "snapshot", added, hard_deadline_ms)?
        }
        if modified != "" {
            let (snap, has_res) = rf_snapshot_modified_modes(cwd, modified, hard_deadline_ms)?
            mode_snapshot = snap
            use_private_umask = has_res
        }
        args = ["merge", "--ff-only", "--no-overwrite-ignore", merged_sha]
    }
    match rf_command_deadline("mkdir", ["--", marker], cwd, "", hard_deadline_ms) {
        Ok(_) {}
        Err(e) { return Err(f"promotion_uncertain: cannot reserve {marker}: {e}") }
    }
    match rf_promotion_lock_retry(cwd, locks, packed_lock, hard_deadline_ms) {
        Ok(lock) {
            if lock != "" {
                rf_clear_promotion_marker(cwd, marker, hard_deadline_ms)?
                return Err(f"promotion_blocked_lock_exists: {lock}")
            }
        }
        Err(e) { return Err(f"promotion_uncertain: {marker}: {e}") }
    }
    let (timed_out, rc, out, err) = match rf_run_promotion(cwd, args, use_private_umask, hard_deadline_ms) {
        Ok(t) => t
        Err(e) => return Err(f"promotion_uncertain: {marker}: {e}")
    }
    if timed_out {
        let (state, recovery_error) = rf_recover_promotion(cwd, branch_ref, cur_sha, merged_sha, checked_out, locks, added, modified, new_dirs, hard_deadline_ms)
        let timing = if state == "advanced" { "hard_timeout after promotion (base branch already advanced)" } else if state == "unchanged" { "hard_timeout before promotion" } else { "hard_timeout during promotion (base branch state unverified)" }
        let advanced = if state == "advanced" { "true" } else if state == "unchanged" { "false" } else { "unknown" }
        let status = f"[ref_advanced={advanced} checkout_verified={recovery_error == ""}]"
        if recovery_error != "" {
            let detail = if state == "advanced" {
                f"{timing}; promotion_uncertain: {recovery_error}; marker retained: {marker} {status}"
            } else {
                f"promotion_uncertain: {recovery_error}; {timing}; marker retained: {marker} {status}"
            }
            return Ok(Some(RefineryPromotionIssue(detail: detail, state: state, checkout_verified: false, timed_out: true, marker_clear_failed: false)))
        }
        match rf_clear_promotion_marker(cwd, marker, hard_deadline_ms) {
            Ok(_) {}
            Err(e) {
                let detail = f"{timing}; {e}; marker not verified cleared {status}"
                return Ok(Some(RefineryPromotionIssue(detail: detail, state: state, checkout_verified: true, timed_out: true, marker_clear_failed: true)))
            }
        }
        let detail = if state == "advanced" { f"{timing}; uncertain marker cleared {status}" } else { f"{timing} {status}" }
        return Ok(Some(RefineryPromotionIssue(detail: detail, state: state, checkout_verified: true, timed_out: true, marker_clear_failed: false)))
    }
    if rc != 0 {
        let blocked = err.contains(".lock") or err.contains("File exists") or err.contains("Unable to create")
        let mut refusal_locks: [str] = []
        if not blocked {
            refusal_locks = locks
        }
        match rf_promotion_verify_deadline(cwd, branch_ref, cur_sha, checked_out, refusal_locks, hard_deadline_ms) {
            Ok(_) { rf_clear_promotion_marker(cwd, marker, hard_deadline_ms)? }
            Err(e) {
                if not blocked {
                    return Err(f"promotion_uncertain: {marker}: base_ff_failed: {rf_clip(err.trim(), 200)}; {e}")
                }
            }
        }
        if blocked {
            return Err(f"promotion_blocked_lock_exists: {rf_clip(err.trim(), 200)}")
        }
        return Err(f"base_ff_failed: {err.trim()} {out.trim()}")
    }
    if checked_out and mode_snapshot != "" {
        match rf_restore_modified_modes(cwd, mode_snapshot, hard_deadline_ms) {
            Ok(_) {}
            Err(e) => return Err(f"promotion_uncertain: {marker}: {e}")
        }
    }
    if checked_out and use_private_umask and (added != "" or new_dirs != "") {
        match rf_restore_added_modes(cwd, added, new_dirs, hard_deadline_ms) {
            Ok(_) {}
            Err(e) => return Err(f"promotion_uncertain: {marker}: {e}")
        }
    }
    match rf_promotion_verify_deadline(cwd, branch_ref, merged_sha, checked_out, locks, hard_deadline_ms) {
        Ok(_) {
            match rf_clear_promotion_marker(cwd, marker, hard_deadline_ms) {
                Ok(_) { return Ok(None) }
                Err(e) {
                    let status = "[ref_advanced=true checkout_verified=true]"
                    let expired = rf_check_deadline(hard_deadline_ms).is_err()
                    let detail = if expired {
                        f"hard_timeout after promotion (base branch already advanced); {e}; marker not verified cleared {status}"
                    } else { f"{e} {status}" }
                    return Ok(Some(RefineryPromotionIssue(detail: detail, state: "advanced", checkout_verified: true, timed_out: expired, marker_clear_failed: true)))
                }
            }
        }
        Err(e) {
            if e.starts_with("hard_timeout") or rf_check_deadline(hard_deadline_ms).is_err() {
                let detail = f"hard_timeout after promotion (Git reported success; post-promotion verification timed out); promotion_uncertain: marker retained: {marker}"
                return Ok(Some(RefineryPromotionIssue(detail: detail, state: "advanced", checkout_verified: false, timed_out: true, marker_clear_failed: false)))
            }
            return Err(f"promotion_uncertain: {marker}: base_verify_failed: {e}")
        }
    }
}

priv fn rf_advance_base_branch(iw: IntegrationWorktree, merged_sha: str, hard_deadline_ms: i64) -> Result<Option<RefineryPromotionIssue>, str> needs { clock, exec, rand } {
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

    rf_align_verify_modes(iw, merged_sha, hard_deadline_ms)?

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
    let cleanup = cleanup_integration_worktree_deadline(iw, hard_deadline_ms)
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

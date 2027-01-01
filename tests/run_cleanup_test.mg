import ../src/main
import ../src/tools

test "clean merged worker removes its own ignored run log and checkout" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_owned_log_{rand_u64()}"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)
    let setup = r#"
set -eu
git init -q -b main repo
cd repo
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
echo .mage/ > .gitignore
git add .gitignore
git commit -qm base
git worktree add -q -b worker ../work
"#
    let (rc, _, err) = exec_run_ex("sh", ["-c", setup], dir, {}, "", 5000)?
    assert rc == 0
    let work = dir + "/work"
    let log = ".mage/spill/step_3_c0.log"
    let (code, _) = tool_run_ex(work, work + "/.mage/spill", 3, 0, "echo", ["passed"], 5000)?
    assert code == 0
    assert fs_read_text(work + "/" + log)?.contains("passed")
    let note = safe_cleanup_worker_worktree(dir + "/repo", work, "worker", true, false, Ok([]), [log], 0)
    let cleaned: Result<void, str> = if note == "" { Ok() } else { Err(note) }
    cleaned?
    assert not fs_exists(work)?
}

test "cleanup removes hash-verified run log but preserves tampered, pre-existing, and user spill files" with fs, exec, rand, fake_clock(1000) {
    let dir = f"/tmp/mage_owned_hash_{rand_u64()}"
    fs_mkdir_all(dir)?
    defer exec_run("rm", ["-rf", "--", dir], "/tmp", 5000)
    let setup = r#"
set -eu
git init -q -b main repo
cd repo
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
echo .mage/ > .gitignore
git add .gitignore
git commit -qm base
git worktree add -q -b w_clean ../w_clean
git worktree add -q -b w_tampered ../w_tampered
git worktree add -q -b w_pre ../w_pre
git worktree add -q -b w_user ../w_user
"#
    let (rc, _, _) = exec_run_ex("sh", ["-c", setup], dir, {}, "", 5000)?
    assert rc == 0

    let log = ".mage/spill/step_3_c0.log"

    let w_clean = dir + "/w_clean"
    let (c1, _) = tool_run_ex(w_clean, w_clean + "/.mage/spill", 3, 0, "echo", ["ok"], 5000)?
    assert c1 == 0
    let h1 = hash_file_bytes_sha256(w_clean + "/" + log)?
    let n1 = safe_cleanup_worker_worktree(dir + "/repo", w_clean, "w_clean", true, false, Ok([]), [f"{log}\n{h1}"], 0)
    assert n1 == ""
    assert not fs_exists(w_clean)?

    let w_tampered = dir + "/w_tampered"
    let (c2, _) = tool_run_ex(w_tampered, w_tampered + "/.mage/spill", 3, 0, "echo", ["ok"], 5000)?
    assert c2 == 0
    let h2 = hash_file_bytes_sha256(w_tampered + "/" + log)?
    fs_write_text(w_tampered + "/" + log, "user note\n")?
    let n2 = safe_cleanup_worker_worktree(dir + "/repo", w_tampered, "w_tampered", true, false, Ok([]), [f"{log}\n{h2}"], 0)
    assert n2.contains("additional data")
    assert fs_exists(w_tampered)?

    let w_pre = dir + "/w_pre"
    let (c3, _) = tool_run_ex(w_pre, w_pre + "/.mage/spill", 3, 0, "echo", ["ok"], 5000)?
    assert c3 == 0
    let h3 = hash_file_bytes_sha256(w_pre + "/" + log)?
    let n3 = safe_cleanup_worker_worktree(dir + "/repo", w_pre, "w_pre", true, false, Ok([log]), [f"{log}\n{h3}"], 0)
    assert n3.contains("additional data")
    assert fs_exists(w_pre)?

    let w_user = dir + "/w_user"
    fs_mkdir_all(w_user + "/.mage/spill")?
    fs_write_text(w_user + "/.mage/spill/notes.txt", "keep me\n")?
    let n4 = safe_cleanup_worker_worktree(dir + "/repo", w_user, "w_user", true, false, Ok([]), [".mage/spill/notes.txt"], 0)
    assert n4.contains("additional data")
    assert fs_exists(w_user)?
}

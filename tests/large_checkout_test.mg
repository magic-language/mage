import ../src/refinery

test "a 12000 module checkout can start an isolated task" with fs, exec, rand, fake_clock(531000) {
    let dir = f"/tmp/modules_{rand_u64()}"
    fs_mkdir_all(dir)?
    let env: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("bash", ["-ec", r#"
git init -b main
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
for ((i=0; i<12000; i++)); do echo "def value(): return $i" >"mod$i.py"; done
git add .
git commit -qm base
"#], dir, env, "", 15000)?
    assert rc == 0
    let path = f"{dir}/worker"
    let added = rf_add_worktree(dir, path, "worker", "HEAD", 0)
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 10000)?
    assert added.is_ok()
}

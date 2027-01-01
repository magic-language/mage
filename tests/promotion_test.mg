import ../src/refinery

priv fn checked(dir: str, cmd: str) -> Result<str, str> needs { exec } {
    let env: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex("sh", ["-ec", cmd], dir, env, "", 10000)?
    if rc != 0 { return Err(err) }
    return Ok(out.trim())
}

priv fn fixture(mode: i64) -> Result<IntegrationWorktree, str> needs { fs, exec, clock, rand } {
    let dir = f"/tmp/service_{rand_u64()}"
    fs_mkdir_all(dir)?
    fs_write_text(f"{dir}/service.conf", "limit=1\n")?
    fs_chmod(f"{dir}/service.conf", mode)?
    let _ = checked(dir, r#"
git init -b main
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
git add service.conf
git commit -m base
"#)?
    return create_integration_worktree(dir, "main", "service")
}

priv fn finish(iw: IntegrationWorktree) -> Result<void, str> needs { fs, exec, rand } {
    let _ = cleanup_integration_worktree(iw)?
    let _ = exec_run("rm", ["-r", "--", iw.repo_dir], "/tmp", 5000)?
    return Ok()
}

test "promoting a config change retains group read on a 0640 file" with fs, exec, rand, fake_clock(530001) {
    let iw = fixture(416)?
    let before = checked(iw.repo_dir, "stat -c %a service.conf")?
    let _ = checked(iw.worktree_path, "echo limit=2 >service.conf && git commit -am update")?
    let head = checked(iw.worktree_path, "git rev-parse HEAD")?
    let tree = checked(iw.worktree_path, "git rev-parse HEAD^{tree}")?
    promote_integration_commit(iw, head, tree)?
    let content = fs_read_text(f"{iw.repo_dir}/service.conf")?
    let after = checked(iw.repo_dir, "stat -c %a service.conf")?
    finish(iw)?
    assert before == "640" and content == "limit=2\n"
    assert after == "640"
}

test "a temporary integration checkout keeps a private file private" with fs, exec, rand, fake_clock(530002) {
    let iw = fixture(384)?
    let before = checked(iw.repo_dir, "stat -c %a service.conf")?
    let privacy = checked(iw.worktree_path, r#"
if [ -n "$(find . -maxdepth 0 -perm -001)" ] && [ -n "$(find service.conf -perm -004)" ]
then echo public
else echo private
fi
"#)?
    finish(iw)?
    assert before == "600"
    assert privacy == "private"
}

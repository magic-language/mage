import ../src/refinery

test "adding public docs alongside a 0640 config keeps the verified modes" with fs, exec, rand, fake_clock(531000) {
    let dir = f"/tmp/newdocs_{rand_u64()}"
    fs_mkdir_all(dir)?
    let env: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("sh", ["-ec", r#"
git init -b main
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
echo limit=1 >service.conf
git add .
git commit -m base
git switch -c docs
echo limit=2 >service.conf
mkdir public
echo limit=2 >public/readme.md
git add .
git commit -m update
git switch main
chmod 0640 service.conf
"#], dir, env, "", 10000)?
    assert rc == 0
    let verify = r#"u=$(umask); fm=$(printf '%o' $((0666 & ~$u))); dm=$(printf '%o' $((0777 & ~$u))); grep -qx limit=2 service.conf && grep -qx limit=2 public/readme.md && test "$(stat -c %a public/readme.md)" = "$fm" && test "$(stat -c %a public)" = "$dm""#
    let res = integrate_branch_isolated(dir, "main", "docs", "docs", verify, 10000)?
    let (after, _, _) = exec_run_ex("sh", ["-c", verify], dir, env, "", 10000)?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert res.ok and res.verify_exit_code == 0
    assert after == 0
}

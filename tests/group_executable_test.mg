import ../src/refinery

test "a successful promotion must satisfy the verified group job permissions" with fs, exec, rand, fake_clock(532001) {
    let dir = f"/tmp/group_job_{rand_u64()}"
    fs_mkdir_all(dir)?
    let env: Map<str, str> = {}
    let (rc, _, _) = exec_run_ex("sh", ["-ec", r#"
git init -b main
git config user.name "Yatharth Gupta"
git config user.email "95569637+Warlord-K@users.noreply.github.com"
printf '#!/bin/sh\necho weekly\n' >report.sh
git add report.sh
git commit -m base
git switch -c job
chmod 0750 report.sh
git commit -am 'enable group job'
git switch main
chmod 0600 report.sh
"#], dir, env, "", 10000)?
    assert rc == 0
    let verify = r#"test "$(./report.sh)" = weekly && test -n "$(find report.sh -perm -0050)""#
    let res = integrate_branch_isolated(dir, "main", "job", "job", verify, 10000)?
    let (after, _, _) = exec_run_ex("sh", ["-c", verify], dir, env, "", 10000)?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert not res.ok or after == 0
}

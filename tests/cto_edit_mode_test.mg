import ../src/tools

priv fn cto_file_mode(dir: str) -> Result<str, str> needs { exec } {
    let env: Map<str, str> = {}
    let (rc, out, err) = exec_run_ex("stat", ["-c", "%a", "check.sh"], dir, env, "", 5000)?
    if rc != 0 { return Err(err) }
    return Ok(out.trim())
}

test "editing an executable preserves its mode" with fs, exec, rand {
    let dir = f"/tmp/mage_cto_script_{rand_u64()}"
    fs_mkdir_all(dir)?
    let path = f"{dir}/check.sh"
    let original = "#!/bin/sh\nexit 1\n"
    fs_write_text(path, original)?
    fs_chmod(path, 493)?
    let before = cto_file_mode(dir)?
    let _ = tool_edit(dir, "check.sh", file_rev(original), "exit 1", "exit 0")?
    let edited = fs_read_text(path)?
    let after = cto_file_mode(dir)?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert before == "755"
    assert edited == "#!/bin/sh\nexit 0\n"
    assert after == "755"
}

test "replacing an existing private file does not broaden read access" with fs, exec, rand {
    let dir = f"/tmp/mage_cto_private_{rand_u64()}"
    fs_mkdir_all(dir)?
    let path = f"{dir}/check.sh"
    fs_write_text(path, "echo v1\n")?
    fs_chmod(path, 384)?
    let before = cto_file_mode(dir)?
    let _ = tool_write(dir, "check.sh", file_rev("echo v1\n"), "echo v2\n")?
    let after = cto_file_mode(dir)?
    let _ = exec_run("rm", ["-r", "--", dir], "/tmp", 5000)?
    assert before == "600"
    assert after == "600"
}

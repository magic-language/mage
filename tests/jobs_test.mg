import ../src/jobs

test "jobs scaffold compiles" {
    let reg = job_registry_new("/tmp/mage_jobs_scaffold")
    assert reg.jobs.len() == 0
    assert job_status_str(JobStatus.Running) == "running"
    assert job_effective_timeout_ms(0) == 300000
}

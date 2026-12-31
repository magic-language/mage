import ../src/compact

test "compact scaffold compiles" {
    let cfg = default_compact_config(10000)
    assert estimate_tokens("abcd") == 1
    assert not needs_compaction([], cfg)
    let res = compact_messages([], cfg)
    assert not res.compacted
}

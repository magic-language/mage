import ../src/mcp

test "mcp scaffold compiles" {
    let r = mcp_parse_qualified_name("bad")
    assert r.is_err()
}

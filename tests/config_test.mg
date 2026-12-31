import ../src/config

test "config scaffold compiles" {
    let cfg = empty_mage_config()
    let r = resolve_role_route(cfg, "worker", "")
    assert r.model != ""
    let d = default_single_route("https://api.openai.com/v1/responses", "OPENAI_API_KEY", "gpt-5")
    assert d.protocol == "openai_responses"
}

import ../src/config
import ../src/provider
import ../src/adapters

test "adapters scaffold compiles" {
    let specs = canonical_tool_specs()
    assert specs.len() >= 5
    assert normalize_protocol("", "https://api.anthropic.com/v1/messages") == "anthropic_messages"
}

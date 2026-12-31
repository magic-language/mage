import ../src/plugins

test "plugins scaffold compiles" {
    let reg = plugin_registry_empty()
    assert reg.tools.len() == 0
    assert reg.hooks.len() == 0
}

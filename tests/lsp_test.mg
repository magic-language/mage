import ../src/lsp

test "lsp scaffold compiles" {
    let framed = lsp_encode_frame("{}")
    assert framed.contains("Content-Length:")
}

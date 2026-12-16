-- Single source of every name Kovelia shares with KOReader or with other plugins (ARCHITECTURE 2.2).
-- FFI private types and redirected C prototypes use the literal prefix "kvl_" in source, because
-- ffi.cdef strings are parsed once at load time; scripts/check-lua.py rejects any other prefix.
local function fourcc(text)
    local a, b, c, d = text:byte(1, 4)
    return ((a * 256 + b) * 256 + c) * 256 + d
end

return {
    namespace = "kovelia",
    plugin_dir = "kovelia.koplugin",
    display_name = "Kovelia",
    data_dir = "kovelia",
    ffi_prefix = "kvl_",
    dispatcher_prefix = "kovelia_",
    hook_prefix = "__kovelia_",
    temp_prefix = "kovelia-bus-",
    bench_env = "KOVELIA_BENCH",
    savepoint_prefix = "kvl_sp_",
    db_global_app_id = fourcc("KVLG"),
    db_account_app_id = fourcc("KVLA"),
    epub_urn_prefix = "urn:kovelia:",
    epub_anchor_prefix = "kvl-",
}

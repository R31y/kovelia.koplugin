std = "luajit"
self = false -- KOReader widget callbacks share a method interface, even when stateless.
max_line_length = false -- CJK UI strings and generated EPUB/XML literals are intentionally kept whole.
exclude_files = {".work/**", "dist/**"}
files["spec/**"] = {globals = {"G_defaults", "G_reader_settings"}}

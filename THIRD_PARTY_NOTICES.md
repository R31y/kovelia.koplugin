# Third-party notices

Kovelia (formerly NoveliaReader) is distributed under **AGPL-3.0-only**; see LICENSE.

- **ESJReader**, reference commit `e42622f` (refactor/v2), AGPL-3.0-only. `kovelia/core` is adapted from its native runtime layer (hashing, zlib streaming, JSON, SQLite storage, BB8+ZSTD cover codec, EPUB writer, POSIX helpers, packaging rules); per-module changes are listed in `kovelia/core/UPSTREAM.md`. The unit runner is also adapted. Novelia protocol, namespaces, account data, schedulers and publication identities are independent. No ESJ protocol, credentials or downloaded content is included.
- **ESJReader UI**, commit `e137fd4b3e5fd4ca3fc5971f94bff0b03fd9c3e8`, AGPL-3.0-only. `kovelia/core/ui/{tokens,kit,rows,shell,messages}.lua` adapt the corresponding files under `esjzone/ui/`. `grid.lua` adapts `library.lua`. `icons/close.svg` and `icons/refresh.svg` are unchanged copies from `esjzone/ui/icons/`. `title_page.lua` originated in Kovelia.
- **KOReader**, runtime tested at `v2026.07.1` / `9192014d8bd82a91dc1012473be0f238dedfdb54`, https://github.com/koreader/koreader. KOReader supplies LuaJIT, LuaSocket, LuaSec, libarchive, SDL, rendering engines and fonts under their respective licenses. Runtime libraries are not copied into this plugin ZIP.
- **auto-novel**, API contract reference at `7de140301bf5fdf36ccd9472e024bf5e8ad4161c`, https://github.com/auto-novel/auto-novel. API contracts and public reader image syntax were reviewed; site assets, source bundles and novel contents are not distributed in the install package.

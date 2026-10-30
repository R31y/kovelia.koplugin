# Third-party notices

NoveliaReader is distributed under **AGPL-3.0-only**; see LICENSE.

- **ESJReader**, reference commit `64f97168e0f6d00779d96e50e05389a91f3c1899`, AGPL-3.0-only. Adapted the strict JSON codec, atomic store, EPUB writer, SHA-256 implementation, e-ink UI primitives/frame, unit runner, and the rendered-page transition technique. Novelia protocol, namespaces, account data, schedulers and publication identities are independent. No ESJ protocol, credentials or downloaded content is included.
- **KOReader**, runtime tested at `v2026.07.1` / `9192014d8bd82a91dc1012473be0f238dedfdb54`, https://github.com/koreader/koreader. KOReader supplies LuaJIT, LuaSocket, LuaSec, libarchive, SDL, rendering engines and fonts under their respective licenses. Runtime libraries are not copied into this plugin ZIP.
- **auto-novel**, API contract reference at `7de140301bf5fdf36ccd9472e024bf5e8ad4161c`, https://github.com/auto-novel/auto-novel. API contracts and public reader image syntax were reviewed; site assets, source bundles and novel contents are not distributed in the install package.

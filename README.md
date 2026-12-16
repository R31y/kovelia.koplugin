# Kovelia

在 KOReader 中浏览和阅读[轻小说机翻网（Novelia）](https://n.novelia.cc/)的网络小说与文库小说。Kovelia 是 NoveliaReader 的 v2 版本，名称取自 KOReader 与 Novelia。

## 状态

`refactor/v2` 分支正在重构，当前处于 Stage 1：底层运行时（原生 SHA-256、zlib、rapidjson、SQLite、BB8+ZSTD 封面编码、EPUB 写入）与 Novelia 领域规则（作品身份、阅读语言 profile、目录分卷）已完成，界面尚未接入，插件菜单只显示开发提示。可用的旧版本是 [v0.1.0](https://github.com/R31y/NoveliaReader/releases/tag/v0.1.0)。

## 目录

- `kovelia/core/`：与站点无关的底层模块，来源见 `kovelia/core/UPSTREAM.md`。
- `kovelia/domain/`：Novelia 的作品身份、语言 profile 与目录规范化。
- `docs/development.md`：开发环境与测试命令。
- `docs/v0.1/`：v0.1 的设计、能力表与验证记录，仅作历史参考。

## 许可

AGPL-3.0-only，见 `LICENSE` 与 `THIRD_PARTY_NOTICES.md`。

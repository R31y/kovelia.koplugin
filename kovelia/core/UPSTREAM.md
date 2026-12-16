# kovelia/core 来源记录

core 以复制加参数化的方式取自 ESJReader v2（`E:/aigent/esjzone.koplugin`，分支 `refactor/v2`，提交 `e42622f`）。ESJReader 1.1.0 发布后，依据本表评估两边是否收敛为共享内核。

## 全部模块的统一改动

- 模块路径 `esjzone.*` 改为 `kovelia.core.*`；`infra/epub.lua` 改名为 `infra/epub_writer.lua`。
- FFI 私有类型前缀 `esj_` 改为 `kvl_`。
- 与 ESJReader 同名的 C 函数，凡参数含私有类型的，用 LuaJIT 符号重定向声明为 `kvl_*`，例如 `int kvl_inflate(kvl_z_stream *, int) __asm__("inflate")`，不再争用 `ffi.C` 里的同名原型。只含基本类型的公共声明逐条 `pcall(ffi.cdef, …)`，对方已声明时直接复用。
- 共享名称（基准环境变量、SAVEPOINT 前缀、EPUB 标识与锚点、数据库 application_id）集中在 `config.lua`。

## 逐模块

| 模块 | ESJ 来源 | 改动 |
|---|---|---|
| `infra/hash.lua` | `esjzone/infra/hash.lua` | 无 |
| `infra/zlib_stream.lua` | `esjzone/infra/zlib_stream.lua` | `kvl_z_stream`；`inflate*`/`deflate*` 经符号重定向；zlib 公共类型与 `crc32`、`zlibVersion` 逐条声明（原为整段声明，对方先声明时整段失败） |
| `infra/json_fast.lua` | `esjzone/infra/json_fast.lua` | 预检改为一次 FFI 字节循环，同时检查 NUL 与嵌套深度（原 `find("%z")` 无法 JIT，比解码本身还慢）；null 规整改为原地进行，不再复制整棵树。117 KB 详情 0.79 ms → 0.39 ms，临时分配 254 KiB → 127 KiB |
| `infra/codec.lua` | `esjzone/infra/codec.lua` | 无 |
| `infra/zstd_bb.lua` | `esjzone/infra/zstd_bb.lua` | 无 |
| `infra/image_probe.lua` | `esjzone/infra/image_probe.lua` | 无 |
| `infra/cover_codec.lua` | `esjzone/infra/cover_codec.lua` | WebP 两个声明拆开声明 |
| `infra/telemetry.lua` | `esjzone/infra/telemetry.lua` | `struct kvl_timespec`；`clock_gettime` 经符号重定向；开关环境变量取自 `config.bench_env`（`KOVELIA_BENCH`） |
| `infra/db.lua` | `esjzone/infra/db.lua` | 错误文案改为简体；SAVEPOINT 前缀取自 `config.savepoint_prefix` |
| `infra/sql_store.lua` | `esjzone/infra/sql_store.lua` | ESJ AccountDB 的出版物变更方法表改为构造参数 `generation_methods` |
| `infra/store.lua` | `esjzone/infra/store.lua` | 无 |
| `infra/epub_writer.lua` | `esjzone/infra/epub.lua` | `language` 与 `source_url` 由调用方传入并校验；`dc:language`、`xml:lang` 按 profile 填写；标识 `urn:kovelia:`，锚点 `kvl-chapter-N`；去掉 ESJ 专用样式，加入对照阅读用的 `p.kvl-ja`、`p.kvl-alt` |
| `worker/posix_ipc.lua` | `esjzone/worker/posix_ipc.lua` | `kvl_sighandler_t`；`signal` 经符号重定向。Stage 1 只用到进程身份部分，其余在 Stage 2 接入 Worker |
| `domain/errors.lua`、`domain/util.lua`、`domain/rendition.lua` | 同名 | 无 |
| `domain/packaging.lua` | `esjzone/domain/packaging.lua` | 删除按 ESJ 目录结构分卷的 `volumes`、`matchDownloadedVolumes`、`resolveVolumeTargets`；分卷由 `kovelia/domain/toc.lua` 负责。保留设备预算、`slice`、`choosePublication` |

## 未移植

- `esjzone/koreader/worker.lua`：每个任务 fork 一次，Kovelia 的后台任务一律走 WorkerBus（ARCHITECTURE 1）。
- `esjzone/infra/global_db.lua`、`account_db.lua`：ESJ 专用 schema；Kovelia 在 Stage 3 建新 schema。
- `bus`、`protocol`、`entry`、`http11`、`http`、`cookiejar`：Stage 2；`reader_port`：Stage 4；`ui/*`：Stage 5。

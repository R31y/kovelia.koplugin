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
| `infra/http11.lua` | `esjzone/infra/http11.lua` | 文案改为简体；带 sink 时只有 200/206 的正文进入 sink，重定向与错误正文另行缓冲并限制在 64 KiB；响应体每读 256 KiB 经 `on_wait` 让出一次并检查取消 |
| `infra/http.lua` | `esjzone/infra/http.lua` | 重写为与站点无关的多源客户端：命名源声明 `bearer`/`cookie`/`none`；Bearer 只发往前缀内路径，离开后整条链不再携带；整条重定向链共用一个单调截止时间；按请求设定超时、上限与 sink；429 按作用域（`auth:`/`anon:` + 源名）记录单调时间；去掉 `socket.http` 阻塞分支与 ESJ 的 HTML 挑战与站点文案；`fetchAsset` 保留公网地址校验与连接地址锁定 |
| `infra/cookiejar.lua` | `esjzone/infra/cookiejar.lua` | 允许的 Cookie 域改为构造参数；127.0.0.1 仅在测试模式下允许 |
| `worker/protocol.lua` | `esjzone/worker/protocol.lua` | 新增 `STAGE_THRESHOLD`（48 KiB）与 `MAX_STAGED_RESULT_BYTES` |
| `worker/registry.lua` | 新增 | 任务注册表：lane、槽位、是否取用凭据、是否独占 |
| `worker/entry.lua` | `esjzone/worker/entry.lua` | 任务由启动参数中的 bootstrap 模块注册，不再按操作名写死；会话凭据为 token 加 Cookie，只交给声明使用凭据的任务；只有声明独占的任务串行执行；暂存文件写入 `e<epoch>/<job_id>/`；编码后超过 48 KiB 的结果整体写成 `result.json` 暂存；限流表按作用域共享；ping 返回 Worker 的 poll 唤醒次数；空闲时 poll 一次睡到空闲截止 |
| `worker/bus.lua` | `esjzone/worker/bus.lua` | 暂存目录 `kovelia-bus-*/e<epoch>/<job_id>/`，回调结束即删除 job 目录，Worker 退出后在回调批次之间删除整个 epoch 目录；大结果在结算时校验 SHA-256 并解码；封面限流换成按作用域的通用限流（带凭据的作用域随切号清除）；会话凭据改为 token 加 Cookie（`ensureSession`、`updateCredentials`）；有前台任务提交时，若已挂起的后台轮询定时器更晚则改挂前台节奏的定时器（ESJ 原实现会让前台任务等待最长 1 秒） |
| `domain/errors.lua`、`domain/util.lua`、`domain/rendition.lua` | 同名 | 无 |
| `domain/packaging.lua` | `esjzone/domain/packaging.lua` | 删除按 ESJ 目录结构分卷的 `volumes`、`matchDownloadedVolumes`、`resolveVolumeTargets`；分卷由 `kovelia/domain/toc.lua` 负责。保留设备预算、`slice`、`choosePublication` |

## 未移植

- `esjzone/koreader/worker.lua`：每个任务 fork 一次，Kovelia 的后台任务一律走 WorkerBus（ARCHITECTURE 1）。
- `esjzone/infra/global_db.lua`、`account_db.lua`：ESJ 专用 schema；Kovelia 在 Stage 3 建新 schema。
- `esjzone/worker/cover_job.lua`、`chapter_job.lua`：ESJ 专用任务；Kovelia 的任务在 `kovelia/adapters/novelia/tasks/` 中注册。
- `reader_port`：Stage 4；`ui/*` 的移植范围见下方 Stage 5 M1。

- Stage 3：`worker/posix_ipc.lua` 新增 `PosixIpc.restrictToOwner(path, is_directory)`（chmod 0600/0700），用于会话文件；ESJ 无对应函数。
- Stage 4：`infra/epub_writer.lua` 新增 `options.on_entry`（每写完一个条目回调一次，Worker 在此让出，返回假值即取消）与样式 `p.kvl-note`、`p.kvl-img`；`infra/cover_codec.lua` 新增 `CoverCodec.illustration`（插图超出设备尺寸时缩放为灰度 PNG）；`infra/http.lua` 新增仅测试模式生效的 `asset_test_origin`（回环地址替代公开图片主机），图片应答判定抽出为 `Http._assetResult`。
- Stage 4：`worker/entry.lua` 在一批任务全部结束后执行两次完整 GC 与 `malloc_trim(0)`，使任务峰值后 RSS 回落；`ctx.http` 透传 `asset_test_origin`。
- Stage 4：`worker/posix_ipc.lua` 新增 `readAnonKb`（`RssAnon`）；`worker/entry.lua` 记录启动后的堆基线，空闲时堆高出基线超过 `options.heap_margin_kb`（默认 2048）即以 `heap_recycle` 退出，下次请求重新启动（LuaJIT 分配器不归还已释放的段）。
- Stage 4：`worker/bus.lua` 的 `submit` 新增 `opts.foreground`：用户正在等待的后台 lane 任务（点开章节、切换语言）按前台节奏轮询结果，Worker 端 lane 与槽位不变。
- Stage 4：`worker/bus.lua` 在前台提交后 30 ms、60 ms 各看一次（`FOREGROUND_EARLY` 为相对提交时刻的截止时间，仅在有前台任务时生效，不计入退避档位，停表时清除），之后仍按 `INTERACTIVE_STEPS` 退避；`submit` 在入口与 `_ensureStarted` 之后核对会话 generation、关闭序号与调用方的 `expected_gen`（`_stale`）。
- Stage 4：`infra/cover_codec.lua` 的 JPEG 先经 turbojpeg 以不小于目标尺寸的最大 DCT 缩放（1/8、1/4、1/2）直接解为灰度，再由 MuPDF 缩放；`tj3SetScalingFactor` 以私有结构 `kvl_tjscalingfactor` 与符号重定向 `kvl_tj3SetScalingFactor` 声明（KOReader 的 turbojpeg_h 未声明它）；失败时回退 MuPDF 全图解码。1737×2456 封面解码由 12.8 MB RGB 降为 0.27 MB 灰度。
- Stage 4 审查修复：`worker/bus.lua` 新增 `promote(job_id)`，把已提交的后台任务改按前台节奏取结果（前台打开与进行中的预取合并时使用）。
- Stage 4 审查修复：Worker 在 `bye`（idle、heap_recycle、rss_recycle）中报告收到的请求帧数 `requests_received`，入站缓冲还有半帧时不做退出判断；Bus 按本 epoch 的发送序号把 Worker 没收到的请求以原 job id 转交新 Worker（`_sendReq`、`_takeUnreceived`），不再结算为 `WORKER_RESTARTED`。
- Stage 4 审查修复：`infra/image_probe.lua` 对 WebP 另设 8 Mi 像素上限（RGBA 与 BB8 同时驻留，32 + 8 MiB）；`worker/posix_ipc.lua` 新增 `readHwmKb`，Worker 的 `bye` 带 `hwm_kb`，供 P6 统计每个 Worker 的峰值。
- `worker/posix_ipc.lua`（Stage 4 审查第 5 轮）：`PosixIpc.poll` 接受 `-1` 表示无时限等待；Worker 回收时等待 `bye` 写出改为只等管道事件，不再每 200 ms 轮询，等待中的唤醒计入 `poll_wakeups`；`worker/entry.lua` 增加仅测试模式生效的 `test_bye_pad_bytes`；`worker/bus.lua` 转交重发期间任务留在 `_handoff`，发送后再核对取消与关闭。
- Stage 6 UX：`infra/epub_writer.lua` 的样式表统一段首缩进 2 字、段距 0.35em，缩小章标题，新增 `p.kvl-raw`（保留作者自己的大幅缩进）。

## Stage 5 M1：界面底座

下表的上游均为只读参考仓库 `esjzone.koplugin` 的 `e137fd4b3e5fd4ca3fc5971f94bff0b03fd9c3e8`，路径相对 `esjzone/ui/`。模块引用统一为 `kovelia.core.ui.*`。

| 模块 | 来源 | 参数化与改动 |
|---|---|---|
| `ui/tokens.lua` | `tokens.lua` | 字号下限 12；按像素宽高、DPI、密度计算列数，校准 600×800 / PW7 / Scribe。 |
| `ui/kit.lua` | `kit.lua` | 进度条、热区下限；注入 Covers，独占 BB8，缺图改用无角标书名页。 |
| `ui/rows.lua` | `rows.lua` | 保留分页、行高缓存、局部替换与折叠标题；增加来源/排行、译源覆盖与章节标记。 |
| `ui/shell.lua` | `shell.lua` | 使用 Config 标题、本插件图标及触摸区；筛选、离线提示、底栏热区和实图槽位刷新。 |
| `ui/grid.lua` | `library.lua` | 改为作品键、1:1.42 封面、两行说明与进度、续读冲突卡、按可见页和下一页排队。 |
| `ui/messages.lua` | `messages.lua` | 沿用相对时间和重试策略；改为本插件错误码与离线文案，不显示原始错误内容。 |
| `ui/icons/close.svg`、`ui/icons/refresh.svg` | `icons/close.svg`、`icons/refresh.svg` | 原样复制。 |
| `ui/title_page.lua` | Kovelia `690084c` 的 `kovelia/ui/title_page.lua`，非上游移植 | 来源样式移至领域层，由组合根或单次调用注入；样式进入缓存指纹。 |

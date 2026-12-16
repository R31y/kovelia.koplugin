# 开发与验证

## 环境

- Windows 工作目录：`E:\aigent\novelia.koplugin`，分支 `refactor/v2`。
- WSL：`Ubuntu-24.04`，用户 `esjdev`；KOReader 运行时 `/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader`，可用 `KOREADER_DIR` 指向另一兼容运行时。
- 测试 profile 只写入本工程 `.work/`。设备运行插件不需要 Python。

## 测试

在 WSL 的项目目录运行：

```sh
python3 scripts/check-lua.py                 # LuaJIT 语法、分层依赖、共享名称、luacheck
bash scripts/test-unit.sh                    # 单元测试，用 KOReader 自带 LuaJIT 与原生库
bash scripts/test-koreader.sh load           # 真实 PluginLoader 加载与模块闭包
KVL_ORDER=esj-first ESJ_SOURCE_DIR=/mnt/e/aigent/esjzone.koplugin bash scripts/test-koreader.sh load
KVL_ORDER=kvl-first ESJ_SOURCE_DIR=/mnt/e/aigent/esjzone.koplugin bash scripts/test-koreader.sh load
python3 scripts/package.py                   # 生成 dist/kovelia-<版本>.zip
python3 scripts/test-installed-package.py    # 实际 ZIP 安装到新 profile 后加载
python3 -m unittest spec.contract.test_package
```

`KOVELIA_COVER_SAMPLE` 指向一张 JPEG 封面时，`test-unit.sh` 额外运行真实封面的 BB8+ZSTD 往返测试。

## 约定

- 分层：`ui → services → ports ← adapters`；`core` 不依赖上层；只有 `main.lua` 与 `kovelia/worker_bootstrap.lua` 可以引用 `kovelia.adapters.*`。`check-lua.py` 强制执行。
- FFI 自定义结构体一律用 `kvl_` 前缀；参数含私有类型的 C 函数用 `__asm__` 符号重定向声明为 `kvl_*`，避免与同装的 ESJReader 冲突。

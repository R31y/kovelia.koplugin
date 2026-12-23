# 开发与验证

## 环境和目录

Windows 仓库为 `E:/aigent/novelia.koplugin`，分支为 `refactor/v2`。下列命令在 Ubuntu-24.04 的 WSL 用户 `esjdev` 下从仓库根目录执行。用 Git Bash 调用 WSL 时，命令前加 `MSYS_NO_PATHCONV=1 wsl.exe -d Ubuntu-24.04 -u esjdev --`。使用脚本传递含变量的命令。

- `versions.lock` 记录插件、KOReader 和站点契约版本。默认运行时为 `/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader`。脚本支持 `KOREADER_DIR` 时可指定同版本副本。保持宿主只读。
- 需要 Python 3.11 以上、LuaJIT、luacheck、Xvfb、Java 与 EPUBCheck。设备端无需安装 Python。原生测试使用独立的 `.work/` 或临时目录，不复用日常阅读环境。
- `kovelia/core/` 提供宿主与基础能力，移植记录见 `kovelia/core/UPSTREAM.md`。依赖方向为 `ui → services → ports ← adapters`，领域规则位于 `kovelia/domain/`。只有 `main.lua` 和 `kovelia/worker_bootstrap.lua` 可装配适配器。FFI 私有类型使用 `kvl_` 前缀，含私有参数的 C 函数使用 `__asm__` 符号重定向。
- `docs/v0.1/` 保留旧设计与验证记录。`docs/capabilities.json` 记录已验证的网站能力。日常测试只运行回环服务器上的写入契约，避免操作真实账号。

## 启动模拟器

Windows PowerShell 可用 `./scripts/start-emulator.ps1`，WSL 可用 `bash scripts/run-emulator.sh`。默认使用 `.work/emulator`，分辨率为 1264×1680，DPI 为 300。可设置 `EMULATE_READER_W`、`EMULATE_READER_H`、`EMULATE_READER_DPI`。开发模拟器使用真实站点，切勿共享会话或提交数据目录。用界面退出自己的模拟器。

## 单项验证

规划包、实测图片和大卷样本位于仓库外。以下命令共用变量，测试产生的证据单独保存。

```bash
plan=/mnt/e/aigent/ebooks/novelia/refactor-v2
bench=$plan/benchmarks
covers=$plan/design/data/covers
esj=/mnt/e/aigent/esjzone.koplugin
mkdir -p .work
out=$(mktemp -d "$PWD/.work/check-XXXXXXXX")
python3 scripts/check-lua.py
KOVELIA_COVER_SAMPLE=$covers/10.jpg bash scripts/test-unit.sh
python3 scripts/test-write-probe.py
bash scripts/test-koreader.sh load
for order in esj-first kvl-first; do
    KVL_ORDER=$order ESJ_SOURCE_DIR=$esj bash scripts/test-koreader.sh load
done
for suite in ui-foundation ui-shelf ui-discover ui-search ui-detail ui-toc-download ui-comments-settings ui-reader-menu; do
    bash scripts/test-koreader.sh "$suite" || exit 1
done
for row in '600 800 167' '1264 1680 300' '1986 2648 300'; do
    read -r w h dpi <<< "$row"
    EMULATE_READER_W=$w EMULATE_READER_H=$h EMULATE_READER_DPI=$dpi \
        KOVELIA_SHOT_DIR=$out/${w}x${h} KOVELIA_RESULT_FILE=$out/audit-${w}x${h}.json \
        bash scripts/test-koreader.sh ui-audit || exit 1
done
KOVELIA_SUITE_TIMEOUT=1000 KOVELIA_P7_IDLE_SECONDS=600 bash scripts/test-koreader.sh worker-bus
KOVELIA_SUITE_TIMEOUT=300 bash scripts/test-koreader.sh sync
KOVELIA_SUITE_TIMEOUT=600 KOVELIA_P4_SAMPLE=$HOME/kovelia-bench/wenku-64mib.epub bash scripts/test-koreader.sh publish
KOVELIA_SUITE_TIMEOUT=600 bash scripts/test-koreader.sh reader
for order in esj-first kvl-first; do
    KOVELIA_SUITE_TIMEOUT=600 KVL_ORDER=$order ESJ_SOURCE_DIR=$esj bash scripts/test-koreader.sh reader
done
KOVELIA_SUITE_TIMEOUT=200 bash scripts/test-koreader.sh coldopen
KOVELIA_SUITE_TIMEOUT=300 bash scripts/test-koreader.sh restart
baseline=$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["median_increase_kib"])' "$bench/results/v01-covers-group.json")
KOVELIA_SUITE_TIMEOUT=300 KOVELIA_PSS_SAMPLER=$bench/stage4/pss_sampler.py \
    KOVELIA_COVER_DIR=$covers KOVELIA_V01_COVER_INCREASE_KIB=$baseline bash scripts/test-koreader.sh covers
```

单元测试使用实际 SQLite 和原生库，禁止 Mock。每次行为修复应在独立副本上用修复前的实现运行新测试，核实失败原因，再用修复后的代码运行。不要降低验收门槛。

## 性能与报告

先归档上批结果、日志、截图和报告。`bash "$bench/stage5/ui.sh"` 会重写三档 UI 测量，使用真实 Worker 上报的原图解码尝试次数。独立测试会使旧批次清单与当前结果不再匹配。`python3 "$bench/stage5/test_reporting.py"` 在临时目录重放，需要齐全的结果、基线和三档截图。

计划执行累计验收时，在干净提交上运行 `bash "$bench/stage5/gates.sh"`，将标准输出保存为 `benchmarks/logs/stage5-gates.out`。它包含早期阶段的基准、P8 对照、E7 和站点只读测试。查看每项退出码及最终报告，使用 `python3 "$bench/stage5/report.py" "$bench" "$PWD" --verify` 复核同一批次。保留所有失败的原始日志。

## 打包与发布

1. 同步修改 `_meta.lua` 和 `versions.lock`，更新中文 README、CHANGELOG 和第三方声明。检查 `scripts/package.py` 白名单和契约测试。
2. 在相同环境连续构建两次，核对摘要、实际安装和包内容。

```bash
python3 scripts/package.py
version=$(sed -n 's/^plugin=//p' versions.lock)
zip=dist/kovelia-$version.zip
first=$(sha256sum "$zip")
python3 scripts/package.py
test "$first" = "$(sha256sum "$zip")"
python3 scripts/test-installed-package.py
python3 -m unittest spec.contract.test_package
```

3. 按规划包 `stage6/device-acceptance.md` 记录真机结果。发布候选版须注明未完成项。正式版需重新确定版本、构建并验收，不能仅改 ZIP 文件名。
4. 依据 `stage6/release-checklist.md` 逐步确认仓库操作、提交和标签。上传与验证结果一致的 ZIP 和 `.zip.sha256`，发布说明使用已审定的草稿。

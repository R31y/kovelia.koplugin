# 开发与验证

## 环境

- Windows 工作目录：`E:\aigent\novelia.koplugin`。
- WSL：`Ubuntu-24.04`，用户 `esjdev`。
- 已有运行时：`/opt/esjzone-dev/koreader-v2026.07.1/lib/koreader`；可用 `KOREADER_DIR` 指向另一兼容运行时。
- 所有 profile、合成数据与真实探针下载只写入本工程 `.work/`；不使用 ESJ 的 profile 或数据。

设备运行插件不需要开发环境中的 Python 或 Node。

## 启动

Windows PowerShell：

```powershell
& E:\aigent\novelia.koplugin\scripts\start-emulator.ps1
```

启动独立的 `.work/emulator`，默认 1264×1680、300 dpi。在工具菜单打开 NoveliaReader。插件的账号、文件与断点位于该 profile 的 `novelia/` 子目录。脚本拒绝覆盖没有项目标记的 profile。

## 测试

在 WSL 的项目目录运行：

```sh
python3 scripts/check-lua.py
bash scripts/test-unit.sh
python3 scripts/test-contract.py --native
bash scripts/test-koreader.sh integration
bash scripts/test-koreader.sh catalog
bash scripts/test-koreader.sh settings
bash scripts/test-koreader.sh search-filters
bash scripts/test-koreader.sh pagination
bash scripts/test-koreader.sh downloads
bash scripts/test-koreader.sh mine
bash scripts/test-koreader.sh detail
bash scripts/test-koreader.sh gallery
```

`gallery` 用合成数据依次渲染全部页面并保存截图到对应 `.work/native-gallery-*`，用于界面验收；设置 `NOVELIA_GALLERY_COVER` 为一张本地图片路径可显示文库封面。

`test-contract.py` 启动只监听 loopback 的临时合成服务，验证真实 Lua HTTP/TLS 适配边界、登录/刷新、取消和下载文件处理。`--native` 再运行真实 PluginLoader、点击、搜索、收藏、两类 ReaderUI、预加载和边界流程。

`settings` 使用独立合成 profile 验证译源勾选与编号、重排、空选择保护、取消/返回、保存重载、四种语言的段落顺序及写入失败回滚，不联网或使用模拟器的日常设置。

`search-filters` 使用延迟返回的合成结果，验证默认网络小说、原生输入提交后关闭输入框、表单与结果页筛选、来源多选、两类分级独立、九本封面网格、草稿/返回、空关键词、准确请求参数、分页和范围切换；同时验证搜索历史重放、独立删除、关闭重开和空状态。搜索表单标题／顶部搜索入口移除、未选来源时禁用输入提交，以及来源勾选前后的文字坐标、按钮宽度与字号也有断言。测试只使用独立 profile，不联网或修改日常设置；实际 HTTP 参数另由 `test-contract.py` 验证。

`pagination` 延迟返回列表页，验证首次加载、换页等待、请求失败／重试和刷新时的页码，以及总页数更新、快速连点保护、切换集合后的总数重置、简化标题和右上角刷新。

`downloads` 在独立 profile 创建合成下载文件与标注，真实点击验证管理入口、整本选择与展开分离、章节部分勾选、跨页选择、全选／取消、删除确认／取消、同章多版本、同 ID 跨来源隔离、进度与标注保留，以及删除后的空状态和书架更新。该测试禁止联网，不读取或删除日常模拟器的书籍。单元测试另覆盖删除失败的部分提交与越界路径拒绝。

模拟目标屏幕尺寸：

```sh
EMULATE_READER_W=1264 EMULATE_READER_H=1680 EMULATE_READER_DPI=300 python3 scripts/test-contract.py --native
EMULATE_READER_W=1264 EMULATE_READER_H=1680 EMULATE_READER_DPI=300 bash scripts/test-koreader.sh search-filters
```

`mine` 与 `detail` 原生回归分别覆盖书架交互、账号入口及完整详情／评论／作者搜索；使用上述尺寸环境变量可复验大屏布局。所有合成数据写入独立 `.work/native-*`，不改日常模拟器账号或下载。

## 少量真实站点探针

```sh
bash scripts/live-probe.sh
# 使用上一个命令打印的真实输出目录：
NOVELIA_LIVE_DIR=/绝对路径/.work/live-时间编号 bash scripts/test-koreader.sh live-reader
bash scripts/test-koreader.sh live-home
```

探针只读取小页列表、一个网络章节和一个已知普通文库卷。`live-reader` 对已经下载的两类文件禁用网络，验证原生目录和精确恢复。不要反复批量运行或扫描全站。

## 真实账号重验（用户已选择稍后执行）

可直接在插件 **我的 → 设置 → 登录 Novelia** 中输入用户名和密码。也可使用本机终端：

```powershell
wsl.exe -d Ubuntu-24.04 -u esjdev -- python3 /mnt/e/aigent/novelia.koplugin/scripts/account-probe.py
```

用户名由终端读取，密码使用隐藏输入；凭据仅通过匿名 stdin 管道交给 Lua，不进入命令参数、环境变量、文件或 Git。脚本只输出各读取步骤的布尔状态/错误码，不输出账号标识、token、Cookie、收藏名称或正文；不修改收藏和网站历史。

## 打包

```sh
python3 scripts/package.py
python3 -m unittest discover -s spec/contract -p 'test_*.py'
python3 scripts/test-installed-package.py
```

安装包只包含根入口、运行时 Lua、README、许可证、版本锁、能力表及验证/开发说明；开发脚本和测试代码留在源码工程。打包验证使用新建目录，验证 SHA256、路径与凭据排除，再从实际 ZIP 加载插件。

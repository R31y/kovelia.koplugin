<div align="center">

# Kovelia

**在 Kindle 墨水屏上读轻小说机翻网的 KOReader 插件**

网络小说 · 文库 · 中日对照 · 离线下载 · 进度同步

[![Version](https://img.shields.io/badge/Version-2.0.0--rc.2-orange)](CHANGELOG.md)
[![KOReader](https://img.shields.io/badge/KOReader-v2026.07.1-black)](https://github.com/koreader/koreader/releases/tag/v2026.07.1)
[![Kindle](https://img.shields.io/badge/Kindle-Paperwhite%20%7C%20Scribe-555)](#快速开始)
[![License](https://img.shields.io/badge/License-AGPL--3.0-blue)](LICENSE)

[屏幕截图](#屏幕截图) · [功能一览](#功能一览) · [快速开始](#快速开始) · [使用提示](#使用提示) · [已知限制](#已知限制) · [文档](#文档)

</div>

## 屏幕截图

<table>
  <tr>
    <td width="50%"><img src="docs/images/shelf.png" alt="书架页：继续阅读大卡，以及每本书读到第几话"></td>
    <td width="50%"><img src="docs/images/discover.png" alt="发现页：网络小说双列卡片，写着分数、话数、书名与标签"></td>
  </tr>
  <tr>
    <td align="center"><b>书架</b><br>接着上次读 · 每本读到哪里</td>
    <td align="center"><b>发现</b><br>六个来源 · 分数、话数与标签</td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/images/detail.png" alt="作品详情页：从网站记录的第 514 话继续读，附近的目录与简介"></td>
    <td width="50%"><img src="docs/images/reader.png" alt="阅读页：中文与日文逐段对照，下方是阅读面板"></td>
  </tr>
  <tr>
    <td align="center"><b>作品详情</b><br>从网站记录的那一话接着读</td>
    <td align="center"><b>阅读</b><br>中日逐段对照 · 点屏幕下方打开面板</td>
  </tr>
  <tr>
    <td width="50%"><img src="docs/images/wenku.png" alt="文库页：每屏八张封面"></td>
    <td width="50%"><img src="docs/images/ranking.png" alt="排行页：名次、积分、话数与完结标记"></td>
  </tr>
  <tr>
    <td align="center"><b>文库</b><br>封面网格 · 按卷下载</td>
    <td align="center"><b>排行</b><br>成为小说家吧与 Kakuyomu 的榜单</td>
  </tr>
</table>

## 功能一览

### 找书

- **发现**分网络小说、文库和排行。网络小说来自 Kakuyomu、成为小说家吧、Novelup、Hameln、Pixiv 和 Alphapolis，可以按来源、类型、分级、译文和排序筛选。
- **书架**分在读、追更、收藏和已下载，每本都写着读到第几话、有没有新章。
- **搜索**可在网络小说和文库之间切换，两套筛选分别保存。
- **标签**可以直接点：先找同类作品，再加选其他标签缩小范围。
- **长按**一本书，可以继续阅读、看目录、下载。

### 阅读

- 四种显示方式：中文、中文 + 日文对照、日文 + 中文对照、日文原文。译源可选 Sakura、GPT、有道和百度，并设定优先顺序。
- 正文交给 KOReader 排版，查词、标注、字体和翻页设置照常使用。
- 翻过一话的末尾直接进入下一话，后面 1～2 话会提前准备好，也可以关闭。
- 点屏幕下方打开阅读面板：换话、看目录、切换语言、调排版、回书架。
- 关闭书籍后，回到打开它的那一页。

### 下载与离线

- 网络小说可按范围、分卷或自选章节下载，选一段时点首尾两话即可；文库按卷下载。
- 下载在后台进行，期间可以继续阅读。断网时暂停，联网后继续；手动暂停的任务不会自己恢复。
- 章节很多时自动分成多个 EPUB：Paperwhite 每份最多 128 话，Scribe 256 话。
- 更新已下载的内容时，有标注的旧版本会保留。

### 同步

- 登录后，网络小说读到第几话会同步到网站，收藏也可以在插件里加入、移动和取消。
- 在网站上读过、这台设备上还没读过的书，从网站记录的那一话接着读。
- 两边进度不一致时由你选择，不会自动覆盖。断网期间的记录会留到联网后发送。

### 为墨水屏优化

- 列表翻页只刷新内容区；没有图片的页面不做抖动处理，文字更清晰。
- 网络和图片处理在一个后台进程中进行，空闲 60 秒后自动退出。
- 封面缩小并转成灰度后缓存，上限 32 MiB。

### 存储与隐私

- 密码只在登录时使用一次，不会保存在设备上。
- 各账号的记录、缓存和下载分开存放，游客也有自己的空间。
- 在「我的」里分项查看和清理封面缓存、页面缓存、提前下载的章节和已下载的书。有标注或正在读的文件不会被清掉。

## 快速开始

需要已安装 KOReader 的 Kindle。支持的版本是 KOReader `v2026.07.1`，其他版本和设备没有测试过。

1. 下载 `kovelia-2.0.0-rc.2.zip` 并解压，得到 `kovelia.koplugin` 文件夹。
2. 退出 KOReader，用 USB 连接 Kindle。
3. 把整个文件夹复制到 `koreader/plugins/`，确认存在 `koreader/plugins/kovelia.koplugin/main.lua`，中间没有多套一层目录。
4. 弹出设备，启动 KOReader，打开「工具 → 更多工具 → Kovelia」。

想同步进度和收藏，在「我的」里登录轻小说机翻网账号。

<details>
<summary><b>从 NoveliaReader v0.1.0 过来</b></summary>

两个插件可以同时安装，各有自己的菜单和数据。Kovelia 不会迁移旧插件的登录信息、进度、下载或标注，需要重新登录和下载。旧书和标注仍可用 NoveliaReader 打开；不再需要时，退出 KOReader 后删除 `plugins/novelia.koplugin/`。

用过早期 Kovelia 开发版的，请先备份并移走旧的 `kovelia/` 数据目录，本版不能读取开发版的数据。

</details>

<details>
<summary><b>卸载</b></summary>

1. 先在「我的 → 同步状态」确认没有待发送的记录，再备份需要的书籍、书签和标注。
2. 退出 KOReader，删除 `plugins/kovelia.koplugin/`。
3. 想一并清除数据，再删除 KOReader 数据目录下的 `kovelia/` 和 `cache/kovelia-staging/`。下载的书和未同步的记录会一起删掉。

</details>

## 使用提示

- **手势**：在 KOReader 的「手势管理」里，可以绑定「Kovelia：打开」「阅读面板」「目录」「切换语言」「上一话」「下一话」。
- **排版菜单**：从屏幕下方向上滑，打开的仍是 KOReader 自己的排版菜单。
- **出门前**：先切到飞行模式，试开一下准备读的章节。
- **数据目录**：KOReader 数据目录下的 `kovelia/` 含有登录会话，不要公开或分享。

## 已知限制

- 网站只记录网络小说读到第几话。章内位置、文库进度和标注只保存在本机。
- 换译源或更新书籍后排版会变化，可能要重新找一下位置。
- 列表里的分数在列表显示后逐本补上；Pixiv 作品没有分数。
- Kakuyomu 的排行有时没有内容，这是网站返回了空榜单。
- 使用自定义数据路径或符号链接时，文件识别和标注恢复可能受影响。

## 文档

| 主题 | 文档 |
| --- | --- |
| 版本变化 | [CHANGELOG.md](CHANGELOG.md) |
| 开发环境、测试与打包 | [development.md](docs/development.md) |
| 已验证的网站功能 | [capabilities.json](docs/capabilities.json) |
| 第三方代码与许可 | [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) |

## 致谢

- [KOReader](https://github.com/koreader/koreader)：阅读引擎、界面组件与随附的 C 库。
- [轻小说机翻网](https://n.novelia.cc/)：作品目录、译文与文库资源。

## 许可证

本项目基于 [GNU Affero General Public License v3.0](LICENSE) 发布。

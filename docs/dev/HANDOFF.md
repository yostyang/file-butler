# 文件管家（File Butler）接力开发交接文档

> 最后更新：2026-12-17  
> 仓库地址：https://github.com/yostyang/file-butler  
> 本地工作目录：`/Users/yost/yostyang/yost-dev-soft/file-butler`（分支：`main`）  
> 已发布最新版本：`v1.0.1`（commit `7bee214`）  
> 当前待发布版本：`v1.1.0`（纯本地文件内容搜索 `⇧⌘F`、`⌘E` 最近访问文件夹快跳、Git 状态弹窗一键过滤「只看当前目录已修改文件」）

---

## 一、核心开发红线（接力时必须严格遵守）

1. **纯原生零第三方依赖**
   - 仅使用 Swift 5 + SwiftUI + AppKit + macOS 系统框架（`Foundation`、`DiskArbitration`、`QuickLookThumbnailing`、`AVFoundation`、`ImageIO`、`CryptoKit`、`SQLite3`、`CoreServices`）及系统内置 CLI（`/usr/bin/git`、`/usr/bin/unzip`、`/usr/bin/tar`、`/usr/bin/zip`、`/usr/bin/ditto`）。
   - 最低系统版本：macOS 13.0，产物为 Universal 二进制（`arm64` + `x86_64`）。
2. **CPU 与内存尽量贴近 macOS 访达**
   - **零后台轮询**：所有刷新均为事件驱动（`FSEvents` 文件级监听、`DiskArbitration` 磁盘挂载/卸载回调、`NSWorkspace` 通知）；Git 状态探测仅在 `.git` 仓库内以 `1.5s` 尾随防抖低优先级执行，超过 `500ms` 自动中止并降级直读 `.git/HEAD`。
   - **禁用重量级运行时**：Markdown/代码/表格预览均用原生 AppKit/SwiftUI，严禁引入 `WKWebView`。
   - **后台任务必须可取消且限流**：目录扫描、搜索、缩略图、文件夹大小计算、Git 状态探测都需支持取消、条目/时间上限，滚出可视区或关闭面板立即取消。
3. **数据安全第一（可撤销底线）**
   - 所有常规删除、同步覆盖旧文件、空间分析清理均走 `FileManager.trashItem` 移入废纸篓，并记入 `AppState.undoStack`（上限 50 步，支持 `⌘Z` / `⌥⌘Z` 撤销与 `⇧⌘Z` / `⌥⇧⌘Z` 重做）。
   - 仅在废纸篓内部右键提供带二次确认的「立即删除…」与「清倒废纸篓…」。
4. **固定发布流程，绝不放宽测试门槛**
   - 顺序：**完整测试通过（`./test.sh`）→ 编译正式版并安装到 `/Applications/文件管家.app` → 用户人工验收 → 更新文档并 `git commit` → 执行 `./release.sh <版本号> "<说明>"` 发布**。
   - 严禁放宽主线程阻塞阈值（`< 50ms`）或 Golden 截图像素误差阈值（`<= 0.5%`）。

---

## 二、当前精确状态（`v1.0.1` 已发布 / `v1.1.0` 开发完成待发布）

**最近一次完整发布基线（`v1.0.1`，commit `7bee214`）**：
- 文件操作自测：**186 通过，0 失败**（`v1.1.0` 新增 5 项，总计 191 项）
- 界面与 `< 50ms` 阻塞测试：**264 通过，0 失败**
- Golden 基准截图对比：**19 通过，0 失败**
- GitHub Release：`v1.0.1` 已附带独立 `SHA256SUMS` 校验文件；`build.sh` 自动兼容 macOS 27 Beta CLT SDK 回退；`packaging/homebrew/file-butler.rb` 已就绪。

### `v1.1.0` 核心改动清单
1. **纯本地文件内容搜索（`⇧⌘F` · `ContentSearch.swift`）**：流式扫描当前目录文本文件，自动跳过二进制（扩展名 + 前 4KB NUL 字节检测）与 `.git`/`node_modules`/`.build`/`DerivedData` 等缓存目录；支持区分大小写（`Aa`）、全词匹配、扩展名过滤、包含隐藏文件、严格 `CancelToken` 取消与 4MB/200 文件上限，命中结果提供行号上下文高亮预览与一键定位/用编辑器打开。
2. **最近访问文件夹快跳（`⌘E` · `Palette.swift` / `Model.swift`）**：`AppState.recents` 上限提至 30 条（侧边栏保持 15 条）；`PaletteModel.Mode.recentFolders` 聚合最近访问、置顶文件夹与收藏，零磁盘 IO、支持中文拼音模糊直达及 `↩` 当前栏 / `⌘↩` 新标签页 / `⌥↩` 另一栏打开。
3. **Git 状态弹窗一键过滤「只看当前目录已修改文件」（`TabModel.swift` / `Views.swift`）**：复用内存 `TabChrome.gitInfo`（零新子进程），切换目录或 Git 状态降级/关闭时自动复位；状态栏胶囊旁展示「仅变更 ×」快捷清除，亦可在 `⌘K` 命令面板切换。

---

## 三、代码模块地图

| 文件 | 职责 |
| :--- | :--- |
| [App.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/App.swift) | App 入口、主窗口 Scene、顶部菜单栏与全局快捷键 |
| [Model.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Model.swift) | `AppState` 全局状态、卷监听（`DiskArbitration` + `/Volumes` `FSEvents`）、并发分目标队列、废纸篓快队列、外部终端/代码编辑器打开、置顶文件夹、保存布局、撤销/重做栈 |
| [TabModel.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/TabModel.swift) | 单标签页状态、`FSEvents` 刷新、排序/分组惰性缓存、Spotlight/searchfs 检索、`PaneModel`（含 `closedTabs`）、`OpStatus`、`TabChrome`（含 `gitInfo`） |
| [GitStatus.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/GitStatus.swift) | 轻量 Git 仓库探测与状态解析引擎（`.git` 向上探测、porcelain v1 解析、500ms 超时降级直读 `.git/HEAD`、`1.5s` 尾随防抖调度器） |
| [FileOps.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/FileOps.swift) | 底层文件操作（目录读取、合并废纸篓读取、拷贝/移动/废纸篓、撤销与逆操作 `undoWithInverse`、单目录/跨目录 ZIP、新建文件模板） |
| [Transfer.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Transfer.swift) / [Progress.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Progress.swift) | 访达式进度窗口、字节流进度、`OpCenter` 多任务并发队列面板 |
| [Views.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Views.swift) | 主布局、`CompactToolbarActions`、`SearchBox` + `SearchToolbarAnchor`、侧边栏（2×2 置顶磁贴/废纸篓/卷进度条/底部工作区条）、`TabBar`、`PathBar`（含 `>` 同级下拉）、状态栏与「操作足迹」 |
| [FileTable.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/FileTable.swift) | AppKit `NSTableView` 列表视图、`DrawCell` 直接绘制（含封面缩略图与可选文件夹大小占比条）、`FolderSizeCache` 串行限流缓存 |
| [IconCollection.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/IconCollection.swift) | AppKit `NSCollectionView` 图标视图 |
| [Browse.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Browse.swift) | `ThumbCache`（QL + AVAssetImageGenerator/ImageIO 兜底）、分栏视图（拖拽调宽与双击自适应最长文件名）、画廊视图、右侧 `PreviewPanel`（含双文本文件 Diff 分流） |
| [Media.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Media.swift) / [RichPreview.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/RichPreview.swift) | 音视频不自动播放预览、快速旋转、代码高亮、Markdown 排版/编辑、CSV/TSV、SQLite 只读表浏览、双文件 `CollectionDifference` Diff、ZIP/TAR 免解压与单文件安全提取 |
| [DirSync.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/DirSync.swift) | `⌥⌘D` 双栏目录对比引擎与安全同步弹窗（NFC 归一化 + 2s 容差 + 可选 SHA-256 + 废纸篓单步撤销） |
| [SizeAnalysis.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/SizeAnalysis.swift) | `⌥⌘S` 空间分析（旭日图、按类型占比、AI/开发缓存专项识别、两阶段 SHA-256 重复文件清理） |
| [Shelf.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Shelf.swift) | 底栏文件架 + 置顶迷你浮窗（`FloatingShelfController` `NSPanel`）+ 批量重命名 / 跨目录打包 ZIP |
| [BatchRename.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/BatchRename.swift) / [ImageTools.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/ImageTools.swift) | 两步安全批量重命名面板、图片批量转格式/缩放/翻转 |
| [Search.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Search.swift) / [FastSearch.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/FastSearch.swift) / [ContentSearch.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/ContentSearch.swift) / [Palette.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Palette.swift) | `PinyinMatcher`、自然语言条件解析、多条件搜索、`searchfs(2)` 全盘极速搜、`⇧⌘F` 纯本地文件内容搜索、`⌘K` 命令面板与 `⌘E` 最近目录快跳 |
| [Menus.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Menus.swift) / [Controller.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Controller.swift) / [Settings.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Settings.swift) | 右键菜单统一描述（含废纸篓专属菜单）、键盘/QuickLook 控制器、`UserDefaults` 集中管理 |
| `SelfTest*.swift` / `UITest*.swift` | 文件操作自测（`--selftest`）、进程内真实 UI 与主线程 `< 50ms` 测试（`--uitest`）、Golden 像素比对（`--compare`） |

---

## 四、构建、签名与避坑指南（重要）

1. **新增 `.swift` 文件时必须同步更新两处**：
   - [Package.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/Package.swift) 的 `sources` 列表
   - [build.sh](file:///Users/yost/yostyang/yost-dev-soft/file-butler/build.sh) 的 `APP_SRC`（测试文件放在 `TEST_SRC`，正式构建不编入测试代码）
2. **本地固定签名证书（勿破坏）**：
   - `build.sh` 会自动解锁 `$HOME/.filebutler-signing/signing.keychain-db` 并用 `FileButler Local Signing`（SHA-1 `f84b9654f42df2c8bfdd75f7eaf123a7525d060c`）签名，保证用户更新后不丢失 macOS「完全磁盘访问权限」。
3. **避免触发主线程 `< 50ms` 回归**：
   - 切勿在 `AppState` 上新增高频 `@Published` 状态（如 `undoTick` 放在 `OpStatus`，工具栏状态放在 `TabChrome`），避免 2000+ 文件批量操作时整窗重绘超过 50ms。
   - 切勿在后台线程调用 `DispatchQueue.main.sync`（模态对话框或嵌套 runloop 期间会死锁/阻塞）。
4. **避免破坏 19 张 Golden 截图（`Tests/golden/*.png`）**：
   - 基准图覆盖：`pb-*.png`（12 张 `PathBar`）、`pane-list.png`、`list-view.png`、`dark-pane-list.png`、`pane-column.png`、`dark-pane-icon.png`、`light-pane-icon.png`、`video-preview.png`。
   - `PathBar` 保持像素外观纯洁；`FileTable` 文件夹大小计算默认关闭（`Settings.calcFolderSizes == false`）；`ColumnBrowser` 分隔线热区使用 0 布局占位的 `.overlay`；`extractVideoFrame` 必须先采样 `CMTime.zero` 再回退 `0.5s`。
5. **右键菜单断言约束**：
   - [SelfTest.swift](file:///Users/yost/yostyang/yost-dev-soft/file-butler/SelfTest.swift) 严格校验普通空文件夹的一级右键菜单顺序与访达一致；新增文件管家专属右键操作请一律放进 `文件管家▸` 子菜单。
6. **命令行常用验证指令**：
   ```bash
   cd /Users/yost/yostyang/yost-dev-soft/file-butler
   ./test.sh --selftest-only      # 快速编译测试版 + 运行 186 项文件操作自测
   FB_REQUIRE_SIGNING=1 ./test.sh # 完整 4 步测试（含签名验证 + 264 项界面测试 + 19 张 Golden 截图）
   NODMG=1 ./build.sh             # 仅编译正式版 build/文件管家.app（不含测试代码）
   ```

---

## 五、后续 `v1.2+` 规划路线图

1. **Homebrew Tap 落地**：创建 `yostyang/homebrew-tap` 仓库并推送 `packaging/homebrew/file-butler.rb`（填入最新 Release 的真实 `SHA256SUMS`）。
2. **`v1.2.0` 差异化大方向（按需二选一）**：
   - **方向 A**：原生网络卷连接管理器（SMB / WebDAV 收藏、钥匙串凭据、一键挂载/卸载与断线保护）。
   - **方向 B**：预览式本地智能整理规则（下载目录/相机素材按日期与类型一键归档，全部走撤销栈）。

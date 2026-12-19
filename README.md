# 墨海 Mohai

开源阅读（Legado）在 iOS 上的原生替代品。Swift 6 + SwiftUI，Deployment Target iOS 18，
iOS 26/27 启用真实 Liquid Glass，低版本 `.ultraThinMaterial` 兜底。SwiftData 本地持久化，
无后端。

> 墨海不内置、不分发任何书源或书库。内容来自用户自行导入的第三方书源，版权归原作者。

## 功能

- 三个 Tab：书架（网格/列表、置顶、长按菜单：换源/缓存全本/移除）、发现（多源并发
  流式搜索、同书合并、详情页加入书架）、我的（书源管理、数据搬运、外观、关于）
- 书源管理：导入（JSON 文件 / URL / 剪贴板，支持批量）、启用/禁用、拖拽排序、删除；
  导入时做兼容性检查，部分兼容的源带逐条报告；书源详情含单源调试与登录（WKWebView
  拿 Cookie 持久化）
- 阅读页：仿真/覆盖/滚动三种翻页均可跨章，TextKit 真分页，玻璃胶囊菜单，设置抽屉
  实时生效，繁简转换、自定义字体、长按高亮/批注/生成净化规则，目录卷分组/搜索/
  百分比跳转，进度恢复，后 3 章预加载
- 数据搬运：导入 Legado ZIP 备份（预览/失败清单/合并或覆盖）、导出 Legado 格式 ZIP、
  WebDAV 手动+每日自动备份与历史恢复、iCloud 书架进度增量同步（冲突提示）、迁移检查页

## 书源引擎（已实现）

`Mohai/Engine/`：LegadoEngine + RuleParser + HTMLDOM + JSEngine。

已支持：

- 定位符 `class.` / `id.` / `tag.` / `text.` / `children`、索引 `.0` / `.-1` /
  `[0:2]` / `[0,2]` / `[!0]`；取值 `@text` / `@html` / `@href` / `@src` /
  `@content` / `@ownText` 与通用属性
- `@css:` 子集（标签/类/id/属性选择器、后代/子选择器、`:nth-child` 等、逗号分组）
- `@json:` / 裸 `$` JSONPath 子集（`$.a.b`、下标、负下标、`[*]`、`$..title` 递归、
  `$.[*]`、数字键排序、裸键规则）
- `&&` 拼接、`||` 取首个非空、`##正则##替换` 净化、`{{key}}` / `{{page}}` /
  `{{$.field}}` 变量与内联模板 URL
- 相对 URL 按 bookSourceUrl 补全；自定义 header/UA；searchUrl 的 GET/POST 选项；
  搜索 → 详情 → 目录 → 正文链路，nextContentUrl 最多翻 3 页合并
- `@js:` / `<js>` 经 JavaScriptCore 执行，桥接 `java.ajax` / `ajaxAll` /
  `base64Encode` / `base64Decode` / `md5Encode` / `timeFormat` / `log`，注入
  `result` / `baseUrl` / `book` / `chapter` / `source`，支持 jsLib 预加载
- 多源 TaskGroup 并发搜索（上限可配、单源 15 秒超时、流式回调）、同书按书名+作者
  归一化合并
- 每字段独立容错：失败记 CompatibilityIssue 进兼容性报告，不抛断整条链路

还不支持（会标记「部分兼容」并写明原因，不静默失败）：

- `@xpath:`、`@put` / `@get`、JSONPath 过滤器 `[?(...)]`
- `java.get/post` 复杂 cookie 流程与加解密扩展等未桥接的 `java.*` API（报告里点名）
- 验证码、强 WebView 依赖的源；二维码 / `legado://` 深链导入

## 运行

1. 用带 iOS 26 SDK 的 Xcode 打开 `Mohai.xcodeproj`（Liquid Glass API 需要新 SDK 编译，
   运行时 iOS 18+ 均可，低版本自动材质兜底）
2. Signing & Capabilities 里选你自己的 Team（免费 Apple ID 即可真机调试）
3. Bundle ID 默认 `com.mohai.reader`，如冲突改成你自己的
4. Run

工程用 Xcode 同步文件夹（PBXFileSystemSynchronizedRootGroup），往 `Mohai/` 里加文件
会自动进工程，不用改 pbxproj。仓库带 GitHub Actions：push 后在 macOS 上跑单元测试并
产出未签名 IPA（Release + ipa 分支）。

示例数据只在 DEBUG 编译条件下写入，Release 包首次启动书架为空。

## 目录

```
Mohai/
├── App/          MohaiApp、RootView（三 Tab）
├── Features/     Bookshelf / Discover / Profile / Sources / Reader
├── Engine/       LegadoEngine、RuleParser、HTMLDOM、JSEngine、兼容性检查
├── Models/       SwiftData 模型（Source/Book/Chapter/Bookmark/Note/ReplaceRule/ReadingSession）
├── Theme/        主题配色、Liquid Glass 兼容层、动效
├── Components/   书封、空状态、玻璃 toast、三态容器
└── Data/         示例数据、数据搬运（ZIP/WebDAV/iCloud）
```

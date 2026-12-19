# 墨海 Mohai

开源阅读（Legado）在 iOS 上的原生替代品。Swift 6 + SwiftUI，Deployment Target iOS 18，
iOS 26/27 启用真实 Liquid Glass，低版本 `.ultraThinMaterial` 兜底。SwiftData 本地持久化，
无后端。

> 墨海不内置、不分发任何书源或书库。内容来自用户自行导入的第三方书源，版权归原作者。

## 第一版（当前）：UI 壳

- 三个 Tab：书架（网格/列表、置顶、长按菜单、空状态玻璃卡片）、发现（玻璃搜索框、
  按书源浏览、多源并发搜索骨架 + 假数据流式追加）、我的（统计概览、入口、外观、关于）
- 书源管理：列表、启用/禁用、拖拽排序、删除；导入（JSON 文件 / URL / 剪贴板，支持批量）；
  导入时做兼容性检查，部分兼容的源带逐条报告；书源详情含单源调试入口
- 阅读页：衬线正文、首行缩进、行距可调、6 套主题、底部浮动玻璃胶囊菜单
  （目录/亮度/字号/翻页，GlassEffectContainer 融合）、目录 sheet、字号/行距/主题设置
- 详情页：封面主色模糊背景 + 玻璃信息卡，zoom transition 从书封放大进入
- 本地假数据填充（6 本书、3 个示例书源、第一本带目录正文），首启自动写入 SwiftData

## 引擎（协议已留，下一版接入）

`Mohai/Engine/SourceEngine.swift`：

- `LegadoSource`：标准书源 JSON 字段（bookSourceUrl/Name/Group/Type、enabled、
  searchUrl、exploreUrl、header、loginUrl、jsLib、ruleSearch/ruleBookInfo/ruleToc/
  ruleContent/ruleExplore），原始 JSON 整存 SwiftData，导入导出不丢字段
- `SourceEngineProtocol`：search / explore / bookInfo / tableOfContents /
  chapterContent / debug，执行顺序与 Legado 一致
- `StubSourceEngine`：空实现，明确抛错不静默失败
- `CompatibilityChecker`：扫描 java.* / WebView / 验证码 / 加密规则，产出逐条报告
- `URLResolver`：相对路径补全、{{key}}/{{page}} 替换

下一版实现规则解析：class./id./tag./text./children 定位符与索引、@text/@html/@href/
@src/@content/@ownText、@css:/@json:/@xpath:/@js: 前缀、&&/||/{{ }}/##净化##/
@put/@get；@js 用 JavaScriptCore；URLSession + TaskGroup 多源并发、流式合并。

## 运行

1. 用带 iOS 26 SDK 的 Xcode 打开 `Mohai.xcodeproj`（Liquid Glass API 需要新 SDK 编译，
   运行时 iOS 18+ 均可，低版本自动材质兜底）
2. Signing & Capabilities 里选你自己的 Team（免费 Apple ID 即可真机调试）
3. Bundle ID 默认 `com.mohai.reader`，如冲突改成你自己的
4. Run

工程用 Xcode 同步文件夹（PBXFileSystemSynchronizedRootGroup），往 `Mohai/` 里加文件
会自动进工程，不用改 pbxproj。

## 目录

```
Mohai/
├── App/          MohaiApp、RootView（三 Tab）
├── Features/     Bookshelf / Discover / Profile / Sources / Reader
├── Engine/       SourceEngine 协议、兼容性检查、URL 补全
├── Models/       SwiftData 模型（Source/Book/Chapter/Bookmark/Note/ReplaceRule/ReadingSession）
├── Theme/        主题配色、Liquid Glass 兼容层、动效
├── Components/   书封、空状态、玻璃 toast、三态容器
└── Data/         假数据
```

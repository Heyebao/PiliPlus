# Heyebao/PiliPlus 文档中心

本目录维护 `Heyebao/PiliPlus` 分支（基于上游 [`bggRGjQaUbCoE/PiliPlus`](https://github.com/bggRGjQaUbCoE/PiliPlus)）的全部增强功能说明、架构设计、构建签名规范、Obtainium 维护手册与版本变更记录。

---

## 文档导航

| 文档 | 适用读者 | 核心内容 |
|---|---|---|
| [离线观看进度与三层备份架构](OFFLINE_WATCH_PROGRESS.md) | 开发者 / 进阶用户 | 本地 Hive 存储格式、B 站云端同步匹配算法、`62012`/`-404`/多分 P 边界分析、按需诊断、JSON v1 备份格式与 WebDAV 安全快照机制 |
| [Android 固定签名与 Obtainium 更新指南](ANDROID_SIGNING_AND_OBTAINIUM.md) | 维护者 / 手机端安装用户 | 独立包名 `com.example.piliplus.dev` 与原版共存说明、长期密钥库生成与备份、GitHub Actions 4 个 Secrets 配置、证书指纹校验与 Obtainium 覆盖升级排错 |
| [分支变更日志（Fork Changelog）](CHANGELOG_FORK.md) | 所有用户 | 从 `2.2.1-preview.3` 到 `2.2.3` 的完整迭代记录、实机测试结论、关键提交与已知限制 |

---

## 核心特性速览

1. **离线缓存观看进度管理（三层架构）**
   - **本地层（Hive）**：按 `account/<cid>/<mid>` 隔离账号进度，兼容旧版无账号键，支持多分 P 独立记忆、切集自动保存与看完标记（`-1`）。
   - **云端层（B 站观看历史）**：手动一键从 `/x/web-interface/history/cursor` 同步进度；提供精确 CID 匹配、缺 CID 时按分 P 序号安全补匹配、游标防死循环保护、无痕/暂停历史状态提示，以及未匹配项的**按需稿件状态检查**和**按标题精准补查老历史**。
   - **独立备份层（JSON / WebDAV / 全量数据包）**：解决 B 站云端历史对**多分 P（每稿仅留最后 1 P）**和**私密/下架视频（`62012`/`-404`）**的天然限制。支持离线缓存页直接导出/导入 JSON、WebDAV 独立文件安全合并快照，以及设置页全量 `.zip` 数据包归档。

2. **独立包名与可覆盖升级的 CI 发布流水线**
   - 使用独立包名 `com.example.piliplus.dev`（应用名 `PiliPlus dev`），与上游原版 `com.example.piliplus` 完全共存，**互不干扰原版离线缓存**。
   - CI 强制校验长期 Android 签名 Secrets 与 APK 证书 SHA-256 指纹，彻底杜绝临时签名导致的 Obtainium 无法覆盖安装问题。
   - `dev` 构建默认关闭启动时的上游自动更新弹窗，改由 Obtainium 统一跟踪本仓库 Releases。

# Heyebao/PiliPlus 分支变更日志

本日志记录自上游 `2.2.1`（`217fb54`）分叉以来，本仓库在离线观看进度、云端同步诊断、独立备份及 Android 发布工程方面的所有迭代与实机验证结果。

---

## 2.2.3（当前版本）

### 新增（Added）
- **版本化观看进度备份模块**（[`lib/services/download/watch_progress_backup.dart`](../lib/services/download/watch_progress_backup.dart)）：
  - 定义 `piliplus_watch_progress` v1 JSON 规范，支持导出/解析全量校验与基于 `DownloadWatchProgress.farther` 的非破坏性合并；
  - 离线缓存页右上角新增「观看进度备份」菜单（JSON 剪贴板/本地文件/文本导入导出 + WebDAV 备份/恢复）。
- **WebDAV 观看进度独立安全快照**（[`lib/pages/webdav/webdav.dart`](../lib/pages/webdav/webdav.dart)、[`lib/pages/webdav/view.dart`](../lib/pages/webdav/view.dart)）：
  - 使用独立跨平台文件 `piliplus_watch_progress.json`；
  - 上传前先读取并合并远端已有快照，防止多设备互相覆盖；
  - 取消“先删后传”，改为上传 `.tmp` 回读校验后再覆盖正式快照。
- **全量数据包归档兼容观看进度**（[`lib/utils/config_archive.dart`](../lib/utils/config_archive.dart)）：
  - 全量 `.zip` 导出新增 `watch_progress.json`，导入时采用合并策略，兼容不含该文件的旧版数据包。
- **未匹配项按需诊断（P2）**：
  - 新增轻量稿件状态探测 `VideoHttp.videoStatus()`，支持在同步结果弹窗内按 `aid` 去重手动检查未匹配稿件状态（明确区分 `62012` 私密、`-404` 下架、`62002` 不可见与正常可访问）；
  - 支持在同步结果弹窗内手动触发「补查老历史」，调用 `UserHttp.searchHistory()` 按标题检索并经由 `matchHistoryItems()` 严格校验后合并恢复。
- **完善仓库文档**：新增 [`docs/README.md`](README.md)、[`docs/OFFLINE_WATCH_PROGRESS.md`](OFFLINE_WATCH_PROGRESS.md)、[`docs/ANDROID_SIGNING_AND_OBTAINIUM.md`](ANDROID_SIGNING_AND_OBTAINIUM.md) 与本变更日志。

### 修复与优化（Changed / Fixed）
- **统一同步匹配引擎与端到端测试**（[`lib/services/download/history_scan.dart`](../lib/services/download/history_scan.dart)、[`lib/services/download/download_service.dart`](../lib/services/download/download_service.dart)）：
  - 抽出可单测的 `matchHistoryItems()` 与 `scanWatchHistoryPages()`，普通投稿完全交由 `matchPart()` 校验，移除重复且易与 `byPage` 冲突的 `_matchesWatchHistory()`；
  - 补齐覆盖多页 JSON 模拟响应、分 P 防串集、`searchHistory` 防误匹配与备份校验合并的完整自动化测试（[`test/services/download/watch_progress_test.dart`](../test/services/download/watch_progress_test.dart)）。
- **修复心跳上报诊断账号绑定**（[`lib/http/video.dart`](../lib/http/video.dart)）：
  - `VideoHttp.heartBeat()` 锁定请求发起时的 `Accounts.heartbeat` 实例；
  - 同步结果针对无痕模式与暂停观看历史场景明确提示「未向云端上报进度」。
- **加固 CI 发布与固定签名门禁**（[`.github/workflows/heyebao-preview.yml`](../.github/workflows/heyebao-preview.yml)）：
  - 拆分 `test` 与 `build`/`publish` 触发条件：普通提交到 `main` 自动跑 `flutter analyze` 与单测，发版改由 `workflow_dispatch` 或标签触发；
  - 缺失任一签名 Secret 或检测到 `Android Debug` 签名直接报错中断；
  - Release Notes 自动附带 APK 证书 SHA-256 与文件 SHA-256。
- **修正分支更新源与 dev 弹窗体验**（[`lib/build_config.dart`](../lib/build_config.dart)、[`lib/utils/update.dart`](../lib/utils/update.dart)）：
  - 默认源码链接与 Release API 指向 `Heyebao/PiliPlus`；
  - `dev` 构建（`pili.dev=true`）启动时不再弹出上游自动更新提示，交由 Obtainium 管理。

---

## 2.2.2-preview.5（`4d08d8a`）
- 修复同步结果明细弹窗组件库不兼容问题，改用 `material_ui` + `SmartDialog.show`。
- 构建脚本注入 `--dart-define` 版本元信息（`pili.name` / `pili.code` / `pili.time` / `pili.hash`），统一应用内与安装包版本号。
- **实机验证**：9 项自动化测试通过；实机确认未匹配的 2 条为《与奔跑在透明之夜的你》P1/P2，随后实机核查观看历史与全量 108 条缓存接口，证实 `62012` 私密稿件被 B 站 `history/cursor` 过滤。

## 2.2.2-preview.4（`b13ad32`）
- 新增 `lib/services/download/history_scan.dart`：分 P 安全匹配 `matchPart()`、游标状态诊断 `ScanStop` / `HistoryScan`。
- `LocalIntroController.playIndex()` 本地切集前增加进度持久化与心跳上报。
- `VideoHttp.heartBeat()` 增加按 `(account, cid)` 记录最近一次上报失败。
- 同步结果支持展示未匹配明细、CID 与分页停止原因。

## 2.2.1-preview.3（`68b8969` / `881b913`）
- 建立首个独立包名（`com.example.piliplus.dev`）ARM64 GitHub Actions 构建与预发行发布流水线，配置 Google Maven Central 镜像解决 429 限流。
- **实机验证**：通过 Obtainium 成功安装并与原版共存，原版 32 GB 缓存完整保留；验证单视频、1080P+、合集切集、多分 P 本地独立记忆与强制重启续播正常。

## 离线进度基础实现（`cbd4490`）
- 新增 `DownloadWatchProgress`（账号隔离键 `account/<cid>/<mid>` 与旧键兼容、看完语义 `-1`、`farther` 合并、删除缓存联动清理）。
- 支持在线播放和离线播放双向持久化本地进度，并新增离线缓存页云端历史同步入口。

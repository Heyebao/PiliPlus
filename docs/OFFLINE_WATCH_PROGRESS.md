# 离线观看进度与三层备份架构说明

本文档详细说明 `Heyebao/PiliPlus` 在离线缓存观看进度方面的**存储模型、云端同步匹配算法、B 站接口实测边界、按需诊断工具**以及**独立进度备份（JSON / WebDAV / ConfigArchive）**的设计与使用方式。

---

## 1. 为什么需要三层进度管理？

在实机测试（涵盖普通投稿、1080P+、合集、多分 P、已下架 `-404` 及私密 `62012` 视频，以及 32 GB / 108 条真实离线缓存盘点）中，我们验证了 B 站云端观看历史存在两个**服务端硬限制**：

1. **多分 P 聚合限制**：B 站 `GET /x/web-interface/history/cursor` 按稿件 `aid` 聚合记录。对于包含 12 P 的全集投稿，云端历史通常只保留**最后看过的那 1 个分 P**，此前看过但未看完的其他分 P 无法通过历史列表取回。
2. **私密/不可见稿件过滤**：
   - 稿件返回 `-404`（删除/下架）时，历史列表仍可能保留已有观看记录并允许匹配；
   - 稿件返回 `62012`（稿件仅 UP 主自己可见 / 私密）时，即使 `POST /x/click-interface/web/heartbeat` 返回 `code: 0`（心跳异步入队），`history/cursor` 在服务端依然会过滤掉该稿件，导致任何近期播放都无法从云端历史拉回。

因此，本分支采用**三层进度管理**分工协作：

```mermaid
flowchart LR
    A["第 1 层：本地 Hive 数据库<br/>(GStorage.watchProgress)"] <-->|播放/切集/暂停/完播实时写入| P["离线 & 在线播放器"]
    B["第 2 层：B 站云端观看历史<br/>(history/cursor & search)"] -->|手动同步 + 按需补查| A
    C["第 3 层：独立进度备份<br/>(本地 JSON / WebDAV / Zip)"] <-->|非破坏性合并导入导出| A
```

| 层级 | 负责场景 | 优势 | 局限 |
|---|---|---|---|
| **第 1 层：本地 Hive** | 日常离线/在线播放实时记忆（含多分 P、失效视频） | 毫秒级响应、完全离线、按账号和 CID 独立存储 | 卸载应用或换机时随应用私有目录清空 |
| **第 2 层：B 站云端** | 同步官网/PC/其他客户端看过的存活视频进度 | 跨生态自动打通 | 受 40 页扫描窗口、多分 P 单条聚合和 `62012` 过滤限制 |
| **第 3 层：独立备份** | 重装应用、换设备、多端同步多分 P 及失效视频进度 | **100% 保留每个分 P 与已失效视频进度**、跨平台通用 | 需手动触发备份/恢复（JSON 或 WebDAV） |

---

## 2. 本地存储模型与合并规则

核心代码：[`lib/services/download/watch_progress.dart`](../lib/services/download/watch_progress.dart)

### 2.1 Key 命名规范

存储在 Hive Box `watchProgress`（`Box<int>`）中，支持两种键格式：

- **新版账号隔离键**：`account/<cid>/<mid>`
  - `cid`：正整数，唯一标识一个分 P 或番剧分集；
  - `mid`：登录账号的 B 站 UID；未登录游客态记为 `0`（即 `account/<cid>/0`）。
- **旧版无账号遗留键**：`<cid>`（纯正整数字符串）
  - 读取时会自动与当前账号键做兼容合并；若旧值满足 `local >= duration - 400`，按“已看完”语义解释。

### 2.2 Value 语义与 `farther()` 合并规则

- `> 0`：播放位置（单位：**毫秒**），写入前会限制在 `[1, duration - 1]` 范围内，避免把普通定位误记为完成态。
- `-1`（`DownloadWatchProgress.completed`）：已看完标记。仅在播放器触发 `completed` 事件且位置满足 `reachedEnd(pos, duration)`（距离结尾不超过 `min(1000ms, duration ~/ 10)`）时写入。
- **合并函数 `DownloadWatchProgress.farther(a, b)`**：
  - 任意一方为 `-1`（已看完），结果保持 `-1`；
  - 否则取 `max(a ?? 0, b ?? 0)`（不倒退进度，防止云端较旧的缓存记录覆盖本地较新进度）。

> **已知行为提示（二刷场景）**：由于当前合并策略为“只进不退”，若某集已标记为“已看完（`-1`）”，重新从头播放时旧状态不会被自动覆盖。该场景将在后续版本通过显式的「从头重看」重置标记统一支持。

### 2.3 触发保存与上报的时机

- **离线/在线播放状态变化**：[`lib/plugin/pl_player/controller.dart`](../lib/plugin/pl_player/controller.dart) 在暂停、完播、切换数据源及销毁播放器时自动持久化本地进度；在线及已登录非无痕状态下按间隔调用 `VideoHttp.heartBeat`。
- **本地离线切集**：[`lib/pages/video/introduction/local/controller.dart`](../lib/pages/video/introduction/local/controller.dart) 的 `playIndex()` 在 `onReset()` 清空状态前，会先强制保存即将离开的上一集本地进度并触发一次心跳上报。

---

## 3. 云端观看历史同步引擎

核心代码：
- [`lib/services/download/history_scan.dart`](../lib/services/download/history_scan.dart)
- [`lib/services/download/download_service.dart`](../lib/services/download/download_service.dart)
- [`lib/http/video.dart`](../lib/http/video.dart)

### 3.1 分页游标保护（`HistoryScan`）

默认每次点击「同步观看进度」最多扫描 **40 页 × 30 条 = 1200 条**（`GET /x/web-interface/history/cursor`），并实时检测以下 7 种停止状态（`ScanStop`）：

| 状态 | 含义 |
|---|---|
| `complete` | 全部本地缓存视频已匹配完毕，提前结束 |
| `end` | 接口返回空列表或明确结束游标 `(max: 0, viewAt: 0)` |
| `limit` | 已达到本轮 40 页上限 |
| `invalid` | 下一页游标字段缺失或非法 |
| `repeat` | 服务端返回重复游标，中断防止死循环 |
| `reversed` | 下一页 `view_at` 时间戳倒退，中断防止死循环 |
| `missing` | 响应未包含 `list` 字段 |

### 3.2 分 P 匹配算法（`matchPart`）

对于普通投稿（`business == 'archive'`），完全由 `matchPart()` 判定，严禁不同分 P 之间串集：

1. **优先精确匹配 CID**：若 `remoteCid > 0 && remoteCid == cid`，且 `aid`/`bvid` 无冲突 → `PartMatch.exact`；若 `aid`/`bvid` 冲突 → `PartMatch.conflict`。
2. **区分同稿其他分 P**：若属于同一投稿，但 `remoteCid > 0 && remoteCid != cid` → `PartMatch.otherPart`（记为未匹配原因：`同一投稿返回了其他分 P（CID ...）`）。
3. **缺 CID 时的安全补匹配**：仅当 `remoteCid` 缺失（`null` 或 `0`），且投稿标识一致、且本地 `page` 与远端 `remotePage` 均为正整数且相等时 → `PartMatch.byPage`；若同一分 P 命中多条本地缓存，统一跳过并提示冲突。
4. **番剧 / 课程**：`business == 'pgc' || 'cheese'` 按 `(business, epid)` 匹配，并在远端存在非零 CID 时校验与本地 CID 一致。

### 3.3 上报失败与无痕状态诊断

- `VideoHttp.heartBeat()` 在请求发起瞬间锁定 `final account = Accounts.heartbeat`，将实际请求账号、CSRF 与错误记录 `_reports[(account, cid)]` 绑定到同一账号实例（最多保留最近 256 条）。
- 同步生成未匹配明细时，会按顺序检查：
  1. 若 `!Accounts.heartbeat.isLogin` → 明确提示「当前处于无痕模式，离线播放未向云端上报进度」；
  2. 若 `Pref.historyPause` 为真 → 明确提示「已暂停观看历史，离线播放未向云端上报进度」；
  3. 否则展示最近一次 `VideoHttp.reportFailure(Accounts.heartbeat, cid)` 记录的错误码或请求失败原因。

---

## 4. 未匹配明细的按需诊断（P2）

当同步存在未匹配视频时，离线缓存页会弹出**「观看进度同步结果」**弹窗，展示查询页数、记录条数、停止原因及逐条未匹配详情，并提供两个**手动按需触发**的按钮（常规同步不会额外发请求，避免慢和触发 B 站风控）：

1. **检查稿件状态（`diagnoseArchiveStatuses`）**
   - 对剩余未匹配的普通投稿按 `aid` 去重（单次上限 20 个投稿），调用轻量接口 `VideoHttp.videoStatus()`（`/x/web-interface/wbi/view`）。
   - 直接在弹窗里标出明确状态：
     - `0`：稿件可公开访问（可能超出 40 页范围，或被同投稿其他分 P 覆盖）
     - `62012`：当前账号无法访问（稿件仅 UP 主可见 / 私密，云端历史不返回）
     - `-404`：稿件详情不可用（已下架或删除）
     - `62002`：稿件不可见（审核中或已锁定）
2. **补查老历史（`recoverUnmatchedFromHistorySearch`）**
   - 对剩余未匹配项按标题前 24 字去重（单次上限 10 次查询），调用 `UserHttp.searchHistory()`（`/x/web-interface/history/search`）穿透 40 页窗口检索老记录。
   - **安全校验**：标题仅用于拉取候选，写入前仍必须通过严格的 `matchHistoryItems()`（校验 `aid`/`bvid`/`cid`/`page` 或 `epid`），绝不因标题相似而误写进度。

---

## 5. 独立观看进度备份（JSON / WebDAV / Zip）

核心代码：
- [`lib/services/download/watch_progress_backup.dart`](../lib/services/download/watch_progress_backup.dart)
- [`lib/pages/webdav/webdav.dart`](../lib/pages/webdav/webdav.dart)
- [`lib/utils/config_archive.dart`](../lib/utils/config_archive.dart)

### 5.1 备份格式规范（Schema v1）

本地 JSON 导出、WebDAV 远端快照与全量数据包中的 `watch_progress.json` 复用同一套版本化格式：

```json
{
  "type": "piliplus_watch_progress",
  "formatVersion": 1,
  "exportedAt": "2026-12-13T16:00:00.000Z",
  "entries": {
    "account/42393274432/123456": 16000,
    "account/42393275746/123456": 24000,
    "43732242403": -1
  }
}
```

**强校验规则（先整文件校验，后落盘写入）**：
- 根节点必须为 JSON Object，`type == "piliplus_watch_progress"`；
- `formatVersion` 必须为正整数且 `<= 1`（若导入更新版本应用导出的文件，拒绝写入并提示升级应用）；
- `entries` 中所有键必须匹配 `^account/([1-9]\d*)/(0|[1-9]\d*)$` 或 `^[1-9]\d*$`；
- 所有值必须为 `-1` 或正整数毫秒值；
- 任何一条字段非法都会在写入 Hive 前抛出 `FormatException`，保证本地数据不被半残写入污染。

### 5.2 使用入口

1. **离线缓存页右上角 `⋮` 菜单（「观看进度备份」）**：
   - `导入/导出观看进度 (JSON)`：支持导出到剪贴板 / 本地 `.json` 文件，以及从本地文件 / 剪贴板 / 文本输入合并导入；
   - `WebDAV 备份观看进度`：一键执行安全合并备份；
   - `WebDAV 恢复观看进度`：一键下载校验并合并到本地。
2. **设置 → WebDAV 设置页**：同样提供独立的「备份观看进度」与「恢复观看进度」按钮，与「备份设置 / 恢复设置」解耦。
3. **设置 → 关于 → 导入/导出所有数据（`.zip`）**：已自动包含 `watch_progress.json`。导入不含该文件的旧版 `.zip` 时，会完整保留本地已有进度。

### 5.3 WebDAV 安全快照机制

与上游设置备份不同，观看进度备份针对多设备和网络中断做了专门加固：

- **独立且跨平台的文件名**：保存在 `<WebDAV目录>/PiliPlus/piliplus_watch_progress.json`（不区分平台后缀，Android / Windows / Linux 可互通）。
- **上传前先读远端合并**：若远端已存在有效快照，先下载并用 `combineSnapshots()` 与本地合并后再上传，避免设备 B 覆盖掉设备 A 的进度；若远端快照已损坏，直接中止覆盖并提示用户。
- **禁止“先删后传”**：先上传到 `piliplus_watch_progress.json.tmp`，回读并重新解析校验条数一致后，再直接 PUT 覆盖正式文件，最后清理 `.tmp`。即使上传途中断网，远端旧快照依然完好无损。

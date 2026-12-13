# Android 固定签名、CI 发布与 Obtainium 更新指南

本文档面向仓库维护者与使用 Obtainium 跟踪本分支的 Android 用户，覆盖**独立包名共存、长期签名密钥生成与管理、GitHub Actions Secrets 配置、证书指纹校验及 Obtainium 覆盖升级排错**。

---

## 1. 独立包名与原版共存机制

本分支通过 `--android-project-arg dev=1` 构建独立安装包（配置位于 [`android/app/build.gradle.kts`](../android/app/build.gradle.kts)）：

| 项目 | 上游原版 PiliPlus | 本分支独立版（dev） |
|---|---|---|
| Android 包名（`applicationId`） | `com.example.piliplus` | `com.example.piliplus.dev` |
| 桌面显示名称 | `PiliPlus` | `PiliPlus dev` |
| 外部缓存路径 | `/sdcard/Android/data/com.example.piliplus/files/download` | `/sdcard/Android/data/com.example.piliplus.dev/files/download` |
| 启动自动更新检查 | 检查上游 `bggRGjQaUbCoE/PiliPlus` | 默认关闭启动弹窗，交由 Obtainium 管理（手动点击“当前版本”指向本仓库） |

两者可以**同时安装在同一台手机上**，不会互相覆盖，也不会改动原版的离线缓存目录。

---

## 2. 为什么必须配置固定签名？

Android 要求覆盖安装（保留登录状态、设置、Hive 本地观看进度与离线缓存）的新旧 APK 必须使用**同一把签名私钥**。

如果 GitHub Actions 每次构建未提供固定密钥库，Gradle 会回退到 Runner 临时生成的 `debug.keystore`，每次生成的证书指纹都不同，导致 Obtainium 下载新版本后系统报错「签名冲突 / 无法更新」，被迫卸载重装。

自 `2.2.3` 起，[`.github/workflows/heyebao-preview.yml`](../.github/workflows/heyebao-preview.yml) 已强制实施两道安全门禁：
1. **缺密钥即失败**：4 个签名 Secrets 缺任一个立即 `exit 1`，绝不静默回退临时签名。
2. **APK 证书指纹二次校验**：打包后用 `keytool -printcert -jarfile` 检查 APK，若包含 `Android Debug` 或无法提取 SHA-256 指纹直接中止发布，并把证书 SHA-256 与 APK 文件 SHA-256 写入 Release Notes。

---

## 3. 生成与备份永久签名密钥库

### 方式 A：使用 JDK `keytool` 生成（推荐）

```bash
keytool -genkeypair -v \
  -keystore piliplus-release.jks \
  -storetype PKCS12 \
  -keyalg RSA \
  -keysize 4096 \
  -validity 10000 \
  -alias piliplus \
  -dname "CN=Heyebao PiliPlus, OU=Personal, O=Heyebao, L=NA, ST=NA, C=CN"
```

查看证书 SHA-256 指纹（请妥善记录用于后续核对）：

```bash
keytool -list -v -keystore piliplus-release.jks -alias piliplus
```

将密钥库编码为单行 Base64（用于填入 GitHub Secret）：

- **Windows PowerShell**：
  ```powershell
  [Convert]::ToBase64String([IO.File]::ReadAllBytes("piliplus-release.jks")) | Set-Clipboard
  ```
- **Linux / macOS**：
  ```bash
  base64 -w 0 piliplus-release.jks
  ```

### 方式 B：无 JDK 环境使用 Python `cryptography` 生成 PKCS#12

Android Gradle 与 Zulu JDK 17 原生支持标准 PKCS#12 格式（可直接命名为 `key.jks`）。务必把生成的 `.jks` 文件与密码**离线加密备份**（如密码管理器 / 离线 U 盘），**严禁提交到任何 Git 仓库**。

---

## 4. 配置 GitHub Actions Secrets

打开仓库的 **Settings → Secrets and variables → Actions → New repository secret**（`https://github.com/Heyebao/PiliPlus/settings/secrets/actions`），依次添加以下 4 个 Repository Secrets：

| Secret 名称 | 填入内容 | 注意事项 |
|---|---|---|
| `SIGN_KEYSTORE_BASE64` | 密钥库文件的 Base64 编码字符串 | 建议无换行；工作流也会自动清理空白与换行 |
| `KEYSTORE_PASSWORD` | 密钥库密码（`storePassword`） | 避免首尾多余空格 |
| `KEY_ALIAS` | 签名别名（例如 `piliplus`） | 须与生成密钥库时的 `-alias` 完全一致 |
| `KEY_PASSWORD` | 私钥密码（`keyPassword`） | PKCS#12 格式下须与 `KEYSTORE_PASSWORD` 保持一致 |

---

## 5. CI 触发规则与发版方式

工作流文件：[`.github/workflows/heyebao-preview.yml`](../.github/workflows/heyebao-preview.yml)

| 触发事件 | 运行的 Job | 说明 |
|---|---|---|
| `push` 到 `main` / `pull_request` | 仅运行 `test`（`flutter analyze` + `flutter test`） | 日常提交代码/文档自动验证质量，不会刷屏创建 Release |
| 手动触发 `workflow_dispatch` | `test` → `build` → `publish` | 可指定基础版本号（默认 `2.2.3`），产出 `2.2.3-preview.<run_number>` 与自增 `versionCode = 6000 + run_number` |
| 推送标签 `v*` 或 `*-preview.*` | `test` → `build` → `publish` | 例如 `git tag v2.2.3 && git push origin v2.2.3` |

---

## 6. Obtainium 配置与覆盖升级验证

### 6.1 Obtainium 添加步骤

1. 在 Obtainium 点击 **添加应用**；
2. **应用源 URL**：填写 `https://github.com/Heyebao/PiliPlus`；
3. **勾选「包含预发行版（Include prereleases）」**（如果跟踪 `-preview.*` 版本）；
4. **APK 过滤正则（可选）**：`PiliPlus-dev-arm64-v8a\.apk`；
5. 点击 **添加** → **安装**。

### 6.2 从早期临时签名版本（`preview.3` ~ `preview.5`）切换到固定签名版

由于 `2.2.2-preview.5` 及之前版本使用了临时 debug 签名，**切换到固定签名版时需要最后一次卸载旧 `PiliPlus dev` 再安装**：

1. 如需保留旧 `PiliPlus dev` 中的测试缓存，请先通过文件管理器或 ADB 备份 `/sdcard/Android/data/com.example.piliplus.dev/files/download`（原版 `com.example.piliplus` 缓存不受影响）；
2. 卸载旧版 `PiliPlus dev`；
3. 通过 Obtainium 安装首个固定签名版本（例如 `2.2.3-preview.6`），登录账号；
4. **双版本连续覆盖验收**：再触发一次新的固定签名构建（例如 `2.2.3-preview.7`），在 Obtainium 中直接点 **更新**：
   - 确认 Release Notes 中两版 `APK 签名证书 SHA-256` 完全一致；
   - 确认无需卸载即可覆盖安装成功；
   - 确认升级后登录状态、测试缓存、多分 P 本地进度全部保留。

### 6.3 常见问题排查

- **提示「应用未安装 / 软件包与现有软件包冲突」**：新旧包签名指纹不一致。核对 GitHub Release Notes 中的 `APK 签名证书 SHA-256` 是否与当前已安装版本一致。
- **Obtainium 提示「找不到可安装版本」**：检查是否勾选了「包含预发行版」，以及最新 Release 是否已附带 `PiliPlus-dev-arm64-v8a.apk`。
- **GitHub Actions 在 `Require permanent Android signing key` 报错**：检查 4 个 Secrets 名称拼写是否完全一致，以及 `KEY_ALIAS` / 密码是否正确匹配密钥库。

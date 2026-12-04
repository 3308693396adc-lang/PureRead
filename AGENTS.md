# PureRead 开发、测试与发布规范 (AGENTS.md)

> 继承根级总纲 [../AGENTS.md](../AGENTS.md) 与统一同步契约 [../PURE_SERIES_SYNC_CONTRACT.md](../PURE_SERIES_SYNC_CONTRACT.md)。

## 0. 默认自主完成模式
- 严格执行根级 [../AGENTS.md](../AGENTS.md) 第 0 节：功能开发 / Bug 修复需求一次性完成「环境准备 → 开发 → Bug 记录复现与回归测试 → 登记锁 → 分层验证 → 自动 Release 打包 → 安装包/签名/版本号/完整性校验 → 交付安装包路径、SHA-256 与完整测试报告」，正常流程中**禁止询问是否继续测试、是否构建、是否打包**。
- 仅在需要用户提供 API Key/签名密钥（含仓外签名目录或口令缺失）、可能丢失用户书库/批注/知识点数据、破坏性或不可逆迁移（如不可逆 SQLite Schema 变更）、无法安全解决的签名/兼容性问题时暂停请求授权；普通构建失败须自行诊断修复并重试。

## 1. 不可变应用身份、签名与版本锁
- **Android `applicationId`**：`app.pureread.pureread`（禁止修改）。
- **Windows Inno Setup `AppId`**：`{C8A4E910-5B2F-4D7A-9E3C-1F6A8B2D4E90}`（禁止修改，支持原位覆盖升级）。
- **Android 正式签名证书 SHA-256 锁**：`d1d832c5f56b4803b2534f518e2522113ec77be3bcdde202ffda554f6a8b0350`（仓外读取 `%USERPROFILE%\.recording-release\` 或 `PUREREAD_SIGNING_DIR`，严禁缺密钥静默回退 Debug 签名）。
- **版本号政策**：对外采用固定简洁文件名；内部 Android `versionCode` 与 Windows 构建号均由 `release/build_history.json` 严格单调递增生成（已永久废除每 45.14 天回绕的 `% 65000` 逻辑）。

## 2. 架构墙、同步契约与核心业务红线
- **数据兼容与本地文库保护**：SQLite 书库 Schema 变更必须向后兼容自动迁移，严禁清空重建用户书库、批注与提炼知识点。
- **快慢双轨彻底解耦**：统一使用 `Pure Series/PureRead`；元数据快轨（`manifest.json`、`workspace_state.json`、`books/<id>/meta.json`、`knowledge.md`）必须秒级先行同步，严禁被大 `book.pdf` 慢轨阻塞；三方合并墓碑防删后复活；首次 `syncNow` 完成前禁止提前推进 `/v1/sync/watch` 游标；主页零同步转圈/闪烁指示器。
- **架构与安全防线**：`native/tsnet_bridge/*.go` 须与 `PureNote` 保持字节级一致；关键清单写盘强制 `.tmp -> rename` 原子替换；严禁泄露、打印或打包用户 API Key、本地数据库或签名材料。

## 3. 日常分层快测命令与 Bug 回归闭环（开发内环）
- **Bug 闭环要求**：遵循根级 [../AGENTS.md](../AGENTS.md) 第 2.5 节七步闭环（发现 → 记入 `../docs/bugs/PR-BUG-*.md` → 独立复现 → 回归测试 → 修复 → 严格区分 Mock / 真实 API / 真实桌面或真机三层验证 → 登记 `feature_map.json` 与 `test_integrity_lock.json`）。
- 因路径 `F:\Pure series\PureRead` 含空格，涉及 native assets hook 时统一通过恒定无空格虚拟盘 `W:` 运行（`scripts/verify.ps1` 自动处理）。
- **自动分层校验（推荐）**：
  ```powershell
  powershell -ExecutionPolicy Bypass -File "..\scripts\verify.ps1" -Project read -Auto
  ```
- **单端快速检查命令**：
  - 静态分析：`cd W:\PureRead\app; flutter analyze --no-pub`
  - 单测：`cd W:\PureRead\app; flutter test --timeout 60s`
  - Go 桥接单测：`cd native/tsnet_bridge; go test ./...`
- 日常改动迭代过程中**禁止**无脑反复触发双端全量打包；任务收尾的正式打包按第 4 节自动执行。

## 4. 正式发布门禁与归档命令（交付外环）
- 功能开发 / Bug 修复任务通过全部必要门禁后，**自动执行**（无需等待用户确认；内嵌全量静态分析、全量测试、单调递增构建号与 `release_identity_guard.py` 验签/身份/载荷硬门禁）：
  ```powershell
  powershell -ExecutionPolicy Bypass -File "tool\build_release.ps1" -SharedReleaseDir "F:\Pure series\Release\read"
  ```
- 正式交付目录：`F:\Pure series\Release\read\`（替换前自动归档旧版至 `旧版\`）：
  - `PureRead-android-arm64.apk`、`PureRead-windows-x64-setup.exe`、`PureRead-windows-x64-portable.zip`、`PureRead-SHA256SUMS.txt`。
- 打包失败须自行诊断修复后重跑；成功后须核验并报告：各安装包完整路径、SHA-256（与 `PureRead-SHA256SUMS.txt` 一致）、签名证书 SHA-256 与第 1 节锁一致、`versionCode`/构建号单调递增、`release_identity_guard.py` 结果。

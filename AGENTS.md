# PureRead 开发与发布规范

## 1. 强制发布打包规矩（每次改动必执行，无需用户提醒）
- **每次完成代码修改并通过静态分析与测试后，必须自动执行 Android 与 Windows 双端正式打包，并将最新安装包同步替换到 `F:\Pure series\Release\read`**，不要只停留在源码修改阶段等用户催促（除非用户明确要求暂不打包）。
- **无需人工维护版本号**：日常改动不必递增或修改版本号，也无需在发布文件名中附带版本号；`tool/build_release.ps1` 会自动使用固定清晰的最新安装包文件名，并在底层自动生成单调递增的内部构建号以保证 Android/Windows 直接覆盖安装。
- **自动归档旧版安装包**：每次替换 `F:\Pure series\Release\read` 中的安装包前，脚本会自动在同路径下创建 `旧版` 文件夹（`F:\Pure series\Release\read\旧版\`），将替换前的旧安装包移入按时间命名的归档子目录保存，绝不直接删除旧版。
- **统一打包脚本**：所有正式构建统一执行：
  ```powershell
  powershell -ExecutionPolicy Bypass -File "f:\Pure series\PureRead\tool\build_release.ps1" -SharedReleaseDir "F:\Pure series\Release\read"
  ```
- **最终产物交付检查**：构建完成后必须确认 `F:\Pure series\Release\read` 根目录存在最新的全部 4 个文件，且被替换的旧安装包已安全归档至 `F:\Pure series\Release\read\旧版\`：
  - `PureRead-android-arm64.apk`
  - `PureRead-windows-x64-setup.exe`
  - `PureRead-windows-x64-portable.zip`
  - `PureRead-SHA256SUMS.txt`

## 2. 构建与安全注意事项
- 本仓库路径包含空格（`F:\Pure series\PureRead`），直接在该路径运行 `flutter test` / `flutter build` 会导致 native assets hook 调用 MSVC 失败；独立测试时需通过 `subst` 映射到无空格盘符执行，并在结束后清理 `app/.dart_tool/hooks_runner` 下除 `shared` 外的目录并解除 `subst`（`tool/build_release.ps1` 已自动处理）。
- 数据模型变更必须保持向后兼容与自动迁移，禁止清空或破坏用户的 SQLite 文库与模型文件。
- 严禁读取、打印或打包用户的明文 API Key、本地书库或签名密钥材料；Android 仅使用既有 release 签名配置，禁止回退 debug 签名。

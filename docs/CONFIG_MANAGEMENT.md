# CONFIG_MANAGEMENT — popopx-mac-node 配置管理（P1-06）

> 实现：`Sources/PopopxMacNode/Config/NodeConfiguration.swift`。
> 存储：`settings.json`，schema v1（见 `docs/DATA_MIGRATION.md` Engine configuration）。
> 测试：`NodeConfigurationTests`（11 项）。

## 分类（ConfigScope）

每个 `NodeSettings` 顶层键归属五类之一。分类表由测试钉死：编码器写出的键集合
必须与分类表完全一致，新增字段不分类会直接红。

| 类别 | 键 | 含义 |
| --- | --- | --- |
| `user` | `language`、`nodeName`、`lightweight`、`launchAtLogin` | 所有者偏好 |
| `system` | `autoStartConsole`、`updates`、`discover` | 节点自身簿记 |
| `engine` | `enginesEnabled`、`mesh`、`ark`、`warroom`、`morningTv`、`studio`、`health`、`paywall`、`shadowWorkspaces`、`llmModelOverride`、`godsEye`、`assistant`、`compute`、`delistd`、`cctvql` | 各引擎/连接器 |
| `security` | `sentinel`、`privacyBridges`、`hubBridges`、`externalIM` | 审批/签名相关开关 |
| `runtime` | `revision`、`updatedAt`、`wizardCompletedAt` | 进程自己写回；导入时重盖 |

## 验证（`NodeConfiguration.validate`）

默认文档零 issues。构造器会钳制的值（如 mesh 下限）对导入/手改 JSON 不生效——
合成的 Codable 解码直接赋值——所以验证器针对落盘文档检查：

- `nodeName` 非空、≤ 64 字符；
- `mesh`：`maxMemoryGB ≥ 4`、`maxConcurrentJobs ≥ 1`、`minFreeDiskGB ≥ 10`、
  空闲时段小时 0–23 / 星期 1–7；
- `sentinel.webhookURL` 仅 http(s) 且有 host；配置了 URL 但无签名密钥 → warning；
  `unmountPaths` 必须绝对路径；
- `godsEye.port` 1–65535；
- `cctvql`：摄像头白名单 ≤ `maximumCameras`（32）、`approvalRequired` 不可为
  false、endpoint 仅 http(s)；
- `externalIM.approvalRequired` 不可为 false；
- 未知引擎开关 → warning（运行时被忽略）。

错误拒绝文档；warning 放行但回传。

## 敏感字段保护与导出

`NodeConfiguration.sensitivePaths = ["sentinel.webhookSecret"]`。当前
`settings.json` 里唯一的明文密钥就是 sentinel webhook 签名密钥；Hub/引擎凭据
本来就只存 Keychain 引用（引用不是密钥），Console token 从不落盘。

导出文档（`exportDocument`）：

```json
{
  "format": "popopx-node-config",
  "schema_version": 1,
  "exported_at": "…",
  "secrets_stripped": ["sentinel.webhookSecret"],
  "settings": { … }
}
```

- 敏感值以空串写入（键保留、值永不入字节）；`secrets_stripped` 列出实际剔除过的项。
- 导出是纯本地构造，不读 Keychain、不发网络。

## 导入（`importDocument`）

- 只接受 `format` 匹配的导出文档；`schema_version` 高于 1 明确拒绝
  （`incompatibleSchema`）。
- `settings` 解码为 `NodeSettings` 后：**本地敏感值覆盖导入值**（导出本就没有），
  `revision = 当前 + 1`、`updatedAt = 本地时间`——导入不能让版本回退或伪造更新时间。
- 跑 `validate`；错误抛出 `invalid`（带逐键报告），调用方不得落盘。
- 成功返回 `ConfigurationImportOutcome`（settings / report / preservedLocalSecrets）。

## Console 入口与 App 接线

- `POST /api/config/export`（Console 专用、bearer + 回环；GET 405、匿名 401）：
  经 `NodeConsoleFacade.exportConfiguration()` 返回 `exportDocument` 的原始字节，
  带 `Content-Disposition: attachment; filename="popopx-node-config.json"` 与
  `Cache-Control: no-store`。
- `POST /api/config/import`（Console 专用、bearer + 回环）：请求体就是导出文档本身，
  没有可以换 schema 的包装字段。`importDocument` 校验失败/格式不符/未来 schema 一律
  400 `configurationRefused`，且不触碰存储；成功则经 `NodeConsole.importConfiguration`
  走与设置表单相同的合并/落盘路径（节点自管开关与卡片策略保持现值，本地密钥胜出），
  应答 `{ok, revision, preservedLocalSecrets, warnings}`——不回显设置文档。
- 路由钉：`ConsoleRoute.all` 39 → 41（`MacNodeContractTests` 与 `GodsEyeViewTests`
  两处同步）；SPA 页面尚未加按钮，控件可复用上述路由。

## 热更新边界

配置没有绑定在运行中的监听器上：Console 的 host/port 是 `NodeWire` 常量；
GodsEye 端口在每次启动桥接进程时读取；其余开关/参数由消费者在每次使用时读
settings 快照。因此导入的字段在下一次消费点生效，**不需要重启 App**；正在运行的
GodsEye 进程要按新端口重建需重新执行一次启动操作（不是 App 重启）。

## 损坏恢复与版本

`settings.json` 的 schema v1、只读拒写、损坏隔离 `.corrupt-<ts>`、不可读只读
不改写均见 `docs/DATA_MIGRATION.md`。

## 当前缺口（如实记录）

- Console SPA 尚未加导出/导入按钮：功能入口是上面两条回环 + 凭据保护的路由；
  App 装配（`NodeConsole`）已接线并有路由级测试。
- `webhookSecret` 仍以明文存于 `settings.json`（0600）；本次仅保证它不进导出文件。
  迁移到 Keychain 需要 Console 输入流与 Sentinel 签名路径同步改造，另行立项。

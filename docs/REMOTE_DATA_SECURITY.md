# Remote Data Security — P3-09

> 代码：`Sources/PopopxMacNode/Mesh/RemoteDataPolicy.swift`
> 测试：`Tests/PopopxMacNodeTests/RemoteDataSecurityTests.swift`（9/9 绿，2026-12-08）

## 1. 两道独立防线

1. **四档分类**（`MeshDataTier`，可比较）声明数据能去哪；
2. **never-on-the-wire 扫描**按形状/标签拒绝永远不得外传的内容。

两者都在调度器里落位：**在 registry、账本、传输看到任何东西之前**
（`MeshScheduler.dispatchInner` 第一步模式门之后立即执行）。
扫描是纵深防御门，不是 DLP 保证——它**拒绝而不改写**载荷：调用方得知
自己的数据被分类，而不是被悄悄篡改。

## 2. 四档策略（`RemoteDataPolicy.inspect`）

| 档位 | 规则 |
| --- | --- |
| `localOnly` | 无条件拒绝（`localOnlyData@dataTier`）——本地数据绝不进入任何派发 |
| `trustedNodesOnly` | 允许在 trusted 节点间按调度选择派发 |
| `approvedNodesOnly` | 必须显式点名 targetNodeID（缺失 → `unapprovedTarget@targetNodeID`），不允许调度器代选 |
| `explicitRemoteExecution` | 调用方明示远程执行，允许调度选择 |

默认档位是 `explicitRemoteExecution`（`MeshDispatchPlan.dataTier` 缺省），
敏感数据由调用方**降档**声明；档位不因「有空闲资源」被自动升级。

## 3. never-on-the-wire 扫描

递归扫描 JSON 对象（键排序保证确定性），路径形如 `payload.auth.refresh_token`：

| 违规类型 | 判据 |
| --- | --- |
| `sensitiveField` | 键名规范化（小写、去非字母数字）后**全等或后缀**命中片段表：secret / privatekey / seed / passphrase / password / mnemonic / apikey / accesstoken / refreshtoken / authtoken / credential(s) / sessionkey / signingkey / keychain。精确/后缀匹配让 `client_secret`、`apiKey` 命中，而仅含子串的 `secretary_name` 不命中 |
| `secretMaterial` | 值含 `-----BEGIN` / `PRIVATE KEY-----`（PEM 私钥形态） |
| `keychainReference` | 值含 `keychain://`（Keychain 引用是本地专属） |
| `credentialPath` | 值含 `/.ssh/`、`/Library/Keychains`、`/.aws/`、`/.gnupg/`（含无尾斜杠形式） |
| `wholeHomeTransfer` | 值等于 `/`、`~`、`~/`、`/Users`、`/Users/`，或匹配 `^/Users/[A-Za-z0-9._-]+/?$`（整个家目录）；`/Users/elliot/Documents/brief.txt` 这类家目录内文件**不**算 |

每次违规携带 kind + field + detail；`describe(violations)` 输出
`kind@path` 列表供结构化错误与审计使用。

## 4. 接入点

- `MeshScheduler.dispatchInner`：`inspect(tier:targetNodeID:payload:)`
  违规 → `MeshSchedulerError.dataPolicyRefused(detail)`（securityViolation）
  + 审计 `dataPolicyRefused`；账本零记录、transport 零发送（测试钉死）；
- `MeshScheduler.retryIndeterminateInner`：重试载荷再过 `scan(object:)`
  ——重试不是绕过扫描的旁路；
- 目标节点仍会完整重验协议/租约/capability/审批——数据策略是源端门，
  不是替代品。

## 5. 被攻击时（RemoteDataSecurityTests 覆盖）

- localOnly 无条件拒绝；approvedNodesOnly 缺点名目标拒绝；
- trusted/explicit 空载荷通过（控制组）；
- `client_secret`、`apiKey`、`password`、嵌套 `auth.refresh_token` 均被
  捕获且路径正确；
- PEM 私钥、`keychain://` 引用、`.ssh`/`Keychains` 路径被捕获；
- 六种全家目录形态（`/`、`~`、`~/`、`/Users`、`/Users/x`、尾斜杠）全部
  捕获，家目录内文件为阴性控制；
- 普通载荷（topic/secretary_name/files/budget）通过（`secretary_name`
  证明后缀匹配不误伤）；
- 端到端：密码载荷拒绝后**账本 0 条、transport 0 次**；localOnly 拒绝
  在目标解析之前；合法载荷越过策略后下一道门照常工作（targetRefused）。

## 6. 诚实边界

- 键名启发式会被精心命名的字段绕过（例如把密码放进 `notes`）——这是
  防御纵深的一层，不是 DLP 保证；真正的边界是目标端本地授权链。
- 扫描识别形状不识别语义；二进制/编码后的秘密不在扫描范围（载荷为
  受控 JSON 对象，见 `REMOTE_TASK_PROTOCOL.md`）。

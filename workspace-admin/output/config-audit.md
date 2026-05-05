
## 2026-05-05 飞书文档全链路配置变更

### 变更内容
1. **AGENTS.md** — 移除 admin 禁止管理飞书文档的限制（`- ❌ 飞书文档/QQ 频道管理` 已删除）
2. **openclaw.json → tools.alsoAllow** — 从 `["feishu_doc"]` 扩展为 `["feishu_doc", "feishu_perm", "feishu_drive", "feishu_wiki", "feishu_chat"]`
3. **openclaw.json → accounts.tools** — 所有 3 个飞书账号(qian/kun/xun)新增 `perm: true` 配置

### 测试结果
| 操作 | 状态 |
|------|------|
| 创建文档 | ✅ SUCCESS |
| 写入 Markdown 内容 | ✅ SUCCESS |
| 追加内容 | ✅ SUCCESS |
| 读取文档 | ✅ SUCCESS |
| 列出文档块 | ✅ SUCCESS |
| 权限列表 | ✅ SUCCESS |
| 添加协作者 | ✅ SUCCESS |
| Drive 文件夹 | ⏭️ 无 root folder（bot 限制） |
| 知识空间列表 | ⚠️ 0 个可访问空间 |

### 文档链接
https://feishu.cn/docx/O5rVdiOSDo8fitxpXVFcgfwAn5e

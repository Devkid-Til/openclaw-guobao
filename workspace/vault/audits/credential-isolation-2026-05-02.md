# 凭证隔离审计报告
**时间**：2026-05-02
**审计范围**：workspace-feishu/ 和 workspace-qqbot/ 下的所有配置文件、文档
**目标**：确保子 agent 工作区不持有飞书/QQ 通道的长期凭证

## feishu 工作区排查结果

```bash
grep -rE "(app_id|app_secret|APP_ID|APP_SECRET)" ~/.openclaw/workspace-feishu/ --include="*.md" --include="*.json" --include="*.env" --include="*.yaml" --include="*.yml" --include="*.toml" --include="*.conf"
```
**结果**：未发现敏感凭证（exit code 1，零匹配）

```bash
grep -rE "https://open\.feishu\.cn" ~/.openclaw/workspace-feishu/ --include="*.md" --include="*.json" --include="*.env" --include="*.yaml" --include="*.yml" --include="*.toml" --include="*.conf"
```
**结果**：未发现敏感凭证（exit code 1，零匹配）

```bash
grep -rE "(tenant_access_token|user_access_token)" ~/.openclaw/workspace-feishu/ --include="*.md" --include="*.json" --include="*.env" --include="*.yaml" --include="*.yml" --include="*.toml" --include="*.conf"
```
**结果**：未发现敏感凭证（exit code 1，零匹配）

> 补充全文件类型兜底搜索：仍无匹配。

## qqbot 工作区排查结果

```bash
grep -rE "(bot.?token|client.?secret|appid|app_key)" ~/.openclaw/workspace-qqbot/ --include="*.md" --include="*.json" --include="*.env" --include="*.yaml" --include="*.yml" --include="*.toml" --include="*.conf"
```
**结果**：未发现敏感凭证（exit code 1，零匹配）

```bash
grep -rE "https://(api\.)?qun\.qq\.com|https://(api\.)?mirai" ~/.openclaw/workspace-qqbot/ --include="*.md" --include="*.json" --include="*.env" --include="*.yaml" --include="*.yml" --include="*.toml" --include="*.conf"
```
**结果**：未发现敏感凭证（exit code 1，零匹配）

> 补充全文件类型兜底搜索：仍无匹配。

## 结论

- **当前状态**：已完全清理（遗留凭证数量：0）
- **待后续 Gateway 配置**：实现凭证集中管理与 spawn 时临时注入机制。
- **下一步**：任何未来飞书/QQ 功能所需凭证，一律由 Gateway 注入，子 agent 不得本地持有。

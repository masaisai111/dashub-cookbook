# DASHub Cookbook Skill

将部署脚本、启动命令或 Markdown 整理并提交到 DASHub Cookbook。

## 安装和使用

在已安装 Git 的电脑上执行以下 PowerShell 命令。首次安装时，目标目录应不存在。

```powershell
git clone https://github.com/masaisai111/dashub-cookbook.git "$env:USERPROFILE\.codex\skills\dashub-cookbook"
```

在自己的本地副本中打开 `scripts/DashubPersonal.psm1`，将第 2 行两个单引号之间的空值替换为自己的 DASHub 个人令牌，服务地址与令牌对应。仓库中的令牌始终为空，不提交填写后的令牌。

个人模块是仓库中的模板文件，填写自己的令牌后不要把该文件加入 Git 提交；`.gitignore` 不会忽略已经受 Git 管理的文件。

在 Codex 中调用 `dashub-cookbook`，按提示提供部署资料。具体流程和前置要求见 [SKILL.md](SKILL.md)。

## 获取更新

```powershell
git -C "$env:USERPROFILE\.codex\skills\dashub-cookbook" pull --ff-only
```

Git 会保留本地修改；若个人模块与远端修改发生冲突，先保留自己的令牌并合并模块代码，不要强制覆盖个人配置。

## 维护者发布更新

维护者可以继续修改自己正在使用的 `~/.codex/skills/dashub-cookbook`。在本仓库的工作副本中运行：

```powershell
.\Sync-LocalSkill.ps1 -Message "更新量化方式收集规则" -Push
```

脚本同步 Skill 的说明、脚本、参考资料及可选资源，在仓库副本中清空个人令牌后创建提交并推送。它不会修改源 Skill 目录和本地令牌。省略 `-Push` 时只创建本地提交。

每次发布的说明、时间和修改内容均可在 GitHub 的 **Commits** 中查看，也可以运行 `git log --oneline`。

# GitHub Issues
在 SakurazukaKen/luma 用 gh 管理工单和规格说明。
首次创建前用 gh repo view --json nameWithOwner 核对目标。
用 gh issue create 发布，view 读取，list 查询，edit 更新标签。
优先使用原生子工单和阻塞关系。所有阻塞项关闭后才能开始。
关闭前先用 gh issue comment 说明原因，再用 gh issue close。

**PRs as a request surface: no.**

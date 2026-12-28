# Symphony Elixir

This directory contains the current Elixir/OTP implementation of Symphony, based on
[`SPEC.md`](../SPEC.md) at the repository root.

> [!WARNING]
> Symphony Elixir is prototype software intended for evaluation only and is presented as-is.
> We recommend implementing your own hardened version based on `SPEC.md`.

## Screenshot

![Symphony Elixir screenshot](../.github/media/elixir-screenshot.png)

## 个人仓库接入

适用于已安装本机 Symphony、Git 和 Codex 的 Windows 或 Linux 账户。每个项目只需一个
GitHub 仓库。Issue、分支、PR 和 CI 都在该仓库中，个人 Project 跨仓库展示工单。

1. 在个人账户下准备仓库，启用 Issues。本地仓库应有提交，`origin` 指向该 GitHub
   仓库，远程默认分支已有代码。接手别人的仓库时，在自己的 fork 上启用 Issues。
2. 在项目目录运行 `symphony init`。它读取 Git 配置，用 App 检查远程仓库和字段，
   在部署目录下写入 `workflows/<owner>/<repo>/WORKFLOW.md`，启动独立进程。
   首次扫描完成才会显示成功、进程号和本机仪表盘地址。重复执行会保留已有配置并复用实例。
3. 将本仓库的 Issue 放到开发进度视图的 `Todo`，准备好后移到 `Queued`。
   扫描只看仓库和 Issue 字段。无字段的 Issue、标签、Project 成员关系都不会触发开发。
   在总看板外设置 `Queued` 也会触发开发。请自行配置看板的自动收录规则。
4. 在「待我处理」视图改动 `Symphony Decision`。可选 `Revise`、`Rework`、`Merge`，
   允许推翻审查建议。无需给机器人发送指令评论。

同一项目目录下执行 `symphony status` 查看实例，`symphony stop` 停止它。
关掉启动终端后服务继续运行。重启电脑后再次运行 `symphony init`。
工作流旁的 `logs` 保存运行日志。每个仓库沿用自己的并发配置，无跨仓库总上限。

### Worker 可写目录

编辑部署目录的 `workflows/<owner>/<repo>/WORKFLOW.md`。将旧的 `workspace.root`
改成下例中的路径字符串，保留原路径。已有工作流不会被 `symphony init` 改写。

```yaml
workspace: D:/projects/example/workspaces/symphony
permissions:
  working:
    create_issue: false
    edit_requirements: false
    writable_roots:
      agents: .agents
      cache: D:/scratch/example-cache
  review:
    create_issue: false
    edit_requirements: false
```

`workspace` 是所有工单工作区的父目录。它的相对路径以宿主工作流所在目录为基准。
上例中，`agents` 指向各自的 `<workspace>/<工单>/work-<编号>/.agents`，
`cache` 指向所有 Worker 共用的宿主目录。可在工作流正文中写
`技能目录为 {{ permissions.working.writable_roots.agents }}/skills`，模板会得到本次检出下的绝对路径。
Reviewer 可以渲染同一模板，路径按审查工作树展开，文件系统仍为只读。

- `writable_roots` 默认为 `{}`，Worker 保留工作树和 `.git` 写权限。
  只有宿主工作流的 `permissions.working` 可以增加目录。新建、恢复和分叉前都用同一份工作流生成目录授权和任务正文。
  线程启动期间保存的修改从下一次派工生效。若派工时工作流无效，本次派工会失败。
  Issue、评论和检出文件不能声明授权。请将工作流和凭据存放在授权范围之外。
- 使用非空名称和明确的目录路径。需要访问检出目录外的位置时写绝对路径。
  不使用 `..`、`~`、符号链接或 Windows 目录联接。Worker 启动前会创建缺失目录。
- 目录授权包括现有和新增的子目录。Windows 的 Codex elevated 沙箱可能拒绝在只读的
  `.agents` 下只开放技能子目录。需要修改技能且接受整个目录可写时，按上例显式授权
  `.agents`。所有目录与工作树共用同一个回合。Symphony 不会自动扩大授权范围。
  若同一工作树先以默认权限运行，Windows 可能保留对 `.agents` 的拒绝写入规则。
  这时即使追加授权并重新启动 Codex 也可能无法写入。请在首次派工前配置，或使用新的工作树。

在已配置 Codex 沙箱的 Windows 宿主上，从 `elixir/` 运行下列测试。测试使用临时 Git 仓库和
真实的 Codex `command/exec`，核对写入结果、越界拒绝、提交内容和 Reviewer 只读，不调用模型或 GitHub。

```powershell
$env:SYMPHONY_RUN_WINDOWS_SANDBOX = '1'
mix test test/symphony_elixir/windows_sandbox_test.exs
```

### 交接与恢复

- 每次派发都以无人值守说明开头，随后是工作流渲染的最新工单内容、从早到晚的全部 Issue 评论、
  已有 PR 的链接和本次修订决定（如有）。新会话末尾附上角色和交付要求。
  恢复或分叉原 Worker 也会重新读取完整讨论。所有人的留言和机器人汇报均保留作者与正文，
  Symphony 的内部恢复标记不进入提示词。回合开始后新增的留言会在下次派发时送达。
  开发和审查规范可写在目标仓库的 `AGENTS.md` 中。
- 同一工单串行处理。Worker 从远程默认分支开始，在独立工作区做本地提交。
  宿主用 App 推送任务分支、提交 PR，并将实现及测试写回 Issue。
  未提交、未推送到默认分支的本地项目文件不会自动带入工作区。
- Reviewer 在独立工作区检出 PR 的准确提交，使用新 Codex 线程验证。
  Issue 中的证据以 `Next-Action: Merge`、`Next-Action: Revise` 或
  `Next-Action: Rework` 结尾。PR 有更新时旧结论和批准不能用于新提交。
- `human_review.on_pass` 和 `human_review.on_fail` 分别控制通过和未通过时
  是否进入 `Human Review` 并将决定设为「待决定」。两者默认开启。
  关闭对应闸门后执行 Reviewer 的选择。等待人工操作或 CI 时不占用 Agent 名额。
- `In Progress` 表示调度器已领单，启动会话和等待重试也在此阶段。可用
  `symphony status` 返回的本机地址查看运行和重试列表。重启后会重新扫描
  `Queued` 和 `In Progress`，无需手动移回队列。
- `Revise` 沿用 PR、工作树和反馈，优先恢复原线程。桌面端只查看历史也可能持有写入权。
  此时 Symphony 在确认最后一个回合已完成后分叉，开工前再核对原线程没有新回合。
  如果还在运行或无法确认，调度器会退避重试。分叉会在侧栏新增一个会话，交付后下次修订
  沿用该会话。两个会话共用同一工作树，修订期间请避免在旧会话里同时发起修改。
  没有线程标识或找不到历史时按完整工单新开会话。原工作树丢失或不匹配时请人工处理。
- `Rework` 关闭旧 PR，从最新默认分支重新开发，
  使用新分支和会话。两者无次数限制。
- `Merge` 核对仓库 CI、合并条件和提交 SHA。检查未完成会等待，失败或受阻会回到
  人工处理。合并成功后设置 `Done` 并关闭 Issue。直接拖动到 `Merging` 不能代替批准。
- 进程恢复时重新读取 Issue、PR 和 App 的评论。评论中只附带宿主生成的结构化标识、
  枚举和摘要校验值。请用新评论补充反馈，编辑机器人正文会导致该记录校验失败。
  本机不保存状态镜像。工作树位于项目的 `workspaces/symphony`，可在
  `.git/info/exclude` 中写入 `/workspaces/symphony/` 避免误提交。

### 一次性部署

1. 个人账户的单选 Issue 字段 `Symphony Status` 应有 `Todo`、`Queued`、
   `In Progress`、`Human Review`、`Merging`、`Done`。
   `Symphony Decision` 应有「待决定」、`Revise`、`Rework`、`Merge`。
   将总看板的两个视图分别按上述字段分组，审批视图筛选 `Human Review`。
2. 个人 GitHub App 需要 Contents、Issues、Pull requests 读写权限和 Checks、
   Commit statuses 只读权限。安装可覆盖全部仓库，每个进程只申请当前仓库的短期令牌。
   部署目录下的 `credentials/<owner>-symphony.json` 提供 `owner`、`app_slug`、
   数字 `app_id`、`client_id`、数字 `installation_id` 和绝对路径 `private_key_path`。
   将凭证和私钥放在工作树之外。业务写入不回退到个人 GitHub 登录。
3. 在构建机的 `elixir/` 下运行 `mix build`。生成的 `bin/symphony` 已包含 Elixir 库，
   部署机只需安装与构建环境兼容的 Erlang/OTP，并确保 `escript` 在 PATH 中。无需单独安装 Elixir 或 Mix。
   Windows 将 `bin/symphony` 和 `windows/symphony.cmd` 放进部署目录的 `bin`，把该目录加入 PATH。
   更新 PATH 后，在新终端用 `where.exe escript.exe` 和 `where.exe symphony.cmd` 检查两个命令的位置。
   Linux 需要 `setsid`，可在 `elixir/` 下运行以下命令，最后一行要求 `~/.local/bin` 在 PATH 中。

   ```sh
   install -d -m 700 ~/symphony ~/symphony/bin ~/symphony/credentials
   mkdir -p ~/.local/bin
   install -m 600 bin/symphony ~/symphony/bin/symphony.escript
   install -m 700 linux/symphony ~/symphony/bin/symphony
   ln -s ~/symphony/bin/symphony ~/.local/bin/symphony
   ```

   如果服务器只允许指定的 Codex 程序创建用户命名空间，可将 `~/symphony/bin/codex`
   软链接到该程序。启动脚本优先使用部署目录里的命令，无需更改登录终端的默认 Codex。
   Linux 实例在 SSH 断开后继续运行，系统重启后需再次执行 `symphony init`。
   通过 `ssh -L 8765:127.0.0.1:<仪表盘端口> <主机>` 可在本机访问 `http://127.0.0.1:8765`。
   请只在信任的仓库中运行。初始化会自动启动后台调度并允许 Codex 在工作区内运行命令。
4. 已登录的本机 Codex 使用正式会话、用户配置和项目规则。Worker 使用原生
   `workspace-write`，Reviewer 使用 `read-only`。Symphony 派发的回合可联网，
   Worker 还可写入该工作树的 `.git`。恢复线程无需注册自定义权限配置。
   原生沙箱不单独屏蔽宿主凭证目录，请只向受信任的项目派发工单。
   宿主提供各自的提交工具，`permissions.working` 与 `permissions.review` 中的
   `create_issue`、`edit_requirements` 默认关闭。工具权限控制宿主代理的写入，
   无法保证隔离用户在其他本机工具中保存的全部登录凭证。

## How it works

1. Polls the configured tracker for candidate work (included adapters: Linear, GitHub Issues, Jira
   Cloud, Asana, and GitLab)
2. Creates a workspace per issue
3. Launches Codex in [App Server mode](https://developers.openai.com/codex/app-server/) inside the
   workspace
4. Sends a workflow prompt to Codex
5. Keeps Codex working on the issue until the work is done

During app-server sessions, the selected tracker adapter may advertise provider-native tools. The
Linear serves `linear_graphql`, GitHub Issues serves `github_api`, Jira Cloud serves
`jira_rest`, Asana serves `asana_api`, and GitLab serves `gitlab_api`. Symphony executes those
tools with configured host-side auth and removes declared tracker-token environment variables from
the Codex child, so the agent does not need a second tracker login.

If a claimed issue moves to a terminal state (`Done`, `Closed`, `Cancelled`, or `Duplicate`),
Symphony stops the active agent for that issue and cleans up matching workspaces.

If Codex reports that operator input, approval, or MCP elicitation is required, Symphony keeps the
issue claimed and exposes it as blocked in the runtime state, JSON API, and dashboard. Blocked
entries are in memory only; restarting the orchestrator clears that blocked map, so any still-active
tracker issue can become a dispatch candidate again after restart.

## How to use it

1. Make sure your codebase is set up to work well with agents: see
   [Harness engineering](https://openai.com/index/harness-engineering/).
2. Get a new personal token in Linear via Settings → Security & access → Personal API keys, and
   set it as the `LINEAR_API_KEY` environment variable.
3. Copy this directory's `WORKFLOW.md` to your repo.
4. Optionally copy the `commit`, `push`, `pull`, `land`, and `linear` skills to your repo.
   - The `linear` skill expects Symphony's `linear_graphql` app-server tool for raw Linear GraphQL
     operations such as comment editing or upload flows.
5. Customize the copied `WORKFLOW.md` file for your project.
   - To get your project's slug, right-click the project and copy its URL. The slug is part of the
     URL.
   - When creating a workflow based on this repo, note that it depends on non-standard Linear
     issue statuses: "Rework", "Human Review", and "Merging". You can customize them in
     Team Settings → Workflow in Linear.
6. Follow the instructions below to install the required runtime dependencies and start the service.

## Prerequisites

We recommend using [mise](https://mise.jdx.dev/) to manage Elixir/Erlang versions.

```bash
mise install
mise exec -- elixir --version
```

## Run

```bash
git clone https://github.com/openai/symphony
cd symphony/elixir
mise trust
mise install
mise exec -- mix setup
mise exec -- mix build
mise exec -- ./bin/symphony ./WORKFLOW.md
```

## Burrito releases

Symphony ships self-contained executables built with
[Burrito](https://github.com/burrito-elixir/burrito). They embed Erlang/OTP, Elixir, and Symphony,
but still expect `codex`, `git`, and the selected tracker credentials on the target machine.

Supported release targets:

- `macos_arm64`
- `macos_x86_64`
- `linux_arm64`
- `linux_x86_64`

`v*` tags publish all four targets with checksums. A manual workflow run builds the same
artifacts without creating a release.

The `burrito-nightly` workflow builds each push to `main`, with no scheduled rebuilds.
After all four platform smoke tests pass, it updates the rolling
[`nightly` prerelease](https://github.com/openai/symphony/releases/tag/nightly),
including binaries and checksums. Nightly binaries use a `-nightly` version suffix;
the release notes identify the source commit. Stable releases remain unchanged.

After downloading the executable for your platform from a release:

```bash
chmod +x ./symphony-v0.0.1-macos_arm64
./symphony-v0.0.1-macos_arm64 ./WORKFLOW.md
```

## Configuration

Pass a custom workflow file path to `./bin/symphony` when starting the service:

```bash
./bin/symphony /path/to/custom/WORKFLOW.md
```

If no path is passed, Symphony defaults to `./WORKFLOW.md`.

Optional flags:

- `--logs-root` tells Symphony to write logs under a different directory (default: `./log`)
- `--port` also starts the Phoenix observability service (default: disabled)

The `WORKFLOW.md` file uses YAML front matter for configuration, plus a Markdown body used as the
Codex session prompt.

Minimal example:

```md
---
tracker:
  kind: linear
  provider:
    project_slug: "..."
workspace: ~/code/workspaces
hooks:
  after_create: |
    git clone git@github.com:your-org/your-repo.git .
agent:
  max_concurrent_agents: 10
  max_turns: 20
codex:
  command: codex app-server
---

You are working on an issue from the configured tracker {{ issue.identifier }}.

Title: {{ issue.title }} Body: {{ issue.description }}
```

Notes:

- If a value is missing, defaults are used.
- `tracker.kind` selects an adapter. Adapter-owned endpoint, scope, and auth settings belong under
  `tracker.provider`; the current Linear adapter still accepts the older flat `endpoint`,
  `api_key`, `project_slug`, and `assignee` aliases for compatibility.
- `tracker.required_labels` is optional. When set, an issue must have every
  configured label to dispatch or continue running. Label matching ignores
  case and surrounding whitespace. A blank configured label matches no issue.
- Safer Codex defaults are used when policy fields are omitted:
  - `codex.approval_policy` defaults to `{"reject":{"sandbox_approval":true,"rules":true,"mcp_elicitations":true}}`
  - `codex.thread_sandbox` defaults to `workspace-write`
  - `codex.turn_sandbox_policy` defaults to a `workspaceWrite` policy rooted at the current issue workspace
- `codex.turn_timeout_ms` is the maximum silence interval while a turn is streaming. Each
  app-server update resets it; it is not a total turn runtime cap.
- Supported `codex.approval_policy` values depend on the targeted Codex app-server version. In the current local Codex schema, string values include `untrusted`, `on-failure`, `on-request`, and `never`, and object-form `reject` is also supported.
- Supported `codex.thread_sandbox` values: `read-only`, `workspace-write`, `danger-full-access`.
- When `codex.turn_sandbox_policy` is set explicitly, Symphony passes the map through to Codex
  unchanged. Compatibility then depends on the targeted Codex app-server version rather than local
  Symphony validation.
- Workflows that run package managers or other commands that resolve external hosts should set
  `networkAccess: true` in `codex.turn_sandbox_policy`; otherwise DNS/network access may be denied
  by the Codex turn sandbox.
- `agent.max_turns` caps how many back-to-back Codex turns Symphony will run in a single agent
  invocation when a turn completes normally but the issue is still in an active state. Default: `20`.
- If the Markdown body is blank, Symphony uses a default prompt template that includes the issue
  identifier, title, and body.
- Use `hooks.after_create` to bootstrap a fresh workspace. For a Git-backed repo, you can run
  `git clone ... .` there, along with any other setup commands you need.
- If a hook needs `mise exec` inside a freshly cloned workspace, trust the repo config and fetch
  the project dependencies in `hooks.after_create` before invoking `mise` later from other hooks.
- For the Linear adapter, `tracker.provider.api_key` reads from `LINEAR_API_KEY` when unset or
  when value is `$LINEAR_API_KEY`. The legacy flat `tracker.api_key` alias behaves the same way.
- Do not put a literal tracker token in a repo-owned `WORKFLOW.md` if Codex can read that
  workspace. Use `$VAR`/host-side secret references so Symphony can keep the token out of the
  child environment.
- For path values, `~` is expanded to the home directory.
- For env-backed path values, use `$VAR`. `workspace` resolves `$VAR` before path handling,
  while `codex.command` stays a shell command string and any `$VAR` expansion there happens in the
  launched shell.

```yaml
tracker:
  provider:
    api_key: $LINEAR_API_KEY
workspace: $SYMPHONY_WORKSPACE_ROOT
hooks:
  after_create: |
    git clone --depth 1 "$SOURCE_REPO_URL" .
codex:
  command: "$CODEX_BIN --config 'model=\"gpt-5.5\"' app-server"
```

- If `WORKFLOW.md` is missing or has invalid YAML at startup, Symphony does not boot.
- If a later reload fails, Symphony keeps running with the last known good workflow and logs the
  reload error until the file is fixed.
- `server.port` or CLI `--port` enables the optional Phoenix LiveView dashboard and JSON API at
  `/`, `/api/v1/state`, `/api/v1/<issue_identifier>`, and `/api/v1/refresh`.

### Linear adapter profile

- Config: use `tracker.kind: linear` with `tracker.provider.endpoint` (default
  `https://api.linear.app/graphql`), `api_key` (defaults to `LINEAR_API_KEY` and accepts
  `$VAR`), required `project_slug`, and optional `assignee` (a Linear user ID or `me`,
  defaulting to `LINEAR_ASSIGNEE`).
  The legacy flat `tracker.endpoint`, `api_key`, `project_slug`, and `assignee` aliases remain
  supported. `required_labels`, `active_states`, and `terminal_states` stay under `tracker`.
- Scope and paging: candidate reads filter the configured project slug and requested state names,
  following Linear pages of 50. ID refreshes are also project-scoped and batch up to 50 IDs. Empty
  state/ID lists return `{:ok, []}` without a Linear request.
- Identity and normalization: `issue.id` is the Linear issue ID and `issue.native_ref` is currently
  `nil`. Records missing a nonblank ID, identifier, title, or state are dropped from candidate
  pages and fail ID refreshes. State keeps Linear's spelling; integer priorities are preserved and
  other priority values become `nil`; RFC 3339 timestamps are parsed and unusable timestamps become
  `nil`. Labels are trimmed, lowercased, deduplicated, and blanks are dropped; blockers come from
  inverse `blocks` relations.
- Dispatchability: the adapter marks an issue dispatchable only when optional assignee routing
  matches and a `Todo` issue has no non-terminal blocker. The generic scheduler then applies
  active/terminal states, required labels, claims, retries, and concurrency.
- Tool: the Linear adapter advertises `linear_graphql`, accepting either a raw query string or an
  object with nonblank `query` and optional object `variables`. Symphony executes it host-side
  with the session-bound endpoint/token and strips declared token environment variables from the
  Codex child. `project_slug` scopes scheduler reads, not raw tool calls; the tool can access
  whatever the configured Linear token can access.
- Responsibility and errors: `linear_graphql` adds no idempotency key, retry, scope guard, or
  rate-limit policy, so workflows own idempotent mutations and handling provider errors. Read/config
  failures use `{:error, :missing_linear_api_token}`, `{:error, :missing_linear_project_slug}`,
  `{:error, :invalid_linear_endpoint}`, `{:error, :invalid_linear_assignee}`,
  `{:error, :missing_linear_viewer_identity}`, `{:error, {:linear_api_status, status}}`,
  `{:error, {:linear_api_request, reason}}`, `{:error, {:linear_graphql_errors, errors}}`,
  `{:error, :linear_unknown_payload}`, or `{:error, :linear_missing_end_cursor}`. Tool results
  are maps with `"success"`, JSON-string `"output"`, and text `"contentItems"`; invalid
  arguments, missing auth, and transport failures return `"success" => false` with
  `{"error": {"message": ...}}`, while top-level GraphQL errors preserve the response body with
  `"success" => false`.
  For portable reporting, map missing/invalid token, project, endpoint, assignee, or viewer errors
  to `tracker_config` or `tracker_auth`, request failures to `tracker_transport`, non-200 responses to
  `tracker_response` (`429` is `tracker_rate_limited`), GraphQL/unknown payload failures to
  `tracker_payload`, and missing cursors to `tracker_pagination`; logs and tool responses carry the
  human-readable provider detail.

### GitHub Issues adapter

- Config: use `tracker.kind: github` with required `tracker.provider.repo` in `owner/repo` form,
  optional `token` (defaults to `GITHUB_TOKEN` and accepts `$VAR`), and optional `api_url`
  (default `https://api.github.com`, HTTPS only). Set explicit `active_states` and
  `terminal_states`; active entries may be `open` and terminal entries may be `closed`.
- Reads and identity: polling is scoped to the configured repository; `issue.id` is the
  repository issue number, `issue.identifier` is `GH-<number>`, hidden or deleted `404` issues are
  omitted on refresh, and pull requests returned by the Issues API are not dispatchable.
- Tool and auth: `github_api` accepts a relative REST `path` plus optional `params` and JSON
  `body`; Symphony executes it host-side with the session-bound token, removes configured tracker
  credentials and provider authentication aliases from the Codex child, and leaves raw tool access
  limited by that token's GitHub permissions.

### Jira Cloud adapter

- Config: use `tracker.kind: jira` with provider `base_url`, `email`, `api_token`, and required
  `project_key`; the first three default to `JIRA_BASE_URL`, `JIRA_EMAIL`, and `JIRA_API_TOKEN`
  and accept `$VAR`. Set explicit Jira-native `active_states` and `terminal_states`.
- Issues and reads: candidate reads and ID refreshes stay scoped to the configured project and
  requested statuses; `issue.id` is Jira's immutable ID and `issue.identifier` is the issue key.
- Blockers: inward `Blocks` links populate `blocked_by`; issues in Jira's `new` status category
  wait until blockers reach configured terminal states, while in-progress categories keep running.
- Tool: `jira_rest` sends relative `/rest/api/3/` requests host-side with configured Basic auth,
  strips token environment variables from Codex, and can reach whatever the Jira credential can.

### Asana adapter

- Config: use `tracker.kind: asana` with required `tracker.provider.project_gid`, optional
  `endpoint` (default `https://app.asana.com/api/1.0`), and `api_key` (defaults to `ASANA_PAT` and
  accepts `$VAR`); `active_states` and `terminal_states` are project section names.
- Scope: Symphony polls tasks in the configured project, treats their section as state, and omits
  deleted or out-of-project tasks during ID refreshes.
- Tool: `asana_api` sends relative Asana REST requests host-side with the configured auth; Symphony
  strips `ASANA_PAT` and configured token variables from the Codex child, while raw tool calls are
  not limited to the configured project.

### GitLab adapter

- Configure `tracker.kind: gitlab` with `tracker.provider.project_path`, optional `api_url`, and
  `api_key` (default `GITLAB_PAT`); use `opened` and `closed` tracker states.
- Symphony reads project issues by IID and exposes route-safe `GL-<iid>` identifiers.
- `gitlab_api` forwards raw GitLab REST requests with host-side auth and keeps configured tracker
  credentials and provider authentication aliases out of the Codex child.

## Web dashboard

The observability UI now runs on a minimal Phoenix stack:

- LiveView for the dashboard at `/`
- JSON API for operational debugging under `/api/v1/*`
- Bandit as the HTTP server
- Phoenix dependency static assets for the LiveView client bootstrap
- Tracker issue identifiers link to the tracker-provided URL when it uses `http` or `https`

## Project Layout

- `lib/`: application code and Mix tasks
- `test/`: ExUnit coverage for runtime behavior
- `WORKFLOW.md`: in-repo workflow contract used by local runs
- `../.codex/`: repository-local Codex skills and setup helpers

## Testing

```bash
make all
```

Run the real external end-to-end test only when you want Symphony to create disposable Linear
resources and launch a real `codex app-server` session:

```bash
cd elixir
export LINEAR_API_KEY=...
make e2e
```

Optional environment variables:

- `SYMPHONY_LIVE_LINEAR_TEAM_KEY` defaults to `SYME2E`
- `SYMPHONY_LIVE_SSH_WORKER_HOSTS` uses those SSH hosts when set, as a comma-separated list

`make e2e` runs two live scenarios:
- one with a local worker
- one with SSH workers

If `SYMPHONY_LIVE_SSH_WORKER_HOSTS` is unset, the SSH scenario uses `docker compose` to start two
disposable SSH workers on `localhost:<port>`. The live test generates a temporary SSH keypair,
mounts the host `~/.codex/auth.json` into each worker, verifies that Symphony can talk to them
over real SSH, then runs the same orchestration flow against those worker addresses. This keeps
the transport representative without depending on long-lived external machines.

Set `SYMPHONY_LIVE_SSH_WORKER_HOSTS` if you want `make e2e` to target real SSH hosts instead.

The live test creates a temporary Linear project and issue, writes a temporary `WORKFLOW.md`, runs
a real agent turn, verifies the workspace side effect, requires Codex to comment on and close the
Linear issue, then marks the project completed so the run remains visible in Linear.

Run the opt-in GitHub Issues live test with a disposable/scratch repository:

```bash
cd elixir
export SYMPHONY_LIVE_GITHUB_REPO=owner/scratch-repo
export GITHUB_TOKEN=...
SYMPHONY_RUN_GITHUB_LIVE_E2E=1 mix test test/symphony_elixir/github_live_e2e_test.exs
```

Run the opt-in Jira Cloud live test against a disposable project whose credential can browse,
create, comment on, transition, and delete issues:

```bash
cd elixir
export JIRA_BASE_URL=https://your-site.atlassian.net
export JIRA_EMAIL=...
export JIRA_API_TOKEN=...
export SYMPHONY_LIVE_JIRA_PROJECT_KEY=TEST
SYMPHONY_RUN_JIRA_LIVE_E2E=1 mix test test/symphony_elixir/jira_live_e2e_test.exs
```

Run the opt-in Asana live E2E against disposable Asana resources:

```bash
cd elixir
export ASANA_PAT=...
export SYMPHONY_LIVE_ASANA_WORKSPACE_GID=...
# Required only when the workspace is an organization:
# export SYMPHONY_LIVE_ASANA_TEAM_GID=...
SYMPHONY_RUN_ASANA_LIVE_E2E=1 mix test test/symphony_elixir/asana_live_e2e_test.exs
```

Run the opt-in GitLab live E2E against a disposable project:

```bash
cd elixir
export GITLAB_PAT=...
export SYMPHONY_LIVE_GITLAB_PROJECT_ID=...
SYMPHONY_RUN_GITLAB_LIVE_E2E=1 mix test test/symphony_elixir/gitlab_live_e2e_test.exs
```

## FAQ

### Why Elixir?

Elixir is built on Erlang/BEAM/OTP, which is great for supervising long-running processes. It has an
active ecosystem of tools and libraries. It also supports hot code reloading without stopping
actively running subagents, which is very useful during development.

### What's the easiest way to set this up for my own codebase?

Launch `codex` in your repo, give it the URL to the Symphony repo, and ask it to set things up for
you.

## License

This project is licensed under the [Apache License 2.0](../LICENSE).

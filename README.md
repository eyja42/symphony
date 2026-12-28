# Symphony

Symphony turns project work into isolated, autonomous implementation runs, allowing teams to manage
work instead of supervising coding agents.

[![Symphony demo video preview](.github/media/symphony-demo-poster.jpg)](https://player.vimeo.com/video/1186371009?h=5626e4b899)

_In this [demo video](https://player.vimeo.com/video/1186371009?h=5626e4b899), Symphony monitors a Linear board for work and spawns agents to handle the tasks. The agents complete the tasks and provide proof of work: CI status, PR review feedback, complexity analysis, and walkthrough videos. When accepted, the agents land the PR safely. Engineers do not need to supervise Codex; they can manage the work at a higher level._

> [!WARNING]
> Symphony is a low-key engineering preview for testing in trusted environments.

## Running Symphony

### 个人 GitHub 仓库

在 Windows 或 Linux 的个人部署中，可在已推送首个提交的仓库内执行 `symphony init`。
每个仓库运行一个官方调度器。个人总看板用同一组 Issue 字段展示进度和待审批事项。
将 `Symphony Status` 从 `Todo` 改为 `Queued` 才会开工。
每次派发时，Worker 和 Reviewer 都会收到最新工单正文及按时间排列的全部 Issue 评论。
修订优先恢复原 Worker。若桌面端占用已完成的会话，Symphony 可从其历史分叉并继续使用原 PR。
在宿主的工作流中，`workspace` 指定工单工作区的父目录。
需要编辑项目技能或共享缓存时，可按名称[为 Worker 开放额外目录](elixir/README.md#worker-可写目录)。Reviewer 仍为只读。
接入、授权和审查流程见 [Elixir 使用说明](elixir/README.md#个人仓库接入)。

### Requirements

Symphony works best in codebases that have adopted
[harness engineering](https://openai.com/index/harness-engineering/). Symphony is the next step --
moving from managing coding agents to managing work that needs to get done.

### Option 1. Make your own

Tell your favorite coding agent to build Symphony in a programming language of your choice:

> Implement Symphony according to the following spec:
> https://github.com/openai/symphony/blob/main/SPEC.md

### Option 2. Use our experimental reference implementation

Check out [elixir/README.md](elixir/README.md) for instructions on how to set up your environment
and run the Elixir-based Symphony implementation. You can also ask your favorite coding agent to
help with the setup:

> Set up Symphony for my repository based on
> https://github.com/openai/symphony/blob/main/elixir/README.md

---

## License

This project is licensed under the [Apache License 2.0](LICENSE).

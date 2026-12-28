defmodule SymphonyElixir.GitHubIssueFields.Runner do
  @moduledoc "按工单派遣单一角色。完成一个正式 Codex 回合即归还原版调度器。"
  alias SymphonyElixir.Codex.AppServer
  alias SymphonyElixir.{Config, PromptBuilder}
  alias SymphonyElixir.GitHubIssueFields.{Checkout, CodexRunner, Lifecycle, Policy, Runtime}

  @doc "重读当前工单以恢复角色。没有新的开发任务时仅执行交接，不启动 Codex。"
  @spec run(map(), keyword()) :: :ok | {:error, term()}
  def run(issue, opts) do
    with {:ok, ctx} <- Runtime.context(), {:ok, job} <- Lifecycle.take(ctx, issue) do
      case Checkout.prepare(job) do
        {:ok, path} ->
          run_session(Map.put(job, :path, path), opts)

        {:error, reason} when reason in [:revision_workspace_missing, :revision_workspace_mismatch] and job.mode == :revise ->
          Lifecycle.blocked(job, "无法恢复原修订工作区，请检查本地文件或选择 Rework。")

        {:error, _} = error ->
          error
      end
    end
  end

  defp run_session(job, opts) do
    if opts[:on_workspace], do: opts[:on_workspace].(job.path)

    # 配置重载失败时，不能用缓存的旧目录权限启动新回合。
    with :ok <- Config.validate!(),
         {:ok, settings} <- Config.settings(),
         {:ok, roots} <- Policy.writable_roots(settings.permissions, job.role, job.path) do
      {isolated, direct} = CodexRunner.split_roots(job.role, job.path, roots)

      binding = %{
        tracker_settings: Map.put(settings.tracker, :assignment, job),
        tool_specs: Policy.tools(job.role, settings.permissions),
        turn_sandbox_policy: CodexRunner.turn_policy(job.role, job.path, direct),
        isolated_roots: isolated
      }

      prompt_opts = Keyword.merge(opts, writable_roots: roots, isolated_roots: isolated)

      case AppServer.run_project(job.issue, &prompt(job, prompt_opts, &1), binding, opts) do
        {:ok, _} -> :ok
        {:error, _} = error -> error
      end
    end
  end

  @doc "每次派发都提供当前工单和完整讨论，只有新会话需要角色说明。"
  @spec prompt(map(), keyword(), :continued | :fresh) :: String.t()
  def prompt(job, opts, session) do
    intro = "你是由 Symphony 调度的 Agent，当前处于无人值守的工作流程中。你正在处理来自任务跟踪系统的一张工单。"
    task = PromptBuilder.build_prompt(job.issue, opts)
    pr = if job.pr, do: "PR：#{job.pr.url}"
    revision = if job.mode == :revise, do: "本次决定为 Revise，请继续修订原 PR。"
    role = if session == :fresh, do: String.trim(instructions(job.role))

    isolated = Keyword.get(opts, :isolated_roots, %{})
    directories = if map_size(isolated) > 0, do: "以下目录请用 symphony_exec_in_root 按名称在独立的 Windows 沙箱中修改，Git 提交仍在原工作区完成。\n#{Jason.encode!(isolated)}"

    [intro, String.trim(task), discussion(job.history.comments), pr, revision, directories, role]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp discussion([]), do: nil

  defp discussion(comments) do
    "工单讨论（从早到晚）\n\n" <> Enum.map_join(comments, "\n\n", fn {author, text} -> "@#{author}\n#{text}" end)
  end

  defp instructions(:review) do
    """
    你是 Review Agent，请独立审查当前工作区中的 PR 实现。
    从用户的目标和实际使用过程出发，严格核对工单要求。即使实现逐条达标，用户了解其中的隐含前提、额外操作和长期代价后，仍可能无法接受哪些地方？
    只针对实现可能偏离用户预期的地方提出意见，说明具体场景、依据和影响。即使工单没有明说，也要提出有依据的疑虑，并标明哪些是推断、需要用户确认。
    不向 Working Agent 推荐替代实现或指定修复方式。
    调用 symphony_submit_review 提交审查依据（evidence）和建议（next_action）。
    """
  end

  defp instructions(:working) do
    """
    你是 Working Agent，负责实现和验证。
    在当前分支完成本地提交后，调用 symphony_submit_work 提交实现摘要（summary）和验证结果（verification）。
    """
  end
end

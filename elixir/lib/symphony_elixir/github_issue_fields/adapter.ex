defmodule SymphonyElixir.GitHubIssueFields.Adapter do
  @moduledoc "在单仓库范围内把 GitHub Issue 字段转换成官方调度器的输入。"
  @behaviour SymphonyElixir.Tracker
  alias SymphonyElixir.GitHubIssueFields.{AppToken, Issues, Runtime}

  @impl true
  def validate_config(%{provider: provider}) do
    with {:ok, _} <- AppToken.load(provider), do: :ok
  end

  @impl true
  def secret_environment_names(_), do: []

  @impl true
  def fetch_issues_by_states(states) do
    if Enum.any?(states, &(&1 in ["Queued", "In Progress"])) do
      with {:ok, ctx} <- Runtime.context(),
           {:ok, issues} <- Issues.open(ctx.app) do
        Runtime.observed(issues)
        {:ok, Enum.filter(issues, &(&1.dispatchable and &1.state in states))}
      end
    else
      # 仅清理本适配器创建的工作区，启动时无需枚举整个仓库的历史工单。
      {:ok, []}
    end
  end

  @impl true
  def fetch_issues_by_ids(ids) do
    with {:ok, ctx} <- Runtime.context(), do: Issues.by_ids(ctx.app, ids)
  end
end

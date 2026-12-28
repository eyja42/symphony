defmodule SymphonyElixir.GitHubIssueFields.Issues do
  @moduledoc "只从一个仓库查询 Issue 和账户字段。分页或权限异常不能被解释为工单消失。"
  alias SymphonyElixir.GitHubIssueFields.{API, AppToken}
  alias SymphonyElixir.Tracker.Issue

  @statuses ["Todo", "Queued", "In Progress", "Human Review", "Merging", "Done"]
  @decisions ~w(待决定 Revise Rework Merge)
  @fields %{"Symphony Status" => @statuses, "Symphony Decision" => @decisions}
  @info """
  query Setup($owner:String!, $repo:String!, $after:String) {
    repository(owner:$owner,name:$repo) {
      nameWithOwner isArchived hasIssuesEnabled defaultBranchRef { name }
      issueFields(first:50,after:$after) {
        pageInfo {hasNextPage endCursor}
        nodes { ... on IssueFieldSingleSelect {name fullDatabaseId options {name}} }
      }
    }
  }
  """
  @values """
  id number title body url state createdAt updatedAt
  issueFieldValues(first:100) {
    pageInfo {hasNextPage}
    nodes { ... on IssueFieldSingleSelectValue {field {... on IssueFieldSingleSelect { name }} name}}
  }
  """
  @list """
  query Work($owner:String!,$repo:String!,$after:String) {
    repository(owner:$owner,name:$repo){
      issues(first:50,states:[OPEN],after:$after,orderBy:{field:CREATED_AT,direction:ASC}){
        pageInfo{hasNextPage endCursor}
        nodes { #{@values} }
      }
    }
  }
  """

  @doc "验证仓库归属、默认分支和两组字段选项，返回仅在运行时使用的字段编号。"
  @spec setup(AppToken.t()) :: {:ok, map()} | {:error, term()}
  def setup(app) do
    with {:ok, nodes} <- pages(app, @info, "issueFields", nil, []),
         fields = Map.new(nodes, &{&1["name"], &1}),
         true <- Enum.all?(@fields, fn {name, values} -> valid?(fields[name], values) end) do
      {:ok, Map.new(@fields, fn {name, _} -> {name, String.to_integer(to_string(fields[name]["fullDatabaseId"]))} end)}
    else
      false -> {:error, :invalid_issue_fields}
      error -> error
    end
  end

  defp valid?(%{"fullDatabaseId" => id, "options" => options}, values) when is_list(options) do
    Regex.match?(~r/\A[1-9]\d*\z/, to_string(id)) and values -- Enum.map(options, & &1["name"]) == []
  end

  defp valid?(_, _), do: false

  @doc "扫描未关闭工单。没有有效 Symphony Status 的条目不参与任何处理。"
  @spec open(AppToken.t()) :: {:ok, [Issue.t()]} | {:error, term()}
  def open(app) do
    with {:ok, nodes} <- pages(app, @list, "issues", nil, []),
         {:ok, issues} <- decode(app, nodes) do
      {:ok, Enum.filter(issues, &(&1.state in @statuses))}
    end
  end

  defp pages(app, query, key, cursor, acc) do
    with {:ok, %{"repository" => repo}} when is_map(repo) <- API.graphql(app, query, Map.put(vars(app), :after, cursor)),
         :ok <- check_repo(repo, app.repo),
         %{"nodes" => nodes, "pageInfo" => info} when is_list(nodes) <- repo[key],
         true <- Enum.all?(nodes, &is_map/1) do
      case info do
        %{"hasNextPage" => false} -> {:ok, Enum.concat(Enum.reverse([nodes | acc]))}
        %{"hasNextPage" => true, "endCursor" => next} when is_binary(next) and next != cursor -> pages(app, query, key, next, [nodes | acc])
        _ -> {:error, :invalid_github_page}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_github_response}
    end
  end

  defp check_repo(%{"isArchived" => true}, _), do: {:error, :archived}
  defp check_repo(%{"hasIssuesEnabled" => false}, _), do: {:error, :issues_disabled}
  defp check_repo(%{"defaultBranchRef" => nil}, _), do: {:error, :empty_repository}
  defp check_repo(%{"nameWithOwner" => actual}, expected) when actual != expected, do: {:error, :different_repository}
  defp check_repo(_, _), do: :ok
  defp vars(app), do: %{owner: app.owner, repo: Path.basename(app.repo)}

  @doc "用不可变的节点 ID 回读任务，拒绝转移到其他仓库的 Issue。"
  @spec by_ids(AppToken.t(), [String.t()]) :: {:ok, [Issue.t()]} | {:error, term()}
  def by_ids(app, ids) do
    query = "query Refresh($ids:[ID!]!){nodes(ids:$ids){... on Issue{ #{@values} }}}"

    ids
    |> Enum.chunk_every(50)
    |> Enum.reduce_while({:ok, []}, fn batch, {:ok, acc} ->
      with {:ok, %{"nodes" => nodes}} when is_list(nodes) <- API.graphql(app, query, %{ids: batch}),
           {:ok, issues} <- decode(app, Enum.reject(nodes, &is_nil/1)) do
        {:cont, {:ok, acc ++ issues}}
      else
        {:error, _} = e -> {:halt, e}
        _ -> {:halt, {:error, :invalid_github_response}}
      end
    end)
  end

  @doc "执行动作前重新读取工单，禁止用调度时的旧状态授权。"
  @spec current(AppToken.t(), Issue.t()) :: {:ok, Issue.t()} | {:error, term()}
  def current(app, issue) do
    case by_ids(app, [issue.id]) do
      {:ok, [%{id: id} = fresh]} when id == issue.id -> {:ok, fresh}
      {:error, _} = error -> error
      _ -> {:error, :issue_missing}
    end
  end

  defp decode(app, nodes) do
    Enum.reduce_while(nodes, {:ok, []}, fn node, {:ok, acc} ->
      case normalize(app.repo, node) do
        {:ok, issue} -> {:cont, {:ok, [issue | acc]}}
        error -> {:halt, error}
      end
    end)
  end

  @doc "将 Issue 转为官方 Tracker 模型，保留仓库、工单号及当前决定，忽略标签。"
  @spec normalize(String.t(), map()) :: {:ok, Issue.t()} | {:error, atom()}
  def normalize(
        repo,
        %{
          "id" => id,
          "number" => number,
          "state" => state,
          "url" => url,
          "title" => title,
          "issueFieldValues" => %{"nodes" => fields, "pageInfo" => %{"hasNextPage" => false}}
        } = row
      )
      when is_binary(id) and is_integer(number) and number > 0 and is_binary(title) and state in ["OPEN", "CLOSED"] and
             is_list(fields) do
    values = for %{"field" => %{"name" => field}, "name" => value} <- fields, into: %{}, do: {field, value}
    status = status(state, values)

    if url == "https://github.com/#{repo}/issues/#{number}" do
      {:ok,
       %Issue{
         id: id,
         identifier: "#{String.replace(repo, "/", "-")}-#{number}",
         state: status,
         title: title,
         description: row["body"] || "",
         url: url,
         dispatchable: status in ["Queued", "In Progress"],
         created_at: timestamp(row["createdAt"]),
         updated_at: timestamp(row["updatedAt"]),
         native_ref: %{repository: repo, number: number, decision: values["Symphony Decision"], tracker: :github_issue_fields}
       }}
    else
      {:error, :different_repository}
    end
  end

  def normalize(_, _), do: {:error, :invalid_github_response}
  defp status("CLOSED", _), do: "Closed"
  defp status("OPEN", values), do: values["Symphony Status"]
  defp timestamp(nil), do: nil

  defp timestamp(iso) do
    {:ok, dt, _} = DateTime.from_iso8601(iso)
    dt
  end

  @doc "只更新目标字段。送审时同一请求清除旧决定；网络断开时先核对实际值。"
  @spec move(map(), Issue.t(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def move(ctx, issue, status, decision \\ nil) when status in @statuses and decision in [nil, "待决定"] do
    updates = for {key, value} <- [{"Symphony Status", status}, {"Symphony Decision", decision}], value != nil, do: %{field_id: Map.fetch!(ctx.fields, key), value: value}
    path = "/repos/#{ctx.app.repo}/issues/#{issue.native_ref.number}/issue-field-values"

    case API.request(ctx.app, :post, path, json: %{issue_field_values: updates}) do
      {:ok, values} when is_list(values) ->
        confirm_values(updates, values)

      {:error, :github_api_request} = e ->
        confirm_remote(ctx.app, issue, status, decision, e)

      {:error, _} = e ->
        e

      _ ->
        {:error, :invalid_github_response}
    end
  end

  defp confirm_values(updates, values) do
    remote = Map.new(values, &{&1["issue_field_id"], get_in(&1, ["single_select_option", "name"])})
    if Enum.all?(updates, &(remote[&1.field_id] == &1.value)), do: :ok, else: {:error, :unconfirmed_update}
  end

  defp confirm_remote(app, issue, status, decision, error) do
    case current(app, issue) do
      {:ok, %{state: ^status, native_ref: %{decision: value}}} when is_nil(decision) or value == decision -> :ok
      _ -> error
    end
  end

  @doc "只在已确认合并后关闭 Issue。"
  @spec close(AppToken.t(), Issue.t()) :: :ok | {:error, term()}
  def close(app, issue) do
    case API.request(app, :patch, "/repos/#{app.repo}/issues/#{issue.native_ref.number}", json: %{state: "closed", state_reason: "completed"}) do
      {:ok, %{"state" => "closed"}} -> :ok
      {:error, _} = error -> error
      _ -> {:error, :unconfirmed_close}
    end
  end
end

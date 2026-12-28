defmodule SymphonyElixir.GitHubIssueFields.Policy do
  @moduledoc "定义宿主代办的写入请求。身份、目标、分支和提交由宿主绑定。"
  alias SymphonyElixir.{Config, Workflow}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.GitHubIssueFields.{API, History, Issues, Lifecycle, Runtime}

  @optional ~w(create_issue edit_requirements)
  @doc "按角色校验工作流权限，只有 Worker 可以声明具名目录。"
  @spec valid?(map()) :: boolean()
  def valid?(permissions) do
    Enum.all?(permissions, fn {role, actions} ->
      role in ~w(working review) and is_map(actions) and
        Enum.all?(actions, fn
          {"writable_roots", roots} when role == "working" and is_map(roots) -> Enum.all?(roots, &valid_root?/1)
          {action, value} -> action in @optional and is_boolean(value)
        end)
    end)
  end

  defp valid_root?({name, path}) when is_binary(name) and is_binary(path) do
    String.trim(name) != "" and String.trim(path) != "" and not String.contains?(path, [<<0>>, "\n", "\r"]) and
      Path.type(path) != :volumerelative and ".." not in Path.split(path) and not String.starts_with?(path, "~")
  end

  defp valid_root?(_), do: false

  @doc "按本次检出目录展开宿主授权。只为 Worker 准备目录，拒绝工作树中的链接重定向。"
  @spec writable_roots(map(), :working | :review, Path.t()) :: {:ok, map()} | {:error, term()}
  def writable_roots(permissions, role, dir) do
    roots = get_in(permissions, ["working", "writable_roots"]) || %{}

    Enum.reduce_while(roots, {:ok, %{}}, fn {name, path}, {:ok, paths} ->
      expanded = Path.expand(path, dir)

      if role == :review or prepare_directory(expanded) == :ok do
        {:cont, {:ok, Map.put(paths, name, expanded)}}
      else
        {:halt, {:error, {:unsafe_writable_root, name, expanded}}}
      end
    end)
  end

  # 逐层检查，既不跟随 Windows 目录联接，也不解析可能成环的符号链接。
  defp prepare_directory(path) do
    path
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.reduce_while(:ok, fn part, :ok ->
      stat =
        case File.lstat(part) do
          {:error, :enoent} ->
            # 多个 Worker 可能同时创建同一缓存，以创建后复查的目录类型为准。
            File.mkdir(part)
            File.lstat(part)

          result ->
            result
        end

      case stat do
        {:ok, %File.Stat{type: :directory}} -> {:cont, :ok}
        _ -> {:halt, :error}
      end
    end)
  end

  @doc "复核当前 Worker、工作流授权和目录本身。命令参数不能选择宿主路径或沙箱策略。"
  @spec root_command(map(), String.t(), term()) :: {:ok, Path.t(), [String.t()]} | {:error, :permission_revoked}
  def root_command(binding, thread, args) do
    with nil <- Process.get({__MODULE__, thread}),
         %{role: :working, path: dir} = job <- binding.tracker_settings.assignment,
         %{"root" => name, "command" => [_ | _] = command} when map_size(args) == 2 <- args,
         true <- Enum.all?(command, &is_binary/1),
         path when is_binary(path) <- binding.isolated_roots[name],
         {:ok, permissions} <- current_permissions(job),
         configured when is_binary(configured) <- get_in(permissions, ["working", "writable_roots", name]),
         ^path <- Path.expand(configured, dir),
         :ok <- prepare_directory(path) do
      {:ok, path, command}
    else
      _ -> {:error, :permission_revoked}
    end
  end

  @doc "每个角色只发布自己的成果。可选工具默认不提供。"
  @spec tools(atom(), map()) :: [map()]
  def tools(role, permissions) do
    primary =
      case role do
        :working -> tool("submit_work", "Symphony 推送当前分支的本地提交并创建或更新 PR，完成本次交付。", ~w(summary verification))
        :review -> tool("submit_review", "Merge 建议合并，Revise 在原 PR 修订，Rework 从头重做。", ~w(evidence next_action))
      end

    additional =
      for name <- @optional, get_in(permissions, [Atom.to_string(role), name]) == true do
        description = if name == "create_issue", do: "为本仓库创建新工单。", else: "修改当前工单的标题与需求。"
        tool(name, description, ~w(title body))
      end

    [primary | additional]
  end

  defp tool(name, description, fields) do
    properties =
      Map.new(fields, fn
        "next_action" -> {"next_action", %{type: "string", enum: ~w(Revise Rework Merge)}}
        key -> {key, %{type: "string"}}
      end)

    schema = %{type: "object", properties: properties, required: fields, additionalProperties: false}
    %{name: "symphony_" <> name, description: description, inputSchema: schema}
  end

  @doc "在实际写入前复核当前配置和目标状态，拒绝覆盖审批、注入注释或在交接后追加动作。"
  @spec execute(map(), String.t(), String.t(), map()) :: :ok | {:error, term()}
  def execute(binding, thread, name, args) do
    job = binding.tracker_settings.assignment

    with nil <- Process.get({__MODULE__, thread}),
         %{inputSchema: %{required: keys}} <- Enum.find(binding.tool_specs, &(&1.name == name)),
         true <- is_map(args) and map_size(args) == length(keys) and Enum.all?(keys, &History.visible?(args[&1])),
         :ok <- allowed(job, name),
         {:ok, %{state: "In Progress"}} <- Issues.current(job.app, job.issue),
         :ok <- perform(job, thread, name, args) do
      if name in ~w(symphony_submit_work symphony_submit_review), do: Process.put({__MODULE__, thread}, :submitted)
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_payload_or_expired_assignment}
    end
  end

  defp allowed(job, name) do
    with {:ok, permissions} <- current_permissions(job),
         true <- Enum.any?(tools(job.role, permissions), &(&1.name == name)) do
      :ok
    else
      _ -> {:error, :permission_revoked}
    end
  end

  defp current_permissions(job) do
    with {:ok, %{app: app}} when app == job.app <- Runtime.context(),
         {:ok, wf} <- Workflow.load(),
         {:ok, %{tracker: %{kind: "github_issue_fields", provider: p}} = settings} <- Schema.parse(wf.config),
         true <- p == Config.settings!().tracker.provider do
      {:ok, settings.permissions}
    else
      _ -> {:error, :permission_revoked}
    end
  end

  defp perform(%{role: :working} = job, thread, "symphony_submit_work", a), do: Lifecycle.submit(job, thread, a["summary"], a["verification"])

  defp perform(%{role: :review} = job, _, "symphony_submit_review", %{"next_action" => action, "evidence" => evidence}) when action in ~w(Revise Rework Merge) do
    if Regex.match?(~r/Next-Action\s*:/i, evidence), do: {:error, :conflicting_next_action}, else: Lifecycle.review(job, evidence, action)
  end

  defp perform(job, _, "symphony_create_issue", a), do: write(job, :post, "issues", a)
  defp perform(job, _, "symphony_edit_requirements", a), do: write(job, :patch, "issues/#{job.issue.native_ref.number}", a)
  defp perform(_, _, _, _), do: {:error, :invalid_action}

  defp write(job, method, path, args) do
    with {:ok, _} <- API.request(job.app, method, "/repos/#{job.app.repo}/" <> path, json: args), do: :ok
  end
end

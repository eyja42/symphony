defmodule SymphonyElixir.GitHubIssueFields.CodexRunner do
  @moduledoc "正式本地会话复用用户 Codex 配置。角色授权由宿主工具控制，终端允许联网。"
  alias SymphonyElixir.GitHubIssueFields.Policy

  @doc "解析桌面版与命令行安装位置，避免后台实例缺少桌面端临时 PATH。"
  @spec executable() :: Path.t() | nil
  def executable do
    case {:os.type(), System.get_env("LOCALAPPDATA")} do
      {{:win32, _}, local} when is_binary(local) ->
        System.find_executable("codex.exe") ||
          Path.join(local, "OpenAI/Codex/bin/*/codex.exe")
          |> Path.expand()
          |> Path.wildcard()
          |> Enum.max_by(&File.stat!(&1).mtime, fn -> nil end)

      _ ->
        System.find_executable("codex")
    end
  end

  @doc "启动当前用户的 app-server，不注册仅对本进程有效的命名权限。"
  @spec open_port(Path.t(), pos_integer()) :: {:ok, port()} | {:error, atom()}
  def open_port(dir, line_bytes) do
    case executable() do
      nil ->
        {:error, :codex_not_found}

      exe ->
        opts = [:binary, :exit_status, :hide, cd: String.to_charlist(dir), line: line_bytes] ++ launch_options()
        {:ok, Port.open({:spawn_executable, String.to_charlist(exe)}, opts)}
    end
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :codex_launch_failed}
  end

  defp launch_options do
    args = ["app-server", "--stdio"]
    env = for name <- ~w(CODEX_THREAD_ID CODEX_INTERNAL_ORIGINATOR_OVERRIDE GH_TOKEN GITHUB_TOKEN), do: {String.to_charlist(name), false}
    [args: Enum.map(args, &String.to_charlist/1), env: env]
  end

  @doc "使用桌面端可直接恢复的原生沙箱。新建与修订使用相同角色权限。"
  @spec sandbox(:working | :review) :: String.t()
  def sandbox(:working), do: "workspace-write"
  def sandbox(:review), do: "read-only"

  @doc "保留工作区与 Git 写权限，只有开发回合叠加宿主指定的目录。"
  @spec turn_policy(:working | :review, Path.t(), map()) :: map()
  def turn_policy(:working, dir, roots) do
    writable = Enum.uniq([Path.join(dir, ".git") | Map.values(roots)])
    %{type: "workspaceWrite", writableRoots: writable, networkAccess: true, excludeTmpdirEnvVar: true, excludeSlashTmp: true}
  end

  def turn_policy(:review, _dir, _roots), do: %{type: "readOnly", networkAccess: true}

  @doc "修订优先续用原线程。返回实际接手的线程 ID 和是否已带入历史。"
  @spec start_thread(Path.t(), map(), function()) :: {:ok, String.t(), :continued | :fresh} | {:error, atom()}
  def start_thread(dir, binding, request) do
    job = binding.tracker_settings.assignment
    # 显式替换旧线程的工作区和附加目录，避免继承历史授权或项目配置。
    params = %{cwd: dir, runtimeWorkspaceRoots: [dir], approvalPolicy: "never", sandbox: sandbox(job.role), config: thread_config(binding.turn_sandbox_policy)}

    if job.mode == :revise and is_binary(job.thread) and job.thread != "-" do
      resume_thread(binding, job.thread, params, request)
    else
      new_thread(binding, params, request)
    end
  end

  defp thread_config(%{type: "readOnly"}), do: %{}

  defp thread_config(%{type: "workspaceWrite"} = policy) do
    %{
      sandbox_workspace_write: %{
        writable_roots: policy.writableRoots,
        network_access: policy.networkAccess,
        exclude_tmpdir_env_var: policy.excludeTmpdirEnvVar,
        exclude_slash_tmp: policy.excludeSlashTmp
      }
    }
  end

  defp resume_thread(binding, thread, params, request) do
    resume = Map.merge(params, %{threadId: thread, excludeTurns: true})
    busy = "thread #{thread} already has an active writer"

    case request.(4, "thread/resume", resume) do
      {:ok, %{"thread" => %{"id" => ^thread}} = reply} ->
        check(reply, params, :continued)

      {:error, {:response_error, %{"message" => "no rollout found for thread id " <> ^thread}}} ->
        new_thread(binding, params, request)

      {:error, {:response_error, %{"code" => -32_600, "message" => ^busy}}} ->
        fork_idle_worker(resume, request)

      _ ->
        {:error, :codex_resume_failed}
    end
  end

  # 桌面端只看历史也会占用写入权。固定分叉点并在开工前复查，避免接手期间原线程又收到消息。
  defp fork_idle_worker(%{threadId: source} = params, request) do
    with {:ok, turn} <- completed_turn(request, 5, source),
         fork = Map.merge(params, %{lastTurnId: turn, ephemeral: false}),
         {:ok, %{"thread" => %{"forkedFromId" => ^source, "id" => id}} = reply} <- request.(6, "thread/fork", fork),
         true <- is_binary(id) and id not in [source, ""],
         {:ok, ^turn} <- completed_turn(request, 7, source) do
      check(reply, params, :continued)
    else
      _ -> {:error, :worker_thread_busy}
    end
  end

  # 独立进程看到的线程可能是 notLoaded，应以最新回合的完成记录为准。
  defp completed_turn(request, id, source) do
    latest = %{threadId: source, sortDirection: "desc", limit: 1, itemsView: "notLoaded"}

    case request.(id, "thread/turns/list", latest) do
      {:ok, %{"data" => [%{"id" => turn, "status" => "completed"}]}} when is_binary(turn) and turn != "" -> {:ok, turn}
      _ -> :unknown
    end
  end

  defp new_thread(binding, params, request) do
    start = Map.merge(params, %{ephemeral: false, dynamicTools: Enum.map(binding.tool_specs, &Map.put(&1, "type", "function"))})

    case request.(2, "thread/start", start) do
      {:ok, reply} -> check(reply, params, :fresh)
      _ -> {:error, :codex_thread_failed}
    end
  end

  defp check(%{"thread" => %{"id" => id, "ephemeral" => false}, "runtimeWorkspaceRoots" => [root], "approvalPolicy" => "never"} = reply, params, history) do
    cond do
      Path.expand(root) != params.cwd -> {:error, :incorrect_workspace}
      not expected_sandbox?(reply["sandbox"], params) -> {:error, :incorrect_sandbox}
      true -> {:ok, id, history}
    end
  end

  defp check(_, _, _), do: {:error, :unexpected_codex_thread}

  defp expected_sandbox?(%{"type" => "readOnly"}, %{sandbox: "read-only"}), do: true

  defp expected_sandbox?(
         %{"type" => "workspaceWrite", "writableRoots" => roots, "excludeTmpdirEnvVar" => true, "excludeSlashTmp" => true},
         %{sandbox: "workspace-write"} = params
       )
       when is_list(roots) do
    MapSet.new(roots, &Path.expand/1) == MapSet.new(params.config.sandbox_workspace_write.writable_roots)
  end

  defp expected_sandbox?(_, _), do: false

  @doc "从经过绑定的正式线程接收工具请求，不向模型传递安装凭证。"
  @spec invoke(map(), String.t(), term(), term(), map()) :: map()
  def invoke(binding, thread, name, args, %{"threadId" => thread}) do
    case Policy.execute(binding, thread, name, args) do
      :ok -> %{"success" => true, "output" => "GitHub 已确认写入。"}
      {:error, reason} -> %{"success" => false, "output" => "操作未完成：#{inspect(reason)}。请检查工具参数与本地提交，不要使用个人 GitHub 凭证。"}
    end
  end

  def invoke(_, _, _, _, _), do: %{"success" => false, "output" => "会话与工单不匹配。"}

  @doc "正常退出仍须确认成果工具已调用，否则交给原版重试退避。"
  @spec finish(String.t(), tuple()) :: tuple()
  def finish(thread, result) do
    case {Process.delete({Policy, thread}), result} do
      {nil, {:ok, _}} -> {:error, :no_submission}
      _ -> result
    end
  end
end

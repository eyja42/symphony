defmodule SymphonyElixir.GitHubIssueFields.Runtime do
  @moduledoc """
  每仓库一个本机实例。回环端口由操作系统互斥，退出自动释放。
  第一次成功扫描之后才向 init 报告就绪。等待人工或 CI 不占用 Codex 名额。
  """
  use GenServer
  require Logger
  alias SymphonyElixir.{Config, HttpServer}
  alias SymphonyElixir.GitHubIssueFields.{AppToken, Issues, Lifecycle}

  @doc "只在个人仓库工作流中启动实例，绑定仓库身份直到进程结束。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_) do
    case Config.settings() do
      {:ok, %{tracker: %{kind: "github_issue_fields", provider: provider}}} ->
        GenServer.start_link(__MODULE__, provider, name: __MODULE__, timeout: 180_000)

      _ ->
        :ignore
    end
  end

  @doc "为仓库派生本机回环地址，多个仓库无需共用进程或分配固定的仪表盘端口。"
  @spec address(String.t()) :: {:inet.ip_address(), pos_integer()}
  def address(repo) do
    <<a, b, c, p::16, _::binary>> = :crypto.hash(:sha256, String.downcase(repo))
    {{127, a, b, c}, 10_000 + rem(p, 30_000)}
  end

  @doc "校验当前工作流仍指向启动时的同一仓库。"
  @spec context() :: {:ok, map()} | {:error, term()}
  def context do
    with {:ok, %{tracker: %{kind: "github_issue_fields", provider: provider}}} <- Config.settings(),
         {:ok, app} <- AppToken.load(provider),
         [{:context, %{app: ^app} = ctx}] <- :ets.lookup(__MODULE__, :context) do
      {:ok, ctx}
    else
      _ -> {:error, :repository_restart_required}
    end
  rescue
    ArgumentError -> {:error, :runtime_not_started}
  end

  @doc "将已经读到的等待项交给后台处理，队列不存储工单快照。"
  @spec observed(list()) :: :ok
  def observed(issues) do
    waiting = Enum.filter(issues, &needs_action?/1)
    GenServer.cast(__MODULE__, {:poll, waiting})
  end

  # 在「待决定」列时，仓库扫描已经提供全部必要信息，不再逐项拉取历史。
  defp needs_action?(%{state: "Human Review", native_ref: ref}), do: ref.decision in ~w(Revise Rework Merge)
  defp needs_action?(issue), do: issue.state in ["Merging", "Done"]

  @impl true
  def init(provider) do
    with {:ok, app} <- AppToken.load(provider),
         {ip, port} = address(app.repo),
         {:ok, socket} <- :gen_udp.open(port, [:binary, ip: ip, active: true, reuseaddr: false]),
         {:ok, fields} <- Issues.setup(app) do
      :ets.new(__MODULE__, [:named_table, :protected])
      :ets.insert(__MODULE__, {:context, %{app: app, fields: fields}})
      {:ok, %{repo: app.repo, socket: socket, ready: false, task: nil}}
    else
      {:error, :eaddrinuse} -> {:stop, :repository_already_running}
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_cast({:poll, issues}, state) do
    task =
      if state.task == nil and issues != [] do
        Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, fn -> Enum.each(issues, &process/1) end).ref
      else
        state.task
      end

    {:noreply, %{state | ready: true, task: task}}
  end

  @impl true
  def handle_info({:udp, socket, {127, _, _, _} = from, port, "symphony?"}, %{socket: socket} = state) do
    data = %{repo: state.repo, pid: System.pid(), ready: state.ready, port: HttpServer.bound_port()}
    :gen_udp.send(socket, from, port, Jason.encode!(data))
    {:noreply, state}
  end

  # 只允许回环上的命令停止当前仓库的这个实例，旧 PID 无法停止重启后的服务。
  def handle_info({:udp, socket, {127, 0, 0, 1} = from, port, "stop " <> target}, %{socket: socket} = state) do
    if target == state.repo <> " " <> System.pid() do
      data = %{repo: state.repo, pid: System.pid(), stopping: true}
      :gen_udp.send(socket, from, port, Jason.encode!(data))
      System.stop(0)
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _, _}, %{task: ref} = state), do: {:noreply, %{state | task: nil}}
  def handle_info(_, state), do: {:noreply, state}

  defp process(issue) do
    with {:ok, ctx} <- context(), {:error, reason} <- Lifecycle.follow(ctx, issue) do
      Logger.warning("Issue follow-up failed issue_id=#{issue.id} issue_identifier=#{issue.identifier} reason=#{inspect(reason)}")
    end
  end
end

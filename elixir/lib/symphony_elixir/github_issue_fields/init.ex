defmodule SymphonyElixir.GitHubIssueFields.Init do
  @moduledoc "从当前工作树识别个人仓库，验证 App 和字段，生成工作流并等待该仓库完成首次轮询。"
  alias SymphonyElixir.{Config, Workflow}
  alias SymphonyElixir.GitHubIssueFields.{API, AppToken, CodexRunner, Issues, Runtime}

  @origin ~r{\A(?:https://github\.com/|git@github\.com:|ssh://git@github\.com/)([a-z0-9-]+)/([a-z0-9_.-]+?)(?:\.git)?/?\z}i

  @doc "在当前仓库初始化、查询或停止对应实例。失败时给出一句可操作的问题说明。"
  @spec run([String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  def run(["init"]) do
    default = if match?({:win32, _}, :os.type()), do: "D:/mnt/symphony", else: "~/symphony"
    home = System.get_env("SYMPHONY_HOME", default) |> Path.expand()

    with {:ok, root, repo} <- local(File.cwd!()),
         true <- is_binary(CodexRunner.executable()),
         {:ok, _} <- Application.ensure_all_started(:req),
         {:ok, _} <- AppToken.start_link([]),
         {:ok, provider} <- preflight(home, repo),
         {:ok, path} <- workflow(home, root, provider),
         {:ok, instance} <- start(provider["repository"], path) do
      dashboard = if instance["port"], do: "  http://127.0.0.1:#{instance["port"]}", else: ""
      {:ok, "#{instance["repo"]} 已完成首次扫描，PID #{instance["pid"]}。#{dashboard}\n工作流 #{path}\n将本仓库 Issue 的 Symphony Status 改为 Queued 即可派发。"}
    else
      false -> {:error, "本机未找到 Codex，请先安装并登录 Codex。"}
      {:error, reason} -> {:error, message(reason)}
    end
  end

  def run([command]) when command in ["status", "stop"] do
    case local(File.cwd!()) do
      {:ok, _, repo} -> control(command, repo, status(repo))
      {:error, reason} -> {:error, message(reason)}
    end
  end

  def run(_), do: {:error, "请在目标仓库内直接执行 symphony init、status 或 stop，无需额外参数。"}

  defp control(_, repo, :offline), do: {:ok, "#{repo} 未运行。"}

  defp control("status", repo, data) do
    state = if data["ready"], do: "已完成首次扫描", else: "正在启动"
    dashboard = if data["port"], do: "  http://127.0.0.1:#{data["port"]}", else: ""
    {:ok, "#{repo} #{state}，PID #{data["pid"]}。#{dashboard}"}
  end

  defp control("stop", repo, %{"pid" => pid, "repo" => actual}) do
    case query(repo, "stop " <> actual <> " " <> pid) do
      %{"stopping" => true} -> {:ok, "#{repo} 正在停止，PID #{pid}。"}
      _ -> {:error, "实例未确认停止，请用 symphony status 检查。"}
    end
  end

  @doc "只读检查当前 Git 仓库、提交和 GitHub origin，不使用个人身份访问远端。"
  @spec local(Path.t()) :: {:ok, Path.t(), String.t()} | {:error, atom()}
  def local(cwd) do
    with {:root, {root, 0}} <- {:root, git(cwd, ["rev-parse", "--show-toplevel"])},
         {:commit, {_, 0}} <- {:commit, git(cwd, ["rev-parse", "--verify", "HEAD^{commit}"])},
         {url, 0} <- git(cwd, ["remote", "get-url", "origin"]),
         [_, owner, name] when name not in [".", ".."] <- Regex.run(@origin, String.trim(url)) do
      {:ok, Path.expand(String.trim(root)), String.downcase(owner) <> "/" <> name}
    else
      {:root, _} -> {:error, :not_git}
      {:commit, _} -> {:error, :no_commit}
      _ -> {:error, :invalid_origin}
    end
  rescue
    ErlangError -> {:error, :git_unavailable}
  end

  defp git(cwd, args), do: System.cmd("git", args, cd: cwd, stderr_to_stdout: true)

  defp preflight(home, repo) do
    path = Path.join([home, "credentials", Path.dirname(repo) <> "-symphony.json"])
    provider = %{"repository" => repo, "app_credentials" => path}

    with {:ok, app} <- AppToken.load(provider),
         {:ok, %{"full_name" => canonical}} <- API.request(app, :get, "/repos/#{repo}"),
         true <- String.downcase(canonical) == String.downcase(repo),
         {:ok, provider_app} <- AppToken.load(%{provider | "repository" => canonical}),
         {:ok, _} <- Issues.setup(provider_app) do
      {:ok, %{provider | "repository" => canonical}}
    else
      {:error, _} = e -> e
      _ -> {:error, :different_repository}
    end
  end

  @doc "首次生成工作流，重入时检查其仓库归属并保留全部用户设置。"
  @spec workflow(Path.t(), Path.t(), map()) :: {:ok, Path.t()} | {:error, atom()}
  def workflow(home, root, provider) do
    path = Path.join([home, "workflows", provider["repository"], "WORKFLOW.md"])

    data = """
    ---
    tracker:
      kind: github_issue_fields
      provider:
        repository: #{Jason.encode!(provider["repository"])}
        app_credentials: #{Jason.encode!(provider["app_credentials"])}
    workspace: #{Jason.encode!(Path.join(root, "workspaces/symphony"))}
    human_review:
      on_pass: true
      on_fail: true
    permissions:
      working:
        create_issue: false
        edit_requirements: false
        writable_roots: {}
      review: {create_issue: false, edit_requirements: false}
    observability:
      dashboard_enabled: false
    server:
      port: 0
    ---
    工单编号：{{ issue.identifier }}
    工单标题：{{ issue.title }}

    正文：
    {{ issue.description }}
    """

    with :ok <- File.mkdir_p(Path.dirname(path)),
         result when result in [:ok, {:error, :eexist}] <- File.write(path, data, [:exclusive]),
         {:ok, wf} <- Workflow.load(path),
         {:ok, %{tracker: %{kind: "github_issue_fields", provider: ^provider}}} <- Config.Schema.parse(wf.config) do
      {:ok, path}
    else
      _ -> {:error, :invalid_workflow}
    end
  end

  defp start(repo, path) do
    case status(repo) do
      :offline ->
        with :ok <- launch(path), do: wait(repo, 100)

      %{"ready" => true} = data ->
        {:ok, data}

      _ ->
        wait(repo, 100)
    end
  end

  defp wait(_repo, 0), do: {:error, :startup_timeout}

  defp wait(repo, remaining) do
    Process.sleep(600)

    case status(repo) do
      %{"ready" => true} = data -> {:ok, data}
      _ -> wait(repo, remaining - 1)
    end
  end

  @doc "只在回环地址查询仓库、PID、首次扫描和仪表盘端口，不创建 PID 文件。"
  @spec status(String.t()) :: map() | :offline
  def status(repo), do: query(repo, "symphony?")

  defp query(repo, message) do
    {ip, port} = Runtime.address(repo)
    {:ok, socket} = :gen_udp.open(0, [:binary, ip: {127, 0, 0, 1}, active: false])

    try do
      with :ok <- :gen_udp.send(socket, ip, port, message),
           {:ok, {^ip, ^port, data}} <- :gen_udp.recv(socket, 0, 300),
           {:ok, %{"repo" => actual, "pid" => pid} = reply} when is_binary(actual) and is_binary(pid) <- Jason.decode(data),
           true <- String.downcase(repo) == String.downcase(actual) do
        reply
      else
        _ -> :offline
      end
    after
      :gen_udp.close(socket)
    end
  end

  defp launch(path) do
    dir = Path.dirname(path)
    script = Path.expand(to_string(:escript.script_name()))

    with :ok <- File.mkdir_p(Path.join(dir, "logs")),
         {_, 0} <- launch(:os.type(), dir, script, path) do
      :ok
    else
      _ -> {:error, :launch_failed}
    end
  rescue
    ErlangError -> {:error, :launch_failed}
  end

  defp launch({:unix, :linux}, dir, script, path) do
    # setsid 分离 SSH 会话，重定向三个标准流，避免子进程持有 init 的管道。
    command = ~S(exec setsid -f "$@" </dev/null >>logs/stdout.log 2>>logs/stderr.log)
    args = ["escript", script, "--i-understand-that-this-will-be-running-without-the-usual-guardrails", "--logs-root", Path.join(dir, "logs"), path]
    System.cmd("sh", ["-c", command, "symphony" | args], cd: dir, stderr_to_stdout: true)
  end

  defp launch({:win32, _}, _dir, escript, path) do
    # Windows 独立进程需要分离控制台和全部输出，调用 init 的终端可以随时关闭。
    script = ~S"""
    $ErrorActionPreference = 'Stop'
    $dir = Split-Path -LiteralPath $env:SYMPHONY_WORKFLOW
    $logs = Join-Path $dir 'logs'
    $argsList = '"' + $env:SYMPHONY_SCRIPT + '" --i-understand-that-this-will-be-running-without-the-usual-guardrails --logs-root "' + $logs + '" "' + $env:SYMPHONY_WORKFLOW + '"'
    Start-Process -WindowStyle Hidden -FilePath $env:SYMPHONY_ESCRIPT -ArgumentList $argsList -WorkingDirectory $dir -RedirectStandardError (Join-Path $logs 'stderr.log') -RedirectStandardOutput (Join-Path $logs 'stdout.log')
    """

    exe = System.find_executable("escript.exe")
    env = [{"SYMPHONY_WORKFLOW", path}, {"SYMPHONY_SCRIPT", escript}, {"SYMPHONY_ESCRIPT", exe}]
    is_binary(exe) && System.cmd("powershell.exe", ["-NoProfile", "-NonInteractive", "-Command", script], env: env, stderr_to_stdout: true)
  end

  defp launch(_, _, _, _), do: {:error, :unsupported_platform}

  defp message(:not_git), do: "当前目录不在 Git 仓库内，请先初始化仓库。"
  defp message(:no_commit), do: "本地仓库尚无提交，请先完成首次提交并推送。"
  defp message(:invalid_origin), do: "请将 origin 指向你个人账户下的 GitHub 仓库。"
  defp message(:git_unavailable), do: "请先安装 Git 并加入 PATH。"
  defp message(:empty_repository), do: "远程仓库没有默认分支，请先推送首次提交。"
  defp message(:archived), do: "远程仓库已归档，请先解除归档。"
  defp message(:issues_disabled), do: "请先在目标仓库启用 GitHub Issues。"
  defp message(:invalid_issue_fields), do: "请为仓库启用个人账户的 Symphony Status 和 Symphony Decision 字段并检查选项。"
  defp message(:invalid_app_credentials), do: "找不到此仓库所有者的有效 Symphony App 凭证，请检查个人账户和本机 credentials 目录。"
  defp message(:invalid_app_private_key), do: "本机 Symphony App 私钥无效，请检查凭证路径。"
  defp message(:invalid_workflow), do: "工作流无法写入或与当前仓库配置不匹配，请检查 workflows 下已有文件。"
  defp message(:github_api_request), do: "连接 GitHub 失败，请检查网络。"
  defp message(:launch_failed), do: "无法启动本机实例，请检查 escript 和系统启动工具（Linux setsid 或 Windows PowerShell）。"
  defp message(:startup_timeout), do: "未确认仓库首次扫描成功，请查看对应工作流目录下的 logs。"
  defp message(_), do: "Symphony App 无法确认此仓库的访问权限，请检查 origin、安装范围与凭证。"
end

defmodule SymphonyElixir.GitHubIssueFields.Checkout do
  @moduledoc "为 Worker 和 Reviewer 准备独立工作树。只在宿主 fetch/push 子进程中注入当前仓库令牌。"
  alias SymphonyElixir.GitHubIssueFields.{API, AppToken}
  alias SymphonyElixir.{PathSafety, Workspace}

  @doc "重做使用新的分支名，旧 PR、提交和工作汇报仍可在 GitHub 检查。"
  @spec target(map(), non_neg_integer()) :: map()
  def target(issue, seed) do
    suffix = if seed == 0, do: "", else: "-after-#{seed}"
    %{repo: issue.native_ref.repository, issue_url: issue.url, branch: "symphony/issue-#{issue.native_ref.number}#{suffix}", seed: seed}
  end

  @doc "仅清理这个工单上一次重做对应的工作区。"
  @spec discard(map(), non_neg_integer()) :: :ok | {:error, atom()}
  def discard(issue, seed) do
    with {:ok, root} <- Workspace.create_for_issue(issue),
         {:ok, path} <- safe(root, "work-#{seed}"),
         {:ok, _} <- Workspace.remove(path) do
      :ok
    else
      _ -> {:error, :rework_cleanup_failed}
    end
  end

  @doc "优先恢复工作中的本地修改，审查使用独立目录和精确 SHA。"
  @spec prepare(map()) :: {:ok, Path.t()} | {:error, term()}
  def prepare(%{issue: issue, app: app, role: role, target: target, pr: pr} = job) do
    name = if role == :review, do: "review-#{pr.head_sha}", else: "work-#{target.seed}"

    with {:ok, root} <- Workspace.create_for_issue(issue),
         {:ok, path} <- safe(root, name),
         {:ok, %{"default_branch" => base}} <- API.request(app, :get, "/repos/#{app.repo}"),
         :ok <- materialize(job, path, base),
         do: {:ok, path}
  end

  defp safe(root, name) do
    path = Path.expand(name, root)

    with {:ok, ^path} <- PathSafety.canonicalize(path),
         {:ok, git} <- PathSafety.canonicalize(Path.join(path, ".git")),
         true <- git == Path.join(path, ".git") do
      {:ok, path}
    else
      _ -> {:error, :unsafe_workspace}
    end
  end

  defp materialize(job, path, base) do
    cond do
      job.role == :review -> fresh(job, path, base)
      File.regular?(Path.join(path, ".git/HEAD")) -> restore(job, path, base)
      job.mode == :revise -> {:error, :revision_workspace_missing}
      true -> fresh(job, path, base)
    end
  end

  defp restore(job, path, base) do
    with {:ok, branch} <- git(path, ["branch", "--show-current"]),
         true <- branch == job.target.branch,
         :ok <- includes_reviewed?(job, path) do
      # 网络错误由调度器重试，不能因一次 fetch 失败要求用户重做。
      with {:ok, _} <- fetch_base(job.app, path, base), do: :ok
    else
      _ -> {:error, :revision_workspace_mismatch}
    end
  end

  defp includes_reviewed?(%{pr: nil}, _), do: :ok

  defp includes_reviewed?(%{pr: pr}, path) do
    with {:ok, _} <- git(path, ["merge-base", "--is-ancestor", pr.head_sha, "HEAD"]), do: :ok
  end

  defp fresh(%{app: app} = job, path, base) do
    # 未完整初始化的工作树不交给模型，临时目录完备后再就位。
    tmp = path <> ".preparing"

    with {:ok, _} <- Workspace.remove(tmp),
         :ok <- File.mkdir(tmp),
         {:ok, _} <- git(tmp, ["init", "-q"]),
         {:ok, _} <- git(tmp, ["config", "user.name", app.slug <> "[bot]"]),
         {:ok, _} <- git(tmp, ["config", "user.email", app.slug <> "[bot]@users.noreply.github.com"]),
         {:ok, _} <- fetch_base(app, tmp, base),
         {:ok, _} <- checkout(job, tmp),
         :ok <- replace_review(job, path),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason, _} -> {:error, reason}
      error -> error
    end
  end

  defp replace_review(%{role: :review}, path) do
    with {:ok, _} <- Workspace.remove(path), do: :ok
  end

  defp replace_review(_, _), do: :ok

  defp fetch_base(app, path, base), do: remote(app, path, ["fetch", "--no-tags"], ["+refs/heads/#{base}:refs/remotes/origin/HEAD"])

  defp checkout(%{role: :review, app: app, pr: pr}, dir) do
    with {:ok, _} <- remote(app, dir, ["fetch", "--no-tags"], ["refs/heads/" <> pr.branch]),
         {:ok, sha} when sha == pr.head_sha <- git(dir, ["rev-parse", "FETCH_HEAD"]) do
      git(dir, ["checkout", "--detach", "-q", sha])
    else
      {:ok, _} -> {:error, :stale_version}
      error -> error
    end
  end

  defp checkout(%{target: target}, dir), do: git(dir, ["checkout", "-q", "-b", target.branch, "origin/HEAD"])

  @doc "只推送当前任务分支的本地提交。远端变化或回执不明时核对远端实际 SHA。"
  @spec push(map()) :: {:ok, String.t()} | {:error, term()}
  def push(%{app: app, path: dir, target: target, pr: pr} = job) do
    ref = "refs/heads/" <> target.branch

    with {:ok, ^dir} <- safe(Path.dirname(dir), Path.basename(dir)),
         {:ok, branch} when branch == target.branch <- git(dir, ["branch", "--show-current"]),
         {:ok, ""} <- git(dir, ["status", "--porcelain", "--untracked-files=no"]),
         {:ok, head} <- git(dir, ["rev-parse", "HEAD"]),
         {:ok, count} when count != "0" <- git(dir, ["rev-list", "--count", "origin/HEAD..HEAD"]),
         true <- is_nil(pr) or head != pr.head_sha,
         :ok <- includes_reviewed?(job, dir),
         :ok <- push_head(app, dir, head, ref) do
      {:ok, head}
    else
      {:error, _} = e -> e
      _ -> {:error, :commit_changes_on_assigned_branch_first}
    end
  end

  defp push_head(app, dir, head, ref) do
    case remote(app, dir, ["push", "--no-verify"], ["#{head}:#{ref}"]) do
      {:ok, _} ->
        :ok

      error ->
        expected = head <> "\t" <> ref

        case remote(app, dir, ["ls-remote"], [ref]) do
          {:ok, ^expected} -> :ok
          _ -> error
        end
    end
  end

  defp remote(app, dir, args, refs) do
    with {:ok, token} <- AppToken.fetch(app) do
      auth = "Authorization: Basic " <> Base.encode64("x-access-token:" <> token)
      env = [{"GIT_CONFIG_COUNT", "1"}, {"GIT_CONFIG_KEY_0", "http.https://github.com/.extraheader"}, {"GIT_CONFIG_VALUE_0", auth}]
      git(dir, args ++ ["https://github.com/#{app.repo}.git"] ++ refs, env)
    end
  end

  defp git(dir, args, auth \\ []) do
    clean = for {name, _} <- System.get_env(), String.starts_with?(String.upcase(name), ["GIT_", "GH_", "GCM_", "GITHUB_"]), do: {name, nil}
    null = if match?({:win32, _}, :os.type()), do: "NUL", else: "/dev/null"
    env = clean ++ [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", null}, {"GIT_TERMINAL_PROMPT", "0"}] ++ auth
    opts = ["-c", "credential.helper=", "-c", "core.hooksPath=#{null}", "-c", "http.followRedirects=false", "-c", "protocol.file.allow=never", "-c", "protocol.ext.allow=never"]

    case System.cmd("git", opts ++ args, cd: dir, env: Map.to_list(Map.new(env)), stderr_to_stdout: true) do
      {data, 0} -> {:ok, String.trim(data)}
      _ -> {:error, :git_operation_failed}
    end
  rescue
    ErlangError -> {:error, :git_unavailable}
  end
end

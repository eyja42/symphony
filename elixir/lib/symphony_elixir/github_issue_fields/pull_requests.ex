defmodule SymphonyElixir.GitHubIssueFields.PullRequests do
  @moduledoc "以同仓分支、默认目标分支和工单链接识别唯一打开的 PR。"

  alias SymphonyElixir.GitHubIssueFields.{API, AppToken}
  @type failure :: {:error, atom() | {:github_api_status, integer()}}

  @doc "从 GitHub 查找送审版本，拒绝同名分支、错误目标及未关联的 PR。"
  @spec find(AppToken.t(), map()) :: {:ok, map() | nil} | failure()
  def find(app, target) do
    with {:ok, base} <- default_branch(app, target) do
      lookup(app, target, base)
    end
  end

  @doc "仅在本单尚无关联 PR 时创建，使用实际默认分支。"
  @spec create(AppToken.t(), map(), String.t(), String.t()) :: {:ok, String.t()} | failure()
  def create(app, target, title, body) do
    with {:ok, base} <- default_branch(app, target),
         {:ok, nil} <- lookup(app, target, base) do
      payload = %{title: title, body: linked(body, target), head: target.branch, base: base}
      create_once(app, target, base, payload)
    else
      {:ok, _} -> {:error, :pull_request_exists}
      error -> error
    end
  end

  defp create_once(app, target, base, payload) do
    case API.request(app, :post, "/repos/#{target.repo}/pulls", json: payload) do
      {:ok, response} -> with {:ok, pr} <- validate(response, target, base), do: {:ok, pr.url}
      {:error, :github_api_request} = error -> recover_create(app, target, base, error)
      error -> error
    end
  end

  # 只回读本仓库、同一工单分支的 PR，不重复发送创建请求。
  defp recover_create(app, target, base, error) do
    case lookup(app, target, base) do
      {:ok, %{url: url}} -> {:ok, url}
      _ -> error
    end
  end

  @doc "写入前复核当前 PR，更新时只发送标题和正文。"
  @spec update(AppToken.t(), map(), String.t(), String.t(), String.t()) :: :ok | failure()
  def update(app, target, url, title, body) do
    with {:ok, base} <- default_branch(app, target),
         {:ok, %{url: ^url}} <- lookup(app, target, base),
         payload = %{title: title, body: linked(body, target)},
         {:ok, response} <- API.request(app, :patch, "/repos/#{target.repo}/pulls/#{Path.basename(url)}", json: payload),
         {:ok, %{url: ^url}} <- validate(response, target, base) do
      :ok
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_pull_request}
    end
  end

  @doc "重做只关闭原送审 PR。若上次关闭成功但回执丢失，回读关闭状态即可继续。"
  @spec close(AppToken.t(), map(), String.t(), String.t()) :: :ok | failure()
  def close(app, target, url, sha) do
    with {:ok, pr, path, _} <- inspect_pr(app, target, url) do
      case pr do
        %{"head" => %{"sha" => current}} when current != sha ->
          {:error, :stale_version}

        %{"merged" => true} ->
          {:error, :already_merged}

        %{"state" => "closed", "merged" => false} ->
          :ok

        %{"state" => "open"} ->
          close_open(app, path, url)
      end
    end
  end

  defp close_open(app, path, url) do
    case API.request(app, :patch, path, json: %{state: "closed"}) do
      {:ok, %{"html_url" => ^url, "state" => "closed", "merged" => false}} -> :ok
      {:ok, _} -> {:error, :close_unconfirmed}
      error -> error
    end
  end

  @checks """
  query Checks($owner: String!, $repo: String!, $sha: GitObjectID!) {
    repository(owner: $owner, name: $repo) {
      object(oid: $sha) { ... on Commit { statusCheckRollup { state } } }
    }
  }
  """

  @doc "核对实时 PR、CI 和已批准的 SHA。只有同一版本确实合并才能完成，一次轮询不等待 CI。"
  @spec merge(AppToken.t(), map(), String.t(), String.t()) :: :ok | {:ok, :pending} | failure()
  def merge(app, target, url, sha) do
    with {:ok, pr, path, repo} <- inspect_pr(app, target, url) do
      case pr do
        %{"head" => %{"sha" => current}} when current != sha -> {:error, :stale_version}
        %{"merged" => true} -> :ok
        %{"state" => "closed"} -> {:error, :invalid_pull_request}
        %{"draft" => true} -> {:error, :merge_blocked}
        %{"mergeable" => false} -> {:error, :merge_blocked}
        %{"mergeable" => nil} -> {:ok, :pending}
        %{"mergeable" => true, "mergeable_state" => status} -> check_ci(app, repo, path, sha, status)
        _ -> {:error, :invalid_github_response}
      end
    end
  end

  defp check_ci(app, repo, path, sha, status) do
    vars = %{owner: app.owner, repo: Path.basename(repo["full_name"]), sha: sha}

    case API.graphql(app, @checks, vars) do
      {:ok, %{"repository" => %{"object" => %{"statusCheckRollup" => checks}}}} ->
        with :ok <- ready(checks, status), do: merge_head(app, repo, path, sha)

      {:ok, _} ->
        {:error, :invalid_github_response}

      error ->
        error
    end
  end

  defp ready(%{"state" => state}, _) when state in ["PENDING", "EXPECTED"], do: {:ok, :pending}
  defp ready(%{"state" => state}, _) when state != "SUCCESS", do: {:error, :ci_failed}
  defp ready(_, "unknown"), do: {:ok, :pending}
  defp ready(checks, status) when status in ["clean", "has_hooks"] and (is_nil(checks) or checks == %{"state" => "SUCCESS"}), do: :ok
  defp ready(_, _), do: {:error, :merge_blocked}

  defp merge_head(app, repo, path, sha) do
    method =
      cond do
        repo["allow_squash_merge"] -> "squash"
        repo["allow_merge_commit"] == false -> "rebase"
        true -> "merge"
      end

    # 将 SHA 一起提交给 GitHub，防止最后一次检查与合并之间分支发生变化。
    case API.request(app, :put, path <> "/merge", json: %{sha: sha, merge_method: method}) do
      {:ok, %{"merged" => true}} -> :ok
      {:error, {:github_api_status, 409}} -> {:error, :stale_version}
      {:error, {:github_api_status, code}} when code in [405, 422] -> {:error, :merge_blocked}
      {:ok, _} -> {:error, :merge_blocked}
      error -> error
    end
  end

  defp inspect_pr(app, target, url) do
    number = Path.basename(url)

    with true <- Regex.match?(~r/\A[1-9]\d*\z/, number) and url == "https://github.com/#{target.repo}/pull/#{number}",
         {:ok, repo} <- repository(app, target),
         path = "/repos/#{target.repo}/pulls/#{number}",
         {:ok, %{"merged" => merged} = pr} when is_boolean(merged) <- API.request(app, :get, path),
         {:ok, %{url: ^url}} <- validate(pr, target, repo["default_branch"], ["open", "closed"]) do
      {:ok, pr, path, repo}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_pull_request}
    end
  end

  defp default_branch(app, target) do
    with {:ok, repo} <- repository(app, target), do: {:ok, repo["default_branch"]}
  end

  defp repository(app, %{repo: repo, branch: branch}) do
    case API.request(app, :get, "/repos/#{repo}") do
      {:ok, %{"full_name" => ^repo, "default_branch" => base} = data} when is_binary(base) and base != branch -> {:ok, data}
      {:error, _} = error -> error
      _ -> {:error, :invalid_pull_request}
    end
  end

  defp lookup(app, target, base) do
    params = [head: "#{app.owner}:#{target.branch}", state: "open", per_page: 2]

    case API.request(app, :get, "/repos/#{target.repo}/pulls", params: params) do
      {:ok, []} -> {:ok, nil}
      {:ok, [pr]} -> validate(pr, target, base)
      {:error, _} = error -> error
      _ -> {:error, :invalid_pull_request}
    end
  end

  defp validate(pr, %{repo: repo, branch: branch, issue_url: issue}, base, states \\ ["open"]) do
    with %{"state" => state, "html_url" => url, "number" => n, "title" => title, "body" => body} <- pr,
         true <- state in states,
         true <- is_integer(n) and n > 0 and is_binary(body) and is_binary(title),
         %{"ref" => ^branch, "repo" => %{"full_name" => ^repo}, "sha" => sha} <- pr["head"],
         %{"ref" => ^base, "repo" => %{"full_name" => ^repo}} <- pr["base"],
         true <- is_binary(sha) and Regex.match?(~r/\A[0-9a-f]{40}\z/, sha),
         true <- url == "https://github.com/#{repo}/pull/#{n}" and linked?(body, issue) do
      {:ok, %{url: url, issue_url: issue, repo: repo, branch: branch, head_sha: sha, title: title, body: body}}
    else
      _ -> {:error, :invalid_pull_request}
    end
  end

  defp linked?(body, issue), do: Regex.match?(~r/#{Regex.escape(issue)}(?=\s|\)|$)/, body)

  defp linked(body, %{issue_url: issue}) do
    if linked?(body, issue), do: body, else: body <> "\n\n#{issue}"
  end
end

defmodule SymphonyElixir.GitHubIssueFields.Lifecycle do
  @moduledoc """
  以当前工单、关联 PR 和该 SHA 的评审为依据选择唯一的接手者。
  同一工单的交接和审批串行处理。等待 CI 时一次轮询只做一次检查。
  """
  alias SymphonyElixir.Config
  alias SymphonyElixir.GitHubIssueFields.{API, Checkout, History, Issues, PullRequests}

  @doc "调度器已认领任务。重读 GitHub，领单或者恢复最近未完成的一步。"
  @spec take(map(), map()) :: :ok | {:ok, map()} | {:error, term()}
  def take(ctx, issue) do
    locked(issue, fn ->
      with {:ok, fresh} <- Issues.current(ctx.app, issue),
           true <- fresh.dispatchable,
           {:ok, h} <- History.read(ctx.app, fresh),
           :ok <- claim(ctx, fresh) do
        plan(ctx, %{fresh | state: "In Progress"}, h)
      else
        false -> :ok
        error -> error
      end
    end)
  end

  defp locked(issue, fun), do: :global.trans({{__MODULE__, issue.id}, self()}, fun, [node()])
  defp claim(ctx, %{state: "Queued"} = issue), do: Issues.move(ctx, issue, "In Progress")
  defp claim(_, _), do: :ok

  defp plan(ctx, issue, h) do
    last = List.first(h.records)

    with {:ok, seed} <- seed(ctx, issue, last),
         target = Checkout.target(issue, seed),
         {:ok, pr} <- PullRequests.find(ctx.app, target) do
      job = Map.merge(ctx, %{issue: issue, target: target, pr: pr, history: h})
      advance(job, last, route(pr, last))
    end
  end

  defp seed(_, _, nil), do: {:ok, 0}

  defp seed(ctx, issue, last) do
    if decision(last) == "Rework" do
      with :ok <- rework(ctx, issue, last), do: {:ok, last.pr}
    else
      {:ok, last.seed}
    end
  end

  @doc "未提交结论时总是审查最新版本；同一 PR 的旧批准不能用于新提交。"
  @spec route(map() | nil, map() | nil) :: atom()
  def route(nil, nil), do: :work
  def route(nil, r), do: if(decision(r) == "Rework", do: :work, else: :missing_pr)

  def route(pr, r) do
    if r && r.kind in ~w(r a) && r.sha == pr.head_sha && to_string(r.pr) == Path.basename(pr.url) do
      case decision(r) do
        "Revise" -> :revise
        "Merge" -> :merge
        "Wait" -> :wait
        _ -> :review
      end
    else
      :review
    end
  end

  defp decision(%{choice: "Auto", proposal: action}), do: action
  defp decision(r), do: r.choice

  defp advance(job, _, :work), do: {:ok, Map.merge(job, %{role: :working, mode: :new, thread: nil})}
  defp advance(job, _, :review), do: {:ok, Map.merge(job, %{role: :review, mode: :review, thread: nil})}
  defp advance(_job, _, :missing_pr), do: {:error, :missing_reviewed_pr}
  defp advance(job, _, :merge), do: Issues.move(job, job.issue, "Merging")
  defp advance(job, r, :wait), do: ask(job, job.issue, r, nil)

  defp advance(job, r, :revise) do
    work = Enum.find(job.history.records, &(&1.kind == "w" and &1.pr == r.pr))
    {:ok, Map.merge(job, %{role: :working, mode: :revise, thread: work && work.thread})}
  end

  @doc "完成有据可查的独立审查。程序只保存该次审查所对应的版本及当时的闸门结果。"
  @spec review(map(), String.t(), String.t()) :: :ok | {:error, term()}
  def review(job, evidence, action) do
    gate = if action == "Merge", do: "on_pass", else: "on_fail"
    choice = if Config.settings!().human_review[gate], do: "Wait", else: "Auto"
    pr = job.pr
    verdict = if action == "Merge", do: "通过", else: "未通过"
    header = "**Review Agent · #{verdict}** · [送审版本 #{String.slice(pr.head_sha, 0, 8)}](#{pr.url}/commits/#{pr.head_sha})"
    body = "#{header}\n\n#{evidence}\n\nNext-Action: #{action}"
    r = record(job, "r", pr, "-", action, choice)

    with {:ok, %{head_sha: sha}} when sha == pr.head_sha <- PullRequests.find(job.app, job.target),
         :ok <- History.publish(job.app, job.issue, r, body) do
      :ok
    else
      {:error, _} = e -> e
      _ -> {:error, :stale_version}
    end
  end

  @doc "只发布本地已提交的代码，并将对应的真实实现及验证汇报写回原 Issue。"
  @spec submit(map(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def submit(job, thread, summary, verification) do
    report = "**Working Agent**\n\n#{summary}\n\n**验证**\n\n#{verification}"

    with true <- History.visible?(report) and byte_size(report) < 39_500,
         {:ok, sha} <- Checkout.push(job),
         :ok <- ensure_pr(job, report),
         {:ok, %{head_sha: ^sha} = pr} <- PullRequests.find(job.app, job.target) do
      text = report <> "\n\n[查看 PR ##{Path.basename(pr.url)}](#{pr.url})"
      History.publish(job.app, job.issue, record(job, "w", pr, thread, "-", "-"), text)
    else
      {:error, _} = error -> error
      false -> {:error, :invalid_public_report}
      _ -> {:error, :pr_not_confirmed}
    end
  end

  defp ensure_pr(job, body) do
    case PullRequests.find(job.app, job.target) do
      {:ok, nil} when is_nil(job.pr) ->
        with {:ok, _} <- PullRequests.create(job.app, job.target, job.issue.title, body), do: :ok

      {:ok, %{url: url}} when is_nil(job.pr) or url == job.pr.url ->
        PullRequests.update(job.app, job.target, url, job.issue.title, body)

      {:error, _} = error ->
        error

      _ ->
        {:error, :missing_reviewed_pr}
    end
  end

  defp record(job, kind, pr, thread, proposal, choice) do
    %{kind: kind, issue: job.issue.native_ref.number, pr: String.to_integer(Path.basename(pr.url)), seed: job.target.seed, sha: pr.head_sha, thread: thread, proposal: proposal, choice: choice}
  end

  @doc "等待项只在已有本程序写入的版本凭据时推进，绝不直接信任 Merging 列。"
  @spec follow(map(), map()) :: :ok | {:error, term()}
  def follow(ctx, issue) do
    locked(issue, fn ->
      with {:ok, fresh} <- Issues.current(ctx.app, issue),
           true <- fresh.state == issue.state,
           {:ok, h} <- History.read(ctx.app, fresh) do
        resume(ctx, fresh, List.first(h.records))
      else
        false -> :ok
        error -> error
      end
    end)
  end

  defp resume(ctx, %{state: "Human Review"} = i, %{kind: "a", choice: "Wait"} = r) do
    case i.native_ref.decision do
      action when action in ~w(Revise Rework Merge) ->
        with :ok <- History.update(ctx.app, i, r, r.text, action), do: resume(ctx, i, %{r | choice: action})

      _ ->
        :ok
    end
  end

  defp resume(ctx, %{state: "Human Review"} = i, %{kind: "a", choice: "Rework"} = r) do
    with :ok <- rework(ctx, i, r), do: Issues.move(ctx, i, "Queued")
  end

  defp resume(ctx, %{state: "Human Review"} = i, %{kind: "a", choice: "Revise"}), do: Issues.move(ctx, i, "Queued")
  defp resume(ctx, %{state: "Human Review"} = i, %{kind: "a", choice: "Merge"}), do: Issues.move(ctx, i, "Merging")

  defp resume(ctx, %{state: "Merging"} = i, %{kind: kind} = r) when kind in ~w(a r) do
    case decision(r) do
      "Merge" -> merge(ctx, i, r)
      "Wait" when kind == "a" -> Issues.move(ctx, i, "Human Review", "待决定")
      _ -> :ok
    end
  end

  defp resume(ctx, %{state: "Done"} = i, %{kind: kind} = r) when kind in ~w(a r) do
    # Done 可能由人直接拖入，只可补齐已合并的 Issue，绝不能据此触发合并。
    if decision(r) == "Merge" and merged?(ctx, r), do: Issues.close(ctx.app, i), else: :ok
  end

  defp resume(_, _, _), do: :ok

  defp merged?(ctx, r) do
    case API.request(ctx.app, :get, "/repos/#{ctx.app.repo}/pulls/#{r.pr}") do
      {:ok, %{"merged" => true, "head" => %{"sha" => sha}}} -> sha == r.sha
      _ -> false
    end
  end

  defp rework(ctx, i, r) do
    target = Checkout.target(i, r.seed)
    with :ok <- PullRequests.close(ctx.app, target, pr_url(ctx, r), r.sha), do: Checkout.discard(i, r.seed)
  end

  defp merge(ctx, i, r) do
    case PullRequests.merge(ctx.app, Checkout.target(i, r.seed), pr_url(ctx, r), r.sha) do
      :ok -> with :ok <- Issues.move(ctx, i, "Done"), do: Issues.close(ctx.app, i)
      {:ok, :pending} -> :ok
      {:error, :stale_version} -> Issues.move(ctx, i, "In Progress", "待决定")
      {:error, :ci_failed} -> ask(ctx, i, r, "CI 检查未通过，请查看 PR 的检查结果。")
      {:error, :merge_blocked} -> ask(ctx, i, r, "GitHub 当前不允许合并，请检查冲突、所需审批和分支规则。")
      error -> error
    end
  end

  @doc "无法原地修订时保留现场，等待人重新选择。"
  @spec blocked(map(), String.t()) :: :ok | {:error, term()}
  def blocked(job, reason), do: ask(job, job.issue, hd(job.history.records), reason)

  defp ask(ctx, i, r, reason) do
    url = pr_url(ctx, r)
    note = if reason, do: "\n\n#{reason}", else: ""
    summary = "**待我验收** · [PR ##{r.pr}](#{url}) · [#{r.sha}](#{url}/commits/#{r.sha})\n\n[查看审查依据](#{r.review_url})，建议 **#{r.proposal}**。#{note}"
    with :ok <- summary(ctx.app, i, r, summary), do: Issues.move(ctx, i, "Human Review", "待决定")
  end

  defp summary(app, i, %{kind: "a"} = r, body), do: History.update(app, i, r, body, "Wait")
  defp summary(app, i, r, body), do: History.publish(app, i, %{r | kind: "a", choice: "Wait"}, body)
  defp pr_url(ctx, r), do: "https://github.com/#{ctx.app.repo}/pull/#{r.pr}"
end

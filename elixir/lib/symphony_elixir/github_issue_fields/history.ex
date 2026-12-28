defmodule SymphonyElixir.GitHubIssueFields.History do
  @moduledoc """
  用同一张 Issue 上的工作汇报、独立评审和验收摘要恢复进展。
  标记只允许宿主生成的定长标识、数字和枚举；任何意见都必须写进可见正文。
  """
  alias SymphonyElixir.GitHubIssueFields.API

  @marker ~r/\A([wra])\|([1-9]\d*)\|([1-9]\d*)\|(0|[1-9]\d*)\|([0-9a-f]{40})\|(-|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\|(-|Merge|Revise|Rework)\|(-|Auto|Wait|Merge|Revise|Rework)\z/
  @prefix "\n\n<!-- symphony:v1|"
  @actions ~w(Merge Revise Rework)

  @doc "拒绝隐形注释与空白输出。只接受可见的汇报、证据和可选的工单正文。"
  @spec visible?(term()) :: boolean()
  def visible?(s) when is_binary(s) do
    String.trim(s) != "" and byte_size(s) <= 40_000 and
      not Regex.match?(~r/<!--|-->|<\s*(?:script|style|template|noscript|input|iframe)\b|[\x{200B}\x{2060}\x{FEFF}]|^\s*\[[^\]\n]+\]:\s*\S/imu, s)
  end

  def visible?(_), do: false

  @doc "按时间顺序保留所有评论。仅本 App 的有效标记参与恢复，最新记录排在最前。"
  @spec read(map(), map()) :: {:ok, map()} | {:error, term()}
  def read(app, issue), do: pages(app, issue, 1, %{records: [], comments: []})

  defp pages(app, issue, page, acc) do
    path = "/repos/#{app.repo}/issues/#{issue.native_ref.number}/comments"

    with {:ok, items} when is_list(items) <- API.request(app, :get, path, params: [per_page: 100, page: page]),
         {:ok, history} <- parse(items, app, issue.native_ref.number, acc) do
      if length(items) == 100 do
        pages(app, issue, page + 1, history)
      else
        {:ok, %{history | comments: Enum.reverse(history.comments)}}
      end
    else
      {:error, _} = e -> e
      _ -> {:error, :invalid_github_response}
    end
  end

  defp parse(items, app, number, acc) do
    Enum.reduce_while(items, {:ok, acc}, fn row, {:ok, h} ->
      body = row["body"] || ""

      if bot?(row, app) and String.contains?(body, "<!-- symphony:") do
        append(row, number, h)
      else
        {:cont, {:ok, add_comment(h, row, body)}}
      end
    end)
  end

  defp add_comment(h, row, text) do
    author = get_in(row, ["user", "login"]) || "ghost"
    %{h | comments: [{author, text} | h.comments]}
  end

  defp append(row, number, h) do
    case decode(row["body"], number) do
      {:ok, r} ->
        review = Enum.find(h.records, &(&1.kind == "r" and &1.sha == r.sha and &1.pr == r.pr))
        link = if review, do: review.url, else: row["html_url"]
        entry = Map.merge(r, %{id: row["id"], url: row["html_url"], review_url: link})
        {:cont, {:ok, add_comment(%{h | records: [entry | h.records]}, row, r.text)}}

      error ->
        {:halt, error}
    end
  end

  defp bot?(row, app) do
    get_in(row, ["user", "login"]) == app.slug <> "[bot]" and
      get_in(row, ["performed_via_github_app", "id"]) == app.id
  end

  @doc "生成一条现有角色消息的机器标记，摘要覆盖正文和全部标记，拒绝额外属性。"
  @spec render(map(), String.t()) :: {:ok, String.t()} | {:error, atom()}
  def render(r, text) do
    payload = Enum.join([r.kind, r.issue, r.pr, r.seed, r.sha, r.thread, r.proposal, r.choice], "|")

    if visible?(text) and Regex.match?(@marker, payload) and valid_role?(r) do
      {:ok, text <> @prefix <> payload <> "|" <> digest(text, payload) <> " -->"}
    else
      {:error, :invalid_public_report}
    end
  end

  defp valid_role?(%{kind: "w", proposal: "-", choice: "-"}), do: true
  defp valid_role?(%{kind: "r", proposal: p, choice: c}) when p in @actions and c in ["Wait", "Auto"], do: true
  defp valid_role?(%{kind: "a", proposal: p, choice: c}) when p in @actions and c in ["Wait" | @actions], do: true
  defp valid_role?(_), do: false

  defp digest(text, payload), do: :crypto.hash(:sha256, text <> "\n" <> payload) |> Base.encode16(case: :lower)

  @doc "检查完整格式和所属工单，正文被改动时拒绝沿用原结论。"
  @spec decode(String.t(), pos_integer()) :: {:ok, map()} | {:error, atom()}
  def decode(body, number) do
    with [visible, hidden] <- String.split(body, @prefix),
         [_, payload, hash] <- Regex.run(~r/\A([^\n]+)\|([a-f0-9]{64}) -->\z/, hidden),
         true <- hash == digest(visible, payload),
         [_, k, i, p, seed, sha, t, a, c] <- Regex.run(@marker, payload),
         true <- i == to_string(number),
         r = %{
           kind: k,
           issue: number,
           pr: String.to_integer(p),
           seed: String.to_integer(seed),
           sha: sha,
           thread: t,
           proposal: a,
           choice: c,
           text: visible
         },
         true <- valid_role?(r) and visible?(visible) do
      {:ok, r}
    else
      _ -> {:error, :invalid_symphony_record}
    end
  end

  @doc "一条消息只记录一个版本的同一种结果。回执丢失时从 GitHub 认回。"
  @spec publish(map(), map(), map(), String.t()) :: :ok | {:error, term()}
  def publish(app, issue, r, text) do
    with {:ok, body} <- render(r, text),
         {:ok, h} <- read(app, issue) do
      case existing(h, r) do
        nil -> write(app, issue, r, :post, "issues/#{r.issue}/comments", body)
        %{text: ^text, choice: choice} when choice == r.choice -> :ok
        _ -> {:error, :conflicting_report}
      end
    end
  end

  @doc "只更新机器人自己的验收摘要，记录消费过的决定；不在上下文中发额外的状态消息。"
  @spec update(map(), map(), map(), String.t(), String.t()) :: :ok | {:error, term()}
  def update(app, issue, %{kind: "a"} = r, text, choice) do
    next = %{r | choice: choice}

    with {:ok, body} <- render(next, text) do
      write(app, issue, next, :patch, "issues/comments/#{r.id}", body)
    end
  end

  defp write(app, issue, r, method, path, body) do
    case API.request(app, method, "/repos/#{app.repo}/" <> path, json: %{body: body}) do
      {:ok, %{"body" => ^body}} ->
        :ok

      {:error, _} = error ->
        with {:ok, h} <- read(app, issue),
             %{choice: choice, text: text} = found when choice == r.choice <- existing(h, r),
             {:ok, ^body} <- render(found, text) do
          :ok
        else
          _ -> error
        end

      _ ->
        {:error, :comment_not_confirmed}
    end
  end

  defp existing(h, r), do: Enum.find(h.records, &(&1.kind == r.kind and &1.pr == r.pr and &1.sha == r.sha))
end

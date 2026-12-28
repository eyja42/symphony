defmodule SymphonyElixir.GitHubIssueFields.API do
  @moduledoc "固定 GitHub API 主机和认证边界。安装身份过期时换取新令牌，连接中断时只重试读取。"

  alias SymphonyElixir.GitHubIssueFields.AppToken

  @type auth :: AppToken.t() | String.t()
  @type result :: {:ok, term()} | {:error, atom() | {:github_api_status, integer()}}

  @doc "由宿主构造路径，不跟随重定向，不记录响应正文，不自动重放写入。"
  @spec request(auth(), atom(), String.t()) :: result()
  def request(auth, method, path), do: request(auth, method, path, [])

  @doc "按请求提供查询参数或 JSON 正文。"
  @spec request(auth(), atom(), String.t(), keyword()) :: result()
  def request(%AppToken{} = app, method, path, opts) do
    with {:ok, token} <- AppToken.fetch(app),
         {:error, {:github_api_status, 401}} <- request(token, method, path, opts),
         {:ok, new_token} <- AppToken.fetch(app, token) do
      request(new_token, method, path, opts)
    end
  end

  def request(token, method, "/" <> _ = path, opts) when is_binary(token) do
    options = [
      method: method,
      url: "https://api.github.com" <> path,
      headers: [{"authorization", "Bearer " <> token}, {"user-agent", "symphony-elixir"}, {"x-github-api-version", "2026-03-10"}, {"accept", "application/vnd.github+json"}],
      redirect: false,
      retry: false,
      decode_body: false,
      connect_options: [timeout: 15_000],
      receive_timeout: 30_000
    ]

    request = options ++ opts

    # 只对读取与短期令牌签发重试。业务写入丢失回执时先核对 GitHub。
    read = method == :get or (path == "/graphql" and match?(%{query: "query" <> _}, opts[:json])) or String.ends_with?(path, "/access_tokens")

    request
    |> send_request(read)
    |> decode()
  end

  defp send_request(request, read) do
    case Req.request(request) do
      {:error, %Req.TransportError{}} when read -> Req.request(request)
      result -> result
    end
  end

  defp decode(response) do
    case response do
      {:ok, %{status: code, body: body}} when code in 200..299 ->
        case Jason.decode(body) do
          {:ok, data} -> {:ok, data}
          _ -> {:error, :invalid_github_response}
        end

      {:ok, %{status: status}} ->
        {:error, {:github_api_status, status}}

      {:error, _} ->
        {:error, :github_api_request}
    end
  end

  @doc "拒绝部分成功的 GraphQL 响应，避免用缺失的数据作授权决定。"
  @spec graphql(auth(), String.t(), map()) :: result()
  def graphql(auth, query, variables) do
    case request(auth, :post, "/graphql", json: %{query: query, variables: variables}) do
      {:ok, %{"data" => data} = body} when is_map(data) and not is_map_key(body, "errors") -> {:ok, data}
      {:ok, _} -> {:error, :incomplete_issue_data}
      error -> error
    end
  end
end

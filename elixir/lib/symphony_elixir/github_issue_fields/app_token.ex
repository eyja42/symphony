defmodule SymphonyElixir.GitHubIssueFields.AppToken do
  @moduledoc "为当前工作流串行换取安装令牌。私钥只用于本地签名，短期令牌仅驻留在宿主内存。"

  use GenServer

  alias SymphonyElixir.GitHubIssueFields.API

  @enforce_keys [:owner, :slug, :id, :client_id, :installation_id, :key_path, :repo]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          owner: String.t(),
          repo: String.t(),
          slug: String.t(),
          id: pos_integer(),
          client_id: String.t(),
          installation_id: pos_integer(),
          key_path: Path.t()
        }

  @doc "启动单工作流的令牌缓存，启动时不访问 GitHub。"
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "读取宿主的 App 描述文件，拒绝不匹配的个人仓库、缺失的私钥及歧义配置。"
  @spec load(map()) :: {:ok, t()} | {:error, atom()}
  def load(%{"repository" => repo, "app_credentials" => path} = provider) when is_binary(repo) and is_binary(path) do
    with [owner, name] <- String.split(repo, "/"),
         true <- Regex.match?(~r/\A[A-Za-z0-9-]+\z/, owner) and Regex.match?(~r/\A[A-Za-z0-9_.-]+\z/, name) and name not in [".", ".."],
         false <- Map.has_key?(provider, "token"),
         :absolute <- Path.type(path),
         {:ok, contents} <- File.read(path),
         {:ok, %{"owner" => ^owner, "app_slug" => slug, "app_id" => id, "client_id" => client, "installation_id" => installation, "private_key_path" => key}} <- Jason.decode(contents),
         true <- valid_identity?(id, installation, slug, client),
         true <- is_binary(key) and Path.type(key) == :absolute and File.regular?(key) do
      {:ok,
       %__MODULE__{
         owner: owner,
         repo: repo,
         slug: slug,
         id: id,
         client_id: client,
         installation_id: installation,
         key_path: key
       }}
    else
      _ -> {:error, :invalid_app_credentials}
    end
  end

  def load(_), do: {:error, :invalid_app_credentials}

  defp valid_identity?(id, installation, slug, client) do
    is_integer(id) and id > 0 and is_integer(installation) and installation > 0 and
      is_binary(slug) and slug != "" and is_binary(client) and client != ""
  end

  @doc "按需续期。并发请求若拒绝的是同一枚旧令牌，后来的请求复用已换取的新令牌。"
  @spec fetch(t(), String.t() | nil) :: {:ok, String.t()} | {:error, term()}
  def fetch(%__MODULE__{} = app, rejected \\ nil) do
    GenServer.call(__MODULE__, {app, rejected}, :infinity)
  catch
    # 进程重启时，GenServer.call 的退出信息可能包含刚失效的令牌。
    :exit, _ -> {:error, :app_token_unavailable}
  end

  @impl true
  def init(nil) do
    Process.flag(:sensitive, true)
    {:ok, nil}
  end

  @impl true
  def handle_call({app, rejected}, _from, cache) do
    # 给在途请求和时钟偏差留出两分钟。空闲时不启动后台刷新任务。
    cutoff = System.system_time(:second) + 120

    case cache do
      {^app, token, expiry} when token != rejected and expiry > cutoff ->
        {:reply, {:ok, token}, cache}

      _ ->
        case exchange(app) do
          {:ok, token, expiry} -> {:reply, {:ok, token}, {app, token, expiry}}
          error -> {:reply, error, nil}
        end
    end
  end

  @impl true
  def format_status(status), do: Map.new(status, fn {k, _} -> {k, :redacted} end)

  # 个人安装覆盖全部仓库，每次签发限制为本工作流的一个仓库。
  defp exchange(%{id: id, installation_id: installation, owner: owner, slug: slug} = app) do
    path = "/app/installations/#{installation}"

    with {:ok, jwt} <- sign(app),
         {:ok, %{"id" => ^installation, "app_id" => ^id, "app_slug" => ^slug, "account" => %{"login" => ^owner, "type" => "User"}, "suspended_at" => nil}} <-
           API.request(jwt, :get, path),
         {:ok, %{"token" => "ghs_" <> rest = token, "expires_at" => expires}} when rest != "" and is_binary(expires) <-
           API.request(jwt, :post, path <> "/access_tokens",
             json: %{repositories: [Path.basename(app.repo)], permissions: %{contents: "write", issues: "write", pull_requests: "write", checks: "read", statuses: "read"}}
           ),
         {:ok, datetime, _} <- DateTime.from_iso8601(expires),
         expiry = DateTime.to_unix(datetime),
         true <- expiry > System.system_time(:second) + 120 do
      {:ok, token, expiry}
    else
      {:error, :invalid_app_private_key} = error -> error
      {:error, {:github_api_status, _}} -> {:error, :app_authentication_failed}
      {:error, :github_api_request} = error -> error
      _ -> {:error, :invalid_installation}
    end
  end

  defp sign(app) do
    now = System.system_time(:second)
    header = encode(%{alg: "RS256", typ: "JWT"})
    claims = encode(%{iss: app.client_id, iat: now - 60, exp: now + 540})
    input = header <> "." <> claims

    with {:ok, pem} <- File.read(app.key_path),
         [entry] <- :public_key.pem_decode(pem),
         key when elem(key, 0) == :RSAPrivateKey <- :public_key.pem_entry_decode(entry) do
      signature = :public_key.sign(input, :sha256, key)
      {:ok, input <> "." <> Base.url_encode64(signature, padding: false)}
    else
      _ -> {:error, :invalid_app_private_key}
    end
  rescue
    # 解码错误的异常包含输入片段，不能传到工作流日志。
    _ -> {:error, :invalid_app_private_key}
  end

  defp encode(data), do: data |> Jason.encode!() |> Base.url_encode64(padding: false)
end

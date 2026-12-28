defmodule SymphonyElixir.GitHubIssueFieldsTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Config.Schema

  alias SymphonyElixir.GitHubIssueFields.{
    Adapter,
    API,
    AppToken,
    Checkout,
    CodexRunner,
    History,
    Init,
    Issues,
    Lifecycle,
    Policy,
    PullRequests,
    Runner,
    Runtime
  }

  alias SymphonyElixir.{Config, Workflow, WorkflowStore}

  @repo "alice/research"
  @sha String.duplicate("a", 40)
  @url "https://github.com/#{@repo}/issues/6"
  @pr "https://github.com/#{@repo}/pull/8"
  @review %{kind: "r", issue: 6, pr: 8, seed: 0, sha: @sha, thread: "-", proposal: "Revise", choice: "Wait"}
  @provider %{"repository" => @repo, "app_credentials" => "/host/config.json"}
  @refresh %{"pageInfo" => %{"hasNextPage" => false}}

  setup do
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)
    :ok
  end

  @tag :tmp_dir
  test "init requires a real commit and a GitHub origin and does not rewrite a user workflow", %{tmp_dir: dir} do
    git = fn args -> assert {_, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true) end
    git.(~w(init -q))
    assert {:error, :no_commit} = Init.local(dir)
    git.(["-c", "user.name=local", "-c", "user.email=t@local", "commit", "--allow-empty", "-m", "base"])
    assert {:error, :invalid_origin} = Init.local(dir)
    git.(~w(remote add origin https://outside.invalid/alice/research))
    assert {:error, :invalid_origin} = Init.local(dir)

    for url <- ["git@github.com:alice/research.git", "https://github.com/alice/research/", "ssh://git@github.com/alice/research.git"] do
      git.(["remote", "set-url", "origin", url])
      assert {:ok, _, @repo} = Init.local(dir)
    end

    assert {:ok, path} = Init.workflow(dir, dir, @provider)
    File.write!(path, "\r\n仅接收这一个仓库\n", [:append])
    assert {:ok, ^path} = Init.workflow(dir, dir, @provider)
    assert {:ok, %{prompt: prompt, config: config}} = Workflow.load(path)
    assert String.ends_with?(prompt, "仅接收这一个仓库")
    assert {:ok, parsed} = Schema.parse(config)
    assert config["workspace"] == Path.join(dir, "workspaces/symphony")
    assert parsed.workspace == config["workspace"]
    assert parsed.permissions["working"]["writable_roots"] == %{}
    refute Map.has_key?(parsed.permissions["review"], "writable_roots")
    assert parsed.tracker.active_states == ["Queued", "In Progress"]
    assert parsed.human_review == %{"on_fail" => true, "on_pass" => true}
    assert parsed.server.port == 0
    assert {:error, :invalid_workflow} = Init.workflow(dir, dir, %{@provider | "app_credentials" => "/other"})
  end

  @tag :tmp_dir
  test "dispatch opens with the unattended notice and puts task details before role instructions", %{tmp_dir: dir} do
    start_runtime(dir, fn _ -> flunk("unexpected request") end)
    {:ok, issue} = Issues.normalize(@repo, Map.put(row("In Progress"), "body", "支持空输入"))
    pr = %{url: @pr, head_sha: @sha}
    job = %{issue: issue, history: %{comments: []}, role: :working, mode: :revise, thread: "worker", pr: pr, path: dir}
    {:ok, _, work_prompt} = Runner.prepare_session(%{job | mode: :new, pr: nil}, [])
    {:ok, _, review_prompt} = Runner.prepare_session(%{job | role: :review, mode: :review}, [])
    {:ok, _, revise_prompt} = Runner.prepare_session(job, [])
    worker = work_prompt.(:fresh)
    review = review_prompt.(:fresh)
    resumed = revise_prompt.(:continued)
    fallback = revise_prompt.(:fresh)
    intro = "你是由 Symphony 调度的 Agent，当前处于无人值守的工作流程中。你正在处理来自任务跟踪系统的一张工单。"

    for prompt <- [worker, review, resumed, fallback] do
      assert String.starts_with?(prompt, intro <> "\n\n")
      refute prompt =~ @sha
      refute prompt =~ "Next-Action:"
      refute prompt =~ "个人 GitHub 身份"
      refute prompt =~ "提交成功后立即结束"

      for field <- [issue.identifier, issue.title, issue.description] do
        assert length(:binary.matches(prompt, field)) == 1
      end

      refute prompt =~ @url
      refute prompt =~ "{}"
    end

    assert worker =~ "#{issue.description}\n\n你是 Working Agent"
    assert worker =~ "symphony_submit_work"
    refute worker =~ @pr

    assert review =~ "#{issue.description}\n\nPR：#{@pr}\n\n你是 Review Agent"
    assert review =~ "symphony_submit_review"
    refute review =~ "symphony_submit_work"
    assert resumed =~ "#{issue.description}\n\nPR：#{@pr}\n\n本次决定为 Revise"
    refute resumed =~ "symphony_submit_work"
    assert String.starts_with?(fallback, resumed <> "\n\n你是 Working Agent")
    assert fallback =~ "symphony_submit_work"
  end

  test "only matching Issue fields dispatch and labels cannot override them" do
    states = [
      {nil, false},
      {"Todo", false},
      {"Queued", true},
      {"In Progress", true},
      {"Human Review", false},
      {"Merging", false},
      {"Done", false}
    ]

    for {state, allowed} <- states do
      assert {:ok, i} = Issues.normalize(@repo, row(state))
      assert i.dispatchable == allowed
      assert i.native_ref.repository == @repo
      assert i.native_ref.number == 6
    end

    assert {:ok, %{state: "Closed", dispatchable: false}} = Issues.normalize(@repo, Map.put(row("Queued"), "state", "CLOSED"))
    assert {:error, :different_repository} = Issues.normalize("other/research", row("Queued"))
    partial = put_in(row("Queued"), ["issueFieldValues", "pageInfo", "hasNextPage"], true)
    assert {:error, :invalid_github_response} = Issues.normalize(@repo, partial)
  end

  test "review gates default independently and role operations are opt-in" do
    cfg = %{"tracker" => %{"kind" => "github_issue_fields", "provider" => @provider, "required_labels" => ["bug"]}}
    assert {:ok, parsed} = Schema.parse(Map.put(cfg, "human_review", %{"on_fail" => false}))
    assert parsed.human_review == %{"on_pass" => true, "on_fail" => false}
    assert parsed.tracker.required_labels == []
    assert {:error, _} = Schema.parse(Map.put(cfg, "human_review", %{"on_pas" => false}))
    assert {:error, _} = Schema.parse(Map.put(cfg, "permissions", %{"working" => %{"merge" => true}}))
    assert [%{name: "symphony_submit_work"}] = Policy.tools(:working, %{})
    assert [%{name: "symphony_submit_review"}] = Policy.tools(:review, %{})
    perms = %{"working" => %{"create_issue" => true, "edit_requirements" => true}}
    assert Enum.map(Policy.tools(:working, perms), & &1.name) == ~w(symphony_submit_work symphony_create_issue symphony_edit_requirements)
    assert length(Policy.tools(:review, perms)) == 1
    assert Runtime.address(@repo) == Runtime.address("Alice/Research")
    refute Runtime.address(@repo) == Runtime.address("alice/other")
  end

  test "only working accepts a named directory map and workspace must be a path string" do
    for value <- [%{root: "old"}, 42, ["work"]] do
      assert {:error, {:invalid_workflow_config, message}} = Schema.parse(%{workspace: value})
      assert message =~ "workspace"
    end

    invalid = for path <- [nil, 12, "  ", "../other", "~/cache", "a\0b"], do: %{bad: path}

    for roots <- [true, nil, "dir", ["dir"], %{"" => "dir"} | invalid] do
      assert {:error, {:invalid_workflow_config, message}} = Schema.parse(%{permissions: %{working: %{writable_roots: roots}}})
      assert message =~ "writable_roots"
    end

    assert {:error, _} = Schema.parse(%{permissions: %{review: %{writable_roots: %{skills: ".agents/skills"}}}})
  end

  @tag :tmp_dir
  test "each checkout gets its own skills and shares only the host cache", %{tmp_dir: dir} do
    cache = Path.join(dir, "shared cache")
    permissions = %{working: %{writable_roots: %{skills: ".agents/skills", cache: cache}}}
    assert {:ok, settings} = Schema.parse(%{permissions: permissions})
    assert [%{name: "symphony_submit_work"}] = Policy.tools(:working, settings.permissions)

    for checkout <- ["one/work-0", "two/work-9"] do
      work = Path.join(dir, checkout)
      skills = Path.join(work, ".agents/skills")
      File.mkdir_p!(work)
      File.write!(Path.join(work, "WORKFLOW.md"), "---\npermissions: {working: {writable_roots: {extra: .codex}}}\n---")
      assert {:ok, roots} = Policy.writable_roots(settings.permissions, :working, work)
      assert roots == %{"skills" => skills, "cache" => cache}
      assert File.dir?(skills) and File.dir?(cache)
      assert Enum.sort(CodexRunner.turn_policy(:working, work, roots).writableRoots) == Enum.sort([Path.join(work, ".git"), skills, cache])
    end

    review = Path.join(dir, "one/review-sha")
    assert {:ok, roots} = Policy.writable_roots(settings.permissions, :review, review)
    refute File.exists?(review)
    assert CodexRunner.turn_policy(:review, review, roots) == %{type: "readOnly", networkAccess: true}
  end

  @tag :tmp_dir
  test "a link or file in the checkout cannot redirect a grant", %{tmp_dir: dir} do
    work = Path.join(dir, "work")
    outside = Path.join(dir, "outside")
    link = Path.join(work, ".agents")
    File.mkdir_p!(work)
    File.mkdir_p!(outside)
    roots = %{"working" => %{"writable_roots" => %{"skills" => ".agents/skills"}}}
    File.write!(link, "not a directory")
    assert {:error, {:unsafe_writable_root, "skills", _}} = Policy.writable_roots(roots, :working, work)
    File.rm!(link)

    if match?({:win32, _}, :os.type()) do
      assert {_, 0} = System.cmd("cmd.exe", ["/d", "/c", "mklink", "/j", ".agents", "..\\outside"], cd: work)
      on_exit(fn -> File.rmdir!(link) end)
    else
      File.ln_s!(outside, link)
    end

    assert {:error, {:unsafe_writable_root, "skills", _}} = Policy.writable_roots(roots, :working, work)
    refute File.exists?(Path.join(outside, "skills"))
  end

  @tag :tmp_dir
  test "revisions resolve host grants from the same snapshot as the cached workflow", %{tmp_dir: dir} do
    ctx = start_runtime(dir, fn _ -> flunk("unexpected request") end)
    path = Workflow.workflow_file_path()
    original = File.read!(path)
    work = Path.join(dir, "work-0")
    agents = Path.join(work, ".agents")
    cache = Path.join(dir, "cache")
    config = "writable_roots: {agents: .agents, cache: #{Jason.encode!(cache)}}"
    template = "\n{{ permissions.working.writable_roots.agents }}\n{{ permissions.working.writable_roots.cache }}\n"
    granted = String.replace(original, "writable_roots: {}", config) <> template
    File.write!(path, granted)

    {:ok, issue} = Issues.normalize(@repo, Map.put(row("In Progress"), "body", "writable_roots: {injected: .codex}"))
    job = %{role: :working, path: work, app: ctx.app, issue: issue, history: %{comments: []}, mode: :revise, pr: nil}

    assert {:ok, first, build_prompt} = Runner.prepare_session(job, [])
    git = Path.join(work, ".git")
    assert Enum.sort(first.turn_sandbox_policy.writableRoots) == Enum.sort([git, agents, cache])

    # 连续保存时，文件长度和修改时间都可能不变。
    previous_time = File.stat!(path).mtime
    revoked = original <> String.duplicate(" ", byte_size(granted) - byte_size(original))
    File.write!(path, revoked)
    File.touch!(path, previous_time)
    assert {:ok, next, next_prompt} = Runner.prepare_session(job, [])
    assert next.turn_sandbox_policy.writableRoots == [git]
    assert :sys.get_state(WorkflowStore).stamp == revoked

    for history <- [:fresh, :continued] do
      assert build_prompt.(history) =~ "#{agents}\n#{cache}"
      refute next_prompt.(history) =~ cache
    end

    File.write!(path, "---\ntracker: [\n---\nbroken")
    assert {:error, {:workflow_parse_error, _}} = Runner.prepare_session(job, [])
  end

  test "public evidence is mandatory and metadata cannot carry arbitrary text or a different decision" do
    assert {:ok, body} = History.render(@review, "测试用例 1 失败\n\nNext-Action: Revise")
    assert {:ok, %{choice: "Wait", proposal: "Revise"}} = History.decode(body, 6)

    for text <- ["", "  ", "text<!-- hidden -->", "[comment]: https://hidden", "hidden\u200b", "<script>ignored</script>"] do
      refute History.visible?(text)
    end

    for altered <- [String.replace(body, "Revise", "Merge"), String.replace(body, "失败", "通过"), body <> "x"] do
      assert {:error, _} = History.decode(altered, 6)
    end

    assert {:error, _} = History.render(%{@review | thread: "secret note"}, "ok")
    assert {:error, _} = History.render(%{@review | choice: "Merge"}, "ok")
    assert {:error, _} = History.decode(body, 7)
  end

  test "restart picks latest unreviewed head, respects override and keeps rework separate" do
    pr = %{head_sha: @sha, url: @pr}
    assert Lifecycle.route(nil, nil) == :work
    assert Lifecycle.route(pr, nil) == :review
    assert Lifecycle.route(pr, @review) == :wait
    assert Lifecycle.route(pr, %{@review | choice: "Auto"}) == :revise
    assert Lifecycle.route(pr, %{@review | choice: "Auto", proposal: "Merge"}) == :merge
    human = %{@review | kind: "a", choice: "Merge"}
    assert Lifecycle.route(pr, human) == :merge
    assert Lifecycle.route(%{pr | head_sha: String.duplicate("b", 40)}, human) == :review
    assert Lifecycle.route(%{pr | url: @pr <> "1"}, human) == :review
    assert Lifecycle.route(nil, human) == :missing_pr
    assert Lifecycle.route(nil, %{human | choice: "Rework"}) == :work
    {:ok, i} = Issues.normalize(@repo, row("Queued"))
    assert Checkout.target(i, 8).branch == "symphony/issue-6-after-8"
    refute Checkout.target(i, 0).branch == Checkout.target(i, 8).branch
  end

  @tag :tmp_dir
  test "revise resumes or falls back, rework and independent review always start new threads", %{tmp_dir: dir} do
    job = %{mode: :revise, role: :working, thread: "original"}
    roots = %{"cache" => Path.join(dir, "cache")}
    policy = CodexRunner.turn_policy(:working, dir, roots)
    binding = %{tracker_settings: %{assignment: job}, tool_specs: [], turn_sandbox_policy: policy}

    request = fn _, method, p ->
      refute Map.has_key?(p, :permissions)
      assert p.runtimeWorkspaceRoots == [dir]

      if p.sandbox == "workspace-write" do
        assert p.config.sandbox_workspace_write.writable_roots == policy.writableRoots
      else
        assert p.config == %{}
      end

      send(self(), {method, p})
      id = if method == "thread/resume", do: p.threadId, else: "fresh"
      sandbox = if p.sandbox == "workspace-write", do: Jason.decode!(Jason.encode!(policy)), else: %{"type" => "readOnly"}
      {:ok, %{"thread" => %{"id" => id, "ephemeral" => false}, "runtimeWorkspaceRoots" => [dir], "approvalPolicy" => "never", "sandbox" => sandbox}}
    end

    assert {:ok, "original", :continued} = CodexRunner.start_thread(dir, binding, request)
    assert_received {"thread/resume", %{threadId: "original", sandbox: "workspace-write"}}

    assert {:ok, "fresh", :fresh} =
             CodexRunner.start_thread(dir, binding, fn
               _, "thread/resume", _ -> {:error, {:response_error, %{"code" => -32_600, "message" => "no rollout found for thread id original"}}}
               id, method, p -> request.(id, method, p)
             end)

    assert_received {"thread/start", %{ephemeral: false, cwd: ^dir}}

    for {mode, role, expected} <- [{:new, :working, "workspace-write"}, {:review, :review, "read-only"}] do
      next = put_in(binding, [:tracker_settings, :assignment], %{job | mode: mode, role: role})
      next = %{next | turn_sandbox_policy: CodexRunner.turn_policy(role, dir, roots)}
      assert {:ok, "fresh", :fresh} = CodexRunner.start_thread(dir, next, request)
      assert_received {"thread/start", %{ephemeral: false, cwd: ^dir, sandbox: ^expected, dynamicTools: tools}}
      assert tools == []
      refute_received {"thread/resume", _}
    end
  end

  @app %AppToken{owner: "alice", repo: @repo, slug: "sym", id: 3, client_id: "app", installation_id: 11, key_path: "unused"}
  @repo_path "/repos/#{@repo}"
  @comments "#{@repo_path}/issues/6/comments"
  @fields %{"Symphony Status" => 1, "Symphony Decision" => 2}

  @tag :tmp_dir
  test "every dispatch includes the full paginated conversation in order, without recovery metadata", %{tmp_dir: dir} do
    {:ok, issue} = Issues.normalize(@repo, Map.put(row("In Progress"), "body", "原始要求"))
    {:ok, report} = History.render(@review, "**Review Agent**\n\n先前意见")
    first = for id <- 1..99, do: %{user: %{login: "alice", type: "User"}, body: "留言 #{id}"}

    ctx =
      start_runtime(dir, fn %{request_path: @comments} = c ->
        case Plug.Conn.fetch_query_params(c).query_params["page"] do
          "1" ->
            reply(c, first ++ [comment(3, report)])

          "2" ->
            reply(c, [
              %{user: %{login: "ci[bot]", type: "Bot"}, body: "检查结果"},
              %{user: nil, body: "保留这条讨论"},
              %{user: %{login: "alice"}, body: "我改主意了\n请先调研"}
            ])
        end
      end)

    assert {:ok, %{records: [%{kind: "r"}]} = history} = History.read(ctx.app, issue)

    expected =
      Enum.map_join(first, "\n\n", &("@alice\n" <> &1.body)) <>
        "\n\n@sym[bot]\n**Review Agent**\n\n先前意见\n\n@ci[bot]\n检查结果\n\n@ghost\n保留这条讨论\n\n@alice\n我改主意了\n请先调研"

    dispatches = [
      {:working, :new, :fresh},
      {:review, :review, :fresh},
      {:working, :revise, :continued},
      {:working, :revise, :fresh}
    ]

    for {role, mode, session} <- dispatches do
      job = %{issue: issue, history: history, role: role, mode: mode, pr: if(mode != :new, do: %{url: @pr})}
      {:ok, _, build_prompt} = Runner.prepare_session(Map.put(job, :path, dir), [])
      prompt = build_prompt.(session)
      assert prompt =~ "原始要求\n\n工单讨论（从早到晚）\n\n" <> expected
      assert length(:binary.matches(prompt, "请先调研")) == 1
      refute prompt =~ "<!-- symphony:"
    end
  end

  @tag :tmp_dir
  test "installation token is restricted to one repository and renewed once for concurrent callers", %{tmp_dir: dir} do
    file = Path.join(dir, "unit-test.pem")
    key = :public_key.generate_key({:rsa, 2048, 65_537})
    File.write!(file, :public_key.pem_encode([:public_key.pem_entry_encode(:RSAPrivateKey, key)]))
    app = %{@app | key_path: file}
    pid = self()
    if !Process.whereis(AppToken), do: start_supervised!(AppToken)

    Req.default_options(
      plug: fn conn ->
        case conn.request_path do
          "/app/installations/11" ->
            reply(conn, %{id: 11, app_id: 3, app_slug: "sym", account: %{login: "alice", type: "User"}, suspended_at: nil})

          "/app/installations/11/access_tokens" ->
            send(pid, {:scope, conn.body_params})
            token = "ghs_" <> Integer.to_string(System.unique_integer([:positive]))
            reply(conn, %{token: token, expires_at: DateTime.add(DateTime.utc_now(), 3600)})

          "/read" ->
            reply(conn, %{}, 401)
        end
      end
    )

    assert {:ok, token} = AppToken.fetch(app)
    assert_received {:scope, %{"repositories" => ["research"], "permissions" => %{"contents" => "write", "checks" => "read"}}}
    results = 1..6 |> Task.async_stream(fn _ -> AppToken.fetch(app, token) end) |> Enum.uniq()
    assert [{:ok, {:ok, renewed}}] = results
    refute renewed == token
    assert_received {:scope, _}
    refute_received {:scope, _}
    assert {:error, {:github_api_status, 401}} = API.request(app, :get, "/read")
    assert_received {:scope, _}
    refute_received {:scope, _}
  end

  test "only one complete scan can dispatch and paginated reads never trust partial GraphQL results" do
    mock(fn
      %{body_params: %{"variables" => %{"after" => nil}}} = c ->
        page = %{nodes: [row(nil), row("Todo")], pageInfo: %{hasNextPage: true, endCursor: "p2"}}
        reply(c, %{data: %{repository: %{issues: page}}})

      %{body_params: %{"variables" => %{"after" => "p2"}}} = c ->
        page = %{nodes: [row("Queued")], pageInfo: %{hasNextPage: false}}
        reply(c, %{data: %{repository: %{issues: page}}})
    end)

    assert {:ok, issues} = Issues.open(@app)
    assert Enum.sort(Enum.map(issues, & &1.state)) == ["Queued", "Todo"]
    mock(fn c -> reply(c, %{data: %{repository: nil}, errors: [%{type: "FORBIDDEN"}]}) end)
    assert {:error, :incomplete_issue_data} = Issues.open(@app)
  end

  test "a lost field or comment response is confirmed by reading back without reposting" do
    {:ok, i} = Issues.normalize(@repo, row("Queued"))
    {:ok, body} = History.render(@review, "依据")

    mock(fn
      %{method: "POST", request_path: "/graphql"} = c ->
        reply(c, %{data: %{nodes: [row("Human Review", "待决定")]}})

      %{method: "POST"} = c ->
        Process.put(:written, true)
        send(self(), {:write, c.body_params})
        Req.Test.transport_error(c, :timeout)

      %{request_path: @comments} = c ->
        if Process.get(:written), do: reply(c, [comment(3, body)]), else: reply(c, [])
    end)

    assert :ok = History.publish(@app, i, @review, "依据")
    assert :ok = History.publish(@app, i, @review, "依据")
    assert_received {:write, %{"body" => ^body}}
    refute_received {:write, _}
    assert :ok = Issues.move(%{app: @app, fields: @fields}, i, "Human Review", "待决定")
    assert_received {:write, %{"issue_field_values" => [%{"value" => "Human Review"}, %{"value" => "待决定"}]}}
    refute_received {:write, _}
  end

  test "a manual choice can override review, but forged comments and undecided fields cannot authorize a merge" do
    {:ok, i} = Issues.normalize(@repo, row("Human Review", "Merge"))
    {:ok, body} = History.render(%{@review | kind: "a"}, "建议修订")
    ctx = %{app: @app, fields: @fields}

    for {author, field, expected} <- [{9, "Merge", nil}, {3, "待决定", nil}, {3, "Merge", "Merging"}, {3, "Revise", "Queued"}] do
      mock(fn
        %{request_path: "/graphql"} = c ->
          reply(c, %{data: %{nodes: [row("Human Review", field)]}})

        %{request_path: @comments} = c ->
          reply(c, [comment(author, body)])

        %{method: "PATCH", body_params: %{"body" => b}} = c ->
          assert {:ok, %{choice: ^field}} = History.decode(b, 6)
          reply(c, %{body: b})

        %{body_params: %{"issue_field_values" => [%{"value" => v}]}} = c ->
          send(self(), {:status, v})
          reply(c, [%{issue_field_id: 1, single_select_option: %{name: v}}])
      end)

      assert :ok = Lifecycle.follow(ctx, i)
      if expected, do: assert_received({:status, ^expected}), else: refute_received({:status, _})
    end
  end

  test "CI is checked for the exact head, no checks allow a merge, pending and blocked never do" do
    {:ok, i} = Issues.normalize(@repo, row("Merging"))
    target = Checkout.target(i, 0)

    for {state, status, expected} <- [
          {nil, "clean", :ok},
          {"SUCCESS", "clean", :ok},
          {"PENDING", "clean", {:ok, :pending}},
          {"FAILURE", "clean", {:error, :ci_failed}},
          {"SUCCESS", "blocked", {:error, :merge_blocked}}
        ] do
      mock(fn
        %{request_path: @repo_path} = c ->
          reply(c, %{full_name: @repo, default_branch: "main", allow_squash_merge: true})

        %{request_path: @repo_path <> "/pulls/8"} = c ->
          reply(c, pr(target, status))

        %{request_path: "/graphql", body_params: %{"variables" => %{"sha" => @sha}}} = c ->
          rollup = if state, do: %{state: state}
          reply(c, %{data: %{repository: %{object: %{statusCheckRollup: rollup}}}})

        %{method: "PUT", body_params: %{"sha" => @sha, "merge_method" => "squash"}} = c ->
          send(self(), :merged)
          reply(c, %{merged: true})
      end)

      assert ^expected = PullRequests.merge(@app, target, @pr, @sha)
      if expected == :ok, do: assert_received(:merged), else: refute_received(:merged)
      assert {:error, :stale_version} = PullRequests.merge(@app, target, @pr, "other-head")
      refute_received :merged
    end
  end

  defp mock(plug) do
    if !Process.whereis(AppToken), do: start_supervised!(AppToken)
    :sys.replace_state(AppToken, fn _ -> {@app, "ghs_example", System.system_time(:second) + 3600} end)
    Req.default_options(plug: plug)
  end

  defp reply(c, data, code \\ 200), do: Plug.Conn.send_resp(c, code, Jason.encode!(data))
  defp comment(id, body), do: %{id: 77, performed_via_github_app: %{id: id}, user: %{login: "sym[bot]"}, body: body, html_url: @url <> "#issuecomment-77"}

  defp pr(target, status) do
    %{
      state: "open",
      html_url: @pr,
      number: 8,
      title: "title",
      body: @url,
      merged: false,
      mergeable: true,
      mergeable_state: status,
      head: %{ref: target.branch, repo: %{full_name: @repo}, sha: @sha},
      base: %{ref: "main", repo: %{full_name: @repo}}
    }
  end

  test "create a PR once even when GitHub loses the acknowledgement" do
    {:ok, i} = Issues.normalize(@repo, row("In Progress"))
    target = Checkout.target(i, 0)

    mock(fn
      %{request_path: @repo_path} = c ->
        reply(c, %{full_name: @repo, default_branch: "main"})

      %{method: "GET", request_path: @repo_path <> "/pulls"} = c ->
        if Process.get(:created), do: reply(c, [pr(target, "clean")]), else: reply(c, [])

      %{method: "POST", request_path: @repo_path <> "/pulls"} = c ->
        refute Process.get(:created)
        assert c.body_params["head"] == target.branch
        assert c.body_params["base"] == "main"
        assert String.contains?(c.body_params["body"], @url)
        Process.put(:created, true)
        Req.Test.transport_error(c, :timeout)
    end)

    assert {:ok, @pr} = PullRequests.create(@app, target, "Change", "Done")
    assert {:error, :pull_request_exists} = PullRequests.create(@app, target, "Change", "Done")
  end

  test "rework never closes a new head and treats a previously closed PR as complete" do
    {:ok, i} = Issues.normalize(@repo, row("Human Review", "Rework"))
    target = Checkout.target(i, 0)

    mock(fn
      %{request_path: @repo_path} = c ->
        reply(c, %{full_name: @repo, default_branch: "main"})

      %{method: "GET", request_path: @repo_path <> "/pulls/8"} = c ->
        current = if Process.get(:closed), do: "closed", else: "open"
        reply(c, %{pr(target, "clean") | state: current})

      %{method: "PATCH", body_params: %{"state" => "closed"}} = c ->
        refute Process.get(:closed)
        Process.put(:closed, true)
        reply(c, %{html_url: @pr, state: "closed", merged: false})
    end)

    assert {:error, :stale_version} = PullRequests.close(@app, target, @pr, "other")
    refute Process.get(:closed)
    assert :ok = PullRequests.close(@app, target, @pr, @sha)
    assert Process.get(:closed)
    assert :ok = PullRequests.close(@app, target, @pr, @sha)
  end

  test "only a confirmed merge can close the original issue on retry after a partial failure" do
    {:ok, i} = Issues.normalize(@repo, row("Done", "Merge"))
    {:ok, body} = History.render(%{@review | kind: "a", choice: "Merge"}, "用户验收")

    for merged <- [false, true] do
      mock(fn
        %{request_path: "/graphql"} = c ->
          reply(c, %{data: %{nodes: [row("Done", "Merge")]}})

        %{request_path: @comments} = c ->
          reply(c, [comment(3, body)])

        %{request_path: @repo_path <> "/pulls/8"} = c ->
          reply(c, %{merged: merged, head: %{sha: @sha}})

        %{method: "PATCH", request_path: @repo_path <> "/issues/6", body_params: %{"state" => "closed"}} = c ->
          send(self(), :closed_issue)
          reply(c, %{state: "closed"})
      end)

      assert :ok = Lifecycle.follow(%{app: @app, fields: @fields}, i)
      if merged, do: assert_received(:closed_issue), else: refute_received(:closed_issue)
    end
  end

  @tag :tmp_dir
  test "runtime scan hands off an existing PR, records only the role report and summary and never relaunches work", %{tmp_dir: dir} do
    {:ok, i} = Issues.normalize(@repo, row("In Progress"))
    target = Checkout.target(i, 0)

    ctx =
      start_runtime(dir, fn
        %{request_path: "/graphql", body_params: %{"query" => "query Work" <> _}} = c ->
          page = %{nodes: [row("Todo"), row(nil), row("In Progress")], pageInfo: %{hasNextPage: false}}
          reply(c, %{data: %{repository: %{issues: page}}})

        %{request_path: "/graphql"} = c ->
          reply(c, %{data: %{nodes: [row("In Progress")]}})

        %{request_path: @repo_path} = c ->
          reply(c, %{full_name: @repo, default_branch: "main"})

        %{request_path: @repo_path <> "/pulls"} = c ->
          reply(c, [pr(target, "clean")])

        %{method: "GET", request_path: @comments} = c ->
          reply(c, Process.get(:reports, []))

        %{method: "POST", request_path: @comments, body_params: %{"body" => body}} = c ->
          Process.put(:reports, Process.get(:reports, []) ++ [comment(3, body)])
          reply(c, %{body: body})

        %{body_params: %{"issue_field_values" => updates}} = c ->
          send(self(), {:transition, updates})
          reply(c, Enum.map(updates, &%{issue_field_id: &1["field_id"], single_select_option: %{name: &1["value"]}}))
      end)

    assert %{"ready" => false} = Init.status(@repo)
    assert {:ok, [^i]} = Adapter.fetch_issues_by_states(["Queued", "In Progress"])
    assert %{"ready" => true} = Init.status(@repo)
    assert {:ok, %{role: :review} = job} = Lifecycle.take(ctx, i)
    binding = %{tracker_settings: %{assignment: job}, tool_specs: Policy.tools(:review, %{})}
    args = %{"next_action" => "Merge", "evidence" => "测试通过"}
    assert {:error, _} = Policy.execute(binding, "review", "symphony_submit_work", args)
    assert {:error, _} = Policy.execute(binding, "review", "symphony_submit_review", Map.put(args, "extra", "text"))
    assert :ok = Policy.execute(binding, "review", "symphony_submit_review", args)
    assert {:error, _} = Policy.execute(binding, "review", "symphony_submit_review", args)
    assert {:ok, :done} = CodexRunner.finish("review", {:ok, :done})
    assert :ok = Runner.run(i, [])
    assert_received {:transition, [%{"value" => "Human Review"}, %{"value" => "待决定"}]}
    assert {:ok, %{records: [summary, review]}} = History.read(ctx.app, i)
    assert review.kind == "r" and review.choice == "Wait"
    assert String.ends_with?(review.text, "Next-Action: Merge")
    assert summary.kind == "a" and String.contains?(summary.text, review.url)
  end

  @tag :tmp_dir
  test "queued work is claimed once and restart with a pending revision restores the previous thread and feedback", %{tmp_dir: dir} do
    {:ok, i} = Issues.normalize(@repo, row("Queued"))
    target = Checkout.target(i, 0)
    thread = "01234567-0123-4567-89ab-0123456789ab"
    original = "11234567-0123-4567-89ab-0123456789ab"
    {:ok, first} = History.render(%{@review | kind: "w", thread: original, proposal: "-", choice: "-", sha: String.duplicate("b", 40)}, "原会话提交")
    {:ok, work} = History.render(%{@review | kind: "w", thread: thread, proposal: "-", choice: "-"}, "初稿")
    report = "**Review Agent · 未通过** · [送审版本 aaaaaaaa](#{@pr}/commits/#{@sha})\n\n遗漏空输入\n\nNext-Action: Revise"
    {:ok, review} = History.render(%{@review | choice: "Auto"}, report)
    human = %{id: 88, user: %{login: "alice", type: "User"}, body: "请加一个测试"}

    ctx =
      start_runtime(dir, fn
        %{request_path: "/graphql"} = c ->
          reply(c, %{data: %{nodes: [row(Process.get(:stage, "Queued"))]}})

        %{request_path: @repo_path} = c ->
          reply(c, %{full_name: @repo, default_branch: "main"})

        %{request_path: @repo_path <> "/pulls"} = c ->
          reply(c, if(Process.get(:sent), do: [pr(target, "clean")], else: []))

        %{request_path: @comments} = c ->
          reply(c, if(Process.get(:sent), do: [%{comment(3, first) | id: 75}, comment(3, work), comment(3, review), human], else: []))

        %{body_params: %{"issue_field_values" => [%{"value" => "In Progress"}]}} = c ->
          refute Process.get(:stage)
          Process.put(:stage, "In Progress")
          reply(c, [%{issue_field_id: 1, single_select_option: %{name: "In Progress"}}])
      end)

    assert {:ok, %{role: :working, mode: :new, thread: nil}} = Lifecycle.take(ctx, i)
    assert Process.get(:stage) == "In Progress"
    Process.put(:sent, true)
    assert {:ok, %{role: :working, mode: :revise, thread: ^thread} = job} = Lifecycle.take(ctx, i)
    {:ok, _, build_prompt} = Runner.prepare_session(Map.put(job, :path, dir), [])
    prompt = build_prompt.(:continued)
    assert prompt =~ "@sym[bot]\n原会话提交\n\n@sym[bot]\n初稿\n\n@sym[bot]\n#{report}\n\n@alice\n请加一个测试"
    refute prompt =~ thread
  end

  defp start_runtime(dir, handler) do
    config = Path.join(dir, "app.json")
    key = Path.join(dir, "example.pem")
    File.write!(key, "test")
    File.write!(config, Jason.encode!(%{owner: "alice", app_slug: "sym", app_id: 3, installation_id: 11, client_id: "app", private_key_path: key}))
    {:ok, path} = Init.workflow(dir, dir, %{@provider | "app_credentials" => config})
    prior = Workflow.workflow_file_path()
    on_exit(fn -> Workflow.set_workflow_file_path(prior) end)
    Workflow.set_workflow_file_path(path)

    mock(fn
      %{body_params: %{"query" => "query Setup" <> _}} = c ->
        fields = [options(1, "Symphony Status", ["Todo", "Queued", "In Progress", "Human Review", "Merging", "Done"]), options(2, "Symphony Decision", ~w(待决定 Revise Rework Merge))]
        page = %{nodes: fields, pageInfo: %{hasNextPage: false}}
        reply(c, %{data: %{repository: %{nameWithOwner: @repo, issueFields: page}}})

      c ->
        handler.(c)
    end)

    :sys.replace_state(AppToken, fn _ -> {%{@app | key_path: key}, "ghs_example", System.system_time(:second) + 3600} end)
    start_supervised!(Runtime)
    assert {:ok, ctx} = Runtime.context()
    ctx
  end

  defp options(id, name, values), do: %{fullDatabaseId: id, name: name, options: Enum.map(values, &%{name: &1})}

  test "native turn permissions keep networking and restrict Git writes to the worker" do
    dir = Path.expand("scoped-workspace")
    assert {:ok, roots} = Policy.writable_roots(%{}, :working, dir)
    assert roots == %{}
    assert %{type: "workspaceWrite", networkAccess: true, writableRoots: [git]} = CodexRunner.turn_policy(:working, dir, roots)
    assert git == Path.join(dir, ".git")
    assert CodexRunner.turn_policy(:review, dir, roots) == %{type: "readOnly", networkAccess: true}
  end

  @busy {:error, {:response_error, %{"code" => -32_600, "message" => "thread original already has an active writer"}}}

  @tag :tmp_dir
  test "a workflow edit during thread start, resume or fork takes effect only on the next dispatch", %{tmp_dir: dir} do
    start_runtime(dir, fn _ -> flunk("unexpected request") end)
    {:ok, issue} = Issues.normalize(@repo, row("In Progress"))
    path = Workflow.workflow_file_path()
    old = String.replace(File.read!(path), "writable_roots: {}", "writable_roots: {cache: cache}") <> "\nOLD {{ permissions.working.writable_roots.cache }}"
    updated = old |> String.replace("cache", "build") |> String.replace("OLD", "NEW")
    cache = Path.join(dir, "cache")
    build = Path.join(dir, "build")
    git = Path.join(dir, ".git")

    for method <- ["thread/start", "thread/resume", "thread/fork"] do
      File.write!(path, old)
      mode = if method == "thread/start", do: :new, else: :revise
      job = %{role: :working, mode: mode, thread: "original", path: dir, issue: issue, pr: nil, history: %{comments: []}}
      assert {:ok, binding, prompt} = Runner.prepare_session(job, [])
      assert binding.turn_sandbox_policy.writableRoots == [git, cache]

      request = fn
        _, "thread/resume", _ when method == "thread/fork" ->
          @busy

        _, "thread/turns/list", _ ->
          {:ok, %{"data" => [%{"id" => "done", "status" => "completed"}]}}

        _, ^method, params ->
          assert params.config.sandbox_workspace_write.writable_roots == [git, cache]
          File.write!(path, updated)
          assert :ok = Config.validate!()
          thread = if method == "thread/fork", do: %{"id" => "copy", "forkedFromId" => "original"}, else: %{"id" => "original"}
          sandbox = Jason.decode!(Jason.encode!(binding.turn_sandbox_policy))
          {:ok, %{"thread" => Map.put(thread, "ephemeral", false), "runtimeWorkspaceRoots" => [dir], "approvalPolicy" => "never", "sandbox" => sandbox}}
      end

      assert {:ok, _, history} = CodexRunner.start_thread(dir, binding, request)
      assert prompt.(history) =~ "OLD #{cache}"
      assert {:ok, next, next_prompt} = Runner.prepare_session(job, [])
      assert next.turn_sandbox_policy.writableRoots == [git, build]
      assert next_prompt.(history) =~ "NEW #{build}"
    end
  end

  @tag :tmp_dir
  test "a desktop writer allows a revision fork only while the same completed turn stays latest", %{tmp_dir: dir} do
    job = %{role: :working, mode: :revise, thread: "original"}
    policy = CodexRunner.turn_policy(:working, dir, %{"agents" => Path.join(dir, ".agents")})
    binding = %{tracker_settings: %{assignment: job}, tool_specs: [], turn_sandbox_policy: policy}
    completed = {:ok, %{"data" => [%{"id" => "done", "status" => "completed"}]}}

    fork = %{
      "thread" => %{"id" => "copy", "forkedFromId" => "original", "ephemeral" => false},
      "runtimeWorkspaceRoots" => [dir],
      "approvalPolicy" => "never",
      "sandbox" => Jason.decode!(Jason.encode!(policy))
    }

    changed = {:ok, %{"data" => [%{"id" => "later", "status" => "completed"}]}}
    active = {:ok, %{"data" => [%{"id" => "later", "status" => "inProgress"}]}}
    interrupted = {:ok, %{"data" => [%{"id" => "later", "status" => "interrupted"}]}}

    for {reply, latest, expected} <- [
          {fork, completed, {:ok, "copy", :continued}},
          {fork, changed, {:error, :worker_thread_busy}},
          {fork, active, {:error, :worker_thread_busy}},
          {put_in(fork, ["sandbox", "writableRoots"], [dir <> "/stale" | policy.writableRoots]), completed, {:error, :incorrect_sandbox}},
          {put_in(fork, ["sandbox", "excludeSlashTmp"], false), completed, {:error, :incorrect_sandbox}},
          {Map.put(fork, "runtimeWorkspaceRoots", [dir <> "/other"]), completed, {:error, :incorrect_workspace}},
          {put_in(fork, ["thread", "forkedFromId"], "other"), completed, {:error, :worker_thread_busy}}
        ] do
      assert ^expected =
               CodexRunner.start_thread(dir, binding, fn
                 4, "thread/resume", %{threadId: "original"} ->
                   @busy

                 5, "thread/turns/list", %{threadId: "original", sortDirection: "desc", limit: 1} ->
                   completed

                 6, "thread/fork", %{threadId: "original", lastTurnId: "done", cwd: ^dir, ephemeral: false, sandbox: "workspace-write"} = p ->
                   assert p.runtimeWorkspaceRoots == [dir]
                   assert p.config.sandbox_workspace_write.writable_roots == policy.writableRoots
                   {:ok, reply}

                 7, "thread/turns/list", %{threadId: "original"} ->
                   latest
               end)
    end

    for reply <- [active, interrupted, {:ok, %{"data" => []}}, {:error, :response_timeout}] do
      assert {:error, :worker_thread_busy} =
               CodexRunner.start_thread(dir, binding, fn
                 4, "thread/resume", _ -> @busy
                 5, "thread/turns/list", _ -> reply
               end)
    end
  end

  test "an ambiguous resume result never spawns a duplicate worker" do
    job = %{role: :working, mode: :revise, thread: "original"}
    policy = CodexRunner.turn_policy(:working, "dir", %{})
    binding = %{tracker_settings: %{assignment: job}, tool_specs: [], turn_sandbox_policy: policy}

    cases = [
      {{:error, {:response_error, %{"code" => -32_600, "message" => "thread other already has an active writer"}}}, :codex_resume_failed},
      {{:error, :response_timeout}, :codex_resume_failed},
      {{:ok, %{"thread" => %{"id" => "other"}}}, :codex_resume_failed}
    ]

    for {response, reason} <- cases do
      assert {:error, ^reason} = CodexRunner.start_thread("dir", binding, fn 4, "thread/resume", %{threadId: "original"} -> response end)
    end
  end

  defp row(status, decision \\ nil) do
    fields = for {name, value} <- [{"Symphony Status", status}, {"Symphony Decision", decision}], value != nil, do: %{"field" => %{"name" => name}, "name" => value}
    %{"id" => "I_6", "number" => 6, "url" => @url, "state" => "OPEN", "title" => "Change", "labels" => ["enhancement"], "issueFieldValues" => Map.put(@refresh, "nodes", fields)}
  end
end

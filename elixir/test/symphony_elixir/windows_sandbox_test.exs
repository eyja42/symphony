defmodule SymphonyElixir.WindowsSandboxTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.GitHubIssueFields.{CodexRunner, Policy}

  @moduletag :live_e2e
  @moduletag timeout: 300_000
  @moduletag :tmp_dir
  if not match?({:win32, _}, :os.type()) or System.get_env("SYMPHONY_RUN_WINDOWS_SANDBOX") != "1" do
    @moduletag skip: "set SYMPHONY_RUN_WINDOWS_SANDBOX=1 on a Windows host with Codex sandbox configured"
  end

  test "real Codex directory grants and Git", %{tmp_dir: dir} do
    work = Path.join(dir, "work-0")
    cache = Path.join(dir, "cache")
    File.mkdir_p!(work)
    assert {_, 0} = System.cmd("git", ["init", "-q", work])
    assert {:ok, settings} = Schema.parse(%{permissions: %{working: %{writable_roots: %{agents: ".agents", cache: cache}}}})
    assert {:ok, roots} = Policy.writable_roots(settings.permissions, :working, work)
    skills = Path.join(work, ".agents/skills")
    File.mkdir_p!(skills)
    skill = Path.join(skills, "skill.txt")
    File.write!(skill, "initial")

    assert {:ok, port} = CodexRunner.open_port(work, 1_000_000)
    request(port, "initialize", %{clientInfo: %{name: "symphony-test", version: "1"}, capabilities: %{experimentalApi: true}})
    Port.command(port, Jason.encode!(%{method: "initialized"}) <> "\n")
    assert %{"status" => "ready"} = request(port, "windowsSandbox/readiness", %{})

    run = fn policy, command ->
      %{"exitCode" => code} = request(port, "command/exec", %{cwd: work, sandboxPolicy: policy, command: command})
      code
    end

    shell = fn policy, command -> run.(policy, ["cmd.exe", "/d", "/c", command]) end
    default = CodexRunner.turn_policy(:working, work, %{})
    worker = CodexRunner.turn_policy(:working, work, roots)
    review = CodexRunner.turn_policy(:review, work, roots)

    # 同一条命令同时使用现有工作树、新增子目录和外部缓存。
    assert shell.(worker, "mkdir .agents\\new && echo ok>.agents\\new\\ok && echo changed>.agents\\skills\\skill.txt && mkdir ..\\cache\\result && echo shared>..\\cache\\result\\worker.txt") == 0
    assert File.exists?(Path.join(work, ".agents/new/ok"))
    assert String.trim(File.read!(skill)) == "changed"
    assert String.trim(File.read!(Path.join(cache, "result/worker.txt"))) == "shared"
    refute shell.(worker, "echo denied>..\\outside.txt") == 0
    refute File.exists?(Path.join(dir, "outside.txt"))

    git = ["git", "-c", "safe.directory=#{work}", "-c", "core.longpaths=true", "-c", "user.name=test", "-c", "user.email=test@local"]
    assert run.(worker, git ++ ["add", ".agents/skills/skill.txt"]) == 0
    assert run.(worker, git ++ ["commit", "-qm", "sandbox"]) == 0
    assert {committed, 0} = System.cmd("git", ["show", "HEAD:.agents/skills/skill.txt"], cd: work)
    assert String.trim(committed) == "changed"

    # 撤销两个额外目录后，同一个工作区应恢复默认限制。
    assert shell.(default, "echo ok>ordinary.txt") == 0
    refute shell.(default, "echo denied>.agents\\skills\\skill.txt") == 0
    refute shell.(default, "echo denied>..\\cache\\default.txt") == 0
    assert String.trim(File.read!(skill)) == "changed"
    refute File.exists?(Path.join(cache, "default.txt"))

    assert shell.(review, "type .agents\\skills\\skill.txt") == 0

    for relative <- ["review.txt", ".git/review.txt", ".agents/skills/review.txt", "../cache/review.txt"] do
      refute shell.(review, "echo denied>#{relative}") == 0
      refute File.exists?(Path.expand(relative, work))
    end
  end

  # 仅在测试进程中调用真实沙箱，不向 Worker 注册命令执行工具。
  defp request(port, method, params) do
    id = System.unique_integer([:positive])
    Port.command(port, Jason.encode!(%{id: id, method: method, params: params}) <> "\n")
    reply(port, id)
  end

  defp reply(port, id) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        case Jason.decode!(line) do
          %{"id" => ^id, "result" => result} -> result
          %{"id" => ^id, "error" => error} -> flunk(inspect(error))
          _notification -> reply(port, id)
        end

      {^port, {:exit_status, code}} ->
        flunk("Codex exited with status #{code}")
    after
      30_000 -> flunk("No response to Codex request #{id}")
    end
  end
end

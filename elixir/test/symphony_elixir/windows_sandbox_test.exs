defmodule SymphonyElixir.WindowsSandboxTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.Codex.AppServer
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
    assert {:ok, settings} = Schema.parse(%{permissions: %{working: %{writable_roots: %{skills: ".agents/skills", cache: cache}}}})
    assert {:ok, roots} = Policy.writable_roots(settings.permissions, :working, work)
    assert {%{"skills" => skills}, direct} = CodexRunner.split_roots(:working, work, roots)
    skill = Path.join(skills, "skill.txt")
    File.write!(skill, "initial")
    default = CodexRunner.turn_policy(:working, work, %{})
    worker = CodexRunner.turn_policy(:working, work, direct)
    review = CodexRunner.turn_policy(:review, work, roots)
    isolated = CodexRunner.command_policy()

    assert shell(work, default, "echo ok>ordinary.txt") == 0
    refute shell(work, default, "echo denied>.agents\\skills\\skill.txt") == 0
    refute shell(work, default, "echo denied>..\\cache\\default.txt") == 0
    assert File.read!(skill) == "initial"
    refute File.exists?(Path.join(cache, "default.txt"))

    assert shell(skills, isolated, "echo changed>skill.txt") == 0
    refute shell(skills, isolated, "echo denied>..\\sibling.txt") == 0
    assert shell(work, worker, "echo shared>..\\cache\\worker.txt") == 0
    refute shell(work, worker, "echo denied>..\\outside.txt") == 0
    assert String.trim(File.read!(skill)) == "changed"
    assert String.trim(File.read!(Path.join(cache, "worker.txt"))) == "shared"
    refute File.exists?(Path.join(work, ".agents/sibling.txt"))
    refute File.exists?(Path.join(dir, "outside.txt"))

    git = ["git", "-c", "safe.directory=#{work}", "-c", "core.longpaths=true", "-c", "user.name=test", "-c", "user.email=test@local"]
    assert {:ok, %{"exitCode" => 0}} = AppServer.sandbox_command(work, worker, git ++ ["add", ".agents/skills/skill.txt"])
    assert {:ok, %{"exitCode" => 0}} = AppServer.sandbox_command(work, worker, git ++ ["commit", "-qm", "sandbox"])
    assert {committed, 0} = System.cmd("git", ["show", "HEAD:.agents/skills/skill.txt"], cd: work)
    assert String.trim(committed) == "changed"

    assert shell(work, review, "type .agents\\skills\\skill.txt") == 0

    for relative <- ["review.txt", ".git/review.txt", ".agents/skills/review.txt", "../cache/review.txt"] do
      refute shell(work, review, "echo denied>#{relative}") == 0
      refute File.exists?(Path.expand(relative, work))
    end
  end

  defp shell(dir, policy, command) do
    assert {:ok, %{"exitCode" => code}} = AppServer.sandbox_command(dir, policy, ["cmd.exe", "/d", "/c", command])
    code
  end
end

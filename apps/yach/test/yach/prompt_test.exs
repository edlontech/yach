defmodule Yach.PromptTest do
  use ExUnit.Case, async: true

  alias Yach.Prompt
  alias Yach.Skill

  @skill %Skill{
    name: "elixir",
    description: "Use for Elixir work",
    path: "/home/me/.agents/skills/elixir/SKILL.md",
    dir: "/home/me/.agents/skills/elixir",
    scope: :home_agents
  }

  describe "system/3" do
    test "without a base or skills it is the default prompt naming cwd" do
      text = Prompt.system(nil, "/work", [])

      assert String.starts_with?(
               text,
               "You are Yach, an expert coding assistant working in /work."
             )

      assert text =~ "<tools>"
      assert text =~ "- edit:"
      assert text =~ "- jobs: list, read, wait for or kill background jobs"
      assert text =~ "<rules>"

      assert text =~
               "- Start commands that take longer than a minute with background: true and keep working; you are told when they finish."

      refute text =~ "<available_skills>"
    end

    test "keeps a custom base and appends the skills listing" do
      text = Prompt.system("custom base", "/work", [@skill])

      assert String.starts_with?(text, "custom base\n\n# Skills\n\n")
      assert text =~ "<name>elixir</name>"
      assert text =~ "<description>Use for Elixir work</description>"
      assert text =~ "<location>/home/me/.agents/skills/elixir/SKILL.md</location>"
      assert text =~ "read its SKILL.md with the read tool"
    end

    test "points at the skill tool when it is advertised" do
      text = Prompt.system("base", "/work", [@skill], [], ["read", "skill"])

      assert text =~ "load it with the `skill` tool"
      refute text =~ "with the read tool"
    end

    test "appends AGENTS.md instructions before the skills listing" do
      text = Prompt.system("base", "/work", [@skill], [{"/home/me/.yach/AGENTS.md", "be nice"}])

      assert String.starts_with?(text, "base\n\n# Instructions\n\n")

      assert text =~
               "<instructions path=\"/home/me/.yach/AGENTS.md\">\nbe nice\n</instructions>\n\n# Skills"
    end

    test "adds codemode guidance only when the codemode tool is advertised" do
      refute Prompt.system("base", "/work", [], [], ["bash", "read"]) =~ "# Codemode"

      text = Prompt.system("base", "/work", [@skill], [{"/a/AGENTS.md", "x"}], ["codemode"])

      assert String.starts_with?(text, "base\n\n# Codemode\n\n")
      assert text =~ "Tools.many/1"
      assert text =~ "Tools.many()\n|> Enum.map"
      assert text =~ "```\n\n# Instructions"
    end

    test "escapes markup in names and descriptions" do
      text = Prompt.system(nil, "/work", [%{@skill | description: "a <b> & c"}])
      assert text =~ "<description>a &lt;b&gt; &amp; c</description>"
      refute text =~ "<b>"
    end
  end

  describe "system/6 agents" do
    @agent %Yach.Agent{name: "engineer", description: "Writes <code> & tests"}

    test "lists the agent catalog after the skills listing" do
      text = Prompt.system("base", "/work", [@skill], [], [], catalog: [@agent])

      assert text =~ "</available_skills>\n\n# Agents\n\n"
      assert text =~ "<name>engineer</name>"
      assert text =~ "<description>Writes &lt;code&gt; &amp; tests</description>"
      refute text =~ "You are `"
    end

    test "has no agent listing without a catalog" do
      for agents <- [[], [catalog: []]] do
        text = Prompt.system("base", "/work", [], [], [], agents)
        refute text =~ "# Agents"
        refute text =~ "<available_agents>"
      end
    end

    test "follows the base with the identity paragraph" do
      identity = %{handle: "engineer-1", parent: "root"}
      text = Prompt.system("body", "/work", [], [], [], identity: identity)

      assert text ==
               "body\n\nYou are `engineer-1`, spawned by `root`. " <>
                 "Your final message of each task is returned to your parent."
    end

    test "only children that can load skills by name omit skill locations" do
      child = [identity: %{handle: "reviewer-1", parent: "root"}]
      skill = %{@skill | description: "Review <code> & tests"}
      text = Prompt.system("base", "/work", [skill], [], ["read", "skill"], child)

      assert text =~ "load it with the `skill` tool"
      assert text =~ "<name>elixir</name>"
      assert text =~ "<description>Review &lt;code&gt; &amp; tests</description>"
      refute text =~ "<location>"
      refute text =~ skill.path

      assert Prompt.system("base", "/work", [skill], [], ["read"], child) =~ skill.path
      assert Prompt.system("base", "/work", [skill], [], ["skill"]) =~ skill.path
    end

    test "the MCP proxy alone allows discovery but no calls" do
      text = Prompt.system("base", "/work", [], [], ["mcp"], agent_tools: ["read", "mcp"])
      assert text =~ "Discovery only"
      assert text =~ "do not call"
    end

    test "does not add MCP call limits for roots, unrestricted agents or an absent proxy" do
      refute Prompt.system("base", "/work", [], [], ["mcp"]) =~ "# MCP access"
      refute Prompt.system("base", "/work", [], [], ["mcp"], agent_tools: ["*"]) =~ "# MCP access"

      refute Prompt.system("base", "/work", [], [], [], agent_tools: ["docs__*"]) =~
               "# MCP access"
    end

    test "appends the panels section verbatim after the agents catalog when given" do
      panels = "# Panels\n\nKeep them current.\n\n<active_panels>\n- a\n</active_panels>\n"
      text = Prompt.system("base", "/work", [], [], [], catalog: [@agent], panels: panels)

      assert text =~ "</available_agents>\n\n# Panels\n\nKeep them current."
      assert String.ends_with?(text, "</active_panels>")
    end

    test "no panels section without the option" do
      refute Prompt.system("base", "/work", [], [], [], catalog: [@agent]) =~ "# Panels"
      refute Prompt.system("base", "/work", [], [], [], panels: "") =~ "# Panels"
    end

    test "appends the memory section last when given" do
      text =
        Prompt.system("base", "/work", [], [], [], panels: "# Panels\n", memories: "# Memory\n")

      assert String.ends_with?(text, "# Panels\n\n# Memory")
      refute Prompt.system("base", "/work", [], [], [], memories: "") =~ "# Memory"
    end
  end

  describe "user/2" do
    test "without skills it is a plain user message" do
      assert %Sycophant.Message{role: :user, content: "hi", metadata: metadata} =
               Prompt.user("hi", [])

      assert metadata == %{}
    end

    test "with skills it prepends their bodies and marks the metadata" do
      loaded = %{@skill | body: "# Elixir\n\nDo this.\n"}
      message = Prompt.user("hi", [loaded])

      assert message.role == :user
      assert String.ends_with?(message.content, "\nhi")

      assert message.content =~
               ~s(<skill name="elixir" path="/home/me/.agents/skills/elixir/SKILL.md">\n) <>
                 "# Elixir\n\nDo this.\n</skill>\n"

      assert message.metadata == %{"skills" => ["elixir"], "prompt" => "hi"}
    end

    test "with images the content is the text part followed by the images" do
      image = %Sycophant.Message.Content.Image{data: "AA==", media_type: "image/png"}
      loaded = %{@skill | body: "# Elixir\n"}

      assert %Sycophant.Message{
               content: [%Sycophant.Message.Content.Text{text: "see shot.png"}, ^image]
             } = Prompt.user("see shot.png", [], [image])

      assert %Sycophant.Message{
               content: [%Sycophant.Message.Content.Text{text: text}, ^image],
               metadata: %{"skills" => ["elixir"], "prompt" => "see shot.png"}
             } = Prompt.user("see shot.png", [loaded], [image])

      assert String.ends_with?(text, "\nsee shot.png")
    end
  end
end

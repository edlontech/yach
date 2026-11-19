defmodule Yach.PortableHooksTest do
  use Yach.DataCase

  alias Yach.PortableHooks
  alias Yach.ProjectTrust

  @tag :tmp_dir
  test "only trusted Yach project config contributes executable hooks, including after revocation",
       %{
         tmp_dir: root
       } do
    home = Path.join(root, "home")
    project = Path.join(root, "project")

    write_hooks(project, ".claude/settings.json", "printf claude > claude-ran")
    refute ProjectTrust.needs_prompt?(project)
    write_hooks(project, ".yach/hooks.json", "printf yach > yach-ran")
    assert ProjectTrust.needs_prompt?(project)
    context = %{cwd: project, session_id: "hooks-test"}

    untrusted = PortableHooks.load(project, home: home)
    assert PortableHooks.budget(untrusted, "SessionStart") == 0
    refute File.exists?(Path.join(project, "yach-ran"))

    assert :ok = ProjectTrust.grant(project)
    trusted = PortableHooks.load(project, home: home)
    assert PortableHooks.budget(trusted, "SessionStart") > 0
    PortableHooks.run(trusted, "SessionStart", %{"source" => "startup"}, context, "startup")
    assert File.read!(Path.join(project, "yach-ran")) == "yach"
    refute File.exists?(Path.join(project, "claude-ran"))

    File.rm!(Path.join(project, "yach-ran"))
    assert :ok = ProjectTrust.revoke(project)
    PortableHooks.run(trusted, "SessionStart", %{"source" => "startup"}, context, "startup")
    refute File.exists?(Path.join(project, "yach-ran"))
  end

  @tag :tmp_dir
  test "matches Claude tool names, translates rewrites, and gives denial precedence", %{
    tmp_dir: root
  } do
    cli = %{
      "hookSpecificOutput" => %{
        "hookEventName" => "PreToolUse",
        "permissionDecision" => "allow",
        "updatedInput" => %{"file_path" => "formatted.txt", "content" => "new"}
      }
    }

    deny = %{
      "hookSpecificOutput" => %{
        "hookEventName" => "PreToolUse",
        "permissionDecision" => "deny",
        "permissionDecisionReason" => "writes are frozen"
      }
    }

    path = Path.join(root, ".yach/hooks.json")
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      JSON.encode!(%{
        "hooks" => %{
          "PreToolUse" => [
            %{"matcher" => "^Write$", "hooks" => [stdout(cli)]},
            %{"matcher" => "Edit|Write", "hooks" => [stdout(deny, %{"if" => "Write(*.txt)"})]}
          ]
        }
      })
    )

    config = PortableHooks.load(root, home: root)
    context = %{cwd: root, session_id: "hooks-test"}

    fields = %{
      "tool_name" => "write",
      "tool_input" => %{"path" => "planned.txt", "content" => "x"}
    }

    assert %{
             decision: :deny,
             reason: "writes are frozen",
             updated_input: %{"path" => "formatted.txt", "content" => "new"}
           } =
             PortableHooks.run(config, "PreToolUse", fields, context)

    fields = put_in(fields, ["tool_input", "path"], "planned.md")
    assert %{decision: :none} = PortableHooks.run(config, "PreToolUse", fields, context)
  end

  defp stdout(value, opts \\ %{}) do
    Map.merge(opts, %{"type" => "command", "command" => "printf '%s' '#{JSON.encode!(value)}'"})
  end

  defp write_hooks(root, relative, command) do
    path = Path.join(root, relative)
    File.mkdir_p!(Path.dirname(path))

    File.write!(
      path,
      JSON.encode!(%{
        "hooks" => %{
          "SessionStart" => [%{"hooks" => [%{"type" => "command", "command" => command}]}]
        }
      })
    )
  end
end

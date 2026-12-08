defmodule Yach.MCP.ConfigTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Yach.MCP.Config

  defp write_exs(dir, body) do
    File.mkdir_p!(Path.join(dir, ".yach"))
    File.write!(Path.join(dir, ".yach/mcp.exs"), body)
  end

  defp write_json(dir, servers),
    do: File.write!(Path.join(dir, ".mcp.json"), JSON.encode!(%{"mcpServers" => servers}))

  defp load(dir), do: Config.load(dir, ".mcp.json", [])

  test "mcp.exs stdio and http entries get every default and a resolved cwd", %{tmp_dir: dir} do
    write_exs(dir, """
    %{servers: [
      local: [transport: {:stdio, command: "srv", args: ["a"], cwd: "sub"}],
      remote: [
        transport: {:http, url: "https://x", headers: %{"K" => {:env, "KEY"}}},
        direct_tools: ["t"], confirm: :all, lifecycle: :keep_alive, call_timeout: 5
      ]
    ]}
    """)

    assert {:ok, %{declarations: [local, remote], warnings: []}} = load(dir)

    assert %{
             id: "local",
             transport: {:stdio, %{command: "srv", args: ["a"], env: %{}, cwd: cwd}},
             direct_tools: [],
             confirm: :destructive,
             lifecycle: :lazy,
             idle_timeout: 600_000,
             call_timeout: 60_000,
             start_timeout: 30_000
           } = local

    assert cwd == Path.join(dir, "sub")

    assert %{
             id: "remote",
             transport: {:http, %{url: "https://x", headers: %{"K" => {:env, "KEY"}}}},
             direct_tools: ["t"],
             confirm: :all,
             lifecycle: :keep_alive,
             call_timeout: 5
           } = remote
  end

  test "a mcp.exs stdio entry without cwd runs in the scope directory", %{tmp_dir: dir} do
    write_exs(dir, ~s|%{servers: [local: [transport: {:stdio, command: "./srv"}]]}|)
    assert {:ok, %{declarations: [local]}} = load(dir)
    assert {:stdio, %{cwd: ^dir}} = local.transport
  end

  test "mcp.exs http oauth settings parse and reject unknown keys", %{tmp_dir: dir} do
    write_exs(dir, """
    %{servers: [r: [transport: {:http, url: "https://x",
      oauth: [client_id: "abc", client_secret: {:env, "S"}]}]]}
    """)

    assert {:ok, %{declarations: [decl]}} = load(dir)

    assert {:http, %{oauth: %{client_id: "abc", client_secret: {:env, "S"}}}} =
             decl.transport

    write_exs(
      dir,
      ~s|%{servers: [r: [transport: {:http, url: "https://x", oauth: [client_id: "other"]}]]}|
    )

    assert {:ok, %{declarations: [changed]}} = load(dir)
    refute changed.digest == decl.digest

    write_exs(dir, ~s|%{servers: [r: [transport: {:http, url: "https://x", oauth: [bogus: 1]}]]}|)
    assert {:error, message} = load(dir)
    assert message =~ "r:"
  end

  test "an unknown key in a mcp.exs entry is an error naming the key", %{tmp_dir: dir} do
    write_exs(dir, ~s|%{servers: [a: [transport: {:stdio, command: "x"}, bogus: 1]]}|)
    assert {:error, message} = load(dir)
    assert message =~ "bogus"
  end

  test ".mcp.json maps stdio and http entries and env references", %{tmp_dir: dir} do
    write_json(dir, %{
      "local" => %{
        "command" => "srv",
        "args" => ["${ROOT}"],
        "env" => %{"T" => "${TOKEN:-x}"},
        "extra" => 1
      },
      "remote" => %{"type" => "http", "url" => "https://x", "headers" => %{"A" => "${AUTH}"}}
    })

    assert {:ok, %{declarations: [local, remote], warnings: []}} = load(dir)

    assert local.transport ==
             {:stdio,
              %{
                command: "srv",
                args: [{:env, "ROOT"}],
                env: %{"T" => {:env, "TOKEN", "x"}},
                cwd: dir
              }}

    assert local.confirm == :destructive and local.direct_tools == []

    assert remote.transport ==
             {:http,
              %{
                url: "https://x",
                headers: %{"A" => {:env, "AUTH"}},
                oauth: %{client_id: nil, client_secret: nil}
              }}
  end

  test ".mcp.json reads oauth client settings and skips a malformed oauth", %{tmp_dir: dir} do
    write_json(dir, %{
      "good" => %{
        "type" => "http",
        "url" => "https://x",
        "oauth" => %{"clientId" => "abc", "clientSecret" => "${S}"}
      },
      "bad" => %{"type" => "http", "url" => "https://x", "oauth" => "x"}
    })

    assert {:ok, %{declarations: [good], warnings: ["bad: " <> _]}} = load(dir)

    assert {:http, %{oauth: %{client_id: "abc", client_secret: {:env, "S"}}}} =
             good.transport
  end

  test ".mcp.json skips embedded references, unsupported types and invalid ids with warnings", %{
    tmp_dir: dir
  } do
    write_json(dir, %{
      "embedded" => %{"command" => "srv", "args" => ["--key=${KEY}"]},
      "old" => %{"type" => "sse", "url" => "https://x"},
      "Bad" => %{"command" => "srv"},
      "a__b" => %{"command" => "srv"},
      "ok" => %{"command" => "srv"},
      "weird" => %{"type" => %{}},
      "nested" => %{"command" => "srv", "args" => [["x"]], "env" => %{"K" => %{"x" => "y"}}}
    })

    assert {:ok, %{declarations: [%{id: "ok"}], warnings: warnings}} = load(dir)
    assert "old: unsupported transport type sse" in warnings
    assert Enum.any?(warnings, &String.starts_with?(&1, "embedded:"))
    assert Enum.any?(warnings, &String.starts_with?(&1, "Bad:"))
    assert Enum.any?(warnings, &String.starts_with?(&1, "a__b:"))
    assert Enum.any?(warnings, &String.starts_with?(&1, "weird:"))
    assert Enum.any?(warnings, &String.starts_with?(&1, "nested:"))
  end

  test ".mcp.json treats a url entry without a type as http", %{tmp_dir: dir} do
    write_json(dir, %{"editor" => %{"url" => "http://127.0.0.1:7700/mcp"}})

    assert {:ok, %{declarations: [%{id: "editor", transport: transport}], warnings: []}} =
             load(dir)

    assert {:http, %{url: "http://127.0.0.1:7700/mcp"}} = transport
  end

  test ".mcp.json reads lifecycle and skips an invalid one with a warning", %{tmp_dir: dir} do
    write_json(dir, %{
      "kept" => %{"command" => "srv", "lifecycle" => "keep_alive"},
      "plain" => %{"command" => "srv"},
      "bad" => %{"command" => "srv", "lifecycle" => "always"}
    })

    assert {:ok, %{declarations: decls, warnings: [~s|bad: invalid lifecycle "always"|]}} =
             load(dir)

    assert [{"kept", :keep_alive}, {"plain", :lazy}] = Enum.map(decls, &{&1.id, &1.lifecycle})
  end

  test "mcp.exs wins an id collision with a warning", %{tmp_dir: dir} do
    write_exs(dir, ~s|%{servers: [same: [transport: {:stdio, command: "exs"}]]}|)
    write_json(dir, %{"same" => %{"command" => "json"}})

    assert {:ok, %{declarations: [%{transport: {:stdio, %{command: "exs"}}}], warnings: warnings}} =
             load(dir)

    assert warnings == ["same: .mcp.json entry shadowed by mcp.exs"]
  end

  test "missing files are an empty report; broken files are errors", %{tmp_dir: dir} do
    assert load(dir) == {:ok, %{declarations: [], warnings: []}}

    File.write!(Path.join(dir, ".mcp.json"), "{nope")
    assert {:error, _} = load(dir)

    File.rm!(Path.join(dir, ".mcp.json"))
    write_exs(dir, "[servers: []]")
    assert {:error, _} = load(dir)
  end

  test "the digest is stable, follows the declaration and never holds a secret", %{tmp_dir: dir} do
    write_json(dir, %{
      "s" => %{"type" => "http", "url" => "https://x", "headers" => %{"H" => "literal-secret"}}
    })

    {:ok, %{declarations: [first]}} = load(dir)
    {:ok, %{declarations: [again]}} = load(dir)
    assert first.digest == again.digest
    refute first.digest =~ "literal-secret"

    write_json(dir, %{"s" => %{"command" => "srv", "args" => ["1"]}})
    {:ok, %{declarations: [one]}} = load(dir)
    write_json(dir, %{"s" => %{"command" => "srv", "args" => ["2"]}})
    {:ok, %{declarations: [two]}} = load(dir)
    refute one.digest == two.digest
  end

  test "resolve/1 reads literals and environment references" do
    System.put_env("YACH_MCP_CONFIG_SET", "v")
    assert Config.resolve("lit") == {:ok, "lit"}
    assert Config.resolve({:env, "YACH_MCP_CONFIG_SET"}) == {:ok, "v"}

    assert Config.resolve({:env, "YACH_MCP_CONFIG_UNSET"}) ==
             {:error, "missing environment variable YACH_MCP_CONFIG_UNSET"}

    assert Config.resolve({:env, "YACH_MCP_CONFIG_UNSET", "d"}) == {:ok, "d"}
    System.delete_env("YACH_MCP_CONFIG_SET")
  end

  test "the a2a server id is reserved", %{tmp_dir: dir} do
    write_exs(
      dir,
      ~s|%{servers: [a2a: [transport: {:stdio, command: "x"}], a2a_: [transport: {:stdio, command: "x"}], a2a_bridge: [transport: {:stdio, command: "x"}]]}|
    )

    write_json(dir, %{"a2a" => %{"command" => "x"}})
    assert {:ok, %{declarations: [%{id: "a2a_bridge"}], warnings: warnings}} = load(dir)
    assert Enum.count(warnings, &(&1 =~ ~r/^a2a: reserved server id/)) == 2
    assert Enum.any?(warnings, &(&1 =~ "a2a_: reserved server id"))
  end
end

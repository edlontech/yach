defmodule Yach.A2A.ConfigTest do
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  alias Yach.A2A.Config

  defp write_exs(dir, body) do
    File.mkdir_p!(Path.join(dir, ".yach"))
    File.write!(Path.join(dir, ".yach/a2a.exs"), body)
  end

  test "a missing file has no agents", %{tmp_dir: dir} do
    assert Config.load(dir, []) == {:ok, %{declarations: [], warnings: []}}
  end

  test "agents get defaults and keep env references unresolved", %{tmp_dir: dir} do
    write_exs(dir, """
    %{agents: [
      research: [url: "https://agent.example.com"],
      review: [
        url: {:env, "REVIEW_URL"},
        headers: %{"x-api-key" => {:env, "KEY"}},
        confirm: :none,
        oauth: [client_id: "c"],
        cross_origin: true,
        call_timeout: 5_000
      ]
    ]}
    """)

    assert {:ok, %{declarations: [research, review], warnings: []}} = Config.load(dir, [])

    assert research == %{
             id: "research",
             url: "https://agent.example.com",
             headers: %{},
             confirm: :send,
             oauth: %{client_id: nil, client_secret: nil},
             cross_origin: false,
             call_timeout: 120_000
           }

    assert %{
             url: {:env, "REVIEW_URL"},
             headers: %{"x-api-key" => {:env, "KEY"}},
             confirm: :none,
             oauth: %{client_id: "c", client_secret: nil},
             cross_origin: true,
             call_timeout: 5_000
           } = review
  end

  test "bad entries are skipped with a warning and the first duplicate wins", %{tmp_dir: dir} do
    write_exs(dir, """
    %{agents: [
      ok: [url: "https://one"],
      ok: [url: "https://two"],
      "Bad Id": [url: "https://x"],
      "nl\\n": [url: "https://x"],
      no_url: [headers: %{}],
      typo: [url: "https://x", confirm_all: true],
      wrong: [url: "https://x", confirm: :always],
      leaky: [url: "https://x", headers: %{"authorization" => "Bearer SECRET", "n" => 1}],
      structy: [url: "https://x", headers: URI.parse("https://x")],
      twice: [url: "https://one", url: 123],
      typo_only: [confirm_all: true],
      oauth_typo: [url: "https://x", oauth: [client_secert: "x"]],
      oauth_twice: [url: "https://x", oauth: [client_id: "a", client_id: "b"]]
    ]}
    """)

    assert {:ok, %{declarations: [ok, typo], warnings: warnings}} = Config.load(dir, [])
    assert %{id: "ok", url: "https://one"} = ok
    assert %{id: "typo", confirm: :send} = typo

    assert Enum.any?(warnings, &(&1 =~ "ok" and &1 =~ "duplicate"))
    assert Enum.any?(warnings, &(&1 =~ "Bad Id"))
    assert Enum.any?(warnings, &(&1 =~ "nl"))
    assert Enum.any?(warnings, &(&1 =~ "no_url" and &1 =~ "url"))
    assert Enum.any?(warnings, &(&1 =~ "typo" and &1 =~ "confirm_all"))
    assert Enum.any?(warnings, &(&1 =~ "wrong" and &1 =~ "confirm"))
    assert Enum.any?(warnings, &(&1 =~ "leaky" and &1 =~ "headers"))
    assert Enum.any?(warnings, &(&1 =~ "structy" and &1 =~ "headers"))
    refute Enum.any?(warnings, &(&1 =~ "SECRET"))
    assert Enum.any?(warnings, &(&1 =~ "twice" and &1 =~ "duplicate keys :url"))
    assert Enum.any?(warnings, &(&1 =~ "typo_only" and &1 =~ "url" and &1 =~ "confirm_all"))
    assert Enum.any?(warnings, &(&1 =~ "oauth_typo" and &1 =~ "client_secert"))
    assert Enum.any?(warnings, &(&1 =~ "oauth_twice" and &1 =~ "duplicate or unknown"))
  end

  test "a malformed, raising or slow file fails as a whole", %{tmp_dir: dir} do
    path = Path.join(dir, ".yach/a2a.exs")

    write_exs(dir, "%{servers: []}")
    assert {:error, message} = Config.load(dir, [])
    assert message =~ path

    write_exs(dir, ~s|raise "boom"|)
    assert {:error, message} = Config.load(dir, [])
    assert message =~ path and message =~ "boom"

    write_exs(dir, "Process.sleep(1_000); %{agents: []}")
    assert {:error, message} = Config.load(dir, timeout: 50)
    assert message =~ path
  end
end

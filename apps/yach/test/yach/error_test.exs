defmodule Yach.ErrorTest do
  use ExUnit.Case, async: true

  alias Yach.Error

  test "normalizes unknown errors and preserves categorized tool errors" do
    assert %Error.Unknown.Unknown{} = unknown = Error.to_error("boom")
    assert Exception.message(unknown) =~ "boom"

    timeout = %Error.Tool.Timeout{name: "bash", timeout: 5}
    assert %Error.Tool.Timeout{name: "bash", timeout: 5, class: :tool} = Error.to_error(timeout)
    assert %Error.Tool{class: :tool} = Error.to_class(timeout)
  end

  test "preserves the provider's error message" do
    cause = %Sycophant.Error.Provider.Timeout{}

    assert Exception.message(%Error.Provider.RequestFailed{cause: cause}) ==
             Exception.message(cause)
  end

  test "all leaf errors describe their fields" do
    errors = [
      %Error.Invalid.SessionBusy{session_id: "session"},
      %Error.Invalid.SessionNotFound{session_id: "session"},
      %Error.Invalid.MessageNotFound{message_id: "message"},
      %Error.Tool.UnknownTool{name: "unregistered"},
      %Error.Tool.Failed{name: "read", reason: "missing"},
      %Error.Tool.Crashed{name: "bash", reason: "killed"},
      %Error.Tool.Timeout{name: "bash", timeout: 123},
      %Error.Tool.Interrupted{name: "bash"},
      %Error.Provider.RequestFailed{cause: "provider"},
      %Error.Unknown.Unknown{error: "unknown"}
    ]

    for error <- errors do
      assert is_binary(Exception.message(error))
      assert Exception.message(error) != ""

      for {field, value} <- Map.from_struct(error),
          field in [:session_id, :message_id, :name, :reason, :timeout, :cause, :error] do
        assert Exception.message(error) =~ to_string(value)
      end
    end
  end
end

defmodule Yach.Error.Provider.RequestFailed do
  @moduledoc """
  A model request failed.

  The message is the cause's, except that an HTTP error body is reduced to
  the provider's own message (`error.message`, `message` or `detail` of the
  JSON body) instead of the escaped raw body. The body is shown even when the
  cause has no HTTP status, as for errors sent mid-stream.
  """
  use Splode.Error, fields: [:cause], class: :provider

  @type t() :: Exception.t()

  def message(%{cause: %{body: body} = cause}) when is_exception(cause) and is_binary(body) do
    summary = %{cause | body: nil} |> Exception.message() |> String.replace(~r/[:.\s]+$/, "")

    case provider_message(body) do
      "" -> summary <> "."
      text -> summary <> ": " <> text
    end
  end

  def message(%{cause: cause}) do
    if is_exception(cause), do: Exception.message(cause), else: inspect(cause)
  end

  # Sycophant stores a streamed error body as `inspect(raw)`, so unquote it first.
  defp provider_message(body) do
    raw = unquote_body(body)

    case JSON.decode(raw) do
      {:ok, decoded} -> error_text(decoded) || raw
      {:error, _} -> raw
    end
    |> String.trim()
  end

  defp unquote_body("\"" <> _ = body) do
    case Code.string_to_quoted(body, existing_atoms_only: true) do
      {:ok, raw} when is_binary(raw) -> raw
      _ -> body
    end
  end

  defp unquote_body(body), do: body

  defp error_text([first | _]), do: error_text(first)
  defp error_text(%{"error" => %{"message" => text}}) when is_binary(text), do: text
  defp error_text(%{"error" => text}) when is_binary(text), do: text
  defp error_text(%{"message" => text}) when is_binary(text), do: text
  defp error_text(%{"detail" => text}) when is_binary(text), do: text
  defp error_text(_decoded), do: nil
end

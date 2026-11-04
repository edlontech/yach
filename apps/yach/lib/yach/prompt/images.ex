defmodule Yach.Prompt.Images do
  @moduledoc """
  Finds image files named in a prompt and reads them as image content parts, so
  a path typed or dropped into the input reaches the model as the picture.

  A candidate is any whitespace-separated token, a quoted string, or a run with
  backslash-escaped spaces, with trailing punctuation dropped. It is attached
  when it resolves (absolute, `~`, or relative to `cwd`) to an existing PNG,
  JPEG, GIF or WebP file of at most #{div(5 * 1024 * 1024, 1024 * 1024)} MB.
  """

  alias Sycophant.Message.Content.Image

  @max_bytes 5 * 1024 * 1024
  @media %{
    ".png" => "image/png",
    ".jpg" => "image/jpeg",
    ".jpeg" => "image/jpeg",
    ".gif" => "image/gif",
    ".webp" => "image/webp"
  }
  @token ~r/"[^"]+"|'[^']+'|(?:\\ |\S)+/

  @doc "Image parts for the image files named in `text`, in order, each once."
  @spec attached(String.t(), Path.t()) :: [Image.t()]
  def attached(text, cwd) do
    @token
    |> Regex.scan(text)
    |> Enum.map(fn [token] -> token |> unquote_token() |> String.trim_trailing(".,;:!?") end)
    |> Enum.map(&{Path.expand(&1, cwd), @media[String.downcase(Path.extname(&1))]})
    |> Enum.reject(fn {_path, media} -> is_nil(media) end)
    |> Enum.uniq_by(fn {path, _media} -> path end)
    |> Enum.flat_map(fn {path, media} -> read(path, media) end)
  end

  defp unquote_token(<<q, rest::binary>>) when q in [?", ?'],
    do: String.trim_trailing(rest, <<q>>)

  defp unquote_token(token), do: String.replace(token, "\\ ", " ")

  defp read(path, media) do
    with {:ok, %File.Stat{type: :regular, size: size}} when size <= @max_bytes <- File.stat(path),
         {:ok, bytes} <- File.read(path) do
      [%Image{data: Base.encode64(bytes), media_type: media}]
    else
      _ -> []
    end
  end
end

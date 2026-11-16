defmodule Yach.Prompt.Images do
  @moduledoc """
  Finds image files named in a prompt and reads them as image content parts, so
  a path typed or dropped into the input reaches the model as the picture.

  A candidate is any whitespace-separated token, a quoted string, or a run with
  backslash-escaped spaces, with trailing punctuation dropped. It is attached
  when it resolves (absolute, `~`, or relative to `cwd`) to an existing PNG,
  JPEG, GIF or WebP file of at most #{div(5 * 1024 * 1024, 1024 * 1024)} MB.

  `part/2` applies the same type and size limits to a picture a tool returned,
  since one the provider refuses would fail every later request of the session.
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
    |> Enum.map(&Path.expand(&1, cwd))
    |> Enum.filter(&media_type/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn path ->
      case read(path) do
        {:ok, image} -> [image]
        {:error, _reason} -> []
      end
    end)
  end

  @doc "The media type for a supported image extension (any case), or nil."
  @spec media_type(Path.t()) :: String.t() | nil
  def media_type(path), do: @media[String.downcase(Path.extname(path))]

  @doc """
  Reads the image file at `path` as an image part. Fails for an unsupported
  extension, a missing or non-regular file, or one over the size limit.
  """
  @spec read(Path.t()) :: {:ok, Image.t()} | {:error, String.t()}
  def read(path) do
    with media when is_binary(media) <- media_type(path) || {:error, "not an image: #{path}"},
         {:ok, %File.Stat{type: :regular, size: size}} <- stat(path),
         :ok <- check_size(size, path),
         {:ok, bytes} <- File.read(path) do
      {:ok, %Image{data: Base.encode64(bytes), media_type: media}}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, reason} -> {:error, "#{reason}: #{path}"}
      {:ok, %File.Stat{}} -> {:error, "not a regular file: #{path}"}
    end
  end

  @doc """
  An image part from base64 `data`. Fails for an unsupported media type,
  invalid base64, or a picture over the size limit.
  """
  @spec part(String.t(), String.t()) :: {:ok, Image.t()} | {:error, String.t()}
  def part(media_type, data) do
    case media_type in Map.values(@media) and Base.decode64(data) do
      false ->
        {:error, "unsupported type"}

      :error ->
        {:error, "invalid base64"}

      {:ok, bytes} when byte_size(bytes) > @max_bytes ->
        {:error, "over #{div(@max_bytes, 1024 * 1024)} MB"}

      {:ok, _bytes} ->
        {:ok, %Image{data: data, media_type: media_type}}
    end
  end

  defp stat(path) do
    case File.stat(path) do
      {:error, :enoent} -> {:error, "no such file: #{path}"}
      other -> other
    end
  end

  defp check_size(size, _path) when size <= @max_bytes, do: :ok

  defp check_size(size, path),
    do:
      {:error,
       "image too large (#{div(size, 1024)} kB, max #{div(@max_bytes, 1024)} kB): #{path}"}

  defp unquote_token(<<q, rest::binary>>) when q in [?", ?'],
    do: String.trim_trailing(rest, <<q>>)

  defp unquote_token(token), do: String.replace(token, "\\ ", " ")
end

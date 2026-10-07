defmodule Yach.Tool.Schema do
  @moduledoc """
  Validates tool arguments against a tool's JSON Schema `parameters`.

  Wraps ExJsonSchema. No remote schema resolver is configured, so a `$ref`
  to a URL fails at `resolve/1` and never touches the network.
  """

  alias ExJsonSchema.Schema.Root

  @doc "Resolves a `parameters` map once so `validate/2` can run against it repeatedly."
  @spec resolve(map()) :: {:ok, Root.t()} | {:error, String.t()}
  def resolve(parameters) when is_map(parameters) do
    {:ok, ExJsonSchema.Schema.resolve(parameters)}
  rescue
    error -> {:error, Exception.message(error)}
  end

  @doc "Validates `arguments`; errors are `\"<path>: <message>\"` strings."
  @spec validate(Root.t(), map()) :: :ok | {:error, [String.t()]}
  def validate(%Root{} = root, arguments) do
    case ExJsonSchema.Validator.validate(root, arguments) do
      :ok ->
        :ok

      {:error, errors} ->
        {:error, Enum.map(errors, fn {message, path} -> "#{path}: #{message}" end)}
    end
  end
end

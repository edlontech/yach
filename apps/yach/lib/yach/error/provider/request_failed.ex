defmodule Yach.Error.Provider.RequestFailed do
  @moduledoc "A model request failed."
  use Splode.Error, fields: [:cause], class: :provider

  def message(%{cause: cause}) do
    if is_exception(cause), do: Exception.message(cause), else: inspect(cause)
  end
end

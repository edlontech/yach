defmodule Yach.Error.Provider.ChatGPT do
  @moduledoc "A ChatGPT-plan request or sign-in failed."
  use Splode.Error, fields: [:reason, :code, :request_id], class: :provider

  @type reason ::
          :signed_out
          | :relogin
          | :plan_usage_disabled
          | :usage_limit
          | :not_eligible
          | :unavailable
          | :refresh_failed
          | :subscription

  @type t :: %__MODULE__{
          reason: reason(),
          code: String.t() | nil,
          request_id: String.t() | nil
        }

  def message(%{reason: :signed_out}) do
    "not signed in to ChatGPT, run /login or mix yach.auth login"
  end

  def message(%{reason: :relogin}) do
    "ChatGPT sign-in expired, run /login"
  end

  def message(%{reason: :plan_usage_disabled}) do
    "ChatGPT plan usage was not granted, run /login to re-authorize"
  end

  def message(%{reason: :usage_limit}) do
    "ChatGPT plan usage limit reached, try later or switch model"
  end

  def message(%{reason: :not_eligible}) do
    "this ChatGPT account or plan is not eligible for use in Yach"
  end

  def message(%{reason: :unavailable}) do
    "ChatGPT plan usage is temporarily unavailable, try later"
  end

  def message(%{reason: :refresh_failed}) do
    "could not refresh ChatGPT sign-in, try again"
  end

  def message(%{reason: :subscription, code: code, request_id: nil}) do
    "ChatGPT request failed: #{code}"
  end

  def message(%{reason: :subscription, code: code, request_id: request_id}) do
    "ChatGPT request failed: #{code} (request #{request_id})"
  end
end

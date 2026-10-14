defmodule Yach.Error.Provider.ChatGPTTest do
  use ExUnit.Case, async: true

  alias Yach.Error.Provider.ChatGPT

  test "signed out message explains how to sign in" do
    error = struct!(ChatGPT, reason: :signed_out)

    assert Exception.message(error) ==
             "not signed in to ChatGPT, run /login or mix yach.auth login"
  end

  test "relogin message" do
    error = struct!(ChatGPT, reason: :relogin)

    assert Exception.message(error) == "ChatGPT sign-in expired, run /login"
  end

  test "plan usage disabled message" do
    error = struct!(ChatGPT, reason: :plan_usage_disabled)

    assert Exception.message(error) ==
             "ChatGPT plan usage was not granted, run /login to re-authorize"
  end

  test "usage limit message" do
    error = struct!(ChatGPT, reason: :usage_limit)

    assert Exception.message(error) ==
             "ChatGPT plan usage limit reached, try later or switch model"
  end

  test "not eligible message" do
    error = struct!(ChatGPT, reason: :not_eligible)

    assert Exception.message(error) ==
             "this ChatGPT account or plan is not eligible for use in Yach"
  end

  test "unavailable message" do
    error = struct!(ChatGPT, reason: :unavailable)

    assert Exception.message(error) == "ChatGPT plan usage is temporarily unavailable, try later"
  end

  test "refresh failed message" do
    error = struct!(ChatGPT, reason: :refresh_failed)

    assert Exception.message(error) == "could not refresh ChatGPT sign-in, try again"
  end

  test "subscription message" do
    error = struct!(ChatGPT, reason: :subscription, code: "CODE")

    assert Exception.message(error) == "ChatGPT request failed: CODE"
  end

  test "subscription with request id message" do
    error = struct!(ChatGPT, reason: :subscription, code: "CODE", request_id: "REQUEST_ID")

    assert Exception.message(error) == "ChatGPT request failed: CODE (request REQUEST_ID)"
  end
end

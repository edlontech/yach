defmodule Yach.Codemode.Allowlist do
  @moduledoc """
  What a codemode script may call: Dune's default allowlist (pure data
  functions, no files, processes or network), the `Path` functions that only
  handle strings, and `Yach.Codemode.Bridge`, the only door back into the
  session.

  `Path` functions that read the file system, the working directory or the
  home directory (`expand`, `absname`, `wildcard`, ...) stay restricted.
  """
  use Dune.Allowlist, extend: Dune.Allowlist.Default

  allow(Path, only: [:basename, :dirname, :extname, :rootname, :join])
  allow(Yach.Codemode.Bridge, only: [:call, :try_call, :many])
end

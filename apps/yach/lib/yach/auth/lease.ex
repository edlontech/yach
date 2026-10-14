defmodule Yach.Auth.Lease do
  @moduledoc "Serializes work across VMs sharing the SQLite database using expiring leases."

  alias Yach.Repo

  @acquire """
  INSERT INTO auth_leases (name, owner, expires_at) VALUES (?1, ?2, ?3)
  ON CONFLICT(name) DO UPDATE SET owner = excluded.owner, expires_at = excluded.expires_at
  WHERE auth_leases.expires_at < ?4
  """

  @doc """
  Runs `fun` while holding the named lease, returning its result.

  Options are `:wait` (45_000 ms), `:ttl` (60_000 ms), and `:owner`
  (a random identifier prefixed by the node name). Returns `{:error, :lease_timeout}`
  without calling `fun` if acquisition times out. Work must finish within the TTL;
  leases are not renewed.
  """
  @spec with_lease(String.t(), (-> result), keyword()) :: result | {:error, :lease_timeout}
        when result: var
  def with_lease(name, fun, opts \\ []) do
    owner =
      Keyword.get_lazy(opts, :owner, fn ->
        "#{node()}/#{Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)}"
      end)

    ttl = Keyword.get(opts, :ttl, 60_000)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :wait, 45_000)

    case acquire(name, owner, ttl, deadline) do
      :ok ->
        try do
          fun.()
        after
          Repo.query!("DELETE FROM auth_leases WHERE name = ?1 AND owner = ?2", [name, owner])
        end

      :timeout ->
        {:error, :lease_timeout}
    end
  end

  defp acquire(name, owner, ttl, deadline) do
    now = System.system_time(:millisecond)
    %{num_rows: rows} = Repo.query!(@acquire, [name, owner, now + ttl, now])

    if rows == 1 do
      :ok
    else
      retry(name, owner, ttl, deadline)
    end
  end

  defp retry(name, owner, ttl, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining > 0 do
      Process.sleep(min(250, remaining))

      acquire(name, owner, ttl, deadline)
    else
      :timeout
    end
  end
end

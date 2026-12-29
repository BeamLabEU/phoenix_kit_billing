defmodule PhoenixKitBilling.LockWait do
  @moduledoc """
  How long an admin's action waits for a row lock.

  A subscription charge holds the subscription and its invoice locked while the
  provider answers, which can take minutes. Behind it an action of the admin pages
  would run into the database's 15 s timeout and take the page down. Under `short/1`
  it gives up after a few seconds and answers `{:error, :subscription_busy}`, with
  nothing written. Jobs and webhooks do not use it: they wait, and a webhook the
  database gave up on is delivered again.

  The wait is 4 s, or `config :phoenix_kit_billing, :admin_lock_wait_ms`.
  """

  @key {__MODULE__, :ms}
  @default_ms 4_000

  @doc "Runs an admin's action with the short wait."
  @spec short((-> result)) :: result | {:error, :subscription_busy} when result: term()
  def short(fun) do
    Process.put(@key, Application.get_env(:phoenix_kit_billing, :admin_lock_wait_ms, @default_ms))

    try do
      fun.()
    rescue
      error in Postgrex.Error ->
        case error do
          %{postgres: %{code: :lock_not_available}} -> {:error, :subscription_busy}
          _ -> reraise(error, __STACKTRACE__)
        end
    after
      Process.delete(@key)
    end
  end

  @doc false
  # First thing in a transaction that locks a row an admin's action may ask for.
  # `SET LOCAL` ends with the transaction.
  def limit(repo) do
    with ms when is_integer(ms) <- Process.get(@key) do
      repo.query!("SET LOCAL lock_timeout = #{ms}")
    end

    :ok
  end

  @doc false
  # For a write that opens no transaction of its own: one is needed to carry the limit.
  def write(repo, fun) do
    if Process.get(@key) do
      {:ok, result} =
        repo.transaction(fn ->
          limit(repo)
          fun.()
        end)

      result
    else
      fun.()
    end
  end
end

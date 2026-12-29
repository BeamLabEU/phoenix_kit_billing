defmodule PhoenixKitBilling.CurrencyLockOrderTest do
  @moduledoc """
  A rate refresh and a change of the base currency both write several currency rows.
  Taken in different orders, PostgreSQL aborts one of the two.

  Real concurrency, on separate connections outside the sandbox (`async: false`: it
  changes the sandbox mode for the run). What is committed is put back after each
  test.

  The deadlock needs one physical order of the rows: an `UPDATE` without a `WHERE`
  takes them as they lie, so `scattered!/1` lays them out and checks that it did.
  It rewrites the table first: an update keeps a row on its page while that has
  room, so rows lying on different pages cannot be reordered by updates.
  """

  use ExUnit.Case, async: false

  @moduletag :integration

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Mix.Tasks.PhoenixKitBilling.RefreshFxRates
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Currency
  alias PhoenixKitBilling.Test.LockWait
  alias PhoenixKitBilling.Test.Repo

  # `first` sorts before `last`, the order the refresh writes them in.
  @first "ZAA"
  @last "ZCC"

  # The quotes, or a function that answers them.
  def rates do
    case Application.fetch_env!(:phoenix_kit_billing, :test_fx_rates) do
      feed when is_function(feed) -> feed.()
      quotes -> quotes
    end
  end

  setup do
    Sandbox.mode(Repo, :auto)
    stored = Repo.all(Currency)

    Application.put_env(:phoenix_kit, :fx_rate_provider, {__MODULE__, :rates})

    on_exit(fn ->
      Application.delete_env(:phoenix_kit, :fx_rate_provider)
      Application.delete_env(:phoenix_kit_billing, :test_fx_rates)
      put_back!(stored)
      Sandbox.mode(Repo, :manual)
    end)

    for code <- [@first, @last] do
      {:ok, _} =
        Billing.create_currency(%{
          code: code,
          name: code,
          symbol: code,
          exchange_rate: Decimal.new("2.0")
        })
    end

    %{base: Billing.get_default_currency()}
  end

  defp put_back!(stored) do
    Repo.delete_all(from(c in Currency, where: c.code in [@first, @last]))
    Repo.update_all(Currency, set: [is_default: false])

    for currency <- stored do
      Repo.update_all(from(c in Currency, where: c.uuid == ^currency.uuid),
        set: [
          is_default: currency.is_default,
          enabled: currency.enabled,
          exchange_rate: currency.exchange_rate,
          rate_updated_at: currency.rate_updated_at
        ]
      )
    end

    PhoenixKit.Cache.clear(:billing_currencies)
  end

  defp currency(code), do: Repo.get_by!(Currency, code: code)

  # Lays the rows out as `codes`, each touch writing a new version of its row.
  defp scattered!(codes) do
    Repo.query!("VACUUM FULL phoenix_kit_currencies")
    lay_out!(codes, 20)
  end

  defp lay_out!(codes, attempts) do
    for code <- codes do
      Repo.query!("UPDATE phoenix_kit_currencies SET name = name WHERE code = $1", [code])
    end

    %{rows: rows} =
      Repo.query!("SELECT code FROM phoenix_kit_currencies WHERE code = ANY($1) ORDER BY ctid", [
        codes
      ])

    cond do
      Enum.map(rows, &hd/1) == codes -> :ok
      attempts > 0 -> lay_out!(codes, attempts - 1)
      true -> flunk("the rows could not be laid out as #{inspect(codes)}")
    end
  end

  # Runs `fun` in a transaction that stays open, holding what `fun` locked, until told
  # to commit.
  defp hold_open(fun) do
    test_pid = self()

    task =
      Task.async(fn ->
        Repo.transaction(fn ->
          result = fun.()
          send(test_pid, :holding)

          receive do
            :commit -> result
          end
        end)
      end)

    assert_receive :holding, 5_000
    task
  end

  # A call that fails answers, so that a deadlock is read and not a crash of the test.
  defp call(fun) do
    Task.async(fn ->
      try do
        fun.()
      rescue
        error in Postgrex.Error -> {:error, error.postgres.code}
      end
    end)
  end

  # One refresh holds the base and waits on the first rate it writes; a change of the
  # base comes in meanwhile.
  defp race(base, change) do
    Application.put_env(:phoenix_kit_billing, :test_fx_rates, %{@first => 3, @last => 4})
    scattered!([@last, base.code, @first])

    holder =
      hold_open(fn ->
        Repo.query!("SELECT 1 FROM phoenix_kit_currencies WHERE code = $1 FOR UPDATE", [@first])
      end)

    refresh = call(fn -> Billing.refresh_rates_from_provider() end)
    LockWait.wait_until_backends_wait_on_locks(1)

    changing = call(change)
    LockWait.wait_until_backends_wait_on_locks(2)

    send(holder.pid, :commit)

    {Task.await(holder, 30_000), Task.await(refresh, 30_000), Task.await(changing, 30_000)}
  end

  test "a rate refresh and set_default_currency/1 both go through", %{base: base} do
    target = currency(@first)

    assert {{:ok, _}, {:ok, %{updated: [_, _]}}, {:ok, %Currency{code: @first}}} =
             race(base, fn -> Billing.set_default_currency(target) end)

    # The refresh went first, then the change divided its rates by the new base's.
    assert Decimal.equal?(currency(@first).exchange_rate, 1)
    assert Decimal.equal?(currency(@last).exchange_rate, Decimal.new("1.333333"))
    assert Billing.get_default_currency().code == @first
  end

  test "a rate refresh and change_base_currency/2 both go through", %{base: base} do
    assert {{:ok, _}, {:ok, %{updated: [_, _]}}, {:ok, %{old_base: old, rate: rate}}} =
             race(base, fn -> Billing.change_base_currency(@first, catalog_size: 0) end)

    assert old == base.code
    assert Decimal.equal?(rate, 3)
    assert Decimal.equal?(currency(@last).exchange_rate, Decimal.new("1.333333"))
  end

  # The holder has the row the lock takes first, and the rows are laid out so that it
  # lies last: a lock in any other order would hold some of the others by now.
  test "the currency rows are locked by uuid, however they lie" do
    [first | others] = Repo.all(from(c in Currency, order_by: c.uuid, select: c.code))
    Application.put_env(:phoenix_kit_billing, :test_fx_rates, %{@first => 3, @last => 4})
    scattered!(others ++ [first])

    holder =
      hold_open(fn ->
        Repo.query!("SELECT 1 FROM phoenix_kit_currencies WHERE code = $1 FOR UPDATE", [first])
      end)

    refresh = call(fn -> Billing.refresh_rates_from_provider() end)
    LockWait.wait_until_backends_wait_on_locks(1)

    %{rows: free} =
      Repo.query!(
        "SELECT code FROM phoenix_kit_currencies WHERE code <> $1 FOR UPDATE SKIP LOCKED",
        [first]
      )

    send(holder.pid, :commit)
    assert {:ok, _} = Task.await(holder, 30_000)
    assert {:ok, _} = Task.await(refresh, 30_000)

    assert free |> Enum.map(&hd/1) |> Enum.sort() == Enum.sort(others)
  end

  # Past the context, as another node would leave this one's cache.
  defp change_base_behind_the_cache(base, code) do
    Repo.update_all(from(c in Currency, where: c.code == ^base), set: [is_default: false])
    Repo.update_all(from(c in Currency, where: c.code == ^code), set: [is_default: true])
  end

  test "the base asked for is the stored one, not a cached one", %{base: base} do
    assert Billing.get_base_currency().code == base.code
    change_base_behind_the_cache(base.code, @first)
    Application.put_env(:phoenix_kit_billing, :test_fx_rates, %{@last => 4})

    assert {:ok, %{updated: [%{code: @last}]}} = Billing.refresh_rates_from_provider()
  end

  defp stored_rates, do: Map.new(Repo.all(Currency), &{&1.code, &1.exchange_rate})

  # What a change of the base to `@first` (at 2.0) leaves of every stored rate.
  defp assert_only_rebased(before) do
    for {code, rate} <- stored_rates() do
      rebased = before[code] |> Decimal.div(2) |> Decimal.round(6)
      assert Decimal.equal?(rate, rebased), "#{code} is #{rate}, not #{rebased}"
    end
  end

  # The quotes are for the base of the moment the feed was asked.
  test "a refresh that waited for a new base writes nothing", %{base: base} do
    target = currency(@first)
    before = stored_rates()
    Application.put_env(:phoenix_kit_billing, :test_fx_rates, %{@first => 3, @last => 4})

    changing = hold_open(fn -> Billing.set_default_currency(target) end)
    refresh = call(fn -> Billing.refresh_rates_from_provider() end)
    LockWait.wait_until_backends_wait_on_locks(1)

    send(changing.pid, :commit)
    assert {:ok, {:ok, _}} = Task.await(changing, 30_000)

    assert Task.await(refresh, 30_000) ==
             {:error, {:base_currency_changed, base.code, @first}}

    assert_only_rebased(before)
  end

  defp change_base_while_asked do
    target = currency(@first)

    Application.put_env(:phoenix_kit_billing, :test_fx_rates, fn ->
      {:ok, _} = Billing.set_default_currency(target)
      %{@first => 3, @last => 4}
    end)
  end

  test "a base changed while the feed was asked writes nothing", %{base: base} do
    before = stored_rates()
    change_base_while_asked()

    assert Billing.refresh_rates_from_provider() ==
             {:error, {:base_currency_changed, base.code, @first}}

    assert_only_rebased(before)
  end

  test "a dry run is refused too", %{base: base} do
    change_base_while_asked()

    assert Billing.refresh_rates_from_provider(dry_run: true) ==
             {:error, {:base_currency_changed, base.code, @first}}
  end

  test "the mix task says so when there is no base currency any more", %{base: base} do
    Application.put_env(:phoenix_kit_billing, :test_fx_rates, fn ->
      Repo.update_all(Currency, set: [is_default: false])
      %{@first => 3, @last => 4}
    end)

    error =
      assert_raise Mix.Error, fn ->
        RefreshFxRates.run(["--apply"])
      end

    assert error.message =~ "from #{base.code} to none"
    assert error.message =~ "Set a base currency"
  end

  test "the mix task says why nothing was written", %{base: base} do
    change_base_while_asked()

    error =
      assert_raise Mix.Error, fn ->
        RefreshFxRates.run(["--apply"])
      end

    assert error.message =~ "from #{base.code} to #{@first}"
  end
end

defmodule PhoenixKitBilling.ObanUniqueStatesTest do
  @moduledoc """
  Every unique worker lists its states, without `suspended`.

  Oban's default states include `suspended`, which an Oban schema older than version 14
  does not have: the insert of such a job fails there, and no subscription is renewed.
  """

  use ExUnit.Case, async: true

  test "no unique worker names a state an older Oban schema does not have" do
    {:ok, modules} = :application.get_key(:phoenix_kit_billing, :modules)

    workers =
      for module <- modules,
          Code.ensure_loaded?(module),
          Oban.Worker in Keyword.get(module.module_info(:attributes), :behaviour, []),
          unique <- [module.__opts__()[:unique]],
          unique != nil,
          do: {module, unique}

    # The scan has something to say only while it finds the workers.
    assert length(workers) >= 4

    offenders =
      for {module, unique} <- workers,
          not is_list(unique[:states]) or :suspended in unique[:states],
          do: module

    assert offenders == []
  end
end

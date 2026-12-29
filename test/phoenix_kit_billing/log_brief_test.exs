defmodule PhoenixKitBilling.LogBriefTest do
  use ExUnit.Case, async: true

  import PhoenixKitBilling.LogBrief

  @foreign "Jane Buyer jane@example.com"

  test "names the kind of a refusal billing reads itself" do
    assert brief(:card_declined) == ":card_declined"
    assert brief({:raised, ArgumentError}) == "{:raised, ArgumentError}"
    assert brief({:not_charged, @foreign}) == "{:not_charged, a message from the provider}"

    assert brief({:payment_uncertain, {:unexpected_state, "waiting_for_sca"}}) ==
             "{:payment_uncertain, {:unexpected_state, waiting_for_sca}}"
  end

  test "keeps only the codes of a provider's error" do
    stripe = %{
      "type" => "api_error",
      "code" => "processing_error",
      "decline_code" => "try_again_later",
      "message" => @foreign,
      "payment_method" => %{"billing_details" => %{"name" => @foreign}}
    }

    assert brief(stripe) ==
             "type api_error, code processing_error, decline_code try_again_later"

    razorpay = %{
      "code" => "BAD_REQUEST_ERROR",
      "reason" => "payment_failed",
      "description" => @foreign
    }

    assert brief({:api_error, 400, razorpay, @foreign}) ==
             "HTTP 400, code BAD_REQUEST_ERROR, reason payment_failed"

    paypal = %{
      "name" => "UNPROCESSABLE_ENTITY",
      "message" => @foreign,
      "details" => [%{"issue" => "INSTRUMENT_DECLINED", "description" => @foreign}]
    }

    assert brief(paypal) == "name UNPROCESSABLE_ENTITY, issue INSTRUMENT_DECLINED"

    assert brief(%{"error" => "invalid_client", "error_description" => @foreign}) ==
             "error invalid_client"

    assert brief(%{
             "status" => 500,
             "body" => %{"error" => %{"code" => 4001, "message" => @foreign}}
           }) ==
             "HTTP 500, code 4001"

    assert brief(%{"status" => 502, "body" => "<html>#{@foreign}</html>"}) == "HTTP 502"
  end

  test "never passes a text on, whatever key it is under" do
    for key <- ~w(type code decline_code reason name issue error status payment_state) do
      assert brief(%{key => @foreign}) == "an unexpected answer"
    end

    # A person's name is one word too.
    assert brief(%{"name" => "Jane"}) == "an unexpected answer"
    assert brief(%{"reason" => "Declined"}) == "an unexpected answer"
    # An address and a login are not codes either.
    assert brief(%{"code" => "jane.doe"}) == "an unexpected answer"
    assert brief(%{"code" => "buyer.example"}) == "an unexpected answer"
    assert brief(@foreign) == "a message from the provider"
    assert brief([@foreign]) == "an unexpected answer"
    assert brief({@foreign, :x}) == "an unexpected answer"
    assert brief({:unexpected_state, @foreign}) == "{:unexpected_state, an unexpected answer}"
  end

  test "names an exception, and its reason only when that is a kind" do
    assert brief(%Req.TransportError{reason: :timeout}) == "Req.TransportError :timeout"
    assert brief(%RuntimeError{message: @foreign}) == "RuntimeError"
  end

  # A line must never fail to be written: a charge that was not recorded is told there.
  test "answers for a struct it does not know" do
    assert brief(URI.parse("https://example.com/#{@foreign}")) == "an unexpected answer"
    assert brief(~U[2026-01-01 00:00:00Z]) == "an unexpected answer"
    assert brief({:error, MapSet.new([@foreign])}) == "{:error, an unexpected answer}"
  end

  test "keeps billing's own status of a record" do
    assert brief({:invalid_status, "draft"}) == "{:invalid_status, draft}"
    assert brief({:invalid_status, @foreign}) == "{:invalid_status, an unexpected answer}"
  end

  test "answers for a struct inside a reply" do
    struct = URI.parse("https://example.com/")

    assert brief(%{"error" => struct}) == "an unexpected answer"
    assert brief(%{"body" => struct}) == "an unexpected answer"
    assert brief(%{"details" => [struct]}) == "an unexpected answer"
    assert brief({:api_error, 500, struct, @foreign}) == "HTTP 500"
  end

  test "names what a database error was" do
    error = %Postgrex.Error{postgres: %{code: :deadlock_detected, message: @foreign}}

    assert brief(error) == "Postgrex.Error :deadlock_detected"
  end

  test "passes on a raised kind only when it is one" do
    assert brief({:raised, @foreign}) == "{:raised, a message from the provider}"
  end

  # Each of these was a rule no test held.
  test "takes no name, no line of a text and no text reason for a kind" do
    assert brief(%{"name" => "JANE"}) == "an unexpected answer"
    assert brief(%{"code" => "failed\nCard of #{@foreign}"}) == "an unexpected answer"
    assert brief(%Req.TransportError{reason: @foreign}) == "Req.TransportError"
  end

  test "passes on an id written as ids are" do
    assert provider_id("re_1Nispe2eZvKYlo2Cd31jOCgZ") == "re_1Nispe2eZvKYlo2Cd31jOCgZ"
    assert provider_id("7a1fa8fc3c5b7") == "7a1fa8fc3c5b7"
    assert provider_id(nil) == "none"
    assert provider_id(@foreign) == "an unexpected answer"
    assert provider_id("jane@example.com") == "an unexpected answer"
    assert provider_id("re_1\nJane") == "an unexpected answer"
    assert provider_id(%{"id" => "re_1"}) == "an unexpected answer"
  end

  test "names a changeset's fields, not their values" do
    changeset =
      {%{}, %{amount: :decimal, payload: :map}}
      |> Ecto.Changeset.cast(%{payload: %{"email" => @foreign}}, [:payload])
      |> Ecto.Changeset.add_error(:amount, "is invalid")

    assert brief(changeset) == "{:invalid, [:amount]}"
  end
end

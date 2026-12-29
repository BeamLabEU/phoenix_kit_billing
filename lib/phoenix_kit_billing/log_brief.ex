defmodule PhoenixKitBilling.LogBrief do
  @moduledoc false
  # What a log line says of a failure: its kind and its codes, never its text.
  #
  # A provider's reply holds what the buyer typed and what the provider wrote about
  # them, and a changeset carries the reply and the buyer's details. So a line names
  # the record it is about and passes the failure through `brief/1`: atoms, the codes
  # a reply names its error by, a changeset's field names, an exception's name. A text
  # is never passed on, and a value under a code's key is passed on only when it is
  # written as a code.

  # The keys a reply names its error by (Stripe, PayPal, Razorpay, EveryPay, OAuth).
  @code_keys ~w(type code decline_code reason name issue error payment_state status)

  # One word in one case: a sentence, an address and a person's name are not codes.
  @code ~r/\A(?:[a-z][a-z0-9_]{0,63}|[A-Z][A-Z0-9_]{0,63})\z/

  # An id mixes cases and may start with a digit; it has no space, dot or "@".
  @id ~r/\A[A-Za-z0-9_-]{1,128}\z/

  @unexpected "an unexpected answer"

  @doc "The failure as a log line says it."
  def brief(%Ecto.Changeset{errors: errors}), do: inspect({:invalid, Keyword.keys(errors)})

  # A database error: a deadlock reads as one.
  def brief(%{__exception__: true, __struct__: name, postgres: %{code: code}})
      when is_atom(code),
      do: "#{inspect(name)} #{inspect(code)}"

  def brief(%{__exception__: true, __struct__: name} = exception) do
    case exception do
      %{reason: reason} when is_atom(reason) -> "#{inspect(name)} #{inspect(reason)}"
      _ -> inspect(name)
    end
  end

  # Any other struct: its fields are not a reply's, and it has no Access.
  def brief(%_{}), do: @unexpected

  def brief({:unexpected_state, state}), do: "{:unexpected_state, #{code(state)}}"

  def brief({:invalid_status, status}), do: "{:invalid_status, #{code(status)}}"

  def brief({:api_error, status, error, _message}) when is_integer(status),
    do: Enum.join(["HTTP #{status}" | codes(error)], ", ")

  def brief({tag, reason}) when is_atom(tag), do: "{#{inspect(tag)}, #{brief(reason)}}"
  def brief(reason) when is_atom(reason), do: inspect(reason)
  def brief(text) when is_binary(text), do: "a message from the provider"

  # A changeset's errors on their own: the fields.
  def brief([{field, _error} | _] = errors) when is_atom(field) do
    if Keyword.keyword?(errors), do: inspect(Keyword.keys(errors)), else: @unexpected
  end

  def brief(%{} = reply) do
    case codes(reply) do
      [] -> @unexpected
      codes -> Enum.join(codes, ", ")
    end
  end

  def brief(_other), do: @unexpected

  @doc "A code a provider sent, or words that say it is not one."
  def code(value) when is_integer(value), do: Integer.to_string(value)

  def code(value) when is_binary(value),
    do: if(Regex.match?(@code, value), do: value, else: @unexpected)

  def code(nil), do: "none"
  def code(_value), do: @unexpected

  @doc "An id a provider sent, or words that say it is not one."
  def provider_id(value) when is_binary(value),
    do: if(Regex.match?(@id, value), do: value, else: @unexpected)

  def provider_id(nil), do: "none"
  def provider_id(_value), do: @unexpected

  # The codes of a reply and of the error inside it. A struct is not a reply.
  defp codes(%_{}), do: []

  defp codes(%{} = reply) do
    own = Enum.flat_map(@code_keys, &named(&1, Map.get(reply, &1)))
    own ++ codes(reply["body"]) ++ codes(reply["error"]) ++ codes(first(reply["details"]))
  end

  defp codes(_other), do: []

  defp named("status", status) when is_integer(status), do: ["HTTP #{status}"]
  defp named("code", code) when is_integer(code), do: ["code #{code}"]

  defp named(key, value) when is_binary(value) do
    if Regex.match?(@code, value) and name_code?(key, value), do: ["#{key} #{value}"], else: []
  end

  defp named(_key, _value), do: []

  # `name` is also where a person's name goes; a provider's error name has an underscore.
  defp name_code?("name", value), do: String.contains?(value, "_")
  defp name_code?(_key, _value), do: true

  defp first([first | _]), do: first
  defp first(_none), do: nil
end

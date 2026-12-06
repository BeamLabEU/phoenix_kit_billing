defmodule PhoenixKitBilling.Web.CSP do
  @moduledoc """
  The host's Content-Security-Policy nonce for the inline `<style>` tags this
  package renders (the print pages).

      <style nonce={PhoenixKitBilling.Web.CSP.nonce(:style)}>

  The nonce is core's (`PhoenixKitWeb.CSP`, in every core this package admits).
  It is `nil` when the host sets none, and HEEx then renders no attribute. No
  nonce can be put on an attribute, so the templates carry no inline event
  handler; `data-pkb-print` and `data-pkb-copy` name what a button does and
  `priv/static/assets/phoenix_kit_billing.js` does it.

  `test/phoenix_kit_billing/web/csp_inline_tags_test.exs` fails on an inline
  tag without the nonce and on an inline handler.
  """

  @type kind :: :script | :style

  @doc "The nonce of the current page for `kind`, or `nil` when none is set."
  @spec nonce(kind) :: String.t() | nil
  def nonce(kind) when kind in [:script, :style], do: PhoenixKitWeb.CSP.nonce(kind)
end
